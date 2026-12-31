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
pub const Panel = loop.Panel;
const Composer = loop.Composer;
const oneLine = loop.oneLine;
pub const of = Composer.of;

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
    if (go) shorten.run(b.c, "", .{ .ctx = b, .f = wanted }) catch {};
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

pub fn wanted(ctx: *anyopaque) bool {
    const b = of(ctx);
    b.dock.lock();
    defer b.dock.unlock();
    return b.eof or b.waiting.any();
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
        if (b.ed.line().len == 0) b.ed.setLine(s) catch {};
        b.c.gpa.free(s);
        b.c.refill = null;
    }
    b.stop.store(shutdown.requested(), .release);
    while (!b.c.leave.now()) {
        if (b.waiting.popBut(begin.holds(b.c))) |x| {
            if (x == .line) b.reads = false;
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
    term.ring(); // (it stands there at once)
    defer {
        b.panel = null;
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
