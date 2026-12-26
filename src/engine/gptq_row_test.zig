//! The experts file's row trellises out of GPTQ: what is written decodes to what was chosen, on every kernel.
const std = @import("std");
const t = std.testing;
const mz = @import("model.zig");
const row = @import("gptq_row.zig");
const gl = @import("gptq_layer.zig");
const bpx = @import("bpx.zig");
const xmat = @import("xmat.zig");
const rot = @import("rot.zig");
const tiny = @import("testdata.zig");
const kern = @import("../cpu/kern.zig");

fn skip() error{SkipZigTest} {
    return @import("../testkit.zig").skip("the encoders need AVX-512", .{});
}

test "a matrix in tcq3r and tcq4: tiles and scales decode to w - e, with tokens and without, below BP3's and Q4's error" {
    if (!row.ok) return skip();
    const gpa = t.allocator;
    const rows = 48;
    const d = 256;
    const n = 300;
    var prng = std.Random.DefaultPrng.init(12);
    const r = prng.random();
    const w = try gpa.alloc(f32, rows * d);
    defer gpa.free(w);
    for (w) |*v| v.* = r.floatNorm(f32) * 0.03;
    @memset(w[5 * d ..][0..128], 0); // a row of zeros
    const x = try gpa.alloc(f32, n * d);
    defer gpa.free(x);
    for (0..n) |i| { // columns that go together, so that feedback has something to do
        var run: f32 = 0;
        for (x[i * d ..][0..d]) |*v| {
            run = 0.8 * run + r.floatNorm(f32);
            v.* = run;
        }
    }
    const avg = try gl.avgRows(gpa, null, x, d);
    defer gpa.free(avg);
    const e = try gpa.alloc(f32, rows * d);
    defer gpa.free(e);
    const codes = try gpa.alloc(u8, rows * d);
    defer gpa.free(codes);
    const f16s = try gpa.alloc(f16, rows * d / 128);
    defer gpa.free(f16s);
    for ([_][2]bpx.Kind{ .{ .tcq3r, .bp3 }, .{ .tcq4, .q4 } }) |pair| {
        const kind = pair[0];
        const tiles = try gpa.alloc(u8, rows / 8 * d / 128 * kind.tileBytes());
        defer gpa.free(tiles);
        @memset(tiles, 0xAA);
        var sc: [rows * d / 128]u16 = undefined;
        for ([_]usize{ n, 0 }) |toks| {
            const s = try row.quantX(gpa, kind, rows, d, w, x[0 .. toks * d], toks, avg, .{}, e, tiles, &sc);
            const m = xmat.XMat.init(kind, rows, d, tiles.ptr, &sc);
            var got: [d]u8 = undefined;
            for (0..rows) |i| {
                m.rowCodes(i, &got);
                for (0..d) |j| {
                    const bits = m.scaleAt(i, j / 128) & @as(u16, if (kind == .tcq3r) 0x7FE0 else 0xFFFF);
                    const q = @as(f32, @as(f16, @bitCast(bits))) * (@as(f32, @floatFromInt(got[j])) - kind.zp());
                    try t.expectApproxEqAbs(w[i * d + j] - q, e[i * d + j], 1e-8);
                }
            }
            if (toks == 0) continue;
            const grid = try gl.quantW(gpa, .gptq, pair[1].format(), rows, d, w, x, n, avg, .{}, e, codes, f16s);
            try t.expect(s[1] < 0.75 * grid[1]);
        }
        try kernels(kind, rows, d, tiles, &sc, r);
    }
}

/// The scalar reference and this CPU's kernels on the same tiles, one and several tokens: the same bits.
fn kernels(kind: bpx.Kind, comptime rows: usize, comptime d: usize, tiles: []u8, sc: []u16, r: std.Random) !void {
    const N = 3;
    var aq: [N][d]i8 align(64) = undefined;
    var sum: [N][d / 64]i32 = undefined;
    var as: [N][d / 64]f32 = undefined;
    var ref: [N][rows]f32 = undefined;
    var got: [N][rows]f32 = undefined;
    const m = xmat.XMat.init(kind, rows, d, tiles.ptr, sc.ptr);
    var ap: [N][*]const i8 = undefined;
    var sp: [N][*]const i32 = undefined;
    var fp: [N][*]const f32 = undefined;
    var yp: [N][*]f32 = undefined;
    for (0..N) |k| {
        for (&aq[k]) |*v| v.* = @intCast(r.intRangeAtMost(i32, -127, 127));
        for (0..d / 64) |b| {
            sum[k][b] = 0;
            for (aq[k][b * 64 ..][0..64]) |v| sum[k][b] += v;
            as[k][b] = 0.001 + r.float(f32) * 0.01;
        }
        if (kind == .tcq3r) xmat.zinc_gemv_tcq3r_oracle(&m.asTcq3r(), &aq[k], &sum[k], &as[k], &ref[k]) else xmat.zinc_gemv_tcq4_oracle(&m.asTcq4(), &aq[k], &sum[k], &as[k], &ref[k]);
        ap[k] = &aq[k];
        sp[k] = &sum[k];
        fp[k] = &as[k];
        yp[k] = &got[k];
    }
    try t.expect(!kern.slowKind(kern.active(), kind)); // a kernel of its own, not the reference again
    for (0..N) |k| {
        xmat.gemv(&m, ap[k], sp[k], fp[k], yp[k]);
        try t.expectEqualSlices(u32, @ptrCast(&ref[k]), @ptrCast(&got[k]));
    }
    @memset(std.mem.sliceAsBytes(&got), 0xAA);
    xmat.gemm(&m, &ap, &sp, &fp, &yp);
    for (0..N) |k| try t.expectEqualSlices(u32, @ptrCast(&ref[k]), @ptrCast(&got[k]));
}

test "zn quant's walk writes a file of tcq3r over tcq4: the same bytes streamed and in memory, and closer to BF16 than BP3 over Q4" {
    if (!row.ok) return skip();
    const gpa = t.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = try std.mem.replaceOwned(u8, a, tiny.config, "\"hidden_size\": 48", "\"hidden_size\": 128");
    cfg = try std.mem.replaceOwned(u8, a, cfg, "\"moe_intermediate_size\": 20", "\"moe_intermediate_size\": 128");
    var ck = mz.Checkpoint.init(gpa);
    defer ck.deinit();
    try ck.addSafetensors(try @import("determinism_test.zig").widen(a));
    var model = try mz.Model.init(gpa, &ck, cfg);
    defer model.deinit();
    var prng = std.Random.DefaultPrng.init(0x3c);
    var ids: [700]u32 = undefined;
    for (&ids) |*v| v.* = prng.random().uintLessThan(u32, @intCast(model.cfg.vocab_size));
    var st = try mz.State.init(gpa, &model);
    defer st.deinit();
    st.bf16_experts = true;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const o: gl.Options = .{ .window = 256, .chunk = 100, .rot_seed = rot.default_seed };
    var os = o;
    os.stream_dir = try std.fmt.allocPrint(a, "{s}/s", .{db[0..try tmp.dir.realPath(t.io, &db)]});
    var err: [2][2]f64 = undefined;
    for ([_][2]bpx.Kind{ .{ .tcq3r, .tcq4 }, .{ .bp3, .q4 } }, &err) |k, *out| {
        var l = bpx.Layout.forModel(&model);
        l.plan = .uniform(k[0], k[1]);
        const b = try a.alignedAlloc(u8, .@"64", l.fileBytes());
        @memset(b, 0);
        var sink: bpx.MemSink = .{ .bytes = b };
        const tot = try gl.fill(gpa, null, &model, &st, &ids, o, .{ .bpx = l }, &sink, null);
        out.* = .{ tot.gate_up.err, tot.down.err };
        if (k[0] != .tcq3r) continue;
        const b2 = try a.alignedAlloc(u8, .@"64", l.fileBytes());
        @memset(b2, 0);
        var sink2: bpx.MemSink = .{ .bytes = b2 };
        _ = try gl.fill(gpa, null, &model, &st, &ids, os, .{ .bpx = l }, &sink2, null);
        try t.expectEqualSlices(u8, b, b2);
        var awq = o;
        awq.awq = true; // the trellises have only their own GPTQ
        try t.expectError(error.TcqNeedsGptq, gl.fill(gpa, null, &model, &st, &ids, awq, .{ .bpx = l }, &sink, null));
        try bpx.attach(&model, b);
        for (model.layers) |*y| for (y.moe.bp.?.gu, y.moe.bp.?.dn) |g, dn| {
            try t.expectEqual(k[0], g.kind);
            try t.expectEqual(k[1], dn.kind);
        };
    }
    try t.expect(err[0][0] < 0.75 * err[1][0]);
    try t.expect(err[0][1] < 0.75 * err[1][1]);
}
