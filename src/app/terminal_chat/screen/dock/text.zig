//! Text over the box: written, let up, scrolled.
const std = @import("std");
const libc = @import("../../../../operating_systems/pc.zig").c;
const term = @import("../term.zig");
const logo = @import("../../permissions/logo.zig");
const screen = @import("../screen.zig");
pub const Style = @import("../cells.zig").Style;
const dock = @import("../dock.zig");
const Sheet = dock.Sheet;
const Dock = dock.Dock;
const whole = dock.whole;
const lastShown = dock.lastShown;
const pause = Dock.pause;
const pause_near = Dock.pause_near;

pub fn stop(d: *Dock) void {
    d.lock();
    defer d.unlock();
    d.o.clearRetainingCapacity();
    d.held = false;
    if (d.far and !term.takes(d.fd, 500)) {
        term.discard(d.fd);
        d.late.clearRetainingCapacity(); // the terminal's own settings must get through
    }
    if (d.scr == null) d.words();
    if (d.keys) d.print("{s}", .{screen.keys_off});
    if (d.scr != null) {
        d.print("\x1b[?25h\x1b[0m{s}", .{screen.leave});
    } else d.print("\x1b[?25h\x1b8\x1b[0m{s}\x1b7\x1b[r\x1b8\r\x1b[J", .{if (d.fresh) "" else "\n"});
    d.send();
    d.free();
    if (d.own_fd >= 0) _ = libc.close(d.own_fd);
}

pub fn free(d: *Dock) void {
    if (d.scr) |*x| x.deinit();
    for ([_]*std.ArrayList(u8){ &d.pend, &d.past, &d.o, &d.late, &d.new.b, &d.was.b, &d.of }) |l| l.deinit(d.gpa);
    d.starts.deinit(d.gpa);
}

/// Another program has the terminal (`to`), or it is the chat's again. What is written
/// meanwhile shows then. The caller holds the lock.
pub fn lend(d: *Dock, to: bool) void {
    if (to and d.scr == null) d.words();
    d.held = to;
    d.begin();
    if (d.keys and to) d.print("{s}", .{screen.keys_off});
    if (d.scr != null) {
        d.print("\x1b[?25h\x1b[0m{s}", .{if (to) screen.leave else screen.enter});
        d.front().?.forget();
        d.anew = true;
    } else if (to) {
        d.print("\x1b[?25h\x1b8\x1b[0m{s}\x1b7\x1b[r\x1b8\r\x1b[J", .{if (d.fresh) "" else "\n"});
        d.fresh = true;
        d.ended = true;
    } else {
        d.addN('\n', d.h);
        d.region();
    }
    if (d.keys and !to) d.print("{s}", .{screen.keys_on});
    d.send();
    d.hidden = false;
    d.stale = true;
    d.was.clear();
}

pub fn lock(d: *Dock) void {
    d.mu.lockUncancelable(d.io);
}

pub fn unlock(d: *Dock) void {
    d.mu.unlock(d.io);
}

/// The writer's buffer is full: its text is taken in, not drawn. A long text (a file of 400 KB)
/// is one picture when all of it is there, or one now and then at the composer's beat.
pub fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
    const d: *Dock = @alignCast(@fieldParentPtr("w", w));
    d.lock();
    defer d.unlock();
    var n: usize = 0;
    d.keep(w.buffered());
    w.end = 0;
    for (data[0 .. data.len - 1]) |s| {
        d.keep(s);
        n += s.len;
    }
    for (0..splat) |_| d.keep(data[data.len - 1]);
    n += splat * data[data.len - 1].len;
    d.take();
    return n;
}

pub fn flush(w: *std.Io.Writer) std.Io.Writer.Error!void {
    const d: *Dock = @alignCast(@fieldParentPtr("w", w));
    d.lock();
    defer d.unlock();
    d.keep(w.buffered());
    w.end = 0;
    d.take();
    if (d.stale and !d.rung()) d.paint();
}

pub fn keep(d: *Dock, s: []const u8) void {
    d.pend.appendSlice(d.gpa, s) catch {};
}

/// Take what came, up to its last whole character and escape sequence.
pub fn take(d: *Dock) void {
    const n = whole(d.pend.items[d.seen..]) + d.seen;
    if (n == d.seen) return;
    if (lastShown(d.pend.items[d.seen..n])) |b| d.fresh = b == '\n';
    d.seen = n;
    if (d.scr) |*x| {
        x.add(d.pend.items[0..n], &d.past) catch {};
        d.took(n);
        if (d.over != null or !d.rung()) x.lit = null else if (x.lit != null) d.stream.came(term.nowMs(), x.dark());
    }
    d.news();
}

/// The text changed. Who draws the box draws it too, as one picture of both (`shared`).
pub fn news(d: *Dock) void {
    if (d.stale) return;
    d.stale = true;
    d.stale_at = term.nowMs();
    if (d.rung()) term.ring();
}

pub fn rung(d: *const Dock) bool {
    return d.far or d.shared;
}

pub fn took(d: *Dock, n: usize) void {
    d.pend.replaceRangeAssumeCapacity(0, n, &.{});
    d.seen -|= n;
}

/// What came for another text than the conversation. The caller holds the lock.
pub fn takeSheet(d: *Dock, s: *Sheet, all: bool) void {
    const n = whole(s.pend.items);
    if (n > 0) {
        if (lastShown(s.pend.items[0..n])) |b| s.fresh = b == '\n';
        s.scr.add(s.pend.items[0..n], &s.past) catch {}; // (a picture's data waits in `past`, for when the sheet shows)
        s.pend.replaceRangeAssumeCapacity(0, n, &.{});
        if (d.over != s or !d.rung()) s.scr.lit = null else if (s.scr.lit != null) d.stream.came(term.nowMs(), s.scr.dark());
        if (d.over != s) return;
        d.news();
    }
    if (all and d.over == s and d.stale and !d.rung()) d.paint();
}

/// From now on that text shows, or (null) the conversation. The caller holds the lock.
pub fn turnTo(d: *Dock, to: ?*Sheet) void {
    if (d.scr == null or d.over == to) return;
    if (d.front()) |x| x.lit = null;
    d.over = to;
    const x = d.front().?;
    if (x.width != d.cols) x.resize(d.cols) catch {};
    d.clear();
}

/// The text that shows; null: it is in the terminal's own history.
pub fn front(d: *Dock) ?*screen.Screen {
    return if (d.over) |s| &s.scr else if (d.scr) |*x| x else null;
}

/// The text as it is now, by itself.
pub fn paint(d: *Dock) void {
    d.begin();
    d.words();
    d.send();
}

pub fn flows(d: *const Dock) bool {
    return if (d.over) |s| s.scr.lit != null else if (d.scr) |*x| x.lit != null or x.wipe != screen.Screen.filled else false;
}

/// The letters of the model's words that are due.
pub fn flow(d: *Dock) void {
    const x = d.front() orelse return;
    if (d.held) return;
    if (x.wipe != screen.Screen.filled) {
        if (d.wipe_at == 0) d.wipe_at = term.nowMs();
        x.wipe = logo.shown(term.nowMs() - d.wipe_at);
        d.stale = true;
    }
    if (x.lit == null) return;
    x.light(d.stream.due(term.nowMs(), x.dark()));
    d.stale = true;
}

/// The text into `o`, where it changed.
pub fn words(d: *Dock) void {
    if (!d.stale or d.held) return; // (`flow` has set it)
    d.stale = false;
    d.moved = false;
    d.drawn_at = term.nowMs();
    const at = d.open();
    const from = d.o.items.len;
    if (d.front()) |x| {
        d.passed();
        d.grown(x);
        x.draw(&d.o, &d.pen, d.rows -| d.h) catch {};
    } else if (whole(d.pend.items) > 0) {
        const n = whole(d.pend.items);
        d.empty = false;
        d.print("\x1b8", .{});
        if (d.mono) Style.plainOf(d.gpa, &d.o, d.pend.items[0..n]) catch {} else d.print("{s}", .{d.pend.items[0..n]});
        d.print("\x1b7", .{});
        d.took(n);
        d.ended = d.fresh;
        d.pen = .{ .mono = d.mono };
    }
    d.close(at, from, false);
}

/// The text has more rows than its window: it takes of the free ones down here, and what stands
/// between the two moves along.
pub fn grown(d: *Dock, x: *const screen.Screen) void {
    const n = x.total() - @min(x.base, x.total() - 1);
    const r = &d.was;
    const by = @min(n -| (d.rows -| d.h), r.free);
    if (by == 0) return;
    r.pad(r.free_at, -@as(isize, @intCast(by)));
    r.free -= by;
    d.h -= by;
    d.at_row -|= by;
    d.hit.move(-@as(isize, @intCast(by)));
    for (0..r.free_at) |i| d.pen.row(d.gpa, &d.o, (d.rows -| d.h) + 1 + i, null, r.get(i), d.cols) catch {};
}

pub fn passed(d: *Dock) void {
    d.o.appendSlice(d.gpa, d.past.items) catch {};
    d.past.clearRetainingCapacity();
    if (d.over) |s| { // (the sheet that shows: its pictures go out before its rows)
        d.o.appendSlice(d.gpa, s.past.items) catch {};
        s.past.clearRetainingCapacity();
    }
    d.pen.at = null;
}

/// In how many ms the text is to be drawn; null: it stands as it is.
pub fn due(d: *const Dock) ?i32 {
    if (d.stuck) return if (term.takes(d.fd, 0)) 0 else 500; // (all of it anew, once it takes something again)
    if (d.held) return null;
    const now = term.nowMs();
    if (!d.stale and !d.flows()) return if (d.still_till == 0) null else @intCast(std.math.clamp(d.still_till - now, 0, 1000));
    if (d.moved and !d.far) return 0;
    // (what comes a moment later, the line that says what goes on, is in the same picture)
    const left = if (d.far or !d.shared) d.drawn_at + pause - now else @max(d.drawn_at + pause_near, d.stale_at + 4) - now;
    if (left <= 0 and d.far and !term.takes(d.fd, 0)) return 10; // what was sent is still on its way out
    return @intCast(std.math.clamp(left, 0, pause));
}

/// Text has come, and its picture is a moment away: whoever woke the box for it is early.
pub fn soon(d: *const Dock) bool {
    return (d.stale or d.flows()) and if (d.due()) |ms| ms > 0 else false;
}

/// What stands there stays for a moment: a line was sent, and what comes of it needs the rows.
pub fn still(d: *Dock) void {
    d.still_till = term.nowMs() + 200;
}

/// Another text (null: an empty one) for the one over the box, which it gives; null: there is no
/// screen of its own. For the thread that writes the text; it holds the lock.
pub fn swap(d: *Dock, x: ?screen.Screen) ?screen.Screen {
    d.keep(d.w.buffered()); // that is still of the old one
    d.w.end = 0;
    d.take();
    d.pend.clearRetainingCapacity();
    d.seen = 0;
    const now = if (d.scr) |*s| s else return null;
    var new = x orelse screen.Screen{ .gpa = d.gpa, .th = now.th, .max = now.max };
    if (x != null) new.old.appendSlice(d.gpa, now.old.items) catch {}; // (the themes since then)
    now.top = null;
    now.mark = null;
    now.lay = null; // (its words are not the text's own: whoever laid it there frees them)
    if (new.width != d.cols) new.resize(d.cols) catch {};
    // what the window shows is known: only what differs is written
    std.mem.swap(@TypeOf(new.drawn), &new.drawn, &now.drawn);
    std.mem.swap(usize, &new.high, &now.high);
    new.at = @intCast(new.topmost(d.rows -| d.h));
    const old = now.*;
    d.scr = new;
    d.fresh = new.b.items.len == 0 or new.b.items[new.b.items.len - 1] == '\n';
    d.stale = true;
    if (d.rung()) term.ring() else if (x != null) d.paint();
    return old;
}

/// Nothing is drawn until it is let go: an old chat comes back in one piece.
pub fn hold(d: *Dock, on: bool) void {
    d.lock();
    defer d.unlock();
    d.held = on;
    if (on) return;
    d.stale = true;
    if (d.shared) term.ring() else d.paint();
}

/// Up (less than 0) or down in the conversation. The caller holds the lock, and shows it
/// (`show`): many steps of a wheel are one picture.
pub fn scroll(d: *Dock, by: isize) void {
    const x = d.front() orelse return;
    // up from the newest: the empty rows under them go first
    x.lit = null;
    const slack: isize = if (by < 0 and x.top == null and !x.low) @intCast(@min(d.was.free, x.base, @as(usize, @intCast(-by)))) else 0;
    x.base -= @intCast(slack);
    d.still_till = 0;
    x.floor = 0;
    if (by + slack != 0) x.scroll(by + slack, (d.rows -| d.h) + @as(usize, @intCast(slack))); // (the window has those rows then)
    d.marked();
}

/// The user moved what shows, or marked something.
pub fn marked(d: *Dock) void {
    d.stale = true;
    d.moved = true;
}

pub fn page(d: *const Dock) isize {
    return @intCast((d.rows -| d.h) -| 2);
}

/// Rows under those that show; 0: it follows the newest.
pub fn below(d: *Dock) usize {
    return if (d.front()) |x| x.below((d.rows -| d.h) + d.was.free) else 0; // (who looks further up has no empty ones)
}
