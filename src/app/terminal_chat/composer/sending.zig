//! A line that was sent: a message, a command, or something that waits.
const std = @import("std");
pub const term = @import("../screen/term.zig");
pub const Pane = @import("../screen/pane.zig").Pane;
const btw_zig = @import("../slash_commands/btw.zig");
const beside = @import("../slash_commands/beside.zig");
pub const theme = @import("../screen/theme.zig");
const screen = @import("../screen/screen.zig");
pub const Waiting = @import("../typing/waiting.zig").Waiting;
const cmds = @import("../slash_commands/commands.zig");
pub const text = @import("../screen/text.zig");
const outside = @import("../typing/outside.zig");
pub const begin = @import("../who_answers/begin.zig");
const at_mouse = @import("../typing/at_mouse.zig");
const loop = @import("../loop.zig");
const Composer = loop.Composer;
pub const of = Composer.of;

/// Enter: the line goes to the chat. False: it held nothing, or was a message that waits already.
pub fn submit(b: *Composer) !bool {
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
pub fn stash(b: *Composer) !void {
    if (b.waiting.open != null) return b.say("first enter or esc: this message waits already");
    const old = b.kept;
    b.kept = if (b.ed.line().len > 0) try b.ed.lift() else null;
    if (old) |l| b.ed.lay(l);
}

/// Something was sent: what was put away is in the line again.
pub fn unstash(b: *Composer) void {
    if (b.ed.line().len > 0) return;
    b.ed.lay(b.kept orelse return);
    b.kept = null;
}

/// While Zinc works: what a command has to tell shows now, over the line, what only shows or
/// sets runs at once on its own thread (spawnNow, beside.zig `when`), and /exit ends the
/// chat after this step (Ctrl+D at once). The other commands wait. A skill's name and a task
/// command are messages, never commands here, whatever they are called (commands.zig `line`).
pub fn atOnce(b: *Composer, t: []const u8) !bool {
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
    if (cmd == .restart) {
        if (b.c.isMessage(t)) return false;
        // (/restart takes over the moment Enter is pressed, not at the next step: it is
        // queued for the chat's thread, which execs between steps, and the running
        // stream (or call) is stopped now, so that thread is free at once. The reply
        // it stopped is not kept as an answer: it carries on after the exec.)
        _ = try nowCmd(b, t);
        // With no new program on disk there is nothing to take over: the work goes on,
        // and the queued command only says so at the next step.
        if (b.panel == null and @import("../restart.zig").replaced(b.c)) {
            b.c.restart_pending.store(true, .release);
            b.halt();
        }
        return true;
    }
    return switch (beside.when(cmd)) {
        .wait => false,
        .word => if (b.c.isMessage(t)) false else if (try wordNow(b, t, cmd)) true else nowCmd(b, t), // (no still to tell from: at the next step)
        .now => if (b.c.isMessage(t)) false else spawnNow(b, t),
        .next => if (b.c.isMessage(t)) false else nowCmd(b, t),
    };
}

/// What a command has to tell, over the line, from the still. False: there is no beside box,
/// or no still was taken (Zinc's own model keeps none), so it is taken at the next step.
fn wordNow(b: *Composer, t: []const u8, cmd: cmds.Cmd) !bool {
    const x = if (b.btw) |*x| x else return false;
    const s = b.c.still orelse return false;
    if (!beside.tells(cmd) or !s.there.load(.acquire)) return false;
    b.ed.reset();
    try x.tell(t, s, .{ .width = b.dock.cols -| 2, .color = b.dock.color, .th = &b.theme });
    return true;
}

/// A command that only shows or sets, typed while Zinc works: it runs at once, the moment
/// Enter is pressed, on its own thread against the chat (repl.zig runNow), never queued
/// behind the work and never stopping it. This thread holds the dock's lock, which the
/// command's own notes need, so it cannot run here; /remote's secret and QR go to the real
/// log from that thread, where panels are not opened (`next` keeps those). One at a time:
/// Enter while one still runs queues this one for the next step instead (nowCmd), so two
/// never write the chat at once and order stands. True: it was taken. False is not used:
/// a thread that cannot start queues it (nowCmd).
fn spawnNow(b: *Composer, t: []const u8) !bool {
    if (b.now_th) |th| {
        if (!b.now_done.load(.acquire)) return nowCmd(b, t); // (still running: no second writer)
        th.join();
        b.now_th = null;
    }
    b.c.gpa.free(b.now_line);
    b.now_line = try b.c.gpa.dupe(u8, t);
    b.now_done.store(false, .release);
    b.now_th = std.Thread.spawn(.{}, nowRun, .{b}) catch {
        b.c.gpa.free(b.now_line);
        b.now_line = &.{};
        return nowCmd(b, t); // (no thread: at the next step, as before)
    };
    b.ed.reset();
    return true;
}

fn nowRun(b: *Composer) void {
    defer b.now_done.store(true, .release);
    const cmd = cmds.parse(b.now_line) orelse return;
    b.c.runNow(cmd) catch |e| {
        b.c.fail("That was not applied ({s}). Type it again once nothing runs, or leave it.", .{@errorName(e)}) catch {};
    };
}

/// Wait for a command running at once to be over. For deinit and tests; never called with
/// the dock's lock held, which that command's notes wait for.
pub fn settleNow(b: *Composer) void {
    if (b.now_th) |th| {
        th.join();
        b.now_th = null;
    }
}

/// A command that only shows or sets, while Zinc works, taken at the next step instead of
/// queued behind the work. The chat's thread takes it there (chat/sending.zig applyNow), so
/// a changed model or effort counts from the next request and the running one is never broken.
fn nowCmd(b: *Composer, t: []const u8) !bool {
    try b.now_cmds.append(b.c.gpa, try b.c.gpa.dupe(u8, t));
    b.ed.reset();
    b.cond.signal(b.c.io); // (a panel it opens may be what the chat thread waits for)
    return true;
}

/// A message that waits for the model is in the line again, and what stood there is put away.
/// At rest that is Esc and Ctrl+C, while the model comes up or before the next one is taken.
pub fn takeBack(b: *Composer) bool {
    if (b.waiting.open != null) return false;
    var mb: [Waiting.shown][]const u8 = undefined;
    if (b.waiting.messages(&mb).len == 0) return false;
    if (b.ed.line().len > 0) {
        if (b.kept != null) return false;
        b.kept = b.ed.lift() catch return false;
    }
    b.held_at = 0;
    const took = b.waiting.takeBack(&b.ed);
    if (took) b.cond.signal(b.c.io); // (what is left may go now: the chat thread looks again)
    return took;
}

/// What waits is not sent: the message before it got no answer, or (`gone`) the model will not
/// come. It stands in the line; a draft there stays, and then it is held, or is put away.
pub fn giveBack(b: *Composer, gone: bool) !void {
    b.dock.lock();
    defer b.dock.unlock();
    _ = try b.waiting.keep(&b.ed);
    if (b.waiting.lines() == 0) return;
    if (gone and b.ed.line().len > 0 and b.kept == null) b.kept = b.ed.lift() catch null;
    const there = try b.waiting.giveBack(&b.ed);
    b.held_at = 0;
    b.cond.signal(b.c.io); // (the keep above may have freed the one that was being changed)
    if (!gone) b.say(if (there) "not sent, the message before it failed" ++ text.sep ++ "enter sends it" ++ text.sep ++ "ctrl+s puts it aside" else "what waits was not sent, the message before it failed: it goes behind your next one");
}

/// Esc or Ctrl+C while something goes on.
pub fn halt(b: *Composer) void {
    if (b.c.whole.load(.acquire)) return b.say("putting files back: it ends by itself");
    b.stop.store(true, .release);
    b.halted_at = term.nowMs();
}

/// The user has stopped the work: for them it is over now, also while a program still ends behind it.
pub fn ending(b: *const Composer, now: i64) bool {
    return b.stop.load(.acquire) and !b.eof and now - b.halted_at < 1500;
}

/// Still the same burst of Esc or Ctrl+C that ended the work.
pub fn spammed(b: *Composer, now: i64) bool {
    if (b.halted_at == 0 or now - b.halted_at > 700) return false;
    b.halted_at = now;
    return true;
}

/// Ctrl+G: the line in the user's editor, its pastes in full. Ctrl+Z has the one before.
pub fn edit(b: *Composer) !void {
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
pub fn find(b: *Composer) !void {
    const s = if (b.dock.scr) |*x| x else return b.say("the chat is in the terminal's own history: search it there");
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(s.gpa);
    try s.everything(&all);
    if (try b.outsider(outside.pager, all.items, "install less, or set PAGER, to search the chat", "the pager failed")) |x| b.c.gpa.free(x);
}

/// The terminal is lent while `x` runs: to sudo, which asks for the password itself.
pub fn lent(b: *Composer, x: anytype) void {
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

pub fn outsider(b: *Composer, script: []const u8, s: []const u8, none: []const u8, bad: []const u8) !?[]u8 {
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
pub fn resumed(b: *Composer) void {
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
    @import("../screen/cells.zig").grey = new.grey;
    @import("../screen/cells.zig").live = new.warm;
    @import("../screen/cells.zig").hot = new.glow;
    b.dock.clear();
}

/// Another text over the box (page.zig).
pub fn leaf(ctx: *anyopaque, x: ?screen.Screen) ?screen.Screen {
    const b = of(ctx);
    b.dock.lock();
    defer b.dock.unlock();
    at_mouse.shut(b);
    if (b.big != null) b.closeBig();
    b.clicked = null; // (places in the old one)
    b.from = null;
    return b.dock.swap(x);
}
