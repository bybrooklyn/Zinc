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

test "chat composer: while Qwen4 loads the bar stands in the last row; a message stands labelled queued and waits, Esc has it back, a command runs" {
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
    _ = try T.row(&b, "queued"); // it waits, labelled, until the model stands: not sent yet
    _ = try T.row(&b, "up edits what waits");
    _ = try T.row(&b, "esc takes it back");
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

const Power = struct { // awake.zig's, for the tests
    pub fn ask(_: *u32) bool {
        return true;
    }
    fn give(_: u32) void {}
};

test "chat composer: a question takes a clear y, not a letter of what is being typed" {
    const a = std.testing.allocator;
    var c: Chat = undefined;
    c.audit = .{};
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
    for ([_]struct { i64, []const u8, []const u8 }{ .{ 2000, "y\r", "Yes" }, .{ 2000, "n\r", "No" }, .{ 2000, "3later\r", "later" }, .{ 0, "y\x03", "(no answer)" }, .{ 600, "\r\x03", "(no answer)" }, .{ 600, "y\x03", "(no answer)" } }) |x| {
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
    try T.type_(&b, "y\r");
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
    c.audit = .{};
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
                    _ = x.heard("2\r", 0);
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

test "chat composer remote: a pushed line waits in the same queue and steers; one starting / or ! is refused, never queued; stop halts while busy" {
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const a = std.testing.allocator;
    const b = &x.b;
    const Push = struct {
        fn go(y: *Composer, s: []const u8) void {
            _ = y.remotePush(s) catch {};
        }
    };
    b.busy = true; // (a turn goes on)
    const th = try std.Thread.spawn(.{}, Push.go, .{ b, "and the tests" });
    th.join();
    const one = Composer.take(b).?;
    defer one.deinit(a);
    try std.testing.expectEqualStrings("and the tests", one.shown);
    for ([_][]const u8{ "/exit", "/yolo", "  !rm -rf x", "\t/model zinc", "", "   " }) |s| {
        try std.testing.expect(!try b.remotePush(s));
    }
    try std.testing.expectEqual(@as(usize, 0), b.waiting.lines());
    try std.testing.expect(try b.remotePush("later"));
    const two = b.next().?;
    defer two.line.deinit(a);
    try std.testing.expectEqualStrings("later", two.line.shown);
    b.busy = false;
    b.remoteStop(); // at rest: nothing
    try std.testing.expect(!Composer.stopped(b));
    b.busy = true;
    b.remoteStop();
    try std.testing.expect(Composer.stopped(b));
    b.stop.store(false, .release);
    b.busy = false;
    // a standing panel is closed by it, and `ask` wakes and clears it
    const q = [_]panel_zig.Question{.{ .text = "Allow?", .other = "", .choices = &.{ .{ .label = "Yes" }, .{ .label = "No" } } }};
    var p: Panel = .init(a, "", &q);
    defer p.deinit();
    const Ask = struct {
        fn go(y: *Composer, pp: *Panel) void {
            Composer.ask(y, pp);
        }
    };
    const ath = try std.Thread.spawn(.{}, Ask.go, .{ b, &p });
    while (true) {
        b.dock.lock();
        const open = b.panel != null;
        b.dock.unlock();
        if (open) break;
        std.Thread.yield() catch {};
    }
    b.remoteStop();
    ath.join();
    try std.testing.expect(p.state == .closed);
    b.stop.store(false, .release);
}

test "chat composer remote: standing copies the questions under their generation, a secret's typed words are not in the copy, and the first answer wins whole" {
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const a = std.testing.allocator;
    const b = &x.b;
    var ar: std.heap.ArenaAllocator = .init(a);
    defer ar.deinit();
    const aa = ar.allocator();
    const T = struct {
        fn wait(y: *Composer, al: std.mem.Allocator) !Composer.Standing {
            while (true) {
                if (try y.standing(al)) |s| return s;
                std.Thread.yield() catch {};
            }
        }
        fn ask(y: *Composer, p: *Panel) void {
            Composer.ask(y, p);
        }
        fn answer(y: *Composer, gen: u64, done: *std.atomic.Value(bool)) void {
            _ = y.remoteAnswer(gen, &.{ "Yes", "sk-remote" }) catch {};
            done.store(true, .release);
        }
    };
    const qs = [_]panel_zig.Question{
        .{ .text = "Allow this?", .other = "Say what to do instead", .choices = &.{ .{ .label = "Yes", .letter = 'y' }, .{ .label = "No", .letter = 'n' } } },
        .{ .text = "The key?", .other = "Paste it here", .secret = true, .choices = &.{} },
    };
    var p: Panel = .init(a, "Ask", &qs);
    defer p.deinit();
    const th = try std.Thread.spawn(.{}, T.ask, .{ b, &p });
    const st = try T.wait(b, aa);
    try std.testing.expectEqual(@as(usize, 2), st.questions.len);
    try std.testing.expectEqualStrings("Allow this?", st.questions[0].text);
    try std.testing.expectEqualStrings("Yes", st.questions[0].choices[0].label);
    try std.testing.expect(st.questions[0].text.ptr != qs[0].text.ptr); // a copy, on the arena
    try std.testing.expect(st.questions[1].secret);
    // the terminal types part of the secret answer: holding the lock, as the box's thread does
    {
        b.dock.lock();
        defer b.dock.unlock();
        var ps: keys.Parser = .{};
        try p.key(.right);
        for ("sk-terminal") |ch| if (ps.feed(ch)) |k| try p.key(k);
        try std.testing.expectEqualStrings("sk-terminal", p.typed[1].items);
    }
    const st2 = (try b.standing(aa)).?;
    try std.testing.expectEqual(st.gen, st2.gen);
    for (st2.questions) |q| {
        for ([_][]const u8{ q.head, q.text, q.note, q.also, q.block, q.other }) |s| {
            try std.testing.expect(std.mem.indexOf(u8, s, "sk-terminal") == null);
        }
        for (q.choices) |c| for ([_][]const u8{ c.label, c.note }) |s| {
            try std.testing.expect(std.mem.indexOf(u8, s, "sk-terminal") == null);
        };
    }
    try std.testing.expect(!try b.remoteAnswer(st.gen + 1, &.{ "Yes", "sk-remote" })); // stale
    try std.testing.expect(!try b.remoteAnswer(st.gen, &.{"Yes"})); // one short
    {
        b.dock.lock();
        defer b.dock.unlock();
        try std.testing.expect(p.state == .open);
    }
    // while this thread holds the lock the terminal's thread could not feed keys either: the answer waits
    var answered: std.atomic.Value(bool) = .init(false);
    b.dock.lock();
    const rth = try std.Thread.spawn(.{}, T.answer, .{ b, st.gen, &answered });
    try std.testing.io.sleep(.fromMilliseconds(50), .awake);
    try std.testing.expect(!answered.load(.acquire));
    b.dock.unlock();
    rth.join();
    try std.testing.expect(answered.load(.acquire));
    try std.testing.expect(!try b.remoteAnswer(st.gen, &.{ "No", "changed" })); // the first won
    th.join();
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Yes", p.answer(&buf, 0));
    try std.testing.expectEqualStrings("sk-remote", p.words(1));
    try std.testing.expect((try b.standing(aa)) == null);
    {
        b.dock.lock();
        defer b.dock.unlock();
        try std.testing.expectEqual(st.gen + 1, b.panel_gen); // cleared: on again
    }
    // the next panel stands under the next generation, and the old one is stale against it
    const q2 = [_]panel_zig.Question{.{ .text = "Again?", .other = "", .choices = &.{ .{ .label = "Yes" }, .{ .label = "No" } } }};
    var p2: Panel = .init(a, "Ask", &q2);
    defer p2.deinit();
    const th2 = try std.Thread.spawn(.{}, T.ask, .{ b, &p2 });
    const st3 = try T.wait(b, aa);
    try std.testing.expectEqual(st.gen + 2, st3.gen);
    try std.testing.expect(!try b.remoteAnswer(st.gen, &.{"Yes"}));
    try std.testing.expect(try b.remoteAnswer(st3.gen, &.{"No"}));
    th2.join();
    try std.testing.expectEqualStrings("No", p2.answer(&buf, 0));
    {
        b.dock.lock();
        defer b.dock.unlock();
        try std.testing.expectEqual(st.gen + 3, b.panel_gen);
    }
}

test "chat composer remote: a panel only the terminal may answer takes none, and an answer that fits nothing refuses the whole set" {
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const a = std.testing.allocator;
    const b = &x.b;
    var ar: std.heap.ArenaAllocator = .init(a);
    defer ar.deinit();
    try std.testing.expect((try b.standing(ar.allocator())) == null);
    try std.testing.expect(!try b.remoteAnswer(0, &.{"Yes"}));
    const Dummy = struct {
        fn f(_: *anyopaque) void {}
    };
    const qs = [_]panel_zig.Question{
        .{ .text = "Which extras?", .many = true, .other = "Something else", .choices = &.{ .{ .label = "Tests" }, .{ .label = "Docs" }, .{ .label = "Types" } } },
        .{ .text = "Allow?", .other = "", .choices = &.{ .{ .label = "Yes" }, .{ .label = "No" } } },
    };
    var p: Panel = .init(a, "Ask", &qs);
    defer p.deinit();
    b.panel = &p; // (as `ask` puts it there; the generation is the one `standing` hands out)
    defer b.panel = null;
    const st = (try b.standing(ar.allocator())).?;
    p.local = true; // (sudo_panel.zig's panels)
    try std.testing.expect(!try b.remoteAnswer(st.gen, &.{ "Tests, Docs", "Yes" }));
    p.local = false;
    p.aside = .{ .ctx = &p, .f = Dummy.f }; // (the terminal lent to sudo for a password)
    try std.testing.expect(!try b.remoteAnswer(st.gen, &.{ "Tests, Docs", "Yes" }));
    p.aside = null;
    // the second answer is neither a choice nor anything to type: refused whole, nothing put in
    try std.testing.expect(!try b.remoteAnswer(st.gen, &.{ "Tests, Docs", "Maybe" }));
    try std.testing.expect(p.state == .open and p.picked[0] == 0 and p.picked[1] == 0);
    try std.testing.expect(try b.remoteAnswer(st.gen, &.{ "Tests, Docs", "Yes" }));
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Tests, Docs", p.answer(&buf, 0));
    try std.testing.expectEqualStrings("Yes", p.answer(&buf, 1));
    // labels and typed words together, as the panel itself writes a many answer
    p.state = .open;
    try std.testing.expect(try b.remoteAnswer(st.gen, &.{ "Tests, and fun", "No" }));
    try std.testing.expect(p.chose(0, 0) and !p.chose(0, 1));
    try std.testing.expectEqualStrings("and fun", p.words(0));
    try std.testing.expectEqualStrings("Tests, and fun", p.answer(&buf, 0));
}

test "chat composer: the terminal went from dark to light: it is asked for its background, and only a new one counts" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const cells = @import("screen/cells.zig");
    const was = .{ cells.grey, cells.live, cells.hot };
    defer cells.grey, cells.live, cells.hot = was;
    var c: Chat = undefined;
    c.audit = .{};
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
    c.audit = .{};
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
    c.audit = .{};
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
    try std.testing.expectEqual(@as(usize, 0), b.waiting.lines()); // no still of the chat: taken at the next step, not queued
    const pending = Composer.takeNow(&b).?;
    defer a.free(pending);
    try std.testing.expectEqualStrings("/context", pending);
    try std.testing.expect(b.now_cmds.items.len == 0);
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
    try std.testing.expect(x.shows(theme.pick ++ " └ " ++ theme.dot ++ " Audit the site") and x.shows("Audit the codecs"));
    x.b.under.on = null;
    try std.testing.expect(!x.shows("Audit the site") and !x.b.under.all);
    try x.keys_("/subagents\r");
    try std.testing.expect(x.line().len == 0 and !x.b.waiting.any() and x.shows(theme.pick ++ " ├ " ++ theme.dot ++ " Audit the codecs") and x.shows("Audit the site"));
}

/// A chat with the scripted server, its box, and /superverify on: what the tests of its repair share.
const Checked = struct {
    g: @import("coding/coder_test.zig").Rig,
    hist: History,
    b: Composer,

    fn init(x: *Checked, replies: []const []const u8) !void {
        const a = std.testing.allocator;
        try x.g.init(replies);
        const c = &x.g.c;
        x.hist = .init(a, 10);
        x.b = .{ .c = c, .dock = .{ .gpa = a, .io = c.io, .cols = 100, .rows = 60 }, .ed = .init(a, &x.hist), .menu = .{ .gpa = a, .io = c.io }, .waiting = .{ .gpa = a } };
        c.disp.poll = .{ .ctx = &x.b, .f = Composer.stopped };
        c.steer = .{ .ctx = &x.b, .f = Composer.take };
        c.audit.on = true;
        c.audit.io = c.io;
        try c.convo.add(.{ .role = .user, .content = "never touch the config file" });
        try c.convo.add(.{ .role = .assistant, .content = "I rewrote the config file." });
    }

    fn deinit(x: *Checked) void {
        x.g.c.disp.poll = null;
        x.g.c.steer = null;
        x.b.deinit();
        x.hist.deinit();
        x.g.deinit();
    }

    fn found(x: *Checked, f: @import("permissions/audit_ask.zig").Finding) !void {
        try x.g.c.audit.found.append(std.heap.page_allocator, f);
    }

    fn type_(x: *Checked, s: []const u8) !void {
        x.b.dock.lock();
        defer x.b.dock.unlock();
        for (s) |ch| if (x.b.ed.parser.feed(ch)) |k| try x.b.key(k);
    }

    /// The box finds that there is something to do, and the chat's thread does it.
    fn taken(x: *Checked) !bool {
        x.b.owed();
        if (!x.b.waiting.any()) return false;
        const it = x.b.next().?;
        try std.testing.expect(it == .audit);
        try x.b.audit();
        x.b.busy = false;
        return true;
    }
};

const quote_found: @import("permissions/audit_ask.zig").Finding = .{ .aspect = .asked, .serious = true, .place = "config", .quote = "never touch the config file" };

test "chat composer: superverify's live line says how far it is, idle and while it works, and then goes" {
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const s = &x.c.audit;
    try std.testing.expect(x.b.atRest() and !x.shows("Checking"));
    s.on = true;
    s.running = true;
    s.checked = 3;
    for (0..5) |_| try s.jobs.append(std.heap.page_allocator, .{ .key = 0, .body = "", .beside = false });
    try std.testing.expect(!x.b.atRest() and x.shows("Checking 4 of 9"));
    x.b.busy = true;
    x.b.turn_at = 1;
    var sb: info.Bar = .{};
    @memcpy(sb.nb[0..12], "Running make");
    sb.nn = 12;
    x.b.draw(&sb);
    x.b.next_at = 0; // (a text shows once it has been true for a moment)
    x.b.draw(&sb);
    for (0..x.b.dock.was.n) |i| {
        const l = x.b.dock.was.get(i);
        if (std.mem.indexOf(u8, l, "Running make") == null) continue;
        try std.testing.expect(std.mem.indexOf(u8, l, "Checking 4 of 9") != null);
        break;
    } else return error.TestUnexpectedResult;
    x.b.busy = false;
    x.b.turn_at = 0;
    s.running = false;
    s.jobs.clearRetainingCapacity();
    try std.testing.expect(x.b.atRest() and !x.shows("Checking"));
}

test "chat composer: superverify asks the model, and what is found while nobody types starts its repair" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const rig = @import("coding/coder_test.zig");
    const head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n{\"choices\":[{\"message\":{\"content\":\"";
    const one = head ++ "{\\\"findings\\\":[{\\\"aspect\\\":\\\"asked\\\",\\\"serious\\\":true,\\\"place\\\":\\\"config\\\",\\\"quote\\\":\\\"never touch the config file\\\",\\\"command\\\":\\\"\\\"}]}\"}}]}";
    const none = head ++ "{\\\"findings\\\":[]}\"}}]}";
    var x: Checked = undefined;
    try x.init(&.{ one, rig.says("I put it back."), none, none });
    defer x.deinit();
    const c = &x.g.c;
    x.g.r.background = true;
    c.audit.model = true;
    try @import("permissions/audit_run.zig").feed(c, true); // the thread asks
    c.audit.thread.?.join();
    c.audit.thread = null;
    try std.testing.expect(c.audit.ready(c.io));
    try std.testing.expect(try x.taken());
    try rig.has(x.g.s.seen.items[0], "\"zinc_background\":true");
    try rig.has(x.g.s.seen.items[1], "Zinc's check of the work, not from the user");
    try rig.has(x.g.s.seen.items[1], "never touch the config file");
    try rig.has(x.g.out.written(), "fixing it");
    try rig.has(x.g.out.written(), "I put it back.");
}

test "chat composer: superverify starts nothing while text stands in the line" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const rig = @import("coding/coder_test.zig");
    var x: Checked = undefined;
    try x.init(&.{ rig.says("I put it back."), rig.says("") });
    defer x.deinit();
    try x.found(quote_found);
    try x.type_("hal");
    try std.testing.expect(!try x.taken());
    try x.b.audit(); // (also one that was on its way when the first letter came)
    try std.testing.expect(x.g.c.audit.found.items.len == 1 and x.g.s.seen.items.len == 0);
    try x.type_("\x7f\x7f\x7f");
    try std.testing.expect(try x.taken());
    try std.testing.expect(x.g.c.audit.found.items.len == 0 and x.g.s.seen.items.len > 0);
}

test "chat composer: Esc stops the repair that superverify began, and none begins until the next message" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var x: Checked = undefined;
    try x.init(&.{ "hang", "" });
    defer x.deinit();
    const c = &x.g.c;
    try x.found(quote_found);
    const th = try std.Thread.spawn(.{}, struct {
        fn esc(y: *Checked) void {
            for (0..1000) |_| {
                if (y.g.s.seen.items.len > 0) break;
                std.testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
            }
            std.testing.io.sleep(.fromMilliseconds(100), .awake) catch {};
            y.b.dock.lock();
            defer y.b.dock.unlock();
            y.b.key(.escape) catch {};
        }
    }.esc, .{&x});
    const began = try x.taken();
    th.join();
    try std.testing.expect(began and c.audit.held);
    try x.found(.{ .place = "other", .quote = "never touch the config file" });
    try std.testing.expect(!c.audit.ready(io) and !try x.taken());
    try x.type_("go on\r");
    x.b.next().?.line.deinit(c.gpa);
    try std.testing.expect(c.audit.ready(io));
}

test "chat composer: superverify leaves a command it tries when a message is sent, and keeps the finding" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    if (@import("../../agent_tools/shell/shell.zig").check(std.testing.allocator, std.testing.io) != null) return error.SkipZigTest;
    const a = std.testing.allocator;
    var x: Checked = undefined;
    try x.init(&.{""});
    defer x.deinit();
    const c = &x.g.c;
    const cache = try std.fmt.allocPrint(a, "{s}-cache", .{x.g.k.project.root});
    defer a.free(cache);
    defer std.Io.Dir.cwd().deleteTree(c.io, cache) catch {};
    x.g.k.cache = cache;
    defer x.g.k.cache = null;
    x.g.k.mode = .auto;
    try x.found(.{ .serious = true, .place = "test", .command = "sleep 60; exit 1" });
    const th = try std.Thread.spawn(.{}, struct {
        fn send(y: *Checked) void {
            std.testing.io.sleep(.fromMilliseconds(700), .awake) catch {};
            y.type_("wait\r") catch {};
        }
    }.send, .{&x});
    const from = term.nowMs();
    const began = try x.taken();
    th.join();
    try std.testing.expect(began and term.nowMs() - from < 30_000);
    try std.testing.expect(c.audit.found.items.len == 1 and x.g.s.seen.items.len == 0);
    try std.testing.expect(std.mem.indexOf(u8, x.g.out.written(), "Checked") == null);
    const m = x.b.next().?; // the user's message goes first
    defer m.line.deinit(c.gpa);
    try std.testing.expectEqualStrings("wait", m.line.shown);
}

test {
    _ = @import("composer/pasting_test.zig");
    _ = @import("composer/mouse_test.zig");
    _ = @import("composer/line_test.zig");
}
