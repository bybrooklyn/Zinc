//! The line itself: its history, drafts, completions and commands.
const std = @import("std");
pub const term = @import("../screen/term.zig");
const start_zig = @import("../saved_chats/start.zig");
pub const theme = @import("../screen/theme.zig");
pub const Chat = @import("../repl.zig").Chat;
const cmds = @import("../slash_commands/commands.zig");
const loop_test = @import("../loop_test.zig");
pub const History = loop_test.History;
pub const Composer = loop_test.Composer;
pub const Typed = loop_test.Typed;

test "chat composer: Enter does not wait for the history's file, nor any key after it; files that are put back are not stopped half way" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const dir = try t.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const path = try std.fs.path.join(a, &.{ dir, "chat_history" });
    defer a.free(path);
    var c: Chat = undefined;
    c.audit = .{};
    c.gpa = a;
    c.io = io;
    c.coder = null;
    c.leave = .{};
    c.whole = .init(false);
    c.refill = null;
    c.attached = .{ .gpa = a, .io = io };
    var hist = History.init(a, 10);
    defer hist.deinit();
    hist.open(io, path);
    const Held = struct { // another program has the file for three seconds, or the drive is busy with something else
        f: std.Io.File,
        go: std.atomic.Value(bool) = .init(false),
        fn letGo(h: *@This()) void {
            for (0..3000) |_| if (h.go.load(.acquire)) break else std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
            h.f.close(std.testing.io);
        }
    };
    var held: Held = .{ .f = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .lock = .exclusive }) };
    const th = try std.Thread.spawn(.{}, Held.letGo, .{&held});
    defer th.join();
    defer held.go.store(true, .release);
    var b: Composer = .{ .c = &c, .dock = .{ .gpa = a, .io = io }, .ed = .init(a, &hist), .menu = .{ .gpa = a, .io = io }, .waiting = .{ .gpa = a } };
    defer b.deinit();
    const t0 = term.nowMs();
    _ = b.heard("hello\rx", 0);
    try std.testing.expect(term.nowMs() - t0 < 100);
    try std.testing.expectEqualStrings("x", b.ed.line());
    try std.testing.expectEqual(@as(usize, 1), b.waiting.lines());
    b.busy = true;
    c.whole.store(true, .release);
    try b.key(.escape);
    try b.key(.interrupt);
    try std.testing.expect(!Composer.stopped(&b) and b.said_n > 0);
    c.whole.store(false, .release);
    try b.key(.escape);
    try std.testing.expect(Composer.stopped(&b));
}

test "chat composer: ? shows the keys and is no message; Esc twice at rest goes back to a message" {
    const a = std.testing.allocator;
    var c: Chat = undefined;
    c.audit = .{};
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
    const T = struct {
        fn keys_(x: *Composer, s: []const u8) !void {
            for (s) |ch| if (x.ed.parser.feed(ch)) |k| try x.key(k);
        }
    };
    try T.keys_(&b, "?");
    try std.testing.expect(b.menu.open() and b.menu.rows().len == cmds.keys.len);
    try T.keys_(&b, "\r");
    try std.testing.expect(!b.waiting.any() and b.ed.line().len == 0 and !b.menu.open());
    try T.keys_(&b, "? no"); // what begins so is a message
    try std.testing.expect(!b.menu.open());
    try b.key(.escape); // the draft first
    try std.testing.expect(b.ed.line().len == 0 and !b.waiting.any());
    try b.key(.escape);
    try std.testing.expect(!b.waiting.any());
    try b.key(.escape);
    const x = b.next().?;
    defer x.line.deinit(a);
    try std.testing.expectEqualStrings("/rewind", x.line.shown);
    b.busy = false;
    try b.key(.escape); // one alone, long after, does nothing
    b.esc_at -= 5000;
    try b.key(.escape);
    try std.testing.expect(!b.waiting.any());
    // pressed on and on they stop the work, on the screen at once, and nothing else: no way back, no way out
    b.esc_at = 0;
    b.quit_by = 0;
    for ([_]@import("../typing/keys.zig").Key{ .escape, .interrupt }) |k| {
        b.stop.store(false, .release);
        b.busy = true;
        try b.key(k);
        try std.testing.expect(b.stop.load(.acquire) and b.ending(term.nowMs()));
        b.busy = false;
        for (0..6) |_| try b.key(k);
        try std.testing.expect(!b.waiting.any() and b.esc_at == 0 and b.quit_by == 0 and !b.eof);
    }
    b.stop.store(false, .release);
    c.refill = try a.dupe(u8, "make b"); // what /rewind gives back
    try b.push(.wake);
    _ = b.next();
    try std.testing.expectEqualStrings("make b", b.ed.line());
}

test "chat composer: Up goes on through what was sent, over commands too; one that is changed has its list again" {
    const a = std.testing.allocator;
    var c: Chat = undefined;
    c.audit = .{};
    c.gpa = a;
    c.io = std.testing.io;
    c.coder = null;
    c.leave = .{};
    c.whole = .init(false);
    c.refill = null;
    c.attached = .{ .gpa = a, .io = c.io };
    var hist = History.init(a, 10);
    defer hist.deinit();
    const sent = [_][]const u8{ "fix it", "/model", "?", "see @src", "/clear" };
    for (sent) |s| try hist.add(s);
    var b: Composer = .{ .c = &c, .dock = .{ .gpa = a, .io = c.io }, .ed = .init(a, &hist), .menu = .{ .gpa = a, .io = c.io }, .waiting = .{ .gpa = a } };
    defer b.deinit();
    var i: usize = sent.len;
    while (i > 0) {
        i -= 1;
        try b.key(.up);
        try std.testing.expectEqualStrings(sent[i], b.ed.line());
        try std.testing.expect(!b.menu.open());
    }
    try b.key(.down);
    try std.testing.expectEqualStrings("/model", b.ed.line());
    try b.key(.backspace);
    try std.testing.expect(b.menu.open()); // it is being typed now
    try b.key(.enter);
    b.ed.reset();
}

test "chat composer: Up off the list's first row goes on to what was sent; Down and choosing still work" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const eq = std.testing.expectEqualStrings;
    try x.hist.add("fix it");
    try x.hist.add("/undo");
    try x.keys_("/m");
    try std.testing.expect(x.b.menu.open() and x.b.menu.atFirst());
    try x.keys_("\x1b[B"); // Down still moves in the list
    try std.testing.expectEqual(@as(usize, 1), x.b.menu.sel);
    try x.keys_("\x1b[A");
    try std.testing.expect(x.b.menu.atFirst());
    try x.keys_("\x1b[A"); // off the first row: on to what was sent, not round to the last row
    try eq("/undo", x.line());
    try std.testing.expect(!x.b.menu.open());
    try x.keys_("\x1b[A"); // and on through it
    try eq("fix it", x.line());
    try x.keys_("\x1b[B");
    try eq("/undo", x.line());
    try x.keys_("\x1b[B"); // the typed line again, with its list
    try eq("/m", x.line());
    try std.testing.expect(x.b.menu.open() and x.b.menu.atFirst());
    // choosing still lands in the line
    x.b.ed.reset();
    x.b.menu.follow("", 0);
    try x.keys_("/");
    try x.keys_("\x1b[B");
    try std.testing.expectEqual(@as(usize, 1), x.b.menu.sel);
    try x.keys_("\t");
    try eq("/undo", x.line());
}

test "chat composer: Up takes a command queued while Zinc works back into the line, to edit or empty it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const eq = std.testing.expectEqualStrings;
    const a = std.testing.allocator;
    try x.hist.add("fix it");
    x.b.busy = true;
    try x.keys_("/undo\r"); // entered while Zinc works: it waits
    try eq("", x.line());
    try std.testing.expect(x.b.waiting.lines() == 1 and !x.b.menu.open());
    try x.keys_("\x1b[A"); // Up takes it back, like a queued message
    try eq("/undo", x.line());
    try std.testing.expect(x.b.waiting.open != null and x.b.menu.open() and x.b.menu.atFirst());
    try x.keys_("\x1b[A"); // Up again: off the first row, not round the list; it is the first queued one, so it stays
    try eq("/undo", x.line());
    try std.testing.expect(!x.b.menu.open() and x.b.menu.sel == 0 and x.b.waiting.open != null);
    try x.keys_("\x7f\x7f\x7f\x7f\x7f"); // edit it there
    try x.keys_("/clear\r"); // Enter keeps the edit as the queued command
    try eq("", x.line());
    try std.testing.expect(x.b.waiting.lines() == 1 and x.b.waiting.open == null);
    const kept = x.b.waiting.pop().?.line;
    defer kept.deinit(a);
    try eq("/clear", kept.shown);
    try x.keys_("/undo\r");
    try x.keys_("\x1b[A");
    try x.keys_("\x15\r"); // emptied and entered: gone, and not sent
    try eq("", x.line());
    try std.testing.expect(x.b.waiting.lines() == 0 and x.b.waiting.open == null);
}

test "chat composer: a message that is taken at once does not wait first, and a command that is over at once is no work" {
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const b = &x.b;
    try x.keys_("hello\r");
    try std.testing.expect(!x.shows("queued") and b.waiting.any());
    b.held_at = term.nowMs() - 500; // nobody takes it
    try std.testing.expect(x.shows("queued"));
    const m = b.next().?;
    defer m.line.deinit(b.c.gpa);
    try std.testing.expect(b.busy and x.shows("Add a message"));
    b.busy = false;
    b.held_at = 0;
    try x.keys_("/usage\r");
    const c = b.next().?;
    defer c.line.deinit(b.c.gpa);
    try std.testing.expect(b.busy and !x.shows("Add a message") and x.shows("Ask for a change"));
    b.quiet -= 1000; // it takes long
    try std.testing.expect(x.shows("Add a message"));
    b.quiet = term.nowMs();
    b.turn_at = 1; // or a model works
    try std.testing.expect(x.shows("Add a message"));
    b.turn_at = 0;
}

test "chat composer: at the start Tab goes into the chats over the line, Enter opens one; what is typed is always for the line" {
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const eq = std.testing.expectEqualStrings;
    const b = &x.b;
    const all = [_]start_zig.Row{ .{ .title = "an old one", .put = "an old one", .id = "c1" }, .{ .title = "make it dark", .put = "c2", .id = "c2" } };
    try x.keys_("\t"); // nothing is known yet
    try std.testing.expect(b.start.at == null and x.line().len == 0);
    b.start = .{ .on = true, .rows = &all };
    try std.testing.expect(x.shows("make it dark"));
    const row = b.dock.rows - b.dock.h + b.dock.at_row;
    try x.keys_("\t");
    try std.testing.expect(x.shows(theme.pick ++ " " ++ theme.picked ++ "make it dark") and b.dock.hidden and x.shows("enter opens it"));
    try std.testing.expectEqual(row, b.dock.rows - b.dock.h + b.dock.at_row);
    // a letter is for the line, also "j" or "k", and the list lets go; with something typed Tab is no way in
    try x.keys_("k");
    try eq("k", x.line());
    try x.keys_("\t");
    try std.testing.expect(b.start.at == null and x.shows("make it dark"));
    try x.keys_("\x7f\t\x1b[A\x1b[A");
    try std.testing.expect(b.start.at.? == 0);
    try x.keys_("\x1b[B\x1b[B"); // down, and out of it
    try std.testing.expect(b.start.at == null and x.line().len == 0);
    // Enter: the chat goes on, and the start is over
    try x.keys_("\t\r");
    try std.testing.expect(!b.start.on and !x.shows("make it dark"));
    const got = b.waiting.pop().?.line;
    defer got.deinit(b.c.gpa);
    try eq("/resume c2", got.shown);
    // a click opens the row under it; one that only brought the window here marks it
    b.start = .{ .on = true, .rows = &all };
    try std.testing.expect(x.shows("an old one"));
    const y: u16 = @intCast(b.dock.rows - b.dock.h + b.dock.hit.recent);
    b.came = term.nowMs();
    try b.mouse(.{ .what = .press, .y = y, .x = 5 });
    try std.testing.expect(b.start.on and b.start.at.? == 0);
    b.came = 0;
    try b.mouse(.{ .what = .press, .y = y, .x = 5 });
    const old = b.waiting.pop().?.line;
    defer old.deinit(b.c.gpa);
    try eq("/resume an old one", old.shown);
    // one of another folder ends this chat, and says where to go; not over something typed
    if (!start_zig.Then.can) return;
    const far = [_]start_zig.Row{ .{ .name = "bare", .folder = "/a/bare" }, .{ .name = "site", .title = "make it dark", .id = "c9", .folder = "/a/site" } };
    b.start = .{ .on = true, .rows = &far };
    defer start_zig.then = null;
    try x.keys_("hm");
    try b.goOn(1);
    try std.testing.expect(!b.eof and start_zig.then == null and x.shows("first send or empty the line"));
    try x.keys_("\x7f\x7f\t\r");
    try std.testing.expect(b.eof and start_zig.then.?.chat);
    try eq("/a/site", std.mem.sliceTo(&start_zig.then.?.folder, 0));
    try eq("c9", std.mem.sliceTo(&start_zig.then.?.id, 0));
    // sending anything ends the start
    b.eof = false;
    b.start = .{ .on = true, .rows = &far };
    try x.keys_("hello\r");
    try std.testing.expect(!b.start.on);
    b.waiting.pop().?.line.deinit(b.c.gpa);
}

test "chat composer: the rest of a command stands grey behind the cursor; Tab and Right take it, Enter runs it as before" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const eq = std.testing.expectEqualStrings;
    try x.keys_("/mo");
    try std.testing.expect(x.shows("/mo" ++ theme.dim ++ "del" ++ theme.reset));
    try x.keys_("\x1b[C");
    try eq("/model", x.line());
    try std.testing.expect(!x.shows(theme.dim ++ "del"));
    for ([_][2][]const u8{ .{ "/un\t", "/undo" }, .{ "/mo\x1b[D\x1b[C", "/mo" }, .{ "/mdl", "/mdl" }, .{ "/tokens", "/tokens" }, .{ "/", "/" }, .{ "the /mo", "the /mo" }, .{ "please mo", "please mo" } }) |k| {
        x.b.ed.reset();
        x.b.menu.follow("", 0);
        try x.keys_(k[0]);
        errdefer std.debug.print("{s}: {s}, grey \"{s}\"\n", .{ k[0], x.line(), x.b.ghost() });
        try eq(k[1], x.line());
        try eq(if (std.mem.endsWith(u8, k[1], "/mo") and k[1].len == 3) "del" else "", x.b.ghost()); // (back at its end)
    }
    x.b.ed.reset();
    try x.keys_("/mo\x1b[D"); // the cursor is in it
    try eq("", x.b.ghost());
    x.b.ed.reset();
    x.b.dock.cols = 20; // no room for all of it: none, and nothing of the line is covered
    try x.keys_("/instructi");
    try std.testing.expect(x.shows("ons"));
    x.b.dock.cols = 15;
    try std.testing.expect(!x.shows(theme.dim ++ "ons"));
}

test "chat composer: what is run most comes first, after what fits best; a slip is written into the line, and Enter runs it then" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const eq = std.testing.expectEqualStrings;
    try x.keys_("/c");
    try eq("/clear", x.b.menu.rows()[0].name);
    for (0..2) |_| {
        x.b.ed.reset();
        try x.keys_("/context\r");
    }
    try std.testing.expect(x.b.waiting.lines() == 2 and x.b.uses.of("/context") == 2 and x.b.uses.of("/clear") == 0);
    try x.keys_("/c");
    try eq("/context", x.b.menu.rows()[0].name);
    try eq("ontext", x.b.ghost());
    x.b.ed.reset();
    try x.keys_("/");
    try eq("/context", x.b.menu.rows()[0].name);
    for ([_][2][]const u8{ .{ "/cmpact", "/compact" }, .{ "/mdl", "/model" }, .{ "/modle", "/model" }, .{ "/thnik", "/think" } }) |k| {
        x.b.ed.reset();
        const n = x.b.waiting.lines();
        try x.keys_(k[0]);
        errdefer std.debug.print("{s}: {s}\n", .{ k[0], x.line() });
        try eq(k[1], x.b.menu.rows()[0].name);
        try x.keys_("\r");
        try eq(k[1], x.line());
        try std.testing.expectEqual(n, x.b.waiting.lines());
        try x.keys_("\r");
        try std.testing.expectEqual(n + 1, x.b.waiting.lines());
    }
}

test "chat composer: a skill can be begun anywhere in a message; a path, a word with a slash and a command open nothing" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const eq = std.testing.expectEqualStrings;
    x.b.menu.skills = &.{ .{ .name = "/tdd", .desc = "tests first", .arg = .optional, .acts = true }, .{ .name = "/homework", .desc = "home", .arg = .optional, .acts = true } };
    try x.keys_("fix it with /td");
    try std.testing.expect(x.b.menu.rows().len == 1 and x.shows("tests first") and x.b.ghost().len == 0);
    try x.keys_("\r"); // into the message, which is not sent yet
    try eq("fix it with /tdd ", x.line());
    try std.testing.expect(!x.b.waiting.any() and !x.b.menu.open());
    try x.keys_("please\r");
    try std.testing.expectEqual(@as(usize, 1), x.b.waiting.lines());
    for ([_][]const u8{ "look in /home/me", "and/td", "see /di", "see /usr", "a//td", "/plan it, /di" }) |l| {
        x.b.ed.reset();
        try x.keys_(l);
        errdefer std.debug.print("{s}\n", .{l});
        try std.testing.expect(!x.b.menu.open());
    }
    x.b.ed.reset();
    try x.keys_("yes /"); // they show, and Enter still sends
    try std.testing.expect(x.b.menu.rows().len == 2 and !x.b.menu.marked());
    try x.keys_("\r");
    try std.testing.expectEqual(@as(usize, 2), x.b.waiting.lines());
    try x.keys_("a\nuse /h\t");
    try eq("a\nuse /homework ", x.line());
}

test "chat composer: Ctrl+S puts a draft away with its paste; it comes back after what is sent next, or at once" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const eq = std.testing.expectEqualStrings;
    const long: [20][4]u8 = @splat("row\r".*);
    const draft = "why [pasted 1: 20 lines] here";
    for ([_][]const u8{ "why \x1b[200~", @ptrCast(&long), "\x1b[201~ here" }) |s| try x.keys_(s);
    try eq(draft, x.line());
    try std.testing.expect(!x.shows("draft kept"));
    for ([_][]const u8{ "first this\r", "/help\r", "\x13" }, [_]usize{ 1, 2, 2 }) |next, n| {
        try x.keys_("\x13");
        try eq("", x.line());
        try std.testing.expect(x.shows("draft kept, ctrl+s"));
        try x.keys_(next);
        try eq(draft, x.line());
        try std.testing.expect(x.b.waiting.lines() == n and !x.shows("draft kept"));
    }
    const all = try x.b.ed.full(a);
    defer a.free(all);
    try std.testing.expect(std.mem.count(u8, all, "row\n") == 20 and std.mem.endsWith(u8, all, " here"));
    // over another line the two change places: none is lost, also when the chat is left now
    try x.keys_("\x13another\x13");
    try eq(draft, x.line());
    x.b.unsent();
    try std.testing.expect(std.mem.startsWith(u8, x.c.leave.line, "another\nwhy row") or std.mem.indexOf(u8, x.c.leave.line, "\nanother\nwhy row") != null);
    try x.keys_("\x13");
    try eq("another", x.line());
    // a message to be changed takes the line, and the draft that came back goes away again for it
    x.b.ed.reset();
    try x.keys_("\x13");
    x.c.refill = try a.dupe(u8, "the old message");
    const next = x.b.next().?;
    next.line.deinit(a);
    try eq("the old message", x.line());
    try std.testing.expect(x.shows("draft kept"));
    x.b.waiting.open = 1;
    defer x.b.waiting.open = null;
    try x.keys_("\x13");
    try eq("the old message", x.line());
}

test "chat composer: while work goes on and a draft stands in the line, the waiting row says Up edits it and Esc sends it now" {
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const b = &x.b;
    b.busy = true;
    try x.keys_("one\r");
    try x.keys_("draft");
    var sb: @import("../who_answers/remote_info.zig").Bar = .{};
    @memcpy(sb.nb[0..12], "Running make");
    sb.nn = 12;
    b.draw(&sb);
    b.next_at = 0; // (a text shows once it has been true for a moment)
    b.draw(&sb);
    var up = false;
    var send_now = false;
    for (0..b.dock.was.n) |i| {
        const l = b.dock.was.get(i);
        up = up or std.mem.indexOf(u8, l, "up changes what waits") != null;
        send_now = send_now or std.mem.indexOf(u8, l, "esc stops the work and sends it") != null;
        try std.testing.expect(std.mem.indexOf(u8, l, "queued") == null or std.mem.indexOf(u8, l, "draft") == null);
    }
    try std.testing.expect(up and send_now);
    try std.testing.expect(x.shows("queued"));
}

test "chat composer: a message entered while a command is waited for puts it in the background at once; Esc stops and keeps it" {
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const project = try @import("../../../agent_tools/files/project.zig").Project.onHeap(a, io, root);
    defer project.free();
    var jobs: @import("../../../agent_tools/shell/jobs.zig").Jobs = .{ .gpa = a, .io = io };
    defer jobs.deinit();
    var k: @import("../coding/coder.zig").Coder = .{ .project = project, .jobs = &jobs };
    x.c.coder = &k;
    defer x.c.coder = null;
    const b = &x.b;
    b.busy = true;
    jobs.waits.store(true, .release); // a command is waited for now
    try x.keys_("and the tests\r");
    try std.testing.expect(jobs.key.load(.acquire)); // to the background now, not after its minutes
    try std.testing.expectEqual(@as(usize, 1), b.waiting.lines()); // not lost: it stands in the queue
    try std.testing.expect(x.shows("queued")); // and says so, until the model has it
    const slipped = b.waiting.take().?;
    defer slipped.deinit(a);
    try std.testing.expectEqualStrings("and the tests", slipped.shown);
    jobs.key.store(false, .release);
    try x.keys_("/undo\r"); // a command waits for its turn, and backgrounds nothing
    try std.testing.expect(!jobs.key.load(.acquire));
    const cmd = b.waiting.pop().?.line;
    defer cmd.deinit(a);
    try std.testing.expectEqualStrings("/undo", cmd.shown);
    jobs.waits.store(false, .release);
    try x.keys_("still reading\r"); // nothing waited for: nothing to put anywhere
    try std.testing.expect(!jobs.key.load(.acquire));
    const held = b.waiting.take().?;
    defer held.deinit(a);
    // Esc instead: the work stops, the command is not backgrounded, and the message is kept
    jobs.waits.store(true, .release);
    b.stop.store(false, .release);
    try x.keys_("stop and do this\r");
    jobs.key.store(false, .release); // (the Enter above set it, as it should)
    try b.key(.escape);
    try std.testing.expect(b.stop.load(.acquire) and !jobs.key.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), b.waiting.lines());
    const sent = b.waiting.take().?;
    defer sent.deinit(a);
    try std.testing.expectEqualStrings("stop and do this", sent.shown);
}

test "chat composer: Esc and Ctrl+C at rest take the last waiting message back into the line" {
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    try x.keys_("one\r");
    try x.keys_("two\r");
    try std.testing.expectEqual(@as(usize, 2), x.b.waiting.lines());
    try x.b.key(.escape);
    try std.testing.expectEqualStrings("two", x.line());
    try std.testing.expectEqual(@as(usize, 1), x.b.waiting.lines());
    x.b.ed.reset();
    x.b.kept = null;
    try x.b.key(.interrupt);
    try std.testing.expectEqualStrings("one", x.line());
    try std.testing.expectEqual(@as(usize, 0), x.b.waiting.lines());
}

test "chat composer: a message for the line again is not lost over a line and a put-away draft" {
    const a = std.testing.allocator;
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    try x.keys_("half a draft");
    x.b.kept = .{ .shown = try a.dupe(u8, "put away"), .pastes = &.{} };
    x.c.refill = try a.dupe(u8, "make b");
    x.b.eof = true;
    try std.testing.expect(x.b.next() == null);
    try std.testing.expectEqualStrings("half a draft\nmake b", x.line());
    try std.testing.expectEqualStrings("put away", x.b.kept.?.shown);
    try std.testing.expect(x.c.refill == null);
}

test "chat composer: a waiting message that is being changed is there once when the chat ends, and so is the draft before it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    x.b.busy = true;
    try x.keys_("first\r");
    try x.keys_("half a draft");
    try x.keys_("\x1b[A changed"); // Up: into the one that waits
    try std.testing.expectEqualStrings("first changed", x.line());
    x.b.unsent();
    try std.testing.expectEqualStrings("first changed\nhalf a draft", x.c.leave.line);
}

test "chat composer: Ctrl+S keeps a picture with the draft, and search keeps its own Ctrl+S" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var ar: std.heap.ArenaAllocator = .init(a); // add/take hand back theirs for an arena (attach_test.zig)
    defer ar.deinit();
    const b = ar.allocator();
    const png = @embedFile("../../../engine/vision/testdata/noise16.png");
    const eq = std.testing.expectEqualStrings;
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    try x.keys_("\x13"); // nothing typed and nothing put away: nothing happens
    try eq("", x.line());
    try std.testing.expect(x.b.kept == null);
    const word = (try x.c.attached.add(b, "", png, false)).ok.word;
    try x.keys_("see ");
    try x.b.ed.insert(word);
    const restored = try std.mem.concat(a, u8, &.{ "see ", word });
    defer a.free(restored);
    try x.keys_("\x13");
    try eq("", x.line());
    try eq(restored, x.b.kept.?.shown);
    try x.keys_("next\r");
    try eq(restored, x.line());
    const full = try x.b.ed.full(a);
    defer a.free(full);
    const got = try x.c.attached.take(b, full, null);
    try std.testing.expectEqual(@as(usize, 1), got.pics.len);
    try std.testing.expectEqualSlices(u8, png, got.pics[0].bytes);
    x.b.ed.reset();
    try x.keys_("draft\x13x\x12");
    try std.testing.expect(x.b.ed.searching);
    try x.keys_("\x13"); // (in a search Ctrl+S is not the line's, as it was)
    try std.testing.expect(x.b.ed.searching);
    try eq("draft", x.b.kept.?.shown);
    try x.b.key(.escape);
    try std.testing.expect(!x.b.ed.searching);
    try eq("x", x.line());
    try x.keys_("\x13"); // and now the two change places
    try eq("draft", x.line());
    try eq("x", x.b.kept.?.shown);
}

test "chat composer: while Zinc works a setting acts at once, a panel waits for the next step; work still waits" {
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const eq = std.testing.expectEqualStrings;
    x.c.now_cmd = .{ .ctx = &x.b, .f = Composer.takeNow };
    x.b.busy = true;
    // /think acts the moment Enter is pressed, on its own thread: set, not queued
    try x.keys_("/think low\r");
    Composer.settleNow(&x.b);
    try std.testing.expect(x.b.waiting.lines() == 0 and x.b.now_cmds.items.len == 0);
    try std.testing.expect(std.meta.eql(x.c.convo.think, cmds.parse("/think low").?.think.?.level));
    // /model opens its panel: at the next step, on the chat's thread, not queued behind the work
    try x.keys_("/model\r");
    try std.testing.expect(x.b.waiting.lines() == 0 and x.b.now_cmds.items.len == 1);
    try eq("/model", x.b.now_cmds.items[0]);
    try x.keys_("/help\r");
    try std.testing.expect(x.b.waiting.lines() == 0 and x.b.now_cmds.items.len == 2);
    try std.testing.expect(try x.c.applyNow());
    try std.testing.expect(x.b.now_cmds.items.len == 0);
    // work and plain words still wait their turn
    try x.keys_("/compact\r");
    try x.keys_("and then\r");
    try std.testing.expect(x.b.waiting.lines() == 2 and x.b.now_cmds.items.len == 0);
    // at rest a setting queues as before: at once is only while Zinc works
    x.b.busy = false;
    try x.keys_("/think high\r");
    try std.testing.expect(x.b.waiting.lines() == 3 and x.b.now_cmds.items.len == 0);
}

test "chat composer: while Zinc works /exit ends the chat at once and a skill still waits" {
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const eq = std.testing.expectEqualStrings;
    x.b.busy = true;
    var open_ = [_]bool{false};
    x.c.skills.open = &open_;
    x.c.skills.all = &.{.{ .name = "tdd", .about = "tests first", .dir = "", .at = "", .project = false, .model = true, .user = true, .broken = false }};
    x.b.menu.skills = &.{.{ .name = "/tdd", .desc = "tests first", .acts = true }};
    try x.keys_("/tdd\r"); // a skill's name is a message for the model, never a setting
    try std.testing.expect(x.b.waiting.lines() == 1 and x.b.now_cmds.items.len == 0);
    const queued = x.b.waiting.pop().?.line;
    defer queued.deinit(x.c.gpa);
    try eq("/tdd", queued.shown);
    try x.keys_("/exit\r");
    try std.testing.expect(x.b.eof and x.b.waiting.lines() == 0 and x.b.now_cmds.items.len == 0);
}

test "chat composer: the edit of what waits is held while it stands, and Enter wakes the chat thread at once" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const eq = std.testing.expectEqualStrings;
    const a = std.testing.allocator;
    x.b.busy = true;
    try x.keys_("/undo\r"); // queued while Zinc works
    try x.keys_("\x1b[A\x1b[A"); // Up into it, and off the list it opens: the edit stands
    try std.testing.expect(x.b.waiting.open != null);
    const Waiter = struct {
        b: *Composer,
        what: ?@import("../typing/waiting.zig").Waiting.What = null,
        done: std.atomic.Value(bool) = .init(false),
        fn run(w: *@This()) void {
            w.what = w.b.next();
            w.done.store(true, .release);
        }
    };
    var wr: Waiter = .{ .b = &x.b };
    const th = try std.Thread.spawn(.{}, Waiter.run, .{&wr});
    var joined = false;
    defer if (!joined) th.join();
    // the turn is over, but the one being changed is not sent under the user's fingers
    for (0..20) |_| {
        std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(!wr.done.load(.acquire));
    // Enter keeps the change: the chat thread takes it now, with nothing running
    x.b.dock.lock();
    try x.b.key(.enter);
    x.b.dock.unlock();
    for (0..400) |_| {
        if (wr.done.load(.acquire)) break;
        std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake) catch {};
    }
    if (!wr.done.load(.acquire)) { // let the thread out, so this fails instead of hanging
        x.b.dock.lock();
        x.b.eof = true;
        x.b.cond.signal(x.c.io);
        x.b.dock.unlock();
    }
    th.join();
    joined = true;
    try std.testing.expect(wr.done.load(.acquire));
    const got = (wr.what orelse return error.TestNotSent).line;
    defer got.deinit(a);
    try eq("/undo", got.shown);
    try std.testing.expect(x.b.waiting.open == null);
}

test "chat composer: Esc leaves the one being changed as it was, and the queue goes on from it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const eq = std.testing.expectEqualStrings;
    const a = std.testing.allocator;
    x.b.busy = true;
    try x.keys_("one\r");
    try x.keys_("two\r");
    try x.keys_("\x1b[A"); // Up into "two"
    try x.keys_(" changed");
    try eq("two changed", x.line());
    try x.b.key(.escape);
    try eq("", x.line()); // the draft it stood over, as it was
    try std.testing.expect(x.b.waiting.open == null and x.b.waiting.lines() == 2);
    for ([_][]const u8{ "one", "two" }) |want| {
        const got = x.b.next().?;
        defer got.line.deinit(a);
        try eq(want, got.line.shown);
    }
}

test "chat composer: after a failure the edit being made is kept, stands in the line, and goes when sent" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const eq = std.testing.expectEqualStrings;
    const a = std.testing.allocator;
    x.b.busy = true;
    try x.keys_("one\r");
    try x.keys_("two\r");
    try x.keys_("\x1b[A!"); // editing "two" when the turn breaks
    try x.b.giveBack(false); // the error path in loop.zig
    try eq("one\ntwo!", x.line()); // the change, in order, over nothing lost
    try std.testing.expect(x.b.waiting.open == null and x.b.waiting.lines() == 0);
    try x.keys_("\r"); // sent by the user: it goes now
    const got = x.b.next().?;
    defer got.line.deinit(a);
    try eq("one\ntwo!", got.line.shown);
}

test "chat composer: a finding ready while an edit stands is taken by next itself once the queue is empty" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const eq = std.testing.expectEqualStrings;
    const a = std.testing.allocator;
    x.b.busy = true;
    try x.keys_("fix it\r");
    try x.keys_("\x1b[A now"); // editing the one that waits
    x.c.audit.on = true;
    x.c.audit.checked = 1; // /superverify has something, as in owed (questions.zig)
    x.b.owed();
    try std.testing.expect(x.b.waiting.items.items.len == 1); // not while an edit stands
    try x.keys_("\r"); // Enter keeps the change
    const got = x.b.next().?;
    defer got.line.deinit(a);
    try eq("fix it now", got.line.shown);
    // no key wakes the box again: next itself puts the finding in, and takes it
    switch (x.b.next().?) {
        .audit => {},
        else => return error.TestNotAudit,
    }
}

test "chat composer: Esc at rest takes the last waiting message back, and what is left goes next" {
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const eq = std.testing.expectEqualStrings;
    const a = std.testing.allocator;
    try x.keys_("one\r");
    try x.keys_("two\r");
    try x.b.key(.escape);
    try eq("two", x.line());
    try std.testing.expect(x.b.waiting.lines() == 1);
    const got = x.b.next().?;
    defer got.line.deinit(a);
    try eq("one", got.line.shown);
}

test "chat composer: while Zinc works /yolo and /remote act at once, /restart stops the stream at Enter and is taken in place" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const eq = std.testing.expectEqualStrings;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "zn", .data = "old program" });
    const exe = try tmp.dir.realPathFileAlloc(io, "zn", a);
    defer a.free(exe);
    const restart_zig = @import("../restart.zig");
    x.c.exe_stamp = restart_zig.Stamp.of(io, try a.dupe(u8, exe));
    try tmp.dir.writeFile(io, .{ .sub_path = "zn", .data = "new program, longer" });
    x.c.typed = true;
    x.c.now_cmd = .{ .ctx = &x.b, .f = Composer.takeNow };
    x.c.held = .{ .ctx = &x.b, .f = Composer.held };
    defer @import("../saved_chats/start.zig").then = null;
    x.b.busy = true;
    try x.keys_("/yolo\r");
    Composer.settleNow(&x.b); // (at once, on its own thread: not in the queue)
    try x.keys_("/remote on\r");
    Composer.settleNow(&x.b);
    try x.keys_("/restart\r");
    try std.testing.expect(x.b.waiting.lines() == 0 and x.b.now_cmds.items.len == 1);
    try eq("/restart", x.b.now_cmds.items[0]);
    // (the moment Enter was pressed, before any step: the stream is stopped and the
    // chat knows its reply is to go on after the exec, not to stand as stopped)
    try std.testing.expect(x.b.stop.load(.acquire));
    try std.testing.expect(x.c.restart_pending.load(.acquire));
    try std.testing.expect(try x.c.applyNow());
    // (in a test the exec is recorded, not made: the hand-over is ready, mid-turn)
    try std.testing.expect(restart_zig.test_then != null and restart_zig.test_then.?.handover);
    try std.testing.expect(restart_zig.test_state_json != null);
    try std.testing.expect(std.mem.indexOf(u8, restart_zig.test_state_json.?, "\"resume_work\":true") != null);
    try std.testing.expect(!x.c.restart_pending.load(.acquire)); // (spent, once the hand-over stands)
    try std.testing.expect(!x.c.leave.now());
    restart_zig.test_then = null;
    if (restart_zig.test_state_json) |j| x.c.gpa.free(j);
    restart_zig.test_state_json = null;
}

test "chat composer: a restart snapshot restores the line, the queue being changed, and what waits" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const eq = std.testing.expectEqualStrings;
    const restart_zig = @import("../restart.zig");
    var ar: std.heap.ArenaAllocator = .init(a);
    defer ar.deinit();
    const aa = ar.allocator();
    var x: Typed = undefined;
    x.init();
    x.b.busy = true;
    try x.keys_("one\r");
    try x.keys_("two\r");
    try x.keys_("half a th");
    var snap: restart_zig.Snap = .{};
    _ = try Composer.snapState(&x.b, aa, &snap);
    try std.testing.expectEqual(@as(usize, 2), snap.queue.len);
    var y: Typed = undefined;
    y.init();
    defer y.deinit();
    try y.b.restoreSnap(&snap);
    try eq("half a th", y.line());
    try std.testing.expect(y.b.waiting.lines() == 2);
    // the one being changed, with the draft under it, crosses too
    try x.keys_("\x1b[A!"); // (up into "two", changed)
    snap = .{};
    _ = try Composer.snapState(&x.b, aa, &snap);
    try std.testing.expectEqual(@as(i64, 1), snap.open_idx);
    try eq("two!", snap.typed.shown);
    var z: Typed = undefined;
    z.init();
    defer z.deinit();
    try z.b.restoreSnap(&snap);
    try eq("two!", z.line());
    try std.testing.expect(z.b.waiting.open != null);
    try z.keys_("\r"); // (enter keeps the change)
    const one = z.b.waiting.pop().?.line;
    defer one.deinit(a);
    try eq("one", one.shown);
    const two = z.b.waiting.pop().?.line;
    defer two.deinit(a);
    try eq("two!", two.shown);
    x.deinit();
}

test "chat composer: a second Esc in the burst that stopped the work leaves what waits to be sent" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    x.b.busy = true;
    try x.keys_("one\r");
    try x.b.key(.escape);
    try std.testing.expect(x.b.stop.load(.acquire));
    x.b.busy = false; // the turn is over; the chat thread has not taken what waits yet
    try x.b.key(.escape);
    try std.testing.expectEqualStrings("", x.line());
    try std.testing.expect(x.b.waiting.lines() == 1 and x.b.waiting.open == null);
}

test "chat composer: Ctrl+C at rest while a waiting message is being changed leaves it as it was" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const eq = std.testing.expectEqualStrings;
    const a = std.testing.allocator;
    x.b.busy = true;
    try x.keys_("one\r");
    try x.keys_("two\r");
    try x.keys_("\x1b[A!"); // changing "two"
    try eq("two!", x.line());
    x.b.busy = false;
    try x.b.key(.interrupt);
    try eq("", x.line()); // the draft it stood over, as Esc gives it
    try std.testing.expect(x.b.waiting.open == null and x.b.waiting.lines() == 2);
    for ([_][]const u8{ "one", "two" }) |want| {
        const got = x.b.waiting.pop().?.line;
        defer got.deinit(a);
        try eq(want, got.shown);
    }
}

test "chat composer: Down off a queued command's list goes on through what waits, back to the draft" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const eq = std.testing.expectEqualStrings;
    x.b.busy = true;
    try x.keys_("one\r");
    try x.keys_("/undo\r");
    try x.keys_("\x1b[A"); // Up into "/undo": its list stands
    try eq("/undo", x.line());
    try std.testing.expect(x.b.menu.open());
    for (0..24) |_| {
        try x.keys_("\x1b[B");
        if (x.line().len == 0) break;
    }
    try eq("", x.line());
    try std.testing.expect(x.b.waiting.open == null and x.b.waiting.lines() == 2);
}

test "chat composer: a setting taken at the next step is not lost when the chat is left" {
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    x.b.busy = true;
    try x.keys_("/restart\r"); // (still taken at the next step: not lost when the chat is left)
    try std.testing.expect(x.b.now_cmds.items.len == 1);
    x.b.unsent();
    try std.testing.expect(std.mem.indexOf(u8, x.c.leave.line, "/restart") != null or std.mem.indexOf(u8, x.c.leave.unrun, "/restart") != null);
}

test "chat composer: /yolo and /remote act while a tool call is blocked, and the turn goes on undisturbed" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    const rig = @import("../coding/coder_test.zig");
    var g: rig.Rig = undefined;
    try g.init(&.{
        rig.calls(&.{.{ "write_file", "{\\\"path\\\":\\\"a.txt\\\",\\\"content\\\":\\\"one\\\"}" }}),
        rig.says("wrote"),
    });
    defer g.deinit();
    g.k.mode = .manual;
    const Blocker = struct {
        entered: std.atomic.Value(bool) = .init(false),
        go: std.atomic.Value(bool) = .init(false),
        fn answer(ctx: *anyopaque, _: ?*std.Io.Writer) anyerror![]const u8 {
            const b: *@This() = @ptrCast(@alignCast(ctx));
            b.entered.store(true, .release);
            while (!b.go.load(.acquire)) std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
            return "y";
        }
    };
    var blocker: Blocker = .{};
    g.c.disp.ask = .{ .ctx = &blocker, .f = Blocker.answer }; // (the approval waits here: the tool call is blocked)
    var hist = History.init(a, 10);
    defer hist.deinit();
    var b: Composer = .{ .c = &g.c, .dock = .{ .gpa = a, .io = io, .fd = -1, .cols = 100, .rows = 60, .scr = .{ .gpa = a } }, .ed = .init(a, &hist), .menu = .{ .gpa = a, .io = io }, .waiting = .{ .gpa = a }, .busy = true };
    defer b.deinit();
    const ctl = @import("../permissions/remote_ctl.zig").Ctl;
    var box: ctl = .{ .chat = @import("../permissions/remote_srv.zig").forComposer(&b), .addrs = &.{.{ 127, 0, 0, 1 }} };
    g.c.ctl = &box;
    defer box.stopAll(&g.c);
    g.c.home = try g.tmp.dir.realPathFileAlloc(io, ".", g.ar.allocator());
    g.c.typed = true;
    try std.testing.expect(try g.c.line("/remote on"));
    try std.testing.expect(box.srv != null and g.c.tee != null);

    const Turn = struct {
        g: *rig.Rig,
        ok: bool = false,
        done: std.atomic.Value(bool) = .init(false),
        fn run(t: *@This()) void {
            t.ok = t.g.c.line("write a.txt") catch false;
            t.done.store(true, .release);
        }
    };
    var turn: Turn = .{ .g = &g };
    const th = try std.Thread.spawn(.{}, Turn.run, .{&turn});
    var joined = false;
    defer if (!joined) th.join();
    defer blocker.go.store(true, .release); // (before the join above: a failed test must not hang)
    for (0..5000) |_| {
        if (blocker.entered.load(.acquire)) break;
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expect(blocker.entered.load(.acquire) and !turn.done.load(.acquire));
    const keys = struct {
        fn f(x: *Composer, s: []const u8) !void {
            for (s) |ch| if (x.ed.parser.feed(ch)) |k| try x.key(k);
        }
    }.f;
    try keys(&b, "/yolo\r");
    Composer.settleNow(&b); // acted at once, while the call is still blocked
    try std.testing.expect(g.k.yolo and !turn.done.load(.acquire));
    try keys(&b, "/remote off\r");
    Composer.settleNow(&b);
    try std.testing.expect(box.srv == null and g.c.tee == null); // off at once
    try std.testing.expectEqual(@as(usize, 1), box.retired.items.len); // its Tee lives until a step boundary
    blocker.go.store(true, .release);
    th.join();
    joined = true;
    try std.testing.expect(turn.ok and turn.done.load(.acquire)); // the turn went on and ended as it would have
    try std.testing.expectEqualStrings("wrote", g.c.convo.last().?.content);
    try std.testing.expectEqualStrings("one", try g.file("a.txt"));
    _ = try g.c.applyNow(); // (a step boundary: the retired Tee is freed now)
    try std.testing.expectEqual(@as(usize, 0), box.retired.items.len);
}
