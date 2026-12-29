//! The input: the line at the bottom, read by its own thread so typing never waits for the
//! model; a plain line reader for dumb terminals; and the one-shot reply.
const std = @import("std");
const term = @import("screen/term.zig");
pub const notify = @import("screen/notify.zig");
const crew_zig = @import("subagents/crew.zig");
const tasks = @import("slash_commands/tasks.zig");
pub const Pane = @import("screen/pane.zig").Pane;
const under_zig = @import("screen/under.zig");
const start_zig = @import("saved_chats/start.zig");
const Slide = @import("screen/slide.zig").Slide;
const title_zig = @import("screen/title.zig");
const opens = @import("typing/opens.zig");
const btw_zig = @import("slash_commands/btw.zig");
const beside = @import("slash_commands/beside.zig");
const shorten = @import("saved_chats/shorten.zig");
const ed_zig = @import("typing/editor.zig");
pub const keys = @import("typing/keys.zig");
pub const theme = @import("screen/theme.zig");
pub const Dock = @import("screen/dock.zig").Dock;
const screen = @import("screen/screen.zig");
const clip_zig = @import("typing/clip.zig");
pub const Row = @import("typing/menu.zig").Row;
const Chat = @import("repl.zig").Chat;
const History = ed_zig.History;
const shutdown = @import("../../operating_systems/shutdown.zig");
const Menu = @import("typing/menu.zig").Menu;
pub const Waiting = @import("typing/waiting.zig").Waiting;
const panel_zig = @import("screen/panel.zig");
pub const Panel = panel_zig.Panel;
const cmds = @import("slash_commands/commands.zig");
const leaving = @import("saved_chats/leaving.zig");
const jobs_zig = @import("../../agent_tools/shell/jobs.zig");
const info = @import("who_answers/remote_info.zig");
pub const count = @import("screen/stats.zig").count;
pub const text = @import("screen/text.zig");
const attach = @import("typing/attach.zig");
const outside = @import("typing/outside.zig");
const begin = @import("who_answers/begin.zig");
const Glide = @import("screen/loading.zig").Glide;
const progress = @import("screen/progress.zig");
const hand_zig = @import("screen/hand.zig");
const far_clip = @import("typing/far_clip.zig");
const at_mouse = @import("typing/at_mouse.zig");
const questions = @import("composer/questions.zig");
const reading_zig = @import("composer/reading.zig");
const views = @import("composer/views.zig");
const keys_zig = @import("composer/keys.zig");
const sending = @import("composer/sending.zig");
const mouse_zig = @import("composer/mouse.zig");
const pasting_zig = @import("composer/pasting.zig");
const drawing = @import("composer/drawing.zig");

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
    for ([_][*:0]const u8{ "TERM", "TERM_PROGRAM" }) |k| b.slide.each = @min(b.slide.each, Slide.speed(if (@import("../../operating_systems/pc.zig").c.getenv(k)) |x| std.mem.span(x) else ""));
    b.dock.far = b.far;
    b.dock.sync = b.theme.sync;
    b.dock.keys = b.theme.keys;
    b.dock.th = &b.theme;
    @import("screen/cells.zig").grey = b.theme.grey; // (0 with NO_COLOR)
    @import("screen/cells.zig").live = b.theme.warm;
    @import("screen/cells.zig").hot = b.theme.glow;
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
    if (c.coder) |k| k.sudo.lend = @import("permissions/sudo_panel.zig").lend(&c.disp);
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
    if (c.convo.msgs.items.len > 0 or c.returns.len > 0) try @import("saved_chats/replay.zig").all(c);
    try saidBefore(c);
    b.dock.hold(false);
    if (c.asks) try b.waiting.push(.{ .line = .{ .shown = try c.gpa.dupe(u8, "/model zinc") } }); // (it asks before it starts anything)
    for ([_][]const u8{ c.first, c.then }) |s| if (s.len > 0) try b.waiting.push(.{ .line = .{ .shown = try c.gpa.dupe(u8, s) } });
    if (c.own_start == .now) try begin.first(c, .now); // (it asks nothing: the bar is in the first picture)
    b.dock.shared = @import("builtin").os.tag != .windows; // (nothing wakes the thread there)
    const th = try std.Thread.spawn(.{}, Composer.run, .{&b});
    // what is asked of a provider first is which logins are in the project: known before the first message is written
    if (!@import("builtin").is_test and c.eng == .remote) if (c.eng.remote.far()) |x| if (x.root.len > 0) @import("../other_ai_providers/keep_private/hold.zig").ahead(c.io, x.root);
    b.ahead();
    jobs_zig.on_end = term.ring; // a command that ends in the background is told at once
    defer if (c.eng == .remote) c.eng.remote.settle(0, null);
    defer th.join();
    defer {
        b.quit.store(true, .release);
        term.ring(); // (its thread waits for a key)
    }
    if (c.own_start == .ask) try begin.first(c, .ask);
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
pub fn left(ms: i64, read: [2]usize) ?u64 {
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
    uses: @import("typing/uses.zig").Uses = .{ .ar = .init(std.heap.page_allocator) },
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

    pub const Look = struct {
        key: under_zig.Key,
        pane: *Pane,
        one: ?*crew_zig.One = null, // it has the pane; else it is a job's, made here
        job: ?*jobs_zig.Job = null,
        read: u64 = 0, // bytes of what it printed
        begun: bool = false,
        ended: bool = false,

        /// Down to the lines that are new. (The pane takes the box's lock: not for who holds it.)
        pub fn follow(l: *Look, io: std.Io) !void {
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

    pub fn of(ctx: *anyopaque) *Composer {
        return @ptrCast(@alignCast(ctx));
    }

    // ---- for the chat's thread ----

    // ---- the box's own thread ----

    pub const long = 10_000; // ms

    // Questions to the user in place of the line, and what waits for its turn (composer/questions.zig)
    pub const ahead = questions.ahead;
    pub const room = questions.room;
    pub const job = questions.job;
    const wanted = questions.wanted;
    pub const offer = questions.offer;
    pub const next = questions.next;
    pub const stopped = questions.stopped;
    pub const take = questions.take;
    pub const ask = questions.ask;
    pub const raw = questions.raw;
    pub const told = questions.told;
    pub const titled = questions.titled;
    pub const barred = questions.barred;
    pub const extras = questions.extras;
    pub const extra = questions.extra;

    // The thread that reads the keys: when it looks, sleeps and draws again (composer/reading.zig)
    const cleared = reading_zig.cleared;
    pub const notice = reading_zig.notice;
    pub const run = reading_zig.run;
    pub const heard = reading_zig.heard;
    pub const asking = reading_zig.asking;
    pub const tooEarly = reading_zig.tooEarly;
    pub const stand = reading_zig.stand;
    pub const patience = reading_zig.patience;
    pub const pasting = reading_zig.pasting;
    pub const nap = reading_zig.nap;
    pub const works = reading_zig.works;
    pub const rhythm = reading_zig.rhythm;
    pub const atRest = reading_zig.atRest;
    pub const leave = reading_zig.leave;
    const unsent = reading_zig.unsent;

    // Scrolling, and the views that lie over the chat (composer/views.zig)
    pub const slideIn = views.slideIn;
    pub const slid = views.slid;
    pub const slideBy = views.slideBy;
    pub const slideTo = views.slideTo;
    pub const wayBack = views.wayBack;
    pub const slideToEnd = views.slideToEnd;
    pub const listed = views.listed;
    pub const pane = views.pane;
    pub const openView = views.openView;
    pub const closeView = views.closeView;
    pub const swept = views.swept;
    pub const openNear = views.openNear;

    // What each key does (composer/keys.zig)
    pub const key = keys_zig.key;
    pub const viewKey = keys_zig.viewKey;
    pub const enterList = keys_zig.enterList;
    pub const allOfThem = keys_zig.allOfThem;
    pub const listKey = keys_zig.listKey;
    pub const startKey = keys_zig.startKey;
    pub const goOn = keys_zig.goOn;

    // A line that was sent: a message, a command, or something that waits (composer/sending.zig)
    pub const submit = sending.submit;
    pub const stash = sending.stash;
    pub const unstash = sending.unstash;
    pub const atOnce = sending.atOnce;
    pub const takeBack = sending.takeBack;
    pub const giveBack = sending.giveBack;
    pub const halt = sending.halt;
    pub const ending = sending.ending;
    pub const spammed = sending.spammed;
    pub const edit = sending.edit;
    pub const find = sending.find;
    pub const lent = sending.lent;
    pub const outsider = sending.outsider;
    pub const resumed = sending.resumed;
    pub const turned = sending.turned;
    pub const leaf = sending.leaf;

    // What the mouse does: links, files, folded steps, marked text (composer/mouse.zig)
    pub const hold = mouse_zig.hold;
    pub const openAt = mouse_zig.openAt;
    pub const link = mouse_zig.link;
    pub const file = mouse_zig.file;
    pub const unfold = mouse_zig.unfold;
    pub const takes = mouse_zig.takes;
    pub const click = mouse_zig.click;
    pub const wipe = mouse_zig.wipe;
    pub const mouse = mouse_zig.mouse;

    // Text and pictures from the clipboard (composer/pasting.zig)
    pub const pictures = pasting_zig.pictures;
    pub const clip = pasting_zig.clip;
    pub const askClip = pasting_zig.askClip;
    pub const clipped = pasting_zig.clipped;
    pub const catchUp = pasting_zig.catchUp;
    pub const pasteText = pasting_zig.pasteText;
    pub const pastePicture = pasting_zig.pastePicture;
    pub const push = pasting_zig.push;

    // The rows of the box, drawn (composer/drawing.zig)
    pub const ghost = drawing.ghost;
    pub const planning = drawing.planning;
    pub const say = drawing.say;
    pub const figures = drawing.figures;
    pub const steady = drawing.steady;
    pub const jobs = drawing.jobs;
    pub const warm = drawing.warm;
    pub const turn = drawing.turn;
    pub const drawView = drawing.drawView;
    pub const coming = drawing.coming;
    pub const heldBack = drawing.heldBack;
    pub const draw = drawing.draw;
};

/// Whether the last picture still holds, and how long the box may sleep on it. Long only after a
/// look that found nothing new: an exchange can end right behind a picture of it, or between the
/// look at what goes on and the picture.
pub const Still = struct {
    rest: bool = false, // the last picture is of a chat at rest,
    says: u64 = 0, // and this is what the rows round the line said in it
    sure: bool = false,

    /// Nothing is new: the same picture is not put together again. Else one is owed.
    pub fn holds(s: *Still, rest: bool, says: u64, new: bool) bool {
        s.sure = rest and s.rest and says == s.says and !new;
        if (!s.sure) s.rest = false;
        return s.sure;
    }

    pub fn drawn(s: *Still, rest: bool, says: u64) void {
        s.* = .{ .rest = rest, .says = says };
    }

    pub fn wait(s: *const Still, rest: bool, nap: i32, beat: i32) i32 {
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

    pub fn see(p: *Pace, tokens: usize, now: i64) void {
        if (tokens > p.shown and now - p.at < 1000) return; // (the first one too: "1 token" says nothing)
        if (tokens != p.shown or tokens == 0) p.at = now;
        p.shown = tokens;
    }
};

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

/// One thing going wrong does not end the chat. False: the user is done.
pub fn oneLine(c: *Chat, t: []const u8) !bool {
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

test "chat composer: a paste whose end comes in two parts, or never, does not hold the line" {
    const a = std.testing.allocator;
    var c: Chat = undefined;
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

test "chat composer: a click on a file's name opens the file, and one beside it does not" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const desktop = @import("../../operating_systems/desktop.zig");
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
    var pr: @import("../../agent_tools/files/project.zig").Project = undefined;
    pr.root = try std.fs.path.join(a, &.{ top, "p" });
    var k: @import("coding/coder.zig").Coder = undefined;
    k.project = &pr;
    k.home = "/nonexistent/home";
    var c: Chat = undefined;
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
    for ([_]@import("typing/keys.zig").Key{ .escape, .interrupt }) |k| {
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
    var r: @import("who_answers/remote.zig").Remote = .{ .gpa = a, .port = 0, .vision = true };
    var c: Chat = undefined;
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
    try tmp.dir.writeFile(c.io, .{ .sub_path = "my pic.png", .data = @embedFile("../../engine/vision/testdata/noise16.png") });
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
    c.coder = null;
    const b: Composer = .{ .c = &c, .dock = .{ .gpa = a, .io = std.testing.io }, .ed = .init(a, &hist), .menu = .{ .gpa = a, .io = std.testing.io }, .waiting = .{ .gpa = a } };
    const far_off: i32 = if (@import("builtin").os.tag == .windows) 500 else 10_000;
    try std.testing.expectEqual(far_off, b.nap());
}

test "chat composer: Down goes into the list under the line, Up and Esc back, and a letter is for the line" {
    const a = std.testing.allocator;
    var none: std.Io.Writer.Discarding = .init(&.{});
    var r: @import("who_answers/remote.zig").Remote = .{ .gpa = a, .port = 0, .n_ctx = 65536 };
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
    r: @import("who_answers/remote.zig").Remote,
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
    try std.testing.expect(x.shows(theme.pick ++ " Audit the site") and x.shows("Audit the codecs"));
    x.b.under.on = null;
    try std.testing.expect(!x.shows("Audit the site") and !x.b.under.all);
    try x.keys_("/subagents\r");
    try std.testing.expect(x.line().len == 0 and !x.b.waiting.any() and x.shows(theme.pick ++ " Audit the codecs") and x.shows("Audit the site"));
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
    var g: @import("coding/coder_test.zig").Rig = undefined;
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
    var g: @import("coding/coder_test.zig").Rig = undefined;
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
    const p = @import("../../operating_systems/shutdown_test.zig").Pty.open() orelse return error.SkipZigTest;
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
