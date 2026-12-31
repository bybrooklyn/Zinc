//! Text and pictures that are pasted into the line.
const std = @import("std");
pub const term = @import("../screen/term.zig");
pub const Chat = @import("../repl.zig").Chat;
const shutdown = @import("../../../operating_systems/shutdown.zig");
const loop_test = @import("../loop_test.zig");
pub const History = loop_test.History;
pub const Composer = loop_test.Composer;
pub const Typed = loop_test.Typed;

test "chat composer: a paste whose end comes in two parts, or never, does not hold the line" {
    const a = std.testing.allocator;
    var c: Chat = undefined;
    c.audit = .{};
    c.eng = .{ .local = undefined }; // a letter asks who answers
    c.gpa = a;
    c.io = std.testing.io;
    c.coder = null;
    c.leave = .{};
    c.whole = .init(false);
    c.refill = null;
    c.attached = .{ .gpa = a, .io = c.io };
    var hist = History.init(a, 10);
    defer hist.deinit();
    var b: Composer = .{ .c = &c, .dock = .{ .gpa = a, .io = c.io }, .ed = .init(a, &hist), .menu = .{ .gpa = a, .io = c.io }, .waiting = .{ .gpa = a } };
    defer b.deinit();
    const Case = struct { []const struct { []const u8, i64 }, []const u8 };
    for ([_]Case{
        .{ &.{ .{ "\x1b[200~one\rtwo\x1b[2", 0 }, .{ "", 70 }, .{ "01~", 5 } }, "one\ntwo" }, // a slow line cuts the mark
        .{ &.{ .{ "\x1b[200~one\r", 0 }, .{ "", 500 }, .{ "\x7f", 400 } }, "one" }, // lost: the user's next key ends it,
        .{ &.{ .{ "\x1b[200~one\x1b[20", 0 }, .{ "\x1b[D", 400 }, .{ "x", 9 } }, "onxe" },
        .{ &.{ .{ "\x1b[200~one", 0 }, .{ "", 3100 } }, "one" }, // or time does
        .{ &.{ .{ "\x1b[200~one\rtwo", 0 }, .{ "\r", 5 }, .{ "three\x1b[201~", 5 } }, "one\ntwo\nthree" }, // (a part of it)
        .{ &.{.{ "\x1b[200~\x04a\x03b\x0c\x0f\x16c\x1b[201~", 0 }}, "abc" }, // no byte in it is a command
    }) |x| {
        b.ed.reset();
        for (x[0]) |part| _ = b.heard(part[0], part[1]);
        try std.testing.expectEqualStrings(x[1], b.ed.line());
        try std.testing.expect(!b.ed.pasting and !b.eof and !b.waiting.any());
    }
    _ = b.heard("\x1b[200~one", 0);
    _ = b.heard("", 2900);
    try std.testing.expect(b.ed.pasting); // a slow line: there may be more
    b.busy = true;
    _ = b.heard("\x03", 5);
    try std.testing.expect(!b.ed.pasting and Composer.stopped(&b));
}

test "chat composer: a pasted picture is a word in the line; Backspace takes it whole, history has its path" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var r: @import("../who_answers/remote.zig").Remote = .{ .gpa = a, .port = 0, .vision = true };
    var c: Chat = undefined;
    c.audit = .{};
    c.gpa = a;
    c.io = std.testing.io;
    c.coder = null;
    c.leave = .{};
    c.whole = .init(false);
    c.refill = null;
    c.eng = .{ .remote = &r };
    c.attached = .{ .gpa = a, .io = c.io };
    defer c.attached.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(c.io, .{ .sub_path = "my pic.png", .data = @embedFile("../../../engine/vision/testdata/noise16.png") });
    const dir = try tmp.dir.realPathFileAlloc(c.io, ".", a);
    defer a.free(dir);
    var hist = History.init(a, 10);
    defer hist.deinit();
    var b: Composer = .{ .c = &c, .dock = .{ .gpa = a, .io = c.io }, .ed = .init(a, &hist), .menu = .{ .gpa = a, .io = c.io }, .waiting = .{ .gpa = a } };
    defer b.deinit();
    b.dock.lock();
    defer b.dock.unlock();
    const T = struct {
        fn type_(x: *Composer, parts: []const []const u8) !void {
            for (parts) |s| for (s) |ch| if (x.ed.parser.feed(ch)) |k| try x.key(k);
        }
    };
    try T.type_(&b, &.{ "why is \x1b[200~'", dir, "/my pic.png'\x1b[201~" });
    try std.testing.expectEqualStrings("why is [my pic.png] ", b.ed.line());
    try T.type_(&b, &.{"\x7f\x7f"});
    try std.testing.expectEqualStrings("why is ", b.ed.line());
    try T.type_(&b, &.{ "@\"", dir, "/my pic.png\" red\r" });
    try std.testing.expectEqualStrings("why is [my pic.png] red", b.waiting.items.items[0].what.line.shown);
    const kept = try std.fmt.allocPrint(a, "why is @\"{s}/my pic.png\" red", .{dir});
    defer a.free(kept);
    try std.testing.expectEqualStrings(kept, hist.items.items[0]);
    try T.type_(&b, &.{"\x1b[200~plain text.png\x1b[201~"});
    try std.testing.expectEqualStrings("plain text.png", b.ed.line());
}

/// What a terminal with a clipboard of its own sends for Cmd+V: the list, then the text that was asked for.
const Pasted = struct {
    x: *Typed,

    fn begins(p: Pasted) !void {
        p.x.b.clips = .{ .gpa = std.testing.allocator, .on = true, .events = true };
        p.x.b.ed.parser.clips = &p.x.b.clips;
        try p.x.keys_("\x1b]5522;type=read:status=OK:pw=b25jZQ==\x1b\\\x1b]5522;type=read:status=DATA:mime=Lg==;dGV4dC9wbGFpbg==\x1b\\\x1b]5522;type=read:status=DONE\x1b\\");
        try std.testing.expect(p.x.b.clips.state == .data);
    }

    fn comes(p: Pasted, what: []const u8) !void {
        var w: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer w.deinit();
        const n = p.x.b.clips.n;
        try w.writer.print("\x1b]5522;type=read:status=OK:id=z{d}\x1b\\\x1b]5522;type=read:status=DATA:id=z{d};{b64}\x1b\\\x1b]5522;type=read:status=DONE:id=z{d}\x1b\\", .{ n, n, what, n });
        try p.x.keys_(w.written());
    }
};

test "chat composer: what is typed behind a paste that is still on its way stays behind it, Enter too" {
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const p: Pasted = .{ .x = &x };
    try x.keys_("explain this: ");
    try p.begins();
    try x.keys_(" please\r");
    try std.testing.expect(!x.b.waiting.any());
    try p.comes("the text");
    const m = x.b.waiting.pop() orelse return error.TestNotSent;
    defer m.line.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("explain this: the text please", m.line.shown);
    try std.testing.expectEqualStrings("", x.line());
}

test "chat composer: a paste that does not come sends nothing, and what was typed is there; Esc and Ctrl+C do not wait for it" {
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const p: Pasted = .{ .x = &x };
    try x.keys_("explain this:");
    try p.begins();
    try x.keys_(" ok\r");
    try x.b.clipped(.{ .no = x.b.clips.late(std.math.maxInt(i64)).? });
    try std.testing.expect(!x.b.waiting.any());
    try std.testing.expectEqualStrings("explain this: ok", x.line());
    try p.begins();
    try x.keys_("\x03"); // the line goes, at once
    try std.testing.expectEqualStrings("", x.line());
}

test "chat composer: a paste with the line ends of Windows has no empty lines between" {
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const p: Pasted = .{ .x = &x };
    try p.begins();
    try p.comes("a\r\nb\rc\n\nd");
    try std.testing.expectEqualStrings("a\nb\nc\n\nd", x.line());
}

test "chat composer: stopped and brought back with fg, the terminal is the chat's again" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const p = @import("../../../operating_systems/shutdown_test.zig").Pty.open() orelse return error.SkipZigTest;
    defer p.close();
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const c = std.c;
    var was: c.Sigaction = undefined;
    _ = c.sigaction(.CONT, null, &was);
    defer _ = c.sigaction(.CONT, &was, null);
    term.watchResize();
    _ = term.continued();
    var raw = try term.Raw.enter(p.s, &x.none.writer);
    defer raw.leave();
    x.b.tty = &raw;
    try shutdown.tcset(p.s, raw.saved); // as a shell leaves it
    _ = c.kill(c.getpid(), .CONT);
    for (0..200) |_| {
        if (term.continued()) break;
        try std.Io.sleep(x.c.io, .fromMilliseconds(5), .awake);
    } else return error.NotHeard;
    x.b.dock.lock();
    x.b.resumed();
    x.b.dock.unlock();
    try std.testing.expect(!(try shutdown.tcget(p.s)).lflag.ECHO and x.b.dock.anew);
}
