//! What a block drafter's rounds cost and how far its confidence can be trusted, learned over all
//! chats of this program on this PC (ZINC_SPEC_FIT=0: not). A chat's own numbers (spec.Depth) start
//! over with each chat: the first rounds then trust the drafter's word, which promises more than
//! it holds in the middle, and every round size has its own noisy time. Here one line covers all
//! sizes: ms = a + b rows + c experts read, and each tenth of confidence keeps its share that held.
//! Read by the pick of how many drafts to verify only: the text never changes.
const std = @import("std");
const debug_env = @import("debug_env");

const bins = 10;
/// Rounds until an old one counts half; draws a tenth remembers.
const half = 128.0;
const most = 200.0;
/// The line before any round, and how many rounds' worth it weighs in each term.
const first = [3]f64{ 11.7, 1.5, 0.028 };
const weight = [3]f64{ 1, 20, 2e5 };

pub const Fit = struct {
    /// Decayed sums of the rounds alone: v v' and v ms, v = (1, rows, experts).
    a: [3][3]f64 = @splat(@splat(0)),
    y: [3]f64 = @splat(0),
    line: [3]f64 = first,
    seen: [66]u8 = @splat(0),
    held: [bins]f64 = @splat(0),
    n: [bins]f64 = @splat(0),

    /// A round of `rows` that read `experts` took ms, its drafts not counted.
    pub fn timed(f: *Fit, rows: usize, ms: f64, experts: usize) void {
        if (rows == 0 or rows >= f.seen.len) return;
        f.seen[rows] +|= 1;
        if (f.seen[rows] == 1) return; // (it also made its buffers)
        const v = [3]f64{ 1, @floatFromInt(rows), @floatFromInt(experts) };
        const keep = comptime std.math.pow(f64, 0.5, 1.0 / half);
        for (0..3) |i| {
            for (0..3) |j| f.a[i][j] = keep * f.a[i][j] + v[i] * v[j];
            f.y[i] = keep * f.y[i] + v[i] * ms;
        }
        f.solve();
    }

    /// Least squares with the first line as a prior; no term below what a round can cost.
    fn solve(f: *Fit) void {
        var m = f.a;
        var y = f.y;
        for (0..3) |i| {
            m[i][i] += weight[i];
            y[i] += weight[i] * first[i];
        }
        for (0..3) |i| for (i + 1..3) |r| { // (positive definite: no pivoting)
            const q = m[r][i] / m[i][i];
            for (i..3) |c| m[r][c] -= q * m[i][c];
            y[r] -= q * y[i];
        };
        var x: [3]f64 = undefined;
        var i: usize = 3;
        while (i > 0) {
            i -= 1;
            x[i] = y[i];
            for (i + 1..3) |c| x[i] -= m[i][c] * x[c];
            x[i] /= m[i][i];
        }
        for (&f.line, x, [3]f64{ 1, 0, 0.005 }) |*l, v, low| l.* = if (std.math.isFinite(v)) @max(low, v) else return;
    }

    /// ms of a round of `rows` less its experts, and of one expert.
    pub fn baseMs(f: *const Fit, rows: usize) f64 {
        return f.line[0] + f.line[1] * @as(f64, @floatFromInt(rows));
    }

    pub fn expertMs(f: *const Fit) f64 {
        return f.line[2];
    }

    /// A round's drafts by confidence, `accepted` of them held (the first that did not counts too).
    pub fn observeConf(f: *Fit, conf: []const f32, accepted: usize) void {
        for (conf[0..@min(conf.len, accepted + 1)], 0..) |c, i| {
            const b = bin(c);
            if (f.n[b] >= most) {
                f.held[b] *= (most - 1) / most;
                f.n[b] = most - 1;
            }
            f.n[b] += 1;
            f.held[b] += @floatFromInt(@intFromBool(i < accepted));
        }
    }

    /// The share of drafts as sure as c that held; the drafter's word until some were seen.
    pub fn accept(f: *const Fit, c: f32) f64 {
        const b = bin(c);
        return (f.held[b] + 4 * @as(f64, c)) / (f.n[b] + 4);
    }

    fn bin(c: f32) usize {
        return @min(bins - 1, @as(usize, @intFromFloat(@max(0, c) * bins)));
    }
};

/// Tests.
pub var force: ?bool = null;
/// The decode loop's thread learns and reads; another loop has its own.
threadlocal var kept: Fit = .{};

/// The program's fit, null where the switch turns it off.
pub fn get() ?*Fit {
    return if (force orelse debug_env.specFit()) &kept else null;
}

const t = std.testing;

test "the line of the rounds seen is found from any sizes, and an odd one moves it little" {
    var f: Fit = .{};
    var prng = std.Random.DefaultPrng.init(3);
    const r = prng.random();
    for (0..600) |_| {
        const n = 2 + r.uintLessThan(usize, 7);
        const x = 60 * n + r.uintLessThan(usize, 300);
        f.timed(n, 6 + 2 * @as(f64, @floatFromInt(n)) + 0.02 * @as(f64, @floatFromInt(x)), x);
    }
    try t.expectApproxEqAbs(0.02, f.expertMs(), 0.002);
    try t.expectApproxEqAbs(6 + 2 * 5.0, f.baseMs(5), 0.6);
    const was = f.baseMs(5) + 400 * f.expertMs();
    f.timed(5, 200, 400);
    try t.expect(f.baseMs(5) + 400 * f.expertMs() < was + 6);
}

test "before any round the line is the first one, and a confidence is the drafter's word" {
    var f: Fit = .{};
    try t.expectApproxEqAbs(first[0] + 3 * first[1], f.baseMs(3), 1e-9);
    try t.expectApproxEqAbs(0.55, f.accept(0.55), 1e-6);
    // drafts it calls 0.55 hold one time in three
    for (0..90) |i| f.observeConf(&.{0.55}, @intFromBool(i % 3 == 0));
    try t.expectApproxEqAbs(0.34, f.accept(0.55), 0.02);
    try t.expectApproxEqAbs(0.95, f.accept(0.95), 1e-6); // the others keep theirs
}

test "the pick asks the fit when it is on, for a block drafter only" {
    const Depth = @import("speculative_decoding/spec.zig").Depth;
    force = true;
    defer force = null;
    defer kept = .{};
    kept = .{};
    var d: Depth = .{ .fixed_draft = true };
    for (0..90) |i| d.observeConf(&.{0.55}, @intFromBool(i % 3 == 0));
    d.timed(5, 40 * std.time.ns_per_ms, 0, 0, 300);
    d.timed(5, 40 * std.time.ns_per_ms, 0, 0, 300);
    try t.expect(kept.a[0][0] > 0);
    const next: Depth = .{ .fixed_draft = true }; // another chat knows it from the start
    try t.expectApproxEqAbs(0.34, next.confAccept(0, 0.55), 0.02);
    force = false;
    try t.expectApproxEqAbs(0.55, next.confAccept(0, 0.55), 1e-6);
    force = true;
    const other: Depth = .{};
    try t.expectApproxEqAbs(other.p[0], other.confAccept(0, 0.55), 1e-6);
}

test "the fit is on for a block drafter unless ZINC_SPEC_FIT=0" {
    const Depth = @import("speculative_decoding/spec.zig").Depth;
    const env = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, over: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const was = std.c.getenv("ZINC_SPEC_FIT");
    defer {
        _ = if (was) |v| env.setenv("ZINC_SPEC_FIT", v, 1) else env.unsetenv("ZINC_SPEC_FIT");
        debug_env.resetForTest();
    }
    const d: Depth = .{ .fixed_draft = true };
    _ = env.unsetenv("ZINC_SPEC_FIT");
    debug_env.resetForTest();
    try t.expect(d.fitted() != null);
    try t.expect((Depth{}).fitted() == null); // (the MTP head's: its own numbers)
    _ = env.setenv("ZINC_SPEC_FIT", "0", 1);
    debug_env.resetForTest();
    try t.expect(d.fitted() == null);
}
