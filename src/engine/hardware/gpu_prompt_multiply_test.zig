//! Matrix times many vectors on the card: prompts, tensor cores, groups.
const std = @import("std");
const mat = @import("cpu/mat.zig");
pub const Gpu = @import("gpu.zig").Gpu;
const gpu_zig = @import("gpu.zig");
const hal = @import("hal.zig");
const safetensors = @import("../../model_files/packages/safetensors.zig");
const gpu_test = @import("gpu_test.zig");
pub const testing = gpu_test.testing;
pub const Mat = gpu_test.Mat;
const gpuOrSkip = gpu_test.gpuOrSkip;
const Q8Oracle = gpu_test.Q8Oracle;
const expectOracle = gpu_test.expectOracle;

test "int8 weights times int8 activations (dp4a) stay within rounding of the CPU" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x6b3);
    const rnd = prng.random();
    gpu.act8 = true;
    for ([_][2]usize{ .{ 3, 256 }, .{ 1030, 2048 }, .{ 64, 8192 } }) |rc| {
        const rows = rc[0];
        const cols = rc[1];
        const raw = try a.alloc(u16, rows * cols);
        for (raw) |*v| v.* = safetensors.f32ToBf16(rnd.floatNorm(f32));
        const m: Mat = .{ .enc = .bf16, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(raw) };
        try gpu.uploadQ8(m);
        const x = try a.alloc(f32, cols);
        for (x) |*v| v.* = rnd.floatNorm(f32);
        const want = try a.alloc(f32, rows);
        mat.matvec(m, x, want);
        var norm: f32 = 0;
        for (want) |v| norm = @max(norm, @abs(v));
        const dx = try gpu.allocF32(cols);
        defer gpu.freeDev(dx);
        const dy = try gpu.allocF32(rows);
        defer gpu.freeDev(dy);
        try gpu.put(dx, x);
        try gpu.quantX(dx, cols);
        try gpu.mvDev(m, dx, dy);
        const got = try a.alloc(f32, rows);
        try gpu.get(got, dy);
        for (want, got) |w, g| try testing.expectApproxEqAbs(w, g, 0.03 * norm);
        // exact oracle: the GPU's own activation codes, weights as uploadQ8 stores them
        const sl = gpu.xslot(dx, cols).?;
        const xqb = try a.alloc(f32, cols / 4);
        try gpu.get(xqb, sl.xq);
        const xq: []const i8 = @ptrCast(xqb);
        const xs = try a.alloc(f32, cols / 64);
        try gpu.get(xs, sl.xs);
        const wb = try Q8Oracle.weightBytes(a, m);
        const rb = Gpu.q8RowBytes(cols);
        for (0..rows) |r| {
            const o = Q8Oracle.dot(wb[r * rb ..][0..rb], xq, xs, cols);
            try expectOracle(got[r], o.v, cols / 64, o.mag);
        }
    }
    try testing.expect(!gpu.failed);
}

test "the int8 prefill GEMM matches the CPU per token, ragged rows and token counts" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    gpu.act8 = true;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x9e3);
    const rnd = prng.random();
    for ([_]usize{ 64, 2048 }) |cols| {
        for ([_]usize{ 3, 70, 1030 }) |rows| {
            const raw = try a.alloc(u16, rows * cols);
            for (raw) |*v| v.* = safetensors.f32ToBf16(rnd.floatNorm(f32));
            const m: Mat = .{ .enc = .bf16, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(raw) };
            try gpu.uploadQ8(m);
            for ([_]usize{ 2, 9, 33, 40, 2049 }) |n| {
                if (n > 40 and cols > 64) continue; // a 2048-token chunk's grid, cheaply
                const x = try a.alloc(f32, n * cols);
                for (x) |*v| v.* = rnd.floatNorm(f32);
                const want = try a.alloc(f32, n * rows);
                for (0..n) |t| mat.matvec(m, x[t * cols ..][0..cols], want[t * rows ..][0..rows]);
                var norm: f32 = 0;
                for (want) |v| norm = @max(norm, @abs(v));
                const dx = try gpu.allocF32(n * cols);
                defer gpu.freeDev(dx);
                const dy = try gpu.allocF32(n * rows);
                defer gpu.freeDev(dy);
                try gpu.put(dx, x);
                gpu.bq_of = @splat(0); // so the oracle below reads only a copy this launch made
                try gpu.mmDev(m, n, dx, dy);
                const got = try a.alloc(f32, n * rows);
                try gpu.get(got, dy);
                for (want, got) |w, g| try testing.expectApproxEqAbs(w, g, 0.03 * norm);
                // exact oracle; small n goes through the skinny kernel (float
                // activations: oracle from x itself), the GEMM quantizes x to bq/bs
                const wb = try Q8Oracle.weightBytes(a, m);
                const rb = Gpu.q8RowBytes(cols);
                if (gpu.bq_of[0] == dx and gpu.bq_of[1] == cols and gpu.bq_of[2] == n and gpu.bq_of[3] == 0) {
                    // the launch quantized x to bq/bs (skinny q8q8 or the GEMM)
                    const xqb = try a.alloc(f32, n * cols / 4);
                    try gpu.get(xqb, gpu.bq);
                    const xq: []const i8 = @ptrCast(xqb);
                    const xs = try a.alloc(f32, n * (cols / 64));
                    try gpu.get(xs, gpu.bs);
                    for (0..n) |t| for (0..rows) |r| {
                        const wrow = wb[r * rb ..][0..rb];
                        // skinny (n <= 16) splits each group into 16-chunks and
                        // warp-trees them; the GEMM sums whole groups in order
                        const o: Q8Oracle.Res = if (n <= 16) Q8Oracle.dotChunks(wrow, xq[t * cols ..][0..cols], xs[t * (cols / 64) ..][0 .. cols / 64], cols, if (rows >= 1024) 32 else 256) else Q8Oracle.dot(wrow, xq[t * cols ..][0..cols], xs[t * (cols / 64) ..][0 .. cols / 64], cols);
                        try expectOracle(got[t * rows + r], o.v, cols / 64, o.mag);
                    };
                } else if (gpu.bq_of[0] == dx and gpu.bq_of[1] == cols and gpu.bq_of[2] == n and gpu.bq_of[3] == 1) {
                    // F16 activations (bf16 tc path): codes are f16 pairs, scale per token
                    const xhb = try a.alloc(f32, n * cols / 2);
                    try gpu.get(xhb, gpu.bq);
                    const xh: []const f16 = @ptrCast(xhb);
                    // F16 activations: the same-chunk float dot over the f16 codes
                    const xf = try a.alloc(f32, n * cols);
                    for (xh, 0..) |h, i| xf[i] = @floatCast(h);
                    for (0..n) |t| for (0..rows) |r| {
                        const o = Q8Oracle.dotF(wb[r * rb ..][0..rb], xf[t * cols ..][0..cols], cols);
                        try expectOracle(got[t * rows + r], o.v, cols / 64, o.mag);
                    };
                } else {
                    // float activations (mmw/mmb_q8): per 16-chunk, wscale * sum(w_i8 * x)
                    for (0..n) |t| for (0..rows) |r| {
                        const o = Q8Oracle.dotF(wb[r * rb ..][0..rb], x[t * cols ..][0..cols], cols);
                        try expectOracle(got[t * rows + r], o.v, cols / 64, o.mag);
                    };
                }
            }
        }
    }
    try testing.expect(!gpu.failed);
}

test "the tensor-core GEMM gives mm_q8q8's floats, ragged rows and token counts" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    gpu.act8 = true;
    defer gpu_zig.tc_off = false;
    const tcf_was = gpu_zig.tcf_off;
    defer gpu_zig.tcf_off = tcf_was;
    gpu_zig.tcf_off = true; // (Vulkan's f16 GEMMs round their operands: the next test)
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls0 = gpu_zig.tc_calls;
    const calls80 = gpu_zig.tc80_calls;
    var prng = std.Random.DefaultPrng.init(0x7c1);
    const rnd = prng.random();
    for ([_][2]usize{ .{ 256, 64 }, .{ 1030, 512 }, .{ 300, 2048 } }) |rc| {
        const rows = rc[0];
        const cols = rc[1];
        const raw = try a.alloc(u16, rows * cols);
        for (raw) |*v| v.* = safetensors.f32ToBf16(rnd.floatNorm(f32));
        const m: Mat = .{ .enc = .bf16, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(raw) };
        try gpu.uploadQ8(m);
        for ([_]usize{ 64, 100, 513 }) |n| {
            const x = try a.alloc(f32, n * cols);
            for (x) |*v| v.* = rnd.floatNorm(f32);
            const dx = try gpu.allocF32(n * cols);
            defer gpu.freeDev(dx);
            const dy = try gpu.allocF32(n * rows);
            defer gpu.freeDev(dy);
            try gpu.put(dx, x);
            var got: [2][]f32 = undefined;
            for (&got, [_]bool{ true, false }) |*g, off| {
                gpu_zig.tc_off = off;
                try gpu.mmDev(m, n, dx, dy);
                g.* = try a.alloc(f32, n * rows);
                try gpu.get(g.*, dy);
            }
            try testing.expectEqualSlices(f32, got[1], got[0]); // bit for bit
        }
    }
    try testing.expect(gpu_zig.tc_calls > calls0 or !gpu.hasTc());
    try testing.expect(gpu_zig.tc80_calls > calls80 or gpu.mod80 == null); // m16n8k32 on cc >= 8.0
    try testing.expect(!gpu.failed);
}

test "a card's own timing picks the tensor cores where it has them, and tc_slow turns to dp4a" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    if (!gpu.hasMma()) return error.SkipZigTest;
    const d = @import("hal.zig").Backend.info().?;
    if (@import("nvidia/tensor_cores.zig").has(d.nameSlice(), d.cc_major * 10 + d.cc_minor)) try testing.expect(try gpu.tcFaster());
    gpu.act8 = true;
    const raw: [512 * 256]u16 = @splat(0x3f00); // 0.5 as BF16; the rows and tokens the GEMM takes at least
    const mb: Mat = .{ .enc = .bf16, .rows = 512, .cols = 256, .data = std.mem.sliceAsBytes(&raw) };
    try gpu.uploadQ8(mb);
    const n = 64;
    const dx = try gpu.allocF32(n * 256);
    defer gpu.freeDev(dx);
    const dy = try gpu.allocF32(n * 512);
    defer gpu.freeDev(dy);
    for ([_]bool{ false, true }) |slow| { // (false first: that this shape takes the GEMM at all)
        gpu.tc_slow = slow;
        const c0 = gpu_zig.tc_calls;
        try gpu.mmDev(mb, n, dx, dy);
        try testing.expectEqual(!slow, gpu_zig.tc_calls > c0);
    }
    try testing.expect(!gpu.failed);
}

test "Vulkan's f16 GEMMs: int8 and q4 weights within f16 rounding of mm_q8q8, any token scale" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    if (!hal.vulkan() or !gpu.coop) return error.SkipZigTest;
    gpu.act8 = true;
    const was = gpu_zig.tcf_off;
    defer gpu_zig.tcf_off = was;
    gpu_zig.tcf_off = false;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0xf16);
    const rnd = prng.random();
    const calls0 = gpu_zig.tcf_calls;
    for ([_]bool{ false, true }) |q4| for ([_][2]usize{ .{ 256, 64 }, .{ 1030, 512 }, .{ 300, 2048 }, .{ 130, 8192 } }) |rc| {
        const rows = rc[0];
        const cols = rc[1];
        const raw = try a.alloc(u16, rows * cols);
        for (raw) |*v| v.* = safetensors.f32ToBf16(rnd.floatNorm(f32) * 0.02);
        const m: Mat = .{ .enc = .bf16, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(raw) };
        if (q4) try gpu.uploadQ4(m) else try gpu.uploadQ8(m);
        for ([_]usize{ 128, 200, 513 }) |n| {
            const x = try a.alloc(f32, n * cols);
            // tokens from 1e-8 to 1e8, far past f16's range at both ends, and all-zero ones
            for (x, 0..) |*v, i| v.* = if (i / cols % 19 == 18) 0 else rnd.floatNorm(f32) * std.math.pow(f32, 10, @floatFromInt(@as(i32, @intCast(i / cols % 17)) - 8));
            const dx = try gpu.allocF32(n * cols);
            defer gpu.freeDev(dx);
            const dy = try gpu.allocF32(n * rows);
            defer gpu.freeDev(dy);
            try gpu.put(dx, x);
            var got: [2][]f32 = undefined;
            for (&got, [_]bool{ false, true }) |*g, off| { // f16 matrices, then the int8 ones
                gpu_zig.tcf_off = off;
                const c0 = gpu_zig.tcf_calls;
                try gpu.mmDev(m, n, dx, dy);
                // (under 16 blocks of 64 rows x 32 tokens, int8 activations as decode's)
                const blocks = (rows + 63) / 64 * ((n + 31) / 32);
                try testing.expectEqual(!off and blocks >= 16, gpu_zig.tcf_calls > c0);
                g.* = try a.alloc(f32, n * rows);
                try gpu.get(g.*, dy);
            }
            for (0..n) |t| {
                var e2: f64 = 0; // a token's error against its outputs, by their own size
                var n2: f64 = 0;
                for (got[0][t * rows ..][0..rows], got[1][t * rows ..][0..rows]) |g, w| {
                    e2 += @as(f64, g - w) * (g - w);
                    n2 += @as(f64, w) * w;
                }
                try testing.expect(@sqrt(e2) <= 1.5e-3 * @sqrt(n2));
            }
        }
    };
    try testing.expect(gpu_zig.tcf_calls > calls0);
    try testing.expect(!gpu.failed);
}

test "bf16 GEMM on the tensor cores: within 2e-3 of |w x| (2-norm) of exact, ragged shapes" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    defer gpu_zig.tc_off = false;
    gpu.bf_tc = true; // (prefill_dev's)
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls0 = gpu_zig.bf80_calls;
    const tcf0 = gpu_zig.tcf_calls;
    var prng = std.Random.DefaultPrng.init(0xbf16);
    const rnd = prng.random();
    for ([_][2]usize{ .{ 32, 64 }, .{ 300, 2048 }, .{ 1030, 512 } }) |rc| {
        const rows = rc[0];
        const cols = rc[1];
        const raw = try a.alloc(u16, rows * cols);
        for (raw) |*v| v.* = safetensors.f32ToBf16(rnd.floatNorm(f32) * 0.02);
        const m: Mat = .{ .enc = .bf16, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(raw) };
        try gpu.upload(m);
        for ([_]usize{ 17, 100, 513 }) |n| {
            const x = try a.alloc(f32, n * cols);
            // rows of very different sizes, with outliers (the F16 copy is scaled a row)
            for (x, 0..) |*v, i| v.* = rnd.floatNorm(f32) * std.math.pow(f32, 10, @floatFromInt(@as(i32, @intCast(i / cols % 9)) - 4)) * @as(f32, if (i % 61 == 0) 40 else 1);
            const dx = try gpu.allocF32(n * cols);
            defer gpu.freeDev(dx);
            const dy = try gpu.allocF32(n * rows);
            defer gpu.freeDev(dy);
            try gpu.put(dx, x);
            var got: [2][]f32 = undefined;
            for (&got, [_]bool{ false, true }) |*g, off| { // the tensor cores, then mm_bf16
                gpu_zig.tc_off = off;
                try gpu.mmDev(m, n, dx, dy);
                g.* = try a.alloc(f32, n * rows);
                try gpu.get(g.*, dy);
            }
            // each output within 2e-3 of the 2-norm of its products (F16 x: ~3e-4 typical),
            // and their RMS within 5e-4; mm_bf16's F32 sums within K 2^-24 of the 1-norm
            var e2: f64 = 0;
            var n2: f64 = 0;
            for (0..n) |t| {
                var r = t % 7; // a seventh of the rows, all tokens
                while (r < rows) : (r += 7) {
                    var s: f64 = 0;
                    var mag: f64 = 0;
                    var sq: f64 = 0;
                    for (0..cols) |j| {
                        const p = @as(f64, safetensors.bf16ToF32(raw[r * cols + j])) * x[t * cols + j];
                        s += p;
                        mag += @abs(p);
                        sq += p * p;
                    }
                    const e = @abs(got[0][t * rows + r] - s);
                    try testing.expect(e <= 2e-3 * @sqrt(sq) + 1e-30);
                    try testing.expect(@abs(got[1][t * rows + r] - s) <= @as(f64, @floatFromInt(cols)) * 0x1p-24 * mag + 1e-30);
                    e2 += e * e;
                    n2 += sq;
                }
            }
            try testing.expect(@sqrt(e2) <= 5e-4 * @sqrt(n2));
        }
    }
    try testing.expect(gpu_zig.bf80_calls > calls0 or gpu.mod80 == null);
    if (hal.vulkan() and gpu.coop and !gpu_zig.tcf_off) try testing.expect(gpu_zig.tcf_calls > tcf0);
    try testing.expect(!gpu.failed);
}

test "mmDevEach failing part way leaves no int8 copy for the next mmDev to reuse" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    _ = try gpu.func("mm_q8q8"); // (not on Metal yet: it would fail before the case tested)
    gpu.act8 = true;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x5e1);
    const rnd = prng.random();
    const rows = 256;
    const cols = 64;
    const n = 128; // enough blocks for the GEMM (its int8 copy)
    const raw = try a.alloc(u16, rows * cols);
    for (raw) |*v| v.* = safetensors.f32ToBf16(rnd.floatNorm(f32));
    const m: Mat = .{ .enc = .bf16, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(raw) };
    try gpu.uploadQ8(m);
    const gone: Mat = .{ .enc = .bf16, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(try a.dupe(u16, raw)) };
    const x = try a.alloc(f32, n * cols);
    var dx: [2]hal.DevPtr = undefined;
    var dy: [2]hal.DevPtr = undefined;
    for (&dx, &dy) |*p, *q| {
        p.* = try gpu.allocF32(n * cols);
        q.* = try gpu.allocF32(n * rows);
    }
    defer for (dx, dy) |p, q| {
        gpu.freeDev(p);
        gpu.freeDev(q);
    };
    for (x) |*v| v.* = rnd.floatNorm(f32);
    try gpu.put(dx[0], x);
    try testing.expectError(error.NotResident, gpu.mmDevEach(&.{ m, gone }, n, dx[0], &.{ dy[0], dy[0] }));
    for (x) |*v| v.* = rnd.floatNorm(f32); // x changes: its int8 copy must be made again
    for (dx) |p| try gpu.put(p, x);
    var got: [2][]f32 = undefined;
    for (&got, dx, dy) |*g, p, q| {
        try gpu.mmDev(m, n, p, q);
        g.* = try a.alloc(f32, n * rows);
        try gpu.get(g.*, q);
    }
    try testing.expectEqualSlices(f32, got[1], got[0]);
}

test "matrices uploaded as a group run as one and match the CPU; ungrouped ones too" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    gpu.act8 = true;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x6a1);
    const rnd = prng.random();
    const cols = 512;
    const heights = [_]usize{ 70, 5, 1030 };
    for (0..2) |grouped| {
        var ms: [heights.len]Mat = undefined;
        for (&ms, heights) |*m, rows| {
            const raw = try a.alloc(u16, rows * cols);
            for (raw) |*v| v.* = safetensors.f32ToBf16(rnd.floatNorm(f32));
            m.* = .{ .enc = .bf16, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(raw) };
        }
        if (grouped == 1) try gpu.uploadQ8Many(&ms) else for (ms) |m| try gpu.uploadQ8(m);
        const x = try a.alloc(f32, cols);
        for (x) |*v| v.* = rnd.floatNorm(f32);
        var total: usize = 0;
        for (heights) |h| total += h;
        const want = try a.alloc(f32, total);
        var at: usize = 0;
        for (ms) |m| {
            mat.matvec(m, x, want[at..][0..m.rows]);
            at += m.rows;
        }
        var norm: f32 = 0;
        for (want) |v| norm = @max(norm, @abs(v));
        const dx = try gpu.allocF32(cols);
        defer gpu.freeDev(dx);
        const dy = try gpu.allocF32(total);
        defer gpu.freeDev(dy);
        try gpu.put(dx, x);
        try gpu.quantX(dx, cols);
        const l0 = gpu.launches;
        try gpu.mvDevMany(&ms, dx, dy);
        try testing.expectEqual(@as(u64, if (grouped == 1) 1 else heights.len), gpu.launches - l0);
        const got = try a.alloc(f32, total);
        try gpu.get(got, dy);
        for (want, got) |w, g| try testing.expectApproxEqAbs(w, g, 0.02 * norm);
        // exact oracle on the GPU's own activation codes (xq/xs made by quantX)
        const sl = gpu.xslot(dx, cols).?;
        const xqb = try a.alloc(f32, cols / 4);
        try gpu.get(xqb, sl.xq);
        const xq: []const i8 = @ptrCast(xqb);
        const xs = try a.alloc(f32, cols / 64);
        try gpu.get(xs, sl.xs);
        var at2: usize = 0;
        for (ms) |m| {
            const wb = try Q8Oracle.weightBytes(a, m);
            const rb = Gpu.q8RowBytes(cols);
            for (0..m.rows) |r| {
                const o = Q8Oracle.dot(wb[r * rb ..][0..rb], xq, xs, cols);
                try expectOracle(got[at2 + r], o.v, cols / 64, o.mag);
            }
            at2 += m.rows;
        }
    }
    try testing.expect(!gpu.failed);
}

test "router and shared scale use one launch and keep the separate projections' bits" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    const cols = 64;
    const rows = 256;
    var prng = std.Random.DefaultPrng.init(0x17d);
    const rnd = prng.random();
    var w: [(rows + 1) * cols]u16 = undefined;
    for (&w) |*v| v.* = safetensors.f32ToBf16(rnd.floatNorm(f32));
    const ms: [2]Mat = .{
        .{ .enc = .bf16, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(w[0 .. rows * cols]) },
        .{ .enc = .bf16, .rows = 1, .cols = cols, .data = std.mem.sliceAsBytes(w[rows * cols ..]) },
    };
    try gpu.uploadMany(&ms);
    const dx = try gpu.allocF32(cols + rows + 1);
    defer gpu.freeDev(dx);
    const dy = dx + cols * 4;
    var x: [cols]f32 = undefined;
    for (&x) |*v| v.* = rnd.floatNorm(f32);
    try gpu.put(dx, &x);
    try gpu.mvDev(ms[0], dx, dy);
    try gpu.mvDev(ms[1], dx, dy + rows * 4);
    var want: [rows + 1]f32 = undefined;
    try gpu.get(&want, dy);
    const launches = gpu.launches;
    try testing.expect(try gpu.mvDevSmallPair(ms, dx, dy));
    try testing.expectEqual(@as(u64, 1), gpu.launches - launches);
    var got: [rows + 1]f32 = undefined;
    try gpu.get(&got, dy);
    try testing.expectEqualSlices(u32, @ptrCast(&want), @ptrCast(&got));
}

test "Vulkan's f16 GEMMs in a whole prefill: the CPU's logits within their rounding" {
    if (!hal.vulkan()) return error.SkipZigTest;
    const mz = @import("../models/qwen4/model.zig");
    const pd = @import("../prompt_processing/prefill_dev.zig");
    const gpa = testing.allocator;
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    const was = gpu_zig.tcf_off;
    defer gpu_zig.tcf_off = was;
    gpu_zig.tcf_off = false;
    var ckpt = mz.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(mz.testdata.model);
    var model = try mz.Model.init(gpa, &ckpt, mz.testdata.config);
    defer model.deinit();
    _ = try mz.offload.upload(gpu, &model, .{ .reserve = 0 });
    const dev = try mz.devstep.Dev.init(gpa, gpu, &model);
    defer dev.deinit();
    dev.xpf_off = true;
    pd.pin = 1024;
    defer pd.pin = null;
    var toks: [2260]u32 = undefined;
    var prng = std.Random.DefaultPrng.init(21);
    for (&toks) |*x| x.* = prng.random().uintLessThan(u32, @intCast(model.cfg.vocab_size));
    const calls0 = gpu_zig.tcf_calls;
    // the worst logit of each length; their median, as the tiny model's near ties (a group,
    // an expert) turn on one weight's last bit
    var worst: [9]f32 = @splat(0);
    for (&worst, 0..) |*w, i| {
        const n = 868 + 174 * i;
        var cpu = try mz.State.init(gpa, &model);
        defer cpu.deinit();
        var g = try mz.State.init(gpa, &model);
        defer g.deinit();
        g.gpu = gpu;
        g.trunk = dev;
        g.prefill_chunk = 1024;
        const want = (try model.prefill(&cpu, toks[0..n], true, null)).?;
        const got = (try model.prefill(&g, toks[0..n], true, null)).?;
        for (want, got) |x, y| w.* = @max(w.*, @abs(x - y));
    }
    if (!gpu_zig.tcf_off) try testing.expect(gpu_zig.tcf_calls > calls0); // (off: the device has none)
    std.mem.sort(f32, &worst, {}, std.sort.asc(f32));
    std.debug.print("f16 prefill: worst logit off by {e:.1} (median of {d} lengths), {e:.1} at most\n", .{ worst[4], worst.len, worst[8] });
    try testing.expect(worst[4] < 8e-3);
}
