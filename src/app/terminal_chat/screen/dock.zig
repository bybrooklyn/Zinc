//! The bottom of the screen: what goes on, the line you type between two rules, and where
//! you are. The conversation scrolls in the rows above it (the terminal's scroll region),
//! into the terminal's own scrollback, or (`scr`) on a screen of its own that is gone when the
//! chat ends. Text for it goes through `w`; in the terminal's scrollback its place is kept with
//! ESC 7 while the cursor stands in the line. When this part takes more rows the text moves
//! up for it; when it takes fewer they stay free, and the text goes on into them.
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

const View_ = struct {
    line: []const u8 = "",
    cur: usize = 0,
    /// shown dim while the line is empty; and behind its end, what Tab would add (menu.zig)
    empty: []const u8 = "",
    ghost: []const u8 = "",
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
    under_rows: usize = 0, // the most that the list of those at work had
    was_listed: bool = false,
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

/// As many of the parts of `s` as fit in `width`: the speed goes first, then those from the left on,
/// so that how full the chat is and what it cost stay the longest.
pub fn fitting(b: []u8, s: []const u8, width: usize) []const u8 {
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
    // subagents: a row that goes does not move the line; what the user looked up goes with its rows
    d.scr.?.top = null;
    const four = T.stands(&d, .{ .now = "Reading", .under = "  a\n  b\n  c\n  d\n" });
    try eq(four, T.stands(&d, .{ .now = "Reading", .under = "  b\n" }));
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
