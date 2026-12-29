//! Tests of loop.zig.
const std = @import("std");
const term = @import("screen/term.zig");
const notify = @import("screen/notify.zig");
const crew_zig = @import("subagents/crew.zig");
pub const Pane = @import("screen/pane.zig").Pane;
const start_zig = @import("saved_chats/start.zig");
const beside = @import("slash_commands/beside.zig");
pub const keys = @import("typing/keys.zig");
pub const theme = @import("screen/theme.zig");
pub const Chat = @import("repl.zig").Chat;
const shutdown = @import("../../operating_systems/shutdown.zig");
const panel_zig = @import("screen/panel.zig");
const cmds = @import("slash_commands/commands.zig");
const jobs_zig = @import("../../agent_tools/shell/jobs.zig");
const info = @import("who_answers/remote_info.zig");
pub const text = @import("screen/text.zig");
pub const begin = @import("who_answers/begin.zig");
const loop = @import("loop.zig");
pub const History = loop.History;
pub const Panel = loop.Panel;
pub const left = loop.left;
pub const Composer = loop.Composer;
const Still = loop.Still;
const Pace = loop.Pace;
pub const Typed = loop.Typed;

test "the time left of a long prompt" {
    const t = std.testing;
    try t.expectEqual(@as(?u64, 65), left(60_000, .{ 2300, 4800 }));
    try t.expectEqual(@as(?u64, null), left(60_000, .{ 4700, 4800 }));
    try t.expectEqual(@as(?u64, null), left(60_000, .{ 0, 4800 }));
    try t.expectEqual(@as(?u64, null), left(1000, .{ 100, 4800 }));
}

test "the box sleeps long only on a picture that a second look found true" {
    var s: Still = .{};
    const at_work, const at_rest = .{ false, true };
    s.drawn(at_work, 1);
    try std.testing.expectEqual(@as(i32, 80), s.wait(at_work, 10_000, 80));
    // the exchange ends right behind that picture: the box is at rest now, what it shows is not
    try std.testing.expectEqual(@as(i32, 80), s.wait(at_rest, 10_000, 80));
    try std.testing.expect(!s.holds(at_rest, 1, false));
    s.drawn(at_rest, 1);
    // it ended between the look (says: 1) and this picture: the next look finds the difference
    try std.testing.expectEqual(@as(i32, 80), s.wait(at_rest, 10_000, 80));
    try std.testing.expect(!s.holds(at_rest, 2, false));
    s.drawn(at_rest, 2);
    try std.testing.expect(s.holds(at_rest, 2, false));
    try std.testing.expectEqual(@as(i32, 10_000), s.wait(at_rest, 10_000, 80));
    try std.testing.expectEqual(@as(i32, 500), s.wait(at_rest, 500, 80));
    // a key whose picture has to wait (a paste still arriving) is owed until it is drawn
    try std.testing.expect(!s.holds(at_rest, 2, true));
    try std.testing.expect(!s.holds(at_rest, 2, false));
    try std.testing.expectEqual(@as(i32, 80), s.wait(at_rest, 10_000, 80));
}

test "chat composer: the live line heats up with the step that runs, its figures stay grey" {
    const a = std.testing.allocator;
    const cells = @import("screen/cells.zig");
    defer {
        cells.grey = 0;
        cells.live = 0;
        cells.hot = 0;
    }
    var none: std.Io.Writer.Discarding = .init(&.{});
    var r: @import("who_answers/remote.zig").Remote = .{ .gpa = a, .port = 0, .n_ctx = 65536 };
    var c: Chat = .init(a, std.testing.io, .{ .remote = &r }, &none.writer, false);
    defer c.deinit();
    c.disp.docked = true;
    var hist = History.init(a, 4);
    defer hist.deinit();
    var b: Composer = .{ .c = &c, .busy = true, .dock = .{ .gpa = a, .io = c.io, .fd = -1, .scr = .{ .gpa = a } }, .ed = .init(a, &hist), .menu = .{ .gpa = a, .io = c.io }, .waiting = .{ .gpa = a } };
    defer b.deinit();
    defer b.dock.free();
    var sb: info.Bar = .{};
    @memcpy(sb.nb[0..12], "Running make");
    sb.nn = 12;
    const now = term.nowMs();
    b.since = now - 300_000; // the whole of it is old: that does not count
    for ([_]struct { i64, []const u8 }{ .{ 9_000, theme.cool }, .{ 11_000, theme.live }, .{ 59_000, theme.live }, .{ 61_000, theme.hot }, .{ 1_000, theme.cool } }) |x| {
        sb.since = now - x[0];
        b.draw(&sb);
        const l = for (0..b.dock.was.n) |i| {
            if (std.mem.indexOf(u8, b.dock.was.get(i), "Running make") != null) break b.dock.was.get(i);
        } else return error.TestUnexpectedResult;
        errdefer std.debug.print("{d} ms: {s}\n", .{ x[0], l });
        try std.testing.expect(std.mem.startsWith(u8, l, x[1]));
        try std.testing.expect(std.mem.indexOf(u8, l, "Running make" ++ theme.reset ++ theme.dim ++ text.sep ++ "5m 00s") != null);
    }
    // in 24-bit colour it glides, and a light runs over the words: the words are the same, and the light
    // goes on when they change
    const dark = theme.from(.{ 0, 0, 0 }, true);
    b.theme = dark;
    b.dock.th = &b.theme;
    for ([_][]const u8{ "Running make", "Reading a.zi" }) |w| {
        @memcpy(sb.nb[0..12], w);
        for (0..3) |_| b.draw(&sb);
        b.next_at = 0; // (these words have been true for a while)
        b.draw(&sb);
        const l = for (0..b.dock.was.n) |i| {
            if (std.mem.indexOf(u8, b.dock.was.get(i), "esc stops it") != null) break b.dock.was.get(i);
        } else return error.TestUnexpectedResult;
        var plain: [400]u8 = undefined;
        errdefer std.debug.print("{s}\n", .{l});
        try std.testing.expect(std.mem.indexOf(u8, @import("screen/live.zig").strip(&plain, l), w) != null and std.mem.indexOf(u8, l, "\x1b[0;1;38;2;") != null);
        b.shine.at = 5;
    }
    b.draw(&sb);
    try std.testing.expect(b.shine.at >= 5);
    b.dock.mono = true; // NO_COLOR
    b.draw(&sb);
    for (0..b.dock.was.n) |i| try std.testing.expect(std.mem.indexOf(u8, b.dock.was.get(i), "38;2;") == null or std.mem.indexOf(u8, b.dock.was.get(i), "esc stops it") == null);
    b.dock.mono = false;
    // what is sent for it: orange where there is one, else yellow, and never red
    for ([_]struct { u32, u32, []const u8 }{ .{ dark.glow, 0, "38;2;255;128;24" }, .{ 0, 0, "93" }, .{ 2 << 24 | 208, 0, "38;5;208" } }) |x| {
        cells.hot = x[0];
        cells.live = x[1];
        var pen: cells.Pen = .{};
        var o: std.ArrayList(u8) = .empty;
        defer o.deinit(a);
        try pen.row(a, &o, 1, null, theme.hot ++ "x", 5);
        try std.testing.expect(std.mem.indexOf(u8, o.items, x[2]) != null and std.mem.indexOf(u8, o.items, "31") == null);
    }
}

test "chat composer: while Qwen4 loads the bar stands in the last row; a message stands as sent and waits, Esc has it back, a command runs" {
    const a = std.testing.allocator;
    var none: std.Io.Writer.Discarding = .init(&.{});
    var r: @import("who_answers/remote.zig").Remote = .{ .gpa = a, .port = 0 };
    var c: Chat = .init(a, std.testing.io, .{ .remote = &r }, &none.writer, false);
    defer c.deinit();
    c.disp.docked = true;
    var hist = History.init(a, 4);
    defer hist.deinit();
    var b: Composer = .{ .c = &c, .dock = .{ .gpa = a, .io = c.io, .fd = -1, .cols = 100, .scr = .{ .gpa = a } }, .ed = .init(a, &hist), .menu = .{ .gpa = a, .io = c.io }, .waiting = .{ .gpa = a } };
    defer b.deinit();
    defer b.dock.free();
    const T = struct {
        fn row(x: *Composer, part: []const u8) !usize {
            var sb: info.Bar = .{};
            x.draw(&sb);
            for (0..x.dock.was.n) |i| {
                var p: [1200]u8 = undefined;
                if (std.mem.indexOf(u8, @import("screen/live.zig").strip(&p, x.dock.was.get(i)), part) != null) return i;
            }
            return error.TestNotThere;
        }
    };
    var g: begin.Begin = .{ .io = c.io, .home = "", .port = 0, .always = false, .picked = false };
    g.load.set(.{ .done = 6 << 30, .total = 13 << 30 });
    begin.now.store(&g, .release);
    defer begin.now.store(null, .release);
    b.glide.go(0, &g.load);
    for (1..40) |i| b.glide.go(@intCast(i * 100), &g.load);
    try std.testing.expect(!b.atRest());
    const last = try T.row(&b, "Qwen4  ━━━");
    try std.testing.expectEqual(b.dock.was.n - 1, last);
    _ = try T.row(&b, "6.0 of 13 GB");
    for ("fix the cart\r") |x| if (b.ed.parser.feed(x)) |k| try b.key(k);
    const at = try T.row(&b, "› fix the cart");
    try std.testing.expect(at < try T.row(&b, "Qwen4 is still loading, 6.0 of 13 GB"));
    try std.testing.expectError(error.TestNotThere, T.row(&b, "queued"));
    try std.testing.expect(b.waiting.popBut(begin.holds(&c)) == null);
    // Esc: it is in the line again, and the loading goes on
    b.esc_at = 0;
    try b.key(.escape);
    try std.testing.expectEqualStrings("fix the cart", b.ed.line());
    try std.testing.expect(!b.waiting.any() and !Composer.stopped(&b) and begin.now.load(.acquire) == &g);
    for (" now\r/model\r") |x| if (b.ed.parser.feed(x)) |k| try b.key(k);
    const x = b.waiting.popBut(begin.holds(&c)).?;
    defer x.line.deinit(a);
    try std.testing.expectEqualStrings("/model", x.line.shown);
    for ("half") |ch| if (b.ed.parser.feed(ch)) |k| try b.key(k);
    begin.now.store(null, .release); // it stands
    const y = b.waiting.popBut(begin.holds(&c)).?;
    defer y.line.deinit(a);
    try std.testing.expectEqualStrings("fix the cart now", y.line.shown);
    // or it will not come: the messages are in the line, and what was being typed is kept
    for ([_][]const u8{ "one", "two" }) |m| try b.waiting.push(.{ .line = .{ .shown = try a.dupe(u8, m) } });
    try b.giveBack(true);
    try std.testing.expectEqualStrings("one\ntwo", b.ed.line());
    try std.testing.expectEqualStrings("half", b.kept.?.shown);
    try std.testing.expect(!b.waiting.any());
}

test "chat composer: another background turns the theme, and what the terminal can do stays" {
    const a = std.testing.allocator;
    const cells = @import("screen/cells.zig");
    defer {
        cells.grey = 0;
        cells.live = 0;
        cells.hot = 0;
    }
    var none: std.Io.Writer.Discarding = .init(&.{});
    var r: @import("who_answers/remote.zig").Remote = .{ .gpa = a, .port = 0, .n_ctx = 65536 };
    var c: Chat = .init(a, std.testing.io, .{ .remote = &r }, &none.writer, false);
    defer c.deinit();
    var hist = History.init(a, 4);
    defer hist.deinit();
    var b: Composer = .{ .c = &c, .dock = .{ .gpa = a, .io = c.io, .scr = .{ .gpa = a } }, .ed = .init(a, &hist), .menu = .{ .gpa = a, .io = c.io }, .waiting = .{ .gpa = a } };
    defer b.deinit();
    defer b.dock.scr.?.deinit();
    b.theme = theme.from(.{ 0, 0, 0 }, true);
    b.theme.keys = true;
    b.dock.lock();
    defer b.dock.unlock();
    try b.turned(.{ 0, 0, 0 }); // the same: nothing to do
    try std.testing.expectEqual(@as(usize, 0), b.dock.scr.?.old.items.len);
    try b.turned(.{ 255, 255, 255 });
    const white = theme.from(.{ 255, 255, 255 }, true);
    try std.testing.expectEqualStrings(white.user.seq(), b.theme.user.seq());
    try std.testing.expect(b.theme.keys and b.dock.anew and b.dock.scr.?.old.items.len == 1);
    try std.testing.expect(cells.grey == white.grey and cells.live == white.warm and white.warm != 0);
    b.dock.mono = true; // NO_COLOR has no tones to turn
    try b.turned(.{ 0, 0, 0 });
    try std.testing.expect(b.theme.bg.?[0] == 255);
}

test "the shown tokens change once a second, and begin anew with the next exchange" {
    var p: Pace = .{};
    p.see(0, 900); // (it waits for the first one)
    p.see(1, 1000);
    try std.testing.expectEqual(@as(usize, 0), p.shown);
    var was: usize = 0;
    var n: usize = 0;
    for (0..300) |i| { // ten seconds, 30 pictures in each
        p.see(1 + i * 4, @intCast(1000 + i * 33));
        n += @intFromBool(p.shown != was);
        was = p.shown;
    }
    try std.testing.expect(n >= 9 and n <= 11 and p.shown > 1000);
    p.see(3, 11_000);
    try std.testing.expectEqual(@as(usize, 3), p.shown);
    var b: [48]u8 = undefined;
    try std.testing.expectEqualStrings("2s" ++ text.sep ++ "1.2K tokens", Composer.figures(&b, 2900, 1200));
    try std.testing.expectEqualStrings("1m 05s", Composer.figures(&b, 65_900, 0));
}

const Power = struct { // awake.zig's, for the tests
    pub fn ask(_: *u32) bool {
        return true;
    }
    fn give(_: u32) void {}
};

test "chat composer: a question takes a clear y, not a letter of what is being typed" {
    const a = std.testing.allocator;
    var c: Chat = undefined;
    c.gpa = a;
    c.io = std.testing.io;
    c.coder = null;
    c.leave = .{};
    c.notify = false;
    c.awake = .{ .ask = Power.ask, .give = Power.give };
    c.awake.hold(); // as in a turn
    c.whole = .init(false);
    c.refill = null;
    c.attached = .{ .gpa = a, .io = c.io };
    var hist = History.init(a, 10);
    defer hist.deinit();
    var b: Composer = .{ .c = &c, .dock = .{ .gpa = a, .io = c.io }, .ed = .init(a, &hist), .menu = .{ .gpa = a, .io = c.io }, .waiting = .{ .gpa = a } };
    defer b.deinit();
    const T = struct {
        var asleep: usize = 0;
        fn type_(x: *Composer, s: []const u8) !void {
            x.dock.lock();
            defer x.dock.unlock();
            for (s) |ch| if (x.ed.parser.feed(ch)) |k| try x.key(k);
        }
        /// `ms`: how long the question has been in sight (0: not yet, a word was just typed).
        fn later(x: *Composer, ms: i64, s: []const u8) void {
            while (true) { // the question is there
                x.dock.lock();
                const open = x.panel != null;
                x.dock.unlock();
                if (open) break;
                std.Thread.yield() catch {};
            }
            asleep += @intFromBool(!x.c.awake.held); // it may, while nobody answers
            type_(x, "es, and tests") catch {};
            x.dock.lock();
            if (ms > 0) {
                x.typing = term.nowMs();
                x.stood = x.typing - ms;
            }
            x.dock.unlock();
            type_(x, s) catch {};
        }
    };
    const q = [_]panel_zig.Question{.{ .text = "Allow this?", .choices = &.{ .{ .label = "Yes", .letter = 'y' }, .{ .label = "No", .letter = 'n' } } }};
    // the last two: a draft was read over once more, and its Enter comes just after the question
    for ([_]struct { i64, []const u8, []const u8 }{ .{ 2000, "y", "Yes" }, .{ 2000, "n", "No" }, .{ 2000, "3later\r", "later" }, .{ 0, "y\x03", "(no answer)" }, .{ 600, "\r\x03", "(no answer)" }, .{ 600, "y\x03", "(no answer)" } }) |x| {
        b.ed.reset();
        b.stop.store(false, .release);
        try T.type_(&b, "y");
        const th = try std.Thread.spawn(.{}, T.later, .{ &b, x[0], x[1] });
        var p: Panel = .init(a, "", &q);
        defer p.deinit();
        Composer.ask(&b, &p);
        th.join();
        var buf: [32]u8 = undefined;
        try std.testing.expectEqualStrings(x[2], p.answer(&buf, 0));
        try std.testing.expect(std.mem.startsWith(u8, b.ed.line(), "yes, and tests"));
    }
    try std.testing.expect(T.asleep == 6 and c.awake.held); // and after the answer it may not
    b.ed.reset(); // with no draft less time is enough, and what does not answer is never too early
    b.stood = 10_000;
    try std.testing.expect(b.tooEarly(.enter, 10_500) and !b.tooEarly(.enter, 10_600) and !b.tooEarly(.down, 10_100));
    // who answers at once is told, sees the question again soon, and no letter stays in the line
    var p: Panel = .init(a, "", &q);
    defer p.deinit();
    b.panel = &p;
    defer b.panel = null;
    b.typing = 0;
    b.stood = term.nowMs();
    try T.type_(&b, "y");
    try std.testing.expect(p.state == .open and b.slip and b.stood == 0 and b.typing <= term.nowMs() + 400);
    b.stand(b.typing);
    try std.testing.expectEqualStrings("", b.ed.line());
    try std.testing.expect(!b.tooEarly(.enter, b.stood + 300));
    b.typing = 0;
    b.stood = term.nowMs() - 300;
    try T.type_(&b, "y");
    try std.testing.expect(p.state == .done);
    // but the first letters of a message stay, and the question waits for its end
    p.state = .open;
    b.again = false;
    b.stood = term.nowMs();
    try T.type_(&b, "ye");
    b.stand(term.nowMs());
    try std.testing.expectEqualStrings("ye", b.ed.line());
    try std.testing.expect(b.tooEarly(.enter, b.stood + 1000));
}

test "chat composer: a list that the user opened stands at once; the model's question waits for a pause" {
    const a = std.testing.allocator;
    var c: Chat = undefined;
    c.gpa = a;
    c.io = std.testing.io;
    c.coder = null;
    c.leave = .{};
    c.notify = false;
    c.awake = .{};
    c.whole = .init(false);
    c.refill = null;
    c.notify = false;
    c.attached = .{ .gpa = a, .io = c.io };
    var hist = History.init(a, 10);
    defer hist.deinit();
    var b: Composer = .{ .c = &c, .dock = .{ .gpa = a, .io = c.io }, .ed = .init(a, &hist), .menu = .{ .gpa = a, .io = c.io }, .waiting = .{ .gpa = a } };
    defer b.deinit();
    const T = struct {
        fn later(x: *Composer) void {
            while (true) {
                x.dock.lock();
                defer x.dock.unlock();
                if (x.panel) |p| {
                    _ = x.heard("2", 0);
                    if (p.state == .open) p.state = .closed;
                    return x.cond.signal(x.c.io);
                }
            }
        }
    };
    const q = [_]panel_zig.Question{.{ .text = "Which?", .choices = &.{ .{ .label = "One" }, .{ .label = "Two" } }, .other = "" }};
    for ([_]struct { []const u8, bool, []const u8, []const u8 }{
        .{ "/config\r", true, "Two", "" }, .{ "\x0f", true, "Two", "" },
        .{ "/config\rnext", true, "(no answer)", "next2" }, // something was typed since
        .{ "go on\r", false, "(no answer)", "2" }, // it can be the y of a yes that was meant for the line
    }) |x| {
        b.ed.reset();
        _ = b.heard(x[0], 0);
        const th = try std.Thread.spawn(.{}, T.later, .{&b});
        var p: Panel = .init(a, "", &q);
        defer p.deinit();
        p.own = x[1];
        Composer.ask(&b, &p);
        th.join();
        var buf: [32]u8 = undefined;
        try std.testing.expectEqualStrings(x[2], p.answer(&buf, 0));
        try std.testing.expectEqualStrings(x[3], b.ed.line());
    }
}

test "chat composer: the terminal went from dark to light: it is asked for its background, and only a new one counts" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const cells = @import("screen/cells.zig");
    const was = .{ cells.grey, cells.live, cells.hot };
    defer cells.grey, cells.live, cells.hot = was;
    var c: Chat = undefined;
    c.gpa = a;
    c.io = std.testing.io;
    c.coder = null;
    c.disp.lock = .init;
    c.disp.crew = .{};
    var hist = History.init(a, 10);
    defer hist.deinit();
    var p: [2]std.c.fd_t = undefined;
    try std.testing.expect(std.c.pipe(&p) == 0);
    defer for (p) |fd| {
        _ = std.c.close(fd);
    };
    var b: Composer = .{ .c = &c, .dock = .{ .gpa = a, .io = c.io, .fd = p[1] }, .ed = .init(a, &hist), .menu = .{ .gpa = a, .io = c.io }, .waiting = .{ .gpa = a }, .theme = theme.from(.{ 20, 20, 24 }, true) };
    defer b.deinit();
    defer b.dock.o.deinit(a);
    b.dock.lock();
    defer b.dock.unlock();
    const question = "\x1b]11;?\x1b\\";
    const white = "\x1b]11;rgb:ffff/ffff/ffff";
    const Said = struct {
        fn since(fd: std.c.fd_t, buf: []u8) []const u8 {
            var fds = [_]std.c.pollfd{.{ .fd = fd, .events = std.c.POLL.IN, .revents = 0 }};
            if (std.c.poll(&fds, 1, 0) <= 0) return "";
            return buf[0..@intCast(@max(0, std.c.read(fd, buf.ptr, buf.len)))];
        }
    };
    var buf: [8192]u8 = undefined;
    _ = b.heard("\x1b[?997;2n", 0); // it says so
    try std.testing.expectEqualStrings(question, Said.since(p[0], &buf));
    _ = b.heard(white[0..9], 0); // (in two parts, as over ssh)
    _ = b.heard(white[9..] ++ "\x1b\\", 5);
    try std.testing.expectEqual([3]u8{ 255, 255, 255 }, b.theme.bg.?);
    try std.testing.expect(Said.since(p[0], &buf).len > 0); // drawn anew
    _ = b.heard("\x1b[I", 0); // or it changed while another window was in front
    try std.testing.expectEqualStrings(question, Said.since(p[0], &buf));
    _ = b.heard(white ++ "\x07", 0);
    try std.testing.expectEqualStrings("", Said.since(p[0], &buf)); // the same: nothing to do
    try std.testing.expectEqualStrings("", b.ed.line());
    b.theme.bg = null; // a terminal that never answered is not asked again
    _ = b.heard("\x1b[I", 0);
    try std.testing.expectEqualStrings("", Said.since(p[0], &buf));
}

test "chat composer: the title says what goes on, and only a long turn that nobody watched is told on the desktop" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    notify.pretend = .{ .term = "xterm-ghostty" };
    defer notify.pretend = null;
    var c: Chat = undefined;
    c.gpa = a;
    c.io = std.testing.io;
    c.coder = null;
    c.leave = .{};
    c.awake = .{};
    c.notify = true;
    var hist = History.init(a, 10);
    defer hist.deinit();
    var p: [2]std.c.fd_t = undefined;
    try std.testing.expect(std.c.pipe(&p) == 0);
    defer for (p) |fd| {
        _ = std.c.close(fd);
    };
    var b: Composer = .{ .c = &c, .dock = .{ .gpa = a, .io = c.io, .fd = p[1] }, .ed = .init(a, &hist), .menu = .{ .gpa = a, .io = c.io }, .waiting = .{ .gpa = a } };
    defer b.deinit();
    defer b.dock.o.deinit(a);
    const Said = struct {
        fn since(fd: std.c.fd_t, buf: []u8) []const u8 {
            var fds = [_]std.c.pollfd{.{ .fd = fd, .events = std.c.POLL.IN, .revents = 0 }};
            if (std.c.poll(&fds, 1, 0) <= 0) return "";
            return buf[0..@intCast(@max(0, std.c.read(fd, buf.ptr, buf.len)))];
        }
    };
    var buf: [4096]u8 = undefined;
    const is = std.testing.expectEqualStrings;
    b.title.on = true;
    const answer = "\n**Two links** are dead; see below.\n\nmore";
    b.title.heard("audit the website");
    Composer.told(&b, .working, "");
    Composer.told(&b, .working, "");
    try is("\x1b]2;working: audit the website\x07", Said.since(p[0], &buf));
    b.looks = false;
    Composer.told(&b, .done, answer); // it was quick
    try is("\x1b]2;done: audit the website\x07", Said.since(p[0], &buf));
    const notice_ = "\x1b]777;notify;Zinc is done: audit the website;Two links are dead, see below.\x1b\\";
    for ([_]struct { ?bool, bool, bool, []const u8 }{ .{ false, true, false, notice_ }, .{ true, true, false, "" }, .{ false, false, false, "" }, .{ false, true, true, "" } }) |x| {
        Composer.told(&b, .working, "");
        _ = Said.since(p[0], &buf);
        b.looks = x[0];
        c.notify = x[1];
        b.stop.store(x[2], .release); // Esc
        b.turn_at = term.nowMs() - notify.min_ms - 1;
        Composer.told(&b, .done, answer);
        const got = Said.since(p[0], &buf);
        try is(x[3], got[std.mem.indexOfScalar(u8, got, 7).? + 1 ..]);
        try std.testing.expect(std.mem.startsWith(u8, got, if (x[2]) "\x1b]2;stopped: " else "\x1b]2;done: "));
        Composer.told(&b, .done, answer); // (a turn in a turn: said once)
        try std.testing.expect(std.mem.indexOf(u8, Said.since(p[0], &buf), "notify") == null);
        b.stop.store(false, .release);
    }
}

test "chat composer: a line finished during the work is taken; a command and the rest wait" {
    const a = std.testing.allocator;
    var c: Chat = undefined;
    c.gpa = a;
    c.io = std.testing.io;
    c.coder = null;
    c.leave = .{};
    c.whole = .init(false);
    c.refill = null;
    c.disp.once = false;
    c.attached = .{ .gpa = a, .io = c.io };
    var hist = History.init(a, 10);
    defer hist.deinit();
    var b: Composer = .{ .c = &c, .dock = .{ .gpa = a, .io = c.io }, .ed = .init(a, &hist), .busy = true, .menu = .{ .gpa = a, .io = c.io }, .waiting = .{ .gpa = a } };
    defer b.deinit();
    for ("\rnow tesst\x7f\x7ft it\r/undo\rmore\rhalf") |x| if (b.ed.parser.feed(x)) |k| try b.key(k);
    const one = Composer.take(&b).?;
    defer one.deinit(a);
    try std.testing.expectEqualStrings("now test it", one.shown);
    try std.testing.expect(Composer.take(&b) == null); // the command first
    try std.testing.expectEqualStrings("half", b.ed.line());
    try std.testing.expect(!Composer.stopped(&b));
    try b.key(.escape);
    try std.testing.expect(Composer.stopped(&b));
    const x = b.next().?;
    defer x.line.deinit(a);
    try std.testing.expectEqualStrings("/undo", x.line.shown);
    try std.testing.expect(!Composer.stopped(&b));
}

test "chat composer: while it works a command that tells something is answered at once, /exit ends the chat, the rest waits" {
    const a = std.testing.allocator;
    var none: std.Io.Writer.Discarding = .init(&.{});
    var r: @import("who_answers/remote.zig").Remote = .{ .gpa = a, .port = 0, .n_ctx = 65536 };
    var c: Chat = .init(a, std.testing.io, .{ .remote = &r }, &none.writer, false);
    defer c.deinit();
    try c.convo.add(.{ .role = .user, .content = "fix the slug" });
    var still: beside.Still = .{ .ar = .init(a) };
    defer still.ar.deinit();
    c.still = &still;
    var hist = History.init(a, 10);
    defer hist.deinit();
    var b: Composer = .{ .c = &c, .dock = .{ .gpa = a, .io = c.io, .cols = 100, .rows = 60 }, .ed = .init(a, &hist), .busy = true, .menu = .{ .gpa = a, .io = c.io }, .waiting = .{ .gpa = a } };
    defer b.deinit();
    b.btw = .{ .gpa = a, .io = c.io, .remote = r };
    for ("/context\r") |x| if (b.ed.parser.feed(x)) |k| try b.key(k);
    try std.testing.expectEqual(@as(usize, 1), b.waiting.lines()); // no still of the chat: it waits as before
    (b.waiting.pop().?).line.deinit(a);
    still.take(&c);
    for ([_]struct { []const u8, []const u8 }{ .{ "/context\r", "fix the slug" }, .{ "/help\r", "Shift+Tab" }, .{ "/frob\r", "/frob" } }) |x| {
        for (x[0]) |ch| if (b.ed.parser.feed(ch)) |k| try b.key(k);
        b.btw.?.th.?.join();
        b.btw.?.th = null;
        var ar: std.heap.ArenaAllocator = .init(a);
        defer ar.deinit();
        var w: std.Io.Writer.Allocating = .init(ar.allocator());
        try b.btw.?.rows(&w.writer, ar.allocator(), 100, 46, false, &b.theme);
        errdefer std.debug.print("{s}\n", .{w.written()});
        try std.testing.expect(std.mem.indexOf(u8, w.written(), x[1]) != null);
        try std.testing.expect(!b.waiting.any() and !Composer.stopped(&b) and b.ed.line().len == 0);
    }
    for ("/undo\r") |x| if (b.ed.parser.feed(x)) |k| try b.key(k);
    try std.testing.expect(b.waiting.lines() == 1 and b.btw.?.state == .none and !b.eof);
    try b.key(.eof); // Ctrl+D: at once, the step is stopped too
    try std.testing.expect(b.eof and c.leave.now() and b.stop.load(.acquire));
    b.eof = false;
    b.stop.store(false, .release);
    c.leave.why.store(.stay, .release);
    for ("/exit\r") |x| if (b.ed.parser.feed(x)) |k| try b.key(k);
    try std.testing.expect(b.eof and b.waiting.lines() == 1 and c.leave.now() and !Composer.stopped(&b)); // the step is finished
}

test "chat composer: /btw asks Zinc's server also when that was started after the chat began" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const rig = @import("coding/coder_test.zig");
    var g: rig.Rig = undefined;
    try g.init(&.{rig.says("A short name.")});
    defer g.deinit();
    const a = std.testing.allocator;
    var hist = History.init(a, 10);
    defer hist.deinit();
    var b: Composer = .{ .c = &g.c, .dock = .{ .gpa = a, .io = g.c.io, .cols = 100, .rows = 60 }, .ed = .init(a, &hist), .menu = .{ .gpa = a, .io = g.c.io }, .waiting = .{ .gpa = a } };
    defer b.deinit();
    b.btw = .{ .gpa = a, .io = g.c.io, .remote = .{ .gpa = a, .port = 0 } };
    for ("/btw what is a slug?\r") |x| if (b.ed.parser.feed(x)) |k| try b.key(k);
    b.btw.?.th.?.join();
    b.btw.?.th = null;
    try std.testing.expectEqualStrings("A short name.", b.btw.?.answer.items);
}

test "what goes on: a flash does not show, and the light starts again with a new text" {
    var b: Composer = undefined;
    b.text_n = 0;
    b.text_is = 0;
    b.next_text = 0;
    b.was_busy = false;
    try std.testing.expectEqualStrings("Reading", b.steady("Reading", 1000));
    try std.testing.expectEqual(@as(i64, 1000), b.lit_at);
    try std.testing.expectEqualStrings("Reading", b.steady("Thinking", 1080));
    try std.testing.expectEqualStrings("Reading", b.steady("Run ls", 1160)); // Thinking was a flash
    try std.testing.expectEqualStrings("Reading", b.steady("Run ls", 1320));
    try std.testing.expectEqualStrings("Run ls", b.steady("Run ls", 1420));
    try std.testing.expectEqual(@as(i64, 1420), b.lit_at);
    // a file is written, a line each tenth of a second
    var w: [64]u8 = undefined;
    for (0..20) |i| _ = b.steady(try std.fmt.bufPrint(&w, "Writing a, line {d}", .{i}), @intCast(1500 + 100 * i));
    try std.testing.expectEqualStrings("Writing a, line 20", b.steady("Writing a, line 20", 3500));
    try std.testing.expectEqual(@as(i64, 1800), b.lit_at);
}

test "chat composer: with nothing going on the chat looks after itself every ten seconds, not twice a second" {
    const a = std.testing.allocator;
    var hist = History.init(a, 4);
    defer hist.deinit();
    var c: Chat = undefined;
    c.coder = null;
    const b: Composer = .{ .c = &c, .dock = .{ .gpa = a, .io = std.testing.io }, .ed = .init(a, &hist), .menu = .{ .gpa = a, .io = std.testing.io }, .waiting = .{ .gpa = a } };
    const far_off: i32 = if (@import("builtin").os.tag == .windows) 500 else 10_000;
    try std.testing.expectEqual(far_off, b.nap());
}

test "chat composer: the list has the subagents at work; Down from the last one, or /subagents, brings those that are done" {
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const crew = &x.c.disp.crew;
    for ([_][]const u8{ "Audit the site", "Audit the codecs" }, 0..) |n, i| {
        crew.start();
        const one = crew.add(n);
        crew.begin(one);
        if (i > 0) break;
        crew.end(one, true);
        crew.over();
    }
    try std.testing.expect(x.shows("Audit the codecs") and !x.shows("Audit the site"));
    try x.keys_("\x1b[B");
    try std.testing.expect(x.b.under.on != null and !x.shows("Audit the site"));
    try x.keys_("\x1b[B");
    try std.testing.expect(x.shows(theme.pick ++ " Audit the site") and x.shows("Audit the codecs"));
    x.b.under.on = null;
    try std.testing.expect(!x.shows("Audit the site") and !x.b.under.all);
    try x.keys_("/subagents\r");
    try std.testing.expect(x.line().len == 0 and !x.b.waiting.any() and x.shows(theme.pick ++ " Audit the codecs") and x.shows("Audit the site"));
}

test {
    _ = @import("composer/pasting_test.zig");
    _ = @import("composer/mouse_test.zig");
    _ = @import("composer/line_test.zig");
}
