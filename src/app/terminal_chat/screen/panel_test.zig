//! Tests of panel.zig.
const std = @import("std");
const keys = @import("../typing/keys.zig");
const text = @import("text.zig");
const panel = @import("panel.zig");
const Question = panel.Question;
const Panel = panel.Panel;

fn press(p: *Panel, s: []const u8) !void {
    var ps: keys.Parser = .{};
    for (s) |b| if (ps.feed(b)) |k| try p.key(k);
}

const two = [_]Question{
    .{ .head = "Start mode", .text = "Which mode should it start in?", .choices = &.{ .{ .label = "Auto", .note = "It just works." }, .{ .label = "Ask first" } } },
    .{ .head = "Extras", .text = "Which of these?", .many = true, .choices = &.{ .{ .label = "Tests" }, .{ .label = "Docs" }, .{ .label = "Types" } } },
};

test "a panel: one question is answered by its choice, its number, its letter or by typing" {
    const a = std.testing.allocator;
    const q = [_]Question{.{ .text = "Allow this?", .other = "No, do this instead", .choices = &.{ .{ .label = "Yes", .letter = 'y' }, .{ .label = "Always" }, .{ .label = "No", .letter = 'n' } } }};
    for ([_]struct { []const u8, []const u8 }{ .{ "\r", "Yes" }, .{ "\x1b[B\r", "Always" }, .{ "3\r", "No" }, .{ "n\r", "No" }, .{ "Y\r", "Yes" }, .{ "\x1b[Ause make\x7f\x7fx\r", "use max" }, .{ "4then go\r", "then go" } }) |x| {
        var p: Panel = .init(a, "Ask", &q);
        defer p.deinit();
        try press(&p, x[0]);
        var b: [64]u8 = undefined;
        try std.testing.expect(p.state == .done);
        try std.testing.expectEqualStrings(x[1], p.answer(&b, 0));
    }
    var p: Panel = .init(a, "Ask", &q);
    defer p.deinit();
    try press(&p, "4\rz"); // nothing typed: no answer yet
    try std.testing.expect(p.state == .open);
    try p.key(.escape);
    try std.testing.expect(p.state == .closed);
}

test "a panel: a click marks, a click on the marked one takes, tabs open, and the wheel stops at the ends" {
    const a = std.testing.allocator;
    var p: Panel = .init(a, "Ask", &two);
    defer p.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var d = try p.draw(&out.writer, 70, 30, false);
    // tabs, "", the question, "", Auto with its note, Ask first, Something else, "", the keys
    for ([_]struct { usize, usize, bool }{ .{ 5, 1, false }, .{ 4, 0, false }, .{ 4, 0, true }, .{ 6, 2, false }, .{ 7, 2, false }, .{ 2, 2, false } }) |x| {
        try std.testing.expectEqual(x[2], p.click(&d, x[0], 5));
        try std.testing.expectEqual(x[1], p.cur[0]);
    }
    var row = std.mem.splitScalar(u8, out.written(), '\n');
    const names = row.first(); // "  Ask [ Start mode ]   Extras    Send   "
    for ([_][]const u8{ "Start", "Extras", "Send" }, 0..) |n, i| {
        try std.testing.expect(!p.click(&d, 0, std.mem.indexOf(u8, names, n).? + 1));
        try std.testing.expectEqual(i, p.tab);
    }
    out.clearRetainingCapacity();
    d = try p.draw(&out.writer, 70, 30, false); // the answers: a click on one goes back to it, one on the last row sends
    for (d.end..d.end + 8) |y| { // only what the pointer is a hand over sends them, not the keys under it
        errdefer std.debug.print("row {d}, end {d}\n", .{ y, d.end });
        try std.testing.expectEqual(p.takes(&d, y, 5), p.click(&d, y, 5));
    }
    try std.testing.expect(p.click(&d, 5, 5) and !p.click(&d, 3, 5) and p.tab == 1);
    for ([_]isize{ -1, 1, 1, 1, 1, 1 }) |by| p.turn(by);
    try std.testing.expect(p.cur[1] == 3 and p.state == .open);
}

test "a panel: a paste is an answer in words, never a choice" {
    const a = std.testing.allocator;
    const q = [_]Question{.{ .text = "Run this?", .other = "No, do this instead", .choices = &.{ .{ .label = "Yes", .letter = 'y' }, .{ .label = "No", .letter = 'n' } } }};
    var p: Panel = .init(a, "", &q);
    defer p.deinit();
    try press(&p, "\x1b[200~yes, but\r1 test\x03 first\r\x1b[201~");
    try std.testing.expect(p.state == .open and !p.pasting);
    try press(&p, "\r");
    try std.testing.expectEqualStrings("yes, but 1 test first", p.words(0));
    const only = [_]Question{.{ .text = "Which?", .other = "", .choices = q[0].choices }}; // nowhere to type
    var o: Panel = .init(a, "", &only);
    defer o.deinit();
    try press(&o, "\x1b[200~y\r\x1b[201~");
    try std.testing.expect(o.state == .open);
}

test "a panel: several questions go tab by tab, some with several answers, and end at Send" {
    const a = std.testing.allocator;
    var p: Panel = .init(a, "Ask", &two);
    defer p.deinit();
    try press(&p, "\r"); // Auto, and on
    try std.testing.expectEqual(@as(usize, 1), p.tab);
    try press(&p, "1 \x1b[B\r3 "); // Tests on, Docs, Types on (a digit moves, space marks)
    try std.testing.expect(!p.chose(1, 0) and p.chose(1, 1) and p.chose(1, 2));
    try press(&p, "\x1b[C");
    try std.testing.expect(p.tab == 2 and p.state == .open);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    _ = try p.draw(&out.writer, 60, 30, false);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Docs, Types") != null);
    try press(&p, "\x1b[D");
    try std.testing.expectEqual(@as(usize, 1), p.tab);
    try press(&p, "\x1b[C\r");
    try std.testing.expect(p.state == .done);
}

test "a panel: what it draws, and that it keeps to the window" {
    const a = std.testing.allocator;
    var p: Panel = .init(a, "Ask", &two);
    defer p.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    _ = try p.draw(&out.writer, 70, 30, false);
    try std.testing.expectEqualStrings(
        \\  Ask [ Start mode ]   Extras    Send   
        \\
        \\  Which mode should it start in?
        \\
        \\› 1. Auto   It just works.
        \\  2. Ask first
        \\  3. Something else
        \\
        \\  enter takes it   ←→ switch   esc cancels
        \\
    , out.written());
    const long = [_]Question{.{ .text = "Which?", .choices = &.{.{ .label = "Auto", .note = "Edits and commands just run, and what cannot come back asks." }}, .other = "" }};
    var lp: Panel = .init(a, "", &long);
    defer lp.deinit();
    out.clearRetainingCapacity();
    _ = try lp.draw(&out.writer, 44, 30, false);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\n     Edits and commands just run, and what\n     cannot come back asks.\n") != null);
    try press(&p, "\x1b[Ahello wörld");
    for ([_]usize{ 70, 30, 20 }) |w| for ([_]usize{ 30, 8, 5 }) |h| {
        out.clearRetainingCapacity();
        const d = try p.draw(&out.writer, w, h, false);
        var it = std.mem.splitScalar(u8, out.written(), '\n');
        while (it.next()) |l| try std.testing.expect(text.width(l) <= w);
        try std.testing.expect(d.cursor.?.col < w and std.mem.indexOf(u8, out.written(), "wörld") != null);
        var row = std.mem.splitScalar(u8, out.written(), '\n');
        for (0..d.cursor.?.row) |_| _ = row.next();
        try std.testing.expect(std.mem.endsWith(u8, row.next().?, "wörld"));
    };
}

test "a panel: a letter or a digit only moves the mark, Enter takes it; a typed sentence grants no always (audit)" {
    const a = std.testing.allocator;
    const q = [_]Question{.{ .text = "Run this?", .other = "Say what to do instead", .choices = &.{ .{ .label = "Yes", .letter = 'y' }, .{ .label = "Always in this chat", .letter = 'a' }, .{ .label = "No", .letter = 'n' } } }};
    var p: Panel = .init(a, "Ask", &q);
    defer p.deinit();
    try press(&p, "a");
    try std.testing.expect(p.state == .open and p.cur[0] == 1 and p.picked[0] == 0); // 'a' alone takes nothing
    try press(&p, "and only the tests");
    try std.testing.expect(p.state == .open and p.picked[0] == 0); // its letters only moved the mark
    try press(&p, "2");
    try std.testing.expect(p.state == .open and p.cur[0] == 1 and p.picked[0] == 0);
    try press(&p, "\r");
    var b: [64]u8 = undefined;
    try std.testing.expect(p.state == .done);
    try std.testing.expectEqualStrings("Always in this chat", p.answer(&b, 0));
    // PageUp/PageDown move the mark a page at a time
    var r: Panel = .init(a, "", &.{.{ .text = "Which?", .other = "", .choices = &.{ .{ .label = "1" }, .{ .label = "2" }, .{ .label = "3" }, .{ .label = "4" }, .{ .label = "5" }, .{ .label = "6" }, .{ .label = "7" }, .{ .label = "8" } } }});
    defer r.deinit();
    try r.key(.page_down);
    try std.testing.expectEqual(@as(usize, 5), r.cur[0]);
    try r.key(.page_down);
    try std.testing.expectEqual(@as(usize, 7), r.cur[0]);
    try r.key(.page_up);
    try std.testing.expectEqual(@as(usize, 2), r.cur[0]);
}

test "a panel: a short window keeps the question's start and the marked answer (audit)" {
    const a = std.testing.allocator;
    const q = [_]Question{.{ .text = "one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty", .also = "also also also also also also also also also also also also also also also also also also also also also also", .choices = &.{ .{ .label = "Yes" }, .{ .label = "No" } } }};
    var p: Panel = .init(a, "", &q);
    defer p.deinit();
    try press(&p, "\x1b[B"); // the mark on No
    for ([_]usize{ 8, 6 }) |high| {
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        const d = try p.draw(&out.writer, 40, high, false);
        try std.testing.expect(std.mem.count(u8, out.written(), "\n") <= high);
        try std.testing.expect(d.end <= high);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "one two three") != null); // the question's start
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "2. No") != null); // the marked answer
    }
}

test "a panel: a key that is typed does not show, and can be read once it is taken" {
    const a = std.testing.allocator;
    const q = [_]Question{.{ .text = "The key", .choices = &.{}, .other = "Paste it here", .secret = true }};
    var p: Panel = .init(a, "", &q);
    defer p.deinit();
    try press(&p, "sk-abc\x1b[200~123\x1b[201~");
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const d = try p.draw(&out.writer, 40, 20, false);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "*********") != null and std.mem.indexOf(u8, out.written(), "sk-") == null and std.mem.indexOf(u8, out.written(), "123") == null);
    try std.testing.expect(d.cursor != null);
    try press(&p, "\r");
    try std.testing.expectEqualStrings("sk-abc123", p.words(0));
}

const three = [_]Question{
    .{ .head = "Git", .text = "Keep your name in ~/.gitconfig?", .note = "The one in utils has none.", .choices = &.{ .{ .label = "Keep it, add the rest", .note = "your name, and the aliases from utils", .first = true }, .{ .label = "Take the one from utils", .note = "git no longer knows who you are" } } },
    .{ .head = "Zshrc", .text = "Keep your two lines in ~/.zshrc?", .choices = &.{ .{ .label = "Keep them" }, .{ .label = "Drop them" } } },
    .{ .head = "Shell", .text = "Switch to zsh?", .choices = &.{ .{ .label = "Switch" }, .{ .label = "Stay" } } },
};

fn shows(p: *Panel, width: usize, high: usize, want: []const u8) !Panel.Drawn {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const d = try p.draw(&out.writer, width, high, false);
    try std.testing.expectEqualStrings(want, out.written());
    return d;
}

test "a panel: the notes stand beside the answers where there is room, else under them, and the one to take is named at the end" {
    const a = std.testing.allocator;
    var p: Panel = .init(a, "Ask", three[0..1]);
    defer p.deinit();
    _ = try shows(&p, 100, 30,
        \\  Keep your name in ~/.gitconfig?
        \\  The one in utils has none.
        \\
        \\› 1. Keep it, add the rest     your name, and the aliases from utils   recommended
        \\  2. Take the one from utils   git no longer knows who you are
        \\  3. Something else
        \\
        \\  enter takes it   esc cancels
        \\
    );
    const d = try shows(&p, 60, 30,
        \\  Keep your name in ~/.gitconfig?
        \\  The one in utils has none.
        \\
        \\› 1. Keep it, add the rest   recommended
        \\     your name, and the aliases from utils
        \\  2. Take the one from utils
        \\     git no longer knows who you are
        \\  3. Something else
        \\
        \\  enter takes it   esc cancels
        \\
    );
    try std.testing.expect(!p.click(&d, 6, 9) and p.cur[0] == 1); // a note belongs to its answer
}

test "a panel: the last page has a row for each question, Up and Enter change one, and then it is there again" {
    const a = std.testing.allocator;
    var p: Panel = .init(a, "Ask", &three);
    defer p.deinit();
    try press(&p, "\r\x1b[C2\r"); // the second one stays open
    const d = try shows(&p, 80, 30,
        \\  Ask  Git ✓  Zshrc    Shell ✓ [ Send ]  
        \\
        \\  Keep your name in ~/.gitconfig?    Keep it, add the rest
        \\  Keep your two lines in ~/.zshrc?   no answer
        \\  Switch to zsh?                     Stay
        \\
        \\› Send
        \\
        \\  enter sends them   ↑ changes one   esc cancels
        \\
    );
    try press(&p, "\x1b[A\x1b[A");
    _ = try shows(&p, 40, 30,
        \\  Ask  Zshrc    Shell ✓ [ Send ]  
        \\
        \\  Keep your name in ~/.gitconfig?
        \\    Keep it, add the rest
        \\› Keep your two lines in ~/.zshrc?
        \\    no answer
        \\  Switch to zsh?
        \\    Stay
        \\
        \\  Send
        \\
        \\  enter changes it   ↓ to send
        \\
    );
    try press(&p, "\r");
    try std.testing.expect(p.tab == 1 and p.state == .open);
    try press(&p, "1\r"); // and back, not on to the third
    try std.testing.expect(p.tab == 3 and p.state == .open and p.answered(1));
    try std.testing.expect(!p.click(&d, 4, 5) and p.tab == 2);
    try press(&p, "1\r");
    try std.testing.expect(p.tab == 3);
    p.turn(-1);
    p.turn(5);
    try press(&p, "\r");
    var b: [64]u8 = undefined;
    try std.testing.expect(p.state == .done);
    try std.testing.expectEqualStrings("Switch", p.answer(&b, 2));
}

test "a panel: a command stands over its answers, Ctrl+O has all of a long one, and no key of that answers" {
    const a = std.testing.allocator;
    const cmd = "a\nb\nc\nd\ne\nf\ng\nsudo h\ni";
    const q = [_]Question{.{ .text = "Run this with sudo?", .note = "It asks for more rights.", .block = cmd, .hot = &.{.{ 14, 18 }}, .other = "Say what to do instead", .choices = &.{ .{ .label = "Run it", .letter = 'y' }, .{ .label = "Do not run it", .letter = 'n' } } }};
    var p: Panel = .init(a, "", &q);
    defer p.deinit();
    const d = try shows(&p, 60, 30,
        \\  Run this with sudo?
        \\  It asks for more rights.
        \\
        \\    a
        \\    b
        \\    c
        \\    … 4 more lines
        \\    sudo h
        \\    … 1 more line   ctrl+o shows all of it
        \\
        \\› 1. Run it
        \\  2. Do not run it
        \\  3. Say what to do instead
        \\
        \\  enter takes it   esc says no
        \\
    );
    try std.testing.expect(d.at[0] == 10 and !p.click(&d, 7, 5) and p.cur[0] == 0);
    for ([_][]const u8{ "sudo h\n    i\n    ctrl+o folds it", "ctrl+o shows all of it" }) |want| {
        try press(&p, "\x0f");
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        _ = try p.draw(&out.writer, 60, 30, false);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), want) != null and p.state == .open);
    }
    // in a low window something of the command is still there, and the answers too
    for ([_]usize{ 12, 9, 7 }) |high| for ([_]bool{ false, true }) |all| {
        p.all = if (all) 0 else null;
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        const x = try p.draw(&out.writer, 60, high, false);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), if (all) "    a\n" else "    sudo h") != null and std.mem.indexOf(u8, out.written(), "1. Run it") != null);
        try std.testing.expect(x.at[0] < x.end);
        var it = std.mem.splitScalar(u8, out.written(), '\n');
        for (0..x.at[0]) |_| _ = it.next();
        try std.testing.expect(std.mem.indexOf(u8, it.next().?, "1. Run it") != null);
    };
}
