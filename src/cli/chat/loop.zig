//! The input: the line at the bottom, read by its own thread so typing never waits for the
//! model; a plain line reader for dumb terminals; and the one-shot reply.
const std = @import("std");
const term = @import("term.zig");
const notify = @import("notify.zig");
const crew_zig = @import("crew.zig");
const tasks = @import("tasks.zig");
const Pane = @import("pane.zig").Pane;
const under_zig = @import("under.zig");
const start_zig = @import("start.zig");
const Slide = @import("slide.zig").Slide;
const title_zig = @import("title.zig");
const opens = @import("opens.zig");
const btw_zig = @import("btw.zig");
const beside = @import("beside.zig");
const shorten = @import("shorten.zig");
const ed_zig = @import("editor.zig");
const keys = @import("keys.zig");
const theme = @import("theme.zig");
const Dock = @import("dock.zig").Dock;
const screen = @import("screen.zig");
const clip_zig = @import("clip.zig");
const Row = @import("menu.zig").Row;
const Chat = @import("repl.zig").Chat;
const History = ed_zig.History;
const shutdown = @import("../../sys/shutdown.zig");
const Menu = @import("menu.zig").Menu;
const Waiting = @import("waiting.zig").Waiting;
const panel_zig = @import("panel.zig");
const Panel = panel_zig.Panel;
const cmds = @import("commands.zig");
const leaving = @import("leaving.zig");
const jobs_zig = @import("../../tools/jobs.zig");
const info = @import("remote_info.zig");
const count = @import("stats.zig").count;
const text = @import("text.zig");
const attach = @import("attach.zig");
const outside = @import("outside.zig");
const begin = @import("begin.zig");
const Glide = @import("loading.zig").Glide;
const progress = @import("progress.zig");
const hand_zig = @import("hand.zig");
const far_clip = @import("far_clip.zig");
const at_mouse = @import("at_mouse.zig");
const remote_ctl = @import("remote_ctl.zig");
const remote_srv = @import("remote_srv.zig");

pub fn oneShot(c: *Chat, msg: []const u8) !u8 {
    c.sendSkill(msg) catch |e| {
        if (e == error.ReplyFailed) return 1;
        return e;
    };
    return 0;
}

pub fn interactive(c: *Chat, hist_path: []const u8) !void {
    var installed = false;
    defer if (installed) shutdown.uninstall();
    var hist = History.init(c.gpa, 1000);
    defer hist.deinit();
    if (c.coder) |k| hist.folder = k.project.root;
    hist.open(c.io, hist_path);
    // the box needs cursor movement, not colours
    if (!term.editable(0) or !term.editable(1)) {
        try c.banner();
        return cooked(c, &hist);
    }
    const out = c.disp.out;
    var raw = term.Raw.enter(0, out) catch {
        try c.banner();
        return cooked(c, &hist);
    };
    defer raw.leave();
    // engine diagnostics must not land in the box: stderr to a file, shown above it
    var fp: [600]u8 = undefined;
    if (std.fmt.bufPrintSentinel(&fp, "{s}/chat_diag.log", .{std.fs.path.dirname(hist_path) orelse "."}, 0)) |p| c.diag.start(p) else |_| {}
    defer c.diag.stop(c.gpa);
    // Ctrl+C is a key here; SIGTERM ends the session like Ctrl+D
    installed = if (shutdown.install()) |_| true else |_| false;
    term.watchResize();
    leaving.watch();

    var still: beside.Still = .{ .ar = .init(c.gpa) };
    defer still.ar.deinit();
    var b: Composer = .{ .c = c, .dock = .{ .gpa = c.gpa, .io = c.io, .color = c.disp.color }, .ed = .init(c.gpa, &hist), .menu = .{ .gpa = c.gpa, .io = c.io, .skills = c.skills.menu, .flat = if (c.coder) |k| k.ground != null else false }, .waiting = .{ .gpa = c.gpa } };
    defer b.deinit();
    var ctl: remote_ctl.Ctl = .{ .chat = remote_srv.forComposer(&b) }; // /remote's, for this box's life
    c.ctl = &ctl;
    defer {
        ctl.stopAll(c); // leaving the chat stops it, whatever the setting
        c.ctl = null;
    }
    b.far = term.far();
    b.tty = &raw;
    if (std.fs.path.dirname(hist_path)) |d| if (std.fs.path.join(c.gpa, &.{ d, "commands.json" })) |p| {
        defer c.gpa.free(p);
        b.uses.deinit();
        b.uses = .init(c.gpa, c.io, p, if (c.store) |s| s.pen else null);
        b.menu.uses = &b.uses;
    } else |_| {};
    if (c.store) |s| b.menu.chats = .{ .from = .of(c), .dir = s.dir };
    b.start.on = c.convo.msgs.items.len == 0 and c.returns.len == 0 and c.first.len == 0;
    if (b.start.on) if (c.store) |s| if (c.coder) |k| b.start.ask(c.io, c.gpa, .of(c), s.dir, if (k.ground) |g| &g.stand else null); // (while the terminal answers)
    b.theme = theme.ask(c.gpa, out, &b.early);
    // NO_COLOR: the same chat, with bold and dim and without the colours
    const mono = !c.disp.color;
    if (mono) b.theme = .{ .sync = b.theme.sync, .keys = b.theme.keys, .clip = b.theme.clip, .kind = b.theme.kind };
    b.dock.mono = mono;
    b.dock.color = true;
    c.disp.color = true;
    c.log_color = true;
    defer if (mono) {
        c.disp.color = false;
        c.log_color = false;
    };
    for ([_][*:0]const u8{ "TERM", "TERM_PROGRAM" }) |k| b.slide.each = @min(b.slide.each, Slide.speed(if (@import("../../sys/pc.zig").c.getenv(k)) |x| std.mem.span(x) else ""));
    b.dock.far = b.far;
    b.dock.sync = b.theme.sync;
    b.dock.keys = b.theme.keys;
    b.dock.th = &b.theme;
    @import("cells.zig").grey = b.theme.grey; // (0 with NO_COLOR)
    @import("cells.zig").live = b.theme.warm;
    @import("cells.zig").hot = b.theme.glow;
    if (c.leave.line.len > 0) { // it was typed when the chat was left
        var ar: std.heap.ArenaAllocator = .init(c.gpa);
        defer ar.deinit();
        const line = c.attached.restored(ar.allocator(), c.leave.line, c.eng.vision()) catch c.leave.line;
        for ([_][]const u8{ "\x1b[201~", line, "\x1b[200~" }) |s| b.early.insertSlice(c.gpa, 0, s) catch {};
    }
    if (c.eng == .remote) b.btw = .{ .gpa = c.gpa, .io = c.io, .remote = c.eng.remote.* };
    const own = c.own_screen and @import("builtin").os.tag != .windows;
    if (own) b.dock.scr = .{ .gpa = c.gpa, .th = &b.theme };
    b.dock.start();
    if (c.coder) |k| {
        var fb: [600]u8 = undefined;
        const at = info.short(&fb, k.project.root);
        b.title.in(if (at.len > 1) std.fs.path.basename(at) else at);
    }
    b.title.about(c.conv_title);
    b.dock.raw(title_zig.enter);
    b.title.on = true;
    b.bar.on = b.theme.kind.bar();
    b.hand.on = own and !b.far and b.theme.kind.pointer();
    b.clips = .{ .gpa = c.gpa, .on = b.theme.clip, .events = b.theme.clip };
    c.io.random(&b.clips.secret);
    b.ed.parser.clips = &b.clips;
    b.extra(false);
    // a forced exit gives the terminal back too
    const back = title_zig.leave ++ "\x1b7\x1b[r\x1b8\x1b[99B\r\n";
    const own_back = title_zig.leave ++ screen.leave;
    var more: [96]u8 = undefined;
    var ends: [256]u8 = undefined; // (till `interactive` is over)
    shutdown.term_end = std.fmt.bufPrint(&ends, "{s}{s}{s}", .{ b.extras(&more, false), if (b.theme.keys) screen.keys_off else "", if (own) own_back else back }) catch unreachable;
    const log = c.log;
    c.disp.dock(&b.dock.w, &b.theme);
    c.disp.flows = own;
    c.log = &b.dock.w;
    c.disp.poll = .{ .ctx = &b, .f = Composer.stopped };
    c.disp.panel = .{ .ctx = &b, .f = Composer.ask };
    if (c.coder) |k| k.sudo.lend = @import("sudo_panel.zig").lend(&c.disp);
    c.disp.raw = .{ .ctx = &b, .f = Composer.raw };
    if (own) c.disp.turn = .{ .ctx = &b, .f = Composer.leaf, .hold = Composer.hold };
    c.steer = .{ .ctx = &b, .f = Composer.take };
    c.told = .{ .ctx = &b, .f = Composer.told };
    c.names_skills = true;
    c.still = &still;
    if (own) c.disp.crew.dock = &b.dock;
    defer {
        c.back.unpage();
        c.disp.turn = null;
        b.dock.over = null;
        c.disp.crew.deinit(); // (what they drew stands on this box)
        c.disp.crew.dock = null;
        c.disp.undock(out);
        c.log = log;
        c.disp.poll = null;
        c.disp.panel = null;
        if (c.coder) |k| k.sudo.lend = null;
        c.disp.raw = null;
        c.steer = null;
        c.told = null;
        c.names_skills = false;
        c.still = null;
        b.extra(true);
        b.dock.raw(title_zig.leave);
        b.dock.stop();
        shutdown.term_end = "";
    }
    c.diag.lead = "  ";
    b.dock.hold(true);
    try c.banner();
    if (c.convo.msgs.items.len > 0 or c.returns.len > 0) try @import("replay.zig").all(c);
    try saidBefore(c);
    b.dock.hold(false);
    if (c.asks) try b.waiting.push(.{ .line = .{ .shown = try c.gpa.dupe(u8, "/model zinc") } }); // (it asks before it starts anything)
    for ([_][]const u8{ c.first, c.then }) |s| if (s.len > 0) try b.waiting.push(.{ .line = .{ .shown = try c.gpa.dupe(u8, s) } });
    if (c.own_start == .now) try begin.first(c, .now); // (it asks nothing: the bar is in the first picture)
    b.dock.shared = @import("builtin").os.tag != .windows; // (nothing wakes the thread there)
    const th = try std.Thread.spawn(.{}, Composer.run, .{&b});
    // what is asked of a provider first is which logins are in the project: known before the first message is written
    if (!@import("builtin").is_test and c.eng == .remote) if (c.eng.remote.far()) |x| if (x.root.len > 0) @import("../providers/hold.zig").ahead(c.io, x.root);
    b.ahead();
    jobs_zig.on_end = term.ring; // a command that ends in the background is told at once
    defer if (c.eng == .remote) c.eng.remote.settle(0, null);
    defer th.join();
    defer {
        b.quit.store(true, .release);
        term.ring(); // (its thread waits for a key)
    }
    if (c.own_start == .ask) try begin.first(c, .ask);
    ctl.atStart(c); // chat.remote: on, off, or asked once here (never in -p, a pipe, or a test)
    work: while (blk: {
        b.offer();
        break :blk b.next();
    }) |item| switch (item) {
        .expand => c.disp.expandLast() catch |e| try c.fail("{s}", .{@errorName(e)}),
        .line => |line| {
            defer line.deinit(c.gpa);
            const full = try line.full(c.gpa);
            defer c.gpa.free(full);
            try c.pasted.note(c.gpa, line.pastes);
            try c.disp.sent(line.shown);
            c.disp.keep(.{ .text = full, .as = line.shown, .mine = true, .when = std.Io.Clock.real.now(c.io).toMilliseconds() });
            b.title.heard(line.shown);
            c.broke = false;
            if (!try oneLine(c, full)) break :work;
            if (c.broke) try b.giveBack(false);
            b.title.heard(""); // (a command: what begins next is not about it)
            if (c.convo.msgs.items.len == 0) b.cleared();
            try c.unsaved();
            c.diag.flush(c.gpa, &b.dock.w, c.disp.color);
            b.room();
            b.ahead();
        },
        .wake => b.ahead(),
        .job => try b.job(),
        .audit => try b.audit(),
        .stands => {
            const back_ = try begin.over(c) == .back;
            if (back_) try b.giveBack(true) else b.ahead();
            b.dock.lock();
            if (back_) b.bar.trouble = term.nowMs() - b.last_key > 1000; // (else the user just said so)
            b.reads = c.convo.msgs.items.len == 0;
            b.dock.unlock();
        },
    };
    b.unsent();
    c.leave.linger(b.far);
    if (c.leave.why.load(.acquire) != .moved) begin.leave(); // (else the chat goes on in another terminal, with it)
    c.leave.finish(c);
}

/// What the user types, all the time: its own thread edits the line, shows what goes on
/// and hands finished lines over. `dock.mu` guards all of it but the atomics.
/// How long the rest of a prompt takes, in fives, once enough of it is read to tell; null: soon over.
fn left(ms: i64, read: [2]usize) ?u64 {
    if (ms < 3000 or read[0] == 0 or read[0] >= read[1]) return null;
    const rest = @as(u64, @intCast(ms)) * (read[1] - read[0]) / read[0] / 1000;
    return if (rest < 5) null else (rest + 4) / 5 * 5;
}

test "the time left of a long prompt" {
    const t = std.testing;
    try t.expectEqual(@as(?u64, 65), left(60_000, .{ 2300, 4800 }));
    try t.expectEqual(@as(?u64, null), left(60_000, .{ 4700, 4800 }));
    try t.expectEqual(@as(?u64, null), left(60_000, .{ 0, 4800 }));
    try t.expectEqual(@as(?u64, null), left(1000, .{ 100, 4800 }));
}

pub const Composer = struct {
    c: *Chat,
    dock: Dock,
    ed: ed_zig.Editor,
    theme: theme.Theme = .{},
    early: std.ArrayList(u8) = .empty, // typed before the box stood
    waiting: Waiting,
    btw: ?btw_zig.Btw = null,
    text_b: [320]u8 = undefined, // what goes on, as it shows (steady)
    text_n: usize = 0,
    text_is: u64 = 0,
    next_text: u64 = 0,
    next_at: i64 = 0,
    lit_at: i64 = 0,
    was_busy: bool = false,
    auditing: bool = false, // what /superverify found is tried, or fixed
    tidy: bool = false, // room is made in the conversation while the user reads
    held_at: i64 = 0, // a message waits since then, though nothing goes on
    tidy_at: i64 = 0,
    age: i64 = 0, // of the step that shows, in ms
    shine: theme.Shine = .{},
    cond: std.Io.Condition = .init,
    busy: bool = false,
    asked: bool = false, // ... with a message, no command,
    quiet: i64 = 0, // and since then with nothing that is worth a word
    pace: Pace = .{},
    since: i64 = 0, // when the exchange began
    glide: Glide = .{}, // Zinc's own model on its way (begin.zig)
    reads: bool = false, // it stands, and reads its instructions before the first message
    reads_at: i64 = 0,
    title: title_zig.Title = .{},
    bar: progress.Bar = .{}, // the terminal's own
    hand: hand_zig.Hand = .{},
    row: at_mouse.Row = .{}, // Copy, Info, Open
    clips: far_clip.Clips = .{ .gpa = undefined }, // the terminal's clipboard
    behind: std.ArrayList(keys.Key) = .empty, // typed while a paste is on its way: it comes behind it
    turn_at: i64 = 0, // since when it works; 0: it does not
    eof: bool = false,
    stop: std.atomic.Value(bool) = .init(false),
    quit: std.atomic.Value(bool) = .init(false),
    panel: ?*Panel = null, // a question stands instead of the line
    panel_gen: u64 = 0, // bumped when a panel stands or clears; a remote answer names the one standing
    last_key: i64 = 0,
    came: i64 = 0, // when the window got the keyboard, or lost it
    looks: ?bool = null, // the window has the keyboard (null: this terminal does not say)
    /// before this, keys belong to the line, not to a question
    typing: i64 = 0,
    stood: i64 = 0, // since when the question shows; 0: it does not yet
    asked_for: bool = false, // the user opened it, and typed nothing since
    slip: bool = false, // one key came too early for the question, and nothing is being typed
    again: bool = false, // ... which has been seen already, then
    handed: bool = false, // the last key was for a question, or opened one: nothing is being typed
    quit_by: i64 = 0, // a second Ctrl+C until then quits
    menu: Menu,
    under: under_zig.List = .{}, // the subagents and jobs under the line
    start: start_zig.Start = .{}, // a chat that has not begun: what is over the line
    view: ?Look = null, // the one that shows in the chat's place
    slide: Slide = .{ .each = 3 }, // scrolling on its way,
    slides: enum { text, end, panel, menu } = .text, // and of what: the text (to its end), or the mark in a list
    slid_at: i64 = 0,
    kept: ?ed_zig.Line = null, // a draft that is put away (stash)
    uses: @import("uses.zig").Uses = .{ .ar = .init(std.heap.page_allocator) },
    tty: ?*term.Raw = null,
    drawn: Panel.Drawn = .{}, // the question as it stands
    far: bool = false, // the screen is on another computer
    from: ?screen.Spot = null, // where the mouse button went down
    clicks: usize = 0,
    click_x: usize = 0, // twice is twice on the same spot
    click_y: usize = 0,
    clicked: ?screen.Spot = null, // it opens what stands there at `open_at`, if no second click makes a word of it
    open_at: i64 = 0,
    esc_at: i64 = 0, // at rest, with nothing in the line
    halted_at: i64 = 0, // Esc or Ctrl+C ended the work; pressed on and on, they do nothing more
    click_at: i64 = 0,
    said: [200]u8 = undefined, // under the line until the next key
    said_n: usize = 0,

    const Look = struct {
        key: under_zig.Key,
        pane: *Pane,
        one: ?*crew_zig.One = null, // it has the pane; else it is a job's, made here
        job: ?*jobs_zig.Job = null,
        read: u64 = 0, // bytes of what it printed
        begun: bool = false,
        ended: bool = false,

        /// Down to the lines that are new. (The pane takes the box's lock: not for who holds it.)
        fn follow(l: *Look, io: std.Io) !void {
            const j = l.job orelse return;
            if (l.ended) return;
            const over = j.done.load(.acquire);
            if (!l.begun) try l.pane.command(j.o.command);
            if (!l.begun) l.read = j.printed() -| (256 << 10);
            var buf: [16 << 10]u8 = undefined;
            const skip = !l.begun and l.read > 0; // (it begins in the middle of a line)
            l.begun = true;
            while (true) {
                const got = tasks.part(j, io, &buf, l.read) catch "";
                const n = if (std.mem.lastIndexOfScalar(u8, got, '\n')) |i| i + 1 else if (over or got.len == buf.len) got.len else 0;
                if (n == 0) break;
                l.read += n;
                try l.pane.printed(if (skip) got[(std.mem.indexOfScalar(u8, got[0..n], '\n') orelse 0) + 1 .. n] else got[0..n]);
                if (skip) return; // (the rest at the next look)
            }
            if (!over) return;
            l.ended = true;
            var b: [24]u8 = undefined;
            var s: [48]u8 = undefined;
            try l.pane.disp.finished(try std.fmt.bufPrint(&s, "{s}" ++ text.sep ++ "{s}", .{ tasks.ended(j), info.took(&b, j.ms()) }));
        }
    };

    pub fn deinit(b: *Composer) void {
        if (b.view) |l| if (l.one == null) l.pane.destroy();
        b.start.deinit(b.c.io);
        b.waiting.deinit();
        if (b.btw) |*x| x.deinit();
        b.menu.deinit();
        b.uses.deinit();
        if (b.kept) |l| l.deinit(b.c.gpa);
        b.early.deinit(b.c.gpa);
        if (b.clips.on) b.clips.deinit();
        b.behind.deinit(b.c.gpa);
        if (b.row.ar) |*x| x.deinit();
        b.ed.deinit();
    }

    fn of(ctx: *anyopaque) *Composer {
        return @ptrCast(@alignCast(ctx));
    }

    // ---- for the chat's thread ----

    /// The server reads what stands before the next message, unless that is here already.
    fn ahead(b: *Composer) void {
        if (b.c.eng != .remote) return;
        b.dock.lock();
        const go = !b.waiting.any() and !b.eof;
        b.dock.unlock();
        if (!go) return;
        b.c.eng.remote.keptAs(b.c.conv_id); // (/clear and /history change it between two replies)
        if (b.c.convo.msgs.items.len == 0) b.c.setSystemText(b.c.system_user) catch return; // (as the first message will have it, after /think and /model too)
        b.c.eng.remote.early(&b.c.convo) catch {};
    }

    /// While the user reads: a long conversation is cut down now, not when the next message
    /// needs the room. A message ends it at once.
    fn room(b: *Composer) void {
        if (b.c.leave.now()) return;
        _ = @import("trim.zig").run(b.c, @import("trim.zig").idle) catch false; // read again before the next message (ahead)
        if (!shorten.soon(b.c)) return;
        b.dock.lock();
        b.busy = false;
        b.tidy = !b.waiting.any();
        const go = b.tidy;
        b.tidy_at = term.nowMs();
        b.dock.unlock();
        if (go) term.ring(); // the box may be asleep (nap)
        if (go) shorten.run(b.c, "", .{ .ctx = b, .f = wanted }, false) catch {};
        b.dock.lock();
        b.tidy = false;
        b.dock.unlock();
    }

    /// A command in the background ended while nobody worked: the model hears of it and goes on.
    fn job(b: *Composer) !void {
        const c = b.c;
        const k = c.coder orelse return;
        var ar: std.heap.ArenaAllocator = .init(c.gpa);
        defer ar.deinit();
        if (k.jobs) |s| while (s.stray()) |j| {
            j.said = true;
            try c.note("Job {d} of the chat before is over: {s} ({s})", .{ j.id, j.name, (try @import("coder.zig").ended(ar.allocator(), j))[0] });
        };
        try @import("new_dirs.zig").look(c);
        const t = try k.news(ar.allocator());
        if (t.len == 0) return;
        try c.pasted.note(c.gpa, &.{t}); // a program's words, not the user's
        try c.note("{s}", .{@import("convo.zig").jobLine(t)});
        _ = try oneLine(c, t);
        c.diag.flush(c.gpa, &b.dock.w, c.disp.color);
        b.room();
        b.ahead();
    }

    /// What /superverify found while nobody typed: tried, and what is shown to be so starts a turn.
    fn audit(b: *Composer) !void {
        const c = b.c;
        b.dock.lock();
        const typing = b.ed.line().len > 0;
        b.dock.unlock();
        if (typing) return; // (the box asks again once the line is empty)
        var t: std.ArrayList(u8) = .empty;
        defer t.deinit(c.gpa);
        b.auditing = true;
        defer b.auditing = false;
        c.audit.yields = .{ .ctx = b, .f = taken };
        defer c.audit.yields = null;
        _ = try @import("audit_run.zig").deliver(c, true, &t);
        c.diag.flush(c.gpa, &b.dock.w, c.disp.color);
        if (t.items.len == 0) return b.ahead();
        b.auditing = false;
        c.audit.yields = null;
        try c.note("Found something: fixing it.", .{});
        _ = try oneLine(c, t.items);
        if (b.stop.load(.acquire)) c.audit.held = true; // (stopped: the rest waits for the user)
        c.diag.flush(c.gpa, &b.dock.w, c.disp.color);
        b.room();
        b.ahead();
    }

    fn wanted(ctx: *anyopaque) bool {
        const b = of(ctx);
        b.dock.lock();
        defer b.dock.unlock();
        return b.eof or b.waiting.any();
    }

    /// Nothing goes on and nothing waits: what ended or was found meanwhile is taken up.
    fn owed(b: *Composer) void {
        if (b.busy or b.tidy or b.panel != null or b.waiting.items.items.len > 0) return;
        if (b.jobs()) |s| if (s.news() != null or s.stray() != null) return b.push(.job) catch {};
        if (b.ed.line().len == 0 and b.c.audit.ready(b.c.io)) b.push(.audit) catch {};
    }

    /// The user wants the chat, or is writing to it: what /superverify tries by itself waits.
    fn taken(ctx: *anyopaque) bool {
        const b = of(ctx);
        b.dock.lock();
        defer b.dock.unlock();
        return b.eof or b.waiting.any() or b.ed.line().len > 0;
    }

    /// What may come after a command by now, for the menu.
    fn offer(b: *Composer) void {
        const new = @import("offers.zig").Offers.of(b.c);
        b.dock.lock();
        defer b.dock.unlock();
        b.menu.offer(new);
    }

    /// The next line; null: the user is done.
    fn next(b: *Composer) ?Waiting.What {
        b.dock.lock();
        defer b.dock.unlock();
        b.busy = false;
        if (b.c.refill) |s| { // a message to be changed and sent again
            if (b.ed.line().len > 0 and b.kept == null) b.kept = b.ed.lift() catch null; // (a draft that has just come back)
            if (b.ed.line().len == 0) b.ed.setLine(s) catch {};
            b.c.gpa.free(s);
            b.c.refill = null;
        }
        b.stop.store(shutdown.requested(), .release);
        while (!b.c.leave.now()) {
            if (b.waiting.popBut(begin.holds(b.c))) |x| {
                if (x == .line) b.reads = false;
                if (x == .line) b.c.audit.held = false;
                b.busy = true;
                b.since = term.nowMs();
                b.quiet = b.since;
                b.asked = x == .line and cmds.parse(x.line.shown) == null;
                return x;
            }
            if (b.eof) return null;
            b.cond.waitUncancelable(b.c.io, &b.dock.mu);
        }
        return null;
    }

    /// Ctrl+C or Esc since the exchange began.
    fn stopped(ctx: *anyopaque) bool {
        return of(ctx).stop.load(.acquire);
    }

    /// A message finished while the exchange runs, for its next step.
    fn take(ctx: *anyopaque) ?ed_zig.Line {
        const b = of(ctx);
        b.dock.lock();
        defer b.dock.unlock();
        return b.waiting.take();
    }

    // ---- for another screen ----

    /// What stands in the question panel, for another screen: a copy of its questions (on
    /// `arena`) and the generation they stand under. Null: no panel stands, or it is answered
    /// and clearing. Only the questions are copied: what was typed for one, secret or not,
    /// stays in the panel and is never copied out.
    pub const Standing = struct {
        gen: u64,
        questions: []const panel_zig.Question,
    };

    /// A line from another screen, from any thread. It enters the same queue a typed and sent
    /// line enters, so mid-turn it steers (`take`) and at rest `next` hands it over like one.
    /// Chosen here: a line that, trimmed, starts with "/" or "!" is refused (false, and
    /// nothing is queued), never sent on as plain text. From another screen it must not run
    /// as a command or as a line for the user's shell, and its words are not mangled instead.
    pub fn remotePush(b: *Composer, s: []const u8) !bool {
        const t = std.mem.trimStart(u8, s, " \t\r\n");
        if (t.len == 0 or t[0] == '/' or t[0] == '!') return false;
        const shown = try b.c.gpa.dupe(u8, s);
        errdefer b.c.gpa.free(shown);
        b.dock.lock();
        defer b.dock.unlock();
        try b.push(.{ .line = .{ .shown = shown } });
        return true;
    }

    /// Stop, from any thread: the same effect Esc (and Ctrl+C) have while something goes on
    /// (`halt`). The running step is stopped, and a standing panel is closed. At rest it does
    /// nothing, as Esc does: a draft in the line is the terminal user's, and is not wiped.
    pub fn remoteStop(b: *Composer) void {
        b.dock.lock();
        defer b.dock.unlock();
        if (!b.busy and b.panel == null) return;
        b.halt();
        b.cond.signal(b.c.io); // (a panel waiting in `ask` wakes and closes)
    }

    /// The standing panel's questions and generation, a copy on `arena`; see `Standing`.
    pub fn standing(b: *Composer, arena: std.mem.Allocator) !?Standing {
        b.dock.lock();
        defer b.dock.unlock();
        const p = b.panel orelse return null;
        if (p.state != .open) return null;
        const qs = try arena.alloc(panel_zig.Question, p.qs.len);
        for (p.qs, qs) |q, *copy| {
            copy.* = q;
            copy.head = try arena.dupe(u8, q.head);
            copy.text = try arena.dupe(u8, q.text);
            copy.note = try arena.dupe(u8, q.note);
            copy.also = try arena.dupe(u8, q.also);
            copy.block = try arena.dupe(u8, q.block);
            copy.hot = try arena.dupe([2]u32, q.hot);
            copy.other = try arena.dupe(u8, q.other);
            const cs = try arena.alloc(panel_zig.Choice, q.choices.len);
            for (q.choices, cs) |c, *cc| {
                cc.* = c;
                cc.label = try arena.dupe(u8, c.label);
                cc.note = try arena.dupe(u8, c.note);
            }
            copy.choices = cs;
        }
        return .{ .gen = b.panel_gen, .questions = qs };
    }

    /// Answer the standing panel from another screen, from any thread, as one step under the
    /// same lock the box's thread holds while it feeds keys (`run`): no key of the terminal
    /// interleaves, and the first answer wins. `answers`, one per question and in the panel's
    /// own words: a choice's label (for one that takes many, the labels with ", " between
    /// them, as the panel writes them), or what was typed for the one to type, which for one
    /// that takes many stands after its labels the same way. False: nothing stands, `gen` is
    /// stale, the panel is one only the terminal may answer (sudo_panel.zig), or an answer
    /// is neither. Then nothing is changed: every answer is judged before any is put in.
    pub fn remoteAnswer(b: *Composer, gen: u64, answers: []const []const u8) !bool {
        const Plan = struct {
            picked: u32 = 0,
            cur: usize = 0,
            typed: []const u8 = "",
            other: bool = false,

            fn of(q: panel_zig.Question, s: []const u8) ?@This() {
                const choices = q.choices[0..@min(q.choices.len, panel_zig.max_choices)];
                const other_at = choices.len; // where the one to type stands (panel.zig's count)
                for (choices, 0..) |c, j| if (std.mem.eql(u8, s, c.label)) return .{ .picked = @as(u32, 1) << @intCast(j), .cur = j };
                if (s.len == 0) {
                    if (q.blank and q.other.len > 0) return .{ .cur = other_at, .other = true };
                    return null;
                }
                if (q.many) {
                    var pl: @This() = .{};
                    var rest = s;
                    var sep_after = false; // (the last label was taken, and ", " with it)
                    while (rest.len > 0) {
                        var best: ?usize = null;
                        var best_len: usize = 0;
                        for (choices, 0..) |c, j| if (c.label.len > best_len and std.mem.startsWith(u8, rest, c.label)) {
                            best = j;
                            best_len = c.label.len;
                        };
                        const j = best orelse break;
                        const after = rest[best_len..];
                        if (after.len == 0) {
                            pl.picked |= @as(u32, 1) << @intCast(j);
                            pl.cur = j;
                            rest = "";
                            sep_after = false;
                            break;
                        }
                        if (!std.mem.startsWith(u8, after, ", ")) break;
                        pl.picked |= @as(u32, 1) << @intCast(j);
                        pl.cur = j;
                        rest = after[2..];
                        sep_after = rest.len == 0;
                    }
                    if (sep_after) return null; // ("Tests, " ends in nothing)
                    if (pl.picked != 0 and rest.len == 0) return pl;
                    if (q.other.len == 0) return null;
                    pl.other = true;
                    pl.typed = if (pl.picked != 0) rest else s;
                    pl.cur = other_at;
                    return pl;
                }
                if (q.other.len == 0) return null;
                return .{ .cur = other_at, .other = true, .typed = s };
            }
        };
        b.dock.lock();
        defer b.dock.unlock();
        const p = b.panel orelse return false;
        if (p.state != .open or b.eof or b.stop.load(.acquire) or gen != b.panel_gen or p.local or p.aside != null or p.board != null or p.qs.len == 0 or answers.len != p.qs.len) return false;
        var plans: [panel_zig.max_questions]Plan = undefined; // the first qs.len are judged below
        for (p.qs, answers, 0..) |q, s, i| plans[i] = Plan.of(q, s) orelse return false;
        // room for what was typed, before any of it is put in: should that fail, the panel is as it was
        for (plans[0..p.qs.len], 0..) |pl, i| if (pl.other and pl.typed.len > 0) try p.typed[i].ensureTotalCapacity(p.gpa, pl.typed.len);
        for (plans[0..p.qs.len], 0..) |pl, i| {
            // what the terminal typed for it so far goes: a remote answer replaces it, whole
            std.crypto.secureZero(u8, p.typed[i].allocatedSlice());
            p.typed[i].clearRetainingCapacity();
            p.picked[i] = pl.picked;
            p.cur[i] = pl.cur;
            if (pl.other) {
                p.picked[i] |= @as(u32, 1) << @intCast(@min(p.qs[i].choices.len, panel_zig.max_choices));
                if (pl.typed.len > 0) p.typed[i].appendSliceAssumeCapacity(pl.typed);
            }
        }
        p.state = .done;
        b.cond.signal(b.c.io); // (`ask` wakes, and clears the panel: the generation moves on)
        return true;
    }

    /// Show a question and wait for its end. What was being typed stays in the line.
    fn ask(ctx: *anyopaque, p: *Panel) void {
        const b = of(ctx);
        b.dock.lock();
        defer b.dock.unlock();
        const was = b.title.state;
        if (!p.own) {
            b.title.to(.waiting);
            b.titled();
            if (p.qs.len > 0) b.notice("Zinc has a question", p.qs[0].text);
        }
        defer if (!p.own) {
            b.title.state = was;
            b.titled();
        };
        const working = b.c.awake.pause(); // (while it waits for the user the computer may sleep)
        defer if (working) b.c.awake.hold();
        const now = term.nowMs();
        b.stood = 0;
        b.slip = false;
        b.again = false;
        b.asked_for = p.own and b.handed;
        b.typing = if (b.asked_for) now else if (now - b.last_key < 700) b.last_key + 700 else now + 200;
        b.panel = p;
        b.panel_gen += 1; // (it stands: answers naming an older generation are stale)
        term.ring(); // (it stands there at once)
        defer {
            b.panel = null;
            b.panel_gen += 1; // (it cleared)
            b.quiet = term.nowMs();
            term.ring(); // (the line is back at once)
            if (p.pasting) { // the rest of it comes yet: text for the line, no keys
                b.ed.pasting = true;
                b.ed.paste_at = b.ed.cur;
            }
        }
        while (p.state == .open and !b.eof and !b.stop.load(.acquire)) b.cond.waitUncancelable(b.c.io, &b.dock.mu);
        if (p.state != .open) return;
        p.state = .closed;
        if (b.c.leave.now()) b.c.leave.unanswered.store(true, .release);
    }

    fn raw(ctx: *anyopaque, s: []const u8) void {
        const b = of(ctx);
        b.dock.lock();
        defer b.dock.unlock();
        b.dock.raw(s);
    }

    /// What goes on: for the title of the window, and at the end of a long turn for the desktop.
    fn told(ctx: *anyopaque, s: title_zig.State, answer: []const u8) void {
        const b = of(ctx);
        if (b.c.leave.now()) return; // (nobody sees either)
        b.dock.lock();
        defer b.dock.unlock();
        const now = term.nowMs();
        if (s == .working) {
            if (b.turn_at == 0) b.turn_at = now;
            b.title.to(s);
            return b.titled();
        }
        if (s == .done and b.waiting.any()) return; // the next message is taken at once
        b.asked = false;
        b.quiet = now;
        const long_one = b.turn_at > 0 and now - b.turn_at > notify.min_ms;
        b.turn_at = 0;
        const halted = b.stop.load(.acquire); // (the user did that)
        b.bar.trouble = s == .failed and !halted;
        b.title.to(if (halted) .stopped else s);
        b.titled();
        if (!long_one or halted) return;
        var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
        defer ar.deinit();
        const said = notify.words(ar.allocator(), answer) catch "";
        if (s == .done) b.notice("Zinc is done", if (said.len > 0) said else "It has an answer.") else b.notice("Zinc stopped", "Something went wrong. The chat says what.");
    }

    /// With the dock's lock held.
    fn titled(b: *Composer) void {
        var buf: [420]u8 = undefined;
        if (b.title.news(&buf)) |s| b.dock.raw(s);
        b.barred(term.nowMs());
    }

    /// The terminal's own bar, with the dock's lock held.
    fn barred(b: *Composer, now: i64) void {
        const g = &b.glide;
        const look: progress.Look = if (b.title.state == .waiting) .waits else if (g.on) (if (g.of > 0 and g.stage.len == 0) .{ .share = @intFromFloat(std.math.clamp(100 * g.at / g.of, 0, 100)) } else .moves) else if (b.title.state == .working) .moves else if (b.bar.trouble) .failed else .none;
        var buf: [32]u8 = undefined;
        if (b.bar.news(&buf, look, now)) |s| b.dock.raw(s);
    }

    /// What only some terminals do, on or off.
    fn extras(b: *const Composer, buf: *[96]u8, on: bool) []const u8 {
        return std.fmt.bufPrint(buf, "{s}{s}{s}", .{
            if (b.bar.on and !on) progress.leave else "",
            if (!b.hand.on) "" else if (on) hand_zig.on else hand_zig.off,
            if (!b.clips.on) "" else if (on and b.clips.events) far_clip.events_on else far_clip.events_off,
        }) catch unreachable;
    }

    /// Another program has the terminal (`to`), or we have it again. With the dock's lock held.
    fn extra(b: *Composer, to: bool) void {
        var buf: [96]u8 = undefined;
        b.dock.raw(b.extras(&buf, !to));
        b.hand.is = false;
        b.bar.lost();
        if (to) return;
        b.title.lost();
        b.titled();
    }

    /// /clear: nothing goes on, and it is about nothing yet.
    fn cleared(b: *Composer) void {
        b.dock.lock();
        defer b.dock.unlock();
        b.title.over();
        b.titled();
    }

    /// A word on the desktop, when nobody seems to be looking. With the dock's lock held.
    fn notice(b: *Composer, head: []const u8, body: []const u8) void {
        if (!b.c.notify or !(if (b.looks) |l| !l else term.nowMs() - b.last_key > 20_000)) return;
        var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
        defer ar.deinit();
        const a = ar.allocator();
        const title = std.fmt.allocPrint(a, "{s}{s}{s}", .{ head, if (b.title.what().len > 0) ": " else "", b.title.what() }) catch return;
        const seq = blk: {
            b.dock.unlock();
            defer b.dock.lock();
            break :blk notify.say(b.c.io, a, title, body);
        };
        if (seq) |s| b.dock.raw(s);
    }

    // ---- the box's own thread ----

    fn run(b: *Composer) void {
        var buf: [4096]u8 = undefined;
        var sb: info.Bar = .{};
        var fresh = true; // nothing is drawn yet: no waiting for a key
        defer {
            b.dock.lock();
            b.dock.shared = false;
            b.dock.unlock();
        }
        var fed: i64 = 0; // the last byte
        var shown: i64 = 0; // the last picture
        var still: Still = .{};
        while (!b.quit.load(.acquire)) {
            var eof = false;
            b.dock.lock();
            const beat = b.rhythm();
            const due = b.dock.due() orelse long;
            const idle = still.wait(b.atRest(), b.nap(), beat);
            const soon: i32 = if (b.clicked != null) @intCast(std.math.clamp(b.open_at - term.nowMs(), 0, 250)) else long;
            b.dock.unlock();
            const wait: i32 = if (fresh) 0 else @min(due, soon, b.slideIn(), if (b.patience()) |ms| @min(@as(i32, @intCast(std.math.clamp(fed + ms - term.nowMs(), 0, ms))), if (b.pasting()) idle else due) else idle);
            var n: usize = 0;
            if (b.early.items.len > 0) {
                n = @min(buf.len, b.early.items.len);
                @memcpy(buf[0..n], b.early.items[0..n]);
                b.early.replaceRangeAssumeCapacity(0, n, &.{});
            } else n = term.readSome(0, &buf, wait, &eof);
            fresh = false;
            const more = n == buf.len and term.moreInput(0); // a paste still arriving: drawn at its end
            const shows = b.pane();
            if (b.view) |*l| l.follow(b.c.io) catch {};
            sb.fill(b.c, if (shows) |p| &p.disp else &b.c.disp, b.dock.cols);
            b.dock.lock();
            defer b.dock.unlock();
            b.swept();
            const quiet = term.nowMs() - fed;
            if (n > 0) fed = term.nowMs();
            var typed = !eof and b.heard(buf[0..n], quiet);
            if (b.clicked) |at| if (term.nowMs() >= b.open_at) {
                b.openAt(at) catch {};
                typed = true; // (it shows, and has something to say)
            };
            if (b.slid()) typed = true;
            if (b.clips.late(term.nowMs())) |why| {
                b.clipped(.{ .no = why }) catch {};
                typed = true;
            }
            if (b.hand.to) |m| {
                b.hand.to = null;
                if (at_mouse.hover(b, m.y, m.x)) typed = true;
                if (b.hand.news(b.takes(m.y, m.x))) |s| b.dock.raw(s);
            }
            const end = leaving.seen(eof);
            if (end != .stay and !b.c.leave.now()) b.leave(end);
            if (end == .lost) return; // (nobody sees it, and nothing can be typed)
            if (eof) {
                b.eof = true;
                b.stop.store(true, .release);
                b.cond.signal(b.c.io);
                return;
            }
            if (term.continued()) b.resumed();
            if (b.panel) |p| if (p.aside) |x| if (p.state == .open) {
                b.lent(x);
                p.state = .done;
                b.cond.signal(b.c.io);
                fresh = true;
                continue;
            };
            const resized = b.dock.resize();
            const filled = b.menu.fill() or b.start.take(b.c.io);
            if (b.panel) |p| if (p.gone) |g| if (g.load(.acquire) and p.state == .open) {
                p.state = .closed;
                b.cond.signal(b.c.io);
            };
            b.owed();
            if (resized or b.asking() or b.pane() != shows) at_mouse.shut(b) else at_mouse.covered(b);
            if (b.pane() != shows) { // what goes on is another's now
                fresh = true;
                b.dock.marked();
                continue;
            }
            // nothing goes on and nothing changed: the same picture is not even put together again
            const now = term.nowMs();
            const on_way = begin.now.load(.acquire);
            b.glide.go(now, if (on_way) |g| (if (g.state.load(.acquire) == .loads) &g.load else null) else null);
            if (on_way) |g| if (!g.told and g.state.load(.acquire) != .loads) {
                g.told = true;
                b.push(.stands) catch {};
            };
            b.barred(now);
            const rest = b.atRest() and (if (b.jobs()) |s| s.running() == 0 else true);
            const says = sb.hash();
            if (still.holds(rest, says, (n > 0 and !b.hand.only) or typed or resized or filled or b.dock.due() != null)) continue;
            // (new words wait for the next picture; far away the wheel does too, and the figures alone are no reason for one)
            const later = if (b.far) b.dock.due() != 0 and now - shown < beat else (b.dock.soon() or b.hand.only) and now - shown < beat;
            if (more or (b.pasting() and now - shown < 500) or (!typed and !resized and !filled and later)) continue;
            b.draw(&sb);
            shown = now;
            still.drawn(rest, says);
        }
    }

    /// What came from the terminal, `quiet` ms after the byte before it. True: more than the wheel
    /// turned.
    fn heard(b: *Composer, s: []const u8, quiet: i64) bool {
        var typed = false;
        // The mark that ends a paste can be lost, or come in two parts. A pause in a paste is no
        // Escape key; after a long one the paste is over, and with a key of the user's too.
        const over = b.pasting() and if (s.len == 0) quiet >= b.patience().? else b.ed.parser.alone(s, quiet >= @as(i64, if (b.far) 1000 else 300));
        if (over) {
            _ = b.ed.parser.timeout();
            b.key(.paste_end) catch {};
            typed = true;
        } else if (s.len == 0 and !b.pasting() and quiet >= b.patience() orelse return false) if (b.ed.parser.timeout()) |k| {
            typed = true; // (Escape: it is one once no more bytes came)
            b.key(k) catch {};
        };
        b.hand.only = s.len > 0;
        for (s) |x| if (b.ed.parser.feed(x)) |k| {
            if (k == .mouse and k.mouse.what == .move) {
                b.hand.to = k.mouse;
                continue;
            }
            b.hand.only = false;
            typed = typed or (k != .mouse and k != .clip);
            b.key(k) catch {};
        };
        return typed;
    }

    /// A question, or a list that the user opened, stands instead of the line.
    pub fn asking(b: *const Composer) bool {
        return b.panel != null and b.stood > 0;
    }

    /// A question that has just come up is not read yet: what would answer it was on its way to
    /// the line. The Enter after a message that was read over once more must not allow a command.
    fn tooEarly(b: *const Composer, k: keys.Key, now: i64) bool {
        if (b.asked_for or !(k == .enter or k == .char or k == .paste_begin)) return false;
        return b.stood == 0 or now < b.stood + @as(i64, if (b.ed.line().len > 0) 1200 else if (b.again) 300 else 600);
    }

    /// The question shows from now on.
    fn stand(b: *Composer, now: i64) void {
        if (b.stood > 0) return;
        b.stood = now + @as(i64, if (b.far) 200 else 0); // (until it is there, over ssh)
        const s = b.ed.line();
        if (b.slip and s.len > 0 and text.next(s, 0) == s.len) b.ed.reset(); // that letter was no message
        b.slip = false;
    }

    /// How long after the last byte, in ms, something begun is taken for all there is: a paste, or
    /// a sequence (it can come in two packets; after this it was the Escape key).
    fn patience(b: *const Composer) ?i64 {
        if (b.pasting()) return if (b.far) 10_000 else 3_000;
        const p = &b.ed.parser;
        // (nobody types a packet: a line that stands still for a moment makes no Escape key of its parts)
        const awaits = b.clips.state != .idle;
        if (p.packet() != null or p.state == .st or (awaits and p.pending() and (p.state == .osc or b.clips.begun))) return 15_000;
        if (awaits and p.state == .esc) return 1_000; // (the answer can begin like this; only here an Escape key waits for it)
        if (p.state == .osc and p.said_n > 2) return 2_000; // (a paste that the terminal announces by itself)
        return if (!b.ed.parser.pending()) null else if (b.far) 100 else 40;
    }

    fn pasting(b: *const Composer) bool {
        return b.ed.pasting or if (b.panel) |p| p.pasting else false;
    }

    /// While nothing goes on: when to look again without a key. A command in the background is
    /// looked after; else only the branch can change (`git switch` in another terminal), and a
    /// key, a click or coming back to the window shows it at once.
    fn nap(b: *const Composer) i32 {
        if (@import("builtin").os.tag == .windows) return 500; // (no signal there when the window changes its size)
        if (b.jobs()) |s| if (s.running() > 0 or s.news() != null) return 500;
        if (b.clips.state != .idle) return 500;
        var pb: [48]u8 = undefined;
        if (b.c.audit.progress(b.c.io, &pb) != null) return 500;
        return long;
    }

    const long = 10_000; // ms

    /// Something goes on that is worth a word. Most commands are over before one could read it.
    fn works(b: *const Composer, now: i64) bool {
        return b.busy and (b.asked or b.turn_at != 0 or now - b.quiet > 300);
    }

    /// ms between two pictures while nothing is typed and no words come. The light over the live line
    /// and the bar need more of them than the figures.
    fn rhythm(b: *const Composer) i32 {
        const lit = b.busy and b.panel == null and b.theme.full and b.theme.bg != null and !b.dock.mono;
        return if (b.far) 125 else if (lit) 33 else if (b.glide.on) 40 else 80;
    }

    /// Nothing goes on that shows.
    fn atRest(b: *const Composer) bool {
        var pb: [48]u8 = undefined;
        if (b.c.audit.progress(b.c.io, &pb) != null) return false;
        return !b.busy and !b.tidy and !b.glide.on and !b.reads and begin.now.load(.acquire) == null and (b.view == null or b.view.?.job == null or b.view.?.ended) and b.menu.lister.on == null and b.menu.chats.on == null and (b.btw == null or b.btw.?.state != .asking) and !b.waiting.any() and b.panel == null and term.nowMs() > b.quit_by + 100;
    }

    /// The running step is the last one here (leaving.zig).
    fn leave(b: *Composer, why: leaving.Why) void {
        b.c.leave.set(why);
        b.eof = true;
        b.cond.signal(b.c.io);
    }

    /// What was typed and not sent is there again when the chat goes on.
    fn unsent(b: *Composer) void {
        b.dock.lock();
        defer b.dock.unlock();
        var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
        defer ar.deinit();
        const a = ar.allocator();
        var all: std.ArrayList([]const u8) = .empty;
        _ = b.waiting.keep(&b.ed) catch false; // (one that is being changed: once, as it is now, and the draft it stands over)
        for (b.waiting.items.items) |x| if (x.what == .line) all.append(a, x.what.line.full(a) catch continue) catch return;
        if (b.kept) |l| all.append(a, l.full(a) catch "") catch return;
        const s = b.ed.full(a) catch "";
        if (s.len > 0) all.append(a, s) catch return;
        const l = &b.c.leave;
        const stem = if (b.c.store != null and b.c.conv_id != null) std.fs.path.join(a, &.{ b.c.store.?.dir, b.c.conv_id.? }) catch return else "";
        l.typed(b.c, all.items, stem) catch {};
    }

    /// In how many ms scrolling goes on. (Far away fewer pictures, not a longer way.)
    fn slideIn(b: *const Composer) i32 {
        if (b.slide.left == 0) return long;
        return @intCast(std.math.clamp(b.slid_at + @as(i64, if (b.far) 33 else 8) - term.nowMs(), 0, 33));
    }

    /// The rows of it that are due. False: nothing moved.
    fn slid(b: *Composer) bool {
        if (b.slide.left == 0 or b.slideIn() > 0) return false;
        const now = term.nowMs();
        const by = b.slide.step(now);
        b.slid_at = now; // (also when it is not a whole row yet: looked at again with the next picture)
        if (by == 0) return false;
        switch (b.slides) {
            .text, .end => {
                const x = b.dock.front() orelse return false;
                const top, const base = .{ x.top, x.base };
                b.dock.scroll(by);
                if (b.slides == .end and b.slide.left == 0) b.dock.scroll(std.math.maxInt(i32)); // (more may have come)
                if (std.meta.eql(top, x.top) and base == x.base) b.slide.stop(); // there is no more of it
            },
            .panel => if (b.panel) |p| for (0..@abs(by)) |_| p.turn(std.math.sign(by)) else b.slide.stop(),
            .menu => if (b.menu.open()) b.menu.turn(by) else b.slide.stop(),
        }
        return true;
    }

    /// One report of the wheel or the trackpad over a list: a row.
    fn slideBy(b: *Composer, of_: @FieldType(Composer, "slides"), by: isize) void {
        if (b.slides != of_) b.slide.stop();
        b.slides = of_;
        b.slide.push(by, term.nowMs());
    }

    /// So many rows, for a key; `end`: to the newest ones. A long way begins near its end.
    fn slideTo(b: *Composer, by: isize, end: bool) void {
        const page = b.dock.page();
        const near = std.math.clamp(by, -page, page);
        if (by != near) b.dock.scroll(by - near);
        b.slides = if (end) .end else .text;
        b.slide.go(near, term.nowMs());
    }

    /// What the button says while the text is scrolled up, and how one takes it.
    fn wayBack(b: *Composer, comptime how: []const u8) []const u8 {
        if (b.dock.below() == 0) return "";
        return if (b.dock.front().?.more) "New text below" ++ text.sep ++ how else "Jump to the end" ++ text.sep ++ how;
    }

    fn slideToEnd(b: *Composer) void {
        b.slideTo(@intCast(b.dock.below()), true);
    }

    pub fn key(b: *Composer, k: keys.Key) !void {
        if (k == .tone) return b.turned(k.tone);
        if (k == .clip) {
            b.clips.sees = b.c.eng.vision();
            return b.clipped(b.clips.take(term.nowMs()));
        }
        // the terminal went from dark to light, or did so unseen while another window was in front
        if ((k == .scheme or k == .focus_in) and b.theme.bg != null) b.dock.raw("\x1b]11;?\x1b\\");
        if (k == .scheme) return;
        if (k == .focus_in or k == .focus_out) {
            b.looks = k == .focus_in;
            b.came = term.nowMs();
            return;
        }
        // a paste of the terminal's own comes packet by packet: what is typed meanwhile waits for it, Enter above all
        if (b.clips.pasted and b.clips.state != .idle) switch (k) {
            .mouse => {},
            .escape, .interrupt => try b.catchUp(false),
            else => return b.behind.append(b.c.gpa, k),
        };
        if (k != .mouse) b.bar.trouble = false; // (the user is there)
        if (k != .mouse and try at_mouse.key(b, k)) return;
        if (b.pasting()) switch (k) { // what is pasted is text, whatever bytes are in it
            .char, .enter, .newline, .newline_ctrl, .tab, .paste_end, .mouse => {},
            else => return,
        };
        const looks_on = b.pane() != null;
        if (k != .mouse) b.slide.stop();
        switch (k) {
            .mouse => |m| return b.mouse(m),
            .page_up => return b.slideTo(-b.dock.page(), false),
            .page_down => return b.slideTo(b.dock.page(), false),
            else => if (looks_on) {
                if (try b.viewKey(k)) return;
            } else if (b.dock.below() > 0 and !b.asking()) { // (a question's keys are its own)
                if (k == .escape or k == .end) return b.slideToEnd();
                b.dock.scroll(std.math.maxInt(i32)); // back to the newest, where the line is
            },
        }
        const now = term.nowMs();
        if (b.under.on != null and !b.asking()) {
            b.said_n = 0;
            if (try b.listKey(k)) {
                b.last_key = now;
                b.handed = true; // (nothing is being typed)
                return;
            }
        }
        if (b.start.at != null and !b.asking()) {
            b.said_n = 0;
            if (try b.startKey(k)) {
                b.last_key = now;
                b.handed = true;
                return;
            }
        } else if (k == .tab and b.ed.line().len == 0 and !b.ed.pasting and !b.ed.searching and !b.asking() and !b.menu.open() and b.start.enter()) {
            b.last_key = now;
            b.handed = true;
            return;
        }
        // the server may have put its memory to other use meanwhile: it is back by the end of the line
        if (!b.busy and b.last_key != 0 and now - b.last_key > 60_000) try b.push(.wake);
        defer b.last_key = now;
        if (!b.busy and (k == .char or k == .paste_begin)) if (b.c.eng == .remote) if (b.c.eng.remote.far()) |x| x.stir();
        b.said_n = 0;
        b.handed = false;
        if (b.panel) |p| if (p.state == .open) { // (answered: what comes now is for the line)
            // in the middle of a word: it is for the line, and the question waits for a pause
            if ((now < b.typing or b.ed.pasting or b.tooEarly(k, now)) and k != .interrupt and k != .escape) {
                // a key alone is an answer that was too quick: it is said, and the question is soon back
                b.slip = b.ed.line().len == 0 and (k == .char or k == .enter) and !b.ed.pasting;
                b.again = b.slip;
                b.typing = now + @as(i64, if (b.slip) 400 else 700);
                b.stood = 0;
                if (k == .enter and !b.ed.pasting) return;
            } else {
                b.handed = true;
                try p.key(k);
                if (k == .interrupt) b.stop.store(true, .release);
                if (p.state != .open) b.cond.signal(b.c.io);
                return;
            }
        };
        if (k == .escape and b.menu.waits()) { // it closes the list, also before that has its files
            b.menu.shut = true;
            return;
        }
        if (b.menu.open() and b.menu.kind != .hint and !b.ed.pasting and !b.ed.searching) switch (k) {
            .up => return b.menu.move(-1),
            .down => return b.menu.move(1),
            .escape => {
                if (b.menu.kind == .keys) b.ed.reset() else b.menu.shut = true;
                return b.menu.follow(b.ed.line(), b.ed.cur);
            },
            .tab, .right => if (k == .tab or b.ghost().len > 0) {
                try b.menu.tab(&b.ed);
                try b.pictures(null);
                return b.menu.follow(b.ed.line(), b.ed.cur);
            },
            .enter => if (b.menu.kind == .keys) {
                b.ed.reset(); // ("?" is a question to the box, no message)
                return b.menu.follow(b.ed.line(), b.ed.cur);
            } else if (b.menu.marked()) {
                const run_ = try b.menu.take(&b.ed);
                if (!run_) try b.pictures(null);
                b.menu.follow(b.ed.line(), b.ed.cur);
                if (!run_) return;
            },
            else => {},
        };
        defer if (!b.ed.pasting and !b.ed.searching) {
            // (a command that Up brought back opens no list: the next Up goes on through what was sent)
            if (b.ed.recalled()) b.menu.follow("", 0) else b.menu.follow(b.ed.line(), b.ed.cur);
        };
        switch (k) {
            .interrupt => if (b.busy) b.halt() else if (b.spammed(now)) return else if (b.takeBack()) return else {
                if (b.ed.line().len == 0 and !b.ed.searching) {
                    if (now < b.quit_by) {
                        b.eof = true;
                        return b.cond.signal(b.c.io);
                    }
                    b.quit_by = now + 2000;
                }
                if (b.ed.searching) _ = try b.ed.apply(k) else try b.wipe();
            },
            .up, .down => {
                const free = !b.ed.searching and !b.ed.pasting and b.ed.hist_pos == null and try b.ed.atEdge(k == .up);
                if (free and try if (k == .up) b.waiting.up(&b.ed) else b.waiting.down(&b.ed)) return b.cond.signal(b.c.io);
                if (free and k == .down and try b.enterList()) return;
                _ = try b.ed.apply(k);
            },
            .escape => if (b.ed.searching) {
                _ = try b.ed.apply(k);
            } else if (b.btw != null and b.btw.?.state != .none) b.btw.?.close() else if (b.waiting.undo(&b.ed)) b.cond.signal(b.c.io) else if (!b.busy and b.takeBack()) {} else if (b.busy) b.halt() else if (b.spammed(now)) return else if (b.ed.line().len > 0) try b.wipe() else if (now - b.esc_at < 800) {
                b.esc_at = 0;
                try b.push(.{ .line = .{ .shown = try b.c.gpa.dupe(u8, "/rewind") } });
                b.handed = true;
            } else {
                b.esc_at = now;
                b.say("esc again: back to an earlier message");
            },
            .eof => if (b.ed.line().len == 0) { // Ctrl+D
                if (b.busy) { // it ends now, not after the step: what is done is saved, and -c goes on with it
                    b.leave(.closed);
                    return b.halt();
                }
                b.eof = true;
                b.cond.signal(b.c.io);
            } else {
                _ = try b.ed.apply(k);
            },
            .clear_screen => b.dock.clear(),
            .edit => if (!b.ed.searching) try b.edit(),
            .stash => if (!b.ed.searching) try b.stash(),
            .find => if (b.ed.searching or b.ed.cur < b.ed.line().len) {
                _ = try b.ed.apply(k);
            } else try b.find(),
            .background => if (b.jobs()) |s| {
                if (s.waits.load(.acquire)) s.key.store(true, .release) else _ = try b.ed.apply(.left);
            } else {
                _ = try b.ed.apply(.left);
            },
            .back_tab => if (b.c.coder) |x| {
                b.say(x.nextMode());
            },
            .expand_last => if (b.dock.scr != null) try b.openNear() else {
                try b.push(.expand);
                b.handed = true;
            },
            .think_view => b.c.disp.show_thinking = !b.c.disp.show_thinking,
            .paste => if (!b.ed.searching) try b.clip(),
            .look => try at_mouse.byKey(b),
            .backspace => {
                const n = if (b.ed.searching) null else b.c.attached.wordBefore(b.ed.line()[0..b.ed.cur]);
                if (n) |len| try b.ed.put(b.ed.cur - len, "") else _ = try b.ed.apply(k);
            },
            .paste_end => {
                if (b.ed.pasting and !b.ed.searching) try b.pictures(b.ed.paste_at); // before a long one is folded
                _ = try b.ed.apply(k);
            },
            else => switch (try b.ed.apply(k)) {
                .submit => if (try b.submit()) b.unstash(),
                else => if (k == .char and k.char.b[0] == ' ' and !b.ed.pasting and !b.ed.searching) try b.pictures(null),
            },
        }
    }

    /// The subagents and jobs, those at work first. `old`: also those of this chat that are over.
    fn listed(b: *Composer, a: std.mem.Allocator, old: bool) ![]under_zig.Item {
        var all: std.ArrayList(under_zig.Item) = .empty;
        const crew = &b.c.disp.crew;
        try crew.list(a, &all, false);
        if (b.jobs()) |s| try tasks.list(s, a, &all, null);
        if (old) try crew.list(a, &all, true);
        if (old) if (b.jobs()) |s| try tasks.list(s, a, &all, crew.jobs);
        return all.items;
    }

    /// The text of a subagent or job that shows in the chat's place. (A question of the chat's needs
    /// what stands over it: until it is answered the chat shows.)
    pub fn pane(b: *const Composer) ?*Pane {
        return if (b.asking()) null else if (b.view) |l| l.pane else null;
    }

    fn openView(b: *Composer, key_: under_zig.Key) !void {
        if (b.dock.scr == null) return b.say("to look inside, set Stays after leaving to Nothing in /config");
        var l: Look = undefined;
        if (key_.job) {
            const j = (b.jobs() orelse return).get(key_.id) orelse return;
            l = .{ .key = key_, .job = j, .pane = try Pane.create(b.c.gpa, &b.dock, &b.c.disp) };
        } else {
            const x = b.c.disp.crew.get(key_.id) orelse return;
            l = .{ .key = key_, .one = x, .pane = x.pane orelse return };
        }
        b.closeView();
        b.view = l;
        b.dock.turnTo(&l.pane.sheet);
    }

    /// The chat again.
    fn closeView(b: *Composer) void {
        const l = b.view orelse return;
        at_mouse.shut(b); // (it can stand on the text that goes now)
        b.view = null;
        b.dock.turnTo(null);
        b.from = null; // (a mark that was begun in the other text)
        b.clicked = null;
        b.text_n = 0;
        if (l.one == null) l.pane.destroy();
    }

    /// The subagents of a chat that is over go once nobody looks at them.
    fn swept(b: *Composer) void {
        const crew = &b.c.disp.crew;
        if (b.view) |l| if (l.one) |x| if (crew.left(x)) b.closeView();
        crew.sweep();
    }

    /// A key while a subagent or a job shows. False: it is for the chat, which shows again.
    fn viewKey(b: *Composer, k: keys.Key) !bool {
        const d = &b.dock;
        b.last_key = term.nowMs();
        b.said_n = 0;
        b.handed = true; // (nothing is being typed)
        switch (k) {
            .escape => b.closeView(), // back to its row in the list
            .left, .right => {
                var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
                defer ar.deinit();
                const all = try b.listed(ar.allocator(), true);
                const i = for (all, 0..) |x, n| {
                    if (std.meta.eql(x.key, b.view.?.key)) break n;
                } else return true;
                const to = if (k == .right) (i + 1) % all.len else (i + all.len - 1) % all.len;
                if (to == i) return true;
                b.under.go(all, to);
                try b.openView(all[to].key);
            },
            .up => b.slideTo(-3, false),
            .down => b.slideTo(3, false),
            .home => b.slideTo(-@as(isize, @intCast(d.scrTotal())), false),
            .end => b.slideToEnd(),
            .expand_last => try b.openNear(),
            .clear_screen => d.clear(),
            .interrupt => if (b.busy) b.halt() else b.closeView(),
            .paste_begin => { // all of it is for the line
                b.closeView();
                b.under.on = null;
                return false;
            },
            else => {},
        }
        return true;
    }

    /// The last step in sight opens where it stands.
    fn openNear(b: *Composer) !void {
        const id = b.dock.front().?.stepNear(b.dock.rows - b.dock.h);
        if (id > 0) try b.unfold(id) else b.say("nothing has run yet");
    }

    /// Down from the last row of the line. False: there is no list.
    fn enterList(b: *Composer) !bool {
        var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
        defer ar.deinit();
        var all = try b.listed(ar.allocator(), b.under.all);
        if (all.len == 0) { // (nothing goes on: those that are over)
            b.under.all = true;
            all = try b.listed(ar.allocator(), true);
        }
        if (all.len == 0) return false;
        b.under.go(all, 0);
        b.handed = true;
        return true;
    }

    /// /subagents: all of this chat, also while they work.
    fn allOfThem(b: *Composer) !void {
        b.under.all = true;
        if (!try b.enterList()) b.say("no subagents or jobs in this chat yet");
    }

    /// A key while the user is in the list. False: it is for the line, and the list is left.
    fn listKey(b: *Composer, k: keys.Key) !bool {
        switch (k) {
            .up, .down => {
                var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
                defer ar.deinit();
                var all = try b.listed(ar.allocator(), b.under.all);
                if (k == .down and !b.under.all and b.under.at + 1 >= all.len) { // on from the last one: those that are over
                    b.under.all = true;
                    all = try b.listed(ar.allocator(), true);
                }
                if (!b.under.move(all, k == .up)) b.under.on = null;
                return true;
            },
            .escape => {
                b.under.on = null;
                return true;
            },
            .enter => {
                try b.openView(b.under.on.?);
                return true;
            },
            .clear_screen => {
                b.dock.clear();
                return true;
            },
            else => {
                b.under.on = null;
                return false;
            },
        }
    }

    /// A key while the user is in the start's list. False: it is for the line.
    fn startKey(b: *Composer, k: keys.Key) !bool {
        switch (k) {
            .up, .down => b.start.move(k == .up),
            .tab, .escape => b.start.at = null,
            .enter => try b.goOn(b.start.at.?),
            .mouse, .clear_screen => return false,
            else => {
                b.start.at = null;
                return false;
            },
        }
        return true;
    }

    /// The chat in that row goes on: here, or where it is from.
    fn goOn(b: *Composer, i: usize) !void {
        const r = &b.start.rows[i];
        const gpa = b.c.gpa;
        if (r.folder.len > 0 and b.c.eng == .remote) if (start_zig.Then.of(r)) |t| {
            if (b.ed.line().len > 0) return b.say("first send or empty the line");
            start_zig.then = t;
            b.eof = true;
            return b.cond.signal(b.c.io);
        };
        if (r.id.len == 0) return b.say("start zinc in that folder");
        try b.push(.{ .line = .{ .shown = try std.mem.concat(gpa, u8, &.{ "/resume ", if (r.folder.len > 0) r.id else r.put }) } });
    }

    /// Enter: the line goes to the chat. False: it held nothing, or was a message that waits already.
    fn submit(b: *Composer) !bool {
        const gpa = b.c.gpa;
        b.ed.cur = b.ed.line().len;
        if (cmds.parse(b.ed.line()) == null and cmds.own(b.ed.line()) == null) try b.pictures(null);
        const all = try b.ed.full(gpa);
        defer gpa.free(all);
        const t = std.mem.trim(u8, all, " \t\r\n");
        if (t.len > 0) {
            var ar: std.heap.ArenaAllocator = .init(gpa);
            defer ar.deinit();
            try b.ed.hist.add(try b.c.attached.spelled(ar.allocator(), t));
        }
        if (try b.waiting.keep(&b.ed)) {
            b.cond.signal(b.c.io);
            return false;
        }
        b.menu.ran(t);
        if (btw_zig.of(t)) |q| if (b.btw) |*x| {
            b.ed.reset();
            b.c.account_mu.lockUncancelable(b.c.io);
            defer b.c.account_mu.unlock(b.c.io);
            x.close(); // (its thread reads the remote)
            if (b.c.eng == .remote) x.remote.port, x.remote.key = .{ b.c.eng.remote.port, b.c.eng.remote.key }; // (/model can have started it)
            x.remote.keptAs(b.c.conv_id);
            try x.ask(q, b.c.account);
            return true;
        };
        if (t.len == 0) {
            b.ed.reset();
            return false;
        }
        if (b.btw) |*x| if (x.made) x.close(); // (it was read)
        if (try b.atOnce(t)) return true;
        const l = try b.ed.lift();
        errdefer l.deinit(gpa);
        b.dock.still();
        try b.push(.{ .line = l });
        b.handed = true;
        return true;
    }

    /// Ctrl+S: what is typed is put away with its pastes and pictures, until the next message is sent or
    /// the key is pressed with nothing typed. Over a line it changes the two, so that none is lost.
    fn stash(b: *Composer) !void {
        if (b.waiting.open != null) return b.say("first enter or esc: this message waits already");
        const old = b.kept;
        b.kept = if (b.ed.line().len > 0) try b.ed.lift() else null;
        if (old) |l| b.ed.lay(l);
    }

    /// Something was sent: what was put away is in the line again.
    fn unstash(b: *Composer) void {
        if (b.ed.line().len > 0) return;
        b.ed.lay(b.kept orelse return);
        b.kept = null;
    }

    /// While Zinc works: what a command has to tell shows now, over the line, and /exit ends the
    /// chat after this step (Ctrl+D at once). The other commands wait.
    fn atOnce(b: *Composer, t: []const u8) !bool {
        if (cmds.parse(t)) |x| if (x == .subagents) {
            b.ed.reset();
            try b.allOfThem();
            return true;
        };
        const cmd = (if (b.busy) cmds.parse(t) else null) orelse return false;
        if (cmd == .exit) {
            b.ed.reset();
            b.leave(.closed);
            return true;
        }
        const x = if (b.btw) |*x| x else return false;
        const s = b.c.still orelse return false;
        if (!beside.tells(cmd) or !s.there.load(.acquire) or b.c.isMessage(t)) return false;
        b.ed.reset();
        try x.tell(t, s, .{ .width = b.dock.cols -| 2, .color = b.dock.color, .th = &b.theme });
        return true;
    }

    /// A message that waits for the model is in the line again, and what stood there is put away.
    fn takeBack(b: *Composer) bool {
        if (!begin.holds(b.c) or b.waiting.open != null) return false;
        var mb: [Waiting.shown][]const u8 = undefined;
        if (b.waiting.messages(&mb).len == 0) return false;
        if (b.ed.line().len > 0) {
            if (b.kept != null) return false;
            b.kept = b.ed.lift() catch return false;
        }
        b.held_at = 0;
        return b.waiting.takeBack(&b.ed);
    }

    /// What waits is not sent: the message before it got no answer, or (`gone`) the model will not
    /// come. It stands in the line; a draft there stays, and then it is held, or is put away.
    fn giveBack(b: *Composer, gone: bool) !void {
        b.dock.lock();
        defer b.dock.unlock();
        _ = try b.waiting.keep(&b.ed);
        if (b.waiting.lines() == 0) return;
        if (gone and b.ed.line().len > 0 and b.kept == null) b.kept = b.ed.lift() catch null;
        const there = try b.waiting.giveBack(&b.ed);
        b.held_at = 0;
        if (!gone) b.say(if (there) "not sent, the message before it failed" ++ text.sep ++ "enter sends it" ++ text.sep ++ "ctrl+s puts it aside" else "what waits was not sent, the message before it failed: it goes behind your next one");
    }

    /// Esc or Ctrl+C while something goes on.
    fn halt(b: *Composer) void {
        if (b.c.whole.load(.acquire)) return b.say("putting files back: it ends by itself");
        b.stop.store(true, .release);
        b.halted_at = term.nowMs();
    }

    /// The user has stopped the work: for them it is over now, also while a program still ends behind it.
    fn ending(b: *const Composer, now: i64) bool {
        return b.stop.load(.acquire) and !b.eof and now - b.halted_at < 1500;
    }

    /// Still the same burst of Esc or Ctrl+C that ended the work.
    fn spammed(b: *Composer, now: i64) bool {
        if (b.halted_at == 0 or now - b.halted_at > 700) return false;
        b.halted_at = now;
        return true;
    }

    /// Ctrl+G: the line in the user's editor, its pastes in full. Ctrl+Z has the one before.
    fn edit(b: *Composer) !void {
        const gpa = b.c.gpa;
        const s = try b.ed.full(gpa);
        defer gpa.free(s);
        const got = try b.outsider(outside.editor, s, "set EDITOR to the program that should open", "the editor failed: nothing is changed") orelse return;
        defer gpa.free(got);
        const t = try outside.clean(gpa, got);
        defer gpa.free(t);
        if (std.mem.eql(u8, t, s)) return;
        try b.ed.clear();
        try b.ed.insert(t);
    }

    /// Ctrl+F: the whole chat in a pager.
    fn find(b: *Composer) !void {
        const s = if (b.dock.scr) |*x| x else return b.say("the chat is in the terminal's own history: search it there");
        var all: std.ArrayList(u8) = .empty;
        defer all.deinit(s.gpa);
        try s.everything(&all);
        if (try b.outsider(outside.pager, all.items, "install less, or set PAGER, to search the chat", "the pager failed")) |x| b.c.gpa.free(x);
    }

    /// The terminal is lent while `x` runs: to sudo, which asks for the password itself.
    fn lent(b: *Composer, x: anytype) void {
        const tty = b.tty orelse return;
        b.extra(true);
        b.dock.lend(true);
        tty.lend(true);
        defer {
            _ = term.continued(); // (as in `outsider`)
            tty.lend(false);
            b.dock.lend(false);
            b.extra(false);
        }
        b.dock.unlock();
        defer b.dock.lock();
        x.f(x.ctx);
    }

    fn outsider(b: *Composer, script: []const u8, s: []const u8, none: []const u8, bad: []const u8) !?[]u8 {
        const tty = b.tty orelse return null;
        if (b.c.coder) |k| k.sudo.lay();
        b.extra(true);
        b.dock.lend(true);
        tty.lend(true);
        defer {
            _ = term.continued(); // (Ctrl+Z there and `fg`: that program saw to it)
            tty.lend(false);
            b.dock.lend(false);
            b.extra(false);
        }
        var code: u8 = 255;
        const got = blk: { // (the chat goes on meanwhile)
            b.dock.unlock();
            defer b.dock.lock();
            break :blk outside.run(b.c.gpa, b.c.io, std.fs.path.dirname(b.ed.hist.path) orelse ".", script, s, &code) catch null;
        };
        if (got == null) b.say(if (code == 127) none else bad);
        return got;
    }

    /// After a stop: the terminal is set up as at the start, and all of it is drawn anew.
    fn resumed(b: *Composer) void {
        const tty = b.tty orelse return;
        tty.lend(false);
        b.dock.lend(true);
        b.dock.lend(false);
        b.extra(false);
    }

    /// The terminal has another background: every tone follows it, also in what stands there already.
    /// The caller holds the dock's lock.
    pub fn turned(b: *Composer, bg: [3]u8) !void {
        if (b.dock.mono) return;
        if (b.theme.bg) |x| if (std.mem.eql(u8, &x, &bg)) return;
        var new = theme.from(bg, b.theme.full);
        new.keys = b.theme.keys;
        new.sync = b.theme.sync;
        new.pictures = b.theme.pictures;
        new.limit(b.theme.few);
        { // (the chat's thread writes with it, under a lock that comes before the dock's)
            b.dock.unlock();
            defer b.dock.lock();
            b.c.disp.lock.lockUncancelable(b.c.io);
            defer b.c.disp.lock.unlock(b.c.io);
            var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
            defer ar.deinit();
            var all: std.ArrayList(*Pane) = .empty; // (theirs are written by the subagents' threads)
            try b.c.disp.crew.panes(ar.allocator(), &all);
            if (b.view) |l| if (l.one == null) try all.append(ar.allocator(), l.pane);
            for (all.items) |p| p.disp.lock.lockUncancelable(b.c.io);
            defer for (all.items) |p| p.disp.lock.unlock(b.c.io);
            if (b.theme.bg != null) {
                if (b.dock.scr) |*x| try x.old.append(b.c.gpa, b.theme);
                for (all.items) |p| {
                    p.dock.lock();
                    defer p.dock.unlock();
                    try p.sheet.scr.old.append(b.c.gpa, b.theme);
                }
            }
            b.theme = new;
        }
        @import("cells.zig").grey = new.grey;
        @import("cells.zig").live = new.warm;
        @import("cells.zig").hot = new.glow;
        b.dock.clear();
    }

    /// Another text over the box (page.zig).
    pub fn leaf(ctx: *anyopaque, x: ?screen.Screen) ?screen.Screen {
        const b = of(ctx);
        b.dock.lock();
        defer b.dock.unlock();
        at_mouse.shut(b);
        b.clicked = null; // (places in the old one)
        b.from = null;
        return b.dock.swap(x);
    }

    pub fn hold(ctx: *anyopaque, on: bool) void {
        const b = of(ctx);
        if (on or !b.far) return b.dock.hold(on);
        b.dock.lock(); // (far away only this box's thread writes)
        defer b.dock.unlock();
        b.dock.held = false;
        b.dock.stale = true;
        term.ring();
    }

    /// What was clicked in the chat: a web address, the name of a file, or a step.
    fn openAt(b: *Composer, at: screen.Spot) !void {
        b.clicked = null;
        const s = b.dock.front() orelse return;
        if (try b.link(at) or try b.file(at)) return;
        const x = s.stepAt(at);
        if (x.id > 0) try b.unfold(x.id);
    }

    /// (With Shift the terminal opens an address itself. Ghostty hands Cmd and Ctrl clicks on to us.)
    /// What the model writes can come from a page: an address that would carry a key out is not opened
    /// by a click.
    pub fn link(b: *Composer, at: screen.Spot) !bool {
        var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
        defer ar.deinit();
        const url = (try b.dock.front().?.linkAt(ar.allocator(), at)) orelse return false;
        if (@import("../../tools/url_out.zig").carries(url)) {
            b.say("Not opened: that address may carry a key");
            return true;
        }
        if (!b.far and @import("../providers/oauth.zig").browse(b.c.io, url)) {
            b.say("Your browser opens it");
            return true;
        }
        var w: std.Io.Writer.Allocating = .init(ar.allocator()); // (over ssh the browser is on the other computer)
        {
            b.dock.unlock();
            defer b.dock.lock();
            try clip_zig.copy(ar.allocator(), b.c.io, &w.writer, url);
        }
        b.dock.raw(w.written());
        b.say("The address is copied");
        return true;
    }

    /// The name of a file: it opens in the user's own editor, at the line that stands behind it.
    pub fn file(b: *Composer, at: screen.Spot) !bool {
        const k = b.c.coder orelse return false;
        var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
        defer ar.deinit();
        const a = ar.allocator();
        const u = (try (b.dock.front() orelse return false).under(a, at)) orelse return false;
        const where: @import("places.zig").Places = .{ .io = b.c.io, .root = k.project.root, .home = k.home };
        var copy: std.Io.Writer.Allocating = .init(a);
        const f, const how: opens.How = blk: { // (a slow drive does not hold the box)
            b.dock.unlock();
            defer b.dock.lock();
            const f = try opens.named(a, &where, u.line, u.at) orelse return false;
            if (!b.far) break :blk .{ f, try opens.open(a, b.c.io, f, b.c.opens_in) };
            // (over ssh the editor is on the other computer)
            try clip_zig.copy(a, b.c.io, &copy.writer, if (f.line > 0) try std.fmt.allocPrint(a, "{s}:{d}", .{ f.path, f.line }) else f.path);
            break :blk .{ f, .none };
        };
        if (b.far) {
            b.dock.raw(copy.written());
            b.say("The path is copied");
            return true;
        }
        var t: [160]u8 = undefined;
        const name = title_zig.clean(&t, std.fs.path.basename(f.path), 60);
        var s: [200]u8 = undefined;
        b.say(switch (how) {
            .opened => std.fmt.bufPrint(&s, "Opened {s}", .{name}) catch "Opened",
            .folder => "Its folder is open: the file itself would run",
            .none => "Nothing here opens files. /config, Files open in, names an editor",
        });
        return true;
    }

    /// A step that was clicked opens where it stands with all that it said, or folds again.
    pub fn unfold(b: *Composer, id: u32) !void {
        const s = b.dock.front() orelse return;
        const from = if (b.pane()) |p| &p.disp else &b.c.disp;
        b.dock.marked();
        if (s.isOpen(id)) return s.fold(id);
        const gpa = b.c.gpa;
        var o: std.ArrayList(u8) = .empty;
        defer o.deinit(gpa);
        const got = blk: { // (the chat's thread holds that lock while it writes here)
            b.dock.unlock();
            defer b.dock.lock();
            break :blk try from.whole(gpa, id, &o);
        };
        if (got == .gone) return b.say("that step is too far back: only its line is kept");
        if (!try s.open(id, o.items, got == .all)) b.say("that is all of it");
    }

    /// A click down here: the cursor to that letter, a row of the menu into the line, the mark to an
    /// answer, and the marked answer is taken.
    /// Whether it shows that a click there takes something: for the hand.
    pub fn takes(b: *Composer, y: usize, x: usize) bool {
        const d = &b.dock;
        const s = d.front() orelse return false;
        const h = d.rows - d.h;
        if (b.row.at(y, x) != null) return true;
        if (d.inJump(y, x) or (y == 0 and h > 0 and s.asked() != null)) return true;
        if (y >= h) {
            if (b.asking()) return if (d.inPanel(y - h)) |row| b.panel.?.takes(&b.drawn, row, x) else false;
            return !b.ed.pasting and !b.ed.searching and (d.inRecent(y - h) != null or d.inUnder(y - h) != null or d.inMenu(y - h) != null);
        }
        var buf: [4096]u8 = undefined; // (a longer line is no link)
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        return s.takes(fba.allocator(), s.spot(@intCast(y), x));
    }

    fn click(b: *Composer, y: usize, x: usize) !void {
        if (b.asking()) {
            const p = b.panel.?;
            const row = b.dock.inPanel(y) orelse return;
            if (p.state != .open or !p.click(&b.drawn, row, x)) return;
            // it takes a click that was meant, as it takes a key: not one that only brought the window here
            const now = term.nowMs();
            if (now - b.came < 400 or b.tooEarly(.enter, now)) return b.say("once more to take it");
            b.handed = true;
            try p.key(.enter);
            if (p.state != .open) b.cond.signal(b.c.io);
            return;
        }
        if (b.ed.pasting or b.ed.searching) return;
        if (b.dock.inRecent(y)) |row| {
            const i = b.start.first + row;
            if (i >= b.start.rows.len) return;
            // (not with the click that only brought the window here)
            if (term.nowMs() - b.came < 400 and b.start.at != i) b.start.at = i else try b.goOn(i);
            return;
        }
        if (b.dock.inUnder(y)) |row| {
            var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
            defer ar.deinit();
            const all = try b.listed(ar.allocator(), true);
            const i = b.under.first + row;
            if (i >= all.len) return;
            if (b.under.on) |k| if (std.meta.eql(k, all[i].key)) return b.openView(k); // (the second one takes it)
            b.under.go(all, i);
            return;
        }
        if (b.dock.inLine(b.ed.line(), y, x)) |i| {
            b.under.on = null;
            b.start.at = null;
            b.ed.place(i);
        } else if (b.dock.inMenu(y)) |row| {
            if (!b.menu.choose(row)) return;
            try b.menu.tab(&b.ed);
            try b.pictures(null);
        } else return;
        b.menu.follow(b.ed.line(), b.ed.cur);
    }

    /// A draft goes away, and the user is told that it is not lost.
    fn wipe(b: *Composer) !void {
        if (b.ed.line().len > 0) b.say("ctrl+z brings it back");
        try b.ed.clear();
    }

    /// The wheel scrolls; the button marks, and what is marked is copied when it comes up. Two
    /// presses take the word, three the line.
    pub fn mouse(b: *Composer, m: keys.Mouse) !void {
        const d = &b.dock;
        if (try at_mouse.mouse(b, m)) return;
        var s = d.front() orelse return;
        const h = d.rows - d.h;
        if (m.what == .press) {
            b.said_n = 0;
            b.slide.stop();
            if (d.inJump(m.y, m.x)) return b.slideToEnd();
            // the message on the first row: to where it stands
            if (m.y == 0 and h > 0) if (s.asked()) |r| return b.slideTo(@as(isize, @intCast(r)) - s.at, false);
        }
        if (m.y >= h) switch (m.what) { // down here
            .press => {
                try b.click(m.y - h, m.x);
                s = d.front() orelse return; // (it can have opened another text, and that one is gone)
            },
            .up, .down => {
                const by: isize = if (m.what == .up) -1 else 1;
                if (b.asking()) return if (term.nowMs() > b.stood + 400) b.slideBy(.panel, by); // (a trackpad goes on by itself for a while)
                if (b.menu.open()) return b.slideBy(.menu, by);
            },
            else => {},
        };
        switch (m.what) {
            .up, .down => {
                if (b.slides != .text) b.slide.stop();
                b.slides = .text;
                b.slide.report(m.what == .up, term.nowMs());
            },
            .press => {
                const now = term.nowMs();
                const again = now - b.click_at < 400 and m.y == b.click_y and @max(m.x, b.click_x) - @min(m.x, b.click_x) < 2;
                b.click_at = now;
                b.click_x = m.x;
                b.click_y = m.y;
                b.clicks = if (again) b.clicks + 1 else 1;
                b.clicked = null;
                s.mark = null;
                b.from = if (m.y < h) s.spot(m.y, m.x) else null;
                if (b.from) |p| if (b.clicks > 1) s.grow(p, b.clicks > 2);
                d.marked();
            },
            .drag => {
                const p = b.from orelse return;
                if (m.y == 0) d.scroll(-1) else if (m.y >= h) d.scroll(1);
                const to = s.spot(@min(m.y, h - 1), m.x);
                const back = to.row < p.row or (to.row == p.row and to.col < p.col);
                s.mark = if (back) .{ .{ .row = p.row, .col = p.col + 1 }, to } else .{ p, .{ .row = to.row, .col = to.col + 1 } };
                d.marked();
            },
            .release => {
                const at = b.from orelse return;
                b.from = null;
                if (s.mark == null) { // a click, and nothing was marked
                    if (b.clicks != 1) return;
                    b.clicked = at;
                    b.open_at = if (s.stepAt(at).more) 0 else b.click_at + 250;
                    return;
                }
                var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
                defer ar.deinit();
                const t = try s.taken(ar.allocator());
                if (t.len == 0) return;
                var w: std.Io.Writer.Allocating = .init(ar.allocator());
                {
                    d.unlock();
                    defer d.lock();
                    try clip_zig.copy(ar.allocator(), b.c.io, &w.writer, t);
                }
                d.raw(w.written());
                b.say("Copied");
            },
            .move, .menu => {}, // (`heard`, at_mouse.zig)
        }
    }

    /// What Tab, or Right at the line's end, would add to it: grey, and nothing of the message yet.
    fn ghost(b: *const Composer) []const u8 {
        return if (b.ed.searching or b.ed.pasting or b.ed.cur < b.ed.line().len) "" else b.menu.ghost();
    }

    fn planning(b: *const Composer) bool {
        return if (b.c.coder) |k| k.planning else false;
    }

    /// A word to the user, under the line until the next key.
    pub fn say(b: *Composer, s: []const u8) void {
        b.said_n = @min(s.len, b.said.len);
        @memcpy(b.said[0..b.said_n], s[0..b.said_n]);
    }

    /// Pictures named before the cursor become words in the line (attach.zig): what was
    /// pasted from `from` on, or each @path. The files are read without the lock.
    fn pictures(b: *Composer, from: ?usize) !void {
        var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
        defer ar.deinit();
        const at = @min(from orelse 0, b.ed.cur);
        const s = b.ed.line()[at..b.ed.cur];
        if (!attach.maybe(s)) return;
        const r = blk: {
            b.dock.unlock();
            defer b.dock.lock();
            const eyes = b.c.eng.vision();
            break :blk try if (from != null) b.c.attached.pasted(ar.allocator(), s, eyes) else b.c.attached.mentioned(ar.allocator(), s, eyes);
        };
        if (r.text) |t| try b.ed.put(at, t);
        if (r.no) |why| b.say(why);
    }

    /// Ctrl+V: the picture in the clipboard, or its text.
    fn clip(b: *Composer) anyerror!void {
        if (b.far and b.clips.on) return b.askClip();
        var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
        defer ar.deinit();
        const got = blk: {
            b.dock.unlock();
            defer b.dock.lock();
            break :blk attach.clipboard(ar.allocator(), b.c.io);
        };
        switch (got) {
            .no => |why| b.say(why),
            .out_of_reach => |why| if (b.clips.on) b.askClip() else b.say(why),
            .text => |t| try b.pasteText(t),
            .picture => |x| try b.pastePicture(ar.allocator(), x),
        }
    }

    /// The terminal can say what is in the clipboard of the computer the user sits at.
    fn askClip(b: *Composer) void {
        b.dock.raw(b.clips.look(term.nowMs()));
        b.say("Reading the clipboard");
    }

    /// What came of it, or of a paste of the terminal's own (far_clip.zig).
    fn clipped(b: *Composer, got: far_clip.Got) !void {
        switch (got) {
            .nothing => return,
            .send => |s| {
                b.dock.raw(s);
                if (!b.clips.pasted) b.say("Reading the clipboard. Your terminal may ask you first");
                return;
            },
            .no => |why| {
                if (b.clips.on and !b.clips.events) b.dock.raw(far_clip.events_off);
                try b.catchUp(false);
                b.say(why);
            },
            .text => |t| try b.pasteText(t),
            .picture => |x| {
                var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
                defer ar.deinit();
                b.said_n = 0;
                try b.pastePicture(ar.allocator(), x);
            },
        }
        b.clips.clear();
        try b.catchUp(true);
    }

    /// The keys that were typed behind a paste. Not `whole`: it did not come, and Enter would send the
    /// message without it.
    fn catchUp(b: *Composer, whole: bool) anyerror!void {
        var l = b.behind;
        b.behind = .empty;
        defer l.deinit(b.c.gpa);
        const was = b.clips.state;
        b.clips.state = .idle; // (they do not wait again)
        for (l.items) |k| if (whole or k != .enter) try b.key(k);
        if (b.clips.state == .idle) b.clips.state = was;
    }

    fn pasteText(b: *Composer, t: []const u8) !void {
        try b.key(.paste_begin);
        var p: keys.Parser = .{}; // (ours can stand in the middle of a sequence)
        for (t, 0..) |x, i| {
            if (x == '\n' and i > 0 and t[i - 1] == '\r') continue; // (one line end of two bytes)
            if ((x >= 0x20 and x != 0x7f) or x == '\n' or x == '\r' or x == '\t') if (p.feed(x)) |k| try b.key(k); // (no byte of it is a command)
        }
        try b.key(.paste_end);
    }

    fn pastePicture(b: *Composer, a: std.mem.Allocator, x: []const u8) !void {
        switch (if (b.c.eng.vision()) try b.c.attached.add(a, "", x, false) else attach.Attached.Added{ .no = attach.blind }) {
            .no => |why| b.say(why),
            .ok => |k| {
                try b.ed.put(b.ed.cur, k.word);
                try b.ed.insert(" ");
            },
        }
    }

    fn push(b: *Composer, x: Waiting.What) !void {
        if (x == .line) b.start.over();
        try b.waiting.push(x);
        b.cond.signal(b.c.io);
    }

    /// "12s   1.2K tokens": whole seconds, tenths would never stand still.
    fn figures(buf: []u8, ms: i64, tokens: usize) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        var a: [24]u8 = undefined;
        w.print("{s}", .{under_zig.List.whole(&a, ms)}) catch {};
        if (tokens > 0) w.print(text.sep ++ "{s} tokens", .{count(a[0..16], tokens)}) catch {};
        return w.buffered();
    }

    /// What goes on, without the flashes: a text shows once it has been true for a quarter of a
    /// second. The line it is at goes on counting in the same text: a file is written faster than a
    /// quarter of a second for each.
    fn steady(b: *Composer, what: []const u8, now: i64) []const u8 {
        const h = std.hash.Wyhash.hash(0, @import("live.zig").same(what));
        if (h != b.next_text) {
            b.next_text = h;
            b.next_at = now;
        }
        const new = h != b.text_is and (b.text_n == 0 or now - b.next_at >= 250 or !b.was_busy);
        if (new or h == b.text_is) {
            b.text_n = @min(what.len, b.text_b.len);
            @memcpy(b.text_b[0..b.text_n], what[0..b.text_n]);
        }
        if (new) {
            b.text_is = h;
            b.lit_at = now;
        }
        b.was_busy = true;
        return text.completePrefix(b.text_b[0..b.text_n]);
    }

    fn jobs(b: *const Composer) ?*jobs_zig.Jobs {
        return if (b.c.coder) |k| k.jobs else null;
    }

    /// The live line's colour, for a step that has been running for `ms`.
    fn warm(b: *Composer, v: *Dock.View, now: i64, ms: i64) void {
        v.heat = theme.heat(ms);
        if (b.theme.full and b.theme.bg != null and !b.dock.mono) v.shine = b.shine.go(now, ms, text.width(v.now));
    }

    fn turn(b: *const Composer, now: i64) []const u8 {
        return theme.spin[@intCast(@mod(@divTrunc(now, @as(i64, if (b.far) 125 else 100)), theme.spin.len))];
    }

    /// A subagent or a job in the chat's place: what goes on there, whose it is, and the way back.
    fn drawView(b: *Composer, sb: *info.Bar, now: i64) !void {
        var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
        defer ar.deinit();
        const a = ar.allocator();
        const all = try b.listed(a, true);
        const i = for (all, 0..) |x, n| {
            if (std.meta.eql(x.key, b.view.?.key)) break n;
        } else return b.closeView();
        const x = &all[i];
        var v: Dock.View = .{ .alone = true, .whose = x.name, .right = if (all.len > 1) "left and right: the others" ++ text.sep ++ "esc goes back" else "esc goes back" };
        var nb: [64]u8 = undefined;
        if (x.is == .works) {
            v.spin = b.turn(now);
            const waits = !x.key.job and x.from == 0;
            const what = if (x.key.job) try std.mem.concat(a, u8, &.{ "Running ", if (b.view.?.job) |j| j.name else "" }) else if (waits) "Waits for its turn" else sb.now();
            v.now = b.steady(what, now);
            b.warm(&v, now, if (x.key.job) x.ms.? else if (waits) 0 else now - sb.since);
            if (!waits) v.figures = figures(&nb, x.ms orelse now - x.from, if (x.key.job) 0 else sb.tokens);
            if (!x.key.job) v.thought = sb.thought();
            if (!x.key.job) v.tail = sb.tail();
        }
        v.jump = b.wayBack("click");
        v.left = if (b.said_n > 0) b.said[0..b.said_n] else if (all.len > 1) try std.fmt.allocPrint(a, "{d} of {d}", .{ i + 1, all.len }) else "";
        b.dock.show(v);
    }

    /// Zinc's own model in the last row, while it loads and while it reads its instructions.
    fn coming(b: *Composer, v: *Dock.View, now: i64, buf: *[96]u8) void {
        if (!b.glide.on and !b.reads) return;
        const own = b.c.eng == .remote and b.c.eng.remote.far() == null;
        if (b.glide.on) {
            v.load = &b.glide;
            if (own) { // it stands where the name will
                v.right = std.mem.trimStart(u8, v.right[v.who..], " ");
                v.who = 0;
            }
        }
        const r = @import("remote.zig").reading();
        if (!r.on or !own) b.reads = false;
        if (!b.reads or r.of == 0 or r.at >= r.of) {
            b.reads_at = 0;
            return;
        }
        if (b.reads_at == 0) b.reads_at = now;
        if (now - b.reads_at < 600) return; // (on a graphics card it is over by then)
        var x: [16]u8 = undefined;
        var y: [16]u8 = undefined;
        v.stage = std.fmt.bufPrint(buf, "Reading its instructions, {s} of {s}", .{ count(&x, r.at), count(&y, r.of) }) catch "";
    }

    /// The messages that wait for the model, as they will stand in the text. False: there are none.
    fn heldBack(b: *Composer, w: *std.Io.Writer, v: *Dock.View) bool {
        if (!begin.holds(b.c) or b.waiting.open != null) return false;
        var mb: [Waiting.shown][]const u8 = undefined;
        const all = b.waiting.messages(&mb);
        if (all.len == 0) return false;
        for (all, 0..) |s, i| {
            if (i > 0) w.writeAll("\n") catch return false;
            b.c.disp.asSaid(w, s, b.dock.wide()) catch return false;
        }
        v.waiting = &.{};
        return true;
    }

    pub fn draw(b: *Composer, sb: *info.Bar) void {
        const now = term.nowMs();
        if (b.panel != null and now >= b.typing) b.stand(now);
        b.dock.turnTo(if (b.pane()) |p| &p.sheet else null);
        if (b.pane() != null) return b.drawView(sb, now) catch {};
        b.ed.width = b.dock.cols - 3;
        b.menu.jobs = if (b.jobs()) |s| s.any() else false;
        var v: Dock.View = .{
            .line = b.ed.line(),
            .cur = b.ed.cur,
            .loose = if (b.c.coder) |k| k.modeOdd() else false,
            .right = sb.right(),
            .who = sb.wn,
            .menu = if (b.ed.searching) &.{} else b.menu.rows(),
            .ghost = b.ghost(),
            .skills = b.menu.skills,
        };
        if (b.c.coder) |k| v.says(k.modeShown());
        var wb: [Waiting.shown]Row = undefined;
        v.waiting = b.waiting.rows(&wb);
        v.tone = b.theme.user.seq();
        var nb: [400]u8 = undefined;
        var sbuf: [400]u8 = undefined;
        var rb: [128]u8 = undefined;
        var pb: std.Io.Writer.Allocating = .init(b.c.gpa);
        defer pb.deinit();
        var hw: std.Io.Writer.Allocating = .init(b.c.gpa);
        defer hw.deinit();
        var gb: [96]u8 = undefined;
        var mb: [96]u8 = undefined;
        var cbuf: [48]u8 = undefined;
        const checking = b.c.audit.progress(b.c.io, &cbuf); // /superverify's thread is at work
        b.coming(&v, now, &mb);
        const held = b.heldBack(&hw.writer, &v);
        v.sent = hw.written();
        if (b.panel) |p| {
            v.own = p.own;
            if (now >= b.typing) {
                const d = p.draw(&pb.writer, b.dock.cols, b.dock.rows -| 6, b.dock.color) catch return;
                v.panel = pb.written();
                b.drawn = d;
                v.panel_cur = if (d.cursor) |c| .{ c.row, c.col } else null;
            } else {
                v.asks = true;
                v.now = if (b.slip) "The question has only just come up" else "A question is next";
                v.hint = if (b.slip) "answer once more" else "when you stop typing";
            }
        } else if (b.works(now) and !b.ending(now)) {
            // (Esc does the nearest thing first: a chat that is scrolled up goes down, a side answer closes)
            const stops = !b.c.whole.load(.acquire) and b.dock.below() == 0 and b.under.on == null and (b.btw == null or b.btw.?.state == .none);
            const waits = b.waiting.lines() > 0;
            v.empty = if (b.eof) "ctrl+c closes it now" else if (waits) (if (stops) "up changes what waits" ++ text.sep ++ "esc stops the work and sends it" else "up edits what waits") else "Add a message";
            v.thought = sb.thought();
            v.tail = sb.tail();
            v.deep = if (b.dock.rows < 20) 0 else 3;
            v.spin = b.turn(now);
            const what = if (b.stop.load(.acquire)) "Ending the step" else if (b.eof) "Finishing this step, then it closes" else if (b.auditing) checking orelse "Trying a finding" else sb.now();
            v.now = b.steady(what, now);
            if (std.mem.eql(u8, v.now, what)) {
                v.read = sb.read;
                b.age = now - sb.since;
            }
            b.warm(&v, now, b.age);
            var ca: [16]u8 = undefined;
            var cb: [16]u8 = undefined;
            var w: std.Io.Writer = .fixed(&rb);
            if (!b.auditing) if (checking) |p| w.print("{s}" ++ text.sep, .{p}) catch {};
            if (sb.read[1] > 0) w.print("{s} of {s}" ++ text.sep, .{ count(&ca, sb.read[0]), count(&cb, sb.read[1]) }) catch {};
            if (left(now - sb.since, sb.read)) |secs| w.print("about {d}s left" ++ text.sep, .{secs}) catch {};
            if (stops and !waits and !b.eof) w.writeAll("esc stops it") catch {};
            if (sb.read[1] == 0 and !b.c.disp.crew.live) if (b.jobs()) |s| if (s.waits.load(.acquire) and now - b.lit_at > 2000) {
                w.writeAll(text.sep ++ "ctrl+b to the background") catch {};
            };
            v.hint = w.buffered();
            b.pace.see(sb.tokens, now);
            v.figures = figures(&nb, now - b.since, if (b.c.whole.load(.acquire)) 0 else b.pace.shown); // (no model is at work there)
        } else if (b.tidy) {
            b.was_busy = false;
            v.spin = b.turn(now);
            v.now = "Shortening the chat";
            b.warm(&v, now, now - b.tidy_at);
            v.empty = if (b.planning()) "Say what to plan, or / for commands" else "Ask for a change, or / for commands";
        } else {
            b.was_busy = false;
            // a message that is not taken up at once never stands there without a word
            // (and one that is does not stand there first as if it had to wait)
            if (!held and b.waiting.any() and (b.held_at == 0 or now - b.held_at < 150)) v.waiting = &.{};
            if (held) {
                if (b.held_at == 0) b.held_at = now;
                v.spin = b.turn(now);
                v.now = b.glide.words(&gb, begin.name);
                b.warm(&v, now, now - b.held_at);
                v.figures = figures(&nb, now - b.held_at, 0);
                v.hint = "esc takes it back";
                v.empty = "Add a message";
            } else if (!b.waiting.any()) b.held_at = 0 else if (b.held_at == 0) b.held_at = now else if (now - b.held_at > 700) {
                v.spin = b.turn(now);
                v.now = "Getting ready";
                b.warm(&v, now, now - b.held_at);
                v.figures = figures(&nb, now - b.held_at, 0);
            }
            if (!held and !b.waiting.any()) if (checking) |p| {
                v.spin = b.turn(now);
                v.now = p;
                b.warm(&v, now, 0);
            };
            if (!held) v.empty = if (b.planning()) "Say what to plan, or / for commands" else "Ask for a change, or / for commands";
        }
        if (b.waiting.open != null) v.left = "enter keeps the change" ++ text.sep ++ "empty it to drop the message" ++ text.sep ++ "esc leaves it as it was" else if (cmds.own(v.line) != null) v.left = "enter runs it in your shell, and Zinc sees what it says";
        if (b.ed.searching) {
            v.left = std.fmt.bufPrint(&sbuf, "earlier messages with \"{s}\"", .{b.ed.search_query.items[0..@min(b.ed.search_query.items.len, 200)]}) catch "";
            v.right = "ctrl+r older" ++ text.sep ++ "enter takes it" ++ text.sep ++ "esc back";
        } else if (now < b.quit_by) v.left = "ctrl+c again quits" else if (b.said_n > 0) v.left = b.said[0..b.said_n];
        v.jump = if (v.panel.len > 0) b.wayBack("click") else b.wayBack("click or esc");
        var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
        defer ar.deinit();
        var aw: std.Io.Writer.Allocating = .init(ar.allocator());
        if (b.btw) |*x| x.rows(&aw.writer, ar.allocator(), b.dock.cols, if (x.made) @max(3, b.dock.rows -| 14) else @max(3, b.dock.rows / 3), b.dock.color, &b.theme) catch {};
        v.aside = aw.written();
        var uw: std.Io.Writer.Allocating = .init(ar.allocator());
        const all = b.listed(ar.allocator(), b.under.on != null and b.under.all) catch &.{};
        b.under.follow(all);
        if (all.len > 0) b.under.rows(&uw.writer, all, @max(2, (b.dock.rows -| 8) / 2), b.dock.wide() - 2, if (b.dock.color) b.theme.blue.seq() else null, now) catch {};
        v.under = uw.written();
        v.listed = b.under.on != null;
        if (v.listed and v.left.len == 0) v.left = if (b.dock.scr != null) "enter looks inside" ++ text.sep ++ "esc goes back" else "esc goes back"; // (the terminal's own history has no place for it)
        if (v.left.len == 0 and b.kept != null) v.left = "draft kept, ctrl+s";
        var tw: std.Io.Writer.Allocating = .init(ar.allocator());
        if (b.start.on) {
            v.start = true;
            const used = 8 + @min(b.dock.starts.items.len, 10) + v.menu.len + b.dock.scrTotal();
            b.start.draw(&tw.writer, b.dock.rows -| used, b.dock.wide() - 2, b.dock.color) catch {};
            v.recent = tw.written();
            if (b.start.at != null) {
                v.listed = true;
                v.left = "enter opens it" ++ text.sep ++ "esc goes back";
            }
        }
        b.dock.show(v);
    }
};

/// Whether the last picture still holds, and how long the box may sleep on it. Long only after a
/// look that found nothing new: an exchange can end right behind a picture of it, or between the
/// look at what goes on and the picture.
const Still = struct {
    rest: bool = false, // the last picture is of a chat at rest,
    says: u64 = 0, // and this is what the rows round the line said in it
    sure: bool = false,

    /// Nothing is new: the same picture is not put together again. Else one is owed.
    fn holds(s: *Still, rest: bool, says: u64, new: bool) bool {
        s.sure = rest and s.rest and says == s.says and !new;
        if (!s.sure) s.rest = false;
        return s.sure;
    }

    fn drawn(s: *Still, rest: bool, says: u64) void {
        s.* = .{ .rest = rest, .says = says };
    }

    fn wait(s: *const Still, rest: bool, nap: i32, beat: i32) i32 {
        return if (rest and (s.sure or nap <= 500)) nap else beat;
    }
};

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

/// The tokens as they are shown: another count once a second, with the time beside it. A number that
/// runs all the while draws the eye away from the text.
const Pace = struct {
    shown: usize = 0,
    at: i64 = 0,

    fn see(p: *Pace, tokens: usize, now: i64) void {
        if (tokens > p.shown and now - p.at < 1000) return; // (the first one too: "1 token" says nothing)
        if (tokens != p.shown or tokens == 0) p.at = now;
        p.shown = tokens;
    }
};

test "chat composer: the live line heats up with the step that runs, its figures stay grey" {
    const a = std.testing.allocator;
    const cells = @import("cells.zig");
    defer {
        cells.grey = 0;
        cells.live = 0;
        cells.hot = 0;
    }
    var none: std.Io.Writer.Discarding = .init(&.{});
    var r: @import("remote.zig").Remote = .{ .gpa = a, .port = 0, .n_ctx = 65536 };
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
        try std.testing.expect(std.mem.indexOf(u8, @import("live.zig").strip(&plain, l), w) != null and std.mem.indexOf(u8, l, "\x1b[0;1;38;2;") != null);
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
    var r: @import("remote.zig").Remote = .{ .gpa = a, .port = 0 };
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
                if (std.mem.indexOf(u8, @import("live.zig").strip(&p, x.dock.was.get(i)), part) != null) return i;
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
    const cells = @import("cells.zig");
    defer {
        cells.grey = 0;
        cells.live = 0;
        cells.hot = 0;
    }
    var none: std.Io.Writer.Discarding = .init(&.{});
    var r: @import("remote.zig").Remote = .{ .gpa = a, .port = 0, .n_ctx = 65536 };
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

/// One thing going wrong does not end the chat. False: the user is done.
fn oneLine(c: *Chat, t: []const u8) !bool {
    return c.line(t) catch |e| {
        if (e == error.WriteFailed) return e;
        try c.fail("{s}", .{if (e == error.ConnectionRefused) "Zinc's server does not answer. !zn status shows its state." else @errorName(e)});
        return true;
    };
}

fn saidBefore(c: *Chat) !void {
    var l = std.mem.tokenizeScalar(u8, c.before, '\n');
    while (l.next()) |x| try c.note("{s}", .{x});
}

/// No line editing (no editable terminal, or raw mode failed): plain lines; a trailing
/// backslash continues the message.
fn cooked(c: *Chat, hist: *History) !void {
    const out = c.disp.out;
    var buf: [64 * 1024]u8 = undefined;
    var r = std.Io.File.stdin().reader(c.io, &buf);
    var msg: std.ArrayList(u8) = .empty;
    defer msg.deinit(c.gpa);
    var lb: std.Io.Writer.Allocating = .init(c.gpa); // a line of any length
    defer lb.deinit();
    const Asker = struct {
        r: *std.Io.Reader,
        fn f(ctx: *anyopaque, _: ?*std.Io.Writer) anyerror![]const u8 {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            const t = s.r.takeDelimiter('\n') catch return "";
            return std.mem.trim(u8, t orelse "", " \t\r");
        }
    };
    var asker: Asker = .{ .r = &r.interface };
    if (std.Io.File.stdin().isTty(c.io) catch false) c.disp.ask = .{ .ctx = &asker, .f = Asker.f }; // (a pipe is nobody to ask)
    defer c.disp.ask = null;
    const Halt = struct { // Ctrl+C is a signal here: the answer ends, and then the chat
        fn f(_: *anyopaque) bool {
            return shutdown.requested();
        }
    };
    c.disp.poll = .{ .ctx = c, .f = Halt.f };
    defer c.disp.poll = null;
    try saidBefore(c);
    try begin.plainly(c, c.own_start);
    for ([_][]const u8{ c.first, c.then }) |s| if (s.len > 0 and !try oneLine(c, s)) return;
    while (true) {
        try out.writeAll(if (msg.items.len == 0) "> " else ". ");
        try out.flush();
        lb.clearRetainingCapacity();
        // (the read goes on over a signal: a terminal that is gone, or another one that wants this chat)
        if (c.leave.on) while (r.interface.bufferedLen() == 0) {
            const why = leaving.seen(false);
            if (why != .stay) return c.leave.set(why);
            if (shutdown.requested()) return;
            if (term.arrives(0, 500)) break;
        };
        const eof = if (r.interface.streamDelimiter(&lb.writer, '\n')) |_| blk: {
            r.interface.toss(1);
            break :blk false;
        } else |e| if (e == error.EndOfStream) true else return e;
        if (eof and lb.written().len == 0) {
            if (msg.items.len > 0) { // a last line ending in a backslash is still a message
                const m = std.mem.trimEnd(u8, msg.items, "\n");
                try hist.add(m);
                _ = try oneLine(c, m);
            }
            return;
        }
        const t = std.mem.trimEnd(u8, lb.written(), "\r");
        if (std.mem.endsWith(u8, t, "\\")) {
            try msg.appendSlice(c.gpa, t[0 .. t.len - 1]);
            try msg.append(c.gpa, '\n');
            continue;
        }
        try msg.appendSlice(c.gpa, t);
        defer msg.clearRetainingCapacity();
        try hist.add(msg.items);
        if (!try oneLine(c, msg.items) or shutdown.requested()) return;
    }
}

const Power = struct { // awake.zig's, for the tests
    fn ask(_: *u32) bool {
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
    for ([_][]const u8{ "/exit", "  !rm -rf x", "\t/model zinc", "", "   " }) |s| {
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

test "chat composer: the terminal went from dark to light: it is asked for its background, and only a new one counts" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const cells = @import("cells.zig");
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

test "chat composer: a click on a file's name opens the file, and one beside it does not" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const desktop = @import("../../sys/desktop.zig");
    const io = std.testing.io;
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "p/shelf");
    try tmp.dir.writeFile(io, .{ .sub_path = "p/shelf/store.py", .data = "x\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "stand-in", .data = try std.fmt.allocPrint(a, "#!/bin/sh\necho \"$@\" >> '{s}/log.new'\nmv '{s}/log.new' '{s}/log'\n", .{ top, top, top }), .flags = .{ .permissions = .fromMode(0o755) } });
    desktop.stand_in = try std.fs.path.join(a, &.{ top, "stand-in" });
    defer desktop.stand_in = null;
    var pr: @import("../../tools/project.zig").Project = undefined;
    pr.root = try std.fs.path.join(a, &.{ top, "p" });
    var k: @import("coder.zig").Coder = undefined;
    k.project = &pr;
    k.home = "/nonexistent/home";
    var c: Chat = undefined;
    c.audit = .{};
    c.gpa = std.testing.allocator;
    c.io = io;
    c.coder = &k;
    var hist = History.init(c.gpa, 10);
    defer hist.deinit();
    var b: Composer = .{ .c = &c, .dock = .{ .gpa = c.gpa, .io = io, .fd = -1, .scr = .{ .gpa = c.gpa, .width = 60 } }, .ed = .init(c.gpa, &hist), .menu = .{ .gpa = c.gpa, .io = io }, .waiting = .{ .gpa = c.gpa } };
    defer b.deinit();
    defer b.dock.scr.?.deinit();
    var past: std.ArrayList(u8) = .empty;
    try b.dock.scr.?.add("  The bug is in shelf/store.py:25, not in shelf/gone.py:3\n", &past);
    b.dock.lock();
    defer b.dock.unlock();
    for ([_]usize{ 4, 45 }) |col| try std.testing.expect(!try b.file(.{ .row = 0, .col = col })); // a word, and a file that is not there
    try std.testing.expect(try b.file(.{ .row = 0, .col = 20 }));
    try std.testing.expectEqualStrings("Opened store.py", b.said[0..b.said_n]);
    const log = for (0..200) |_| {
        if (tmp.dir.readFileAlloc(io, "log", a, .limited(4096))) |x| break x else |_| std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
    } else return error.NotOpened;
    try std.testing.expect(std.mem.indexOf(u8, log, "p/shelf/store.py") != null);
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
    var r: @import("remote.zig").Remote = .{ .gpa = a, .port = 0, .n_ctx = 65536 };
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
    const rig = @import("coder_test.zig");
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
    for ([_]@import("keys.zig").Key{ .escape, .interrupt }) |k| {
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

test "chat composer: a pasted picture is a word in the line; Backspace takes it whole, history has its path" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var r: @import("remote.zig").Remote = .{ .gpa = a, .port = 0, .vision = true };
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
    try tmp.dir.writeFile(c.io, .{ .sub_path = "my pic.png", .data = @embedFile("../../engine/testdata/noise16.png") });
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
    c.audit = .{};
    c.coder = null;
    const b: Composer = .{ .c = &c, .dock = .{ .gpa = a, .io = std.testing.io }, .ed = .init(a, &hist), .menu = .{ .gpa = a, .io = std.testing.io }, .waiting = .{ .gpa = a } };
    const far_off: i32 = if (@import("builtin").os.tag == .windows) 500 else 10_000;
    try std.testing.expectEqual(far_off, b.nap());
}

test "chat composer: Down goes into the list under the line, Up and Esc back, and a letter is for the line" {
    const a = std.testing.allocator;
    var none: std.Io.Writer.Discarding = .init(&.{});
    var r: @import("remote.zig").Remote = .{ .gpa = a, .port = 0, .n_ctx = 65536 };
    var c: Chat = .init(a, std.testing.io, .{ .remote = &r }, &none.writer, false);
    defer c.deinit();
    c.disp.docked = true;
    var hist = History.init(a, 4);
    defer hist.deinit();
    try hist.add("an earlier one");
    var b: Composer = .{ .c = &c, .busy = true, .dock = .{ .gpa = a, .io = c.io, .fd = -1, .cols = 80, .rows = 30, .scr = .{ .gpa = a } }, .ed = .init(a, &hist), .menu = .{ .gpa = a, .io = c.io }, .waiting = .{ .gpa = a } };
    defer b.deinit();
    defer b.dock.free();
    const T = struct {
        /// The keys, a picture, and the row that has the mark; "": none.
        fn mark(x: *Composer, ks: []const keys.Key) ![]const u8 {
            for (ks) |k| try x.key(k);
            var sb: info.Bar = .{};
            x.draw(&sb);
            for (x.dock.hit.under..x.dock.hit.under + x.dock.hit.under_n) |i| if (std.mem.indexOf(u8, x.dock.was.get(i), theme.picked ++ theme.pick) != null) return x.dock.was.get(i);
            return "";
        }
    };
    const eq = std.testing.expectEqualStrings;
    const has = std.mem.indexOf;
    try eq("", try T.mark(&b, &.{ .up, .down })); // with no list these two are the history's
    try std.testing.expect(b.ed.line().len == 0 and b.under.on == null);
    c.disp.crew.start();
    const one = c.disp.crew.add("Audit site");
    c.disp.crew.begin(one);
    c.disp.crew.doing(one, "reads a.ts");
    c.disp.crew.begin(c.disp.crew.add("Audit codecs"));
    try eq("", try T.mark(&b, &.{}));
    try std.testing.expect(!b.dock.hidden and b.dock.hit.under_n == 2);
    try eq("", try T.mark(&b, &.{.up})); // the history: Down comes back from it first
    try eq("an earlier one", b.ed.line());
    try eq("", try T.mark(&b, &.{.down}));
    try std.testing.expect(has(u8, try T.mark(&b, &.{.down}), "Audit site   ") != null and b.dock.hidden);
    try std.testing.expect(has(u8, try T.mark(&b, &.{ .down, .down }), "Audit codecs") != null);
    try std.testing.expect(has(u8, try T.mark(&b, &.{.up}), "Audit site   ") != null);
    try eq("", try T.mark(&b, &.{.up})); // up from the first one
    try std.testing.expect(!b.dock.hidden);
    try eq("", try T.mark(&b, &.{ .down, .escape }));
    try std.testing.expect(!b.stop.load(.acquire)); // it only left the list
    try eq("", try T.mark(&b, &.{ .down, .{ .char = .{ .b = .{ 'x', 0, 0, 0 }, .n = 1 } } }));
    try eq("x", b.ed.line());
    // a click marks a row, a click in the line goes back
    const h = b.dock.hit.under;
    try b.click(h + 1, 5);
    try std.testing.expect(has(u8, try T.mark(&b, &.{}), "Audit codecs") != null);
    try b.click(b.dock.hit.line, 5);
    try eq("", try T.mark(&b, &.{}));
    // once they are done the list is gone, and Down shows it again
    c.disp.crew.end(one, true);
    c.disp.crew.over();
    try eq("", try T.mark(&b, &.{}));
    try std.testing.expect(b.dock.hit.under_n == 0);
    try std.testing.expect(has(u8, try T.mark(&b, &.{.down}), "Audit site   ") != null and b.dock.hit.under_n == 2);
    try std.testing.expect((try T.mark(&b, &.{.clear_screen})).len > 0); // the same picture anew, and still in the list
    const own = b.dock.scr; // in the terminal's own history there is no place to look inside: that is said
    b.dock.scr = null;
    try b.key(.enter);
    b.dock.scr = own;
    try std.testing.expect(b.view == null and std.mem.startsWith(u8, b.said[0..b.said_n], "to look inside, set Stays after leaving"));
    // Enter: that one in the chat's place, with nothing to type in; Esc goes back to its row
    try b.dock.scr.?.add("the chat", &b.dock.past);
    c.disp.crew.dock = &b.dock;
    const two = c.disp.crew.all.items[1];
    for ([_]*crew_zig.One{ one.?, two }, [_][]const u8{ "Look at the site.", "Look at the codecs." }) |x, t| {
        x.pane = try Pane.create(a, &b.dock, &c.disp);
        try x.pane.?.disp.said(t);
    }
    const S = struct {
        fn shows(x: *Composer, k: keys.Key, t: []const u8) !bool {
            try x.key(k);
            var sb: info.Bar = .{};
            x.draw(&sb);
            x.dock.o.clearRetainingCapacity();
            x.dock.clear();
            x.draw(&sb);
            return std.mem.indexOf(u8, x.dock.o.items, t) != null;
        }
    };
    const letter: keys.Key = .{ .char = .{ .b = .{ 'y', 0, 0, 0 }, .n = 1 } };
    try std.testing.expect(b.under.on != null and try S.shows(&b, .enter, "the site.") and b.dock.hidden);
    try std.testing.expect(has(u8, b.dock.was.get(b.dock.was.n - 1), "Audit site") != null and has(u8, b.dock.was.get(b.dock.was.n - 1), "esc goes back") != null);
    try std.testing.expect(try S.shows(&b, .right, "the codecs.") and try S.shows(&b, .right, "the site.") and try S.shows(&b, .left, "the codecs."));
    try std.testing.expect(try S.shows(&b, letter, "the codecs.") and try S.shows(&b, .enter, "the codecs."));
    try eq("x", b.ed.line()); // (from before)
    try std.testing.expect(try S.shows(&b, .escape, "the chat") and b.under.on.?.id == two.id);
    // a question needs the chat: what it is about stands there
    try std.testing.expect(try S.shows(&b, .enter, "the codecs."));
    const q = [_]panel_zig.Question{.{ .text = "Run this?", .choices = &.{.{ .label = "Yes" }} }};
    var p: Panel = .init(a, "", &q);
    defer p.deinit();
    b.panel = &p;
    b.typing = 0;
    try std.testing.expect(try S.shows(&b, .up, "the chat") and b.dock.over == null);
    try std.testing.expect(for (0..b.dock.was.n) |i| {
        if (has(u8, b.dock.was.get(i), "Run this?") != null) break true;
    } else false);
    b.panel = null;
    b.stood = 0;
    try std.testing.expect(try S.shows(&b, .up, "the codecs."));
    // what is pasted is for the line
    try b.key(.paste_begin);
    try std.testing.expect(b.view == null and b.under.on == null and b.ed.pasting);
    try b.key(letter);
    try b.key(.paste_end);
    try eq("xy", b.ed.line());
    // another chat: who looks at one of them sees the chat again, and only then it is freed
    try std.testing.expect(try S.shows(&b, .down, "the chat") and try S.shows(&b, .enter, "the site."));
    c.disp.crew.clear();
    try std.testing.expect(c.disp.crew.gone.items.len == 2);
    b.swept();
    try std.testing.expect(b.view == null and b.dock.over == null and c.disp.crew.gone.items.len == 0);
    try eq("", try T.mark(&b, &.{}));
    try std.testing.expect(b.under.on == null and !b.dock.hidden);
    c.disp.crew.dock = null;
}

/// A box as it is drawn, without a terminal, for what is typed into it.
pub const Typed = struct { // (for tests)
    c: Chat,
    r: @import("remote.zig").Remote,
    none: std.Io.Writer.Discarding,
    hist: History,
    b: Composer,

    pub fn init(x: *Typed) void {
        const a = std.testing.allocator;
        x.none = .init(&.{});
        x.r = .{ .gpa = a, .port = 0, .n_ctx = 65536 };
        x.c = .init(a, std.testing.io, .{ .remote = &x.r }, &x.none.writer, false);
        x.c.disp.docked = true;
        x.hist = .init(a, 10);
        x.b = .{ .c = &x.c, .dock = .{ .gpa = a, .io = x.c.io, .fd = -1, .cols = 100, .scr = .{ .gpa = a } }, .ed = .init(a, &x.hist), .menu = .{ .gpa = a, .io = x.c.io }, .waiting = .{ .gpa = a } };
        x.b.menu.uses = &x.b.uses;
    }

    pub fn deinit(x: *Typed) void {
        x.b.dock.free();
        x.b.deinit();
        x.hist.deinit();
        x.c.deinit();
    }

    pub fn keys_(x: *Typed, s: []const u8) !void {
        for (s) |ch| if (x.b.ed.parser.feed(ch)) |k| try x.b.key(k);
    }

    /// Whether a row down here has `s` in it, with its looks.
    pub fn shows(x: *Typed, s: []const u8) bool {
        var sb: info.Bar = .{};
        x.b.draw(&sb);
        for (0..x.b.dock.was.n) |i| if (std.mem.indexOf(u8, x.b.dock.was.get(i), s) != null) return true;
        return false;
    }

    pub fn line(x: *const Typed) []const u8 {
        return x.b.ed.line();
    }
};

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

test "chat composer: the text goes with the finger, a page glides, and a key stops it or is there at once" {
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const b = &x.b;
    const eq = std.testing.expectEqual;
    b.slide.each = 1;
    for (0..200) |_| try b.dock.scr.?.add("words\n", &b.dock.past);
    const T = struct {
        fn at(y: *Typed) isize {
            y.b.dock.stale = true;
            _ = y.shows("");
            return y.b.dock.scr.?.at;
        }
        /// All of what is on its way.
        fn rest(y: *Typed) isize {
            y.b.slid_at = 0;
            y.b.slide.till = 0;
            _ = y.b.slid();
            return at(y);
        }
    };
    const end = T.at(&x);
    try b.mouse(.{ .what = .up, .y = 3, .x = 3 });
    try std.testing.expect(b.slid());
    try eq(end - 1, T.at(&x)); // one report, one row, in the next picture
    b.slide.came = 0; // (long ago)
    for (0..3) |_| try b.mouse(.{ .what = .up, .y = 3, .x = 3 }); // a wheel's tick
    b.slid_at = 0;
    try std.testing.expect(b.slid() and b.slide.left < 0);
    try std.testing.expect(T.at(&x) < end - 1 and T.at(&x) > end - 4);
    try eq(end - 4, T.rest(&x));
    try std.testing.expect(!b.slid() and b.slideIn() > 1000); // and nothing goes on
    // between two pictures the thread sleeps, also when not even one row is due
    b.slide = .{ .left = -1, .at = term.nowMs(), .till = term.nowMs() + 1000 };
    b.slid_at = 0;
    try std.testing.expect(!b.slid() and b.slideIn() > 0);
    b.slide.stop();
    // text that comes meanwhile moves nothing
    try b.dock.scr.?.add("more\nand more\n", &b.dock.past);
    try eq(end - 4, T.at(&x));
    // a page glides, a click stops it where it is, and End goes to the newest
    try b.key(.page_up);
    b.slid_at = 0;
    try std.testing.expect(b.slid());
    const some = T.at(&x);
    try std.testing.expect(some < end - 4 and some > end - 4 - b.dock.page());
    try b.mouse(.{ .what = .press, .y = 3, .x = 3 });
    try eq(some, T.rest(&x));
    try b.key(.end);
    try std.testing.expect(b.slide.left > 0);
    try eq(end + 2, T.rest(&x));
    try std.testing.expect(b.dock.below() == 0);
    // a letter is for the line: that is there at once
    try b.key(.page_up);
    _ = T.rest(&x);
    try x.keys_("a");
    try std.testing.expect(b.slide.left == 0 and b.dock.below() == 0);
    try eq(end + 2, T.at(&x));
}

test "chat composer: scrolled up, a button leads back and the first row to its message; both take a click, and nothing moves for them" {
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    const b = &x.b;
    const d = &b.dock;
    b.slide.each = 1;
    x.c.disp.dock(&d.w, &b.theme);
    x.c.disp.flows = true;
    x.c.disp.color = true;
    d.start();
    d.cols = 100;
    d.rows = 24;
    d.scr.?.width = 100;
    try x.c.disp.said("why is it late?");
    for (0..80) |_| try d.scr.?.add("  words\n", &d.past);
    const T = struct {
        fn at(y: *Typed) isize {
            y.b.dock.stale = true;
            y.b.dock.drawn_at = 0;
            _ = y.shows("");
            return y.b.dock.scr.?.at;
        }
        fn rest(y: *Typed) isize {
            y.b.slid_at = 0;
            y.b.slide.till = 0;
            _ = y.b.slid();
            return at(y);
        }
        fn foot(y: *Typed) []const u8 {
            return y.b.dock.scr.?.foot[0..y.b.dock.scr.?.foot_n];
        }
    };
    const end = T.at(&x);
    const line = d.rows - d.h + d.at_row;
    try std.testing.expect(d.jump == null and T.foot(&x).len == 0);
    try b.mouse(.{ .what = .up, .y = 3, .x = 3 });
    try std.testing.expectEqual(end - 1, T.rest(&x));
    try std.testing.expect(std.mem.indexOf(u8, T.foot(&x), "Jump to the end   click or esc") != null);
    try std.testing.expect(d.jump.? == d.rows - d.h - 1 and line == d.rows - d.h + d.at_row and !x.shows("below"));
    // while it works the button has the empty row over the line
    try d.scr.?.add("  more\n", &d.past);
    b.busy = true;
    b.turn_at = 1;
    try b.waiting.push(.{ .line = .{ .shown = try b.c.gpa.dupe(u8, "and then this") } });
    try std.testing.expect(x.shows("New text below   click or esc") and T.foot(&x).len == 0 and T.at(&x) == end - 1);
    try std.testing.expect(std.mem.indexOf(u8, d.was.get(d.jump.? - (d.rows - d.h)), "New text below") != null);
    b.busy = false;
    b.turn_at = 0;
    b.waiting.pop().?.line.deinit(b.c.gpa);
    _ = T.at(&x);
    // beside the button a click is one in the text
    try b.mouse(.{ .what = .press, .y = @intCast(d.jump.?), .x = 1 });
    try std.testing.expect(b.slide.left == 0);
    try b.mouse(.{ .what = .press, .y = @intCast(d.jump.?), .x = @intCast(d.jump_x[0]) });
    try std.testing.expectEqual(end + 1, T.rest(&x));
    try std.testing.expect(d.jump == null and T.foot(&x).len == 0);
    // the first row: to the message
    try b.mouse(.{ .what = .up, .y = 3, .x = 3 });
    _ = T.rest(&x);
    try b.mouse(.{ .what = .press, .y = 0, .x = 30 });
    try std.testing.expectEqual(@as(isize, 0), T.rest(&x) - @as(isize, @intCast(d.scr.?.asked() orelse 0)));
    try std.testing.expect(d.scr.?.asked() == null);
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

test "chat composer: clicks on a job whose text shows already open it anew, and none goes to the text before" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    var g: @import("coder_test.zig").Rig = undefined;
    try g.init(&.{});
    defer g.deinit();
    var s: jobs_zig.Jobs = .{ .gpa = a, .io = x.c.io };
    defer s.deinit();
    x.c.coder = &g.k;
    defer x.c.coder = null;
    g.k.jobs = &s;
    defer g.k.jobs = null;
    var ar: std.heap.ArenaAllocator = .init(a);
    const j = try ar.allocator().create(jobs_zig.Job);
    j.* = .{ .ar = undefined, .io = x.c.io, .name = "make", .id = 1, .o = .{ .root = "", .command = "make", .cache = "" }, .ask = null, .ask_ctx = &g, .from = 0, .joined = true };
    try std.testing.expectEqual(0, std.c.pipe(&j.over));
    j.ar = ar;
    try s.list.append(a, j);
    try std.testing.expect(x.shows("make"));
    const y = x.b.dock.rows - x.b.dock.h + x.b.dock.hit.under;
    for (0..4) |_| for ([_]@FieldType(keys.Mouse, "what"){ .press, .release }) |w| try x.b.mouse(.{ .what = w, .x = 5, .y = @intCast(y) });
    try std.testing.expect(x.b.view != null and x.b.view.?.key.job);
    x.b.closeView();
}

test "chat composer: the row of a right click goes with the job's text it stands on" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var x: Typed = undefined;
    x.init();
    defer x.deinit();
    var g: @import("coder_test.zig").Rig = undefined;
    try g.init(&.{});
    defer g.deinit();
    var s: jobs_zig.Jobs = .{ .gpa = a, .io = x.c.io };
    defer s.deinit();
    x.c.coder = &g.k;
    defer x.c.coder = null;
    g.k.jobs = &s;
    defer g.k.jobs = null;
    var ar: std.heap.ArenaAllocator = .init(a);
    const j = try ar.allocator().create(jobs_zig.Job);
    j.* = .{ .ar = undefined, .io = x.c.io, .name = "make", .id = 1, .o = .{ .root = "", .command = "make", .cache = "" }, .ask = null, .ask_ctx = &g, .from = 0, .joined = true };
    try std.testing.expectEqual(0, std.c.pipe(&j.over));
    j.ar = ar;
    try s.list.append(a, j);
    try x.b.openView(.{ .job = true, .id = 1 });
    try x.b.view.?.pane.command("curl https://a.example/file");
    x.b.dock.stale = true;
    _ = x.shows("");
    try x.b.mouse(.{ .what = .menu, .x = 14, .y = 0 });
    try std.testing.expect(x.b.row.there());
    x.b.closeView(); // (its text is freed: the row must not write into it afterwards)
    try std.testing.expect(!x.b.row.there() and x.b.row.on == null);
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
    const p = @import("../../sys/shutdown_test.zig").Pty.open() orelse return error.SkipZigTest;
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

/// A chat with the scripted server, its box, and /superverify on: what the tests of its repair share.
const Checked = struct {
    g: @import("coder_test.zig").Rig,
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

    fn found(x: *Checked, f: @import("audit_ask.zig").Finding) !void {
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

const quote_found: @import("audit_ask.zig").Finding = .{ .aspect = .asked, .serious = true, .place = "config", .quote = "never touch the config file" };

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
    const rig = @import("coder_test.zig");
    const head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n{\"choices\":[{\"message\":{\"content\":\"";
    const one = head ++ "{\\\"findings\\\":[{\\\"aspect\\\":\\\"asked\\\",\\\"serious\\\":true,\\\"place\\\":\\\"config\\\",\\\"quote\\\":\\\"never touch the config file\\\",\\\"command\\\":\\\"\\\"}]}\"}}]}";
    const none = head ++ "{\\\"findings\\\":[]}\"}}]}";
    var x: Checked = undefined;
    try x.init(&.{ one, rig.says("I put it back."), none, none });
    defer x.deinit();
    const c = &x.g.c;
    x.g.r.background = true;
    c.audit.model = true;
    try @import("audit_run.zig").feed(c, true); // the thread asks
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
    const rig = @import("coder_test.zig");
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
    if (@import("../../tools/shell.zig").check(std.testing.allocator, std.testing.io) != null) return error.SkipZigTest;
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
