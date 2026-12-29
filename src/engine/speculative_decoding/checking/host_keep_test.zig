//! host_keep.zig on the tiny model: a round cut back at any row leaves the state that its kept tokens leave one after
//! another, bit for bit, wherever the round starts in an index group and in every K/V format.
const std = @import("std");
const testing = std.testing;
const engine = @import("../../models/qwen4/model.zig");
const KvCodec = @import("../../models/qwen4/state.zig").KvCodec;
const Snapshot = @import("../../chats/snapshot.zig").Snapshot;
const gdn_round = @import("../../attention/linear/gdn_round.zig");
const host_keep = @import("host_keep.zig");
const bpx = @import("../../experts/loading/bpx.zig");
const rt = @import("../../experts/loading/rot_test.zig");

/// The tiny model with bitplane experts (a file's), as the real one runs.
const Rig = struct {
    arena: std.heap.ArenaAllocator,
    ckpt: engine.Checkpoint,
    model: engine.Model,
    pool: *engine.Pool,

    fn init(r: *Rig) !void {
        const gpa = testing.allocator;
        r.arena = .init(gpa);
        errdefer r.arena.deinit();
        const a = r.arena.allocator();
        r.ckpt = engine.Checkpoint.init(gpa);
        errdefer r.ckpt.deinit();
        try r.ckpt.addSafetensors(try rt.widen(a));
        r.model = try engine.Model.init(gpa, &r.ckpt, try rt.wideConfig(a));
        errdefer r.model.deinit();
        const bytes = try a.alignedAlloc(u8, .fromByteUnits(4096), bpx.Layout.forModel(&r.model).fileBytes());
        var sink: bpx.MemSink = .{ .bytes = bytes };
        _ = try bpx.fillRot(gpa, null, &r.model, null, @import("../../experts/loading/rot.zig").default_seed, false, &sink, null);
        try bpx.attach(&r.model, bytes);
        r.pool = try engine.Pool.create(gpa, testing.io, 5);
    }

    fn deinit(r: *Rig) void {
        r.pool.destroy();
        r.model.deinit();
        r.ckpt.deinit();
        r.arena.deinit();
    }
};

fn same(a: *engine.State, b: *engine.State) !void {
    try testing.expectEqual(a.pos, b.pos);
    for (a.layers, b.layers) |*la, *lb| {
        if (la.attn) |*x| {
            const y = &lb.attn.?;
            for (x.tables(), y.tables()) |r, s| {
                try testing.expectEqual(r.len, s.len);
                for (0..r.len) |t| try testing.expectEqualSlices(u8, r.row(t), s.row(t));
            }
            try testing.expectEqual(x.tail_n, y.tail_n);
            if (x.tail_n > 0) try testing.expectEqualSlices(i64, &x.tail_pos3, &y.tail_pos3);
            try bits(x.tail, y.tail);
        }
        if (la.ple) |*x| {
            const y = &lb.ple.?;
            try testing.expectEqualSlices(u32, x.hist, y.hist);
            try testing.expectEqual(x.next, y.next);
            try bits(x.ring, y.ring);
        }
        if (la.gdn) |*x| {
            try bits(x.s, lb.gdn.?.s);
            try bits(x.hist, lb.gdn.?.hist);
        }
    }
    try bits(a.streams, b.streams);
    try bits(a.x, b.x);
}

fn bits(x: []const f32, y: []const f32) !void {
    try testing.expectEqualSlices(u32, @ptrCast(x), @ptrCast(y));
}

test "a round on the processor cut back at any row: the state of its kept tokens one by one, bit for bit" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const m = &rig.model;
    const V = m.cfg.vocab_size;
    const W = m.cfg.hidden_size * m.cfg.hc_count;
    var frames: usize = 1 << 20;
    for ([_]KvCodec{ .bf16, .nvfp4 }) |codec| for (0..m.cfg.idx_group + 1) |o| for (2..7) |len| for (1..len) |n| {
        var sts: [2]engine.State = undefined;
        for (&sts) |*st| {
            st.* = try engine.State.init(gpa, m);
            st.kv_codec = codec;
            st.pool = rig.pool;
            for (0..8 + o) |t| _ = try m.step(st, @intCast(31 + 7 * t), false);
        }
        defer for (&sts) |*st| st.deinit();
        for (sts[0].layers) |*l| if (l.ple) |p| {
            frames = @min(frames, p.ring.len / W);
        };
        const toks = [_]u32{ 17, 250, 99, 4, 201, 8 };
        const logits = try gpa.alloc(f32, len * V);
        defer gpa.free(logits);
        var snap = try Snapshot.initGdn(gpa, &sts[0], false);
        defer snap.deinit();
        var rd: ?gdn_round.Round = null;
        defer if (rd) |*r| r.deinit();
        try snap.save(&sts[0]);
        try gdn_round.beginChain(&rd, gpa, m, &sts[0], len);
        try m.decodeBatchStreams(&sts[0], toks[0..len], logits, null);
        sts[0].gdn_round = null;
        const did = host_keep.keep(m, &sts[0], &snap, &rd.?, toks[0..len], n);
        try testing.expectEqual(len <= frames, did); // (a longer round has overwritten a kept row's frame: the caller's old way)
        if (!did) continue;
        for (toks[0..n]) |t| _ = try m.step(&sts[1], t, false);
        try same(&sts[0], &sts[1]);
        // and both go on alike
        const a = try gpa.dupe(f32, (try m.step(&sts[0], 9, true)).?);
        defer gpa.free(a);
        try bits(a, (try m.step(&sts[1], 9, true)).?);
    };
    try testing.expect(frames >= 2);
}

test "a round on the processor gives each row the bits of a step of its own" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const m = &rig.model;
    const V = m.cfg.vocab_size;
    var a = try engine.State.init(gpa, m);
    defer a.deinit();
    var b = try engine.State.init(gpa, m);
    defer b.deinit();
    a.pool = rig.pool;
    b.pool = rig.pool;
    for (0..11) |t| for ([_]*engine.State{ &a, &b }) |st| {
        _ = try m.step(st, @intCast(31 + 7 * t), false);
    };
    const toks = [_]u32{ 17, 250, 99, 4, 201, 8 };
    var logits: [toks.len * 320]f32 = undefined;
    var rd: ?gdn_round.Round = null;
    defer if (rd) |*r| r.deinit();
    try gdn_round.beginChain(&rd, gpa, m, &a, toks.len);
    try m.decodeBatchStreams(&a, &toks, logits[0 .. toks.len * V], null);
    a.gdn_round = null;
    gdn_round.commitChain(&rd.?, m, &a, toks.len);
    for (toks, 0..) |t, i| try bits((try m.step(&b, t, true)).?, logits[i * V ..][0..V]);
    try same(&a, &b);
}
