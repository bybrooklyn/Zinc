//! Questions to the user in place of the line, and what waits for its turn.
const std = @import("std");
pub const term = @import("../screen/term.zig");
pub const notify = @import("../screen/notify.zig");
const title_zig = @import("../screen/title.zig");
const shorten = @import("../saved_chats/shorten.zig");
const ed_zig = @import("../typing/editor.zig");
const shutdown = @import("../../../operating_systems/shutdown.zig");
pub const Waiting = @import("../typing/waiting.zig").Waiting;
const cmds = @import("../slash_commands/commands.zig");
pub const begin = @import("../who_answers/begin.zig");
const progress = @import("../screen/progress.zig");
const hand_zig = @import("../screen/hand.zig");
const far_clip = @import("../typing/far_clip.zig");
const loop = @import("../loop.zig");
const panel_zig = @import("../screen/panel.zig");
pub const Panel = loop.Panel;
const Composer = loop.Composer;
const oneLine = loop.oneLine;
const restart_zig = @import("../restart.zig");
pub const of = Composer.of;

fn b64(a: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    const enc = std.base64.standard.Encoder;
    const buf = try a.alloc(u8, enc.calcSize(bytes.len));
    return enc.encode(buf, bytes);
}

fn lineCopy(a: std.mem.Allocator, l: ed_zig.Line) !restart_zig.LineS {
    const p = try a.alloc([]const u8, l.pastes.len);
    for (l.pastes, p) |x, *y| y.* = try a.dupe(u8, x);
    return .{ .shown = try a.dupe(u8, l.shown), .pastes = p, .ours = l.ours };
}

fn lineOwn(a: std.mem.Allocator, l: restart_zig.LineS) !ed_zig.Line {
    const p = try a.alloc([]u8, l.pastes.len);
    for (l.pastes, p) |x, *y| y.* = try a.dupe(u8, x);
    return .{ .shown = try a.dupe(u8, l.shown), .pastes = p, .ours = l.ours };
}

/// /restart's snapshot, under the dock's lock: the line with its cursor, what
/// waits (and the one being changed in it), the put-away draft, the own
/// screen's text and the terminal's settings.
pub fn snapState(ctx: *anyopaque, a: std.mem.Allocator, out: *restart_zig.Snap) anyerror!bool {
    const b = of(ctx);
    b.dock.lock();
    defer b.dock.unlock();
    if (b.panel != null) {
        out.panel = true;
        return true;
    }
    out.typed = try lineCopy(a, .{ .shown = b.ed.buf.items, .pastes = b.ed.pastes.items });
    out.typed_cur = b.ed.cur;
    var q: std.ArrayList(restart_zig.LineS) = .empty;
    var open_idx: i64 = -1;
    for (b.waiting.items.items) |x| if (x.what == .line) {
        if (b.waiting.open == x.id) open_idx = @intCast(q.items.len);
        try q.append(a, try lineCopy(a, x.what.line));
    };
    out.queue = q.items;
    out.open_idx = open_idx;
    out.queue_held = b.waiting.held;
    if (b.waiting.draft) |d| out.draft = try lineCopy(a, d);
    if (b.kept) |l| out.kept = try lineCopy(a, l);
    var nc: std.ArrayList([]const u8) = .empty;
    for (b.now_cmds.items) |s| try nc.append(a, try a.dupe(u8, s));
    out.now_cmds = nc.items;
    if (b.dock.scr) |*x| {
        out.screen_b64 = try b64(a, x.b.items);
        out.screen_style_b64 = try b64(a, x.style.items);
        out.screen_width = x.width;
        var rows: std.ArrayList(restart_zig.RowS) = .empty;
        for (x.rows.items) |r| try rows.append(a, .{ .line = r.line, .from = r.from, .to = r.to });
        out.screen_rows = rows.items;
    }
    if (b.tty) |r| {
        if (comptime @import("builtin").os.tag != .windows) {
            out.termios_b64 = try b64(a, std.mem.asBytes(&r.saved));
            out.termios_raw_b64 = try b64(a, std.mem.asBytes(&r.raw));
        }
    }
    return true;
}

/// The snapshot back into a fresh box (loop.zig, after a restart's exec).
pub fn restoreSnap(b: *Composer, s: *const restart_zig.Snap) !void {
    const gpa = b.c.gpa;
    b.dock.lock();
    defer b.dock.unlock();
    for (s.queue) |l| try b.push(.{ .line = try lineOwn(gpa, l) });
    if (s.open_idx >= 0) {
        var n: usize = 0;
        for (b.waiting.items.items) |x| if (x.what == .line) {
            if (n == @as(usize, @intCast(s.open_idx))) {
                b.waiting.open = x.id;
                break;
            }
            n += 1;
        };
    }
    if (s.draft) |d| b.waiting.draft = try lineOwn(gpa, d);
    b.waiting.held = s.queue_held;
    if (s.kept) |k| b.kept = try lineOwn(gpa, k);
    for (s.now_cmds) |t| try b.now_cmds.append(gpa, try gpa.dupe(u8, t));
    b.ed.lay(try lineOwn(gpa, s.typed));
    b.ed.cur = @min(s.typed_cur, b.ed.buf.items.len);
}

/// The box's thread stands still (a restart's last snapshot, then the exec).
pub fn freeze(ctx: *anyopaque, on: bool) void {
    of(ctx).frozen.store(on, .release);
    if (on) term.ring(); // wake its read, so it sees the freeze at once
}

/// The server reads what stands before the next message, unless that is here already.
pub fn ahead(b: *Composer) void {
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
pub fn room(b: *Composer) void {
    if (b.c.leave.now()) return;
    _ = @import("../saved_chats/trim.zig").run(b.c, @import("../saved_chats/trim.zig").idle) catch false; // read again before the next message (ahead)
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
pub fn job(b: *Composer) !void {
    const c = b.c;
    const k = c.coder orelse return;
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    if (k.jobs) |s| while (s.stray()) |j| {
        j.said = true;
        try c.note("Job {d} of the chat before is over: {s} ({s})", .{ j.id, j.name, (try @import("../coding/coder.zig").ended(ar.allocator(), j))[0] });
    };
    try @import("../permissions/new_dirs.zig").look(c);
    const t = try k.news(ar.allocator());
    if (t.len == 0) return;
    try c.pasted.note(c.gpa, &.{t}); // a program's words, not the user's
    try c.note("{s}", .{@import("../convo.zig").jobLine(t)});
    _ = try oneLine(c, t);
    c.diag.flush(c.gpa, &b.dock.w, c.disp.color);
    b.room();
    b.ahead();
}

/// What /superverify found while nobody typed: tried, and what is shown to be so starts a turn.
pub fn audit(b: *Composer) !void {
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
    _ = try @import("../permissions/audit_run.zig").deliver(c, true, &t);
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

pub fn wanted(ctx: *anyopaque) bool {
    const b = of(ctx);
    b.dock.lock();
    defer b.dock.unlock();
    return b.eof or b.waiting.any();
}

/// Nothing goes on and nothing waits: what ended or was found meanwhile is taken up.
pub fn owed(b: *Composer) void {
    if (b.busy or b.tidy or b.panel != null or b.waiting.items.items.len > 0) return;
    if (b.jobs()) |s| if (s.news() != null or s.stray() != null) return b.push(.job) catch {};
    if (b.ed.line().len == 0 and b.c.audit.ready(b.c.io)) b.push(.audit) catch {};
}

/// The user wants the chat, or is writing to it: what /superverify tries by itself waits.
pub fn taken(ctx: *anyopaque) bool {
    const b = of(ctx);
    b.dock.lock();
    defer b.dock.unlock();
    return b.eof or b.waiting.any() or b.ed.line().len > 0;
}

/// What may come after a command by now, for the menu.
pub fn offer(b: *Composer) void {
    const new = @import("../typing/offers.zig").Offers.of(b.c);
    b.dock.lock();
    defer b.dock.unlock();
    b.menu.offer(new);
}

/// The next line; null: the user is done.
pub fn next(b: *Composer) ?Waiting.What {
    b.dock.lock();
    defer b.dock.unlock();
    b.busy = false;
    if (b.c.refill) |s| { // a message to be changed and sent again
        if (b.ed.line().len > 0 and b.kept == null) b.kept = b.ed.lift() catch null; // (a draft that has just come back)
        if (b.ed.line().len == 0) b.ed.setLine(s) catch {} else { // line and put-away draft both stand: the message goes into the line, after what is there
            b.ed.cur = b.ed.line().len;
            if (b.ed.line()[b.ed.line().len - 1] != '\n') b.ed.insert("\n") catch {};
            b.ed.insert(s) catch {};
        }
        b.c.gpa.free(s);
        b.c.refill = null;
    }
    b.stop.store(shutdown.requested(), .release);
    while (!b.c.leave.now()) {
        if (popWait(b)) |x| return x;
        // Nothing to take, and nothing running: a model that stands, a job that ended or a
        // finding that is ready must not wait for a key to wake the box (job, audit above).
        // What ends an edit is signalled where it happens; this is the look before waiting,
        // so no path that frees what waits can leave it here with nothing running.
        if (begin.now.load(.acquire)) |g| if (!g.told and g.state.load(.acquire) != .loads) {
            g.told = true;
            b.push(.stands) catch {};
        };
        b.owed();
        if (popWait(b)) |x| return x;
        if (b.eof) return null;
        b.cond.waitUncancelable(b.c.io, &b.dock.mu);
    }
    return null;
}

/// The next thing that may go now, under the dock's lock; null: none, or the one that waits is
/// being changed, and is held until its edit ends (Enter keeps it, Esc leaves it as it was).
fn popWait(b: *Composer) ?Waiting.What {
    const x = b.waiting.popBut(begin.holds(b.c)) orelse return null;
    if (x == .line) b.reads = false;
    if (x == .line) b.c.audit.held = false;
    b.busy = true;
    b.since = term.nowMs();
    b.quiet = b.since;
    b.asked = x == .line and cmds.parse(x.line.shown) == null;
    return x;
}

/// Ctrl+C or Esc since the exchange began.
pub fn stopped(ctx: *anyopaque) bool {
    return of(ctx).stop.load(.acquire);
}

/// A message finished while the exchange runs, for its next step.
pub fn take(ctx: *anyopaque) ?ed_zig.Line {
    const b = of(ctx);
    b.dock.lock();
    defer b.dock.unlock();
    return b.waiting.take();
}

/// Typed or queued text stands (restart.zig asks, before taking the chat away).
pub fn held(ctx: *anyopaque) bool {
    const b = of(ctx);
    b.dock.lock();
    defer b.dock.unlock();
    return b.ed.line().len > 0 or b.kept != null or b.waiting.any() or b.now_cmds.items.len > 0 or b.panel != null;
}

/// A command that only shows or sets, finished while the exchange ran, for its next step.
/// Owned by the caller (applyNow in chat/sending.zig).
pub fn takeNow(ctx: *anyopaque) ?[]u8 {
    const b = of(ctx);
    b.dock.lock();
    defer b.dock.unlock();
    if (b.now_cmds.items.len == 0) return null;
    return b.now_cmds.orderedRemove(0);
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
pub fn ask(ctx: *anyopaque, p: *Panel) void {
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

pub fn raw(ctx: *anyopaque, s: []const u8) void {
    const b = of(ctx);
    b.dock.lock();
    defer b.dock.unlock();
    b.dock.raw(s);
}

/// What goes on: for the title of the window, and at the end of a long turn for the desktop.
pub fn told(ctx: *anyopaque, s: title_zig.State, answer: []const u8) void {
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
pub fn titled(b: *Composer) void {
    var buf: [420]u8 = undefined;
    if (b.title.news(&buf)) |s| b.dock.raw(s);
    b.barred(term.nowMs());
}

/// The terminal's own bar, with the dock's lock held.
pub fn barred(b: *Composer, now: i64) void {
    const g = &b.glide;
    const look: progress.Look = if (b.title.state == .waiting) .waits else if (g.on) (if (g.of > 0 and g.stage.len == 0) .{ .share = @intFromFloat(std.math.clamp(100 * g.at / g.of, 0, 100)) } else .moves) else if (b.title.state == .working) .moves else if (b.bar.trouble) .failed else .none;
    var buf: [32]u8 = undefined;
    if (b.bar.news(&buf, look, now)) |s| b.dock.raw(s);
}

/// What only some terminals do, on or off.
pub fn extras(b: *const Composer, buf: *[96]u8, on: bool) []const u8 {
    return std.fmt.bufPrint(buf, "{s}{s}{s}", .{
        if (b.bar.on and !on) progress.leave else "",
        if (!b.hand.on) "" else if (on) hand_zig.on else hand_zig.off,
        if (!b.clips.on) "" else if (on and b.clips.events) far_clip.events_on else far_clip.events_off,
    }) catch unreachable;
}

/// Another program has the terminal (`to`), or we have it again. With the dock's lock held.
pub fn extra(b: *Composer, to: bool) void {
    var buf: [96]u8 = undefined;
    b.dock.raw(b.extras(&buf, !to));
    b.hand.is = false;
    b.bar.lost();
    if (to) return;
    b.title.lost();
    b.titled();
}
