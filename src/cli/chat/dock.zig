//! The bottom of the screen: what goes on, the line you type between two rules, and where
//! you are. The conversation scrolls in the rows above it (the terminal's scroll region),
//! into the terminal's own scrollback, or (`scr`) on a screen of its own that is gone when the
//! chat ends. Text for it goes through `w`; in the terminal's scrollback its place is kept with
//! ESC 7 while the cursor stands in the line. When this part takes more rows the text moves
//! up for it; when it takes fewer they stay free, and the text goes on into them.
const std = @import("std");
const libc = @import("../../sys/pc.zig").c;
const text = @import("text.zig");
const wrap = @import("wrap.zig");
const theme = @import("theme.zig");
const term = @import("term.zig");
const Row = @import("menu.zig").Row;
const logo = @import("logo.zig");
const screen = @import("screen.zig");
const Pen = @import("cells.zig").Pen;
const Style = @import("cells.zig").Style;

const typed_zig = @import("typed.zig");
const begin_name = @import("begin.zig").name;

const View_ = struct {
    line: []const u8 = "",
    cur: usize = 0,
    /// shown dim while the line is empty; and behind its end, what Tab would add (menu.zig)
    empty: []const u8 = "",
    ghost: []const u8 = "",
    skills: []const @import("commands.zig").Named = &.{}, // their names are commands too (typed.zig)
    /// over the line: the latest thinking (rows, a '\n' after each), what goes on and,
    /// dim beside it, how long already and the keys for it
    thought: []const u8 = "",
    deep: usize = 0, // it has so many rows from its beginning, or the text would go up row by row
    spin: []const u8 = "",
    now: []const u8 = "",
    hint: []const u8 = "",
    heat: []const u8 = theme.live, // the colour of the two before it (theme.heat),
    shine: ?theme.Shine = null, // or, where there is 24-bit colour, how that glides
    asks: bool = false, // `now` is a question
    /// behind it: figures that change
    figures: []const u8 = "",
    tail: []const u8 = "", // and under it what the running command prints: rows, a '\n' after each
    read: [2]usize = .{ 0, 0 }, // a bar: so much, of so much
    aside: []const u8 = "", // over all of it: a side question and its answer (btw.zig)
    waiting: []const Row = &.{}, // messages for after this step, `on`: in the line now
    sent: []const u8 = "", // and those that wait for the model: they stand under the text as if they were in it (loop.zig)
    tone: []const u8 = "", // the background the user's messages have
    alone: bool = false, // no line to type in: another text than the chat's shows, and `whose` it is
    whose: []const u8 = "",
    /// under the line, one row from the left: the mode, `loose` when it is not the usual one, root's
    /// rights while there are any, who answers with its figures, and what there is to say
    mode: []const u8 = "",
    loose: bool = false,
    root: []const u8 = "",
    right: []const u8 = "",
    who: usize = 0, // so many bytes of `right` say who answers
    load: ?*const @import("loading.zig").Glide = null, // Zinc's own model on its way, and what it reads then
    stage: []const u8 = "",
    left: []const u8 = "",
    menu: []const Row = &.{},
    under: []const u8 = "", // over that, the subagents and jobs (under.zig): rows, a '\n' after each
    listed: bool = false, // the user is in a list, not in the line
    /// a chat that has not begun: what is known of others right above the line (start.zig), rows, a
    /// '\n' after each, and the text over that
    start: bool = false,
    recent: []const u8 = "",
    /// a question instead of the line and what stands over it: rows, a '\n' after each
    panel: []const u8 = "",
    panel_cur: ?[2]usize = null, // where in it is typed; null: no cursor
    own: bool = false, // the user opened it
    jump: []const u8 = "", // while the text is scrolled up: the button that leads back to its end

    /// The mode as the coder has it: "auto", or "auto   sudo" while there are root's rights.
    pub fn says(v: *View_, s: []const u8) void {
        const i = std.mem.indexOf(u8, s, text.sep) orelse s.len;
        v.mode = s[0..i];
        v.root = std.mem.trimStart(u8, s[i..], " ");
    }
};

/// The rows as they are drawn, to write only what changed.
const Rows = struct {
    b: std.ArrayList(u8) = .empty,
    ends: [512]usize = undefined,
    n: usize = 0,
    free: usize = 0, // empty rows from `free_at` on: the text has not needed them yet
    free_at: usize = 0,

    fn end(r: *Rows) void {
        if (r.n == r.ends.len) return;
        r.ends[r.n] = r.b.items.len;
        r.n += 1;
    }

    pub fn get(r: *const Rows, i: usize) []const u8 {
        return r.b.items[if (i == 0) 0 else r.ends[i - 1]..r.ends[i]];
    }

    fn clear(r: *Rows) void {
        r.b.clearRetainingCapacity();
        r.n = 0;
        r.free = 0;
    }

    /// `n` empty rows more (less than 0: fewer) at `at`.
    fn pad(r: *Rows, at: usize, n: isize) void {
        const by: usize = @abs(n);
        const here = if (at == 0) 0 else r.ends[at - 1];
        if (n > 0) {
            std.mem.copyBackwards(usize, r.ends[at + by .. r.n + by], r.ends[at..r.n]);
            @memset(r.ends[at..][0..by], here);
            r.n += by;
        } else {
            std.mem.copyForwards(usize, r.ends[at .. r.n - by], r.ends[at + by .. r.n]);
            r.n -= by;
        }
    }
};

/// What stands where, for a click: rows from the first one down here.
const Hit = struct {
    line: usize = 0,
    first: usize = 0,
    seen: usize = 0,
    menu: usize = 0,
    menu_first: usize = 0,
    menu_n: usize = 0,
    recent: usize = 0,
    recent_n: usize = 0,
    under: usize = 0,
    under_n: usize = 0,
    panel: usize = 0,
    place: usize = 0,

    fn move(h: *Hit, by: isize) void {
        for ([_]*usize{ &h.line, &h.menu, &h.recent, &h.under, &h.panel, &h.place }) |x| if (x.* > 0) {
            x.* = @intCast(@as(isize, @intCast(x.*)) + by);
        };
    }
};

/// A text beside the conversation, that can stand in its place.
pub const Sheet = struct {
    scr: screen.Screen,
    fresh: bool = true, // its last line is whole
    pend: std.ArrayList(u8) = .empty,

    pub fn deinit(s: *Sheet) void {
        s.pend.deinit(s.scr.gpa);
        s.scr.deinit();
    }

    pub fn keep(s: *Sheet, t: []const u8) void {
        s.pend.appendSlice(s.scr.gpa, t) catch {};
    }
};

pub const Dock = struct {
    pub const View = View_;
    gpa: std.mem.Allocator,
    io: std.Io,
    fd: libc.fd_t = 1,
    own_fd: libc.fd_t = -1, // far: writes to it do not wait (term.reopen)
    color: bool = true,
    keys: bool = false, // the terminal tells all keys apart (keys.zig)
    mono: bool = false, // NO_COLOR: everything as it is, only without the colours
    /// guards everything here; the composer's own state too (loop.zig)
    mu: std.Io.Mutex = .init,
    w: std.Io.Writer = undefined,
    buf: [4096]u8 = undefined,
    cols: usize = 80,
    rows: usize = 24,
    h: usize = 4, // the rows down here
    at_row: usize = 1, // the cursor in the box
    at_col: usize = 0,
    hidden: bool = false, // the cursor
    empty: bool = false, // nothing was written since Ctrl+L
    fresh: bool = true, // the text's place is at the start of a row, once all that waits is written
    ended: bool = true, // and as it stands now
    scr: ?screen.Screen = null, // the conversation, when it has a screen of its own
    over: ?*Sheet = null, // what shows instead of it: a subagent's work (pane.zig)
    held: bool = false, // much is on its way: drawn once it is all there (`hold`)
    /// The terminal is on another computer: the text is drawn at the composer's beat (`due`),
    /// not with each word that comes, and only the composer writes. The chat never waits for the line.
    far: bool = false,
    stuck: bool = false, // it takes nothing any more: what it shows is not known
    sync: bool = true, // it shows a picture once all of it is there (mode 2026)
    stale: bool = false, // the text changed since it was drawn,
    stale_at: i64 = 0,
    shared: bool = false, // another thread draws the box, and the text with it (loop.zig)
    still_till: i64 = 0,
    kept: bool = false,
    stream: @import("stream.zig").Stream = .{},
    jump: ?usize = null, // the window's row with the button that leads to the end of the text,
    jump_x: [2]usize = .{ 0, 0 }, // and its columns
    footed: bool = false,
    menu_rows: usize = 0, // so many it had since it opened,
    menu_wide: usize = 0, // and so many columns the names
    parks: bool = false, // the cursor's place changed in this picture
    moved: bool = false, // by the user's own hand (the wheel, a mark)
    anew: bool = false, // nothing on the screen is counted on: all of it at once
    drawn_at: i64 = 0, // the text, the last time
    pend: std.ArrayList(u8) = .empty,
    seen: usize = 0, // of `pend`: whole, and looked at. While a chat is opened megabytes can wait there
    past: std.ArrayList(u8) = .empty, // for the terminal itself: a picture's data
    o: std.ArrayList(u8) = .empty,
    late: std.ArrayList(u8) = .empty, // of `o`, what a stuck terminal did not take and nothing can draw again
    pen: Pen = .{},
    deep: usize = 0, // pictures begun (`open`)
    new: Rows = .{},
    was: Rows = .{},
    /// what stands where, for a click: from the first of the rows down here
    cut: usize = 0, // the rows that did not fit
    hit: Hit = .{},
    th: *const theme.Theme = &.{},
    wipe_at: i64 = 0, // when the big name began to fill in
    /// where the line's rows begin, for the text and width they were found for
    starts: std.ArrayList(usize) = .empty,
    of: std.ArrayList(u8) = .empty,
    of_width: usize = 0,

    /// Make room at the bottom; the text goes on over it.
    pub fn start(d: *Dock) void {
        d.w = .{ .vtable = &.{ .drain = drain, .flush = flush }, .buffer = &d.buf };
        const s = term.size(d.fd);
        d.cols = @max(s.cols, 16);
        d.rows = @max(s.rows, 6);
        if (d.far) if (term.reopen(d.fd)) |f| {
            d.own_fd = f;
            d.fd = f;
        };
        d.lock();
        defer d.unlock();
        d.o.clearRetainingCapacity();
        if (d.scr) |*x| {
            x.width = d.cols;
            d.print("{s}", .{screen.enter});
        } else {
            d.addN('\n', d.h);
            d.region();
        }
        if (d.keys) d.print("{s}", .{screen.keys_on});
        d.send();
    }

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

    // ---- the text above ----

    /// The writer's buffer is full: its text is taken in, not drawn. A long text (a file of 400 KB)
    /// is one picture when all of it is there, or one now and then at the composer's beat.
    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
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

    fn flush(w: *std.Io.Writer) std.Io.Writer.Error!void {
        const d: *Dock = @alignCast(@fieldParentPtr("w", w));
        d.lock();
        defer d.unlock();
        d.keep(w.buffered());
        w.end = 0;
        d.take();
        if (d.stale and !d.rung()) d.paint();
    }

    fn keep(d: *Dock, s: []const u8) void {
        d.pend.appendSlice(d.gpa, s) catch {};
    }

    /// Take what came, up to its last whole character and escape sequence.
    fn take(d: *Dock) void {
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
    fn news(d: *Dock) void {
        if (d.stale) return;
        d.stale = true;
        d.stale_at = term.nowMs();
        if (d.rung()) term.ring();
    }

    fn rung(d: *const Dock) bool {
        return d.far or d.shared;
    }

    fn took(d: *Dock, n: usize) void {
        d.pend.replaceRangeAssumeCapacity(0, n, &.{});
        d.seen -|= n;
    }

    /// What came for another text than the conversation. The caller holds the lock.
    pub fn takeSheet(d: *Dock, s: *Sheet, all: bool) void {
        const n = whole(s.pend.items);
        if (n > 0) {
            if (lastShown(s.pend.items[0..n])) |b| s.fresh = b == '\n';
            var none: std.ArrayList(u8) = .empty; // (it draws no pictures)
            defer none.deinit(d.gpa);
            s.scr.add(s.pend.items[0..n], &none) catch {};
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
    fn paint(d: *Dock) void {
        d.begin();
        d.words();
        d.send();
    }

    fn flows(d: *const Dock) bool {
        return if (d.over) |s| s.scr.lit != null else if (d.scr) |*x| x.lit != null or x.wipe != screen.Screen.filled else false;
    }

    /// The letters of the model's words that are due.
    fn flow(d: *Dock) void {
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
    fn words(d: *Dock) void {
        if (!d.stale or d.held) return; // (`flow` has set it)
        d.stale = false;
        d.moved = false;
        d.drawn_at = term.nowMs();
        const at = d.open();
        const from = d.o.items.len;
        if (d.front()) |x| {
            d.passed();
            d.grown(x);
            x.draw(&d.o, &d.pen, d.rows - d.h) catch {};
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
    fn grown(d: *Dock, x: *const screen.Screen) void {
        const n = x.total() - @min(x.base, x.total() - 1);
        const r = &d.was;
        const by = @min(n -| (d.rows - d.h), r.free);
        if (by == 0) return;
        r.pad(r.free_at, -@as(isize, @intCast(by)));
        r.free -= by;
        d.h -= by;
        d.at_row -|= by;
        d.hit.move(-@as(isize, @intCast(by)));
        for (0..r.free_at) |i| d.pen.row(d.gpa, &d.o, d.rows - d.h + 1 + i, null, r.get(i), d.cols) catch {};
    }

    fn passed(d: *Dock) void {
        d.o.appendSlice(d.gpa, d.past.items) catch {};
        d.past.clearRetainingCapacity();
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

    const pause = 33; // ms: 30 pictures a second are smooth, and a line can carry them;
    const pause_near = 16; // the terminal of this computer shows twice as many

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
        new.at = @intCast(new.topmost(d.rows - d.h));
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
        if (by + slack != 0) x.scroll(by + slack, d.rows - d.h + @as(usize, @intCast(slack))); // (the window has those rows then)
        d.marked();
    }

    /// The user moved what shows, or marked something.
    pub fn marked(d: *Dock) void {
        d.stale = true;
        d.moved = true;
    }

    pub fn page(d: *const Dock) isize {
        return @intCast(d.rows - d.h -| 2);
    }

    /// Rows under those that show; 0: it follows the newest.
    pub fn below(d: *Dock) usize {
        return if (d.front()) |x| x.below(d.rows - d.h + d.was.free) else 0; // (who looks further up has no empty ones)
    }

    /// Straight to the terminal (the clipboard). The caller holds the lock.
    pub fn raw(d: *Dock, s: []const u8) void {
        d.o.clearRetainingCapacity();
        d.o.appendSlice(d.gpa, s) catch {};
        d.send();
    }

    /// Ctrl+L: an empty screen (the scrollback stays), or on its own screen all of it anew.
    pub fn clear(d: *Dock) void {
        if (d.front()) |x| {
            x.forget();
            d.stale = true;
            d.anew = true;
        } else {
            d.begin();
            d.words();
            d.print("\x1b[m\x1b[{d};1H", .{d.rows - d.h});
            if (!d.empty) d.addN('\n', d.rows - d.h); // up into the scrollback, not away
            d.empty = true;
            d.print("\x1b[2J", .{});
            d.region();
            d.send();
        }
        d.was.clear();
    }

    // ---- pictures ----

    fn begin(d: *Dock) void {
        d.o.clearRetainingCapacity();
        d.pen = .{ .mono = d.mono };
    }

    /// A picture begins: the terminal shows it once it is closed, or at least no cursor that
    /// runs about. Where it began.
    fn open(d: *Dock) usize {
        const at = d.o.items.len;
        if (d.deep == 0) d.print("{s}", .{if (d.sync) "\x1b[?2026h" else "\x1b[?25l"});
        d.deep += 1;
        return at;
    }

    /// What it wrote starts at `from`. `cursor`: that alone changed.
    fn close(d: *Dock, at: usize, from: usize, cursor: bool) void {
        d.deep -= 1;
        d.parks = d.parks or cursor;
        if (d.deep > 0) return;
        const n = d.o.items.len - from;
        const parks = d.parks;
        d.parks = false;
        if (n == 0 and !parks) return d.o.shrinkRetainingCapacity(at);
        const small = n <= 48 and std.mem.count(u8, d.o.items[from..], "H") <= 1 and std.mem.indexOf(u8, d.o.items[from..], "\x1b[r") == null;
        d.park();
        if (small) { // one place, one packet: nothing to hold back
            d.o.replaceRangeAssumeCapacity(at, from - at, "");
        } else d.print("{s}", .{if (d.sync) "\x1b[?2026l" else if (!d.hidden) "\x1b[?25h" else ""});
    }

    /// The composer's picture, one write. The rows down here come first: a typed letter waits for
    /// nothing. Then the text, when it is due. The caller holds the lock.
    pub fn show(d: *Dock, v: View) void {
        if (d.stuck) {
            if (!term.takes(d.fd, 0)) return;
            d.stuck = false;
            d.clear();
        }
        d.begin();
        const all = d.anew;
        const one = all or !d.far; // (on a slow line the letter that was typed does not wait for the text)
        const at = if (one) d.open() else 0;
        const from = d.o.items.len;
        const now = d.due() == 0;
        if (d.still_till > 0 and term.nowMs() >= d.still_till) d.still_till = 0;
        if (now or all) d.flow();
        d.box(v);
        if (all or now or d.footed) d.words();
        d.footed = false;
        if (one) d.close(at, from, all);
        d.anew = false;
        d.send();
    }

    /// The rows down here alone.
    pub fn draw(d: *Dock, v: View) void {
        d.begin();
        d.box(v);
        d.send();
    }

    // ---- the rows down here ----

    /// They as `v` says, into `o`, where they changed.
    fn box(d: *Dock, v: View) void {
        const dim = if (d.color) theme.dim else "";
        const off = if (d.color) theme.reset else "";
        const r = &d.new;
        r.clear();
        d.hit = .{};
        if (v.panel.len > 0) return d.asking(v);

        // what is thought stands right under the text; the line that says what goes on keeps its place
        // above the composer, however little text there is. Under text from before (scrolled up) it
        // stands alone
        const up = d.below() > 0;
        var soft: usize = 0; // rows that the user opened: the text comes back when they go
        var loose: usize = 0; // those of the subagents: it comes back with each that goes
        // (in the terminal's own history a line still being written has no blank one under it yet)
        if ((up or (d.scr == null and !d.fresh)) and v.aside.len + v.sent.len + v.thought.len + v.now.len + v.waiting.len > 0) r.end();
        if (!up and v.sent.len > 0) d.lines(v.sent);
        if (v.aside.len > 0) {
            var rows = std.mem.splitScalar(u8, v.aside[0 .. v.aside.len - 1], '\n');
            while (rows.next()) |l| {
                r.b.appendSlice(d.gpa, l) catch {};
                r.end();
            }
            r.end();
            soft += r.n;
        }
        const before = r.n;
        if (!up and std.mem.trim(u8, v.thought, "\n").len > 0) {
            d.quiet(v.thought, theme.note);
            for (@min(r.n - before, v.deep)..v.deep) |_| r.end();
            r.end();
        }
        const low = r.n; // free rows go in here
        if (!up and v.now.len > 0 and v.tail.len > 0) {
            if (v.deep > 0) for (@min(std.mem.count(u8, v.tail, "\n"), v.deep)..v.deep) |_| r.end();
            d.quiet(v.tail, theme.dim);
        }
        if (v.waiting.len > 0 and r.n > low) r.end();
        // as a message that is sent looks, but dim, and it says that it waits
        for (v.waiting) |m| {
            var cut: [600]u8 = undefined;
            const nl = std.mem.indexOfScalar(u8, m.name, '\n') orelse m.name.len;
            const label = if (m.on) "editing" else "queued";
            const have = d.wide() -| (label.len + 6);
            const t = wrap.truncate(&cut, m.name[0..nl], have);
            const more = if (nl < m.name.len) " …" else "";
            d.put(&r.b, "{s}{s}" ++ theme.pick ++ " {f}{s}", .{ v.tone, dimOn(d), text.safe(t), more });
            r.b.appendNTimes(d.gpa, ' ', d.wide() -| (2 + text.width(t) + text.width(more) + label.len + 2)) catch {};
            d.put(&r.b, "{s}  {s}", .{ label, off });
            r.end();
        }
        if (v.waiting.len > 0 and v.now.len > 0) r.end();
        if (v.now.len > 0) {
            d.working(v);
            r.end();
        }
        // (the button stands in the empty row over the line, else over the last row of the text)
        const gap = v.now.len + v.waiting.len > 0;
        d.jump = null;
        if (gap and up and v.jump.len > 0) d.button(v.jump, &r.b);
        if (gap) r.end();
        const place_ = if (gap and up and v.jump.len > 0) r.n else 0;
        d.foot(if (up and !gap) v.jump else "");
        const recent = r.n;
        if (v.recent.len > 0 and !up) {
            if (r.n == 0 and d.scr == null and !d.fresh) r.end();
            d.lines(v.recent);
            r.end();
        }
        if (v.menu.len == 0) {
            d.menu_rows = 0;
            d.menu_wide = 0;
        }
        const top = r.n;
        d.rule();
        if (v.alone) {
            d.hit.place = r.n;
            d.place(v);
            r.end();
            const free_ = d.fill(low, soft, 0);
            d.put_rows(free_ + top, 0, false);
            return d.jumps(if (place_ > 0) free_ + place_ else 0);
        }
        if (d.scr) |*x| x.low = v.start;

        const inner = d.cols - 3; // "› ", and the cursor after the last column
        d.wrapped(v.line, inner);
        const all = d.starts.items;
        const at = wrap.rowOf(all, v.cur);
        const seen = @min(all.len, @max(1, @min(10, d.rows / 3)));
        const first = @min(at -| (seen - 1), all.len - seen); // the cursor's row shows
        for (first..first + seen) |i| {
            // (in a list the mark is there, and this one steps back)
            const mark = if (!d.color) "" else if (v.root.len > 0) theme.live else if (v.listed) dim else d.th.blue.seq();
            d.put(&r.b, "{s}{s}{s}{s} ", .{ mark, if (d.color and !v.listed) theme.bold else "", if (i > 0) " " else if (v.root.len > 0) "#" else theme.pick, off });
            if (v.line.len == 0) { // the words stand behind the cursor: nothing is typed yet
                var cut: [200]u8 = undefined;
                d.put(&r.b, "  {s}{s}{s}", .{ dim, wrap.truncate(&cut, v.empty, inner -| 2), off });
            } else {
                const from = r.b.items.len;
                d.typed(all[i], clip(d.row(v.line, i), inner), v); // (what is typed is clean; a line can come from a file too)
                std.mem.replaceScalar(u8, r.b.items[from..], '\t', ' ');
                if (v.ghost.len > 0 and i + 1 == all.len and text.width(d.row(v.line, i)) + text.width(v.ghost) <= inner) d.put(&r.b, "{s}{f}{s}", .{ dim, text.safe(v.ghost), off });
            }
            r.end();
        }
        d.rule();
        d.hit = .{ .line = top + 1, .first = first, .seen = seen, .recent = recent, .recent_n = if (top > recent) top - recent - 1 else 0 };
        if (v.menu.len > 0) {
            d.hit.menu = r.n;
            const low_ = d.rows < 14; // no room for an empty row
            d.list(v.menu, (d.rows - 2) -| (seen + 3 + @as(usize, @intFromBool(!low_))));
            // (with each letter fewer commands are left: the line that is typed in stays where it is)
            d.menu_rows = @max(d.menu_rows, r.n - d.hit.menu);
            if (!low_) for (r.n - d.hit.menu..d.menu_rows + 1) |_| r.end();
            soft += r.n - d.hit.menu;
        } else if (v.under.len > 0) {
            d.hit.under = r.n;
            d.lines(v.under);
            d.hit.under_n = r.n - d.hit.under;
            // (it is as high as what it has: a row that goes leaves no hole, and the text takes its place)
            r.end();
            loose = r.n - d.hit.under;
        }
        d.hit.place = r.n; // always the last row
        d.place(v);
        r.end();

        const free_ = if (v.start) 0 else d.fill(low, soft + seen - 1, loose);
        d.put_rows(free_ + top + 1 + at - first, 2 + @min(inner, text.width(v.line[all[at]..v.cur])), !v.listed);
        d.jumps(if (place_ > 0) free_ + place_ else 0);
    }

    /// Rows that are drawn already, a '\n' after each.
    fn lines(d: *Dock, s: []const u8) void {
        var it = std.mem.splitScalar(u8, s[0 .. s.len - 1], '\n');
        while (it.next()) |l| {
            d.new.b.appendSlice(d.gpa, l) catch {};
            d.new.end();
        }
    }

    fn asking(d: *Dock, v: View) void {
        const r = &d.new;
        d.rule();
        var it = std.mem.splitScalar(u8, v.panel[0 .. v.panel.len - 1], '\n');
        while (it.next()) |l| {
            r.b.appendSlice(d.gpa, l) catch {};
            r.end();
        }
        d.rule();
        d.hit.place = r.n;
        d.place(v);
        r.end();
        d.hit.panel = 1;
        d.foot(if (d.below() > 0) v.jump else "");
        const c = v.panel_cur orelse .{ 0, 0 };
        d.put_rows(d.fill(0, if (v.own) r.n -| 4 else 0, 0) + 1 + c[0], c[1], v.panel_cur != null);
        d.jumps(0);
    }

    /// "  Jump to the end   click or esc  ", in the middle of the row, on the ground of a message.
    fn button(d: *Dock, s: []const u8, o: *std.ArrayList(u8)) void {
        const w = text.width(s) + 4;
        const tone = if (!d.color) "" else if (d.th.user.n > 0) d.th.user.seq() else theme.invert;
        d.jump_x = .{ (d.wide() -| w) / 2, (d.wide() -| w) / 2 + w };
        o.appendNTimes(d.gpa, ' ', d.jump_x[0]) catch {};
        d.put(o, "{s}  {f}  {s}", .{ tone, text.safe(s), if (d.color) theme.reset else "" });
    }

    /// The same over the text's last row, or ("") nothing there.
    fn foot(d: *Dock, s: []const u8) void {
        const x = d.front() orelse return;
        var o: std.ArrayList(u8) = .empty;
        defer o.deinit(d.gpa);
        if (s.len > 0) d.button(s, &o);
        const n = if (o.items.len > x.foot.len) 0 else o.items.len;
        if (std.mem.eql(u8, x.foot[0..x.foot_n], o.items[0..n])) return;
        @memcpy(x.foot[0..n], o.items[0..n]);
        x.foot_n = n;
        d.stale = true;
        d.footed = true;
    }

    /// Where the button came to stand: row `at` of these (from 1), 0: over the text, if at all.
    fn jumps(d: *Dock, at: usize) void {
        const x = d.front() orelse return;
        d.jump = if (at > d.cut) d.rows - d.h + at - d.cut - 1 else if (at == 0 and x.foot_n > 0) d.rows - d.h -| 1 else null;
    }

    /// Whether a click there means the button.
    pub fn inJump(d: *const Dock, y: usize, x: usize) bool {
        return if (d.jump) |j| y == j and x >= d.jump_x[0] and x < d.jump_x[1] else false;
    }

    /// Rows that step back, set in like the text.
    fn quiet(d: *Dock, rows: []const u8, look: []const u8) void {
        var it = std.mem.splitScalar(u8, rows, '\n');
        while (it.next()) |l| if (l.len > 0) {
            var cut: [600]u8 = undefined;
            d.put(&d.new.b, "  {s}{f}{s}", .{ if (d.color) look else "", text.safe(wrap.truncate(&cut, l, d.wide() - 4)), if (d.color) theme.reset else "" });
            d.new.end();
        };
    }

    /// The text begins at the top of the window, and what went up stays there. The rows it does not
    /// need stand empty over the line, from row `at` on. How many those are. `soft` rows down here are
    /// there for as long as the user wants them, and give their place back; `loose` ones do so one by one.
    fn fill(d: *Dock, at: usize, soft: usize, loose: usize) usize {
        const r = &d.new;
        const x = d.front() orelse return 0;
        const room = d.rows -| r.n;
        x.floor = 0;
        if (x.top == null) x.base = x.topmost(room + soft + loose);
        if ((d.still_till > 0 or (d.kept and soft > 0)) and x.top == null) x.floor = @intCast(@max(x.at, 0));
        d.kept = soft > 0; // (a list that gets shorter while one types in it leaves the text where it is)
        const n = @min(room -| (x.total() - x.topmost(room)), r.ends.len - r.n);
        r.pad(at, @intCast(n));
        r.free = n;
        r.free_at = at;
        d.hit.move(@intCast(n));
        return n;
    }

    /// Rows of the text that shows; not known in the terminal's own history.
    pub fn scrTotal(d: *Dock) usize {
        return if (d.front()) |x| x.total() else 0;
    }

    /// Columns for all that has an end at the right.
    pub fn wide(d: *const Dock) usize {
        return @min(d.cols, screen.cap);
    }

    /// Write the new rows where they differ, and stand at `cur_row`, `cur_col` of them.
    fn put_rows(d: *Dock, cur_row: usize, cur_col: usize, cursor: bool) void {
        const r = &d.new;
        const h = @min(r.n, d.rows - @as(usize, if (d.scr == null) 2 else 1));
        const cut = r.n - h; // a window too low for all of it: the first rows go
        d.cut = cut;
        const moved = h != d.h or cur_row -| cut != d.at_row or cur_col != d.at_col or cursor == d.hidden;
        const at = d.open();
        const from = d.o.items.len;
        if (h != d.h) d.fit(h);
        for (0..h) |k| { // from the last row up: those keep their place when `h` changes
            const i = r.n - 1 - k;
            const was: ?[]const u8 = if (k < d.was.n) d.was.get(d.was.n - 1 - k) else null;
            if (was) |x| if (std.mem.eql(u8, x, r.get(i))) continue;
            d.pen.row(d.gpa, &d.o, d.rows - k, was, r.get(i), d.cols) catch {};
        }
        if (cursor == d.hidden) d.print("\x1b[?25{s}", .{if (cursor) "h" else "l"});
        d.hidden = !cursor;
        d.at_row = cur_row -| cut;
        d.at_col = cur_col;
        d.close(at, from, moved);
        std.mem.swap(Rows, &d.new, &d.was);
    }

    /// "⠹ Running the tests   12s   1.2K tokens   esc stops it"
    fn working(d: *Dock, v: View) void {
        const b = &d.new.b;
        const dim = if (d.color) theme.dim else "";
        const off = if (d.color) theme.reset else "";
        const live = if (d.color) v.heat else "";
        const have = d.wide() - 4;
        var cut: [400]u8 = undefined;
        const now = wrap.truncate(&cut, v.now, have);
        const spin = if (v.spin.len > 0) v.spin else "?";
        if (v.shine) |s| d.lit(s, spin, now) else d.put(b, "{s}{s} {f}{s}", .{ live, spin, text.safe(now), off });
        var w = text.width(now);
        const bar = 20;
        if (v.read[1] > 0 and w + 2 + bar < have) {
            const n = @min(bar, (v.read[0] * bar + v.read[1] / 2) / v.read[1]);
            d.put(b, "  ", .{});
            for (0..n) |_| b.appendSlice(d.gpa, "━") catch {};
            d.put(b, "{s}", .{dim});
            for (n..bar) |_| b.appendSlice(d.gpa, "─") catch {};
            b.appendSlice(d.gpa, off) catch {};
            w += 2 + bar;
        }
        b.appendSlice(d.gpa, dim) catch {};
        for ([_][]const u8{ v.figures, v.hint }) |s| { // what does not fit is left out, the last first
            var it = std.mem.splitSequence(u8, s, text.sep);
            while (it.next()) |x| {
                const n = text.sep.len + text.width(x);
                if (x.len == 0 or w + n > have) continue;
                d.put(b, "{s}{f}", .{ text.sep, text.safe(x) });
                w += n;
            }
        }
        b.appendSlice(d.gpa, off) catch {};
    }

    /// `s`, and the light that runs over it from left to right.
    fn lit(d: *Dock, shine: theme.Shine, spin: []const u8, s: []const u8) void {
        const b = &d.new.b;
        var one: [32]u8 = undefined;
        var two: [32]u8 = undefined;
        var was = shine.seq(d.th, &one, null);
        d.put(b, "{s}{s} ", .{ was, spin });
        var i: usize = 0;
        var col: f32 = 0;
        while (i < s.len) {
            const j = text.next(s, i);
            const w: f32 = @floatFromInt(text.seqWidth(s[i..j]));
            const c = shine.seq(d.th, if (was.ptr == &one) &two else &one, col + w / 2);
            if (!std.mem.eql(u8, was, c)) {
                b.appendSlice(d.gpa, c) catch {};
                was = c;
            }
            d.put(b, "{f}", .{text.safe(s[i..j])});
            col += w;
            i = j;
        }
        b.appendSlice(d.gpa, theme.reset) catch {};
    }

    /// Figures to the row's end, `w` columns being taken; the first ones go where they do not fit.
    fn right(d: *Dock, w: usize, figures: []const u8) void {
        const have = d.wide() - 4;
        var r = figures;
        while (r.len > 0 and w + text.width(r) + 2 > have) r = if (std.mem.indexOf(u8, r, text.sep)) |i| r[i + text.sep.len ..] else "";
        if (r.len == 0) return;
        d.new.b.appendNTimes(d.gpa, ' ', have -| w -| text.width(r)) catch {};
        d.put(&d.new.b, "{f}", .{text.safe(r)});
    }

    fn rule(d: *Dock) void {
        const b = &d.new.b;
        if (d.color) b.appendSlice(d.gpa, d.th.line.seq()) catch {};
        for (0..d.wide()) |_| b.appendSlice(d.gpa, "─") catch {};
        if (d.color) b.appendSlice(d.gpa, theme.reset) catch {};
        d.new.end();
    }

    /// "auto mode   Qwen4-35B-A3B   117 tok/s   14K of 64K   Copied": the mode always shows, and what
    /// there is to say. Of the rest goes what does not fit.
    fn place(d: *Dock, v: View) void {
        const b = &d.new.b;
        const dim = if (d.color) theme.dim else "";
        const off = if (d.color) theme.reset else "";
        const live = if (d.color) theme.live else "";
        const have = d.wide() - 4;
        var lb: [300]u8 = undefined;
        if (v.alone) {
            const name = wrap.truncate(&lb, v.whose, d.wide() * 3 / 5);
            const w = text.width(name);
            const more = w + text.sep.len + text.width(v.left) < have;
            d.put(b, "  {f}{s}{s}{f}", .{ text.safe(name), dim, if (more) text.sep else "", text.safe(if (more) v.left else "") });
            d.right(if (more) w + text.sep.len + text.width(v.left) else w, v.right);
            b.appendSlice(d.gpa, off) catch {};
            return;
        }
        const say = wrap.truncate(&lb, v.left, have -| (text.width(v.mode) + text.sep.len));
        var need: usize = 0;
        for ([_][]const u8{ v.mode, v.root, say }) |s| need += if (s.len > 0) text.sep.len + text.width(s) else 0;
        need -|= text.sep.len;
        var fb: [400]u8 = undefined;
        const word = if (v.mode.len > 0) " mode" else "";
        // Zinc's own model on its way stands where its name will; or behind the one that answers meanwhile
        var gb: std.ArrayList(u8) = .empty;
        defer gb.deinit(d.gpa);
        const look = if (d.color) d.th else null;
        const load = if (v.who > 0) null else v.load;
        const lw = if (load) |g| g.draw(d.gpa, &gb, begin_name, look, have -| (need + word.len + text.sep.len)) catch 0 else 0;
        if (lw > 0) need += lw + text.sep.len;
        const whole_ = need + word.len + (if (v.right.len > 0) text.sep.len + text.width(v.right) else 0) <= have;
        const rest = fitting(&fb, v.right, have -| (need + text.sep.len));
        const root = need <= have or v.root.len == 0; // (a very narrow window)
        const blue = if (d.color) d.th.blue.seq() else "";
        const odd = v.loose or v.root.len > 0;
        d.put(b, "  {s}{s}{f}{s}{s}", .{ if (odd) live else blue, if (d.color) theme.bold else "", text.safe(v.mode), if (whole_) word else "", off });
        var any = v.mode.len > 0;
        if (v.root.len > 0 and root) {
            d.put(b, "{s}{s}{f}{s}", .{ if (any) text.sep else "", live, text.safe(v.root), off });
            any = true;
        }
        if (lw > 0) {
            d.put(b, "{s}{s}", .{ if (any) text.sep else "", gb.items });
            any = true;
        }
        if (rest.len > 0) {
            const n = if (v.who <= rest.len and std.mem.startsWith(u8, v.right, rest[0..v.who])) v.who else 0;
            d.put(b, "{s}{s}{f}{s}{s}{f}{s}", .{ if (any) text.sep else "", if (n > 0) blue else "", text.safe(rest[0..n]), if (n > 0) off else "", if (n < rest.len) dim else "", text.safe(rest[n..]), if (n < rest.len) off else "" });
            any = true;
        }
        const used = need + 2 * text.sep.len + text.width(rest);
        if (load == null) if (v.load) |g| if (used + 8 < have) {
            b.appendSlice(d.gpa, text.sep) catch {};
            _ = g.draw(d.gpa, b, begin_name, look, have - used) catch 0;
        };
        if (v.stage.len > 0 and used + text.width(v.stage) <= have) d.put(b, text.sep ++ "{s}{f}{s}", .{ dim, text.safe(v.stage), off });
        if (say.len > 0) d.put(b, "{s}{f}", .{ if (any) text.sep else "", text.safe(say) });
    }

    fn dimOn(d: *const Dock) []const u8 {
        return if (d.color) theme.dim else "";
    }

    /// The menu, in at most `room` rows: in a low window the line it is for stays in sight, and so
    /// does the chosen one.
    fn list(d: *Dock, all: []const Row, room: usize) void {
        const on = for (all, 0..) |m, i| {
            if (m.on) break i;
        } else 0;
        const n = @min(all.len, @max(room, 1));
        d.hit.menu_first = @min(on -| (n - 1), all.len - n);
        d.hit.menu_n = n;
        const menu = all[d.hit.menu_first..][0..n];
        const dim = if (d.color) theme.dim else "";
        const off = if (d.color) theme.reset else "";
        const have = d.wide() - 4;
        var w: usize = 0;
        for (menu) |m| w = @max(w, text.width(m.name));
        d.menu_wide = @max(d.menu_wide, w);
        w = @min(d.menu_wide, have);
        for (menu) |m| {
            var nb: [400]u8 = undefined;
            var tb: [400]u8 = undefined;
            const name = wrap.truncate(&nb, m.name, w);
            d.put(&d.new.b, "{s}{s} {f}{s}", .{ if (m.on and d.color) theme.picked else "", if (m.on) theme.pick else " ", text.safe(name), off });
            if (m.note.len > 0 and w + 8 < have) {
                d.new.b.appendNTimes(d.gpa, ' ', w - text.width(name) + 2) catch {};
                d.put(&d.new.b, "{s}{f}{s}", .{ if (m.on) "" else dim, text.safe(wrap.truncate(&tb, m.note, have - w - 2)), off });
            }
            d.new.end();
        }
    }

    /// The row of the start's list under a click.
    pub fn inRecent(d: *const Dock, y: usize) ?usize {
        const at = (y + d.cut) -% d.hit.recent;
        return if (at < d.hit.recent_n) at else null;
    }

    /// The byte of the line under a click, `y` from the first of the rows down here; null: not in the line.
    pub fn inLine(d: *const Dock, line: []const u8, y: usize, x: usize) ?usize {
        const at = (y + d.cut) -% d.hit.line;
        if (at >= d.hit.seen or !std.mem.eql(u8, line, d.of.items)) return null;
        const from = d.starts.items[d.hit.first + at];
        const s = d.row(line, d.hit.first + at);
        var i: usize = 0;
        while (i < s.len and text.width(s[0..text.next(s, i)]) <= x -| 2) i = text.next(s, i);
        return from + i;
    }

    /// The row of the menu under a click.
    pub fn inMenu(d: *const Dock, y: usize) ?usize {
        const at = (y + d.cut) -% d.hit.menu;
        return if (at < d.hit.menu_n) d.hit.menu_first + at else null;
    }

    /// The row of the list of subagents and jobs under a click.
    pub fn inUnder(d: *const Dock, y: usize) ?usize {
        const at = (y + d.cut) -% d.hit.under;
        return if (at < d.hit.under_n) at else null;
    }

    /// Whether that is the row that says where you are.
    pub fn inPlace(d: *const Dock, y: usize) bool {
        return d.hit.place > 0 and y + d.cut == d.hit.place;
    }

    /// The row of the question under a click.
    pub fn inPanel(d: *const Dock, y: usize) ?usize {
        return if (d.hit.panel > 0 and y + d.cut >= d.hit.panel) y + d.cut - d.hit.panel else null;
    }

    /// Where the line's rows begin; found again only when the line or the width changed.
    fn wrapped(d: *Dock, s: []const u8, width: usize) void {
        if (d.starts.items.len > 0 and width == d.of_width and std.mem.eql(u8, s, d.of.items)) return;
        wrap.starts(d.gpa, &d.starts, s, width) catch {};
        d.of.clearRetainingCapacity();
        d.of.appendSlice(d.gpa, s) catch {};
        d.of_width = width;
    }

    /// A row of what is typed, which begins at `from` in it.
    fn typed(d: *Dock, from: usize, s: []const u8, v: View) void {
        if (!d.color or v.line.len > 16 << 10) return d.put(&d.new.b, "{f}", .{text.safe(s)});
        const end = from + s.len;
        var at: usize = 0;
        while (at < end) {
            const x = typed_zig.next(v.line, at, v.skills);
            defer at = x.end;
            if (x.end <= from) continue;
            const part = v.line[@max(at, from)..@min(x.end, end)];
            const tone = switch (x.kind) {
                .text => "",
                .command, .file => d.th.named.seq(),
                .code => d.th.code_word.seq(),
            };
            d.put(&d.new.b, "{s}{s}{f}{s}", .{ tone, if (x.kind == .command) theme.bold else "", text.safe(part), if (tone.len > 0) theme.reset else "" });
        }
    }

    fn row(d: *const Dock, s: []const u8, i: usize) []const u8 {
        const all = d.starts.items;
        return std.mem.trimEnd(u8, s[all[i]..if (i + 1 < all.len) all[i + 1] else s.len], "\n");
    }

    /// They take `h` rows from now on.
    fn fit(d: *Dock, h: usize) void {
        if (d.front()) |x| {
            d.h = h;
            if (d.held) return;
            d.passed();
            x.draw(&d.o, &d.pen, d.rows - h) catch {};
            d.stale = false;
            return;
        }
        d.pen.off(d.gpa, &d.o) catch {};
        d.pen.at = null;
        if (h > d.h) {
            const n = h - d.h;
            d.print("\x1b8", .{});
            for (0..n) |_| d.print("\x1bD", .{}); // down, scrolling at the end: the column stays
            d.print("\x1b[{d}A\x1b7", .{n});
            d.pen.style = null; // (the text's own came back with its place)
        } else for (d.rows - d.h + 1..d.rows - h + 1) |y| d.print("\x1b[{d};1H\x1b[0m\x1b[K", .{y});
        d.print("\x1b[1;{d}r", .{d.rows - h});
        d.h = h;
    }

    /// The terminal has another size: take the box away, and put it at the new bottom.
    pub fn resize(d: *Dock) bool {
        const s = term.size(d.fd);
        const cols = @max(s.cols, 16);
        const rows = @max(s.rows, 6);
        if (cols == d.cols and rows == d.rows) return false;
        if (d.scr) |*x| {
            d.cols = cols;
            d.rows = rows;
            d.h = @min(d.h, rows - 2);
            x.resize(cols) catch {};
            if (d.over) |o| o.scr.resize(cols) catch {};
            d.was.clear();
            d.stale = true;
            d.anew = true;
            return true;
        }
        // a narrower terminal has wrapped each of the box's rows
        const each = (d.cols + cols - 1) / cols;
        d.begin();
        d.print("\x1b[?2026h\x1b[{d}A\r\x1b[J\x1b7\x1b[r\x1b8", .{d.at_row * each + d.at_col / cols});
        d.cols = cols;
        d.rows = rows;
        d.h = @min(d.h, rows - 2);
        d.addN('\n', d.h - @intFromBool(d.ended));
        d.region();
        d.print("\x1b[?2026l", .{});
        d.ended = true;
        if (d.seen == 0) d.fresh = true;
        d.words(); // (not before: it would go over the box's old rows, and they stayed in the history)
        d.send();
        d.was.clear();
        return true;
    }

    /// The scroll region over the box; the text's place at its last row.
    fn region(d: *Dock) void {
        d.print("\x1b[1;{d}r\x1b[{d};1H\x1b[0m\x1b7", .{ d.rows - d.h, d.rows - d.h });
    }

    fn park(d: *Dock) void {
        const y = d.rows - d.h + 1 + d.at_row;
        if (d.pen.at) |p| if (p[0] == y and p[1] == d.at_col + 1) return;
        d.pen.at = .{ y, d.at_col + 1 };
        d.print("\x1b[{d};{d}H", .{ y, d.at_col + 1 });
    }

    fn print(d: *Dock, comptime f: []const u8, a: anytype) void {
        d.put(&d.o, f, a);
    }

    fn put(d: *Dock, l: *std.ArrayList(u8), comptime f: []const u8, a: anytype) void {
        l.print(d.gpa, f, a) catch {};
    }

    fn addN(d: *Dock, b: u8, n: usize) void {
        d.o.appendNTimes(d.gpa, b, n) catch {};
    }

    fn send(d: *Dock) void {
        if (d.late.items.len > 0) { // first, from the byte where it was cut
            d.o.insertSlice(d.gpa, 0, d.late.items) catch {};
            d.late.clearRetainingCapacity();
        }
        var s: []const u8 = d.o.items;
        while (s.len > 0) {
            const n = libc.write(d.fd, s.ptr, s.len);
            if (n <= 0) {
                const e = std.c.errno(n);
                if (n < 0 and e == .INTR) continue;
                if (n < 0 and e == .AGAIN and term.takes(d.fd, 2000)) continue;
                d.stuck = n < 0 and e == .AGAIN;
                // (the text in the terminal's own history is kept nowhere else)
                if (d.stuck and d.scr == null) d.late.appendSlice(d.gpa, s) catch {};
                return;
            }
            s = s[@intCast(n)..];
        }
    }
};

/// As many of the parts of `s` as fit in `width`: the speed goes first, then those from the left on,
/// so that how full the chat is and what it cost stay the longest.
fn fitting(b: []u8, s: []const u8, width: usize) []const u8 {
    if (s.len > b.len) return "";
    var r = b[0..s.len];
    @memcpy(r, s);
    if (text.width(r) <= width) return r;
    if (std.mem.indexOf(u8, r, " tok/s")) |i| {
        const from = if (std.mem.lastIndexOf(u8, r[0..i], text.sep)) |k| k + text.sep.len else 0;
        var to = @min(r.len, i + " tok/s".len + text.sep.len);
        while (to < r.len and r[to] == ' ') to += 1; // (the places a short number leaves, remote_info.zig)
        std.mem.copyForwards(u8, r[from..], r[to..]);
        r = r[0 .. r.len - (to - from)];
        if (std.mem.endsWith(u8, r, text.sep)) r = r[0 .. r.len - text.sep.len];
    }
    while (text.width(r) > width) r = if (std.mem.indexOf(u8, r, text.sep)) |i| r[i + text.sep.len ..] else r[0..0];
    return r;
}

test "in a narrower window the speed goes first, with the places it left" {
    var b: [64]u8 = undefined;
    const all = "Qwen4   84 tok/s    17K of 1M";
    try std.testing.expectEqualStrings(all, fitting(&b, all, all.len));
    try std.testing.expectEqualStrings("Qwen4   17K of 1M", fitting(&b, all, all.len - 1));
}

/// `s` without the spaces that stand past `width`.
fn clip(s: []const u8, width: usize) []const u8 {
    var n = s.len;
    while (n > 0 and s[n - 1] == ' ' and text.width(s[0..n]) > width) n -= 1;
    return s[0..n];
}

/// How much of `s` ends on a whole character and a whole escape sequence.
fn whole(s: []const u8) usize {
    const n = text.completePrefix(s).len;
    const e = std.mem.lastIndexOfScalar(u8, s[0..n], 0x1b) orelse return n;
    const t = s[e..n];
    if (t.len == 1 or t[1] == '_') { // a picture's data, up to its ESC \
        const p = if (t.len == 1) std.mem.lastIndexOfScalar(u8, s[0..e], 0x1b) orelse return e else return e;
        return if (s[p + 1] == '_') p else e;
    }
    if (t[1] == '[') {
        for (t[2..]) |b| if (b >= 0x40 and b <= 0x7e) return n;
        return e;
    }
    if (t[1] == ']') return if (std.mem.indexOfScalar(u8, t, 7) != null) n else e;
    return n;
}

/// The last byte that is no part of an escape sequence.
fn lastShown(s: []const u8) ?u8 {
    var last: ?u8 = null;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] != 0x1b) {
            last = s[i];
            continue;
        }
        i += 1;
        if (i < s.len and s[i] == '[') {
            i += 1;
            while (i < s.len and !(s[i] >= 0x40 and s[i] <= 0x7e)) i += 1;
        } else if (i < s.len and s[i] == ']') i = std.mem.indexOfScalarPos(u8, s, i, 7) orelse s.len;
    }
    return last;
}

test "chat dock: the text begins at the top, and what stands under the free rows is where a click finds it" {
    const a = std.testing.allocator;
    var d: Dock = .{ .gpa = a, .io = std.testing.io, .fd = -1, .cols = 40, .rows = 20, .scr = .{ .gpa = a, .width = 40 } };
    defer d.free();
    var past: std.ArrayList(u8) = .empty;
    const T = struct {
        /// The row of the box with `s` in it.
        fn at(x: *Dock, s: []const u8) !usize {
            for (0..x.was.n) |i| if (std.mem.indexOf(u8, x.was.get(i), s) != null) return i;
            return error.TestUnexpectedResult;
        }
    };
    var top: isize = 0;
    for (0..30) |i| { // from an empty chat to one that is longer than the window
        try d.scr.?.add("words\n", &past);
        d.stale = true;
        d.show(.{ .line = "typed", .cur = 5, .now = "Running", .tail = "out\n", .mode = "auto" });
        const text_rows = d.rows - d.h;
        if (i < 8) try std.testing.expectEqual(i + 2, text_rows); // the words, and the empty row under them
        try std.testing.expect(text_rows <= 20 - 7 and d.scr.?.at >= top); // no row of it ever comes down again
        top = d.scr.?.at;
        try std.testing.expectEqual(d.h - 6, try T.at(&d, "Running")); // always the same row, over the composer
        try std.testing.expectEqual(d.h - 7, try T.at(&d, "out"));
        try std.testing.expectEqual(d.h - 1, try T.at(&d, "auto")); // and the mode in the last row
        try std.testing.expectEqual(@as(?usize, 3), d.inLine("typed", d.h - 3, 5));
        try std.testing.expect(d.inPlace(d.h - 1) and !d.inPlace(d.h - 2) and d.inPanel(3) == null);
        d.stale = true;
        d.show(.{ .line = "typed", .cur = 5, .now = "Thinking", .thought = "why\n", .waiting = &.{.{ .name = "then this" }}, .mode = "auto" });
        try std.testing.expectEqual(d.h - 6, try T.at(&d, "Thinking")); // also with what is thought, under the text, and with what waits
        try std.testing.expectEqual(d.h - 8, try T.at(&d, "then this"));
        if (i < 10) try std.testing.expectEqual(@as(usize, 0), try T.at(&d, "why"));
        d.stale = true;
        d.show(.{ .panel = "  Which?\n\n› 1. Yes\n  2. No\n", .mode = "auto" });
        const yes = try T.at(&d, "1. Yes");
        try std.testing.expectEqual(d.h - 4, yes);
        try std.testing.expectEqual(@as(?usize, 2), d.inPanel(yes));
        try std.testing.expectEqual(@as(?usize, 3), d.inPanel(yes + 1));
        if (i < 10) try std.testing.expectEqual(@as(?usize, null), d.inPanel(0)); // an empty row over it
    }
    // the subagents stand right under the line, then an empty row, and where you are is the last one
    d.stale = true;
    d.show(.{ .line = "typed", .cur = 5, .mode = "auto", .under = "  one\n  two\n" });
    try std.testing.expect(!d.hidden and d.inPlace(d.h - 1) and d.was.get(d.h - 2).len == 0);
    try std.testing.expectEqual(@as(?usize, 1), d.inUnder(d.h - 3));
    try std.testing.expectEqual(@as(?usize, 0), d.inUnder(try T.at(&d, "one")));
    try std.testing.expect(d.inUnder(d.h - 2) == null and d.inUnder(d.h - 5) == null);
    try std.testing.expect(std.mem.indexOf(u8, d.was.get(d.h - 5), "────") != null);
    d.show(.{ .line = "typed", .cur = 5, .mode = "auto", .under = "  one\n  two\n", .listed = true });
    try std.testing.expect(d.hidden); // the user is in the list
    d.show(.{ .line = "typed", .cur = 5, .mode = "auto" });
    try std.testing.expect(!d.hidden and d.inUnder(d.h - 3) == null);
    // the text takes free rows by itself, between two pictures of the box
    d.scr.?.b.clearRetainingCapacity();
    d.scr.?.rows.clearRetainingCapacity();
    d.scr.?.base = 0;
    try d.scr.?.add("one\n", &past);
    d.show(.{ .now = "Running", .mode = "auto" });
    const free = d.was.free;
    const h = d.h;
    try d.scr.?.add("two\nthree\n", &past);
    d.stale = true;
    d.paint();
    try std.testing.expect(d.was.free == free - 2 and d.h == h - 2 and d.inPlace(d.h - 1));
    try std.testing.expectEqual(d.h - 1, try T.at(&d, "auto"));
    try std.testing.expectEqual(@as(usize, 0), past.items.len);
}

test "chat dock: text goes up for what comes, and never down when something ends; what the user opened gives its place back" {
    const a = std.testing.allocator;
    var d: Dock = .{ .gpa = a, .io = std.testing.io, .fd = -1, .cols = 60, .rows = 24, .scr = .{ .gpa = a, .width = 60 } };
    defer d.free();
    var past: std.ArrayList(u8) = .empty;
    const T = struct {
        /// The text's first row in the window, and the one the user types in.
        fn stands(x: *Dock, v: View_) [2]isize {
            x.stale = true;
            x.show(v);
            return .{ x.scr.?.at, @intCast(x.rows - x.h + x.at_row) };
        }
    };
    const eq = std.testing.expectEqual;
    for (0..60) |_| try d.scr.?.add("words\n", &past);
    const rest = T.stands(&d, .{ .line = "", .mode = "auto" });
    // all of the thinking's rows are there from its first one, and the text that comes takes them
    const work = T.stands(&d, .{ .now = "Thinking", .thought = "one\n", .deep = 3 });
    try eq([2]isize{ rest[0] + 6, rest[1] }, work);
    try eq(work, T.stands(&d, .{ .now = "Thinking", .thought = "one\ntwo\nthree\n", .deep = 3 }));
    try eq(work, T.stands(&d, .{ .now = "Writing", .deep = 3 }));
    try d.scr.?.add("\nan answer\n", &past);
    try eq(work, T.stands(&d, .{ .now = "Writing", .deep = 3 }));
    const out = T.stands(&d, .{ .now = "Running", .tail = "out\n", .deep = 3 }); // (three rows, and two are free)
    try eq([2]isize{ work[0] + 1, work[1] }, out);
    try eq(out, T.stands(&d, .{ .now = "Running", .tail = "out\nout\nout\n", .deep = 3 }));
    const end = T.stands(&d, .{});
    try eq(work[0] + 1, end[0]);
    // a question of the model's, and after it
    const asks = T.stands(&d, .{ .panel = "  Which?\n\n› 1. Yes\n  2. No\n  a\n  b\n  c\n  d\n" });
    try std.testing.expect(asks[0] > end[0]);
    try eq(asks[0], T.stands(&d, .{ .now = "Reading" })[0]);
    // a menu: it goes up once, not with each letter, the names' column stands too, and all of it comes back
    const before = T.stands(&d, .{});
    const five: [5]Row = @splat(.{ .name = "/compact", .note = "shorter" });
    const many: [12]Row = five ++ five ++ [2]Row{ five[0], five[0] };
    const open_ = T.stands(&d, .{ .line = "/", .cur = 1, .menu = &many });
    try std.testing.expect(open_[0] > before[0] and open_[1] == before[1] - 13);
    try eq(open_, T.stands(&d, .{ .line = "/p", .cur = 2, .menu = &.{.{ .name = "/plan", .note = "look" }} }));
    var b: [300]u8 = undefined;
    try std.testing.expectEqualStrings("  /plan     look", @import("live.zig").strip(&b, d.was.get(d.hit.menu)));
    try std.testing.expect(d.inMenu(d.hit.menu + 1) == null);
    try eq(before, T.stands(&d, .{ .line = "" }));
    // a long message is sent: its rows are kept for what comes of it
    const long = T.stands(&d, .{ .line = "one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty twenty-one twenty-two twenty-three twenty-four twenty-five twenty-six twenty-seven twenty-eight twenty-nine thirty thirty-one thirty-two" });
    try std.testing.expect(long[0] >= before[0]);
    d.still();
    try eq(long[0], T.stands(&d, .{})[0]);
    d.still_till = 1; // (the moment is over)
    try eq(before[0], T.stands(&d, .{})[0]);
    // the wheel takes the empty rows first: no step of it is lost, and none is two
    const n = d.was.free;
    try std.testing.expect(n > 2);
    d.scroll(-2);
    try std.testing.expect(d.below() == 0);
    try eq(before[0] - 2, T.stands(&d, .{})[0]);
    d.scroll(-@as(isize, @intCast(n)));
    try std.testing.expect(d.below() == 2);
    try eq(before[0] - 2 - @as(isize, @intCast(n)), T.stands(&d, .{})[0]);
    // subagents: the list is as high as what it has, and a row that goes leaves no hole
    d.scr.?.top = null;
    const four = T.stands(&d, .{ .now = "Reading", .under = "  a\n  b\n  c\n  d\n" });
    try eq(four[1] + 3, T.stands(&d, .{ .now = "Reading", .under = "  b\n" })[1]);
    try eq(@as(usize, 0), d.was.free);
    try eq(@as(?usize, null), d.inUnder(d.hit.under + 1));
    try eq(four[1] - 2, T.stands(&d, .{ .now = "Reading", .listed = true, .under = "  a\n  b\n  c\n  d\n  e\n  f\n" })[1]);
    try eq(four[1] + 3, T.stands(&d, .{ .now = "Reading", .under = "  b\n" })[1]);
    try eq(four[1] + 5, T.stands(&d, .{})[1]);
    // a window of another size begins anew
    d.scr.?.top = null;
    try d.scr.?.resize(50);
    _ = T.stands(&d, .{});
    try eq(@as(usize, 0), d.was.free);
}

test "chat dock: text and what goes on change in one picture, which the terminal shows once it is whole" {
    const a = std.testing.allocator;
    var d: Dock = .{ .gpa = a, .io = std.testing.io, .fd = -1, .cols = 60, .rows = 20, .sync = true, .scr = .{ .gpa = a, .width = 60 } };
    defer d.free();
    d.start();
    d.sync = true;
    d.shared = true;
    d.cols = 60;
    d.rows = 20;
    d.scr.?.width = 60;
    d.still();
    d.show(.{});
    try std.testing.expect(d.due().? > 0 and !d.soon()); // (nothing has come: a panel is drawn at once)
    try d.w.writeAll("one\ntwo\n");
    try d.w.flush();
    try std.testing.expect(d.soon());
    d.still_till = 0;
    try std.testing.expect(d.stale and d.due() != null); // the chat's thread draws nothing
    d.drawn_at = 0;
    d.stale_at = 0;
    d.show(.{ .now = "Reading", .spin = "+" });
    const o = d.o.items;
    try std.testing.expect(std.mem.startsWith(u8, o, "\x1b[?2026h") and std.mem.endsWith(u8, o, "\x1b[?2026l") and std.mem.count(u8, o, "\x1b[?2026") == 2);
    try std.testing.expect(std.mem.indexOf(u8, o, "two") != null and std.mem.indexOf(u8, o, "Reading") != null);
    // the model's words come up over the time they have; other text is there at once, and they with it
    try d.w.writeAll("the words of a model" ++ screen.Screen.flowing);
    try d.w.flush();
    d.drawn_at = 0;
    d.stale_at = 0;
    const now = term.nowMs();
    d.stream.at = now - 5000;
    d.stream.till = now + 5000;
    d.show(.{ .now = "Writing", .spin = "+" });
    try std.testing.expect(std.mem.indexOf(u8, d.o.items, "the words") != null and std.mem.indexOf(u8, d.o.items, "model") == null and d.due() != null);
    try d.w.writeAll("\n\nRan 1 command\n");
    try d.w.flush();
    d.drawn_at = 0;
    d.stale_at = 0;
    d.show(.{ .now = "Writing", .spin = "+" });
    try std.testing.expect(std.mem.indexOf(u8, d.o.items, "model") != null and std.mem.indexOf(u8, d.o.items, "command") != null and d.due() == null);
}

test "chat dock: one row says the mode and who answers; what does not fit goes, the speed first, and the mode never" {
    const a = std.testing.allocator;
    const all = "Claude Sonnet 5.6   88 tok/s   17K of 1M   $0.42";
    for ([_]struct { usize, View_, []const u8 }{
        .{ 148, .{ .mode = "auto", .right = all }, "  auto mode   " ++ all },
        .{ 66, .{ .mode = "auto", .right = all }, "  auto mode   " ++ all },
        .{ 62, .{ .mode = "auto", .right = all }, "  auto   " ++ all },
        .{ 58, .{ .mode = "auto", .right = all }, "  auto   Claude Sonnet 5.6   17K of 1M   $0.42" },
        .{ 40, .{ .mode = "auto", .right = all }, "  auto   17K of 1M   $0.42" },
        .{ 16, .{ .mode = "auto", .right = all }, "  auto   $0.42" },
        .{ 148, .{ .mode = "plan", .loose = true, .right = "Qwen4", .left = "Copied" }, "  plan mode   Qwen4   Copied" },
        .{ 148, .{ .mode = "auto", .root = "sudo", .right = "Qwen4" }, "  auto mode   sudo   Qwen4" },
        .{ 40, .{ .mode = "auto", .right = all, .left = "ctrl+c again quits" }, "  auto   $0.42   ctrl+c again quits" },
        .{ 30, .{ .mode = "auto", .right = all, .left = "enter opens it   esc goes back" }, "  auto   enter opens it…" },
        .{ 148, .{ .right = "Qwen4" }, "  Qwen4" },
    }) |x| for ([_]bool{ true, false }) |color| {
        var d: Dock = .{ .gpa = a, .io = std.testing.io, .fd = -1, .cols = x[0], .rows = 20, .color = color, .scr = .{ .gpa = a, .width = x[0] } };
        defer d.free();
        // it stays while the menu is open, an empty row under that
        for ([_][]const Row{ &.{}, &.{.{ .name = "/commit", .note = "commit the changes", .on = true }} }) |menu| {
            var v = x[1];
            v.menu = menu;
            d.show(v);
            var b: [600]u8 = undefined;
            const row_ = d.was.get(d.was.n - 1);
            try std.testing.expectEqualStrings(x[2], @import("live.zig").strip(&b, row_));
            try std.testing.expect(d.inPlace(d.h - 1) and text.width(x[2]) <= x[0]);
            if (menu.len > 0) try std.testing.expect(d.was.get(d.was.n - 2).len == 0 and d.inMenu(d.h - 3) == @as(?usize, 0) and d.inMenu(d.h - 2) == null);
            if (color) try std.testing.expect(std.mem.indexOf(u8, row_, theme.live) == null or v.loose or v.root.len > 0);
        }
    };
}

test "chat dock: the mark, the mode and who answers are blue, the cursor stands before the words of an empty line, and # while Zinc has root" {
    const a = std.testing.allocator;
    var d: Dock = .{ .gpa = a, .io = std.testing.io, .fd = -1, .cols = 80, .rows = 20, .scr = .{ .gpa = a, .width = 80 } };
    defer d.free();
    const th = theme.from(.{ 0, 0, 0 }, true);
    d.th = &th;
    d.show(.{ .empty = "Ask", .mode = "auto", .right = "Qwen4   9 tok/s", .who = 5 });
    const blue = "\x1b[38;2;97;133;204m";
    try std.testing.expectEqualStrings(blue ++ theme.bold ++ theme.pick ++ theme.reset ++ "   " ++ theme.dim ++ "Ask" ++ theme.reset, d.was.get(d.was.n - 3));
    try std.testing.expectEqualStrings("  " ++ blue ++ theme.bold ++ "auto mode" ++ theme.reset ++ "   " ++ blue ++ "Qwen4" ++ theme.reset ++ theme.dim ++ "   9 tok/s" ++ theme.reset, d.was.get(d.was.n - 1));
    for ([_]usize{ 2, 4 }) |k| try std.testing.expect(std.mem.startsWith(u8, d.was.get(d.was.n - k), "\x1b[38;2;46;63;97m─"));
    try std.testing.expect(d.at_col == 2);
    var v: Dock.View = .{ .line = "make", .cur = 4 };
    v.says("auto");
    try std.testing.expect(v.root.len == 0 and std.mem.eql(u8, v.mode, "auto"));
    v.says("auto   sudo");
    d.show(v);
    try std.testing.expectEqualStrings("  " ++ theme.live ++ theme.bold ++ "auto mode" ++ theme.reset ++ "   " ++ theme.live ++ "sudo" ++ theme.reset, d.was.get(d.was.n - 1));
    try std.testing.expectEqualStrings(theme.live ++ theme.bold ++ "#" ++ theme.reset ++ " make", d.was.get(d.was.n - 3));
    d.show(.{ .line = "make", .cur = 4, .mode = "auto", .under = "  one\n", .listed = true });
    try std.testing.expect(std.mem.startsWith(u8, d.was.get(d.was.n - 5), theme.dim ++ theme.pick)); // the mark is in the list
}

test "chat dock: what is typed has a command and files in blue and code in sand, over the end of a row too; plain without colour" {
    const a = std.testing.allocator;
    const th = theme.from(.{ 0, 0, 0 }, true);
    const live = @import("live.zig");
    for ([_]bool{ true, false }) |color| {
        var d: Dock = .{ .gpa = a, .io = std.testing.io, .fd = -1, .cols = 23, .rows = 20, .color = color, .scr = .{ .gpa = a, .width = 23 } };
        defer d.free();
        d.th = &th;
        const line = "/help @a/b.zig `zig build test` ok";
        d.show(.{ .line = line, .cur = line.len, .mode = "auto" });
        var all: std.ArrayList(u8) = .empty;
        defer all.deinit(a);
        for (d.was.n - 4..d.was.n - 2) |i| try all.appendSlice(a, d.was.get(i));
        const named = "\x1b[38;2;157;188;245m";
        for ([_][]const u8{ named ++ theme.bold ++ "/help" ++ theme.reset, named ++ "@a/b.zig" ++ theme.reset, "\x1b[38;2;214;188;150mbuild test" }) |w|
            try std.testing.expectEqual(color, std.mem.indexOf(u8, all.items, w) != null);
        var b: [200]u8 = undefined;
        errdefer std.debug.print("{s}\n", .{live.strip(&b, all.items)});
        try std.testing.expect(std.mem.indexOf(u8, live.strip(&b, all.items), "build test` ok") != null);
    }
}

test "chat dock: at the start the text and what is known of other chats stand right over the line, and move nothing in it" {
    const a = std.testing.allocator;
    var d: Dock = .{ .gpa = a, .io = std.testing.io, .fd = -1, .cols = 60, .rows = 20, .scr = .{ .gpa = a, .width = 60 } };
    defer d.free();
    var past: std.ArrayList(u8) = .empty;
    try d.scr.?.add("\n  Zinc 1.1.3   ~/a\n", &past);
    d.stale = true;
    d.show(.{ .line = "typed", .cur = 5, .mode = "auto", .start = true });
    try std.testing.expectEqual(@as(usize, 4), d.h); // the two lines, what is typed, the last row
    try std.testing.expectEqual(@as(isize, -13), d.scr.?.at); // 16 rows for the text's three
    const row_ = d.rows - d.h + d.at_row;
    d.show(.{ .line = "typed", .cur = 5, .mode = "auto", .start = true, .recent = "  one\n  two\n" });
    try std.testing.expect(d.h == 7 and d.rows - d.h + d.at_row == row_ and d.at_col == 7);
    try std.testing.expect(d.inRecent(0) == @as(?usize, 0) and d.inRecent(1) == @as(?usize, 1) and d.inRecent(2) == null);
    try std.testing.expectEqualStrings("  two", d.was.get(1));
    // the chat has begun: its text stands at the top
    d.show(.{ .line = "typed", .cur = 5, .mode = "auto" });
    try std.testing.expect(d.scr.?.at == 0 and d.h == 17 and d.rows - d.h + d.at_row == row_ and d.inRecent(0) == null);
}

test "chat dock: a chunk is written up to its last whole character and sequence" {
    for ([_]struct { []const u8, usize }{
        .{ "abc", 3 },             .{ "ab\x1b", 2 },        .{ "ab\x1b[1", 2 },  .{ "ab\x1b[1m", 6 },
        .{ "a\xc3", 1 },           .{ "a\x1b[38;5;2", 1 },  .{ "\x1b[0m\n", 5 }, .{ "", 0 },
        .{ "a\x1b]9;x", 1 },       .{ "a\x1b]9;x\x07", 7 }, .{ "a\x1b_Gx", 1 },  .{ "a\x1b_Gx\x1b", 1 },
        .{ "a\x1b_Gx\x1b\\b", 8 },
    }) |c| try std.testing.expectEqual(c[1], whole(c[0]));
    try std.testing.expectEqual(@as(?u8, '\n'), lastShown("ab\n\x1b[0m"));
    try std.testing.expectEqual(@as(?u8, null), lastShown("\x1b[1m"));
    try std.testing.expectEqual(@as(?u8, '\n'), lastShown("a\n\x1b]52;c;QQ==\x07"));
}
