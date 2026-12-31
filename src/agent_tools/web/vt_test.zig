const std = @import("std");
const testing = std.testing;
const fuzz = @import("../../tests/broken_input/fuzz.zig");
const Screen = @import("vt.zig").Screen;

fn shown(cols: u16, rows: u16, in: []const u8, colours: bool) ![]u8 {
    var s = try Screen.init(testing.allocator, cols, rows);
    defer s.deinit(testing.allocator);
    s.feed(in);
    var out: std.ArrayList(u8) = .empty;
    try s.render(testing.allocator, &out, colours);
    return out.toOwnedSlice(testing.allocator);
}

fn expect(cols: u16, rows: u16, in: []const u8, want: []const u8) !void {
    const got = try shown(cols, rows, in, false);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "vt: text, moves, erase" {
    try expect(10, 4, "hello\r\nworld", " 1|hello\n 2|world\n");
    try expect(10, 4, "abcdef\x1b[1;3H\x1b[K", " 1|ab\n");
    try expect(10, 4, "abc\x1b[2J\x1b[3;2Hx", " 3| x\n");
    try expect(10, 4, "abcdef\x1b[4D\x1b[2P", " 1|abef\n");
    try expect(10, 4, "\x1b]0;a title\x07ok", " 1|ok\n");
    try expect(10, 4, "", "(the screen is empty: no character on it)\n");
}

// A full row ends with the cursor still on it, so a bare line feed (raw mode: no return is
// added) sends the next row's first letter to the right edge and leaves a row empty.
test "vt: line feeds without returns leave every second row blank and a strip at the right" {
    try expect(4, 6, "aaaa\nbbbb\ncccc", " 1|aaaa\n 2|   b\n 3|bbb\n 4|   c\n 5|ccc\n");
    try expect(4, 6, "aaaa\r\nbbbb\r\ncccc", " 1|aaaa\n 2|bbbb\n 3|cccc\n");
    try expect(4, 4, "ab\ncd", " 1|ab\n 2|  cd\n");
}

test "vt: wrap, scroll region, alternate screen" {
    try expect(4, 3, "abcdefgh", " 1|abcd\n 2|efgh\n");
    try expect(4, 3, "1\r\n2\r\n3\r\n4", " 1|2\n 2|3\n 3|4\n");
    try expect(4, 4, "1\r\n2\r\n3\r\n4\x1b[2;3r\x1b[3;1H\nx", " 1|1\n 2|3\n 3|x\n 4|4\n");
    try expect(8, 3, "shell\x1b[?1049h\x1b[Hgame", " 1|game\n");
    try expect(8, 3, "shell\x1b[?1049h\x1b[Hgame\x1b[?1049l", " 1|shell\n");
}

test "vt: wide characters and line drawing" {
    try expect(5, 3, "日本x", " 1|日本x\n");
    try expect(5, 3, "日本x\x1b[1;2Ha", " 1| a本x\n");
    try expect(5, 3, "abcd日", " 1|abcd\n 2|日\n");
    try expect(6, 2, "\x1b(0lqk\x1b(B", " 1|┌─┐\n");
}

test "vt: colours are named only when asked, and coloured blanks are a row then" {
    const in = "\x1b[31mab\x1b[0m c\r\n\x1b[48;5;208m   \x1b[0m";
    try expect(20, 3, in, " 1|ab c\n(3 blank cells have a background colour: add colors to see where)\n");
    const got = try shown(20, 3, in, true);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(" 1|ab c  {1-2 red}\n 2|     {1-3 on color208}\n", got);
}

test "vt: a screen without a character is said to be empty, or its colours are drawn" {
    // painted all over but for two words: both are shown
    try expect(4, 2, "\x1b[44m\x1b[2Jhi\x1b[41m  ", " 1|hi\n(background colours; a letter here is 1x1 cells: r red b blue)\nbbrr\nbbbb\n");
    // a text colour on spaces shows nothing
    try expect(4, 2, "\x1b[38;2;255;90;0m        ", "(the screen is empty: no character on it; 8 cells have a text colour, which a space does not show)\n");
    try expect(4, 2, "\x1b[31;40m\x1b[2J", "(the screen is empty: no character on it, every cell black)\n");
    try expect(4, 2, "\x1b[48;2;200;0;0m    \x1b[48;2;255;220;60m  ", "(background colours; a letter here is 1x1 cells: . uncoloured r red y yellow)\nrrrr\nyy..\n");
}

test "vt: a program that asks where the cursor is gets an answer" {
    var s = try Screen.init(testing.allocator, 20, 5);
    defer s.deinit(testing.allocator);
    s.feed("\x1b[3;7H\x1b[6n");
    try testing.expectEqualStrings("\x1b[3;7R", s.answer());
    try testing.expectEqualStrings("", s.answer());
}

fn one(_: void, a: std.mem.Allocator, in: []const u8) !void {
    var s = try Screen.init(a, if (in.len > 0) in[0] else 0, if (in.len > 1) in[1] % 16 else 0);
    defer s.deinit(a);
    s.feed(in);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try s.render(a, &out, true);
    if (s.cur.x >= s.cols or s.cur.y >= s.rows or s.top >= s.bottom or s.bottom >= s.rows) return error.Invariant;
}

test "fuzz: no bytes take the screen out of bounds" {
    const seeds = [_][]const u8{ "\x50\x0ahi\r\n\x1b[2J\x1b[1;1H", "\x04\x04\x1b[?1049h\x1b[2;3r\x1b[9L\x1b[9M\x1bM\x1bM", "\x05\x03日本\x1b[9@\x1b[9P\x1b[99b\x1b[38;2;1;2;3m" };
    try fuzz.run("vt_screen", &seeds, .{ .words = &.{ "\x1b[", "\x1b", ";", "65535", "?1049", "h", "l", "r", "L", "M", "P", "@", "b", "日", "\n", "\x1b(0" } }, {}, one);
}
