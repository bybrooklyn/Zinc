//! The list under the composer: the subagents and the commands in the background, a row for each:
//! what it does now or did last. Down from the line goes into it, Up and Esc back.
const std = @import("std");
const text = @import("text.zig");
const wrap = @import("wrap.zig");
const theme = @import("theme.zig");
const took = @import("remote_info.zig").took;

pub const Key = struct { job: bool = false, id: u32 };

pub const Item = struct {
    key: Key,
    name: []const u8,
    what: []const u8 = "", // (of a job that failed: how)
    ms: ?i64 = null, // how long it took, or a command's time so far
    from: i64 = 0, // when it began (term.nowMs); 0: it waits
    is: enum { works, done, failed } = .works,
};

pub const List = struct {
    on: ?Key = null, // the user is in the list, at this one
    at: usize = 0, // where that stands
    first: usize = 0, // the first row that shows
    n: usize = 0, // rows that show

    /// The rows change under the mark: it stays at its own, or at the next one where that is gone.
    pub fn follow(l: *List, all: []const Item) void {
        const k = l.on orelse return;
        if (all.len == 0) {
            l.on = null;
            return;
        }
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

    /// At most `room` rows of `cols` columns, a '\n' after each:
    /// "● Audit site pages    done   31s", "› Audit codecs    reads src/codec.ts".
    pub fn rows(l: *List, w: *std.Io.Writer, all: []const Item, room: usize, cols: usize, color: bool) !void {
        const n = @min(all.len, @max(room, 1));
        if (l.on == null) l.first = 0 else l.first = std.math.clamp(l.first, (l.at + 1) -| n, l.at);
        l.first = @min(l.first, all.len - n);
        l.n = n;
        var wide: usize = 0;
        for (all) |x| wide = @max(wide, text.width(x.name));
        wide = @min(wide, @max(12, cols * 2 / 5));
        const dim, const off = if (color) .{ theme.dim, theme.reset } else .{ "", "" };
        for (all[l.first..][0..n]) |x| {
            const on = if (l.on) |k| std.meta.eql(k, x.key) else false;
            var nb: [400]u8 = undefined;
            var wb: [600]u8 = undefined;
            var tb: [24]u8 = undefined;
            const name = wrap.truncate(&nb, x.name, wide);
            const time = if (x.ms) |ms| took(&tb, ms) else "";
            const says = switch (x.is) {
                .works => x.what,
                .done => "done",
                .failed => if (x.key.job) x.what else "no answer",
            };
            if (on) {
                try w.print("{s}" ++ theme.pick ++ " ", .{if (color) theme.picked else ""});
            } else if (x.is == .works) {
                try w.writeAll("  ");
            } else try w.print("{s}" ++ theme.dot ++ "{s} {s}", .{ if (!color) "" else if (x.is == .done) theme.good else theme.bad, off, if (x.is == .done) dim else "" });
            try w.print("{f}", .{text.safe(name)});
            const have = cols -| (2 + wide + text.sep.len + if (time.len > 0) text.sep.len + time.len else 0);
            if (have < 6) {
                try w.print("{s}\n", .{off});
                continue;
            }
            try w.splatByteAll(' ', wide - text.width(name) + text.sep.len);
            if (!on) try w.print("{s}{s}", .{ off, if (color and x.is == .failed) theme.bad else dim });
            try w.print("{f}", .{text.safe(wrap.truncate(&wb, says, have))});
            if (!on and x.is == .failed) try w.print("{s}{s}", .{ off, dim });
            try w.print("{s}{s}{s}\n", .{ if (time.len > 0) text.sep else "", time, off });
        }
    }
};

const test_items = [_]Item{
    .{ .key = .{ .id = 1 }, .name = "Audit site pages and components", .what = "reads src/mdquire/editor.ts, all of it and then some more of it, to the end" },
    .{ .key = .{ .id = 2 }, .name = "Audit codecs", .ms = 31_000, .is = .done },
    .{ .key = .{ .id = 3 }, .name = "Audit minis", .ms = 40_000, .is = .failed },
    .{ .key = .{ .job = true, .id = 1 }, .name = "job 1", .what = "runs sleep 60", .ms = 65_000 },
};

test "under: a row for each, what it does or how it ended, within the width" {
    const a = std.testing.allocator;
    var l: List = .{};
    for ([_]usize{ 12, 40, 80, 150 }) |cols| for ([_]bool{ false, true }) |color| {
        var w: std.Io.Writer.Allocating = .init(a);
        defer w.deinit();
        try l.rows(&w.writer, &test_items, 9, cols, color);
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, w.written(), "\n"), '\n');
        var n: usize = 0;
        while (it.next()) |r| : (n += 1) {
            var b: [900]u8 = undefined;
            const plain = @import("live.zig").strip(&b, r);
            errdefer std.debug.print("{d}: {s}\n", .{ cols, plain });
            try std.testing.expect(text.width(plain) <= @max(cols, 14));
            if (cols < 80) continue;
            try std.testing.expect(std.mem.startsWith(u8, plain, ([_][]const u8{ "  Audit site pages and comp", "● Audit codecs", "● Audit minis", "  job 1" })[n]));
            try std.testing.expect(std.mem.endsWith(u8, plain, ([_][]const u8{ if (cols == 80) "…" else "the end", "   done   31s", "   no answer   40s", "   runs sleep 60   1m 05s" })[n]));
        }
        try std.testing.expectEqual(@as(usize, 4), n);
        if (color) for ([_][]const u8{ theme.good ++ theme.dot, theme.bad ++ theme.dot, theme.bad ++ "no answer" }) |s| if (cols > 40) try std.testing.expect(std.mem.indexOf(u8, w.written(), s) != null);
    };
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
    try l.rows(&w.writer, &test_items, 2, 80, true);
    try std.testing.expect(l.first == 2 and l.n == 2);
    try std.testing.expect(std.mem.indexOf(u8, w.written(), theme.picked ++ theme.pick ++ " job 1") != null);
    l.follow(test_items[1..]); // the first one is gone
    try std.testing.expect(l.at == 2 and l.on.?.job);
    l.follow(test_items[0..3]); // this one is
    try std.testing.expect(l.at == 2 and l.on.?.id == 3);
    try std.testing.expect(l.move(test_items[0..3], true) and l.move(test_items[0..3], true));
    try std.testing.expect(!l.move(test_items[0..3], true)); // out of it
    l.follow(&.{});
    try std.testing.expect(l.on == null);
}
