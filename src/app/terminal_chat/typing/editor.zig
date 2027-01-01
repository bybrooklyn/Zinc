//! The line editor as a pure state machine: bytes in, buffer/cursor/history changes and
//! actions out. Drawing is view.zig's; the terminal is term.zig's.
const std = @import("std");
const keys = @import("keys.zig");
const text = @import("../screen/text.zig");
const wrap = @import("../screen/wrap.zig");
pub const History = @import("history.zig").History;

pub const Action = enum { none, submit, eof, cancel, complete, clear_screen, search, expand, escape };

/// A line as it was typed: what it shows, and the pastes that stand in it as marks.
pub const Line = struct {
    shown: []u8,
    pastes: [][]u8 = &.{},
    ours: bool = false, // Zinc's own opening, not typed here: it is never shown as a typed line

    pub fn deinit(l: Line, gpa: std.mem.Allocator) void {
        gpa.free(l.shown);
        for (l.pastes) |p| gpa.free(p);
        gpa.free(l.pastes);
    }

    pub fn full(l: Line, a: std.mem.Allocator) ![]u8 {
        return unfold(a, l.shown, l.pastes);
    }

    /// What shows of it, when so many long pastes stand before it in one line.
    pub fn renumbered(l: Line, gpa: std.mem.Allocator, before: usize) ![]u8 {
        var out: []u8 = try gpa.dupe(u8, l.shown);
        errdefer gpa.free(out);
        var i = if (before == 0) 0 else l.pastes.len;
        while (i > 0) : (i -= 1) {
            var b: [2][64]u8 = undefined;
            const p = l.pastes[i - 1];
            const next = try std.mem.replaceOwned(u8, gpa, out, Editor.mark(&b[0], i, p), Editor.mark(&b[1], before + i, p));
            gpa.free(out);
            out = next;
        }
        return out;
    }

    pub fn copy(l: Line, gpa: std.mem.Allocator) !Line {
        const s = try gpa.dupe(u8, l.shown);
        errdefer gpa.free(s);
        const p = try gpa.alloc([]u8, l.pastes.len);
        errdefer gpa.free(p);
        for (l.pastes, p, 0..) |x, *y, i| y.* = gpa.dupe(u8, x) catch |e| {
            for (p[0..i]) |z| gpa.free(z);
            return e;
        };
        return .{ .shown = s, .pastes = p, .ours = l.ours };
    }
};

fn unfold(a: std.mem.Allocator, shown: []const u8, pastes: []const []u8) ![]u8 {
    var out: []u8 = try a.dupe(u8, shown);
    errdefer a.free(out);
    for (pastes, 1..) |p, i| {
        var b: [64]u8 = undefined;
        const next = try std.mem.replaceOwned(u8, a, out, Editor.mark(&b, i, p), p);
        a.free(out);
        out = next;
    }
    return out;
}

pub const Editor = struct {
    gpa: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,
    cur: usize = 0,
    hist: *History,
    /// Browsing history: the entry shown (null: the line being typed, kept in `stash`).
    hist_pos: ?usize = null,
    stash: std.ArrayList(u8) = .empty,
    /// a recalled entry, changed: remembered while Up and Down pass it by
    hist_edit_pos: ?usize = null,
    hist_edit: std.ArrayList(u8) = .empty,
    pasting: bool = false,
    searching: bool = false,
    search_query: std.ArrayList(u8) = .empty,
    search_saved: std.ArrayList(u8) = .empty,
    search_idx: usize = 0, // history index to search below (older matches)
    parser: keys.Parser = .{},
    /// columns of a row on screen: Up and Down go by those rows
    width: usize = 80,
    /// what Ctrl+U, K or W cut last
    cut: std.ArrayList(u8) = .empty,
    /// the line before each change, for Ctrl+Z; letters typed in a row are one
    past: std.ArrayList(Was) = .empty,
    typing: bool = false,
    /// long pastes: a short mark stands for each in the line
    pastes: std.ArrayList([]u8) = .empty,
    paste_at: usize = 0,
    /// Marked with the mouse: a byte range of `buf`, whole paste marks in it, and the
    /// end Shift+click keeps fixed. The cursor stands at the other end.
    sel: ?[2]usize = null,
    anchor: ?usize = null,

    const Was = struct { s: []u8, cur: usize };
    const max_past = 100;

    pub fn init(gpa: std.mem.Allocator, hist: *History) Editor {
        return .{ .gpa = gpa, .hist = hist };
    }

    pub fn deinit(e: *Editor) void {
        e.buf.deinit(e.gpa);
        e.stash.deinit(e.gpa);
        e.hist_edit.deinit(e.gpa);
        e.search_query.deinit(e.gpa);
        e.search_saved.deinit(e.gpa);
        e.cut.deinit(e.gpa);
        e.forget();
        e.past.deinit(e.gpa);
        e.pastes.deinit(e.gpa);
    }

    fn forget(e: *Editor) void {
        for (e.past.items) |w| e.gpa.free(w.s);
        e.past.clearRetainingCapacity();
        for (e.pastes.items) |p| e.gpa.free(p);
        e.pastes.clearRetainingCapacity();
    }

    fn keepWas(e: *Editor) !void {
        if (e.past.items.len == max_past) e.gpa.free(e.past.orderedRemove(0).s);
        const s = try e.gpa.dupe(u8, e.buf.items);
        errdefer e.gpa.free(s);
        try e.past.append(e.gpa, .{ .s = s, .cur = e.cur });
    }

    fn undo(e: *Editor) !void {
        const w = e.past.pop() orelse return;
        defer e.gpa.free(w.s);
        try e.setLine(w.s);
        e.cur = w.cur;
    }

    /// So much is not shown whole, only its mark.
    pub fn long(s: []const u8) bool {
        return s.len > 1200 or std.mem.count(u8, s, "\n") >= 8;
    }

    /// "[pasted 1: 42 lines]" in place of a long paste that has just ended.
    fn fold(e: *Editor) !void {
        const from = @min(e.paste_at, e.cur);
        const s = e.buf.items[from..e.cur];
        if (!long(s)) return;
        const own = try e.gpa.dupe(u8, s);
        e.pastes.append(e.gpa, own) catch |err| {
            e.gpa.free(own);
            return err;
        };
        e.remove(from, e.cur);
        e.cur = from;
        var b: [64]u8 = undefined;
        try e.insert(mark(&b, e.pastes.items.len, own));
    }

    pub fn mark(b: []u8, n: usize, s: []const u8) []const u8 {
        return std.fmt.bufPrint(b, "[pasted {d}: {d} lines]", .{ n, std.mem.count(u8, std.mem.trimEnd(u8, s, "\n"), "\n") + 1 }) catch unreachable;
    }

    /// The line with its pastes in full.
    pub fn full(e: *const Editor, a: std.mem.Allocator) ![]u8 {
        return unfold(a, e.buf.items, e.pastes.items);
    }

    /// Take the line out, its pastes with it.
    pub fn lift(e: *Editor) !Line {
        const s = try e.buf.toOwnedSlice(e.gpa);
        errdefer e.gpa.free(s);
        const p = try e.pastes.toOwnedSlice(e.gpa);
        e.reset();
        return .{ .shown = s, .pastes = p };
    }

    /// Put one in, the cursor at its end.
    pub fn lay(e: *Editor, l: Line) void {
        e.reset();
        e.buf.deinit(e.gpa);
        e.buf = .fromOwnedSlice(l.shown);
        e.pastes.deinit(e.gpa);
        e.pastes = .fromOwnedSlice(l.pastes);
        e.cur = l.shown.len;
    }

    /// Whether Up, or Down, would leave the line's rows.
    pub fn atEdge(e: *const Editor, up: bool) !bool {
        var rows: std.ArrayList(usize) = .empty;
        defer rows.deinit(e.gpa);
        try wrap.starts(e.gpa, &rows, e.buf.items, e.width);
        const at = wrap.rowOf(rows.items, e.cur);
        return if (up) at == 0 else at + 1 == rows.items.len;
    }

    /// Where the marks of long pastes stand. A mark is one thing: it is stepped over and taken
    /// away whole, or what was pasted would be sent no more and nobody would see it.
    fn markIn(e: *const Editor, i: usize) ?[2]usize {
        if (i >= e.pastes.items.len) return null;
        var b: [64]u8 = undefined;
        const m = mark(&b, i + 1, e.pastes.items[i]);
        const from = std.mem.indexOf(u8, e.buf.items, m) orelse return .{ 0, 0 };
        return .{ from, from + m.len };
    }

    /// `from..to`, and all of each mark that it touches.
    fn wholeMarks(e: *const Editor, from: usize, to: usize) [2]usize {
        var r: [2]usize = .{ from, to };
        var i: usize = 0;
        while (e.markIn(i)) |m| : (i += 1) if (r[0] < m[1] and r[1] > m[0]) {
            r = .{ @min(r[0], m[0]), @max(r[1], m[1]) };
        };
        return r;
    }

    /// The cursor to a place that was clicked; a click drops what was marked.
    pub fn place(e: *Editor, to: usize) void {
        e.clearSel();
        e.step(@min(to, e.buf.items.len));
        e.typing = false;
    }

    pub fn clearSel(e: *Editor) void {
        e.sel = null;
        e.anchor = null;
    }

    /// The marked range, marks it touches whole; null: nothing is marked.
    pub fn selected(e: *const Editor) ?[2]usize {
        const r = e.sel orelse return null;
        const w = e.wholeMarks(@min(r[0], e.buf.items.len), @min(r[1], e.buf.items.len));
        return if (w[0] < w[1]) w else null;
    }

    /// The marked text as it was typed, a paste mark unfolded to what it stands for.
    pub fn taken(e: *const Editor, a: std.mem.Allocator) ![]u8 {
        const r = e.selected() orelse return a.dupe(u8, "");
        return unfold(a, e.buf.items[r[0]..r[1]], e.pastes.items);
    }

    fn markRange(e: *Editor, lo: usize, hi: usize, fixed_lo: bool) void {
        const r = e.wholeMarks(@min(lo, hi), @max(lo, hi));
        e.typing = false;
        if (r[0] >= r[1]) return e.clearSel();
        e.sel = r;
        e.anchor = if (fixed_lo) r[0] else r[1];
        e.cur = if (fixed_lo) r[1] else r[0];
    }

    /// The word at `at`, or the paste mark it stands in, whole.
    pub fn selectWord(e: *Editor, at_: usize) void {
        const at = @min(at_, e.buf.items.len);
        var i: usize = 0;
        while (e.markIn(i)) |m| : (i += 1) {
            if (at >= m[0] and at < m[1]) return e.markRange(m[0], m[1], true);
        }
        var lo = at;
        while (lo > 0 and isWord(e.buf.items[lo - 1])) lo -= 1;
        var hi = at;
        while (hi < e.buf.items.len and isWord(e.buf.items[hi])) hi += 1;
        e.markRange(lo, hi, true);
    }

    /// The line at `at` (to its '\n', over the rows it wraps into), whole marks in it.
    pub fn selectLine(e: *Editor, at_: usize) void {
        const at = @min(at_, e.buf.items.len);
        e.markRange(e.lineStart(at), e.lineEnd(at), true);
    }

    /// Extend from `fixed` to the letter at `to`, that letter in it.
    pub fn extendSel(e: *Editor, fixed: usize, to: usize) void {
        const f = @min(fixed, e.buf.items.len);
        const t = @min(to, e.buf.items.len);
        if (t < f) e.markRange(t, f, false) else e.markRange(f, text.next(e.buf.items, t), true);
    }

    /// Dragging from the letter at `press` to the one at `to`: both in it.
    pub fn dragSel(e: *Editor, press: usize, to: usize) void {
        const p = @min(press, e.buf.items.len);
        const t = @min(to, e.buf.items.len);
        if (t < p) e.markRange(t, text.next(e.buf.items, p), false) else e.markRange(p, text.next(e.buf.items, t), true);
    }

    /// The marked text away, the cursor at its start. False: nothing was marked.
    fn takeSel(e: *Editor) bool {
        const r = e.selected() orelse return false;
        e.clearSel();
        e.drop(r[0], r[1]);
        return true;
    }

    /// No place in a mark for the cursor: on to its end, or back to its beginning.
    fn step(e: *Editor, to: usize) void {
        const on = to > e.cur;
        e.cur = to;
        var i: usize = 0;
        while (e.markIn(i)) |m| : (i += 1) if (to > m[0] and to < m[1]) {
            e.cur = if (on) m[1] else m[0];
        };
    }

    fn drop(e: *Editor, from: usize, to: usize) void {
        const r = e.wholeMarks(from, to);
        e.remove(r[0], r[1]);
        e.cur = r[0];
    }

    /// `from` to the cursor becomes `s`; Ctrl+Z takes it back.
    pub fn put(e: *Editor, from: usize, s: []const u8) !void {
        e.clearSel();
        try e.keepWas();
        try e.buf.replaceRange(e.gpa, from, e.cur - from, s);
        e.cur = from + s.len;
    }

    /// Cut `from..to`, for Ctrl+Y.
    fn take(e: *Editor, from: usize, to: usize) !void {
        if (to <= from) return;
        const r = e.wholeMarks(from, to);
        e.cut.clearRetainingCapacity();
        try e.cut.appendSlice(e.gpa, e.buf.items[r[0]..r[1]]);
        e.drop(from, to);
    }

    pub fn line(e: *const Editor) []const u8 {
        return e.buf.items;
    }

    /// Start a fresh line (after a submit or cancel).
    pub fn reset(e: *Editor) void {
        e.clearSel();
        e.buf.clearRetainingCapacity();
        e.cur = 0;
        e.hist_pos = null;
        e.hist_edit_pos = null;
        e.hist_edit.clearRetainingCapacity();
        e.pasting = false;
        e.searching = false;
        e.typing = false;
        e.search_query.clearRetainingCapacity();
        e.forget();
    }

    pub fn feed(e: *Editor, b: u8) !Action {
        const k = e.parser.feed(b) orelse return .none;
        return e.apply(k);
    }

    pub fn feedAll(e: *Editor, s: []const u8) !Action {
        var last: Action = .none;
        for (s) |b| {
            last = try e.feed(b);
            if (last != .none) return last;
        }
        return last;
    }

    pub fn setLine(e: *Editor, s: []const u8) !void {
        e.clearSel();
        e.buf.clearRetainingCapacity();
        e.cur = 0;
        try e.buf.appendSlice(e.gpa, s);
        e.cur = s.len;
    }

    /// The line goes away; Ctrl+Z brings it back, until the next message is sent.
    pub fn clear(e: *Editor) !void {
        if (e.buf.items.len > 0) try e.keepWas();
        try e.setLine("");
        e.hist_pos = null;
        e.hist_edit_pos = null;
        e.hist_edit.clearRetainingCapacity();
        e.pasting = false;
        e.typing = false;
        e.searching = false;
        e.search_query.clearRetainingCapacity();
    }

    /// At the cursor; what is marked is unmarked, not taken away. (Typing takes it first: `apply`.)
    pub fn insert(e: *Editor, s: []const u8) !void {
        e.clearSel();
        try e.buf.insertSlice(e.gpa, e.cur, s);
        e.cur += s.len;
    }

    pub fn apply(e: *Editor, k: keys.Key) !Action {
        if (e.searching) return e.applySearch(k);
        if (e.pasting) switch (k) {
            .enter, .newline, .newline_ctrl => {
                _ = e.takeSel();
                try e.insert("\n");
                return .none;
            },
            .tab => {
                _ = e.takeSel();
                try e.insert("    ");
                return .none;
            },
            .char, .paste_end => {},
            else => return .none, // control keys pasted as text are not commands
        };
        const typed = k == .char;
        switch (k) {
            .char, .backspace, .delete, .kill_end, .kill_start, .kill_word, .kill_next, .yank, .newline, .newline_ctrl, .paste_begin => if (!e.pasting and !(typed and e.typing)) try e.keepWas(),
            else => {},
        }
        e.typing = typed and k.char.b[0] != ' ';
        switch (k) {
            .char => {
                _ = e.takeSel(); // (typed text stands in the marked text's place)
                try e.insert(k.bytes());
            },
            .paste_begin => {
                e.pasting = true;
                if (e.selected()) |r| e.cur = r[0]; // (the first letter put in takes the mark's place: `apply` drops it there)
                e.paste_at = e.cur;
            },
            .paste_end => if (e.pasting) {
                e.pasting = false;
                try e.fold();
            },
            .newline, .newline_ctrl => {
                _ = e.takeSel();
                try e.insert("\n");
            },
            .enter => {
                e.clearSel();
                // a trailing backslash continues the message on a new line
                if (e.cur == e.buf.items.len and std.mem.endsWith(u8, e.buf.items, "\\")) {
                    e.buf.items[e.buf.items.len - 1] = '\n';
                    return .none;
                }
                return .submit;
            },
            .backspace => if (!e.takeSel() and e.cur > 0) e.drop(text.prev(e.buf.items, e.cur), e.cur),
            .delete => if (!e.takeSel() and e.cur < e.buf.items.len) e.drop(e.cur, text.next(e.buf.items, e.cur)),
            .eof => {
                if (e.buf.items.len == 0) return .eof;
                if (!e.takeSel() and e.cur < e.buf.items.len) e.drop(e.cur, text.next(e.buf.items, e.cur));
            },
            .left, .background => {
                e.clearSel();
                e.step(text.prev(e.buf.items, e.cur));
            },
            .right, .find => {
                e.clearSel();
                e.step(text.next(e.buf.items, e.cur));
            },
            .home => {
                e.clearSel();
                e.cur = e.lineStart(e.cur);
            },
            .end => {
                e.clearSel();
                e.cur = e.lineEnd(e.cur);
            },
            .word_left => {
                e.clearSel();
                e.step(e.wordLeft());
            },
            .word_right => {
                e.clearSel();
                e.step(e.wordRight());
            },
            .kill_end => {
                e.clearSel();
                try e.take(e.cur, e.lineEnd(e.cur));
            },
            .kill_start => {
                e.clearSel();
                try e.take(e.lineStart(e.cur), e.cur);
            },
            .kill_word => {
                e.clearSel();
                try e.take(e.wordLeft(), e.cur);
            },
            .kill_next => {
                e.clearSel();
                try e.take(e.cur, e.wordRight());
            },
            .yank => {
                _ = e.takeSel();
                try e.insert(e.cut.items);
            },
            .undo => try e.undo(),
            .up => {
                e.clearSel();
                if (!try e.vertical(-1)) try e.historyMove(-1);
            },
            .down => {
                e.clearSel();
                if (!try e.vertical(1)) try e.historyMove(1);
            },
            .tab => return .complete,
            .clear_screen => return .clear_screen,
            .edit, .stash, .focus_in, .focus_out, .scheme, .tone, .page_up, .page_down, .mouse, .back_tab, .think_view, .paste, .look, .clip => {},
            .history_search => {
                e.clearSel();
                e.searching = true;
                e.search_query.clearRetainingCapacity();
                e.search_idx = e.hist.items.items.len;
                e.search_saved.clearRetainingCapacity();
                try e.search_saved.appendSlice(e.gpa, e.buf.items);
                return .search;
            },
            .expand_last => return .expand,
            .escape => return .escape,
            .interrupt => {
                try e.clear();
                return .cancel;
            },
        }
        return .none;
    }

    /// Ctrl+R: type to filter history (newest first); Enter keeps the match, Esc/Ctrl+C restores.
    fn applySearch(e: *Editor, k: keys.Key) !Action {
        if (e.pasting) switch (k) { // a pasted line break neither takes the match nor sends it
            .char, .paste_end => {},
            else => return .search,
        };
        switch (k) {
            .paste_begin => {
                e.pasting = true;
                return .search;
            },
            .escape, .interrupt => {
                e.searching = false;
                try e.setLine(e.search_saved.items);
                return .search;
            },
            .enter, .newline, .newline_ctrl => {
                e.searching = false;
                return .search;
            },
            .backspace => {
                if (e.search_query.items.len == 0) return .search; // nothing to delete: the match stays
                const p = text.prev(e.search_query.items, e.search_query.items.len);
                e.search_query.items.len = p;
                e.search_idx = e.hist.items.items.len;
            },
            .paste_end => {
                e.pasting = false;
                return .search;
            },
            .char => {
                try e.search_query.appendSlice(e.gpa, k.bytes());
                e.search_idx = e.hist.items.items.len;
            },
            .history_search, .up => return e.searchStep(true),
            .down => return e.searchStep(false),
            else => return .search,
        }
        if (k == .char or k == .backspace) return e.searchStep(true); // from the newest: search_idx is len
        return .search;
    }

    fn searchStep(e: *Editor, older: bool) !Action {
        const q = e.search_query.items;
        const len = e.hist.items.items.len;
        var i = @min(e.search_idx, len);
        while (if (older) i > 0 else i + 1 < len) {
            if (older) i -= 1 else i += 1;
            const item = e.hist.items.items[i];
            if (q.len == 0 or std.mem.indexOf(u8, item, q) != null) {
                e.search_idx = i;
                try e.setLine(item);
                e.hist_pos = null;
                return .search;
            }
        }
        return .search;
    }

    fn remove(e: *Editor, from: usize, to: usize) void {
        e.clearSel();
        if (to <= from) return;
        const items = e.buf.items;
        std.mem.copyForwards(u8, items[from..], items[to..]);
        e.buf.shrinkRetainingCapacity(items.len - (to - from));
    }

    fn lineStart(e: *const Editor, i: usize) usize {
        return if (std.mem.lastIndexOfScalar(u8, e.buf.items[0..i], '\n')) |n| n + 1 else 0;
    }

    fn lineEnd(e: *const Editor, i: usize) usize {
        return if (std.mem.indexOfScalarPos(u8, e.buf.items, i, '\n')) |n| n else e.buf.items.len;
    }

    fn isWord(b: u8) bool {
        return std.ascii.isAlphanumeric(b) or b == '_' or b >= 0x80;
    }

    fn wordLeft(e: *const Editor) usize {
        var i = e.cur;
        const s = e.buf.items;
        while (i > 0 and !isWord(s[i - 1])) i -= 1;
        while (i > 0 and isWord(s[i - 1])) i -= 1;
        return i;
    }

    fn wordRight(e: *const Editor) usize {
        var i = e.cur;
        const s = e.buf.items;
        while (i < s.len and !isWord(s[i])) i += 1;
        while (i < s.len and isWord(s[i])) i += 1;
        return i;
    }

    /// Up/Down over the rows as they are on screen; false at the first or last.
    fn vertical(e: *Editor, dir: i2) !bool {
        var rows: std.ArrayList(usize) = .empty;
        defer rows.deinit(e.gpa);
        const s = e.buf.items;
        try wrap.starts(e.gpa, &rows, s, e.width);
        const at = wrap.rowOf(rows.items, e.cur);
        if (if (dir < 0) at == 0 else at + 1 == rows.items.len) return false;
        const col = text.width(s[rows.items[at]..e.cur]);
        const to = if (dir < 0) at - 1 else at + 1;
        // a row's last place is before its line break, or before the next row's first letter
        const end = if (to + 1 < rows.items.len) text.prev(s, rows.items[to + 1]) else s.len;
        var i = rows.items[to];
        while (i < end and text.width(s[rows.items[to]..text.next(s, i)]) <= col) i = text.next(s, i);
        e.step(i);
        return true;
    }

    /// The line is one from before, as it was sent.
    pub fn recalled(e: *const Editor) bool {
        const p = e.hist_pos orelse return false;
        return p < e.hist.items.items.len and std.mem.eql(u8, e.buf.items, e.hist.items.items[p]);
    }

    fn historyMove(e: *Editor, dir: i2) !void {
        const n = e.hist.items.items.len;
        if (n == 0) return;
        // a recalled entry that was changed is remembered, so passing it by loses nothing
        if (e.hist_pos) |p| if (p < n) {
            if (!std.mem.eql(u8, e.buf.items, e.hist.items.items[p])) {
                e.hist_edit_pos = p;
                e.hist_edit.clearRetainingCapacity();
                try e.hist_edit.appendSlice(e.gpa, e.buf.items);
            } else if (e.hist_edit_pos == p) {
                e.hist_edit_pos = null;
                e.hist_edit.clearRetainingCapacity();
            }
        };
        if (dir < 0) {
            const pos = if (e.hist_pos) |p| (if (p == 0) return else p - 1) else blk: {
                e.stash.clearRetainingCapacity();
                try e.stash.appendSlice(e.gpa, e.buf.items);
                break :blk n - 1;
            };
            e.hist_pos = pos;
            try e.setLine(e.histAt(pos));
        } else {
            const p = e.hist_pos orelse return;
            if (p + 1 < n) {
                e.hist_pos = p + 1;
                try e.setLine(e.histAt(p + 1));
            } else {
                e.hist_pos = null;
                try e.setLine(e.stash.items);
            }
        }
    }

    /// The entry at `pos`, as changed while it was recalled, if it was.
    fn histAt(e: *const Editor, pos: usize) []const u8 {
        return if (e.hist_edit_pos == pos) e.hist_edit.items else e.hist.items.items[pos];
    }
};

test {
    _ = @import("editor_test.zig");
}
