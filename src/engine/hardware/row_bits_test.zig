//! One token at a time and several rows at once on the processor: the same bits. How many rows a round
//! has follows from measured times, so otherwise the text a chat gets would follow from them too.
const std = @import("std");
const testing = std.testing;
const mat = @import("cpu/mat.zig");
const matmat = @import("cpu/matmat.zig");
const batch = @import("../text_generation/many_chats/batch.zig");
const prefill = @import("../prompt_processing/prefill.zig");
const model_zig = @import("../models/qwen4/model.zig");
const Pool = @import("cpu/pool.zig").Pool;
const State = model_zig.State;

fn differ(a: []const f32, b: []const f32) usize {
    var n: usize = 0;
    for (a, b) |x, y| n += @intFromBool(@as(u32, @bitCast(x)) != @as(u32, @bitCast(y)));
    return n;
}

test "row bits: a matrix times one row or several, in every encoding" {
    const gpa = testing.allocator;
    const pool = try Pool.create(gpa, testing.io, 3);
    defer pool.destroy();
    var prng = std.Random.DefaultPrng.init(11);
    const rnd = prng.random();
    var bad: usize = 0;
    // the router, a GDN gate, a stream's weights, and lengths that are no whole vector
    for ([_][2]usize{ .{ 256, 2048 }, .{ 32, 2048 }, .{ 4, 8192 }, .{ 13, 17 }, .{ 7, 131 } }) |s| for (std.enums.values(mat.Mat.Enc)) |enc| {
        const C = s[1];
        if (enc == .q8r64 and C % 64 != 0) continue;
        const stride = if (enc == .q8r64) mat.q8RowBytes(C) else C * @as(usize, if (enc == .f32) 4 else 2);
        const data = try gpa.alignedAlloc(u8, .@"64", s[0] * stride);
        defer gpa.free(data);
        for (0..s[0]) |r| {
            const d = data[r * stride ..][0..stride];
            switch (enc) {
                .f32 => for (0..C) |i| std.mem.writeInt(u32, d[4 * i ..][0..4], @bitCast(rnd.floatNorm(f32)), .little),
                .bf16 => for (0..C) |i| std.mem.writeInt(u16, d[2 * i ..][0..2], @truncate(@as(u32, @bitCast(rnd.floatNorm(f32))) >> 16), .little),
                .f16 => for (0..C) |i| std.mem.writeInt(u16, d[2 * i ..][0..2], @bitCast(@as(f16, @floatCast(rnd.floatNorm(f32)))), .little),
                .q8r64 => {
                    for (d[0..C]) |*b| b.* = rnd.int(u8);
                    for (0..C / 64) |g| std.mem.writeInt(u16, d[C + 2 * g ..][0..2], @bitCast(@as(f16, 0.01) + @as(f16, @floatCast(rnd.float(f32)))), .little);
                },
            }
        }
        const m: mat.Mat = .{ .enc = enc, .rows = s[0], .cols = C, .data = data };
        const n = 5;
        const x = try gpa.alloc(f32, n * C);
        defer gpa.free(x);
        for (x) |*v| v.* = rnd.floatNorm(f32);
        const one = try gpa.alloc(f32, n * s[0]);
        defer gpa.free(one);
        const all = try gpa.alloc(f32, n * s[0]);
        defer gpa.free(all);
        for (0..n) |t| mat.matvec(m, x[t * C ..][0..C], one[t * s[0] ..][0..s[0]]);
        matmat.run(pool, .{ .m = m }, n, x, all);
        const k = differ(one, all);
        if (k > 0) std.debug.print("{t} {d}x{d}: {d} of {d} numbers differ\n", .{ enc, s[0], C, k, one.len });
        bad += k;
    };
    try testing.expectEqual(@as(usize, 0), bad);
}

test "row bits: the tokens of a round, a prompt and single steps" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(model_zig.testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, model_zig.testdata.config);
    defer model.deinit();
    const pool = try Pool.create(gpa, testing.io, 3);
    defer pool.destroy();
    const V = model.cfg.vocab_size;
    var toks: [40]u32 = undefined;
    for (&toks, 0..) |*t, i| t.* = @intCast((i * 37 + 11) % V);
    const one = try gpa.alloc(f32, toks.len * V);
    defer gpa.free(one);
    const got = try gpa.alloc(f32, toks.len * V);
    defer gpa.free(got);
    {
        var st = try State.init(gpa, &model);
        defer st.deinit();
        st.pool = pool;
        for (toks, 0..) |t, i| @memcpy(one[i * V ..][0..V], (try model.step(&st, t, true)).?);
    }
    var bad: usize = 0;
    for ([_]bool{ false, true }) |whole| for ([_]usize{ 1, 2, 3, 5, 20 }) |k| {
        var st = try State.init(gpa, &model);
        defer st.deinit();
        st.pool = pool;
        var sc = try batch.Scratch.init(gpa, &model, k);
        defer sc.deinit();
        var at: usize = 0;
        while (at < toks.len) {
            const n = @min(k, toks.len - at);
            if (whole) try prefill.run(&model, &st, toks[at..][0..n], n, got[at * V ..][0 .. n * V], null, null) else try batch.round(&model, &sc, &.{.{ .st = &st, .tokens = toks[at..][0..n] }}, got[at * V ..][0 .. n * V], null);
            at += n;
        }
        const d = differ(one, got);
        if (d > 0) std.debug.print("{s} of {d}: {d} of {d} logits differ from single steps\n", .{ if (whole) "prompt pieces" else "rounds", k, d, one.len });
        bad += d;
    };
    try testing.expectEqual(@as(usize, 0), bad);
}
