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
pub const History = ed_zig.History;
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
const remote_ctl = @import("permissions/remote_ctl.zig");
const remote_srv = @import("permissions/remote_srv.zig");
const remote_auth = @import("permissions/remote_auth.zig");
const events = @import("events.zig");
const questions = @import("composer/questions.zig");
const reading_zig = @import("composer/reading.zig");
const views = @import("composer/views.zig");
const keys_zig = @import("composer/keys.zig");
const sending = @import("composer/sending.zig");
const mouse_zig = @import("composer/mouse.zig");
const pasting_zig = @import("composer/pasting.zig");
const drawing = @import("composer/drawing.zig");
const restart_zig = @import("restart.zig");

pub fn oneShot(c: *Chat, msg: []const u8) !u8 {
    // `zn -p "/recon ..."` and `zn -p "/feedback ..."`: typed commands that are tasks of their own
    const recon = std.mem.eql(u8, msg, "/recon") or std.mem.startsWith(u8, msg, "/recon ");
    const feedback = std.mem.eql(u8, msg, "/feedback") or std.mem.startsWith(u8, msg, "/feedback ");
    const sent = if (recon) @import("slash_commands/recon.zig").run(c, std.mem.trim(u8, msg["/recon".len..], " \n")) else if (feedback) @import("slash_commands/feedback.zig").run(c, std.mem.trim(u8, msg["/feedback".len..], " \n")) else c.sendSkill(msg);
    sent catch |e| {
        if (e == error.ReplyFailed) return 1;
        return e;
    };
    return 0;
}

fn b64decode(a: std.mem.Allocator, s: []const u8) ?[]u8 {
    const dec = std.base64.standard.Decoder;
    const buf = a.alloc(u8, dec.calcSizeForSlice(s) catch return null) catch return null;
    dec.decode(buf, s) catch return null;
    return buf;
}

/// A restart's saved terminal settings (restart.zig), as the Raw that tracks them.
fn termiosOf(a: std.mem.Allocator, s: []const u8) ?shutdown.TermState {
    if (comptime @import("builtin").os.tag == .windows) return null;
    const bytes = b64decode(a, s) orelse return null;
    var t: shutdown.TermState = undefined;
    if (bytes.len != @sizeOf(shutdown.TermState)) return null;
    @memcpy(std.mem.asBytes(&t), bytes);
    return t;
}

pub fn interactive(c: *Chat, hist_path: []const u8) !void {
    var installed = false;
    defer if (installed) shutdown.uninstall();
    var hist = History.init(c.gpa, 1000);
    defer hist.deinit();
    if (c.host_child) return hosted(c, &hist);
    c.typed = true; // a person at this terminal types here; `hosted` and -p never set it
    restart_zig.begin(c); // the program as it stands now, for the once-only word later
    if (c.coder) |k| hist.folder = k.project.root;
    hist.open(c.io, hist_path);
    // the box needs cursor movement, not colours
    if (!term.editable(0) or !term.editable(1)) {
        try c.banner();
        return cooked(c, &hist);
    }
    const out = c.disp.out;
    var raw = (blk: {
        // a restart kept the terminal raw, with its saved settings handed over
        if (restart_zig.handed) |h| if (h.snap.termios_b64.len > 0 and h.snap.termios_raw_b64.len > 0) {
            const saved = termiosOf(c.gpa, h.snap.termios_b64) orelse break :blk null;
            const raw_ = termiosOf(c.gpa, h.snap.termios_raw_b64) orelse break :blk null;
            break :blk term.Raw.adopt(0, out, saved, raw_) catch null;
        };
        break :blk null;
    }) orelse term.Raw.enter(0, out) catch {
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
        const line = c.attached.restored(ar.allocator(), c.leave.line, c.eng.media()) catch c.leave.line;
        for ([_][]const u8{ "\x1b[201~", line, "\x1b[200~" }) |s| b.early.insertSlice(c.gpa, 0, s) catch {};
    }
    if (c.eng == .remote) b.btw = .{ .gpa = c.gpa, .io = c.io, .remote = c.eng.remote.* };
    const own = c.own_screen and @import("builtin").os.tag != .windows;
    if (own) {
        // a restart kept this screen standing: its text is ours again, not drawn anew
        var seeded = false;
        if (restart_zig.handed) |h| if (h.snap.screen_b64.len > 0) {
            if (b64decode(c.gpa, h.snap.screen_b64)) |bytes| {
                var scr: screen.Screen = .{ .gpa = c.gpa, .th = &b.theme, .width = h.snap.screen_width };
                scr.b = .fromOwnedSlice(bytes);
                if (b64decode(c.gpa, h.snap.screen_style_b64)) |style| scr.style = .fromOwnedSlice(style);
                for (h.snap.screen_rows) |r| scr.rows.append(c.gpa, .{ .line = r.line, .from = r.from, .to = r.to }) catch {};
                b.dock.scr = scr;
                seeded = true;
            }
        };
        if (!seeded) b.dock.scr = .{ .gpa = c.gpa, .th = &b.theme };
    }
    if (c.seamless) {
        b.dock.adopted = true;
        if (restart_zig.handed) |h| b.restoreSnap(&h.snap) catch {}; // typed, queued, put away
    }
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
    c.now_cmd = .{ .ctx = &b, .f = Composer.takeNow };
    c.held = .{ .ctx = &b, .f = Composer.held };
    c.restart_snap = .{ .ctx = &b, .f = Composer.snapState };
    c.restart_freeze = .{ .ctx = &b, .f = Composer.freeze };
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
        c.now_cmd = null;
        c.held = null;
        c.restart_snap = null;
        c.restart_freeze = null;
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
    if (!c.seamless and (c.convo.msgs.items.len > 0 or c.returns.len > 0)) try @import("saved_chats/replay.zig").all(c);
    if (!c.seamless) try saidBefore(c);
    b.dock.hold(false);
    if (c.asks) try b.waiting.push(.{ .line = .{ .shown = try c.gpa.dupe(u8, "/model zinc") } }); // (it asks before it starts anything)
    if (c.first.len > 0) try b.waiting.push(.{ .line = .{ .shown = try c.gpa.dupe(u8, c.first), .ours = c.first_ours } });
    if (c.then.len > 0) try b.waiting.push(.{ .line = .{ .shown = try c.gpa.dupe(u8, c.then), .ours = c.then_ours } });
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
    if (comptime @import("builtin").os.tag != .windows) if (restart_zig.handed) |h| if (h.remote) |rs| {
        // /remote crossed the exec: its sockets, secret, sign-ins and events are ours
        var auth: remote_auth.Auth = .{ .secret = @splat(0), .last_step = rs.last_step, .wrong = rs.wrong, .locked_until = rs.locked_until, .next_lock_s = rs.next_lock_s };
        _ = remote_auth.base32Decode(&auth.secret, rs.secret);
        for (rs.sessions) |s| {
            if (s.token.len != 64) continue;
            for (&auth.sessions) |*slot| if (!slot.active) {
                @memcpy(&slot.token, s.token[0..64]);
                slot.until = s.until;
                slot.active = true;
                break;
            };
        }
        var kept: std.ArrayList(events.Event) = .empty;
        defer kept.deinit(c.gpa);
        for (rs.events) |e| kept.append(c.gpa, .{ .seq = e.seq, .kind = e.kind, .data = e.data }) catch {};
        const listeners: []std.c.fd_t = c.gpa.alloc(std.c.fd_t, rs.listeners.len) catch &.{};
        if (listeners.len == rs.listeners.len) {
            for (rs.listeners, listeners) |f, *x| {
                x.* = f;
                _ = std.c.fcntl(f, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
            }
            const bound: [][4]u8 = c.gpa.alloc([4]u8, rs.bound.len) catch &.{};
            for (rs.bound, bound) |ad, *x| x.* = ad;
            ctl.adopt(c, auth, kept.items, rs.events_last, listeners, bound, rs.port) catch |e| c.note("/remote could not be taken over ({s}). It is off here; /remote on starts it again.", .{@errorName(e)}) catch {};
        }
    };
    ctl.atStart(c); // chat.remote: on, off, or asked once here (never in -p, a pipe, or a test)
    if (c.go_on_at_start) { // a restart interrupted this reply: it carries on by itself
        c.go_on_at_start = false;
        c.work(null) catch |e| if (e != error.ReplyFailed) return e else {
            c.broke = true;
            try b.giveBack(false);
        };
    }
    work: while (blk: {
        _ = try c.applyNow(); // (what was set while the last turn ran, taken now that nothing runs)
        b.offer();
        break :blk b.next();
    }) |item| switch (item) {
        .expand => c.disp.expandLast() catch |e| try c.fail("That could not be opened again ({s}). Press Ctrl+O again, or ask in words.", .{@errorName(e)}),
        .line => |line| {
            defer line.deinit(c.gpa);
            const full = try line.full(c.gpa);
            defer c.gpa.free(full);
            try c.pasted.note(c.gpa, line.pastes);
            if (!line.ours) { // ours is not shown as if typed, nor heard for the title
                try c.disp.sent(line.shown);
                c.disp.keep(.{ .text = full, .as = line.shown, .mine = true, .when = std.Io.Clock.real.now(c.io).toMilliseconds() });
                b.title.heard(line.shown);
            }
            c.broke = false;
            if (!try oneLineAs(c, full, line.ours)) break :work;
            try restart_zig.check(c); // between turns, once
            if (c.broke) try b.giveBack(false);
            b.title.heard(""); // (a command: what begins next is not about it)
            if (c.convo.msgs.items.len == 0) b.cleared();
            try c.unsaved();
            c.diag.flush(c.gpa, &b.dock.w, c.disp.color);
            b.room();
            b.ahead();
        },
        .wake => b.ahead(),
        .job => {
            c.broke = false;
            try b.job();
            if (c.broke) try b.giveBack(false); // as after a line: what waits was for its answer
        },
        .audit => {
            c.broke = false;
            try b.audit();
            if (c.broke) try b.giveBack(false);
        },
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
    frozen: std.atomic.Value(bool) = .init(false), // a restart froze this thread for its last snapshot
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
    big: ?Big = null, // a picture shown large in the chat's place, until a click or Esc
    slide: Slide = .{ .each = 3 }, // scrolling on its way,
    slides: enum { text, end, panel, menu } = .text, // and of what: the text (to its end), or the mark in a list
    slid_at: i64 = 0,
    kept: ?ed_zig.Line = null, // a draft that is put away (stash)
    now_cmds: std.ArrayList([]u8) = .empty, // commands taken at the next step, not queued (beside.zig `next`, and a `now` that could not start)
    now_th: ?std.Thread = null, // a `now` command running at once on its own thread (composer/sending.zig spawnNow)
    now_done: std.atomic.Value(bool) = .init(true),
    now_line: []u8 = &.{}, // that command as typed, freed when the next one starts or the box goes
    uses: @import("typing/uses.zig").Uses = .{ .ar = .init(std.heap.page_allocator) },
    tty: ?*term.Raw = null,
    drawn: Panel.Drawn = .{}, // the question as it stands
    far: bool = false, // the screen is on another computer
    from: ?screen.Spot = null, // where the mouse button went down
    line_from: ?usize = null, // ... in the line: the byte it went down on, for a drag over what is typed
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

    /// A picture shown large (mouse.zig): its own sheet over the chat, under a new id.
    pub const Big = struct {
        sheet: *@import("screen/dock.zig").Sheet,
        id: u24, // the large one's, in the terminal's memory
        cols: usize,
        rows: usize,
    };

    pub fn deinit(b: *Composer) void {
        sending.settleNow(b); // (it writes the chat: nothing of it outlives the box)
        b.c.gpa.free(b.now_line);
        if (b.big) |x| { // (nothing is drawn any more here: the sheet just goes)
            if (b.dock.over == x.sheet) b.dock.over = null;
            x.sheet.deinit();
            b.c.gpa.destroy(x.sheet);
            b.big = null;
        }
        if (b.view) |l| if (l.one == null) l.pane.destroy();
        b.start.deinit(b.c.io);
        b.waiting.deinit();
        if (b.btw) |*x| x.deinit();
        b.menu.deinit();
        b.uses.deinit();
        if (b.kept) |l| l.deinit(b.c.gpa);
        for (b.now_cmds.items) |s| b.c.gpa.free(s);
        b.now_cmds.deinit(b.c.gpa);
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
    pub const audit = questions.audit;
    pub const owed = questions.owed;
    pub const taken = questions.taken;
    pub const Standing = questions.Standing;
    pub const remotePush = questions.remotePush;
    pub const remoteStop = questions.remoteStop;
    pub const standing = questions.standing;
    pub const remoteAnswer = questions.remoteAnswer;
    const wanted = questions.wanted;
    pub const offer = questions.offer;
    pub const next = questions.next;
    pub const stopped = questions.stopped;
    pub const take = questions.take;
    pub const takeNow = questions.takeNow;
    pub const held = questions.held;
    pub const snapState = questions.snapState;
    pub const restoreSnap = questions.restoreSnap;
    pub const freeze = questions.freeze;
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
    pub const unsent = reading_zig.unsent;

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
    pub const settleNow = sending.settleNow;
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
    pub const openBig = mouse_zig.openBig;
    pub const closeBig = mouse_zig.closeBig;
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

/// The tokens as they are shown: another count once a second, with the time beside it. A number that
/// runs all the while draws the eye away from the text.
pub const Pace = struct {
    shown: usize = 0,
    at: i64 = 0,

    pub fn see(p: *Pace, tokens: usize, now: i64) void {
        if (tokens > p.shown and now - p.at < 1000) return; // (the first one too: "1 token" says nothing)
        if (tokens != p.shown or tokens == 0) p.at = now;
        p.shown = tokens;
    }
};

/// One thing going wrong does not end the chat. False: the user is done.
pub fn oneLine(c: *Chat, t: []const u8) !bool {
    return oneLineAs(c, t, false);
}

fn oneLineAs(c: *Chat, t: []const u8, ours: bool) !bool {
    return (if (ours) c.lineOurs(t) else c.line(t)) catch |e| {
        if (e == error.WriteFailed) return e;
        var b: [160]u8 = undefined;
        const msg = if (e == error.ConnectionRefused) "Zinc's server does not answer. !zn status shows its state." else std.fmt.bufPrint(&b, "That did not work ({s}). Say it in other words, or /retry tries again.", .{@errorName(e)}) catch "That did not work. Say it in other words, or /retry tries again.";
        try c.fail("{s}", .{msg});
        return true;
    };
}

fn saidBefore(c: *Chat) !void {
    var l = std.mem.tokenizeScalar(u8, c.before, '\n');
    while (l.next()) |x| try c.note("{s}", .{x});
}

/// `zn host`'s child: the same chat, with no terminal. A minimal Composer (no key
/// thread, a dock that goes nowhere) holds the remote queue and the standing panel;
/// this thread takes lines from it like `interactive` does. The remote server runs
/// on loopback only, with an ephemeral secret from the environment (the host made
/// it, and signs in with it): the stored /remote secret is neither read nor shown.
/// The chosen model is not asked about again: `ask` becomes `now`.
pub fn hosted(c: *Chat, hist: *History) !void {
    const libc = @import("../../operating_systems/pc.zig").c;
    var b: Composer = .{ .c = c, .dock = .{ .gpa = c.gpa, .io = c.io, .fd = -1, .color = false }, .ed = .init(c.gpa, hist), .menu = .{ .gpa = c.gpa, .io = c.io, .skills = c.skills.menu, .flat = if (c.coder) |k| k.ground != null else false }, .waiting = .{ .gpa = c.gpa } };
    defer b.deinit();
    const env_secret = libc.getenv("ZINC_HOST_SECRET") orelse {
        try c.log.writeAll("zn host child: ZINC_HOST_SECRET is not set; only `zn host` starts this chat\n");
        return error.AccessDenied;
    };
    var secret: [remote_auth.secret_len]u8 = undefined;
    const decoded = remote_auth.base32Decode(&secret, std.mem.span(env_secret)) orelse {
        try c.log.writeAll("zn host child: ZINC_HOST_SECRET is not a secret\n");
        return error.AccessDenied;
    };
    if (decoded.len != remote_auth.secret_len) {
        try c.log.writeAll("zn host child: ZINC_HOST_SECRET is not a secret\n");
        return error.AccessDenied;
    }
    const auth = try c.gpa.create(remote_auth.Auth);
    auth.* = .{ .secret = secret };
    std.crypto.secureZero(u8, &secret); // the heap copy above is the one that stays
    @import("../../operating_systems/child.zig").empty(@ptrCast(@constCast(libc.environ)), "ZINC_HOST_SECRET"); // (Windows declares it const)
    // and out of the environment: commands this chat runs must not inherit it
    const log = try c.gpa.create(events.Log);
    log.* = .{ .gpa = c.gpa, .io = c.io };
    const tee = try c.gpa.create(events.Tee);
    tee.* = .{ .log = log, .to = c.to orelse c.disp.sink() };
    const was_to = c.to;
    c.to = tee.sink();
    c.tee = tee;
    c.disp.panel = .{ .ctx = &b, .f = Composer.ask }; // questions stand here, for the web page
    c.disp.poll = .{ .ctx = &b, .f = Composer.stopped };
    c.steer = .{ .ctx = &b, .f = Composer.take };
    const srv = remote_srv.Server.start(.{ .gpa = c.gpa, .io = c.io, .auth = auth, .log = log, .chat = remote_srv.forComposer(&b), .addrs = &.{.{ 127, 0, 0, 1 }} }) catch |e| {
        c.to = was_to;
        c.tee = null;
        tee.deinit();
        c.gpa.destroy(tee);
        log.close();
        log.deinit();
        c.gpa.destroy(log);
        std.crypto.secureZero(u8, &auth.secret);
        c.gpa.destroy(auth);
        return e;
    };
    defer {
        srv.stop();
        srv.deinit();
        c.to = was_to;
        c.tee = null;
        c.disp.panel = null;
        c.disp.poll = null;
        c.steer = null;
        tee.deinit();
        c.gpa.destroy(tee);
        log.close();
        log.deinit();
        c.gpa.destroy(log);
        std.crypto.secureZero(u8, &auth.secret);
        c.gpa.destroy(auth);
    }
    // what quietly() said before the chat stood, as events (no banner here)
    var before_lines = std.mem.splitScalar(u8, c.before, '\n');
    while (before_lines.next()) |line| if (line.len > 0) tee.note(line) catch {};
    try c.log.print("ZN_HOST_PORT {d}\n", .{srv.port});
    try c.log.flush();

    const Watch = struct {
        fn run(x: *Composer) void {
            while (!x.quit.load(.acquire)) {
                if (shutdown.requested()) {
                    x.dock.lock();
                    x.eof = true;
                    x.cond.signal(x.c.io);
                    x.dock.unlock();
                    return;
                }
                if (begin.now.load(.acquire)) |g| if (!g.told and g.state.load(.acquire) != .loads) {
                    g.told = true;
                    x.dock.lock();
                    x.push(.stands) catch {};
                    x.dock.unlock();
                };
                x.dock.lock();
                x.owed();
                x.dock.unlock();
                std.Io.sleep(x.c.io, .fromMilliseconds(50), .awake) catch return;
            }
        }
    };
    const watch = std.Thread.spawn(.{}, Watch.run, .{&b}) catch null;
    defer {
        b.quit.store(true, .release);
        if (watch) |t| t.join();
    }
    if (c.own_start == .ask) c.own_start = .now;
    if (c.own_start == .now) try begin.first(c, .now);
    work: while (b.next()) |item| switch (item) {
        .expand => {},
        .line => |line| {
            defer line.deinit(c.gpa);
            const full = try line.full(c.gpa);
            defer c.gpa.free(full);
            c.broke = false;
            if (!try oneLine(c, full)) break :work;
            try c.unsaved();
        },
        .wake => {},
        .job => try b.job(),
        .audit => try b.audit(),
        .stands => {
            // back: the model will not come. Lines stay queued (there is no editor
            // line to put them back into); the next one is tried and says why not.
            if (try begin.over(c) != .back) b.ahead();
        },
    };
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
    restart_zig.begin(c);
    c.typed = std.Io.File.stdin().isTty(c.io) catch false; // (a pipe is not somebody typing)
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
    if (!c.seamless) try saidBefore(c);
    try begin.plainly(c, c.own_start);
    if (c.first.len > 0 and !try oneLineAs(c, c.first, c.first_ours)) return;
    if (c.then.len > 0 and !try oneLineAs(c, c.then, c.then_ours)) return;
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
        try restart_zig.check(c);
    }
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

test {
    _ = @import("loop_test.zig");
}
