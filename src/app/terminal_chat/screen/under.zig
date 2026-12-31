//! The list under the composer: the subagents and the commands in the background that are at work, a row
//! for each. Down from the line goes into it, and from its last row on to those that are over; Up and
//! Esc go back.
const std = @import("std");
const text = @import("text.zig");
const wrap = @import("wrap.zig");
const theme = @import("theme.zig");
const took = @import("../who_answers/remote_info.zig").took;

pub const Key = struct { job: bool = false, id: u32 };

pub const Item = struct {
    key: Key,
    name: []const u8,
    what: []const u8 = "", // of one that failed: how
    ms: ?i64 = null, // how long it took, or a command's time so far
    from: i64 = 0, // when it began (term.nowMs); 0: it waits
    is: enum { works, asks, done, failed } = .works,
    dollars: f64 = 0, // what it cost so far
};

pub const List = struct {
    on: ?Key = null, // the user is in the list, at this one
    at: usize = 0, // where that stands
    first: usize = 0, // the first row that shows
    n: usize = 0, // rows that show
    all: bool = false, // also those that were over long ago

    /// The rows change under the mark: it stays at its own, or at the next one where that is gone.
    pub fn follow(l: *List, all: []const Item) void {
        if (all.len == 0) l.* = .{};
        const k = l.on orelse {
            l.all = false;
            return;
        };
        for (all, 0..) |x, i| if (std.meta.eql(x.key, k)) {
            l.at = i;
            return;
        };
        l.go(all, @min(l.at, all.len - 1));
    }

    pub fn go(l: *List, all: []const Item, i: usize) void {
        l.at = i;
        l.on = all[i].key;
    }

    /// False: up from the first one, out of it.
    pub fn move(l: *List, all: []const Item, up: bool) bool {
        l.follow(all);
        if (l.on == null or (up and l.at == 0)) return false;
        l.go(all, if (up) l.at - 1 else @min(l.at + 1, all.len - 1));
        return true;
    }

    /// At most `room` rows of `cols` columns, a '\n' after each: its name, at the right how long it is at
    /// it, and a word only where one asks or has failed.
    pub fn rows(l: *List, w: *std.Io.Writer, all: []const Item, room: usize, cols: usize, color: bool, now: i64) !void {
        const n = @min(all.len, @max(room, 1));
        if (l.on == null) l.first = 0 else l.first = std.math.clamp(l.first, (l.at + 1) -| n, l.at);
        l.first = @min(l.first, all.len - n);
        l.n = n;
        const dim, const off = if (color) .{ theme.dim, theme.reset } else .{ "", "" };
        for (all[l.first..][0..n]) |x| {
            const on = if (l.on) |k| std.meta.eql(k, x.key) else false;
            var nb: [400]u8 = undefined;
            var wb: [600]u8 = undefined;
            var tb: [24]u8 = undefined;
            const time = if (x.ms) |ms| whole(&tb, ms) else if (x.from > 0) whole(&tb, now - x.from) else "waits";
            const have = cols -| (2 + text.sep.len + text.width(time));
            const word = if (x.is == .asks) "asks you something" else if (x.is == .failed) x.what else "";
            const name = wrap.truncate(&nb, x.name, if (word.len == 0) have else @max(@min(have, 12), have * 3 / 5));
            const left = have -| (text.width(name) + text.sep.len);
            const says = if (left < 6) "" else wrap.truncate(&wb, word, left);
            const tone = if (!color or on) "" else if (x.is == .asks) theme.live else theme.bad;
            if (on) {
                try w.print("{s}" ++ theme.pick ++ " ", .{if (color) theme.picked else ""});
            } else if (word.len > 0) try w.print("{s}" ++ theme.dot ++ "{s} ", .{ tone, off }) else try w.print("  {s}", .{if (x.is == .done) dim else ""});
            try w.print("{f}{s}", .{ text.safe(name), if (on) "" else off });
            var at = text.width(name);
            if (says.len > 0) {
                try w.print("{s}{s}{f}{s}", .{ text.sep, tone, text.safe(says), if (on) "" else off });
                at += text.sep.len + text.width(says);
            }
            try w.splatByteAll(' ', cols -| (2 + at + text.width(time)));
            try w.print("{s}{s}{s}{s}\n", .{ if (on) off else "", dim, time, off });
        }
    }

    /// "8s", "1m 05s": no tenths, they would never stand still.
    pub fn whole(b: []u8, ms: i64) []const u8 {
        return if (ms < 10_000) std.fmt.bufPrint(b, "{d}s", .{@divTrunc(@max(ms, 0), 1000)}) catch "" else took(b, ms);
    }
};

const test_items = [_]Item{
    .{ .key = .{ .id = 1 }, .name = "Audit site pages and components", .from = 1000 },
    .{ .key = .{ .id = 2 }, .name = "Audit codecs", .from = 1000, .is = .asks },
    .{ .key = .{ .id = 3 }, .name = "Audit minis", .ms = 40_000, .is = .failed, .what = "failed: no connection to the provider, and it was asked more than once" },
    .{ .key = .{ .job = true, .id = 1 }, .name = "sleep 60", .ms = 65_000 },
};

test "under: names and times, a word only where one asks or failed, within the width" {
    const a = std.testing.allocator;
    var l: List = .{};
    for ([_]usize{ 14, 40, 78, 146 }) |cols| for ([_]bool{ false, true }) |color| {
        var w: std.Io.Writer.Allocating = .init(a);
        defer w.deinit();
        try l.rows(&w.writer, &test_items, 9, cols, color, 9900);
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, w.written(), "\n"), '\n');
        var n: usize = 0;
        while (it.next()) |r| : (n += 1) {
            var b: [900]u8 = undefined;
            const plain = @import("live.zig").strip(&b, r);
            errdefer std.debug.print("{d}: {s}\n", .{ cols, plain });
            if (cols > 14) try std.testing.expectEqual(cols, text.width(plain)); // the times stand under each other
            if (cols < 78) continue;
            try std.testing.expect(std.mem.startsWith(u8, plain, ([_][]const u8{ "  Audit site pages and components    ", theme.dot ++ " Audit codecs   asks you something   ", theme.dot ++ " Audit minis   failed: no connection", "  sleep 60    " })[n]));
            try std.testing.expect(std.mem.endsWith(u8, plain, ([_][]const u8{ "    8s", "    8s", "   40s", "   1m 05s" })[n]));
        }
        try std.testing.expectEqual(@as(usize, 4), n);
        if (color and cols > 40) for ([_][]const u8{ theme.live ++ theme.dot, theme.bad ++ theme.dot, theme.bad ++ "failed", theme.live ++ "asks" }) |s| try std.testing.expect(std.mem.indexOf(u8, w.written(), s) != null);
    };
    var w: std.Io.Writer.Allocating = .init(a);
    defer w.deinit();
    try l.rows(&w.writer, &.{.{ .key = .{ .id = 1 }, .name = "a" }}, 9, 20, false, 5000);
    try std.testing.expectEqualStrings("  a            waits\n", w.written());
}

test "under: the mark goes down and up, stays at its own, and the rows follow it" {
    const a = std.testing.allocator;
    var l: List = .{};
    try std.testing.expect(!l.move(&test_items, false)); // nobody is in it
    l.go(&test_items, 0);
    for (0..9) |_| try std.testing.expect(l.move(&test_items, false));
    try std.testing.expect(l.at == 3 and l.on.?.job);
    var w: std.Io.Writer.Allocating = .init(a);
    defer w.deinit();
    try l.rows(&w.writer, &test_items, 2, 80, true, 0);
    try std.testing.expect(l.first == 2 and l.n == 2);
    try std.testing.expect(std.mem.indexOf(u8, w.written(), theme.picked ++ theme.pick ++ " sleep 60") != null);
    l.follow(test_items[1..]); // the first one is gone
    try std.testing.expect(l.at == 2 and l.on.?.job);
    l.follow(test_items[0..3]); // this one is
    try std.testing.expect(l.at == 2 and l.on.?.id == 3);
    try std.testing.expect(l.move(test_items[0..3], true) and l.move(test_items[0..3], true));
    try std.testing.expect(!l.move(test_items[0..3], true)); // out of it
    l.follow(&.{});
    try std.testing.expect(l.on == null);
}
