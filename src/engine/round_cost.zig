//! What a drafted round costs on the processor with experts as pages of the model's file: a time by its rows, and each
//! expert it reads from the drive on top. Both are fitted over the rounds of all sizes together (a Kalman filter: the
//! start values count until rounds outweigh them, and old rounds fade). A round's bare time is no price: the first rounds
//! after a prompt read many experts, whatever their size, and a size that ran only then would look dear for good.
const std = @import("std");

pub const RoundCost = struct {
    /// ms of one row, of each further row, of an expert read from the drive.
    x: [3]f64 = .{ 57, 16, 0.6 },
    p: [3][3]f64 = .{ .{ 64, 0, 0 }, .{ 0, 200, 0 }, .{ 0, 0, 0.04 } },
    /// Experts a row reads, of the last few rounds.
    reads: f64 = 5,
    seen: bool = false,

    const drift = [3]f64{ 0.25, 0.1, 1e-4 }; // a round's: the clock, the context, the drive
    const noise = 100.0; // (10 ms)^2
    const reads_noise = 0.25; // ms an expert: a round that read much says less of its rows

    /// A round of `rows` took `ms` and read `reads` experts (null: not known).
    pub fn observe(c: *RoundCost, rows: usize, ms: f64, reads: ?f64) void {
        const n: f64 = @floatFromInt(rows);
        if (reads) |r| {
            c.reads += (if (c.seen) @as(f64, 0.3) else 1) * (r / n - c.reads);
            c.seen = true;
        }
        const e = reads orelse c.reads * n;
        const h = [3]f64{ 1, n - 1, e };
        for (0..3) |i| c.p[i][i] += drift[i];
        var ph: [3]f64 = undefined;
        for (&ph, c.p) |*o, row| o.* = row[0] * h[0] + row[1] * h[1] + row[2] * h[2];
        const s = ph[0] * h[0] + ph[1] * h[1] + ph[2] * h[2] + noise + (reads_noise * e) * (reads_noise * e);
        const far = 3 * @sqrt(s); // (one stall is no trend)
        const off = std.math.clamp(ms - c.of(rows, e), -far, far);
        for (0..3) |i| {
            c.x[i] += ph[i] / s * off;
            for (0..3) |j| c.p[i][j] -= ph[i] * ph[j] / s;
        }
        for (&c.x, [3]f64{ 0.01, 0, 0.05 }) |*v, least| v.* = @max(v.*, least);
    }

    fn of(c: *const RoundCost, rows: usize, reads: f64) f64 {
        return c.base(rows) + c.x[2] * reads;
    }

    /// ms of a round of `rows` that reads no expert.
    pub fn base(c: *const RoundCost, rows: usize) f64 {
        return c.x[0] + c.x[1] * @as(f64, @floatFromInt(rows -| 1));
    }

    /// ms of the next round of `rows`, its rows reading as many as the last rounds' did.
    pub fn next(c: *const RoundCost, rows: usize) f64 {
        return c.of(rows, c.reads * @as(f64, @floatFromInt(rows)));
    }
};

const t = std.testing;

test "a size that ran only while memory was cold is priced by its rows, not by what it read" {
    var c: RoundCost = .{};
    var prng = std.Random.DefaultPrng.init(5);
    const r = prng.random();
    for (0..100) |i| {
        const n: usize = if (i < 3) 2 else if (i % 4 == 0) 1 else 4; // two rows: only in the first rounds
        const f: f64 = @floatFromInt(n);
        const reads = @round(f * (4 + 36 * @exp(-@as(f64, @floatFromInt(i)) / 4)));
        c.observe(n, 54 + 20 * (f - 1) + 0.8 * reads + 8 * (r.float(f64) - 0.5), reads);
    }
    try t.expectApproxEqAbs(54 + 20 + 0.8 * 8, c.next(2), 6);
    try t.expectApproxEqAbs(54, c.base(1), 5);
    try t.expectApproxEqAbs(0.8, c.x[2], 0.15);
    // memory goes cold again: more rows, more to read
    const warm = c.next(4) - c.next(1);
    for (0..4) |_| c.observe(4, 54 + 60 + 0.8 * 100, 100);
    try t.expect(c.next(4) - c.next(1) > warm + 25);
}

test "one stall moves the price a little, a slower clock moves it for good" {
    var c: RoundCost = .{};
    for (0..40) |i| c.observe(1 + i % 3, 57 + 16 * @as(f64, @floatFromInt(i % 3)), 0);
    const was = c.next(2);
    c.observe(2, 2000, 0);
    try t.expect(c.next(2) < was + 20);
    for (0..60) |i| c.observe(1 + i % 3, 1.2 * (57 + 16 * @as(f64, @floatFromInt(i % 3))), 0);
    try t.expectApproxEqAbs(1.2 * 73, c.next(2), 4);
}
