const debug_env = @import("debug_env");
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
pub const testing = std.testing;
const mat = @import("cpu/mat.zig");
pub const Mat = mat.Mat;
pub const Gpu = @import("gpu.zig").Gpu;
const ktune = @import("nvidia/ktune.zig");
const descr = @import("../models/qwen4/descr.zig");
pub const spec = @import("nvidia/mv_spec.zig");
const gpu_zig = @import("gpu.zig");
const hal = @import("hal.zig");
pub const offload = @import("../experts/loading/offload.zig");
const xcache = @import("../experts/vram_cache/xcache.zig");
const model_zig = @import("../models/qwen4/model.zig");
pub const golden = @import("../models/qwen4/golden_test.zig");
const tiny = @import("../../tests/testdata.zig");
const safetensors = @import("../../model_files/packages/safetensors.zig");

pub fn gpuOrSkip() !*Gpu {
    return Gpu.init(testing.allocator, 0) catch return error.SkipZigTest;
}

/// Exact CPU oracle for the GPU int8 math: weights quantized as uploadQ8
/// stores them (quantRowQ8, the row bytes the kernel reads), activations read back
/// from the device's own xq/xs (quantX / quantRows), i32 dp4a sums per 64-group,
/// then the kernel's f32 scale order. `got` must match to 4 ulp per group term.
pub const Q8Oracle = struct {
    pub const Res = struct { v: f32, mag: f32 };
    /// Waste: the last group of a 64-wide cols=2048 row holds 64 codes; weights at
    /// g*64+j and scales at cols+2g (f16). Returns weight bytes per row.
    pub fn weightBytes(a: std.mem.Allocator, m: Mat) ![]u8 {
        const rb = Gpu.q8RowBytes(m.cols);
        const out = try a.alloc(u8, m.rows * rb);
        @memset(out, 0);
        const rowf = try a.alloc(f32, m.cols);
        defer a.free(rowf);
        for (0..m.rows) |r| {
            m.row(r, rowf);
            @import("gpu.zig").quantRowQ8(rowf, out[r * rb ..][0..rb]);
        }
        return out;
    }
    fn wScale(wrow: []const u8, cols: usize, g: usize) f32 {
        return @floatCast(@as(f16, @bitCast(std.mem.readInt(u16, wrow[cols + 2 * g ..][0..2], .little))));
    }
    /// One output: sum over groups of (wscale * xscale) * i32 sum, in f32 order.
    /// Also the sum of |terms| (the magnitude the ulp tolerance scales with:
    /// cancellation makes the result far smaller than its terms).
    pub fn dot(wrow: []const u8, xq: []const i8, xs: []const f32, cols: usize) Res {
        var acc: f32 = 0;
        var mag: f32 = 0;
        for (0..cols / 64) |g| {
            var d: i32 = 0;
            for (0..64) |i| d += @as(i32, @as(i8, @bitCast(wrow[g * 64 + i]))) * @as(i32, xq[g * 64 + i]);
            // kernel order (mm_q8q8): (float)d * wscale * xscale, one rounding each
            const term = (@as(f32, @floatFromInt(d)) * wScale(wrow, cols, g)) * xs[g];
            acc += term;
            mag += @abs(term);
        }
        return .{ .v = acc, .mag = mag };
    }
    /// rowPartQ8Q8 mirrored: lane l takes chunks j = l, l+T, ...; per chunk
    /// (wscale * xscale) * (float)dp4a16, then the warp/block reduction trees.
    pub fn dotChunks(wrow: []const u8, xq: []const i8, xs: []const f32, cols: usize, T: usize) Res {
        const chunks = cols / 16;
        var lane_acc: [256]f32 = @splat(0);
        var mag: f32 = 0;
        for (0..T) |l| {
            var j = l;
            while (j < chunks) : (j += T) {
                var d: i32 = 0;
                for (0..16) |k| d += @as(i32, @as(i8, @bitCast(wrow[j * 16 + k]))) * @as(i32, xq[j * 16 + k]);
                const term = (wScale(wrow, cols, j / 4) * xs[j / 4]) * @as(f32, @floatFromInt(d));
                lane_acc[l] += term;
                mag += @abs(term);
            }
        }
        const warpSum = struct {
            fn f(v_in: [32]f32) f32 {
                var v = v_in;
                var o: usize = 16;
                while (o > 0) : (o >>= 1) {
                    var nv = v;
                    for (0..32) |l| if (l + o < 32) {
                        nv[l] = v[l] + v[l + o];
                    };
                    v = nv;
                }
                return v[0];
            }
        }.f;
        if (T == 32) {
            var v: [32]f32 = undefined;
            @memcpy(&v, lane_acc[0..32]);
            return .{ .v = warpSum(v), .mag = mag };
        }
        var part: [32]f32 = @splat(0);
        for (0..T / 32) |w| {
            var v: [32]f32 = undefined;
            @memcpy(&v, lane_acc[w * 32 ..][0..32]);
            part[w] = warpSum(v);
        }
        return .{ .v = warpSum(part), .mag = mag };
    }
    /// Float-activation twin (mmw/mmb_q8 epilogue): per 16-chunk wscale * sum(w_i8 * x).
    pub fn dotF(wrow: []const u8, x: []const f32, cols: usize) Res {
        var acc: f32 = 0;
        var mag: f32 = 0;
        for (0..cols / 16) |j| {
            var part: f32 = 0;
            for (0..16) |k| part += @as(f32, @floatFromInt(@as(i8, @bitCast(wrow[j * 16 + k])))) * x[j * 16 + k];
            const term = wScale(wrow, cols, j / 4) * part;
            acc += term;
            mag += @abs(term);
        }
        return .{ .v = acc, .mag = mag };
    }
};

fn ulpTol(mag: f32, groups: usize) f32 {
    return 4.0 * @as(f32, @floatFromInt(groups)) * mag * 0x1p-23;
}

/// Bias check for the fused int8 copy: at most 1% of values may differ,
/// and the signed sum of differences must stay within max(2, n/200).
pub fn expectQ8Bias(x: []const i8, y: []const i8) !void {
    var diff: usize = 0;
    var sum: i64 = 0;
    for (x, y) |a, b| {
        if (a != b) diff += 1;
        sum += @as(i64, a) - @as(i64, b);
    }
    try testing.expect(diff * 100 <= x.len);
    try testing.expect(@abs(sum) <= @max(@as(i64, 2), @as(i64, @intCast(x.len / 200))));
}

pub fn expectOracle(got: f32, oracle: f32, groups: usize, mag: f32) !void {
    try testing.expectApproxEqAbs(oracle, got, ulpTol(mag, groups) + 0x1p-140);
}

test "GPU matvec matches the CPU kernel: every encoding, odd widths, both kernels" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    // buffers must outlive the GPU's record of their addresses
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x6b0);
    const rnd = prng.random();

    for ([_]usize{ 1, 15, 16, 17, 64, 131, 2048 }) |cols| {
        for ([_]usize{ 3, 1030 }) |rows| {
            const x = try a.alloc(f32, cols);
            for (x) |*v| v.* = rnd.floatNorm(f32);
            const want = try a.alloc(f32, rows);
            const got = try a.alloc(f32, rows);
            inline for ([_]Mat.Enc{ .bf16, .f16, .f32 }) |enc| {
                const raw = try a.alloc(u8, rows * cols * @as(usize, if (enc == .f32) 4 else 2));
                switch (enc) {
                    .bf16 => for (std.mem.bytesAsSlice(u16, raw)) |*v| {
                        v.* = safetensors.f32ToBf16(rnd.floatNorm(f32));
                    },
                    .f16 => for (std.mem.bytesAsSlice(f16, raw)) |*v| {
                        v.* = @floatCast(rnd.floatNorm(f32));
                    },
                    .f32 => for (std.mem.bytesAsSlice(f32, raw)) |*v| {
                        v.* = rnd.floatNorm(f32);
                    },
                    .q8r64 => unreachable, // its own test below
                }
                const m: Mat = .{ .enc = enc, .rows = rows, .cols = cols, .data = raw };
                try gpu.upload(m);
                mat.matvec(m, x, want);
                for ([_]@TypeOf(gpu.kind){ .warp, .block }) |kind| {
                    gpu.kind = kind;
                    @memset(got, std.math.nan(f32));
                    try testing.expect(gpu.matvec(m, x, got));
                    for (want, got) |w, g| try testing.expectApproxEqAbs(w, g, 1e-4 * @max(1.0, @abs(w)));
                }
                // a row range of a resident matrix runs on the GPU too
                const view = m.rowsView(1, rows - 2);
                try testing.expect(gpu.matvec(view, x, got[0 .. rows - 2]));
                for (want[1 .. rows - 1], got[0 .. rows - 2]) |w, g| try testing.expectApproxEqAbs(w, g, 1e-4 * @max(1.0, @abs(w)));
            }
        }
    }
    try testing.expect(!gpu.failed);
}

test "int8 weights on the GPU stay within rounding of the CPU, views and batches too" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x6b2);
    const rnd = prng.random();
    for ([_]usize{ 64, 2048 }) |cols| {
        for ([_]usize{ 3, 1030 }) |rows| {
            const raw = try a.alloc(u16, rows * cols);
            for (raw) |*v| v.* = safetensors.f32ToBf16(rnd.floatNorm(f32));
            const m: Mat = .{ .enc = .bf16, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(raw) };
            try gpu.uploadQ8(m);
            const n = 9;
            const x = try a.alloc(f32, n * cols);
            for (x) |*v| v.* = rnd.floatNorm(f32);
            const want = try a.alloc(f32, n * rows);
            for (0..n) |t| mat.matvec(m, x[t * cols ..][0..cols], want[t * rows ..][0..rows]);
            var norm: f32 = 0;
            for (want) |v| norm = @max(norm, @abs(v));
            const tol = 0.02 * norm;
            const got = try a.alloc(f32, n * rows);
            for ([_]@TypeOf(gpu.kind){ .warp, .block }) |kind| {
                gpu.kind = kind;
                try testing.expect(gpu.matvec(m, x[0..cols], got[0..rows]));
                for (want[0..rows], got[0..rows]) |w, g| try testing.expectApproxEqAbs(w, g, tol);
            }
            gpu.kind = .auto;
            const view = m.rowsView(1, rows - 2);
            try testing.expect(gpu.matvec(view, x[0..cols], got[0 .. rows - 2]));
            for (want[1 .. rows - 1], got[0 .. rows - 2]) |w, g| try testing.expectApproxEqAbs(w, g, tol);
            try testing.expect(gpu.matmat(m, n, x, got));
            for (want, got) |w, g| try testing.expectApproxEqAbs(w, g, tol);
        }
    }
}

test "q8r64 matrices go up as they are: same results as uploadQ8 of the source rows" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x6b3);
    const rnd = prng.random();
    const rows = 37;
    const cols = 192;
    const rb = Gpu.q8RowBytes(cols);
    const raw = try a.alloc(u16, rows * cols);
    for (raw) |*v| v.* = safetensors.f32ToBf16(rnd.floatNorm(f32));
    const src: Mat = .{ .enc = .bf16, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(raw) };
    const q = try a.alloc(u8, rows * rb);
    @memset(q, 0);
    const f = try a.alloc(f32, cols);
    for (0..rows) |r| {
        src.row(r, f);
        @import("gpu.zig").quantRowQ8(f, q[r * rb ..][0..rb]);
    }
    const m: Mat = .{ .enc = .q8r64, .rows = rows, .cols = cols, .data = q };
    try gpu.upload(m); // routed to the int8 path
    try gpu.uploadQ8(src);
    const x = try a.alloc(f32, cols);
    for (x) |*v| v.* = rnd.floatNorm(f32);
    const cpu = try a.alloc(f32, rows);
    mat.matvec(m, x, cpu);
    const want = try a.alloc(f32, rows);
    const got = try a.alloc(f32, rows);
    try testing.expect(gpu.matvec(src, x, want));
    try testing.expect(gpu.matvec(m, x, got));
    try testing.expectEqualSlices(f32, want, got);
    for (cpu, got) |c, g| try testing.expectApproxEqAbs(c, g, 1e-3 * @max(1.0, @abs(c)));
    // a row view, and a group mixing q8r64 with a bf16 matrix
    try testing.expect(gpu.matvec(m.rowsView(5, 7), x, got[0..7]));
    try testing.expectEqualSlices(f32, want[5..12], got[0..7]);
    const m2: Mat = .{ .enc = .q8r64, .rows = rows, .cols = cols, .data = try a.dupe(u8, q) };
    const src2: Mat = .{ .enc = .bf16, .rows = rows, .cols = cols, .data = try a.dupe(u8, src.data) };
    try gpu.uploadQ8Many(&.{ m2, src2 });
    try testing.expect(gpu.matvec(m2, x, got));
    try testing.expectEqualSlices(f32, want, got);
    try testing.expect(gpu.matvec(src2, x, got));
    try testing.expectEqualSlices(f32, want, got);
}

test "GPU batched multiply matches matvec per token, bf16, f16 and f32" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x6b1);
    const rnd = prng.random();
    for ([_]Mat.Enc{ .bf16, .f16, .f32 }) |enc| for ([_]usize{ 1, 17, 64, 2048 }) |cols| {
        for ([_]usize{ 3, 1030 }) |rows| {
            for ([_]usize{ 2, 9, 17 }) |n| {
                const x = try a.alloc(f32, n * cols);
                for (x) |*v| v.* = rnd.floatNorm(f32);
                const data = try a.alloc(u8, rows * cols * @as(usize, if (enc == .f32) 4 else 2));
                if (enc == .f32) {
                    for (std.mem.bytesAsSlice(f32, data)) |*v| v.* = rnd.floatNorm(f32);
                } else for (std.mem.bytesAsSlice(u16, data)) |*v| {
                    const f = rnd.floatNorm(f32);
                    v.* = if (enc == .bf16) safetensors.f32ToBf16(f) else @bitCast(@as(f16, @floatCast(f)));
                }
                const m: Mat = .{ .enc = enc, .rows = rows, .cols = cols, .data = data };
                try gpu.upload(m);
                const got = try a.alloc(f32, n * rows);
                @memset(got, std.math.nan(f32));
                try testing.expect(gpu.matmat(m, n, x, got));
                const want = try a.alloc(f32, rows);
                for (0..n) |t| {
                    mat.matvec(m, x[t * cols ..][0..cols], want);
                    for (want, got[t * rows ..][0..rows]) |w, g| try testing.expectApproxEqAbs(w, g, 1e-4 * @max(1.0, @abs(w)));
                }
            }
        }
    };
}

test "tiny Qwen4 with every matrix on the GPU matches the reference" {
    const gpa = testing.allocator;
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(tiny.model);
    var model = try model_zig.Model.init(gpa, &ckpt, tiny.config);
    defer model.deinit();
    var st = try model_zig.State.init(gpa, &model);
    defer st.deinit();

    const s = try offload.upload(gpu, &model, .{ .experts = true, .reserve = 0 });
    try testing.expectEqual(@as(u64, 0), s.skipped_bytes);
    st.gpu = gpu;
    for ([_]@TypeOf(gpu.kind){ .warp, .block }) |kind| {
        gpu.kind = kind;
        st.reset(&model);
        const before = gpu.launches;
        try golden.expectGolden(gpa, &model, &st);
        try testing.expect(gpu.launches > before);

        const ids = [_]u32{ 1, 17, 42 };
        var compact: [ids.len]f32 = undefined;
        const output: model_zig.RestrictedOutput = .{ .ids = &ids, .logits = &compact };
        st.reset(&model);
        const logits = (try model.stepWithOutput(&st, 11, true, output)).?;
        try testing.expectEqual(ids.len, logits.len);
        for (ids, logits) |id, logit| {
            try testing.expectEqual(st.logits[id], logit);
        }
        try testing.expectEqual(@as(u64, 0), gpu.misses);
    }
    try testing.expect(!gpu.failed);
}

test "the tiny model with int8 weights on the GPU stays close to the CPU" {
    const gpa = testing.allocator;
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(tiny.model);
    var model = try model_zig.Model.init(gpa, &ckpt, tiny.config);
    defer model.deinit();
    const s = try offload.upload(gpu, &model, .{ .reserve = 0, .q8 = true });
    try testing.expect(s.q8 and s.skipped_bytes == 0);

    var cpu = try model_zig.State.init(gpa, &model);
    defer cpu.deinit();
    var dev = try model_zig.State.init(gpa, &model);
    defer dev.deinit();
    dev.gpu = gpu;
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, tiny.golden, .{});
    defer parsed.deinit();
    var sum: f64 = 0;
    const toks = parsed.value.object.get("tokens").?.array.items;
    for (toks) |t| {
        const a = (try model.step(&cpu, @intCast(t.integer), true)).?;
        const b = (try model.step(&dev, @intCast(t.integer), true)).?;
        sum += model_zig.kld.kl(a, b);
    }
    try testing.expect(sum / @as(f64, @floatFromInt(toks.len)) < 0.01);
    try testing.expect(!gpu.failed); // (the experts stay on the CPU here, so misses are expected)
}

test "decode on the GPU-resident trunk matches the CPU step" {
    const gpa = testing.allocator;
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(tiny.model);
    var model = try model_zig.Model.init(gpa, &ckpt, tiny.config);
    defer model.deinit();
    const s = try offload.upload(gpu, &model, .{ .reserve = 0 });
    try testing.expectEqual(@as(u64, 0), s.skipped_bytes);
    const dev = try model_zig.devstep.Dev.init(gpa, gpu, &model);
    defer dev.deinit();

    var cpu = try model_zig.State.init(gpa, &model);
    defer cpu.deinit();
    var gst = try model_zig.State.init(gpa, &model);
    defer gst.deinit();
    gst.gpu = gpu;
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, tiny.golden, .{});
    defer parsed.deinit();
    const toks = parsed.value.object.get("tokens").?.array.items;
    try dev.push(&gst);
    gst.dev = dev;
    var worst: f32 = 0;
    for (toks) |t| {
        const a = (try model.step(&cpu, @intCast(t.integer), true)).?;
        const b = (try model.step(&gst, @intCast(t.integer), true)).?;
        for (a, b) |x, y| worst = @max(worst, @abs(x - y) / (1 + @abs(x)));
    }
    try testing.expect(worst < 2e-3);
    // after the first token, segments replay as recorded graphs
    if (gpu.graphs_on) try testing.expect(gpu.replays > 0);
    // the GDN state comes back and the CPU carries on from it
    gst.dev = null;
    try dev.pull(&gst);
    const a = (try model.step(&cpu, 7, true)).?;
    const b = (try model.step(&gst, 7, true)).?;
    for (a, b) |x, y| try testing.expectApproxEqAbs(x, y, 2e-3 * (1 + @abs(x)));
    try testing.expect(!gpu.failed);
}

pub extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
pub extern "c" fn unsetenv(name: [*:0]const u8) c_int;

test "plain greedy decode: GPU argmax gives the full-logits chain's 32 tokens" {
    const gpa = testing.allocator;
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(tiny.model);
    var model = try model_zig.Model.init(gpa, &ckpt, tiny.config);
    defer model.deinit();
    const s = try offload.upload(gpu, &model, .{ .reserve = 0 });
    try testing.expectEqual(@as(u64, 0), s.skipped_bytes);
    const sampler = @import("../text_generation/choosing_words/sampler.zig");
    const prompt = [_]u32{ 11, 22, 33, 44, 55 };
    // Two chains: full rows down + host argmax, vs stepArgmax ids only (4 bytes down).
    var want: [32]u32 = undefined;
    var got: [32]u32 = undefined;
    for ([_]bool{ false, true }) |argmax| {
        const dev = try model_zig.devstep.Dev.init(gpa, gpu, &model);
        defer dev.deinit();
        var st = try model_zig.State.init(gpa, &model);
        defer st.deinit();
        st.gpu = gpu;
        var tok = sampler.argmax((try model.prefill(&st, &prompt, true, null)).?);
        try dev.push(&st);
        st.dev = dev;
        const out = if (argmax) &got else &want;
        out[0] = tok;
        for (out[1..]) |*nx| {
            tok = if (argmax) (try model.stepArgmax(&st, tok)).? else sampler.argmax((try model.step(&st, tok, true)).?);
            nx.* = tok;
        }
        st.dev = null;
        dev.pull(&st) catch {};
    }
    try testing.expectEqualSlices(u32, &want, &got);

    // The session's plain loop takes the same two paths (ZINC_HOST_ARGMAX=1: full rows).
    const Session = @import("../chats/session.zig").Session;
    const dev = try model_zig.devstep.Dev.init(gpa, gpu, &model);
    defer dev.deinit();
    var runs: [2][]u32 = undefined;
    const had_env = debug_env.hostArgmax();
    defer {
        if (!had_env) _ = unsetenv("ZINC_HOST_ARGMAX");
        debug_env.resetForTest();
    }
    for ([_]bool{ false, true }) |host| {
        if (host) {
            _ = setenv("ZINC_HOST_ARGMAX", "1", 1);
        } else {
            _ = unsetenv("ZINC_HOST_ARGMAX");
        }
        debug_env.resetForTest();
        var sess = try Session.init(gpa, &model, null);
        defer sess.deinit();
        sess.st.gpu = gpu;
        sess.st.dev = dev;
        sess.st.trunk = dev;
        runs[@intFromBool(host)] = try sess.generate(gpa, &prompt, 32, null, .{});
    }
    defer gpa.free(runs[0]);
    defer gpa.free(runs[1]);
    try testing.expect(runs[0].len >= 4);
    try testing.expectEqualSlices(u32, runs[0], runs[1]);
    try testing.expectEqualSlices(u32, want[0..runs[0].len], runs[0]);

    // Fallback: the trunk vanishes after the first token (stepArgmax null):
    // full rows from there, same tokens (no stale next_id).
    _ = unsetenv("ZINC_HOST_ARGMAX");
    debug_env.resetForTest();
    {
        const Drop = struct {
            sess: *Session,
            list: std.ArrayList(u32) = .empty,
            fn on(c: *@This(), id: u32) anyerror!void {
                try c.list.append(testing.allocator, id);
                if (c.list.items.len == 1) c.sess.st.dev = null; // no trunk at the first step
            }
        };
        var sess = try Session.init(gpa, &model, null);
        defer sess.deinit();
        sess.st.gpu = gpu;
        sess.st.dev = dev;
        sess.st.trunk = dev;
        var drop: Drop = .{ .sess = &sess };
        defer drop.list.deinit(gpa);
        _ = try sess.generateStream(gpa, &prompt, 32, null, .{}, &drop, Drop.on);
        try testing.expect(drop.list.items.len >= 4);
        try testing.expectEqualSlices(u32, want[0..drop.list.items.len], drop.list.items);
    }
    try testing.expect(!gpu.failed);
}

const attn_dev = @import("../attention/sparse/attn_dev.zig");
pub const Snapshot = @import("../chats/snapshot.zig").Snapshot;

// ---- fork: independent chains of a block on side streams ----

test {
    _ = @import("gpu_memory_test.zig");
    _ = @import("gpu_linear_attention_test.zig");
    _ = @import("gpu_prompt_multiply_test.zig");
    _ = @import("gpu_attention_test.zig");
    _ = @import("gpu_routing_test.zig");
    _ = @import("gpu_fork_test.zig");
    _ = @import("gpu_autotune_test.zig");
    _ = @import("gpu_host_rows_test.zig");
}
