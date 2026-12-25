//! ZINC_ROUND_TOPK=1: a round's rows of logits stay in VRAM. The card finds each row's best 32
//! (k_df_topk) and only those come down, 4 KB a row in place of a megabyte that the CPU then
//! scans. The token drawn is the whole row's, draw for draw: the row itself is fetched where 32
//! are not enough (many of them barred just now) or not what they seem (a NaN, an infinity).
//! For a chat alone, with no grammar, no penalties by count and top_k from 1 to 32, or greedy.
const std = @import("std");
const Scheduler = @import("scheduler.zig").Scheduler;
const Ticket = @import("lane.zig").Ticket;
const debug_env = @import("debug_env");
const sampler = @import("../tok/sampler.zig");
const dash = @import("../tok/dash.zig");
const verify_dev = @import("../engine/verify_dev.zig");

/// Tests; else ZINC_ROUND_TOPK.
pub var force: ?bool = null;
/// Rows drawn from their best 32 so far, and rows fetched after all (tests).
pub var short: usize = 0;
pub var whole: usize = 0;

/// Whether t's round can do without its rows.
pub fn fits(s: *const Scheduler, t: *const Ticket) bool {
    if (!(force orelse debug_env.roundTopk())) return false;
    const p = t.params;
    if (p.temperature > 0 and (p.top_k == 0 or p.top_k > verify_dev.top_k or p.top_k >= s.model.cfg.vocab_size)) return false;
    if (t.constraint != null or s.slots.settings.output != null or p.weighs()) return false;
    const o = t.rd.?.opts orelse return true;
    return o.drafter.rows == null and (o.alt == null or o.alt.?.rows == null);
}

/// Scheduler.verify of row i of the round that just ran, `draft` the token after it there.
pub fn verify(s: *Scheduler, t: *Ticket, i: usize, draft: ?u32) !u32 {
    if (t.think) |*k| if (k.forcing()) return s.choose(t, 0); // nothing to sample
    const d = s.bd.?.d;
    var buf: [verify_dev.top_k]sampler.Candidate = undefined;
    if (best(t.params, &t.counts, verify_dev.top(d, i), &buf)) |top| {
        short += 1;
        return s.choose(t, try sampler.verifyTop(s.gpa, top, t.params, draft, t.prng.random()));
    }
    whole += 1;
    const row = t.rd.?.logits[0..s.model.cfg.vocab_size];
    try verify_dev.rowTo(d, i, row);
    return s.verify(t, row, draft);
}

/// The row's best tokens that may come now, best first; null: they do not settle the draw.
fn best(p: sampler.SampleParams, counts: *const sampler.Counts, x: verify_dev.Top, buf: *[verify_dev.top_k]sampler.Candidate) ?[]const sampler.Candidate {
    const had = sampler.mergeTop(x.vals, x.ids, buf);
    if (had == 0 or !std.math.isFinite(buf[0].p)) return null;
    const off = p.barred(counts);
    var n: usize = 0;
    for (buf[0..had]) |c| {
        if (dash.has(off, c.id)) continue;
        buf[n] = c;
        n += 1;
    }
    const need = if (p.temperature > 0) p.top_k else 1;
    return if (n >= need or (had < buf.len and n > 0)) buf[0..n] else null;
}

test "a row's best 32 settle a draw unless too many of them are barred, or none is a number" {
    const none = std.math.maxInt(u32);
    defer dash.set(&.{}, &.{}, none, none);
    var vals: [40]f32 = undefined;
    var ids: [40]u32 = undefined;
    for (&vals, &ids, 0..) |*v, *id, i| {
        v.* = @floatFromInt(100 - i);
        id.* = @intCast(2 * i);
    }
    var bar: [13]u32 = undefined;
    for (&bar, 0..) |*b, i| b.* = @intCast(2 * i);
    const counts: sampler.Counts = .{};
    const p: sampler.SampleParams = .{ .temperature = 1, .top_k = 20, .no_dash = true };
    var buf: [verify_dev.top_k]sampler.Candidate = undefined;
    dash.set(bar[0..12], &.{}, none, none);
    const a = best(p, &counts, .{ .vals = &vals, .ids = &ids }, &buf).?;
    try std.testing.expectEqual(@as(usize, 20), a.len);
    try std.testing.expectEqual(@as(u32, 24), a[0].id);
    dash.set(&bar, &.{}, none, none);
    try std.testing.expectEqual(null, best(p, &counts, .{ .vals = &vals, .ids = &ids }, &buf)); // 19 left, and more below
    try std.testing.expect(best(p, &counts, .{ .vals = vals[0..30], .ids = ids[0..30] }, &buf) != null); // the row has no more
    try std.testing.expect(best(.{ .temperature = 0, .no_dash = true }, &counts, .{ .vals = &vals, .ids = &ids }, &buf) != null);
    vals[3] = std.math.inf(f32);
    try std.testing.expectEqual(null, best(p, &counts, .{ .vals = &vals, .ids = &ids }, &buf));
    try std.testing.expectEqual(null, best(p, &counts, .{ .vals = &.{ -std.math.inf(f32), std.math.nan(f32) }, .ids = &.{ 0, 1 } }, &buf));
}
