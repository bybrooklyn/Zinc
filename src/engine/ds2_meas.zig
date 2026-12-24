//! Measuring only (never for dev): what sharing the dice would do for DSpine2's drafts, and a round's parts.
const std = @import("std");
const sampler = @import("../tok/sampler.zig");

pub const B = 7;
pub const cand = 1024;
/// The last draft's candidates: scores and ids a row, and its tokens.
pub var on = false; // ZINC_DICE=1
pub var n: usize = 0;
pub var sc: [B * cand]f32 = undefined;
pub var id: [B * cand]f32 = undefined;
pub var tok: [B]u32 = undefined;

const Sum = struct { n: f64 = 0, now: f64 = 0, coupled: f64 = 0, drawn: f64 = 0, best: f64 = 0, hit: f64 = 0 };
pub var sums: [B]Sum = @splat(.{});
/// ns a round: before it (the last round's end to this one's start), draft, the big model, the rest.
pub var ns: [4]u64 = @splat(0);
pub var rounds: u64 = 0;
pub var hist: [9][9]u32 = @splat(@splat(0)); // rounds by drafts checked and accepted (any drafter)

pub fn round(drafted: usize, accepted: usize) void {
    hist[@min(8, drafted)][@min(8, accepted)] += 1;
}
pub var last_end: u64 = 0;

/// The target's row for draft i (reached: the drafts before it held), the drafted token and what was chosen.
pub fn note(params: sampler.SampleParams, logits: []const f32, i: usize, x: u32) void {
    if (!on or i >= n or x != tok[i] or params.temperature <= 0) return;
    const a = std.heap.c_allocator;
    var p: std.ArrayList(sampler.Candidate) = .empty;
    defer p.deinit(a);
    const pm = sampler.weights(a, logits, params, &p) catch return;
    // the drafter's own distribution, cut like the target's
    var q: std.ArrayList(sampler.Candidate) = .empty;
    defer q.deinit(a);
    var own: [cand]f32 = undefined;
    for (&own, sc[i * cand ..][0..cand], id[i * cand ..][0..cand]) |*o, s, d| o.* = if (@as(i32, @bitCast(d)) < 0) -std.math.inf(f32) else s;
    const qm = sampler.weights(a, &own, params, &q) catch return;
    if (!(pm > 0) or !(qm > 0)) return;
    for (p.items) |*c| c.p /= pm;
    for (q.items) |*c| {
        c.p /= qm;
        c.id = @bitCast(@as(i32, @bitCast(id[i * cand + c.id])));
    }
    const s = &sums[i];
    s.n += 1;
    s.best += p.items[0].p;
    for (p.items) |c| if (c.id == x) {
        s.now += c.p;
    };
    for (p.items) |c| {
        const qx = for (q.items) |d| {
            if (d.id == c.id) break d.p;
        } else continue;
        s.drawn += @min(c.p, qx);
        // the same noise on both: P(both take c) = 1 / sum over y of max(p_y / p_c, q_y / q_c)
        var t: f64 = 0;
        for (p.items) |y| {
            const qy = for (q.items) |d| {
                if (d.id == y.id) break d.p;
            } else 0;
            t += @max(y.p / c.p, qy / qx);
        }
        for (q.items) |d| {
            const both = for (p.items) |y| {
                if (y.id == d.id) break true;
            } else false;
            if (!both) t += d.p / qx;
        }
        s.coupled += 1 / t;
    }
}

pub fn tell(at: usize) void {
    if (rounds > 0) {
        const r: f64 = @floatFromInt(rounds);
        std.debug.print("parts at {d}: {d} rounds, ms before {d:.2} draft {d:.2} model {d:.2} rest {d:.2}\n", .{ at, rounds, @as(f64, @floatFromInt(ns[0])) / 1e6 / r, @as(f64, @floatFromInt(ns[1])) / 1e6 / r, @as(f64, @floatFromInt(ns[2])) / 1e6 / r, @as(f64, @floatFromInt(ns[3])) / 1e6 / r });
    }
    ns = @splat(0);
    rounds = 0;
    if (sums[0].n > 0) {
        std.debug.print("dice at {d}:", .{at});
        for (sums) |s| std.debug.print(" {d:.0}:{d:.3}:{d:.3}:{d:.3}:{d:.3}", .{ s.n, s.now, s.coupled, s.drawn, s.best });
        std.debug.print("\n", .{});
    }
    sums = @splat(.{});
}
