//! The conversation on a screen of its own (docs/29): kept as it was written, so that it can be
//! scrolled, marked with the mouse and drawn again in a window of another size. Leaving the
//! chat gives the terminal back as it was before. dock.zig writes it, over its own rows.
const std = @import("std");
const text = @import("text.zig");
const cells = @import("cells.zig");
const theme = @import("theme.zig");
const Renderer = @import("render.zig").Renderer;
const Allocator = std.mem.Allocator;

/// (No line wraps by itself: a character that is wider there than here cannot push its row into the next.)
pub const enter = "\x1b[?1049h\x1b[?7l\x1b[H\x1b[2J\x1b[?1002h\x1b[?1006h";
pub const leave = "\x1b[?1002l\x1b[?1006l\x1b[r\x1b[?7h\x1b[?1049l";

/// Keys are told apart from now on, and named by a US keyboard too (kitty's protocol, flags 1 and
/// 4). Each screen of the terminal has its own setting: it comes after `enter`, and goes before `leave`.
pub const keys_on = "\x1b[>5u";
pub const keys_off = "\x1b[<u";

/// Text, changes, bars and lines across go as far as the window does. (No window is wider than this.)
pub const cap = 500;

/// The column before which text ends in a window of `width`: two are free at the right, as at the left.
pub fn edge(width: usize) usize {
    return if (width < 30) width -| 1 else @min(width, cap) - 2;
}

/// A table or a rule: where it stands in the text, and what it was drawn from. Or (`id`) a step of
/// the model's: when it is open, `src` is what stood there before.
const Block = struct { at: usize, to: usize = 0, margin: usize = 0, id: u32 = 0, open: bool = false, src: []u8 = &.{} };

const Row = struct { line: u32, from: u32, to: u32 }; // offsets in `b`: where its line begins, and its own part

/// How a line goes on in further rows of the window. It is written before the line (render.zig,
/// display.zig) and stays here: the text is wrapped anew when the window changes, and what is
/// copied is the line itself, without what is ours in it.
pub const Flow = struct {
    own: usize = 0, // columns at its start that are ours (margin, bar, line number), no text
    hang: usize = 0, // where its further rows begin; a bar in the columns before is there in each
    most: usize = 0, // the last column for prose; 0: all of them
    cut: bool = false, // anywhere, as code is, and not between words

    pub fn format(f: Flow, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("\x1b[{d};{d};{d};{d}z", .{ f.own, f.hang, f.most, @intFromBool(f.cut) });
    }

    /// The one that stands before a line. Without: as a terminal does it.
    pub fn of(line: []const u8) Flow {
        var f: Flow = .{ .cut = true };
        if (!std.mem.startsWith(u8, line, "\x1b[")) return f;
        const n = seq(line);
        if (line[n - 1] != 'z') return f;
        var it = std.mem.splitScalar(u8, line[2 .. n - 1], ';');
        for ([_]*usize{ &f.own, &f.hang, &f.most }) |x| x.* = std.fmt.parseInt(usize, it.next() orelse return .{}, 10) catch 0;
        f.cut = std.mem.eql(u8, it.next() orelse "", "1");
        return f;
    }
};
pub const Spot = struct { row: usize, col: usize };
/// Words that lie over the text, in one row of the window (at_mouse.zig).
pub const Lay = struct { y: usize, x: usize, w: usize, s: []const u8 };
const Shown = struct { s: std.ArrayList(u8) = .empty, known: bool = false }; // what stands in a row of the window

pub const Screen = struct {
    gpa: Allocator,
    b: std.ArrayList(u8) = .empty, // the text with its colours; a line does not count on the one before
    rows: std.ArrayList(Row) = .empty,
    width: usize = 80,
    th: *const theme.Theme = &.{},
    old: std.ArrayList(theme.Theme) = .empty, // those before: the text still has their tones
    max: usize = 6 << 20, // bytes kept
    held: usize = 0, // and so many more, where one line has all of them
    style: std.ArrayList(u8) = .empty, // the colours that are on at the end of `b`
    owed: bool = false, // ... which the new line has not got yet
    top: ?usize = null, // the first row shown; null: the newest rows
    low: bool = false, // few rows stand right above the box, not at the top of the window
    /// While the newest rows show: the first one of them never lies before this one. What went up does
    /// not come down again when the box takes fewer rows; the text goes on into those.
    base: usize = 0,
    floor: usize = 0, // the same for a moment (dock.zig)
    lit: ?usize = null, // the model's words come up letter by letter: so much of `b` shows (stream.zig)
    cuts: usize = 0, // so often text before the end was changed
    mark: ?[2]Spot = null, // from where the button went down to where it is
    /// Over the text of a window that is scrolled up: in its first row the message of the user's that this
    /// is the answer to, in its last one the way back (dock.zig; "": it stands elsewhere).
    foot: [500]u8 = undefined, // (with the empty columns before it)
    foot_n: usize = 0,
    over: [2]bool = .{ false, false }, // whether they stood there in the last picture
    more: bool = false, // text came since it was scrolled up
    lay: ?Lay = null,
    wipe: usize = filled, // the big name (logo.zig): so many columns of it show
    drawn: std.ArrayList(Shown) = .empty,
    high: usize = 0, // the window's rows when it was drawn (0: nothing of it stands)
    at: isize = 0, // the row that stands in its first one
    tmp: std.ArrayList(u8) = .empty,
    blocks: std.ArrayList(Block) = .empty,
    anew: ?struct { id: u32, at: usize } = null, // what comes now takes the place of that step
    from: usize = 0, // where the text changed: it is wrapped again from there

    /// Before a block, with its margin and its source, and alone behind it (render.zig).
    pub const block = "\x1b]z";
    /// Behind text that came just now from the model: it need not show all at once.
    pub const flowing = block ++ "f\x07";
    pub const filled = std.math.maxInt(usize);

    pub fn deinit(s: *Screen) void {
        for ([_]*std.ArrayList(u8){ &s.b, &s.style, &s.tmp }) |l| l.deinit(s.gpa);
        s.rows.deinit(s.gpa);
        for (s.drawn.items) |*x| x.s.deinit(s.gpa);
        s.drawn.deinit(s.gpa);
        for (s.blocks.items) |x| s.gpa.free(x.src);
        s.blocks.deinit(s.gpa);
        s.old.deinit(s.gpa);
    }

    /// More text, whole characters and sequences. What is for the terminal itself (a picture's
    /// data, the clipboard) goes into `past`.
    pub fn add(s: *Screen, t: []const u8, past: *std.ArrayList(u8)) !void {
        const open_ = if (s.b.items.len > 0 and s.b.items[s.b.items.len - 1] != '\n') s.rows.getLastOrNull() else null;
        const line = if (open_) |r| r.line else s.b.items.len;
        s.from = line;
        const old = s.lit orelse s.b.items.len;
        const cuts = s.cuts;
        s.lit = null;
        defer if (std.mem.endsWith(u8, t, flowing) and s.top == null and cuts == s.cuts and old < s.b.items.len) {
            s.lit = old;
        };
        var i: usize = 0;
        while (i < t.len) {
            const j = i;
            switch (t[i]) {
                0x1b => {
                    i += seq(t[i..]);
                    const e = t[j..i];
                    if (e.len < 3) continue;
                    if (std.mem.startsWith(u8, e, block)) {
                        try s.noted(e[block.len .. e.len - 1]);
                        continue;
                    }
                    if (e[1] == ']' or e[1] == '_') try past.appendSlice(s.gpa, e);
                    if (e[1] != '[') continue;
                    if (e[e.len - 1] == 'z') try s.b.appendSlice(s.gpa, e);
                    if (e[e.len - 1] != 'm' and e[e.len - 1] != 'X') continue;
                    if (e[e.len - 1] == 'X') try s.pay() else try s.tint(e);
                    if (!s.owed) try s.b.appendSlice(s.gpa, e);
                },
                '\n' => {
                    if (s.style.items.len > 0 and !s.owed) try s.b.appendSlice(s.gpa, theme.reset);
                    try s.b.append(s.gpa, '\n');
                    s.owed = s.style.items.len > 0;
                    i += 1;
                },
                '\t' => {
                    try s.pay();
                    try s.b.appendSlice(s.gpa, "    ");
                    i += 1;
                },
                0...8, 0x0b...0x1a, 0x1c...0x1f, 0x7f => i += 1,
                else => {
                    while (i < t.len and t[i] >= 0x20 and t[i] != 0x7f) i += 1;
                    try s.pay();
                    try s.b.appendSlice(s.gpa, t[j..i]);
                },
            }
        }
        const n = s.rows.items.len;
        if (open_ != null and s.from == line) try s.wrapOn(open_.?) else try s.wrap(s.from);
        if (s.top != null and s.rows.items.len > n) s.more = true;
        if (s.b.items.len > s.max + s.held) try s.shorten();
    }

    fn noted(s: *Screen, t: []const u8) !void {
        if (t.len == 0) {
            if (s.anew) |x| return s.renew(x.id, x.at);
            var i = s.blocks.items.len;
            while (i > 0) { // (the innermost that is not closed)
                i -= 1;
                if (s.blocks.items[i].to == 0) {
                    s.blocks.items[i].to = s.b.items.len;
                    break;
                }
            }
            return;
        }
        if (std.mem.eql(u8, t, "f")) return;
        if (std.mem.eql(u8, t, "w")) {
            s.wipe = 0;
            return;
        }
        if (std.mem.startsWith(u8, t, "u;")) {
            s.anew = .{ .id = std.fmt.parseInt(u32, t[2..], 10) catch 0, .at = s.b.items.len };
            return;
        }
        if (std.mem.startsWith(u8, t, "s;")) return s.blocks.append(s.gpa, .{ .at = s.b.items.len, .id = std.fmt.parseInt(u32, t[2..], 10) catch 0 });
        const semi = std.mem.indexOfScalarPos(u8, t, 1, ';') orelse return;
        const src = try s.gpa.dupe(u8, t[semi + 1 ..]);
        errdefer s.gpa.free(src);
        try s.blocks.append(s.gpa, .{ .at = s.b.items.len, .margin = std.fmt.parseInt(usize, t[1..semi], 10) catch 0, .src = src });
    }

    /// What was written since `at` stands where step `id` did (one that is open keeps its rows).
    fn renew(s: *Screen, id: u32, at: usize) !void {
        s.anew = null;
        const new = try s.gpa.dupe(u8, s.b.items[at..]);
        defer s.gpa.free(new);
        s.b.items.len = at;
        s.from = @min(s.from, at); // (it may have come in several parts)
        const i = s.step(id) orelse return;
        const x = &s.blocks.items[i];
        if (x.open and new.len > 0) {
            const src = try s.gpa.dupe(u8, new);
            s.gpa.free(x.src);
            x.src = src;
            return;
        }
        s.from = @min(s.from, x.at);
        var none: ?u32 = null;
        try s.swap(i, new, &none);
        if (new.len == 0) {
            s.gpa.free(s.blocks.items[i].src);
            _ = s.blocks.orderedRemove(i);
        }
    }

    /// The blocks as they are in a window of this width. `keep`: a place in the text, moved along.
    fn redraw(s: *Screen, keep: *?u32) !void {
        var i = s.blocks.items.len;
        while (i > 0) {
            i -= 1;
            const x = &s.blocks.items[i];
            if (x.to <= x.at or x.id > 0) continue; // (its end is still to come; a step wraps as text does)
            var out: std.Io.Writer.Allocating = .init(s.gpa);
            defer out.deinit();
            var r: Renderer = .{ .out = &out.writer, .width = edge(s.width), .margin = x.margin, .flows = true, .redrawn = true, .gpa = s.gpa, .th = s.th };
            r.feed(x.src) catch continue;
            r.finish() catch continue;
            try s.swap(i, out.written(), keep);
        }
    }

    /// Other text for a block. What stands behind it moves, `keep` too.
    fn swap(s: *Screen, i: usize, new: []const u8, keep: *?u32) !void {
        const x = &s.blocks.items[i];
        const was = x.to;
        s.lit = null;
        s.cuts += 1;
        try s.b.replaceRange(s.gpa, x.at, was - x.at, new);
        x.to = x.at + new.len;
        while (i + 1 < s.blocks.items.len and s.blocks.items[i + 1].at < was) s.gpa.free(s.blocks.orderedRemove(i + 1).src); // (what stood in it)
        const moved = struct {
            fn f(n: usize, from: usize, to: usize) usize {
                return n + to - from;
            }
        }.f;
        for (s.blocks.items, 0..) |*y, k| if (k != i) {
            if (y.at >= was) y.at = moved(y.at, was, x.to);
            if (y.to >= was) y.to = moved(y.to, was, x.to); // (and the one it stands in)
        };
        if (keep.*) |k| keep.* = if (k >= was) @intCast(moved(k, was, x.to)) else @min(k, @as(u32, @intCast(x.at)));
    }

    // ---- steps that open ----

    fn step(s: *const Screen, id: u32) ?usize {
        for (s.blocks.items, 0..) |x, i| if (id > 0 and x.id == id and x.to > x.at) return i;
        return null;
    }

    /// The step that stands at a spot (0: none), and whether its row says that there is more.
    /// `l` over the row in `tmp`. The colours of the text go on behind it.
    fn laid(s: *Screen, l: Lay) !void {
        const gpa = s.gpa;
        var o: std.ArrayList(u8) = .empty;
        defer o.deinit(gpa);
        var on: std.ArrayList(u8) = .empty; // the colours at a place
        defer on.deinit(gpa);
        const t = s.tmp.items;
        var col: usize = 0;
        var k: usize = 0;
        while (k < t.len) { // what stays before it
            if (t[k] == 0x1b) {
                const e = t[k..][0..seq(t[k..])];
                try colour(gpa, &on, e);
                try o.appendSlice(gpa, e);
                k += e.len;
                continue;
            }
            const j = text.next(t, k);
            const w = text.seqWidth(t[k..j]);
            if (col + w > l.x) break;
            try o.appendSlice(gpa, t[k..j]);
            col += w;
            k = j;
        }
        try o.appendSlice(gpa, theme.reset);
        try o.appendNTimes(gpa, ' ', l.x - col);
        try o.print(gpa, "{s}{s}", .{ l.s, theme.reset });
        while (k < t.len and col < l.x + l.w) { // what lies under it
            if (t[k] == 0x1b) {
                const e = t[k..][0..seq(t[k..])];
                try colour(gpa, &on, e);
                if (e[e.len - 1] != 'm') try o.appendSlice(gpa, e);
                k += e.len;
                continue;
            }
            const j = text.next(t, k);
            col += text.seqWidth(t[k..j]);
            k = j;
        }
        try o.appendNTimes(gpa, ' ', col -| (l.x + l.w)); // (half a wide letter)
        try o.appendSlice(gpa, on.items);
        try o.appendSlice(gpa, t[k..]);
        s.tmp.clearRetainingCapacity();
        try s.tmp.appendSlice(gpa, o.items);
    }

    fn colour(gpa: Allocator, on: *std.ArrayList(u8), e: []const u8) !void {
        if (e[e.len - 1] != 'm') return;
        if (std.mem.eql(u8, e, theme.reset)) on.clearRetainingCapacity() else try on.appendSlice(gpa, e);
    }

    /// Whether it shows that a click there takes something: a file (they are blue), a link, the first line
    /// of a step or the one that says there is more of it.
    pub fn takes(s: *const Screen, a: Allocator, p: Spot) bool {
        if (p.row >= s.rows.items.len) return false;
        const r = s.rows.items[p.row];
        const b = s.b.items;
        var col = s.textAt(r);
        if (p.col < col) return false;
        var blue = false;
        var k: usize = r.line;
        while (k < r.to) {
            if (b[k] == 0x1b) {
                const n = seq(b[k..r.to]);
                if (b[k + n - 1] == 'm') blue = std.mem.eql(u8, b[k..][0..n], theme.code) or (blue and !std.mem.eql(u8, b[k..][0..n], theme.reset));
                k += n;
                continue;
            }
            const j = text.next(b, k);
            if (k >= r.from) {
                col += text.seqWidth(b[k..j]);
                if (p.col < col) break;
            }
            k = j;
        } else return false; // (behind its end)
        if (blue) return true;
        const x = s.stepAt(p);
        if (x.id > 0 and (x.more or x.first)) return true;
        const line = b[r.line .. std.mem.indexOfScalarPos(u8, b, r.line, '\n') orelse b.len];
        return std.mem.indexOf(u8, line, "://") != null and (s.linkAt(a, p) catch null) != null;
    }

    pub fn stepAt(s: *const Screen, p: Spot) struct { id: u32 = 0, more: bool = false, first: bool = false } {
        if (p.row >= s.rows.items.len or p.col >= s.width) return .{};
        const r = s.rows.items[p.row];
        var k_ = s.blocks.items.len;
        while (k_ > 0) { // the innermost
            k_ -= 1;
            const x = s.blocks.items[k_];
            if (x.id > 0 and r.line >= x.at and r.line < x.to) {
                var k: usize = r.line;
                while (k < r.to) k += if (s.b.items[k] == 0x1b) seq(s.b.items[k..]) else if (s.b.items[k] == ' ') 1 else break;
                return .{ .id = x.id, .more = std.mem.startsWith(u8, s.b.items[k..r.to], "…"), .first = r.line == x.at };
            }
        }
        return .{};
    }

    /// The whole line under a spot, over all its rows and without its colours, and where in it that is.
    pub fn under(s: *const Screen, a: Allocator, p: Spot) !?struct { line: []const u8, at: usize } {
        if (p.row >= s.rows.items.len) return null;
        const r = s.rows.items[p.row];
        const b = s.b.items;
        const end = std.mem.indexOfScalarPos(u8, b, r.line, '\n') orelse b.len;
        var line: std.ArrayList(u8) = .empty; // without colours
        var at: ?usize = null;
        var col = s.textAt(r);
        var k: usize = r.line;
        while (k < end) {
            const j = k + if (b[k] == 0x1b) seq(b[k..end]) else text.next(b, k) - k;
            if (b[k] != 0x1b) {
                if (k >= r.from and k < r.to) {
                    if (p.col >= col and p.col < col + text.seqWidth(b[k..j])) at = line.items.len;
                    col += text.seqWidth(b[k..j]);
                }
                try line.appendSlice(a, b[k..j]);
            }
            k = j;
        }
        return .{ .line = line.items, .at = at orelse return null };
    }

    /// The web address at a spot, whole also where it goes over several rows; null: there is none.
    pub fn linkAt(s: *const Screen, a: Allocator, p: Spot) !?[]const u8 {
        const u = try s.under(a, p) orelse return null;
        const line = u.line;
        const i = u.at;
        const stop = " \t<>\"'`|{}";
        if (std.mem.indexOfScalar(u8, stop, line[i]) != null) return null;
        const from = if (std.mem.lastIndexOfAny(u8, line[0..i], stop)) |x| x + 1 else 0;
        const word = line[from .. std.mem.indexOfAnyPos(u8, line, i, stop) orelse line.len];
        const http = std.mem.indexOf(u8, word, "https://") orelse std.mem.indexOf(u8, word, "http://") orelse return null;
        if (from + http > i) return null; // (what stands before it: "(see")
        var url = word[http..];
        while (url.len > 0) { // the sentence goes on behind it
            const c = url[url.len - 1];
            const open_ = std.mem.count(u8, url, "(") >= std.mem.count(u8, url, ")");
            if (std.mem.indexOfScalar(u8, ".,;:!?", c) == null and !(c == ')' and !open_)) break;
            url.len -= 1;
        }
        return if (url.len > "https://".len) url else null;
    }

    /// For the key: the last step that a window of `h` rows shows, else the last of all; 0: there is none.
    pub fn stepNear(s: *const Screen, h: usize) u32 {
        const all = s.rows.items;
        if (all.len == 0) return 0;
        const a: usize = @intCast(@max(s.at, 0));
        const top = all[@min(a, all.len - 1)].line;
        const end = all[@min(a + h -| 1, all.len - 1)].to;
        var last: u32 = 0;
        var i = s.blocks.items.len;
        while (i > 0) {
            i -= 1;
            const x = s.blocks.items[i];
            if (x.id == 0 or x.to <= x.at) continue;
            const inside = for (s.blocks.items[0..i]) |y| {
                if (y.id > 0 and y.at <= x.at and y.to >= x.to) break true;
            } else false;
            if (inside) continue;
            if (last == 0) last = x.id;
            if (x.at <= end and x.to > top) return x.id;
        }
        return last;
    }

    pub fn isOpen(s: *const Screen, id: u32) bool {
        return if (s.step(id)) |i| s.blocks.items[i].open else false;
    }

    /// Step `id` opens where it stands: `more` comes under its rows, or (`anew`) instead of them.
    /// False: that is all there is.
    pub fn open(s: *Screen, id: u32, more: []const u8, anew: bool) !bool {
        const i = s.step(id) orelse return false;
        const x = &s.blocks.items[i];
        if (x.open) return false;
        var t: Screen = .{ .gpa = s.gpa, .width = s.width }; // (as text that is written comes in)
        defer t.deinit();
        var past: std.ArrayList(u8) = .empty;
        defer past.deinit(s.gpa);
        if (!anew) try t.b.appendSlice(s.gpa, s.b.items[x.at..x.to]);
        const from = t.b.items.len;
        if (from > 0) try t.wrap(0);
        try t.add(more, &past);
        if (t.b.items.len == from or (anew and try s.alike(s.b.items[x.at..x.to], t.b.items))) return false;
        const old = try s.gpa.dupe(u8, s.b.items[x.at..x.to]);
        errdefer s.gpa.free(old);
        try s.blocks.ensureUnusedCapacity(s.gpa, t.blocks.items.len);
        try s.inPlace(i, t.b.items);
        const y = &s.blocks.items[i];
        y.src = old;
        y.open = true;
        for (t.blocks.items, 1..) |z, n| { // the steps in it, each to be opened by itself
            var c = z;
            c.at += y.at;
            c.to += y.at;
            s.blocks.insertAssumeCapacity(i + n, c);
        }
        t.blocks.items.len = 0;
        return true;
    }

    pub fn fold(s: *Screen, id: u32) !void {
        const i = s.step(id) orelse return;
        const x = &s.blocks.items[i];
        if (!x.open) return;
        const src = x.src;
        defer s.gpa.free(src);
        x.src = &.{};
        x.open = false;
        try s.inPlace(i, src);
    }

    /// The rows over it stay where they are.
    fn inPlace(s: *Screen, i: usize, new: []const u8) !void {
        const n = s.rows.items.len;
        var keep: ?u32 = if (n == 0) null else s.rows.items[@min(n - 1, @as(usize, @intCast(@max(s.at, 0))))].from;
        const from = s.blocks.items[i].at;
        try s.swap(i, new, &keep);
        try s.wrap(from);
        s.mark = null;
        const top = for (s.rows.items, 0..) |r, k| {
            if (r.to >= keep orelse 0) break k;
        } else 0;
        s.base = @min(s.base, top);
        s.top = if (top >= s.total() -| s.high) null else top;
    }

    /// The same words, whatever their colours and rows.
    fn alike(s: *Screen, a: []const u8, b: []const u8) !bool {
        var two: [2]std.ArrayList(u8) = @splat(.empty);
        defer for (&two) |*l| l.deinit(s.gpa);
        for ([_][]const u8{ a, b }, &two) |t, *l| {
            var k: usize = 0;
            while (k < t.len) {
                const j = k + if (t[k] == 0x1b) seq(t[k..]) else 1;
                if (t[k] > ' ') if (t[k] != 0x1b) try l.append(s.gpa, t[k]);
                k = j;
            }
        }
        return std.mem.eql(u8, two[0].items, two[1].items);
    }

    /// The colours that go on over the end of a line.
    fn pay(s: *Screen) !void {
        if (s.owed) try s.b.appendSlice(s.gpa, s.style.items);
        s.owed = false;
    }

    fn tint(s: *Screen, e: []const u8) !void {
        const p = e[2 .. e.len - 1];
        const off = p.len == 0 or std.mem.eql(u8, p, "0");
        if (off or std.mem.startsWith(u8, p, "0;")) s.style.clearRetainingCapacity();
        if (!off) try s.style.appendSlice(s.gpa, e);
        if (s.style.items.len == 0) s.owed = false;
    }

    /// The rows of all lines from the offset `from` on.
    fn wrap(s: *Screen, from: usize) !void {
        const b = s.b.items;
        while (s.rows.items.len > 0 and s.rows.items[s.rows.items.len - 1].line >= from) s.rows.items.len -= 1;
        var line = from;
        while (line < b.len) {
            const end = std.mem.indexOfScalarPos(u8, b, line, '\n') orelse b.len;
            try s.wrapLine(line, end);
            line = end + 1;
        }
    }

    /// The same after the last line grew: the rows before its last one stay. (A line can have
    /// megabytes, and it comes word by word.)
    fn wrapOn(s: *Screen, last: Row) !void {
        s.rows.items.len -= 1;
        const end = std.mem.indexOfScalarPos(u8, s.b.items, last.from, '\n') orelse s.b.items.len;
        try s.wrapFrom(last.line, last.from, end);
        if (end < s.b.items.len) try s.wrap(end + 1);
    }

    fn wrapLine(s: *Screen, line: usize, end: usize) !void {
        return s.wrapFrom(line, line, end);
    }

    /// The rows of a line from the one that begins at `from`.
    fn wrapFrom(s: *Screen, line: usize, from: usize, end: usize) !void {
        const b = s.b.items;
        const f = Flow.of(b[line..end]);
        const hang = s.hangs(f);
        const last = if (f.most > 0) @min(f.most, edge(s.width)) else if (f.cut and s.width < 30) s.width else edge(s.width);
        var start = from;
        var i = from;
        var w: usize = if (from == line) 0 else hang;
        var lead = if (from == line) @max(hang, f.own) else hang; // no row ends before this column
        var gap: ?[2]usize = null; // the last spaces in the row: it can end before them, and go on after them
        while (i < end) {
            if (b[i] == 0x1b) {
                i += seq(b[i..end]);
                continue;
            }
            const j = @min(text.next(b, i), end);
            const c = text.seqWidth(b[i..j]);
            const space = b[i] == ' ' and !f.cut;
            if (space and w >= lead) {
                const first = if (gap) |g| (if (g[1] == i) g[0] else i) else i; // (apart: `gap = .{...gap...}` reads what it has begun to write)
                gap = .{ first, j };
            } else if (c == 2 and !f.cut and w > lead) gap = .{ i, i }; // (日本語 has no spaces)
            if (!space and w + c > last and w > lead) {
                const g = gap orelse .{ i, i };
                try s.rows.append(s.gpa, .{ .line = @intCast(line), .from = @intCast(start), .to = @intCast(g[0]) });
                start = g[1];
                lead = hang;
                w = hang + wide(b[start..i]);
                gap = null;
                if (w + c > last and w > lead) continue; // (what was carried over fills this row already)
            }
            w += c;
            i = j;
        }
        // spaces that stand past the edge do not show
        const to = if (w > last) if (gap) |g| (if (g[1] == end) g[0] else end) else end else end;
        try s.rows.append(s.gpa, .{ .line = @intCast(line), .from = @intCast(start), .to = @intCast(to) });
    }

    fn hangs(s: *const Screen, f: Flow) usize {
        return @min(f.hang, s.width / 2);
    }

    /// Where the text of row `r` begins.
    fn textAt(s: *const Screen, r: Row) usize {
        return if (r.from == r.line) 0 else s.hangs(.of(s.b.items[r.line..r.to]));
    }

    fn wide(t: []const u8) usize {
        var w: usize = 0;
        var i: usize = 0;
        while (i < t.len) {
            const j = if (t[i] == 0x1b) i + seq(t[i..]) else text.next(t, i);
            if (t[i] != 0x1b) w += text.seqWidth(t[i..j]);
            i = j;
        }
        return w;
    }

    /// Too long: the oldest quarter goes.
    fn shorten(s: *Screen) !void {
        s.held = 0;
        const cut = (std.mem.indexOfScalarPos(u8, s.b.items, s.b.items.len - s.max / 4 * 3, '\n') orelse {
            s.held = s.b.items.len + s.max / 4 - s.max; // (looked for again when it has grown as much)
            return;
        }) + 1;
        const n = for (s.rows.items, 0..) |r, i| {
            if (r.line >= cut) break i;
        } else s.rows.items.len;
        s.b.replaceRangeAssumeCapacity(0, cut, "");
        var gone: usize = 0;
        for (s.blocks.items) |*x| {
            if (x.at < cut) {
                s.gpa.free(x.src);
                gone += 1;
            } else {
                x.at -= cut;
                x.to -|= cut;
            }
        }
        s.blocks.replaceRangeAssumeCapacity(0, gone, &.{});
        s.rows.replaceRangeAssumeCapacity(0, n, &.{});
        for (s.rows.items) |*r| r.* = .{ .line = r.line - @as(u32, @intCast(cut)), .from = r.from - @as(u32, @intCast(cut)), .to = r.to - @as(u32, @intCast(cut)) };
        if (s.top) |t| s.top = t -| n;
        s.mark = null;
        s.base -|= n;
        s.floor = 0;
        s.lit = null;
        s.cuts += 1;
        s.at -= @intCast(n);
    }

    /// Another width; the rows shown stay about where they are.
    pub fn resize(s: *Screen, width: usize) !void {
        var keep: ?u32 = if (s.top) |t| (if (t < s.rows.items.len) s.rows.items[t].from else null) else null;
        s.width = @max(width, 2);
        try s.redraw(&keep);
        try s.wrap(0);
        s.top = if (keep) |k| for (s.rows.items, 0..) |r, i| {
            if (r.to >= k) break i;
        } else null else null;
        s.base = 0;
        s.floor = 0;
        s.lit = null;
        s.mark = null;
        s.forget();
    }

    /// The window was cleared: everything is written again.
    pub fn forget(s: *Screen) void {
        for (s.drawn.items) |*x| x.known = false;
        s.high = 0;
    }

    /// Rows, with an empty one behind them, also while the last line is still being written: what
    /// stands under the text does not move when that ends.
    pub fn total(s: *const Screen) usize {
        return s.up() + 1;
    }

    /// The rows of which something shows.
    fn up(s: *const Screen) usize {
        var n = s.rows.items.len;
        if (s.lit) |l| while (n > 0 and s.rows.items[n - 1].from >= l) {
            n -= 1;
        };
        return n;
    }

    /// Letters that do not show yet.
    pub fn dark(s: *const Screen) usize {
        var n: usize = 0;
        var i = s.lit orelse return 0;
        const b = s.b.items;
        while (i < b.len) i = if (b[i] == 0x1b) i + seq(b[i..]) else blk: {
            n += @intFromBool(b[i] != '\n');
            break :blk text.next(b, i);
        };
        return n;
    }

    /// `n` letters more, with what stands behind them and is none.
    pub fn light(s: *Screen, n: usize) void {
        var i = s.lit orelse return;
        var k = n;
        const b = s.b.items;
        while (i < b.len) {
            const none = b[i] == 0x1b or b[i] == '\n';
            if (!none and k == 0) break;
            k -= @intFromBool(!none);
            i = if (b[i] == 0x1b) i + seq(b[i..]) else text.next(b, i);
        }
        s.lit = if (i < b.len) i else null;
    }

    /// The first row of a window of `h` rows that shows the newest.
    pub fn topmost(s: *const Screen, h: usize) usize {
        const n = s.total();
        return @max(@min(@max(s.base, s.floor), n - 1), n -| h);
    }

    pub fn scroll(s: *Screen, by: isize, h: usize) void {
        const end = s.total() -| h;
        const to = @as(isize, @intCast(@min(s.top orelse s.topmost(h), end))) + by;
        s.top = if (to >= end) null else @intCast(@max(to, 0));
    }

    /// Rows under the window, when it does not show the newest.
    pub fn below(s: *const Screen, h: usize) usize {
        return if (s.top) |t| s.total() -| (t + h) else 0;
    }

    /// Write a window of `h` rows, what changed in it.
    pub fn draw(s: *Screen, o: *std.ArrayList(u8), pen: *cells.Pen, h: usize) !void {
        const n = s.total();
        const end = n -| h;
        if (s.top) |t| if (t >= end) {
            s.top = null; // (the box took fewer rows: the newest shows, and what comes is followed)
        };
        // (few rows stand at the top of the window, or, `low`, right above the box)
        const at = if (s.low) @as(isize, @intCast(@min(s.top orelse end, end))) - @as(isize, @intCast(h -| n)) else @as(isize, @intCast(s.top orelse s.topmost(h)));
        if (s.top == null) s.more = false;
        const head = s.asked();
        const over = [2]bool{ head != null, s.top != null and s.foot_n > 0 };
        const all = @max(s.high, h);
        while (s.drawn.items.len < all) try s.drawn.append(s.gpa, .{});
        const d = s.drawn.items;
        for (d[s.high..]) |*x| x.known = false; // (the box stood there)
        // the terminal moves what only moves
        const by = at - s.at;
        const k: usize = @intCast(@abs(by));
        // (but those two, which stay)
        const a: usize = @intFromBool(over[0] and s.over[0]);
        const z = all - @as(usize, @intFromBool(over[1] and s.over[1] and s.high == h));
        if (s.high > 0 and k > 0 and a + k < z) {
            try pen.off(s.gpa, o);
            try o.print(s.gpa, "\x1b[{d};{d}r\x1b[{d}{s}\x1b[r", .{ a + 1, z, k, if (by > 0) "S" else "T" });
            pen.at = null;
            std.mem.rotate(Shown, d[a..z], if (by > 0) k else z - a - k);
            for (if (by > 0) d[z - k .. z] else d[a..][0..k]) |*x| {
                x.known = true;
                x.s.clearRetainingCapacity();
            }
        }
        s.high = h;
        s.at = at;
        s.over = over;
        const shown = s.up();
        for (d[0..h], 0..) |*x, y| {
            const i = at + @as(isize, @intCast(y));
            s.tmp.clearRetainingCapacity();
            if (y == 0 and over[0]) try s.putAsked(head.?) else if (y + 1 == h and over[1]) {
                try s.tmp.appendSlice(s.gpa, s.foot[0..s.foot_n]);
            } else if (i >= 0 and i < shown) try s.put(@intCast(i));
            if (s.lay) |l| if (l.y == y) try s.laid(l);
            if (x.known and std.mem.eql(u8, x.s.items, s.tmp.items)) continue;
            try pen.row(s.gpa, o, y + 1, if (x.known) x.s.items else null, s.tmp.items, s.width);
            std.mem.swap(std.ArrayList(u8), &x.s, &s.tmp);
            x.known = true;
        }
    }

    /// The row where the message begins that the window's first row belongs to, when that has gone out
    /// of the window; null: nothing is scrolled up, or it stands there.
    pub fn asked(s: *const Screen) ?usize {
        var i = s.top orelse return null;
        if (i >= s.rows.items.len) return null;
        const from = i;
        while (true) : (i -= 1) {
            const r = s.rows.items[i];
            if (r.from == r.line and s.sent(r)) return if (i == from) null else i;
            if (i == 0) return null;
        }
    }

    /// Whether a message of the user's begins there: its mark stands in the margin, and alone has its
    /// colour (a command is all of one).
    fn sent(s: *const Screen, r: Row) bool {
        const t = s.b.items[r.from..r.to];
        var i: usize = 0;
        while (i < t.len and t[i] == 0x1b) i += seq(t[i..]);
        return std.mem.startsWith(u8, t[i..], theme.pick ++ "\x1b");
    }

    /// The message that begins in row `i`, as one dim row.
    fn putAsked(s: *Screen, i: usize) !void {
        const b = s.b.items;
        const line = s.rows.items[i].line;
        const end = std.mem.indexOfScalarPos(u8, b, line, '\n') orelse b.len;
        const most = edge(s.width) -| 1;
        try s.tmp.appendSlice(s.gpa, theme.dim);
        var w: usize = 0;
        var k: usize = line;
        while (k < end) {
            const j = k + if (b[k] == 0x1b) seq(b[k..end]) else text.next(b, k) - k;
            if (b[k] != 0x1b) {
                w += text.seqWidth(b[k..j]);
                if (w > most) {
                    try s.tmp.appendSlice(s.gpa, "…");
                    break;
                }
                try s.tmp.appendSlice(s.gpa, b[k..j]);
            }
            k = j;
        }
        try s.tmp.appendSlice(s.gpa, theme.reset);
    }

    /// Row `i` into `tmp`, with the colours its line has there and what is marked.
    fn put(s: *Screen, i: usize) !void {
        const r = s.rows.items[i];
        const b = s.b.items;
        const to = @min(r.to, s.lit orelse r.to);
        const f = Flow.of(b[r.line..r.to]);
        const m = s.marked(i) orelse .{ 0, 0 };
        const lead = if (r.from == r.line) 0 else s.hangs(f);
        var k: usize = r.line;
        var col: usize = 0;
        while (k < r.from) { // what stands before each row of the line: its bar and its tone
            if (b[k] != 0x1b and col >= lead) { // (the rest is only passed over: it can be megabytes)
                k = std.mem.indexOfScalarPos(u8, b[0..r.from], k, 0x1b) orelse r.from;
                continue;
            }
            const j = k + if (b[k] == 0x1b) seq(b[k..]) else text.next(b, k) - k;
            if (b[k] == 0x1b) try s.pass(b[k..j], col) else if (col < lead) {
                const c = text.seqWidth(b[k..j]);
                if (std.mem.eql(u8, b[k..j], "│") or std.mem.eql(u8, b[k..j], "▌")) try s.tmp.appendSlice(s.gpa, b[k..j]) else try s.tmp.appendNTimes(s.gpa, ' ', @min(c, lead - col));
                col += c;
            }
            k = j;
        }
        col = lead;
        const own = if (r.from == r.line) f.own else 0;
        var on = false;
        const end = if (s.wipe != filled and std.mem.indexOf(u8, b[r.from..r.to], "█") != null) s.wipe else filled;
        while (k < to) {
            if (b[k] != 0x1b and col >= end) break;
            const want = col >= m[0] and col < m[1] and col >= own;
            const j = k + if (b[k] == 0x1b) seq(b[k..to]) else text.next(b, k) - k;
            if (b[k] == 0x1b) {
                try s.pass(b[k..j], col);
                if (on) try s.tmp.appendSlice(s.gpa, theme.invert);
            } else {
                if (want != on) try s.tmp.appendSlice(s.gpa, if (want) theme.invert else theme.invert_off);
                on = want;
                try s.tmp.appendSlice(s.gpa, b[k..j]);
                col += text.seqWidth(b[k..j]);
            }
            k = j;
        }
    }

    /// A sequence of the text for the terminal. A tone goes to the edge of the window as it is now:
    /// one that begins at its left edge to the right one, else to where text ends.
    fn pass(s: *Screen, e: []const u8, col: usize) !void {
        switch (e[e.len - 1]) {
            'm' => try s.tmp.appendSlice(s.gpa, for (s.old.items) |*t| {
                if (s.th.now(t, e)) |x| break x;
            } else e),
            'X' => try s.tmp.print(s.gpa, "\x1b[{d}X", .{@max(1, (if (col == 0) @min(s.width, cap) else edge(s.width)) -| col)}),
            else => {},
        }
    }

    /// All of the text with its colours, for a pager.
    pub fn everything(s: *const Screen, o: *std.ArrayList(u8)) !void {
        const b = s.b.items;
        var i: usize = 0;
        while (i < b.len) {
            const at = std.mem.indexOfScalarPos(u8, b, i, 0x1b) orelse b.len;
            try o.appendSlice(s.gpa, b[i..at]);
            if (at == b.len) return;
            i = at + seq(b[at..]);
            if (b[i - 1] == 'm') try o.appendSlice(s.gpa, b[at..i]);
        }
    }

    // ---- the mouse ----

    /// What stands at a place of the window (`y` from 0).
    pub fn spot(s: *const Screen, y: isize, col: usize) Spot {
        const i = s.at + y;
        if (i < 0 or s.rows.items.len == 0) return .{ .row = 0, .col = 0 };
        if (i >= s.rows.items.len) return .{ .row = s.rows.items.len - 1, .col = s.width };
        return .{ .row = @intCast(i), .col = col };
    }

    /// Mark the word (or, `line`, all of the line) at a spot.
    pub fn grow(s: *Screen, p: Spot, line: bool) void {
        if (p.row >= s.rows.items.len) return;
        const all = s.rows.items;
        if (line) {
            var a = p.row;
            var z = p.row;
            while (a > 0 and all[a - 1].line == all[p.row].line) a -= 1;
            while (z + 1 < all.len and all[z + 1].line == all[p.row].line) z += 1;
            s.mark = .{ .{ .row = a, .col = 0 }, .{ .row = z, .col = s.width } };
            return;
        }
        const b = s.b.items[0..all[p.row].to];
        const own = if (all[p.row].from == all[p.row].line) Flow.of(b[all[p.row].line..]).own else 0;
        var k: usize = all[p.row].from;
        var col = s.textAt(all[p.row]);
        var from = @max(col, own);
        while (k < b.len) {
            if (b[k] == 0x1b) {
                k += seq(b[k..]);
                continue;
            }
            const j = text.next(b, k);
            if (col >= own and std.mem.indexOfScalar(u8, " \t()[]{}<>\"'`,;", b[k]) != null) {
                if (col > p.col) break;
                from = col + 1;
            }
            col += text.seqWidth(b[k..j]);
            k = j;
        }
        s.mark = if (from > p.col) null else .{ .{ .row = p.row, .col = from }, .{ .row = p.row, .col = col } };
    }

    /// The columns of row `i` that are marked.
    pub fn marked(s: *const Screen, i: usize) ?[2]usize {
        const m = s.mark orelse return null;
        const back = m[1].row < m[0].row or (m[1].row == m[0].row and m[1].col < m[0].col);
        const a, const z = if (back) .{ m[1], m[0] } else .{ m[0], m[1] };
        if (i < a.row or i > z.row) return null;
        return .{ if (i == a.row) a.col else 0, if (i == z.row) z.col else std.math.maxInt(usize) };
    }

    /// The picture that this row and the next are part of, when both are marked.
    fn picture(s: *const Screen, i: usize) ?*const Block {
        if (i + 1 >= s.rows.items.len or s.marked(i + 1) == null) return null;
        const r = s.rows.items[i];
        for (s.blocks.items) |*x| {
            if (r.line >= x.at and r.line < x.to and x.id == 0 and std.mem.startsWith(u8, x.src, "```")) return if (s.rows.items[i + 1].line < x.to) x else null;
        }
        return null;
    }

    /// The marked text as it was written: no colours, nothing of ours, and a line that takes
    /// several rows here in one piece.
    pub fn taken(s: *const Screen, a: Allocator) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        const b = s.b.items;
        var past: usize = 0; // a picture whose source was taken
        for (s.rows.items, 0..) |r, i| {
            const m = s.marked(i) orelse continue;
            if (r.line < past) continue;
            if (s.picture(i)) |x| { // more than a row of one: its source, which can be drawn again elsewhere
                try out.appendSlice(a, x.src);
                try out.append(a, '\n');
                past = x.to;
                continue;
            }
            const f = Flow.of(b[r.line..r.to]);
            var k: usize = r.from;
            var col = s.textAt(r);
            while (k < r.to) {
                const j = k + if (b[k] == 0x1b) seq(b[k..r.to]) else text.next(b, k) - k;
                if (b[k] != 0x1b) {
                    const ours = r.from == r.line and (col < f.own or (f.own == 0 and col < 2 and b[k] == ' '));
                    if (col >= m[0] and col < m[1] and !ours) try out.appendSlice(a, b[k..j]);
                    col += text.seqWidth(b[k..j]);
                }
                k = j;
            }
            const more = i + 1 < s.rows.items.len and s.rows.items[i + 1].line == r.line;
            if (s.marked(i + 1) == null) continue;
            if (more) { // the spaces it was wrapped at
                for (b[r.to..s.rows.items[i + 1].from]) |c| if (c == ' ') try out.append(a, c);
                continue;
            }
            out.items.len = std.mem.trimEnd(u8, out.items, " ").len;
            try out.append(a, '\n');
        }
        return std.mem.trimEnd(u8, out.items, " \n");
    }
};

/// How long the escape sequence at the start of `s` is.
pub fn seq(s: []const u8) usize {
    if (s.len < 2) return s.len;
    if (s[1] == '[') {
        for (s[2..], 3..) |c, n| if (c >= 0x40 and c <= 0x7e) return n;
        return s.len;
    }
    if (s[1] == ']' or s[1] == '_') {
        for (s[2..], 2..) |c, i| {
            if (c == 7) return i + 1;
            if (c == 0x1b and i + 1 < s.len and s[i + 1] == '\\') return i + 2;
        }
        return s.len;
    }
    return 2;
}

test "screen: the text goes to the right edge of a wide window, two columns stay free" {
    for ([_]usize{ 80, 170, 300 }) |w| try std.testing.expectEqual(w - 2, edge(w));
}

test "screen: what is written, scrolled and resized shows as it would in the terminal" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s: Screen = .{ .gpa = std.testing.allocator, .width = 10 };
    defer s.deinit();
    var f: cells.Fake = try .init(a, 10, 12);
    var o: std.ArrayList(u8) = .empty;
    defer o.deinit(std.testing.allocator);
    var past: std.ArrayList(u8) = .empty;
    const T = struct {
        fn see(x: *Screen, y: *cells.Fake, w: *std.ArrayList(u8), h: usize, want: []const u8) !void {
            var pen: cells.Pen = .{};
            w.clearRetainingCapacity();
            try x.draw(w, &pen, h);
            try y.feed(w.items);
            const l = try y.a.alloc([]const u8, h);
            for (l, 0..) |*r, i| r.* = try y.line(i);
            try std.testing.expectEqualStrings(want, try std.mem.join(y.a, "|", l));
            const n = w.items.len;
            try x.draw(w, &pen, h); // nothing changed: nothing is written
            try std.testing.expectEqual(n, w.items.len);
        }
    };
    try s.add("one\ntwo\n", &past);
    try T.see(&s, &f, &o, 5, "one|two|||");
    try s.add("three", &past);
    try T.see(&s, &f, &o, 5, "one|two|three||");
    try s.add(" four five\n", &past);
    try T.see(&s, &f, &o, 5, "one|two|three four| five|");
    try s.add("\x1b[31mred\nstill\x1b[0m\nend\n", &past);
    try T.see(&s, &f, &o, 5, " five|red|still|end|");
    try T.see(&s, &f, &o, 3, "still|end|"); // the box under it grew
    try T.see(&s, &f, &o, 6, "three four| five|red|still|end|");
    s.scroll(-2, 4);
    try T.see(&s, &f, &o, 4, "three four| five|red|still");
    try std.testing.expectEqual(@as(usize, 2), s.below(4));
    try s.add("new\n", &past); // it stays where it is
    try T.see(&s, &f, &o, 4, "three four| five|red|still");
    s.scroll(-99, 4);
    try T.see(&s, &f, &o, 4, "one|two|three four| five");
    s.scroll(99, 4);
    try T.see(&s, &f, &o, 4, "still|end|new|");
    try s.resize(5);
    f = try .init(a, 5, 12);
    try T.see(&s, &f, &o, 9, "two|three| four| five|red|still|end|new|");
    try std.testing.expectEqual(@as(usize, 0), past.items.len);
    // a colour that goes on is in the next line too
    try std.testing.expect(std.mem.indexOf(u8, s.b.items, "\x1b[31mred\x1b[0m\n\x1b[31mstill") != null);
}

test "screen: lines are wrapped by what they are, again in another window, and copied without what is ours" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s: Screen = .{ .gpa = std.testing.allocator, .width = 20 };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    const T = struct {
        fn see(x: *Screen, y: Allocator, want: []const []const u8) !void {
            var f: cells.Fake = try .init(y, x.width, want.len + 1); // (an empty row stands under them)
            var o: std.ArrayList(u8) = .empty;
            defer o.deinit(std.testing.allocator);
            var pen: cells.Pen = .{};
            x.forget();
            try x.draw(&o, &pen, want.len + 1);
            try f.feed(o.items);
            for (want, 0..) |w, i| try std.testing.expectEqualStrings(w, try f.line(i));
        }
        fn copied(x: *Screen, y: Allocator, from: Spot, to: Spot) ![]const u8 {
            x.mark = .{ from, to };
            defer x.mark = null;
            return x.taken(y);
        }
    };
    const text_ = try std.fmt.allocPrint(a, "{f}  - the quick brown fox  jumps\n" ++ "{f}  \x1b[2m│\x1b[0m make --one=1 --two=2\n" ++
        "{f}  日本語日本語日本語\n" ++ "{f}  12 +\x1b[32mxxxxxxxxxxxxxxxx", .{
        Flow{ .own = 2, .hang = 4, .most = 90 }, Flow{ .own = 4, .hang = 4, .cut = true }, Flow{ .own = 2, .hang = 2, .most = 90 }, Flow{ .own = 6, .hang = 6, .cut = true },
    });
    var at: usize = 0;
    while (at < text_.len) { // (a line that grows is wrapped anew)
        const n = if (text_[at] == 0x1b) seq(text_[at..]) else text.next(text_, at) - at;
        try s.add(text_[at..][0..n], &past);
        at += n;
    }
    try T.see(&s, a, &.{ "  - the quick brown", "    fox  jumps", "  │ make --one=1 --t", "  │ wo=2", "  日本語日本語日本", "  語", "  12 +xxxxxxxxxxxxxx", "      xx" });
    try std.testing.expectEqualStrings("- the quick brown fox  jumps\nmake --one=1 --two=2\n日本語日本語日本語\nxxxxxxxxxxxxxxxx", try T.copied(&s, a, .{ .row = 0, .col = 0 }, .{ .row = 7, .col = 20 }));
    try std.testing.expectEqualStrings("--two", try T.copied(&s, a, .{ .row = 2, .col = 17 }, .{ .row = 3, .col = 6 }));
    var whole: std.ArrayList(u8) = .empty;
    defer whole.deinit(std.testing.allocator);
    try s.everything(&whole);
    try std.testing.expectEqualStrings("  - the quick brown fox  jumps\n  \x1b[2m│\x1b[0m make --one=1 --two=2\n  日本語日本語日本語\n  12 +\x1b[32mxxxxxxxxxxxxxxxx", whole.items);
    s.grow(.{ .row = 3, .col = 5 }, true);
    try std.testing.expectEqualStrings("make --one=1 --two=2", try s.taken(a));
    s.mark = null;
    try s.resize(40);
    try T.see(&s, a, &.{ "  - the quick brown fox  jumps", "  │ make --one=1 --two=2", "  日本語日本語日本語", "  12 +xxxxxxxxxxxxxxxx" });
    try s.resize(16);
    try T.see(&s, a, &.{ "  - the quick", "    brown fox", "    jumps", "  │ make --one=1", "  │  --two=2", "  日本語日本語", "  日本語", "  12 +xxxxxxxxxx", "      xxxxxx" });
    // the tone of a line goes to the edge in each of its rows, also of a wider window
    s.b.clearRetainingCapacity();
    s.rows.clearRetainingCapacity();
    s.style.clearRetainingCapacity();
    try s.resize(10);
    try s.add(try std.fmt.allocPrint(a, "{f}\x1b[48;5;236m\x1b[4X  one two six\x1b[0m\n", .{Flow{ .own = 2, .hang = 2, .most = 90 }}), &past);
    var f: cells.Fake = try .init(a, 10, 2);
    var o: std.ArrayList(u8) = .empty;
    defer o.deinit(std.testing.allocator);
    var pen: cells.Pen = .{};
    s.scroll(-1, 2);
    try s.draw(&o, &pen, 2);
    try f.feed(o.items);
    for (0..2) |y| for (f.row(y)) |c| try std.testing.expect(c.style.bg != 0);
    try std.testing.expectEqualStrings("  six", try f.line(1));
}

test "screen: in a window of another size a chat looks as if it had been written there" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const T = struct {
        fn fresh(y: Allocator, width: usize) !Screen {
            var s: Screen = .{ .gpa = std.testing.allocator, .width = width };
            errdefer s.deinit();
            var out: std.Io.Writer.Allocating = .init(y);
            var r: Renderer = .{ .out = &out.writer, .width = edge(width), .margin = 2, .flows = true, .gpa = y };
            const doc = "# A title\nSome words of prose that are longer than a narrow window is wide, with `code` and ⚠️ a sign.\n\n" ++
                "| file | what it does | rows |\n|---|---|---:|\n| `a.zig` | reads the **whole** file and gives it back in one piece | 12 |\n| b | x | 3 |\n\n" ++
                "```mermaid\nflowchart LR\nA[one step] --> B[another step] -->|yes| C[the last]\n```\n\n" ++
                "- one that goes on and on until it does not fit any more\n  - two\n\n---\n\n> said by somebody who had a lot to say about it\n\n```sh\nmake --one=1 --two=2 --three=3 --four=4 --five=5\n```\n" ++
                "| a | b |\n|---|---|\n| c | d |\nend\n";
            for (doc) |c| try r.feed(&.{c});
            try r.finish();
            var past: std.ArrayList(u8) = .empty;
            try s.add(out.written(), &past);
            try std.testing.expectEqual(@as(usize, 0), past.items.len);
            return s;
        }
        fn text_(s: *Screen, y: Allocator) ![]const u8 {
            var all: std.ArrayList(u8) = .empty;
            for (0..s.rows.items.len) |i| {
                s.tmp.clearRetainingCapacity();
                try s.put(i);
                try all.print(y, "{s}\n", .{s.tmp.items});
            }
            return all.items;
        }
    };
    var s = try T.fresh(a, 100);
    defer s.deinit();
    for ([_]usize{ 60, 30, 18, 41, 160, 100 }) |w| {
        try s.resize(w);
        var f = try T.fresh(a, w);
        defer f.deinit();
        try std.testing.expectEqualStrings(try T.text_(&f, a), try T.text_(&s, a));
    }
    // read somewhere in the middle: that place stays in sight
    s.scroll(-2, 6);
    const lineOf = struct {
        fn f(x: *Screen) []const u8 {
            const from = x.rows.items[x.top.?].line;
            return x.b.items[from..std.mem.indexOfScalarPos(u8, x.b.items, from, '\n').?];
        }
    }.f;
    const was = try a.dupe(u8, lineOf(&s));
    try std.testing.expect(std.mem.indexOf(u8, was, "make") != null);
    for ([_]usize{ 37, 20, 90 }) |w| {
        try s.resize(w);
        try std.testing.expectEqualStrings(was, lineOf(&s));
    }
}

test "screen: scrolled up, the message stands on the first row and the way back on the last, and no other row moves for them" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s: Screen = .{ .gpa = std.testing.allocator, .width = 40 };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    const T = struct {
        fn message(x: *Screen, y: Allocator, t: []const u8, p: *std.ArrayList(u8)) !void {
            try x.add(try std.fmt.allocPrint(y, "{f}\x1b[48;5;236m\x1b[40X" ++ theme.dim ++ theme.pick ++ theme.reset ++ "\x1b[48;5;236m {s}" ++ theme.reset ++ "\n", .{ Flow{ .own = 2, .hang = 2 }, t }), p);
        }
        fn line(f: *cells.Fake, i: usize) ![]const u8 {
            return std.mem.trimEnd(u8, try f.line(i), " ");
        }
    };
    const eq = std.testing.expectEqualStrings;
    for ([_][]const u8{ "first", "the second one, which is longer than a row of the window" }, 0..) |m, k| {
        try T.message(&s, a, m, &past);
        for (0..20) |i| try s.add(try std.fmt.allocPrint(a, "  row {d}.{d}\n", .{ k, i }), &past);
    }
    try s.add(theme.dim ++ theme.pick ++ " /usage" ++ theme.reset ++ "\n  a command is no message\n", &past);
    const h = 8;
    var seen: cells.Fake = try .init(a, 40, h);
    var pen: cells.Pen = .{};
    s.foot_n = (try std.fmt.bufPrint(&s.foot, "    back", .{})).len;
    // whatever way it went there, it looks as if it were drawn anew; the terminal moves all but those two
    var r: std.Random.DefaultPrng = .init(7);
    for (0..300) |n| {
        s.scroll(if (n == 0) -5 else r.random().intRangeAtMost(isize, -6, 6), h);
        var o: std.ArrayList(u8) = .empty;
        defer o.deinit(std.testing.allocator);
        try s.draw(&o, &pen, h);
        try seen.feed(o.items);
        const at: usize = @intCast(s.at);
        for (0..h) |i| {
            errdefer std.debug.print("{d}: row {d} of {d}\n", .{ n, i, at });
            const over = if (i == 0) s.asked() != null else i + 1 == h and s.top != null;
            if (i + 1 == h and over) try eq("    back", try T.line(&seen, i));
            if (over) continue;
            var f: cells.Fake = try .init(a, 40, h);
            s.tmp.clearRetainingCapacity();
            if (at + i < s.up()) try s.put(at + i);
            var one: std.ArrayList(u8) = .empty;
            defer one.deinit(std.testing.allocator);
            var p2: cells.Pen = .{};
            try p2.row(s.gpa, &one, 1, null, s.tmp.items, s.width);
            try f.feed(one.items);
            try eq(try T.line(&f, 0), try T.line(&seen, i));
        }
        if (at > 0 and at <= 20 and s.top != null) try eq("› first", try T.line(&seen, 0));
        if (at == 0 or at == 21) try std.testing.expect(s.asked() == null); // it stands there itself
        if (at > 22) if (s.top != null) try std.testing.expect(std.mem.startsWith(u8, try T.line(&seen, 0), "› the second one, which") and std.mem.endsWith(u8, try T.line(&seen, 0), "…"));
    }
    // what comes meanwhile is told, and forgotten at the end
    s.top = 3;
    try s.add("  new\n", &past);
    try std.testing.expect(s.more);
    s.scroll(999, h);
    var o: std.ArrayList(u8) = .empty;
    defer o.deinit(std.testing.allocator);
    try s.draw(&o, &pen, h);
    try std.testing.expect(!s.more and s.asked() == null);
}

test "screen: words come up letter by letter, each where it will stay, and all of them once other text comes" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s: Screen = .{ .gpa = std.testing.allocator, .width = 20 };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    const T = struct {
        fn see(x: *Screen, y: Allocator, i: usize) ![]const u8 {
            var f: cells.Fake = try .init(y, x.width, 6);
            var o: std.ArrayList(u8) = .empty;
            defer o.deinit(std.testing.allocator);
            var pen: cells.Pen = .{};
            x.forget();
            try x.draw(&o, &pen, 6);
            try f.feed(o.items);
            return f.line(i);
        }
    };
    const eq = std.testing.expectEqualStrings;
    try s.add("before\n", &past);
    try s.add(try std.fmt.allocPrint(a, "{f}  the quick \x1b[1mbrown\x1b[0m foxes jump" ++ Screen.flowing, .{Flow{ .own = 2, .hang = 2, .most = 90 }}), &past);
    try std.testing.expect(s.dark() == 28 and s.total() == 2);
    s.light(7);
    try eq("  the q", std.mem.trimEnd(u8, try T.see(&s, a, 1), " "));
    s.light(9);
    try eq("  the quick brow", std.mem.trimEnd(u8, try T.see(&s, a, 1), " "));
    try std.testing.expect(s.total() == 3);
    s.light(4); // the next word does not fit any more: its first letter stands in the row that it will be in
    try eq("  the quick brown", std.mem.trimEnd(u8, try T.see(&s, a, 1), " "));
    try eq("  fo", std.mem.trimEnd(u8, try T.see(&s, a, 2), " "));
    try s.add(" over" ++ Screen.flowing, &past); // (nothing that is there goes)
    try std.testing.expect(s.dark() == 13);
    try s.add("\nand on\n", &past);
    try std.testing.expect(s.lit == null and s.dark() == 0);
    try eq("  foxes jump over", std.mem.trimEnd(u8, try T.see(&s, a, 2), " "));
}

test "screen: a step opens where it stands, folds again, and the rows over it stay" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s: Screen = .{ .gpa = std.testing.allocator, .width = 20 };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    const T = struct {
        fn see(x: *Screen, y: Allocator, want: []const u8) !void {
            var f: cells.Fake = try .init(y, x.width, 5);
            var o: std.ArrayList(u8) = .empty;
            defer o.deinit(std.testing.allocator);
            var pen: cells.Pen = .{};
            x.forget();
            try x.draw(&o, &pen, 5);
            try f.feed(o.items);
            const l = try y.alloc([]const u8, 5);
            for (l, 0..) |*r, i| r.* = try f.line(i);
            try std.testing.expectEqualStrings(want, try std.mem.join(y, "|", l));
        }
    };
    const bel = "\x07";
    try s.add("before\n" ++ Screen.block ++ "s;7" ++ bel ++ "* ran a\n  \x1b[2m… 2 more\x1b[0m\n" ++ Screen.block ++ bel ++ "after\n", &past);
    try s.add(Screen.block ++ "s;8" ++ bel ++ "* ran b\n" ++ Screen.block ++ bel, &past);
    try std.testing.expectEqual(@as(usize, 0), past.items.len);
    try T.see(&s, a, "* ran a|  … 2 more|after|* ran b|");
    try std.testing.expect(s.stepAt(s.spot(0, 1)).id == 7 and !s.stepAt(s.spot(0, 1)).more and s.stepAt(s.spot(1, 3)).more);
    try std.testing.expect(s.stepAt(s.spot(2, 1)).id == 0 and s.stepAt(s.spot(3, 1)).id == 8 and s.stepAt(s.spot(4, 1)).id == 0);
    // where the pointer is a hand: the words of a step's first line and of "more", not beside them
    for ([_][3]usize{ .{ 0, 1, 1 }, .{ 0, 6, 1 }, .{ 0, 7, 0 }, .{ 1, 3, 1 }, .{ 2, 1, 0 }, .{ 3, 1, 1 }, .{ 4, 1, 0 } }) |x| try std.testing.expectEqual(x[2] == 1, s.takes(a, s.spot(@intCast(x[0]), x[1])));
    try std.testing.expect(!try s.open(8, "\x1b[1m* ran\x1b[0m b\n", true) and !try s.open(8, "", false)); // no more to it
    try std.testing.expect(try s.open(7, "* ran a\n1\n2\n3\n4\n5\n", true));
    try T.see(&s, a, "* ran a|1|2|3|4"); // its first row has not moved
    try std.testing.expect(s.isOpen(7) and s.below(5) == 4 and s.stepAt(s.spot(3, 0)).id == 7);
    try s.resize(12);
    s.scroll(99, 5);
    try T.see(&s, a, "4|5|after|* ran b|");
    try s.fold(7);
    try T.see(&s, a, "* ran a|  … 2 more|after|* ran b|");
    // a window that grew to its end follows what comes
    s.scroll(-2, 2);
    try std.testing.expect(s.top != null);
    try T.see(&s, a, "* ran a|  … 2 more|after|* ran b|");
    try std.testing.expect(s.top == null);
    try std.testing.expect(!s.isOpen(7) and s.top == null and !try s.open(9, "x", false));
}

test "screen: words lie over one row; what stands beside them keeps its colours and its place" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s: Screen = .{ .gpa = std.testing.allocator, .width = 20 };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    try s.add("\x1b[1m0123\x1b[31m4567890\x1b[0mab\nshort\n夜夜夜夜夜夜\n", &past);
    for ([_]struct { Lay, []const u8 }{
        .{ .{ .y = 0, .x = 2, .w = 4, .s = "[ab]" }, "01[ab]67890ab|short|夜夜夜夜夜夜" },
        .{ .{ .y = 0, .x = 0, .w = 3, .s = "[a]" }, "[a]34567890ab|short|夜夜夜夜夜夜" },
        .{ .{ .y = 1, .x = 8, .w = 3, .s = "[a]" }, "01234567890ab|short   [a]|夜夜夜夜夜夜" },
        .{ .{ .y = 1, .x = 3, .w = 4, .s = "[ab]" }, "01234567890ab|sho[ab]|夜夜夜夜夜夜" },
        .{ .{ .y = 2, .x = 3, .w = 4, .s = "[ab]" }, "01234567890ab|short|夜 [ab] 夜夜" },
    }) |x| {
        s.lay = x[0];
        s.forget();
        var o: std.ArrayList(u8) = .empty;
        defer o.deinit(std.testing.allocator);
        var pen: cells.Pen = .{};
        try s.draw(&o, &pen, 4);
        var f: cells.Fake = try .init(a, 20, 4);
        try f.feed(o.items);
        try std.testing.expectEqualStrings(x[1], try std.mem.join(a, "|", &.{ try f.line(0), try f.line(1), try f.line(2) }));
        if (x[0].x == 2) { // bold and red go on
            s.tmp.clearRetainingCapacity();
            try s.put(0);
            try s.laid(x[0]);
            try std.testing.expect(std.mem.indexOf(u8, s.tmp.items, "[ab]" ++ theme.reset ++ "\x1b[1m\x1b[31m67890") != null);
        }
    }
}

test "screen: the pointer is a hand over a file and a link, and over nothing else in the text" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    var s: Screen = .{ .gpa = std.testing.allocator, .width = 40 };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    try s.add("\x1b[1mSee\x1b[0m " ++ theme.code ++ "a.zig" ++ theme.reset ++ " (https://x.org/a), and more\nplain\n", &past);
    for (0..40) |x| { // (a click on the ")," behind a link takes it too)
        errdefer std.debug.print("column {d}\n", .{x});
        try std.testing.expectEqual((x >= 4 and x < 9) or (x >= 11 and x < 28), s.takes(ar.allocator(), .{ .row = 0, .col = x }));
    }
    for ([_]usize{ 1, 2, 9 }) |y| try std.testing.expect(!s.takes(ar.allocator(), .{ .row = y, .col = 1 }));
}

test "screen: a line grows where it stands, opens into its steps, and each of them opens by itself" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s: Screen = .{ .gpa = std.testing.allocator, .width = 24 };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    const T = struct {
        fn see(x: *Screen, y: Allocator, want: []const u8) !void {
            var o: std.ArrayList(u8) = .empty;
            defer o.deinit(std.testing.allocator);
            try x.everything(&o);
            try std.testing.expectEqualStrings(want, try std.mem.replaceOwned(u8, y, std.mem.trimEnd(u8, o.items, "\n"), "\n", "|"));
            var at: usize = 0; // the rows cover all of it, in order
            for (x.rows.items) |r| {
                try std.testing.expect(r.line >= at and r.from >= r.line and r.to >= r.from and r.to <= x.b.items.len);
                at = r.line;
            }
        }
    };
    const b = Screen.block;
    try s.add("words\n" ++ b ++ "s;1\x07Read a\n" ++ b ++ "\x07", &past);
    try s.add(b ++ "u;1\x07Read 2 files\n" ++ b ++ "\x07", &past);
    try T.see(&s, a, "words|Read 2 files");
    try s.add("more\n" ++ b ++ "s;5\x07question\n" ++ b ++ "\x07", &past);
    try s.add(b ++ "u;5\x07" ++ b ++ "\x07", &past); // what stood over a question goes
    try T.see(&s, a, "words|Read 2 files|more");
    const two = b ++ "s;2\x07 a\n" ++ b ++ "\x07" ++ b ++ "s;3\x07 b\n" ++ b ++ "\x07";
    try std.testing.expect(try s.open(1, two, false));
    try T.see(&s, a, "words|Read 2 files| a| b|more");
    try std.testing.expect(s.stepAt(.{ .row = 1, .col = 1 }).id == 1 and s.stepAt(.{ .row = 2, .col = 1 }).id == 2 and s.stepAt(.{ .row = 3, .col = 1 }).id == 3 and s.stepAt(.{ .row = 4, .col = 1 }).id == 0);
    try std.testing.expect(try s.open(2, "  x\n  y\n", false));
    try std.testing.expect(try s.open(3, "  z\n", false));
    try T.see(&s, a, "words|Read 2 files| a|  x|  y| b|  z|more");
    try s.add("end\n", &past);
    try s.fold(2);
    try T.see(&s, a, "words|Read 2 files| a| b|  z|more|end");
    try std.testing.expect(s.isOpen(3) and s.stepAt(.{ .row = 4, .col = 1 }).id == 3 and s.stepNear(9) == 1);
    try s.fold(1); // and with it what is open in it
    try T.see(&s, a, "words|Read 2 files|more|end");
    try std.testing.expect(!s.isOpen(3) and s.blocks.items.len == 1);
    // one more step while it is open: the rows stay, and the new line is there once it is folded
    try std.testing.expect(try s.open(1, two, false));
    try s.add(b ++ "u;1\x07Read 3 files\n" ++ b ++ "\x07", &past);
    try T.see(&s, a, "words|Read 2 files| a| b|more|end");
    try s.fold(1);
    try T.see(&s, a, "words|Read 3 files|more|end");
}

test "screen: another background, and the tones of what stands there follow" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const dark = theme.from(.{ 0, 0, 0 }, true);
    const light = theme.from(.{ 255, 255, 255 }, true);
    var s: Screen = .{ .gpa = std.testing.allocator, .width = 12, .th = &dark };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    try s.add(try std.fmt.allocPrint(a, "{s}\x1b[12Xhi{s}\n{s}no{s}\n", .{ dark.user.seq(), theme.reset, theme.bad, theme.reset }), &past);
    for ([_]*const theme.Theme{ &dark, &light, &dark }) |t| {
        if (t != s.th) try s.old.append(s.gpa, s.th.*);
        s.th = t;
        s.forget();
        var o: std.ArrayList(u8) = .empty;
        defer o.deinit(s.gpa);
        var pen: cells.Pen = .{};
        try s.draw(&o, &pen, 3);
        const want = t.user.seq();
        const other = if (t == &light) dark.user.seq() else light.user.seq();
        errdefer std.debug.print("want {s} not {s} in {s}\n", .{ want[1..], other[1..], std.mem.replaceOwned(u8, a, o.items, "\x1b", "^") catch "" });
        try std.testing.expect(std.mem.indexOf(u8, o.items, want[2 .. want.len - 1]) != null and std.mem.indexOf(u8, o.items, other[2 .. other.len - 1]) == null);
        try std.testing.expect(std.mem.indexOf(u8, o.items, "31m") != null);
    }
}

test "screen: the address under a click, whole over its rows and without the sentence round it" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s: Screen = .{ .gpa = std.testing.allocator, .width = 20 };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    try s.add(try std.fmt.allocPrint(a, "{f}  see \x1b[2m(https://a.org/one/two/three_(x)?q=1).\x1b[0m And http://b.c, or not\n", .{Flow{ .own = 2, .hang = 2, .most = 90 }}), &past);
    // "  see", "  (https://a.org/on", "  e/two/three_(x)?q", "  =1). And", "  http://b.c, or", "  not"
    for ([_]struct { usize, usize, ?[]const u8 }{
        .{ 0, 3, null },                                  .{ 1, 2, null }, // the bracket before it
        .{ 1, 5, "https://a.org/one/two/three_(x)?q=1" }, .{ 2, 4, "https://a.org/one/two/three_(x)?q=1" },
        .{ 3, 2, "https://a.org/one/two/three_(x)?q=1" }, .{ 3, 8, null },
        .{ 4, 4, "http://b.c" },                          .{ 4, 14, null },
        .{ 9, 0, null },
    }) |x| {
        const got = try s.linkAt(a, .{ .row = x[0], .col = x[1] });
        errdefer std.debug.print("row {d} col {d}: {s}\n", .{ x[0], x[1], got orelse "none" });
        try std.testing.expect((got == null) == (x[2] == null));
        if (got) |g| try std.testing.expectEqualStrings(x[2].?, g);
    }
}

test "screen: marked text comes back as it was written" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    var s: Screen = .{ .gpa = std.testing.allocator, .width = 12 };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    defer past.deinit(std.testing.allocator);
    try s.add("  see \x1b[1msrc/a.zig\x1b[0m now\n    in\x1b]52;c;QQ==\x07dent\n\n  end\n", &past);
    try std.testing.expectEqualStrings("\x1b]52;c;QQ==\x07", past.items);
    var o: std.ArrayList(u8) = .empty;
    defer o.deinit(std.testing.allocator);
    var pen: cells.Pen = .{};
    try s.draw(&o, &pen, 6);
    s.mark = .{ s.spot(0, 0), s.spot(4, 5) };
    try std.testing.expectEqualStrings("see src/a.zig now\n  indent\n\nend", try s.taken(ar.allocator()));
    o.clearRetainingCapacity();
    try s.draw(&o, &pen, 6);
    try std.testing.expect(std.mem.indexOf(u8, o.items, "\x1b[7m") != null);
    s.mark = .{ s.spot(0, 8), s.spot(0, 6) }; // from right to left
    try std.testing.expectEqualStrings("sr", try s.taken(ar.allocator()));
    s.grow(s.spot(2, 5), false);
    try std.testing.expectEqualStrings("indent", try s.taken(ar.allocator()));
    s.grow(s.spot(1, 1), true);
    try std.testing.expectEqualStrings("see src/a.zig now", try s.taken(ar.allocator()));
}

test "screen: a picture says that it is coming, is there at once, and its source is what one copies" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s: Screen = .{ .gpa = std.testing.allocator, .width = 60 };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    var out: std.Io.Writer.Allocating = .init(a);
    var r: Renderer = .{ .out = &out.writer, .width = 60, .margin = 2, .flows = true, .gpa = a };
    const src = "```mermaid\npie title Time\n\"Read\" : 3\n\"Write\" : 1\n```";
    var last: usize = 0;
    for ("So:\n" ++ src ++ "\nend\n", 0..) |c, i| {
        try r.feed(&.{c});
        if (c == '\n') {
            const new = try a.dupe(u8, out.written());
            out.clearRetainingCapacity();
            try s.add(new, &past);
            const coming = std.mem.indexOf(u8, s.b.items, "Drawing a chart") != null;
            const there = std.mem.indexOf(u8, s.b.items, "75%") != null;
            const n = i + 1 - "So:\n".len;
            try std.testing.expectEqual(n >= "```mermaid\npie title Time\n".len and n < src.len + 1, coming);
            try std.testing.expectEqual(n >= src.len + 1, there);
            try std.testing.expect(s.rows.items.len >= last); // nothing moves up
            last = s.rows.items.len;
        }
    }
    const title = for (s.rows.items, 0..) |x, i| {
        if (std.mem.indexOf(u8, s.b.items[x.from..x.to], "Time") != null) break i;
    } else return error.NoPicture;
    s.mark = .{ .{ .row = title, .col = 0 }, .{ .row = title + 2, .col = 10 } };
    try std.testing.expectEqualStrings(src, try s.taken(a));
    s.mark = .{ .{ .row = 0, .col = 0 }, .{ .row = s.rows.items.len - 1, .col = 10 } };
    try std.testing.expectEqualStrings("So:\n\n" ++ src ++ "\n\nend", try s.taken(a));
    s.mark = .{ .{ .row = title, .col = 2 }, .{ .row = title, .col = 6 } }; // a word of it
    try std.testing.expectEqualStrings("Time", try s.taken(a));
}

test "screen: a long chat keeps its newest part, and the rows shown stay" {
    var s: Screen = .{ .gpa = std.testing.allocator, .width = 40, .max = 4000 };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    var b: [40]u8 = undefined;
    for (0..1000) |i| {
        try s.add(try std.fmt.bufPrint(&b, "line {d}\n", .{i}), &past);
        if (i == 900) s.scroll(-3, 10);
        try std.testing.expect(s.b.items.len <= 4000);
    }
    const r = s.rows.items[s.rows.items.len - 1];
    try std.testing.expectEqualStrings("line 999", s.b.items[r.from..r.to]);
    const t = s.rows.items[s.top.?];
    try std.testing.expectEqualStrings("line 889", s.b.items[t.from..t.to]);
}

test {
    _ = @import("screen_test.zig");
}
