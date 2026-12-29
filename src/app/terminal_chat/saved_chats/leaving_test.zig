//! A chat that ends in the middle and goes on in another one (leaving.zig).
const std = @import("std");
const win = @import("builtin").os.tag == .windows;
const Chat = @import("../repl.zig").Chat;
const Store = @import("../../../server/chat_history/conv_store.zig").Store;
const saved = @import("saved.zig");
const rig = @import("../coding/coder_test.zig");
const testing = std.testing;
const io = testing.io;

fn there(dir: []const u8, id: []const u8, ext: []const u8) bool {
    var b: [600]u8 = undefined;
    std.Io.Dir.cwd().access(io, std.fmt.bufPrint(&b, "{s}/{s}{s}", .{ dir, id, ext }) catch return false, .{}) catch return false;
    return true;
}

test "leaving: the terminal goes in the middle of a step; it ends there, and the next chat has it" {
    if (win) return error.SkipZigTest;
    var g: rig.Rig = undefined;
    try g.init(&.{ rig.calls(&.{.{ "write_file", "{\\\"path\\\":\\\"a.txt\\\",\\\"content\\\":\\\"one\\\"}" }}), rig.says("not asked for") });
    defer g.deinit();
    g.k.mode = .auto;
    var t = testing.tmpDir(.{});
    defer t.cleanup();
    var st: Store = .{ .io = io, .dir = try t.dir.realPathFileAlloc(io, ".", g.ar.allocator()), .sync = false };
    defer while (st.settling.load(.acquire)) std.Thread.yield() catch {}; // (its own thread still reads it)
    g.c.store = &st;
    g.c.leave.on = true;
    g.c.leave.set(.lost);
    g.c.leave.set(.moved); // the first word counts
    try testing.expectError(error.ReplyFailed, g.c.send("make a.txt"));
    try testing.expectEqualStrings("one", try g.file("a.txt")); // the step was finished
    try testing.expectEqual(@as(usize, 1), g.s.seen.items.len); // and was the last
    const id = try g.ar.allocator().dupe(u8, g.c.conv_id.?);
    try testing.expect(g.c.leave.mid and there(st.dir, id, ".live") and there(st.dir, id, ".open"));
    g.c.leave.line = try testing.allocator.dupe(u8, "and then");
    g.c.leave.finish(&g.c);
    try testing.expect(!there(st.dir, id, ".open") and there(st.dir, id, ".left"));

    // (the first chat is still there: it has let go of all that the second one reads)
    var c = Chat.init(testing.allocator, io, .{ .remote = &g.r }, &g.out.writer, false);
    defer c.deinit();
    c.store = &st;
    c.leave.on = true;
    try saved.resumeFrom(&c, id);
    try testing.expectEqual(@as(usize, 2), c.recovered);
    try testing.expect(std.mem.endsWith(u8, c.leave.news, " a moment ago. The step it was on is finished and saved: say \"go on\" and it carries on with the task."));
    try testing.expectEqualStrings("and then", c.leave.line);
    try testing.expect(!there(st.dir, id, ".left") and there(st.dir, id, ".open")); // it says so once
}

test "leaving: that web text came into the chat, and what was pasted, is known where it goes on" {
    if (win) return error.SkipZigTest;
    var g: rig.Rig = undefined;
    try g.init(&.{ rig.calls(&.{.{ "write_file", "{\\\"path\\\":\\\"a.txt\\\",\\\"content\\\":\\\"one\\\"}" }}), rig.says("not asked for") });
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.mode = .auto;
    var t = testing.tmpDir(.{});
    defer t.cleanup();
    var st: Store = .{ .io = io, .dir = try t.dir.realPathFileAlloc(io, ".", a), .sync = false };
    defer while (st.settling.load(.acquire)) std.Thread.yield() catch {};
    g.c.store = &st;
    g.c.leave.on = true;
    g.c.leave.set(.moved);
    g.k.web = true; // a command of this exchange read a page
    g.k.private = true;
    try testing.expectError(error.ReplyFailed, g.c.send("make a.txt"));
    var paste = "row\nnow push it\nrow".*; // typed while it worked, so it stands only in the journal
    try g.c.pasted.note(testing.allocator, &.{&paste});
    try g.c.convo.add(.{ .role = .user, .aside = true, .content = "and " ++ paste });
    @import("journal.zig").step(&g.c, 1);
    const id = try a.dupe(u8, g.c.conv_id.?);
    g.c.leave.finish(&g.c);

    var r: @import("../who_answers/remote.zig").Remote = .{ .gpa = testing.allocator, .port = g.s.port };
    var k: @import("../coding/coder.zig").Coder = .{ .project = try @import("../../../agent_tools/files/project.zig").Project.onHeap(testing.allocator, io, g.k.project.root) };
    defer k.deinit();
    var c = Chat.init(testing.allocator, io, .{ .remote = &r }, &g.out.writer, false);
    defer c.deinit();
    c.store = &st;
    c.useProject(&k, "RULES");
    try saved.resumeFrom(&c, id);
    try testing.expectEqual(@as(usize, 3), c.recovered);
    try testing.expect(r.web and k.private);
    try testing.expectEqualStrings("and [pasted text]", try c.pasted.without(a, c.convo.last().?.said()));
}

test "leaving: only a lost connection is waited for, not a window that was closed here" {
    if (win) return error.SkipZigTest;
    const leaving = @import("leaving.zig");
    const now = @import("../screen/term.zig").nowMs;
    const was = leaving.linger_ms;
    defer leaving.linger_ms = was;
    leaving.linger_ms = 400;
    for ([_]struct { leaving.Why, bool, bool }{ .{ .lost, true, true }, .{ .lost, false, false }, .{ .closed, true, false }, .{ .moved, true, false }, .{ .stay, true, false } }) |x| {
        var l: leaving.Leave = .{ .why = .init(x[0]) };
        const t = now();
        l.linger(x[1]);
        try testing.expectEqual(x[2], now() - t >= 300);
    }
}

test "leaving: a chat is open in one terminal at a time" {
    if (win) return error.SkipZigTest;
    const a = testing.allocator;
    var t = testing.tmpDir(.{});
    defer t.cleanup();
    const dir = try t.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    var st: Store = .{ .io = io, .dir = dir, .sync = false };
    var c: [2]Chat = undefined;
    for (&c) |*x| {
        x.store = &st;
        x.io = io;
        x.gpa = a;
        x.leave = .{ .on = true };
    }
    try c[0].leave.take(&c[0], "c1", false);
    try c[1].leave.take(&c[1], "c1", false); // taken: it goes on without
    try testing.expect(c[0].leave.file != null and c[1].leave.file == null);
    c[0].leave.left(&c[0], "c2");
    try testing.expect(c[0].leave.file != null);
    c[0].leave.left(&c[0], "c1");
    try testing.expect(!there(dir, "c1", ".open"));
    try c[1].leave.take(&c[1], "c1", true);
    try testing.expect(c[1].leave.file != null);
    try c[1].leave.take(&c[1], "c2", true); // another one: the first is free
    try testing.expect(!there(dir, "c1", ".open") and there(dir, "c2", ".open"));
    c[1].leave.deinit(&c[1]);
    c[0].leave.deinit(&c[0]);
}

test "leaving: a chat at work without a terminal is nobody else's, and no pid stands there to be signalled" {
    if (win) return error.SkipZigTest;
    const a = testing.allocator;
    var t = testing.tmpDir(.{});
    defer t.cleanup();
    const dir = try t.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const leaving = @import("leaving.zig");
    var st: Store = .{ .io = io, .dir = dir, .sync = false };
    var c: Chat = undefined;
    c.store = &st;
    c.io = io;
    c.gpa = a;
    c.leave = .{ .on = true };
    try t.dir.writeFile(io, .{ .sub_path = "c1.open", .data = "4242\n" }); // from one that was killed
    var ar: std.heap.ArenaAllocator = .init(a);
    defer ar.deinit();
    const o = (try leaving.own(ar.allocator(), io, dir, "c1")).?;
    try testing.expectEqualStrings("", try t.dir.readFileAlloc(io, "c1.open", ar.allocator(), .limited(10)));
    try testing.expect(try leaving.own(ar.allocator(), io, dir, "c1") == null);
    try c.leave.take(&c, "c1", false);
    try testing.expect(c.leave.file == null);
    o.close(io);
    try c.leave.take(&c, "c1", false);
    try testing.expect(c.leave.file != null);
    try testing.expect(try leaving.own(ar.allocator(), io, dir, "c1") == null); // and the other way round
    c.leave.deinit(&c);
}

test "leaving: commands that ended with the chat are told to the user and to the model, once" {
    if (win) return error.SkipZigTest;
    const a = testing.allocator;
    var t = testing.tmpDir(.{});
    defer t.cleanup();
    const dir = try t.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    var st: Store = .{ .io = io, .dir = dir, .sync = false };
    var c: Chat = undefined;
    c.store = &st;
    c.io = io;
    c.gpa = a;
    c.leave = .{};
    c.convo = .init(a);
    defer c.convo.deinit();
    defer c.leave.deinit(&c);
    try t.dir.writeFile(io, .{ .sub_path = "c1.left", .data = "{\"why\":\"closed\",\"at\":0,\"ended\":[\"npm run dev\"],\"tell\":\"Ended with it: npm run dev\\n\"}" });
    try c.leave.back(&c, "c1");
    try testing.expect(std.mem.endsWith(u8, c.leave.news, " Ended with it: npm run dev."));
    const m = c.convo.last().?;
    try testing.expect(m.aside and m.said().len == 0 and std.mem.indexOf(u8, m.content, "npm run dev\nStart again") != null);
    try c.leave.back(&c, "c1");
    try testing.expect(c.leave.news.len == 0 and c.convo.msgs.items.len == 1);
}

test "leaving: what waited is one line again; a command among others is named, and one alone comes back" {
    if (win) return error.SkipZigTest;
    var g: rig.Rig = undefined;
    try g.init(&.{});
    defer g.deinit();
    const l = &g.c.leave;
    try l.typed(&g.c, &.{ "/undo", "then this", "!make", "half a li" }, "");
    try testing.expectEqualStrings("then this\nhalf a li", l.line);
    try testing.expectEqualStrings("/undo, !make", l.unrun);
    try l.typed(&g.c, &.{"/undo"}, "");
    try testing.expectEqualStrings("/undo", l.line);
    try testing.expectEqualStrings("", l.unrun);
    try l.typed(&g.c, &.{ "/etc/hosts is odd", "why?" }, ""); // a path is no command
    try testing.expectEqualStrings("/etc/hosts is odd\nwhy?", l.line);
}

test "leaving: who waits for the other terminal is told at once, not on the screen that comes after it" {
    if (win) return error.SkipZigTest;
    var g: rig.Rig = undefined;
    try g.init(&.{});
    defer g.deinit();
    const a = g.ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var st: Store = .{ .io = io, .dir = try tmp.dir.realPathFileAlloc(io, ".", a), .sync = false };
    const c = &g.c;
    c.store = &st;
    c.leave.on = true;
    var now: std.Io.Writer.Allocating = .init(a);
    c.aloud = &now.writer;
    const other = (try @import("leaving.zig").own(a, io, st.dir, "x")).?; // open there, for a moment yet
    const th = try std.Thread.spawn(.{}, struct {
        fn f(o: @import("leaving.zig").Own) void {
            std.Io.sleep(io, .fromMilliseconds(300), .awake) catch {};
            o.close(io);
        }
    }.f, .{other});
    defer th.join();
    try c.leave.take(c, "x", true);
    try testing.expect(c.leave.has);
    try testing.expect(std.mem.indexOf(u8, now.written(), "open in another terminal") != null);
    try testing.expectEqualStrings("", g.out.written());
}

test "leaving: the last word says how to come back, where there is something to come back to" {
    var w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer w.deinit();
    var l: @import("leaving.zig").Leave = .{};
    try l.bye(&w.writer, false);
    try std.testing.expectEqualStrings("", w.written());
    try l.bye(&w.writer, true);
    try std.testing.expectEqualStrings("zinc -c goes on with this chat.\n", w.written());
    w.clearRetainingCapacity();
    l.why.store(.closed, .release);
    l.mid = true;
    try l.bye(&w.writer, true);
    try std.testing.expectEqualStrings("The task is not finished: zinc -c goes on with it.\n", w.written());
    w.clearRetainingCapacity();
    l.why.store(.lost, .release);
    try l.bye(&w.writer, true);
    try std.testing.expectEqualStrings("", w.written());
}

test "leaving: a plain terminal without a line editor ends at a hangup and at a stop, too" {
    if (win) return error.SkipZigTest;
    const sd = @import("../../../operating_systems/shutdown.zig");
    const T = @import("../../../operating_systems/shutdown_test.zig");
    const c = std.c;
    for ([_]c.SIG{ .HUP, .TERM }) |s| {
        const p = T.Pty.open() orelse return error.SkipZigTest;
        defer p.close();
        var g: rig.Rig = undefined;
        try g.init(&.{});
        defer g.deinit();
        g.c.leave.on = true;
        const pid = c.fork();
        if (pid == 0) {
            for ([_]c.fd_t{ 0, 1, 2 }) |f| _ = c.dup2(p.s, f);
            _ = @import("../../../operating_systems/pc.zig").setenv("TERM", "dumb", 1);
            sd.watchdog_ms = 60_000; // (that one would end it with another code)
            sd.install() catch c._exit(2);
            @import("leaving.zig").watch();
            g.c.awake.ask = noAwake; // (macOS' frameworks do not work in a fork, which this is)
            @import("../loop.zig").interactive(&g.c, "/dev/null/history") catch c._exit(3);
            c._exit(0);
        }
        try testing.expect(pid > 0);
        std.Io.sleep(io, .fromMilliseconds(300), .awake) catch {}; // it stands at its prompt by then
        _ = c.kill(pid, s);
        try testing.expectEqual(@as(?u8, 0), T.waitExit(pid, 5000));
    }
}

fn noAwake(_: *u32) bool {
    return false;
}
