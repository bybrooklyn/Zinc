//! The bottom of the screen: what goes on, the line you type between two rules, and where
//! you are. The conversation scrolls in the rows above it (the terminal's scroll region),
//! into the terminal's own scrollback, or (`scr`) on a screen of its own that is gone when the
//! chat ends. Text for it goes through `w`; in the terminal's scrollback its place is kept with
//! ESC 7 while the cursor stands in the line. When this part takes more rows the text moves
//! up for it; when it takes fewer, text that is followed moves down into them at once (rows
//! scrolled up stay, and in the terminal's own history nothing can move back).
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
pub const text = @import("text.zig");
const wrap = @import("wrap.zig");
pub const theme = @import("theme.zig");
pub const term = @import("term.zig");
pub const Row = @import("../typing/menu.zig").Row;
const screen = @import("screen.zig");
pub const Pen = @import("cells.zig").Pen;
pub const Style = @import("cells.zig").Style;

const begin_name = @import("../who_answers/begin.zig").name;
const text_zig = @import("dock/text.zig");
const box_zig = @import("dock/box.zig");
const rows_zig = @import("dock/rows.zig");
const mouse_rows = @import("dock/mouse_rows.zig");

pub const View_ = struct {
    line: []const u8 = "",
    cur: usize = 0,
    sel: ?[2]usize = null, // of `line`, marked with the mouse: inverted, as in the text (screen.zig)
    /// shown dim while the line is empty; and behind its end, what Tab would add (menu.zig)
    empty: []const u8 = "",
    ghost: []const u8 = "",
    skills: []const @import("../slash_commands/commands.zig").Named = &.{}, // their names are commands too (typed.zig)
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
    steps: []const u8 = "", // over the line: the last finished steps and the one that runs, rows, a '\n' after each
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
pub const Rows = struct {
    b: std.ArrayList(u8) = .empty,
    ends: [512]usize = undefined,
    n: usize = 0,
    free: usize = 0, // empty rows from `free_at` on: the text has not needed them yet
    free_at: usize = 0,

    pub fn end(r: *Rows) void {
        if (r.n == r.ends.len) return;
        r.ends[r.n] = r.b.items.len;
        r.n += 1;
    }

    pub fn get(r: *const Rows, i: usize) []const u8 {
        return r.b.items[if (i == 0) 0 else r.ends[i - 1]..r.ends[i]];
    }

    pub fn clear(r: *Rows) void {
        r.b.clearRetainingCapacity();
        r.n = 0;
        r.free = 0;
    }

    /// `n` empty rows more (less than 0: fewer) at `at`.
    pub fn pad(r: *Rows, at: usize, n: isize) void {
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

    pub fn move(h: *Hit, by: isize) void {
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
    past: std.ArrayList(u8) = .empty, // a picture's data, for when this sheet shows

    pub fn deinit(s: *Sheet) void {
        s.pend.deinit(s.scr.gpa);
        s.past.deinit(s.scr.gpa);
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
    small_said: bool = false, // a window too small for the box was said once
    at_row: usize = 1, // the cursor in the box
    at_col: usize = 0,
    hidden: bool = false, // the cursor
    empty: bool = false, // nothing was written since Ctrl+L
    fresh: bool = true, // the text's place is at the start of a row, once all that waits is written
    ended: bool = true, // and as it stands now
    scr: ?screen.Screen = null, // the conversation, when it has a screen of its own
    adopted: bool = false, // a restart kept this screen and box: do not enter them anew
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

    /// The real size of the window, and the box clamped into it. No invented
    /// minimum: a 10-column pane is 10 wide here too, or every row wraps and
    /// the cursor math is off by the invented margin.
    pub fn takeSize(d: *Dock, s: term.Size) void {
        d.cols = @max(s.cols, 1);
        d.rows = @max(s.rows, 1);
        d.h = @min(d.h, d.rows -| 2);
    }

    /// Too small for the box (the line and its rules want about this).
    pub fn tooSmall(cols: usize, rows: usize) bool {
        return cols < 16 or rows < 6;
    }

    /// Make room at the bottom; the text goes on over it.
    pub fn start(d: *Dock) void {
        d.w = .{ .vtable = &.{ .drain = drain, .flush = flush }, .buffer = &d.buf };
        const s = term.size(d.fd);
        d.takeSize(s);
        if (d.far) if (term.reopen(d.fd)) |f| {
            d.own_fd = f;
            d.fd = f;
        };
        d.lock();
        defer d.unlock();
        d.o.clearRetainingCapacity();
        if (d.scr) |*x| {
            x.width = d.cols;
            if (!d.adopted) d.print("{s}", .{screen.enter});
        } else {
            if (!d.adopted) d.addN('\n', d.h);
            d.region();
        }
        if (d.keys) d.print("{s}", .{screen.keys_on});
        if (tooSmall(d.cols, d.rows) and !d.small_said) {
            d.small_said = true;
            d.print("This window is only {d} by {d}: too small for the box, so it stays cramped here. Make the window bigger if you can.\n", .{ d.cols, d.rows });
        }
        d.send();
    }

    // ---- the text above ----

    pub const pause = 33; // ms: 30 pictures a second are smooth, and a line can carry them;
    pub const pause_near = 16; // the terminal of this computer shows twice as many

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
            d.print("\x1b[m\x1b[{d};1H", .{d.rows -| d.h});
            if (!d.empty) d.addN('\n', d.rows -| d.h); // up into the scrollback, not away
            d.empty = true;
            d.print("\x1b[2J", .{});
            d.region();
            d.send();
        }
        d.was.clear();
    }

    // ---- pictures ----

    pub fn begin(d: *Dock) void {
        d.o.clearRetainingCapacity();
        d.pen = .{ .mono = d.mono };
    }

    /// A picture begins: the terminal shows it once it is closed, or at least no cursor that
    /// runs about. Where it began.
    pub fn open(d: *Dock) usize {
        const at = d.o.items.len;
        if (d.deep == 0) d.print("{s}", .{if (d.sync) "\x1b[?2026h" else "\x1b[?25l"});
        d.deep += 1;
        return at;
    }

    /// What it wrote starts at `from`. `cursor`: that alone changed.
    pub fn close(d: *Dock, at: usize, from: usize, cursor: bool) void {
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

    // ---- the rows down here ----

    // Text over the box: written, let up, scrolled (dock/text.zig)
    pub const stop = text_zig.stop;
    pub const free = text_zig.free;
    pub const lend = text_zig.lend;
    pub const lock = text_zig.lock;
    pub const unlock = text_zig.unlock;
    const drain = text_zig.drain;
    pub const flush = text_zig.flush;
    pub const keep = text_zig.keep;
    pub const take = text_zig.take;
    pub const news = text_zig.news;
    pub const rung = text_zig.rung;
    pub const took = text_zig.took;
    pub const takeSheet = text_zig.takeSheet;
    pub const turnTo = text_zig.turnTo;
    pub const front = text_zig.front;
    pub const paint = text_zig.paint;
    pub const flows = text_zig.flows;
    pub const flow = text_zig.flow;
    pub const words = text_zig.words;
    pub const grown = text_zig.grown;
    pub const passed = text_zig.passed;
    pub const due = text_zig.due;
    pub const soon = text_zig.soon;
    pub const still = text_zig.still;
    pub const swap = text_zig.swap;
    pub const hold = text_zig.hold;
    pub const scroll = text_zig.scroll;
    pub const marked = text_zig.marked;
    pub const page = text_zig.page;
    pub const below = text_zig.below;

    // The box with the line and what stands around it (dock/box.zig)
    pub const show = box_zig.show;
    pub const draw = box_zig.draw;
    pub const box = box_zig.box;
    pub const typed = box_zig.typed;
    pub const lines = box_zig.lines;
    pub const asking = box_zig.asking;
    pub const button = box_zig.button;
    pub const foot = box_zig.foot;

    // The rows under and over the line, one by one (dock/rows.zig)
    pub const jumps = rows_zig.jumps;
    pub const inJump = rows_zig.inJump;
    pub const quiet = rows_zig.quiet;
    pub const fill = rows_zig.fill;
    pub const scrTotal = rows_zig.scrTotal;
    pub const wide = rows_zig.wide;
    pub const put_rows = rows_zig.put_rows;
    pub const working = rows_zig.working;
    pub const lit = rows_zig.lit;
    pub const right = rows_zig.right;
    pub const rule = rows_zig.rule;
    pub const place = rows_zig.place;
    pub const dimOn = rows_zig.dimOn;
    pub const list = rows_zig.list;

    // What a row under the mouse is, and what goes to the terminal (dock/mouse_rows.zig)
    pub const inRecent = mouse_rows.inRecent;
    pub const inLine = mouse_rows.inLine;
    pub const inMenu = mouse_rows.inMenu;
    pub const inUnder = mouse_rows.inUnder;
    pub const inPlace = mouse_rows.inPlace;
    pub const inPanel = mouse_rows.inPanel;
    pub const wrapped = mouse_rows.wrapped;
    pub const row = mouse_rows.row;
    pub const fit = mouse_rows.fit;
    pub const resize = mouse_rows.resize;
    pub const region = mouse_rows.region;
    const park = mouse_rows.park;
    pub const print = mouse_rows.print;
    pub const put = mouse_rows.put;
    pub const addN = mouse_rows.addN;
    pub const send = mouse_rows.send;
};

/// As many of the parts of `s` as fit in `width`: they go from the end.
pub fn fitting(b: []u8, s: []const u8, width: usize) []const u8 {
    if (s.len > b.len) return "";
    var r = b[0..s.len];
    @memcpy(r, s);
    while (text.width(r) > width) r = if (std.mem.lastIndexOf(u8, r, text.sep)) |i| r[0..i] else r[0..0];
    return std.mem.trimEnd(u8, r, " ");
}

/// `s` without the spaces that stand past `width`.
pub fn clip(s: []const u8, width: usize) []const u8 {
    var n = s.len;
    while (n > 0 and s[n - 1] == ' ' and text.width(s[0..n]) > width) n -= 1;
    return s[0..n];
}

/// How much of `s` ends on a whole character and a whole escape sequence.
pub fn whole(s: []const u8) usize {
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
pub fn lastShown(s: []const u8) ?u8 {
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

test {
    _ = @import("dock_test.zig");
}
