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
        return .{ .shown = s, .pastes = p };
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

    const Was = struct { s: []u8, cur: usize };
    const max_past = 100;

    pub fn init(gpa: std.mem.Allocator, hist: *History) Editor {
        return .{ .gpa = gpa, .hist = hist };
    }

    pub fn deinit(e: *Editor) void {
        e.buf.deinit(e.gpa);
        e.stash.deinit(e.gpa);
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

    /// The cursor to a place that was clicked.
    pub fn place(e: *Editor, to: usize) void {
        e.step(@min(to, e.buf.items.len));
        e.typing = false;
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
        e.buf.clearRetainingCapacity();
        e.cur = 0;
        e.hist_pos = null;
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
        e.pasting = false;
        e.typing = false;
        e.searching = false;
        e.search_query.clearRetainingCapacity();
    }

    pub fn insert(e: *Editor, s: []const u8) !void {
        try e.buf.insertSlice(e.gpa, e.cur, s);
        e.cur += s.len;
    }

    pub fn apply(e: *Editor, k: keys.Key) !Action {
        if (e.searching) return e.applySearch(k);
        if (e.pasting) switch (k) {
            .enter, .newline, .newline_ctrl => {
                try e.insert("\n");
                return .none;
            },
            .tab => {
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
            .char => try e.insert(k.bytes()),
            .paste_begin => {
                e.pasting = true;
                e.paste_at = e.cur;
            },
            .paste_end => if (e.pasting) {
                e.pasting = false;
                try e.fold();
            },
            .newline, .newline_ctrl => try e.insert("\n"),
            .enter => {
                // a trailing backslash continues the message on a new line
                if (e.cur == e.buf.items.len and std.mem.endsWith(u8, e.buf.items, "\\")) {
                    e.buf.items[e.buf.items.len - 1] = '\n';
                    return .none;
                }
                return .submit;
            },
            .backspace => if (e.cur > 0) e.drop(text.prev(e.buf.items, e.cur), e.cur),
            .delete => if (e.cur < e.buf.items.len) e.drop(e.cur, text.next(e.buf.items, e.cur)),
            .eof => {
                if (e.buf.items.len == 0) return .eof;
                if (e.cur < e.buf.items.len) e.drop(e.cur, text.next(e.buf.items, e.cur));
            },
            .left, .background => e.step(text.prev(e.buf.items, e.cur)),
            .right, .find => e.step(text.next(e.buf.items, e.cur)),
            .home => e.cur = e.lineStart(e.cur),
            .end => e.cur = e.lineEnd(e.cur),
            .word_left => e.step(e.wordLeft()),
            .word_right => e.step(e.wordRight()),
            .kill_end => try e.take(e.cur, e.lineEnd(e.cur)),
            .kill_start => try e.take(e.lineStart(e.cur), e.cur),
            .kill_word => try e.take(e.wordLeft(), e.cur),
            .kill_next => try e.take(e.cur, e.wordRight()),
            .yank => try e.insert(e.cut.items),
            .undo => try e.undo(),
            .up => if (!try e.vertical(-1)) try e.historyMove(-1),
            .down => if (!try e.vertical(1)) try e.historyMove(1),
            .tab => return .complete,
            .clear_screen => return .clear_screen,
            .edit, .stash, .focus_in, .focus_out, .scheme, .tone, .page_up, .page_down, .mouse, .back_tab, .think_view, .paste, .look, .clip => {},
            .history_search => {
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
        if (dir < 0) {
            const pos = if (e.hist_pos) |p| (if (p == 0) return else p - 1) else blk: {
                e.stash.clearRetainingCapacity();
                try e.stash.appendSlice(e.gpa, e.buf.items);
                break :blk n - 1;
            };
            e.hist_pos = pos;
            try e.setLine(e.hist.items.items[pos]);
        } else {
            const p = e.hist_pos orelse return;
            if (p + 1 < n) {
                e.hist_pos = p + 1;
                try e.setLine(e.hist.items.items[p + 1]);
            } else {
                e.hist_pos = null;
                try e.setLine(e.stash.items);
            }
        }
    }
};

const T = struct {
    hist: History,
    ed: Editor,
    fn init(self: *T) void {
        self.hist = History.init(std.testing.allocator, 100);
        self.ed = Editor.init(std.testing.allocator, &self.hist);
    }
    fn deinit(self: *T) void {
        self.ed.deinit();
        self.hist.deinit();
    }
};

test "editing keys move the cursor and change the buffer" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    const e = &t.ed;
    try std.testing.expectEqual(Action.none, try e.feedAll("héllo wörld"));
    try std.testing.expectEqual(@as(usize, 13), e.cur);
    _ = try e.feedAll("\x1b[1;5D"); // Ctrl+Left
    try std.testing.expectEqual(@as(usize, 7), e.cur);
    _ = try e.feedAll("\x7f\x7f"); // two Backspaces: " " and "o"
    try std.testing.expectEqualStrings("héllwörld", e.line());
    _ = try e.feedAll("\x01\x1b[3~"); // Home, Delete
    try std.testing.expectEqualStrings("éllwörld", e.line());
    _ = try e.feedAll("\x1b[F\x17"); // End, Ctrl+W
    try std.testing.expectEqualStrings("", e.line());
    _ = try e.feedAll("ab\x1b[D\x1b[DX\x0b"); // Left Left X Ctrl+K
    try std.testing.expectEqualStrings("X", e.line());
    _ = try e.feedAll(" two three\x01\x1b[C\x1b[3;5~\x1bd"); // Ctrl+Delete, Alt+D
    try std.testing.expectEqualStrings("X", e.line());
    try std.testing.expectEqual(Action.cancel, try e.feedAll("\x03"));
    try std.testing.expectEqualStrings("", e.line());
    try std.testing.expectEqual(Action.eof, try e.feedAll("\x04"));
}

test "multi-line input: Alt+Enter, trailing backslash, bracketed paste" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    const e = &t.ed;
    try std.testing.expectEqual(Action.none, try e.feedAll("one\x1b\rtwo\\\r"));
    try std.testing.expectEqualStrings("one\ntwo\n", e.line());
    try std.testing.expectEqual(Action.none, try e.feedAll("\x1b[200~a\rb\r\x1b[201~"));
    try std.testing.expectEqualStrings("one\ntwo\na\nb\n", e.line());
    try std.testing.expectEqual(Action.submit, try e.feedAll("c\r"));
    try std.testing.expectEqualStrings("one\ntwo\na\nb\nc", e.line());
    // Up inside the buffer moves a line, Home/End stay on it
    _ = try e.feedAll("\x1b[A\x05");
    try std.testing.expectEqual(@as(usize, 11), e.cur);
}

test "history: Up/Down walk it and restore the typed line" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    try t.hist.add("first");
    try t.hist.add("second");
    const e = &t.ed;
    _ = try e.feedAll("draft");
    _ = try e.feedAll("\x1b[A");
    try std.testing.expectEqualStrings("second", e.line());
    _ = try e.feedAll("\x1b[A\x1b[A");
    try std.testing.expectEqualStrings("first", e.line());
    _ = try e.feedAll("\x1b[B\x1b[B");
    try std.testing.expectEqualStrings("draft", e.line());
    try std.testing.expectEqual(Action.complete, try e.feedAll("\t"));
}

test "Ctrl+J inserts a newline, Esc is its own action, Ctrl+R filters history" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    const e = &t.ed;
    _ = try e.feedAll("one");
    _ = try e.feedAll("\n"); // Ctrl+J byte
    try std.testing.expectEqualStrings("one\n", e.line());
    _ = e.parser.timeout();
    // that key is .escape (handled by loop on timeout); text continues
    _ = try e.feedAll("two");
    try std.testing.expectEqualStrings("one\ntwo", e.line());
    try t.hist.add("alpha first");
    try t.hist.add("beta second");
    try std.testing.expectEqual(Action.search, try e.feedAll("\x12"));
    // feedAll stops at the first .search, so feed the query bytes one by one
    for ("alp") |b| _ = try e.feed(b);
    try std.testing.expectEqualStrings("alpha first", e.line());
    // Enter keeps the match and leaves search mode
    _ = try e.feed('\r');
    try std.testing.expectEqualStrings("alpha first", e.line());
    _ = try e.feedAll("\x12");
    _ = try e.feed('b');
    try std.testing.expectEqualStrings("beta second", e.line());
    _ = try e.feed(0x1b);
    const esc = e.parser.timeout().?;
    try std.testing.expectEqual(Action.search, try e.apply(esc));
    try std.testing.expectEqualStrings("alpha first", e.line());
}

test "control bytes inside a bracketed paste are text, not commands" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    const e = &t.ed;
    _ = try e.feedAll("\x1b[200~ab\x03cd\x12ef\x04\x17gh\x1b[201~");
    try std.testing.expectEqualStrings("abcdefgh", e.line());
    try std.testing.expect(!e.pasting and !e.searching);
}

test "Backspace on an empty search query keeps the match" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    const e = &t.ed;
    try t.hist.add("a");
    try t.hist.add("b");
    _ = try e.feedAll("\x12"); // Ctrl+R, then Up twice: the newest, then "a"
    _ = try e.feedAll("\x1b[A");
    try std.testing.expectEqualStrings("b", e.line());
    _ = try e.feedAll("\x1b[A");
    try std.testing.expectEqualStrings("a", e.line());
    _ = try e.feedAll("\x7f");
    try std.testing.expectEqualStrings("a", e.line());
}

test "Ctrl+Z takes back a change, Ctrl+Y puts back what was cut" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    const e = &t.ed;
    _ = try e.feedAll("one two");
    _ = try e.feedAll("\x17"); // Ctrl+W
    try std.testing.expectEqualStrings("one ", e.line());
    _ = try e.feedAll("\x19\x19");
    try std.testing.expectEqualStrings("one twotwo", e.line());
    _ = try e.feedAll("\x1a\x1a\x1a");
    try std.testing.expectEqualStrings("one two", e.line());
    _ = try e.feedAll("\x1a");
    try std.testing.expectEqualStrings("one ", e.line());
    _ = try e.feedAll("\x1a\x1a\x1a\x1a");
    try std.testing.expectEqualStrings("", e.line());
}

test "a draft that Ctrl+C took away comes back with Ctrl+Z, its paste too, and is gone once a message is sent" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    const e = &t.ed;
    const long: [20][4]u8 = @splat("row\r".*);
    for ([_][]const u8{ "see \x1b[200~", @ptrCast(&long), "\x1b[201~ ok" }) |x| _ = try e.feedAll(x);
    try std.testing.expectEqual(Action.cancel, try e.feedAll("\x03"));
    try std.testing.expectEqualStrings("", e.line());
    _ = try e.feedAll("\x1a");
    try std.testing.expectEqualStrings("see [pasted 1: 20 lines] ok", e.line());
    const all = try e.full(std.testing.allocator);
    defer std.testing.allocator.free(all);
    try std.testing.expectEqual(@as(usize, 4 + 80 + 3), all.len);
    const l = try e.lift(); // sent
    defer l.deinit(std.testing.allocator);
    _ = try e.feedAll("\x1a");
    try std.testing.expectEqualStrings("", e.line());
}

test "a long paste is a short mark in the line, whole when sent, and one Backspace away" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    const e = &t.ed;
    const long: [20][4]u8 = @splat("row\r".*);
    for ([_][]const u8{ "see \x1b[200~", @ptrCast(&long), "\x1b[201~ ok" }) |x| _ = try e.feedAll(x);
    try std.testing.expectEqualStrings("see [pasted 1: 20 lines] ok", e.line());
    const all = try e.full(std.testing.allocator);
    defer std.testing.allocator.free(all);
    try std.testing.expect(std.mem.startsWith(u8, all, "see row\nrow\n") and std.mem.endsWith(u8, all, "row\n ok") and all.len == 4 + 80 + 3);
    _ = try e.feedAll("\x7f\x7f\x7f\x7f");
    try std.testing.expectEqualStrings("see ", e.line());
    _ = try e.feedAll("\x1a");
    try std.testing.expectEqualStrings("see [pasted 1: 20 lines]", e.line());
}

test "the mark of a paste is one thing: no key cuts into it" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    const e = &t.ed;
    const long: [20][4]u8 = @splat("row\r".*);
    const m = "[pasted 1: 20 lines]";
    for ([_]struct { []const u8, []const u8, usize }{
        .{ "\x17", "a ", 2 }, // Ctrl+W
        .{ "\x1b[D\x1b[3~", "a ", 2 }, // left, Delete
        .{ "\x1b[D\x1b[Cx", "a " ++ m ++ "x", 3 + m.len }, // left and right step over it
        .{ "\x1b[1;5Dx", "a x" ++ m, 3 }, // a word to the left
        .{ "\x01\x1b[1;5C\x1b[1;5Cx", "a " ++ m ++ "x", 3 + m.len }, // and to the right
        .{ "\x17\x19", "a " ++ m, 2 + m.len }, // Ctrl+Y puts it back
        .{ "\x1b[D\x0b", "a ", 2 }, // Ctrl+K before it
    }) |x| {
        e.reset();
        for ([_][]const u8{ "a \x1b[200~", @ptrCast(&long), "\x1b[201~", x[0] }) |s| _ = try e.feedAll(s);
        errdefer std.debug.print("{f}\n", .{std.ascii.hexEscape(x[0], .lower)});
        try std.testing.expectEqualStrings(x[1], e.line());
        try std.testing.expectEqual(x[2], e.cur);
        const all = try e.full(std.testing.allocator);
        defer std.testing.allocator.free(all);
        try std.testing.expectEqual(std.mem.indexOf(u8, x[1], m) != null, std.mem.indexOf(u8, all, "row\nrow\n") != null);
    }
}

test "Up and Down go by the rows on screen" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    const e = &t.ed;
    e.width = 10;
    _ = try e.feedAll("fix the slug test now"); // "fix the " "slug test " "now"
    _ = try e.feedAll("\x1b[A");
    try std.testing.expectEqual(@as(usize, 11), e.cur);
    _ = try e.feedAll("\x1b[A");
    try std.testing.expectEqual(@as(usize, 3), e.cur);
    _ = try e.feedAll("\x1b[B\x1b[B");
    try std.testing.expectEqual(@as(usize, 21), e.cur);
}

test "reverse search: Down goes to the next newer match" {
    var t: T = undefined;
    t.init();
    defer t.deinit();
    const e = &t.ed;
    for ([_][]const u8{ "m1", "x", "m2", "m3" }) |h| try t.hist.add(h);
    _ = try e.feedAll("\x12");
    _ = try e.feedAll("m");
    try std.testing.expectEqualStrings("m3", e.line());
    _ = try e.feedAll("\x1b[A");
    _ = try e.feedAll("\x1b[A");
    try std.testing.expectEqualStrings("m1", e.line());
    _ = try e.feedAll("\x1b[B");
    try std.testing.expectEqualStrings("m2", e.line());
    _ = try e.feedAll("\x1b[B");
    _ = try e.feedAll("\x1b[B"); // the newest match stays
    try std.testing.expectEqualStrings("m3", e.line());
}
