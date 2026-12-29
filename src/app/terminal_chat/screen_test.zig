//! The screen's text as it comes in small pieces: the same rows as in one go, and as fast.
const std = @import("std");
const screen = @import("screen.zig");
const term = @import("term.zig");
const Screen = screen.Screen;
const testing = std.testing;

fn same(a: *const Screen, b: *const Screen) !void {
    try testing.expectEqualStrings(a.b.items, b.b.items);
    try testing.expectEqual(a.rows.items.len, b.rows.items.len);
    for (a.rows.items, b.rows.items) |x, y| try testing.expect(x.line == y.line and x.from == y.from and x.to == y.to);
}

test "screen: text that comes in pieces has the rows it would have in one go" {
    var r = std.Random.DefaultPrng.init(5);
    const R = r.random();
    const bits = [_][]const u8{ "word", " ", "  ", "\n", "a", "日本", "é", "\x1b[1m", "\x1b[0m", "longer-than-the-window-is", " ,", "\n\n", "\x1b[2;4;0;0z", "\x1b[0;0;0;1z", "    ", "👩‍💻", "x y z", "\x1b[31m" };
    for (0..300) |_| {
        const width = R.intRangeAtMost(usize, 2, 60);
        var one: Screen = .{ .gpa = testing.allocator, .width = width };
        defer one.deinit();
        var many: Screen = .{ .gpa = testing.allocator, .width = width };
        defer many.deinit();
        var past: std.ArrayList(u8) = .empty;
        defer past.deinit(testing.allocator);
        var all: std.ArrayList(u8) = .empty;
        defer all.deinit(testing.allocator);
        for (0..R.intRangeAtMost(usize, 1, 80)) |_| {
            const b = bits[R.uintLessThan(usize, bits.len)];
            try all.appendSlice(testing.allocator, b);
            try many.add(b, &past);
        }
        try one.add(all.items, &past);
        try same(&one, &many);
    }
}

test "screen: a line of a megabyte, word by word, takes no longer than its length" {
    var s: Screen = .{ .gpa = testing.allocator, .width = 80, .max = 400 << 10 };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    const t0 = term.nowMs();
    for (0..170_000) |_| {
        try s.add("words ", &past);
        if (term.nowMs() - t0 > 30_000) return error.TooSlow;
    }
    try testing.expect(s.rows.items.len == 170_000 / 13 + 1);
    var o: std.ArrayList(u8) = .empty;
    defer o.deinit(testing.allocator);
    for (0..50) |i| {
        var pen: @import("cells.zig").Pen = .{};
        s.width = 80 - i % 2; // all of its window is drawn anew
        s.forget();
        try s.draw(&o, &pen, 40);
        o.clearRetainingCapacity();
        if (term.nowMs() - t0 > 60_000) return error.TooSlow;
    }
    s.width = 80;
    // the next line ends it: the old part goes
    try s.add("\nnew\n", &past);
    for (0..400 << 10) |_| try s.add("\n", &past);
    try testing.expect(s.b.items.len <= s.max);
}

test "screen: a step that is open and written anew in pieces leaves no rows behind" {
    var s: Screen = .{ .gpa = testing.allocator, .width = 24 };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    const b = Screen.block;
    try s.add("words\n" ++ b ++ "s;1\x07Read a\n  \x1b[2m… 2 more\x1b[0m\n" ++ b ++ "\x07", &past);
    try testing.expect(try s.open(1, "one\ntwo\n", false));
    const was = s.rows.items.len;
    try s.add(b ++ "u;1\x07Read 2 files\nand more\n", &past);
    try s.add("last\n" ++ b ++ "\x07", &past);
    try testing.expectEqual(was, s.rows.items.len);
    for (s.rows.items) |r| try testing.expect(r.from <= r.to and r.to <= s.b.items.len);
}
