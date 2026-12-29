//! Scrolling that glides. A trackpad gives a report for each row of the finger's way, many times a
//! second: each is one row, at once. A wheel gives several for one tick: they run through one after
//! the other, quick at first and slow at the end, and so do a page and the way to an end. More of them
//! on the way only set the goal further; a key, a click or the other direction stops it where it is.
const std = @import("std");

/// So long, in ms, for a tick of a wheel or a page that nothing follows.
const long = 110;

pub const Slide = struct {
    left: isize = 0, // rows still to go: up is less than 0
    at: i64 = 0, // the last picture of it
    till: i64 = 0, // it is there by then
    came: i64 = 0, // the last report, and with those of the same moment
    quick: bool = false, // they come one after the other: a finger
    owed: bool = false, // the picture after a report moves in any case
    each: isize = 1, // rows for a report of the text's (`speed`)
    thick: usize = 0, // so many reports came right behind another

    /// Some terminals give a report for each row that the finger went, and three or five for a tick of
    /// a wheel; others one for a tick. `name`: what they say they are.
    pub fn speed(name: []const u8) isize {
        for ([_][]const u8{ "ghostty", "kitty", "iTerm" }) |x| if (std.mem.indexOf(u8, name, x) != null) return 1;
        return 3;
    }

    /// One report over the text. No wheel gives many of them right behind each other: it is a finger,
    /// and each is a row, whatever the terminal is called.
    pub fn report(s: *Slide, up: bool, now: i64) void {
        s.thick = if (now - s.came <= 20) s.thick + 1 else 0;
        if (s.thick >= 5) s.each = 1;
        s.push(if (up) -s.each else s.each, now);
    }

    /// `by` rows more.
    pub fn push(s: *Slide, by: isize, now: i64) void {
        const gap = now - s.came;
        const same = gap <= 1; // (several in one packet)
        if (s.left != 0 and (s.left < 0) != (by < 0)) s.left = 0;
        s.left += by;
        if (!same) {
            s.owed = true;
            s.at = now - 1;
            s.came = now;
            s.quick = gap <= 25;
            // the next ones are likely to come after as long a time: it is where they want it by then
            s.till = now + if (gap > 150) long else std.math.clamp(gap, 8, long);
        }
    }

    /// All of `by` rows, for a key.
    pub fn go(s: *Slide, by: isize, now: i64) void {
        s.* = .{ .left = by, .at = now - 12, .till = now + long, .owed = true, .each = s.each }; // (the first picture goes a good way)
    }

    pub fn stop(s: *Slide) void {
        s.left = 0;
    }

    /// Rows to go in the picture of now.
    pub fn step(s: *Slide, now: i64) isize {
        if (s.left == 0) return 0;
        const n: f64 = @floatFromInt(@abs(s.left));
        const rest = if (now >= s.till) 0 else @as(f64, @floatFromInt(s.till - now)) / @as(f64, @floatFromInt(@max(s.till - s.at, 1)));
        // (a finger is followed evenly; the rest slows down towards its end)
        const want: usize = @intFromFloat(@floor(n * (1 - @min(1, if (s.quick) rest else rest * rest)) + 0.5));
        const k = if (s.owed) @max(want, 1) else want;
        if (k == 0) return 0; // (`at` stays: it adds up)
        s.owed = false;
        s.at = now;
        const by: isize = if (s.left < 0) -@as(isize, @intCast(k)) else @intCast(k);
        s.left -= by;
        return by;
    }
};

test "slide: a finger is followed row by row, a wheel's tick glides, and neither goes further than it was told" {
    const T = struct {
        const Way = struct { rows: isize = 0, most: isize = 0, pictures: usize = 0, late: i64 = 0, first: i64 = -1 };
        /// `n` reports every `gap` ms, `times` times, a picture every 8 ms and at each report.
        fn run(n: usize, gap: i64, times: i64) Way {
            var s: Slide = .{};
            var w: Way = .{};
            const from: i64 = 10_000;
            var now = from;
            var last_ = from;
            while (now < from + gap * times + 400) : (now += 1) {
                const comes = @mod(now - from, gap) == 0 and @divTrunc(now - from, gap) < times;
                if (comes) {
                    for (0..n) |_| s.push(-1, now);
                    last_ = now;
                }
                if (!comes and @mod(now, 8) != 0) continue;
                const by = s.step(now);
                if (by == 0) continue;
                if (w.first < 0) w.first = now - from;
                w.rows += by;
                w.most = @max(w.most, -by);
                w.pictures += 1;
                w.late = now - last_;
            }
            return w;
        }
    };
    // one row at a time comes at once, whatever the pace
    for ([_]i64{ 8, 16, 40, 200 }) |gap| {
        const w = T.run(1, gap, 20);
        errdefer std.debug.print("{d} ms: {any}\n", .{ gap, w });
        try std.testing.expect(w.rows == -20 and w.most <= 2 and w.first == 0 and w.late <= 8);
    }
    // a quick finger: many rows, and never behind for longer than until its next report
    const flick = T.run(5, 16, 30);
    try std.testing.expect(flick.rows == -150 and flick.most <= 5 and flick.late <= 16);
    // a wheel: three rows are three pictures
    const tick = T.run(3, 300, 4);
    try std.testing.expect(tick.rows == -12 and tick.most == 1 and tick.pictures == 12 and tick.first == 0 and tick.late <= long);
    // turned fast it does not fall behind
    const fast = T.run(3, 45, 10);
    errdefer std.debug.print("{any}\n", .{fast});
    try std.testing.expect(fast.rows == -30 and fast.most <= 2 and fast.late <= 48);
    // a page
    var s: Slide = .{};
    s.go(30, 1000);
    var sum: isize = 0;
    var was: isize = 99;
    var now: i64 = 1000;
    while (now <= 1000 + long) : (now += 10) {
        const by = s.step(now);
        try std.testing.expect(by >= 0 and by <= was + 1); // slower and slower
        if (by > 0) was = by;
        sum += by;
    }
    try std.testing.expect(sum == 30 and s.left == 0);
    // a terminal that gives one report for a tick: three rows each, until it is a trackpad's
    s = .{ .each = Slide.speed("xterm-256color") };
    s.report(true, 5000);
    try std.testing.expect(s.left == -3);
    for (0..9) |i| s.report(true, 5010 + 9 * @as(i64, @intCast(i)));
    try std.testing.expect(s.each == 1 and Slide.speed("xterm-ghostty") == 1);
    // the other direction, and a key, end it there
    s.go(30, 2000);
    _ = s.step(2010);
    s.push(-1, 2012);
    try std.testing.expect(s.left == -1);
    s.stop();
    try std.testing.expect(s.step(2020) == 0);
}
