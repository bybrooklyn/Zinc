//! What a block drafter's rounds cost and how far its confidence can be trusted, learned over all
//! chats of this program on this PC (ZINC_SPEC_FIT=1). A chat's own numbers (spec.Depth) start
//! over with each chat: the first rounds then trust the drafter's word, which promises more than
//! it holds in the middle, and every round size has its own noisy time. Here one line covers all
//! sizes: ms = a + b rows + c experts read, and each tenth of confidence keeps its share that held.
//! Read by the pick of how many drafts to verify only: the text never changes.
//! ZINC_SPEC_KEEP=1 (serve, with the above): the sums are written to the cache folder every few
//! rounds and read at the next start, one file per card, model and drafter.
const std = @import("std");
const debug_env = @import("debug_env");

const magic = "ZSF1";
const version: u32 = 1;
const values = 9 + 3 + 2 * bins;
const file_len = 8 + 8 * values;
/// Timed rounds between two writes.
const save_every = 64;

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
        if (f == &kept) if (store) |s| {
            unsaved += 1;
            if (unsaved >= save_every) {
                unsaved = 0;
                write(s, f);
            }
        };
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

    /// The learned sums as a file's bytes (the line is solved again from them).
    pub fn encode(f: *const Fit) [file_len]u8 {
        var b: [file_len]u8 = undefined;
        @memcpy(b[0..4], magic);
        std.mem.writeInt(u32, b[4..8], version, .little);
        var at: usize = 8;
        for (f.a[0] ++ f.a[1] ++ f.a[2] ++ f.y ++ f.held ++ f.n) |v| {
            std.mem.writeInt(u64, b[at..][0..8], @bitCast(v), .little);
            at += 8;
        }
        return b;
    }

    /// Null: not this version's file, or a value no rounds could give.
    pub fn decode(b: []const u8) ?Fit {
        if (b.len != file_len or !std.mem.eql(u8, b[0..4], magic) or std.mem.readInt(u32, b[4..8], .little) != version) return null;
        var v: [values]f64 = undefined;
        for (&v, 0..) |*x, i| {
            x.* = @bitCast(std.mem.readInt(u64, b[8 + 8 * i ..][0..8], .little));
            if (!std.math.isFinite(x.*) or x.* < 0 or x.* > 1e15) return null;
        }
        var f: Fit = .{};
        for (0..3) |i| f.a[i] = v[3 * i ..][0..3].*;
        f.y = v[9..12].*;
        f.held = v[12..][0..bins].*;
        f.n = v[12 + bins ..][0..bins].*;
        for (f.held, f.n) |h, n| if (h > n or n > most) return null;
        f.solve();
        return f;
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

/// The file the fit is kept in (null: none). Set before the first round.
pub const Store = struct { io: std.Io, path: []const u8 };
pub var store: ?Store = null;
threadlocal var loaded = false;
threadlocal var unsaved: u32 = 0;

/// The program's fit, null while the switch is off.
pub fn get() ?*Fit {
    if (!(force orelse debug_env.specFit())) return null;
    if (!loaded) if (store) |s| {
        loaded = true;
        read(s, &kept);
    };
    return &kept;
}

fn read(s: Store, f: *Fit) void {
    var b: [file_len + 1]u8 = undefined;
    const got = std.Io.Dir.cwd().readFile(s.io, s.path, &b) catch return;
    f.* = Fit.decode(got) orelse return;
}

fn write(s: Store, f: *const Fit) void {
    std.Io.Dir.cwd().writeFile(s.io, .{ .sub_path = s.path, .data = &f.encode() }) catch {};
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
    const Depth = @import("spec.zig").Depth;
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

test "the fit is read back as it was written, and a file that does not fit is thrown away" {
    var f: Fit = .{};
    for (0..40) |i| f.timed(2 + i % 5, 20 + @as(f64, @floatFromInt(i % 7)), 200 + 10 * i);
    for (0..30) |i| f.observeConf(&.{0.55}, @intFromBool(i % 3 == 0));
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const s: Store = .{ .io = t.io, .path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/fit.bin", .{tmp.sub_path}) };
    var back: Fit = .{};
    read(s, &back); // no file yet
    try t.expectEqual(@as(f64, 0), back.n[5]);
    write(s, &f);
    read(s, &back);
    try t.expectEqualSlices(f64, &f.n, &back.n);
    try t.expectApproxEqAbs(f.baseMs(4), back.baseMs(4), 1e-9);
    var b = f.encode();
    try t.expect(Fit.decode(&b) != null);
    b[4] = 2; // another version
    try t.expect(Fit.decode(&b) == null);
    try t.expect(Fit.decode(b[0 .. b.len - 1]) == null);
    b = f.encode();
    std.mem.writeInt(u64, b[8..16], @bitCast(std.math.nan(f64)), .little);
    try t.expect(Fit.decode(&b) == null);
}
