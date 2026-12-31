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
