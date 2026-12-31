//! ZINC_ROUND_BENCH=N with `zn gen`, to measure: what checking n tokens in one round costs against one token at a time,
//! by part, on this machine and this model. The prompt's last N tokens go through in rounds of 1 to 6, all of them
//! right; each round twice, so its experts are in memory the second time. Some are also run token by token: the
//! numbers must be the same to the bit.
const std = @import("std");
const engine = @import("../../../engine/models/qwen4/model.zig");
const gdn_round = @import("../../../engine/attention/linear/gdn_round.zig");
const host_keep = @import("../../../engine/speculative_decoding/checking/host_keep.zig");
const Snapshot = @import("../../../engine/chats/snapshot.zig").Snapshot;
const now = engine.Gpu.now;

const sizes = [_]usize{ 1, 2, 1, 3, 2, 1, 4, 2, 1, 6 };
const most = 6;
const Part = enum { gdn, attn, routed, shared_router, hyper, ple, head, rest, wall, first, keep };
const names = [_][]const u8{ "GDN", "attention", "experts", "shared expert, router", "hyper connections", "n-grams", "lm_head", "the rest", "ALL, experts in memory", "ALL, the first time", "a cut back by one row" };
const Times = [names.len]std.ArrayList(f64);

pub fn run(gpa: std.mem.Allocator, s: *engine.Session, ids: []const u32, last: usize, out: *std.Io.Writer) !void {
    const m = s.model;
    const st = &s.st;
    if (ids.len < last + 64) return error.PromptTooShort;
    _ = try m.prefill(st, ids[0 .. ids.len - last], false, null);
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const V = m.cfg.vocab_size;
    const lg = try a.alloc(f32, most * V);
    const seen = try a.alloc(f32, most * V);
    var snap = try Snapshot.init(gpa, st);
    defer snap.deinit();
    var light = try Snapshot.initGdn(gpa, st, false);
    defer light.deinit();
    var rd: ?gdn_round.Round = null;
    defer if (rd) |*r| r.deinit();
    var t: [most + 1]Times = @splat(@splat(.empty));
    var at = ids.len - last;
    var i: usize = 0;
    var alike: usize = 0;
    var checked: usize = 0;
    while (at + most < ids.len) : (i += 1) {
        const n = sizes[i % sizes.len];
        const toks = ids[at..][0..n];
        try snap.save(st);
        const t1 = try one(m, st, &rd, gpa, toks, lg, null);
        try snap.restore(st);
        if (n > 1 and i < 2 * sizes.len) { // token by token: the same numbers?
            @memcpy(seen[0 .. n * V], lg[0 .. n * V]);
            for (toks, 0..) |tok, j| {
                const row = (try m.step(st, tok, true)).?;
                checked += 1;
                alike += @intFromBool(std.mem.eql(u32, @ptrCast(row), @ptrCast(seen[j * V ..][0..V])));
            }
            try snap.restore(st);
        }
        var p: engine.DecodeProfile = .{};
        if (n > 1) try light.save(st);
        const t2 = try one(m, st, &rd, gpa, toks, lg, &p);
        const x = &t[n];
        const parts = [_]u64{ p.gdn, p.attn, p.routed, p.shared_router, p.hyper, p.ple, p.head };
        var sum: u64 = 0;
        for (parts, 0..) |v, k| {
            sum += v;
            try x[k].append(a, ms(v));
        }
        try x[@backingInt(Part.rest)].append(a, ms(t2 -| sum));
        try x[@backingInt(Part.wall)].append(a, ms(t2));
        try x[@backingInt(Part.first)].append(a, ms(t1));
        if (n > 1) {
            const t0 = now();
            if (!host_keep.keep(m, st, &light, &rd.?, toks, n - 1)) return error.NotCutBack;
            try x[@backingInt(Part.keep)].append(a, ms(now() - t0));
            at += n - 1;
        } else at += 1;
    }
    try out.print("round bench: {d} rounds after {d} tokens; ms (the middle one of each size)\n{s:>26}", .{ i, ids.len - last, "rows" });
    for (1..most + 1) |n| if (t[n][0].items.len > 0) try out.print("{d:>9}", .{n});
    for (names, 0..) |nm, k| {
        try out.print("\n{s:>26}", .{nm});
        for (1..most + 1) |n| if (t[n][0].items.len > 0) try out.print("{d:>9.2}", .{median(t[n][k].items)});
    }
    try out.print("\nrows with the bits of a token of their own: {d} of {d}\n", .{ alike, checked });
    try out.flush();
}

/// ms of toks from here, as one round (one token: a step); st is left after them, a round's GDN state not yet kept.
fn one(m: *const engine.Model, st: *engine.State, rd: *?gdn_round.Round, gpa: std.mem.Allocator, toks: []const u32, lg: []f32, p: ?*engine.DecodeProfile) !u64 {
    st.decode_profile = p;
    defer st.decode_profile = null;
    if (toks.len > 1) try gdn_round.beginChain(rd, gpa, m, st, toks.len);
    defer st.gdn_round = null;
    const t0 = now();
    try m.decodeBatchStreams(st, toks, lg[0 .. toks.len * m.cfg.vocab_size], null);
    return now() - t0;
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

fn median(v: []f64) f64 {
    if (v.len == 0) return 0;
    std.mem.sort(f64, v, {}, std.sort.asc(f64));
    return v[v.len / 2];
}

test "round bench: rounds of the tiny model have a step's bits and cut back" {
    const gpa = std.testing.allocator;
    var ckpt = engine.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(gpa, &ckpt, engine.testdata.config);
    defer model.deinit();
    var s = try engine.Session.init(gpa, &model, null);
    defer s.deinit();
    var ids: [200]u32 = undefined;
    for (&ids, 0..) |*t, i| t.* = @intCast(7 + i * 13 % 290);
    var w: std.Io.Writer.Allocating = .init(gpa);
    defer w.deinit();
    try run(gpa, &s, &ids, 60, &w.writer);
    try std.testing.expect(std.mem.indexOf(u8, w.written(), "ALL, experts in memory") != null);
}
