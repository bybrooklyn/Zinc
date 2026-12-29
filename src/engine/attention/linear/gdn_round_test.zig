//! gdn_round on the tiny model's first GDN layer: a pass over chains and trees gives
//! sequential decoding's outputs to the bit and leaves the base state alone; a commit of
//! any kept prefix gives its state to the bit.
const std = @import("std");
const testing = std.testing;
const gdn = @import("gdn.zig");
const Round = @import("gdn_round.zig").Round;
const model_zig = @import("../../models/qwen4/model.zig");
const tiny = @import("../../../tests/testdata.zig");

const round_mod = @import("gdn_round.zig");

fn fill(a: std.mem.Allocator, r: std.Random, n: usize, s: f32) ![]f32 {
    const v = try a.alloc(f32, n);
    for (v) |*x| x.* = (r.float(f32) * 2 - 1) * s;
    return v;
}

test "forState refuses past max_layers" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(tiny.model);
    var model = try model_zig.Model.init(gpa, &ckpt, tiny.config);
    defer model.deinit();
    const St = struct { layers: [257]struct { gdn: ?gdn.GdnState } };
    var st: St = .{ .layers = @splat(.{ .gdn = null }) };
    try testing.expectError(error.TooManyLayers, Round.forState(gpa, &model.cfg, &st, 16));
}

test "a round's pass and commit through GDN give sequential decoding's numbers, bit for bit" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(tiny.model);
    var model = try model_zig.Model.init(gpa, &ckpt, tiny.config);
    defer model.deinit();
    const c = &model.cfg;
    const li = for (model.layers, 0..) |l, i| (if (l.gdn != null) break i) else unreachable;
    const g = &model.layers[li].gdn.?;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x9d17);
    const rnd = prng.random();
    const nv = c.num_v_heads;
    const vd = nv * c.v_head_dim;
    const cd = 2 * c.num_k_heads * c.k_head_dim + vd;
    const ns = nv * c.k_head_dim * c.v_head_dim;
    const nh = (c.conv_kernel - 1) * cd;
    const shapes = [_][]const usize{ &.{1}, &.{2}, &.{5}, &.{ 3, 3 }, &.{ 4, 1, 2 }, &.{ 2, 5, 1, 3 } };
    for (shapes) |segs| {
        var n: usize = 0;
        for (segs) |l| n += l;
        var r = try Round.init(gpa, c, &.{true}, n);
        defer r.deinit();
        const base: gdn.GdnState = .{ .s = try fill(a, rnd, ns, 0.3), .hist = try fill(a, rnd, nh, 1) };
        const raw = try fill(a, rnd, n * cd, 1);
        const z = try fill(a, rnd, n * vd, 1);
        const ga = try fill(a, rnd, n * nv, 1);
        const gb = try fill(a, rnd, n * nv, 1);
        const o = try a.alloc(f32, n * vd);
        const keep_s = try a.dupe(f32, base.s);
        const keep_h = try a.dupe(f32, base.hist);
        try r.begin(segs);
        r.pass(c, null, 0, g, &base, raw, z, ga, gb, o);
        try testing.expectEqualSlices(f32, keep_s, base.s);
        try testing.expectEqualSlices(f32, keep_h, base.hist);
        const qkv = try a.alloc(f32, cd);
        const want = try a.alloc(f32, vd);
        var o0: usize = 0;
        for (segs, 0..) |len, si| {
            // each branch token by token from the base; its outputs, then each prefix's state
            var seq: gdn.GdnState = .{ .s = try a.dupe(f32, base.s), .hist = try a.dupe(f32, base.hist) };
            for (o0..o0 + len) |t| {
                gdn.core(c, null, g, &seq, raw[t * cd ..][0..cd], z[t * vd ..][0..vd], ga[t * nv ..][0..nv], gb[t * nv ..][0..nv], qkv, want);
                try testing.expectEqualSlices(u32, @ptrCast(want), @ptrCast(o[t * vd ..][0..vd]));
                const kept = t - o0 + 1;
                var st = [_]struct { gdn: ?gdn.GdnState }{.{ .gdn = .{ .s = try a.dupe(f32, base.s), .hist = try a.dupe(f32, base.hist) } }};
                r.commit(c, null, model.layers[li .. li + 1], &st, si, kept, qkv, try a.alloc(f32, vd));
                try testing.expectEqualSlices(u32, @ptrCast(seq.s), @ptrCast(st[0].gdn.?.s));
                try testing.expectEqualSlices(u32, @ptrCast(seq.hist), @ptrCast(st[0].gdn.?.hist));
            }
            o0 += len;
        }
    }
}

test "round begin refuses over-cap and over-segment rounds; empty begin is a no-op round" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(tiny.model);
    var model = try model_zig.Model.init(gpa, &ckpt, tiny.config);
    defer model.deinit();
    const c = &model.cfg;
    var r = try Round.init(gpa, c, &.{ true, false }, 4);
    defer r.deinit();
    try testing.expectEqual(@as(usize, 4), r.cap);
    try testing.expect(r.layers[1] == null); // non-GDN layer holds no rows
    try testing.expectError(error.RoundTooBig, r.begin(&.{5}));
    try testing.expectError(error.RoundTooBig, r.begin(&.{ 1, 1, 1, 1, 1 })); // 5 rows over a cap of 4 too
    var segs9: [9]usize = @splat(1);
    try testing.expectError(error.RoundTooBig, r.begin(&segs9)); // 9 segments > max_segs (8)
    try r.begin(&.{ 2, 2 }); // exactly at cap
    try testing.expectEqual(@as(usize, 4), r.n);
    try testing.expectEqual(@as(usize, 2), r.n_segs);
    try r.begin(&.{}); // empty round
    try testing.expectEqual(@as(usize, 0), r.n);
    try testing.expectEqual(@as(usize, 0), r.n_segs);
}

test "old(): the snap override wins over the env, and the env is read once" {
    const saved = round_mod.snap;
    defer round_mod.snap = saved;
    round_mod.snap = true;
    try testing.expect(round_mod.old());
    round_mod.snap = false;
    try testing.expect(!round_mod.old());
    round_mod.snap = null; // env path: this process has no ZINC_GDN_SNAP set by the harness
    try testing.expectEqual(std.c.getenv("ZINC_GDN_SNAP") != null, round_mod.old());
}

test "beginChain grows the slot round and points st at it" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(tiny.model);
    var model = try model_zig.Model.init(gpa, &ckpt, tiny.config);
    defer model.deinit();
    var st = try model_zig.State.init(gpa, &model);
    defer st.deinit();
    var slot: ?round_mod.Round = null;
    defer if (slot) |*r| r.deinit();
    try round_mod.beginChain(&slot, gpa, &model, &st, 3);
    try testing.expect(slot != null);
    try testing.expect(st.gdn_round == &slot.?);
    try testing.expect(slot.?.cap >= 16); // grown to at least the floor
    try testing.expectEqual(@as(usize, 3), slot.?.n);
    try testing.expectEqual(@as(usize, 1), slot.?.n_segs);
    const cap0 = slot.?.cap;
    try round_mod.beginChain(&slot, gpa, &model, &st, 2); // smaller: reused, not regrown
    try testing.expectEqual(cap0, slot.?.cap);
    try round_mod.beginChain(&slot, gpa, &model, &st, cap0 + 1); // bigger: regrown
    try testing.expect(slot.?.cap >= cap0 + 1);
    try testing.expectEqual(@as(usize, cap0 + 1), slot.?.n);
}
