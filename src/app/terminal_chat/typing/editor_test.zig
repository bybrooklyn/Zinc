//! Tests of editor.zig.
const std = @import("std");
const History = @import("history.zig").History;
const editor = @import("editor.zig");
const Action = editor.Action;
const Editor = editor.Editor;

const T = struct {
    hist: History,
    ed: Editor,
    fn init(self: *T) void {
        self.hist = History.init(std.testing.allocator, 100);
        self.ed = Editor.init(std.testing.allocator, &self.hist);
    }
    fn deinit(self: *T) void {
        self.ed.deinit();
        self.hist.deinit();
    }
};

test "editing keys move the cursor and change the buffer" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    const e = &t.ed;
    try std.testing.expectEqual(Action.none, try e.feedAll("héllo wörld"));
    try std.testing.expectEqual(@as(usize, 13), e.cur);
    _ = try e.feedAll("\x1b[1;5D"); // Ctrl+Left
    try std.testing.expectEqual(@as(usize, 7), e.cur);
    _ = try e.feedAll("\x7f\x7f"); // two Backspaces: " " and "o"
    try std.testing.expectEqualStrings("héllwörld", e.line());
    _ = try e.feedAll("\x01\x1b[3~"); // Home, Delete
    try std.testing.expectEqualStrings("éllwörld", e.line());
    _ = try e.feedAll("\x1b[F\x17"); // End, Ctrl+W
    try std.testing.expectEqualStrings("", e.line());
    _ = try e.feedAll("ab\x1b[D\x1b[DX\x0b"); // Left Left X Ctrl+K
    try std.testing.expectEqualStrings("X", e.line());
    _ = try e.feedAll(" two three\x01\x1b[C\x1b[3;5~\x1bd"); // Ctrl+Delete, Alt+D
    try std.testing.expectEqualStrings("X", e.line());
    try std.testing.expectEqual(Action.cancel, try e.feedAll("\x03"));
    try std.testing.expectEqualStrings("", e.line());
    try std.testing.expectEqual(Action.eof, try e.feedAll("\x04"));
}

test "multi-line input: Alt+Enter, trailing backslash, bracketed paste" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    const e = &t.ed;
    try std.testing.expectEqual(Action.none, try e.feedAll("one\x1b\rtwo\\\r"));
    try std.testing.expectEqualStrings("one\ntwo\n", e.line());
    try std.testing.expectEqual(Action.none, try e.feedAll("\x1b[200~a\rb\r\x1b[201~"));
    try std.testing.expectEqualStrings("one\ntwo\na\nb\n", e.line());
    try std.testing.expectEqual(Action.submit, try e.feedAll("c\r"));
    try std.testing.expectEqualStrings("one\ntwo\na\nb\nc", e.line());
    // Up inside the buffer moves a line, Home/End stay on it
    _ = try e.feedAll("\x1b[A\x05");
    try std.testing.expectEqual(@as(usize, 11), e.cur);
}

test "history: Up/Down walk it and restore the typed line" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    try t.hist.add("first");
    try t.hist.add("second");
    const e = &t.ed;
    _ = try e.feedAll("draft");
    _ = try e.feedAll("\x1b[A");
    try std.testing.expectEqualStrings("second", e.line());
    _ = try e.feedAll("\x1b[A\x1b[A");
    try std.testing.expectEqualStrings("first", e.line());
    _ = try e.feedAll("\x1b[B\x1b[B");
    try std.testing.expectEqualStrings("draft", e.line());
    try std.testing.expectEqual(Action.complete, try e.feedAll("\t"));
}

test "history: a changed entry is not lost when Up and Down pass it by" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    try t.hist.add("first");
    try t.hist.add("second");
    const e = &t.ed;
    _ = try e.feedAll("draft");
    _ = try e.feedAll("\x1b[A"); // second
    try e.insert("!");
    _ = try e.feedAll("\x1b[A"); // first
    try std.testing.expectEqualStrings("first", e.line());
    _ = try e.feedAll("\x1b[B"); // back to the changed second, not the sent one
    try std.testing.expectEqualStrings("second!", e.line());
    _ = try e.feedAll("\x1b[B");
    try std.testing.expectEqualStrings("draft", e.line());
    _ = try e.feedAll("\x1b[A"); // and again from below
    try std.testing.expectEqualStrings("second!", e.line());
}

test "Ctrl+J inserts a newline, Esc is its own action, Ctrl+R filters history" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    const e = &t.ed;
    _ = try e.feedAll("one");
    _ = try e.feedAll("\n"); // Ctrl+J byte
    try std.testing.expectEqualStrings("one\n", e.line());
    _ = e.parser.timeout();
    // that key is .escape (handled by loop on timeout); text continues
    _ = try e.feedAll("two");
    try std.testing.expectEqualStrings("one\ntwo", e.line());
    try t.hist.add("alpha first");
    try t.hist.add("beta second");
    try std.testing.expectEqual(Action.search, try e.feedAll("\x12"));
    // feedAll stops at the first .search, so feed the query bytes one by one
    for ("alp") |b| _ = try e.feed(b);
    try std.testing.expectEqualStrings("alpha first", e.line());
    // Enter keeps the match and leaves search mode
    _ = try e.feed('\r');
    try std.testing.expectEqualStrings("alpha first", e.line());
    _ = try e.feedAll("\x12");
    _ = try e.feed('b');
    try std.testing.expectEqualStrings("beta second", e.line());
    _ = try e.feed(0x1b);
    const esc = e.parser.timeout().?;
    try std.testing.expectEqual(Action.search, try e.apply(esc));
    try std.testing.expectEqualStrings("alpha first", e.line());
}

test "control bytes inside a bracketed paste are text, not commands" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    const e = &t.ed;
    _ = try e.feedAll("\x1b[200~ab\x03cd\x12ef\x04\x17gh\x1b[201~");
    try std.testing.expectEqualStrings("abcdefgh", e.line());
    try std.testing.expect(!e.pasting and !e.searching);
}

test "Backspace on an empty search query keeps the match" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    const e = &t.ed;
    try t.hist.add("a");
    try t.hist.add("b");
    _ = try e.feedAll("\x12"); // Ctrl+R, then Up twice: the newest, then "a"
    _ = try e.feedAll("\x1b[A");
    try std.testing.expectEqualStrings("b", e.line());
    _ = try e.feedAll("\x1b[A");
    try std.testing.expectEqualStrings("a", e.line());
    _ = try e.feedAll("\x7f");
    try std.testing.expectEqualStrings("a", e.line());
}

test "Ctrl+Z takes back a change, Ctrl+Y puts back what was cut" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    const e = &t.ed;
    _ = try e.feedAll("one two");
    _ = try e.feedAll("\x17"); // Ctrl+W
    try std.testing.expectEqualStrings("one ", e.line());
    _ = try e.feedAll("\x19\x19");
    try std.testing.expectEqualStrings("one twotwo", e.line());
    _ = try e.feedAll("\x1a\x1a\x1a");
    try std.testing.expectEqualStrings("one two", e.line());
    _ = try e.feedAll("\x1a");
    try std.testing.expectEqualStrings("one ", e.line());
    _ = try e.feedAll("\x1a\x1a\x1a\x1a");
    try std.testing.expectEqualStrings("", e.line());
}

test "a draft that Ctrl+C took away comes back with Ctrl+Z, its paste too, and is gone once a message is sent" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    const e = &t.ed;
    const long: [20][4]u8 = @splat("row\r".*);
    for ([_][]const u8{ "see \x1b[200~", @ptrCast(&long), "\x1b[201~ ok" }) |x| _ = try e.feedAll(x);
    try std.testing.expectEqual(Action.cancel, try e.feedAll("\x03"));
    try std.testing.expectEqualStrings("", e.line());
    _ = try e.feedAll("\x1a");
    try std.testing.expectEqualStrings("see [pasted 1: 20 lines] ok", e.line());
    const all = try e.full(std.testing.allocator);
    defer std.testing.allocator.free(all);
    try std.testing.expectEqual(@as(usize, 4 + 80 + 3), all.len);
    const l = try e.lift(); // sent
    defer l.deinit(std.testing.allocator);
    _ = try e.feedAll("\x1a");
    try std.testing.expectEqualStrings("", e.line());
}

test "a long paste is a short mark in the line, whole when sent, and one Backspace away" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    const e = &t.ed;
    const long: [20][4]u8 = @splat("row\r".*);
    for ([_][]const u8{ "see \x1b[200~", @ptrCast(&long), "\x1b[201~ ok" }) |x| _ = try e.feedAll(x);
    try std.testing.expectEqualStrings("see [pasted 1: 20 lines] ok", e.line());
    const all = try e.full(std.testing.allocator);
    defer std.testing.allocator.free(all);
    try std.testing.expect(std.mem.startsWith(u8, all, "see row\nrow\n") and std.mem.endsWith(u8, all, "row\n ok") and all.len == 4 + 80 + 3);
    _ = try e.feedAll("\x7f\x7f\x7f\x7f");
    try std.testing.expectEqualStrings("see ", e.line());
    _ = try e.feedAll("\x1a");
    try std.testing.expectEqualStrings("see [pasted 1: 20 lines]", e.line());
}

test "the mark of a paste is one thing: no key cuts into it" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    const e = &t.ed;
    const long: [20][4]u8 = @splat("row\r".*);
    const m = "[pasted 1: 20 lines]";
    for ([_]struct { []const u8, []const u8, usize }{
        .{ "\x17", "a ", 2 }, // Ctrl+W
        .{ "\x1b[D\x1b[3~", "a ", 2 }, // left, Delete
        .{ "\x1b[D\x1b[Cx", "a " ++ m ++ "x", 3 + m.len }, // left and right step over it
        .{ "\x1b[1;5Dx", "a x" ++ m, 3 }, // a word to the left
        .{ "\x01\x1b[1;5C\x1b[1;5Cx", "a " ++ m ++ "x", 3 + m.len }, // and to the right
        .{ "\x17\x19", "a " ++ m, 2 + m.len }, // Ctrl+Y puts it back
        .{ "\x1b[D\x0b", "a ", 2 }, // Ctrl+K before it
    }) |x| {
        e.reset();
        for ([_][]const u8{ "a \x1b[200~", @ptrCast(&long), "\x1b[201~", x[0] }) |s| _ = try e.feedAll(s);
        errdefer std.debug.print("{f}\n", .{std.ascii.hexEscape(x[0], .lower)});
        try std.testing.expectEqualStrings(x[1], e.line());
        try std.testing.expectEqual(x[2], e.cur);
        const all = try e.full(std.testing.allocator);
        defer std.testing.allocator.free(all);
        try std.testing.expectEqual(std.mem.indexOf(u8, x[1], m) != null, std.mem.indexOf(u8, all, "row\nrow\n") != null);
    }
}

test "Up and Down go by the rows on screen" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    const e = &t.ed;
    e.width = 10;
    _ = try e.feedAll("fix the slug test now"); // "fix the " "slug test " "now"
    _ = try e.feedAll("\x1b[A");
    try std.testing.expectEqual(@as(usize, 11), e.cur);
    _ = try e.feedAll("\x1b[A");
    try std.testing.expectEqual(@as(usize, 3), e.cur);
    _ = try e.feedAll("\x1b[B\x1b[B");
    try std.testing.expectEqual(@as(usize, 21), e.cur);
}

test "marked text: typing replaces it, Backspace deletes it, an arrow drops it" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    const e = &t.ed;
    const eq = std.testing.expectEqualStrings;
    _ = try e.feedAll("fix the slug now");
    e.selectWord(9); // in "slug"
    try std.testing.expectEqual([2]usize{ 8, 12 }, e.selected().?);
    try std.testing.expect(e.cur == 12 and e.anchor.? == 8);
    _ = try e.feedAll("X");
    try eq("fix the X now", e.line());
    try std.testing.expect(e.cur == 9 and e.selected() == null);
    _ = try e.feedAll("\x1a"); // Ctrl+Z takes the replaced word back
    try eq("fix the slug now", e.line());
    e.selectWord(9);
    _ = try e.feedAll("\x7f"); // Backspace
    try eq("fix the  now", e.line());
    try std.testing.expect(e.cur == 8 and e.selected() == null);
    e.selectWord(5); // "the"
    _ = try e.feedAll("\x1b[D"); // Left: the mark goes, the cursor moves from its end
    try std.testing.expect(e.selected() == null and e.cur == 6);
    try eq("fix the  now", e.line());
    e.selectWord(5);
    _ = try e.feedAll("\x1b[C"); // Right
    try std.testing.expect(e.selected() == null and e.cur == 8);
}

test "marked text: a paste mark is whole, by word and by drag, and taken in full" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    const e = &t.ed;
    const a = std.testing.allocator;
    const long: [20][4]u8 = @splat("row\r".*);
    const m = "[pasted 1: 20 lines]";
    for ([2][]const u8{ "see \x1b[200~", @ptrCast(&long) }) |s| _ = try e.feedAll(s);
    _ = try e.feedAll("\x1b[201~ ok");
    try std.testing.expectEqualStrings("see " ++ m ++ " ok", e.line());
    const at = std.mem.indexOf(u8, e.line(), m).?;
    e.selectWord(at + 3);
    try std.testing.expectEqual([2]usize{ at, at + m.len }, e.selected().?);
    const got = try e.taken(a);
    defer a.free(got);
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(a);
    for (0..20) |_| try want.appendSlice(a, "row\n");
    try std.testing.expectEqualStrings(want.items, got); // the paste, not its mark
    _ = try e.feedAll("\x7f");
    try std.testing.expectEqualStrings("see  ok", e.line());
    e.reset();
    for ([2][]const u8{ "see \x1b[200~", @ptrCast(&long) }) |s| _ = try e.feedAll(s);
    _ = try e.feedAll("\x1b[201~ ok");
    e.dragSel(2, at + 1); // from before the mark into it: all of the mark is in
    try std.testing.expectEqual([2]usize{ 2, at + m.len }, e.selected().?);
    _ = try e.feedAll("X");
    try std.testing.expectEqualStrings("seX ok", e.line());
    const all = try e.full(a);
    defer a.free(all);
    try std.testing.expect(std.mem.indexOf(u8, all, "row") == null);
}

test "marked text: the line over its newline, extended both ways and dragged backwards" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    const e = &t.ed;
    const eq = std.testing.expectEqualStrings;
    try e.setLine("one two\nthree four five");
    e.selectLine(10);
    try std.testing.expectEqual([2]usize{ 8, 23 }, e.selected().?);
    _ = try e.feedAll("x");
    try eq("one two\nx", e.line());
    try e.setLine("one two\nthree four five");
    e.selectLine(4);
    try std.testing.expectEqual([2]usize{ 0, 7 }, e.selected().?);
    _ = try e.feedAll("\x7f");
    try eq("\nthree four five", e.line());
    // Shift+click: extend from the fixed end, both ways
    try e.setLine("alpha beta gamma");
    e.place(0);
    e.extendSel(0, 7);
    try std.testing.expectEqual([2]usize{ 0, 8 }, e.selected().?);
    try std.testing.expect(e.anchor.? == 0 and e.cur == 8);
    e.extendSel(0, 12);
    try std.testing.expectEqual([2]usize{ 0, 13 }, e.selected().?);
    e.place(e.line().len);
    e.extendSel(e.line().len, 6);
    try std.testing.expectEqual([2]usize{ 6, 16 }, e.selected().?);
    try std.testing.expect(e.anchor.? == 16 and e.cur == 6);
    _ = try e.feedAll("b");
    try eq("alpha b", e.line());
    // a drag backwards includes the letter it started on, as one forwards does
    try e.setLine("fix the slug now");
    e.dragSel(11, 8);
    try std.testing.expectEqual([2]usize{ 8, 12 }, e.selected().?);
    try std.testing.expect(e.anchor.? == 12 and e.cur == 8);
    e.dragSel(8, 11);
    try std.testing.expectEqual([2]usize{ 8, 12 }, e.selected().?);
    try std.testing.expect(e.anchor.? == 8 and e.cur == 12);
}

test "reverse search: Down goes to the next newer match" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    const e = &t.ed;
    for ([_][]const u8{ "m1", "x", "m2", "m3" }) |h| try t.hist.add(h);
    _ = try e.feedAll("\x12");
    _ = try e.feedAll("m");
    try std.testing.expectEqualStrings("m3", e.line());
    _ = try e.feedAll("\x1b[A");
    _ = try e.feedAll("\x1b[A");
    try std.testing.expectEqualStrings("m1", e.line());
    _ = try e.feedAll("\x1b[B");
    try std.testing.expectEqualStrings("m2", e.line());
    _ = try e.feedAll("\x1b[B");
    _ = try e.feedAll("\x1b[B"); // the newest match stays
    try std.testing.expectEqualStrings("m3", e.line());
}
