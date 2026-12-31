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
    what: []const u8 = "", // what it does now; of one that failed: how
    ms: ?i64 = null, // how long it took, or a command's time so far
    from: i64 = 0, // when it began (term.nowMs); 0: it waits
    is: enum { works, asks, done, failed } = .works,
    dollars: f64 = 0, // what it cost so far
    tokens: usize = 0, // what it wrote so far; 0: none, or a command

    fn size(x: *const Item, b: []u8) []const u8 {
        if (x.tokens == 0) return "";
        var n: [16]u8 = undefined;
        return std.fmt.bufPrint(b, "{s} tokens", .{@import("stats.zig").count(&n, x.tokens)}) catch "";
    }

    fn time(x: *const Item, b: []u8, now: i64) []const u8 {
        return if (x.ms) |ms| List.whole(b, ms) else if (x.from > 0) List.whole(b, now - x.from) else "waits";
    }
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

    /// At most `room` rows of `cols` columns, a '\n' after each: a tree, and in it a dot and the name,
    /// what it does, asks or failed with, and at the right edge how long it is at it and its tokens. A full dot: you are at
    /// it, or it needs you. `blue`: the tree's colour; null: no colours.
    pub fn rows(l: *List, w: *std.Io.Writer, all: []const Item, room: usize, cols: usize, blue: ?[]const u8, now: i64) !void {
        const n = @min(all.len, @max(room, 1));
        if (l.on == null) l.first = 0 else l.first = std.math.clamp(l.first, (l.at + 1) -| n, l.at);
        l.first = @min(l.first, all.len - n);
        l.n = n;
        const color = blue != null;
        const dim, const off = if (color) .{ theme.dim, theme.reset } else .{ "", "" };
        const seen = all[l.first..][0..n];
        var tb: [24]u8 = undefined;
        var long: usize = 0; // the names, and the times: each in a column of its own
        var late: usize = 0;
        var most: usize = 0; // the widest count of tokens
        var sz: [32]u8 = undefined;
        for (seen) |x| {
            long = @max(long, text.width(x.name));
            late = @max(late, text.width(x.time(&tb, now)));
            most = @max(most, text.width(x.size(&sz)));
        }
        const before = 6; // the mark, the tree, the dot
        if (cols < 60) most = 0; // (they go first)
        const tail = late + (if (most > 0) text.sep.len + most else 0);
        const have = cols -| (before + text.sep.len + tail);
        long = @min(long, @max(@min(have, 12), have * 3 / 5));
        for (seen, l.first..) |x, i| {
            const on = if (l.on) |k| std.meta.eql(k, x.key) else false;
            var nb: [400]u8 = undefined;
            var wb: [600]u8 = undefined;
            const time = x.time(&tb, now);
            const needs = x.is == .asks or x.is == .failed;
            const tone = if (!color or on) "" else if (x.is == .asks) theme.live else if (x.is == .failed) theme.bad else "";
            const name = wrap.truncate(&nb, x.name, long);
            const left = have -| (long + text.sep.len);
            const says = if (left < 6) "" else wrap.truncate(&wb, if (x.is == .asks) "asks you something" else x.what, left);
            const branch = if (i + 1 == all.len) "└ " else "├ ";
            if (on) try w.print("{s}" ++ theme.pick ++ " {s}", .{ if (color) theme.picked else "", branch }) else try w.print("  {s}{s}{s}", .{ blue orelse "", branch, off });
            try w.print("{s}{s}{s} ", .{ tone, if (on or needs) theme.dot else "○", if (tone.len > 0) off else "" });
            const soft = if (x.is == .done and !on) dim else "";
            try w.print("{s}{f}{s}", .{ soft, text.safe(name), if (soft.len > 0) off else "" });
            var used = before + text.width(name);
            if (says.len > 0) {
                try w.splatByteAll(' ', long - text.width(name) + text.sep.len);
                try w.print("{s}{f}{s}", .{ if (on) "" else if (needs) tone else dim, text.safe(says), if (on) "" else off });
                used = before + long + text.sep.len + text.width(says);
            }
            const size = if (most > 0) x.size(&sz) else "";
            try w.splatByteAll(' ', @max(text.sep.len, cols -| (used + tail)) + late - text.width(time));
            try w.print("{s}{s}", .{ if (on) "" else dim, time });
            if (size.len > 0) try w.splatByteAll(' ', text.sep.len + most - text.width(size));
            try w.print("{s}{s}", .{ size, if (on) "" else off });
            try w.print("{s}\n", .{if (on) off else ""});
        }
    }

    /// "8s", "1m 05s": no tenths, they would never stand still.
    pub fn whole(b: []u8, ms: i64) []const u8 {
        return if (ms < 10_000) std.fmt.bufPrint(b, "{d}s", .{@divTrunc(@max(ms, 0), 1000)}) catch "" else took(b, ms);
    }
};

const test_items = [_]Item{
    .{ .key = .{ .id = 1 }, .name = "Audit site pages and components", .from = 1000, .what = "Read a.ts", .tokens = 12_300 },
    .{ .key = .{ .id = 2 }, .name = "Audit codecs", .from = 1000, .is = .asks },
    .{ .key = .{ .id = 3 }, .name = "Audit minis", .ms = 40_000, .is = .failed, .what = "failed: no connection to the provider, and it was asked more than once" },
    .{ .key = .{ .job = true, .id = 1 }, .name = "sleep 60", .ms = 65_000 },
};

test "under: a tree of names, each with its time and what it does, within the width" {
    const a = std.testing.allocator;
    const live = @import("live.zig");
    var l: List = .{};
    for ([_]usize{ 14, 40, 78, 146 }) |cols| for ([_]?[]const u8{ null, "\x1b[94m" }) |blue| {
        var w: std.Io.Writer.Allocating = .init(a);
        defer w.deinit();
        try l.rows(&w.writer, &test_items, 9, cols, blue, 9900);
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, w.written(), "\n"), '\n');
        var n: usize = 0;
        while (it.next()) |r| : (n += 1) {
            var b: [900]u8 = undefined;
            const plain = live.strip(&b, r);
            errdefer std.debug.print("{d}: {s}\n", .{ cols, plain });
            if (cols > 14) try std.testing.expect(text.width(plain) <= cols);
            if (cols < 146) continue;
            try std.testing.expectEqual(cols, text.width(plain) + @as(usize, if (n < 1) 0 else text.sep.len + "12K tokens".len));
            try std.testing.expect(std.mem.startsWith(u8, plain, ([_][]const u8{
                "  ├ ○ Audit site pages and components   Read a.ts  ",
                "  ├ ● Audit codecs                      asks you something  ",
                "  ├ ● Audit minis                       failed: no connection",
                "  └ ○ sleep 60  ",
            })[n]));
            try std.testing.expect(std.mem.endsWith(u8, plain, ([_][]const u8{ "  8s   12K tokens", "  8s", " 40s", "1m 05s" })[n]));
        }
        try std.testing.expectEqual(@as(usize, 4), n);
        if (blue != null and cols > 40) for ([_][]const u8{ theme.live ++ theme.dot, theme.bad ++ theme.dot, theme.bad ++ "failed", theme.live ++ "asks", "\x1b[94m├" }) |s| try std.testing.expect(std.mem.indexOf(u8, w.written(), s) != null);
    };
    var w: std.Io.Writer.Allocating = .init(a);
    defer w.deinit();
    try l.rows(&w.writer, &.{.{ .key = .{ .id = 1 }, .name = "a" }}, 9, 30, null, 5000);
    try std.testing.expectEqualStrings("  └ ○ a                  waits\n", w.written()); // (at the right edge)
    // two of four show: it goes on below them
    w.clearRetainingCapacity();
    try l.rows(&w.writer, &test_items, 2, 78, null, 9900);
    try std.testing.expect(std.mem.indexOf(u8, w.written(), "└") == null);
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
    try l.rows(&w.writer, &test_items, 2, 80, "", 0);
    try std.testing.expect(l.first == 2 and l.n == 2);
    try std.testing.expect(std.mem.indexOf(u8, w.written(), theme.picked ++ theme.pick ++ " └ " ++ theme.dot ++ " sleep 60") != null);
    l.follow(test_items[1..]); // the first one is gone
    try std.testing.expect(l.at == 2 and l.on.?.job);
    l.follow(test_items[0..3]); // this one is
    try std.testing.expect(l.at == 2 and l.on.?.id == 3);
    try std.testing.expect(l.move(test_items[0..3], true) and l.move(test_items[0..3], true));
    try std.testing.expect(!l.move(test_items[0..3], true)); // out of it
    l.follow(&.{});
    try std.testing.expect(l.on == null);
}
