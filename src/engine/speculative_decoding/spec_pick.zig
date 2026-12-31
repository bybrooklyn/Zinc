//! Which drafts a round verifies (EVICT, arXiv 2605.00342; EcoSpec, 2607.12696). A round's
//! CPU cost grows with the distinct experts its rows route to, not with its rows: each
//! prefix pair (ka of the first branch, kb of the second) is priced by the experts its
//! nodes are guessed to add (spec_route.Table; resident and cached ones cost nothing; a
//! node overlapping the set so far adds little), and the pair with the most expected
//! tokens per ms wins. Fewer or other drafts only: the chances of the reply stay the model's
//! as long as no drawn token has a say in whether its own position is verified (Model.drawn).
const std = @import("std");
const cost = @import("spec_cost.zig");
const sr = @import("spec_route.zig");

pub const max_layers = 64;
const Set = [max_layers][4]u64;

pub const Model = struct {
    L: usize,
    k: usize,
    log: *const sr.Log, // free(li, e)
    table: *const sr.Table,
    pair: bool = false, // table keyed by (prev, token)
    pa: []const f64, // per position acceptance, first branch
    pb: []const f64, // second
    base: []const f64, // [rows] ms of a round less its routed experts
    expert_ms: f64, // one CPU expert read
    ratio: f64 = 1, // actual / guessed distinct
    miss: f64 = 1, // share of routed experts not in VRAM (an unknown token's)
    beta: f64 = 0.6, // unknown tokens' overlap (spec_cost.Costs.beta)
    recall: f64 = 1, // share of a row's experts its guess holds: the rest priced as unknown
    /// The first branch's drafts were drawn, not the likeliest (spec.Dice). Whether position j
    /// is in the round may then depend on drafts 0..j-1 only: the chain ends at the first
    /// length that pays no better than the one before it, and a second branch trims nothing.
    drawn: bool = false,
};

pub const Pick = struct { ka: usize, kb: usize, guess: f64 };

pub fn rows(ka: usize, kb: usize) usize {
    if (kb == 0) return ka + 1;
    if (ka == 0) return kb + 1;
    return ka + kb + 2;
}

/// Guessed experts token adds as the j-th row of its path (set updated).
fn add(m: *const Model, set: *Set, prev: u32, token: u32, j: usize) f64 {
    const g = m.table.get(sr.keyOf(prev, token, m.pair));
    const jf: f64 = @floatFromInt(j);
    const kf: f64 = @floatFromInt(m.k);
    const unknown = kf * m.miss * (std.math.pow(f64, jf + 1, m.beta) - std.math.pow(f64, jf, m.beta));
    var n: f64 = 0;
    for (0..m.L) |li| {
        if (m.log.xc) |x| if (x.resident(li)) continue;
        const p = if (g) |e| e[li * m.k ..][0..m.k] else null;
        if (p == null or p.?[0] == sr.none) {
            n += unknown;
            continue;
        }
        n += (1 - m.recall) * unknown;
        for (p.?) |e| {
            if (m.log.free(li, e)) continue;
            const bit = @as(u64, 1) << @intCast(e % 64);
            if (set[li][e / 64] & bit != 0) continue;
            set[li][e / 64] |= bit;
            n += m.recall;
        }
    }
    return n;
}

/// The best (ka, kb) for root (after prev), first branch a, second b; ka >= min_a, kb >= min_b.
pub fn choose(m: *const Model, prev: u32, root: u32, a: []const u32, b: []const u32, min_a: usize, min_b: usize) Pick {
    std.debug.assert(m.L <= max_layers and min_a <= a.len and min_b <= b.len and rows(a.len, b.len) < m.base.len);
    var sa: Set = undefined;
    for (sa[0..m.L]) |*s| s.* = @splat(0);
    var da = add(m, &sa, prev, root, 0);
    var best: Pick = .{ .ka = a.len, .kb = 0, .guess = 0 };
    const falls = m.drawn and b.len == 0;
    const least = if (m.drawn and b.len > 0) a.len else min_a;
    var top: f64 = -1;
    for (0..a.len + 1) |ka| {
        if (ka > 0) da += add(m, &sa, if (ka == 1) root else a[ka - 2], a[ka - 1], ka);
        var sb = sa;
        var d = da;
        for (0..b.len + 1) |kb| {
            // B alone is a chain from the root; beside A its root row repeats A's
            if (kb > 0) d += add(m, &sb, if (kb == 1) root else b[kb - 2], b[kb - 1], kb);
            if (ka < least or kb < min_b) continue;
            const t = if (kb == 0) cost.chainTokens(m.pa, ka) else if (ka == 0) cost.chainTokens(m.pb, kb) else cost.treeTokens(m.pa, ka, m.pb, kb);
            const v = t / (m.base[rows(ka, kb)] + m.expert_ms * m.ratio * d);
            if (v > top) {
                top = v;
                best = .{ .ka = ka, .kb = kb, .guess = d };
            } else if (falls) return best; // looking further would read the draft at ka
        }
    }
    return best;
}

const tt = std.testing;

test "choose: drops drafts that bring new experts, keeps ones that reuse the set" {
    const gpa = tt.allocator;
    var log = try sr.Log.init(gpa, 2, 64, 2, 1);
    defer log.deinit(gpa);
    var t = try sr.Table.init(gpa, 2, 2, 6);
    defer t.deinit(gpa);
    const r = &[_]u16{ 1, 2, 3, 4 };
    const far = &[_]u16{ 10, 11, 12, 13 };
    const far2 = &[_]u16{ 20, 21, 22, 23 };
    t.learn(100, r); // root
    t.learn(101, r); // reuses the root's experts
    t.learn(102, far);
    t.learn(103, far2);
    const base = [_]f64{ 0, 10, 10.5, 11, 11.5, 12, 12.5 };
    var m: Model = .{ .L = 2, .k = 2, .log = &log, .table = &t, .pa = &.{0.5}, .pb = &.{0.5}, .base = &base, .expert_ms = 2 };
    // a = [reuse, far]: the far one adds 4 experts (8 ms) for 0.25 tokens
    var p = choose(&m, 0, 100, &.{ 101, 102 }, &.{}, 0, 0);
    try tt.expectEqual(1, p.ka);
    try tt.expectEqual(4, p.guess);
    // cheap experts: both
    m.expert_ms = 0.01;
    p = choose(&m, 0, 100, &.{ 101, 102 }, &.{}, 0, 0);
    try tt.expectEqual(2, p.ka);
    // two branches: the second's node that reuses wins over a far first branch
    m.expert_ms = 2;
    p = choose(&m, 0, 100, &.{103}, &.{101}, 0, 0);
    try tt.expect(p.ka == 0 and p.kb == 1);
    // a probe keeps the first branch whole
    p = choose(&m, 0, 100, &.{ 101, 102 }, &.{}, 2, 0);
    try tt.expectEqual(2, p.ka);
    // per-draft acceptance (confidence): an unsure draft is cut where a sure one is kept
    m.expert_ms = 0.3;
    m.pa = &.{ 0.9, 0.9 };
    try tt.expectEqual(2, choose(&m, 0, 100, &.{ 101, 102 }, &.{}, 0, 0).ka);
    m.pa = &.{ 0.9, 0.05 };
    try tt.expectEqual(1, choose(&m, 0, 100, &.{ 101, 102 }, &.{}, 0, 0).ka);
    m.expert_ms = 2;
    m.pa = &.{0.5};
    // unknown tokens: the n^beta prior
    p = choose(&m, 0, 999, &.{998}, &.{}, 0, 0);
    try tt.expectApproxEqAbs(2 * (2 + 2 * (std.math.pow(f64, 2, 0.6) - 1)), p.guess, 1e-9);
}

/// What position `j` of a round comes out as: the drafts are drawn from q, position i is
/// checked against draft i (sampler.verifySampled), a position past the round is drawn anew.
fn emitted(m: Model, p: [3]f64, q: [3]f64, conf: bool) [3]f64 {
    var rest: f64 = 0; // q above p: what a rejection is redrawn over
    var left: [3]f64 = undefined;
    for (&left, p, q) |*r, x, y| {
        r.* = @max(0, x - y);
        rest += r.*;
    }
    var out: [3]f64 = @splat(0);
    for (0..3) |x0| for (0..3) |x1| {
        var pa = [2]f64{ 0.3, 0.3 };
        if (conf) pa = .{ q[x0], q[x1] };
        var model = m;
        model.pa = &pa;
        const ka = choose(&model, 0, 100, &.{ @intCast(x0), @intCast(x1) }, &.{}, 0, 0).ka;
        const w = q[x0] * q[x1];
        for (&out, 0..) |*o, t| {
            if (ka == 0) {
                o.* += w * p[t]; // not in this round: the next one's own draw
                continue;
            }
            const keep = @min(1, p[x1] / q[x1]);
            o.* += w * ((if (t == x1) keep else 0) + (1 - keep) * left[t] / rest);
        }
    };
    return out;
}

test "choose: drawn drafts leave the next position's chances as they are" {
    const gpa = tt.allocator;
    var log = try sr.Log.init(gpa, 1, 64, 2, 1);
    defer log.deinit(gpa);
    var t = try sr.Table.init(gpa, 1, 2, 6);
    defer t.deinit(gpa);
    t.learn(100, &.{ 1, 2 }); // the root
    t.learn(0, &.{ 10, 11 });
    t.learn(1, &.{ 20, 21 });
    t.learn(2, &.{ 1, 2 }); // free: the root's
    const base = [_]f64{ 0, 10, 10, 10 };
    const p = [3]f64{ 0.5, 0.3, 0.2 };
    const q = [3]f64{ 0.2, 0.2, 0.6 };
    var m: Model = .{ .L = 1, .k = 2, .log = &log, .table = &t, .pa = &.{0.3}, .pb = &.{0.3}, .base = &base, .expert_ms = 3, .drawn = true };
    for ([_]bool{ false, true }) |conf| for (emitted(m, p, q, conf), p) |got, want| try tt.expectApproxEqAbs(want, got, 1e-9);
    // the best length of all would not: it reads the draft it may then leave out
    m.drawn = false;
    var off: f64 = 0;
    for (emitted(m, p, q, false), p) |got, want| off = @max(off, @abs(got - want));
    try tt.expect(off > 0.01);
}
