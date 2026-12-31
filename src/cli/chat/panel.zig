//! A question in place of the line: ready answers to choose from, each with its note beside it (under
//! it where there is no room), and one to type. Several questions stand behind tabs, with what was
//! answered at the end. Over a command's answers stands the command (block.zig). A state machine over
//! keys, and the rows to draw; loop.zig shows it, for the allow prompt, the model's own
//! questions (ask.zig) and /config.
const std = @import("std");
const keys = @import("keys.zig");
const text = @import("text.zig");
const wrap = @import("wrap.zig");
const block = @import("block.zig");
const sep = text.sep;
const theme = @import("theme.zig");

/// `first`: the one that whoever asks would take.
pub const Choice = struct { label: []const u8, note: []const u8 = "", letter: u8 = 0, first: bool = false };

pub const Question = struct {
    head: []const u8 = "", // its tab
    text: []const u8,
    note: []const u8 = "", // dim, under the text: why
    also: []const u8 = "", // the same, in rows of its own that are never cut
    block: []const u8 = "", // what it is about: a command
    hot: []const [2]u32 = &.{}, // the bytes of it that are bold
    choices: []const Choice,
    many: bool = false,
    other: []const u8 = "Something else", // the answer to type; "": none
    at: usize = 0, // the choice the mark starts on
    secret: bool = false, // what is typed does not show
    blank: bool = false, // Enter on the empty line answers too, with no words
};

pub const max_questions = 4;
pub const max_choices = 24;
const max_typed = 2000;
const hidden: []const u8 = &@as([200]u8, @splat('*'));

pub const Panel = struct {
    gpa: std.mem.Allocator,
    title: []const u8 = "Ask",
    qs: []const Question,
    tab: usize = 0, // qs.len: the last one, "Send"
    cur: [max_questions]usize = @splat(0),
    picked: [max_questions]u32 = @splat(0),
    typed: [max_questions]std.ArrayList(u8) = @splat(.empty),
    state: enum { open, done, closed } = .open,
    pasting: bool = false,
    last: usize = max_questions, // on the last page: the answer that Enter changes; else it sends
    back: bool = false, // one is changed: then the last page comes again
    all: ?usize = null, // Ctrl+O: the command from this row on
    next_row: ?usize = null, // and where it goes on, as it was drawn
    board: ?*@import("board.zig").Board = null, // a screen of rows (there are no questions then)
    own: bool = false, // the user opened it: it stands at once
    local: bool = false, // only the terminal may answer it (sudo_panel.zig: a password is asked there)
    /// No question: the terminal is lent while `f` runs, on the thread that reads the keys (loop.zig).
    aside: ?struct { ctx: *anyopaque, f: *const fn (*anyopaque) void } = null,
    gone: ?*std.atomic.Value(bool) = null, // true: what it waited for came another way (loop.zig)

    pub fn init(gpa: std.mem.Allocator, title: []const u8, qs: []const Question) Panel {
        var p: Panel = .{ .gpa = gpa, .title = title, .qs = qs[0..@min(qs.len, max_questions)] };
        for (p.qs, 0..) |q, i| p.cur[i] = @min(q.at, count(q) -| 1);
        return p;
    }

    pub fn deinit(p: *Panel) void {
        for (&p.typed) |*t| {
            std.crypto.secureZero(u8, t.allocatedSlice());
            t.deinit(p.gpa);
        }
    }

    /// Whether a choice of this name shows all of it in a window of `cols` columns.
    pub fn holds(label: []const u8, cols: usize) bool {
        return text.width(label) <= @min(cols, @import("screen.zig").cap) -| 6;
    }

    /// Rows to choose from: the choices and the one to type.
    fn count(q: Question) usize {
        return @min(q.choices.len, max_choices) + @intFromBool(q.other.len > 0);
    }

    /// Yes or no: to leave it is the no.
    fn saysNo(q: Question) bool {
        for (q.choices) |c| if (c.letter == 'n') return true;
        return false;
    }

    /// One question with one answer needs no "Send": the choice is it.
    fn alone(p: *const Panel) bool {
        return p.qs.len == 1 and !p.qs[0].many;
    }

    fn onOther(p: *const Panel) bool {
        return p.tab < p.qs.len and p.qs[p.tab].other.len > 0 and p.cur[p.tab] + 1 == count(p.qs[p.tab]);
    }

    pub fn answered(p: *const Panel, i: usize) bool {
        return p.picked[i] != 0;
    }

    pub fn chose(p: *const Panel, i: usize, c: usize) bool {
        return p.picked[i] >> @intCast(c) & 1 == 1;
    }

    /// What was typed for question `i`, when that is (part of) its answer.
    pub fn words(p: *const Panel, i: usize) []const u8 {
        const q = p.qs[i];
        return if (q.other.len > 0 and p.chose(i, count(q) - 1)) std.mem.trim(u8, p.typed[i].items, " \n") else "";
    }

    /// What is pasted is the user's own words, whatever it begins with: "yes, but not here" must
    /// not allow a command, and its line breaks take nothing.
    fn pasted(p: *Panel, k: keys.Key) !void {
        const s: []const u8 = switch (k) {
            .char => k.bytes(),
            .enter, .newline, .newline_ctrl, .tab => " ",
            else => return,
        };
        if (p.onOther() and p.typed[p.tab].items.len + s.len <= max_typed) {
            if (p.qs[p.tab].secret) try p.typed[p.tab].ensureTotalCapacity(p.gpa, max_typed + 8);
            try p.typed[p.tab].appendSlice(p.gpa, s);
        }
    }

    pub fn key(p: *Panel, k: keys.Key) !void {
        if (p.board) |b| return b.key(p, k);
        if (k == .paste_begin) {
            p.pasting = true;
            if (p.tab < p.qs.len and p.qs[p.tab].other.len > 0) p.cur[p.tab] = count(p.qs[p.tab]) - 1;
            return;
        }
        if (k == .paste_end) {
            p.pasting = false;
            return;
        }
        if (p.pasting) return p.pasted(k);
        if (k == .escape or k == .interrupt) {
            p.state = .closed;
            return;
        }
        if (p.tab == p.qs.len) switch (k) {
            .left, .back_tab => p.open(p.qs.len - 1),
            .up => p.last = @min(p.last, p.qs.len) -| 1,
            .down => p.last = @min(p.last + 1, p.qs.len),
            .enter => if (p.last < p.qs.len) {
                p.open(p.last);
                p.back = true;
            } else {
                p.state = .done;
            },
            else => {},
        } else {
            const i = p.tab;
            const q = p.qs[i];
            const n = count(q);
            const line = &p.typed[i];
            switch (k) {
                .up => p.cur[i] = (p.cur[i] + n - 1) % n,
                .down => p.cur[i] = (p.cur[i] + 1) % n,
                .left, .back_tab => if (!(p.onOther() and line.items.len > 0)) p.open(p.tab -| 1),
                .right, .tab => if (!p.alone()) p.open(p.tab + 1),
                .expand_last => p.all = p.next_row,
                .enter => try p.take(p.cur[i], q.many and !p.onOther()),
                .backspace => if (p.onOther()) {
                    line.items.len = text.prev(line.items, line.items.len);
                },
                .kill_start, .kill_word => if (p.onOther()) line.clearRetainingCapacity(),
                .char => if (p.onOther()) {
                    if (q.secret) try line.ensureTotalCapacity(p.gpa, max_typed + 8); // no copies of it left behind
                    if (line.items.len < max_typed) try line.appendSlice(p.gpa, k.bytes());
                } else if (k.char.n == 1) {
                    const c = k.char.b[0];
                    if (c == ' ' and q.many) return p.take(p.cur[i], true);
                    if (c >= '1' and c <= '9' and c - '1' < n) {
                        p.cur[i] = c - '1';
                        if (!p.onOther()) try p.take(p.cur[i], q.many);
                        return;
                    }
                    for (q.choices, 0..) |x, j| if (x.letter != 0 and x.letter == std.ascii.toLower(c)) return p.take(j, q.many);
                },
                else => {},
            }
        }
    }

    /// Choose row `c`. `toggle`: one of several, and the question stays.
    fn take(p: *Panel, c: usize, toggle: bool) !void {
        const i = p.tab;
        const q = p.qs[i];
        const bit = @as(u32, 1) << @intCast(c);
        p.cur[i] = c;
        const own = q.other.len > 0 and c + 1 == count(q);
        if (own and !q.blank and std.mem.trim(u8, p.typed[i].items, " ").len == 0) { // nothing typed yet
            if (q.many) p.next();
            return;
        }
        if (toggle) {
            p.picked[i] ^= bit;
            return;
        }
        p.picked[i] = if (q.many) p.picked[i] | bit else bit;
        p.next();
    }

    fn next(p: *Panel) void {
        if (p.alone()) p.state = .done else p.open(if (p.back) p.qs.len else p.tab + 1);
    }

    /// Question `i`, or the last page.
    fn open(p: *Panel, i: usize) void {
        p.tab = i;
        p.last = max_questions;
        p.back = false;
        p.all = null;
    }

    // ---- drawing ----

    pub const Drawn = struct {
        cursor: ?struct { row: usize, col: usize } = null,
        end: usize = 0, // the row after the last choice
        first: usize = 0, // the first choice that shows, and the row each of them begins in
        at: [max_choices + 1]u16 = @splat(none),
        tabs: [max_questions + 1][2]u16 = @splat(.{ none, none }), // the columns of each in the first row
        const none = std.math.maxInt(u16);
    };

    /// A click at row `row`, column `col`: the mark goes to that choice, or that tab opens. True: it
    /// was on the marked one already, which takes it.
    pub fn click(p: *Panel, d: *const Drawn, row: usize, col: usize) bool {
        if (p.board) |b| return b.click(row);
        if (row == 0) for (d.tabs, 0..) |t, i| if (t[0] != Drawn.none and col >= t[0] and col < t[1]) {
            p.open(i);
            return false;
        };
        for (d.at, 0..) |from, c| {
            if (from == Drawn.none or row < from) continue;
            const end = if (c + 1 < d.at.len and d.at[c + 1] != Drawn.none) d.at[c + 1] else d.end;
            if (row >= end) continue;
            if (p.tab == p.qs.len) { // the answers before they are sent: back to that question
                p.open(c);
                p.back = true;
                return false;
            }
            const was = p.cur[p.tab];
            p.cur[p.tab] = c;
            return was == c;
        }
        if (p.tab < p.qs.len or row != d.end + 1) return false; // (`takes`)
        p.last = max_questions; // "Send"
        return true;
    }

    /// Whether a click there does something, for the mouse pointer.
    pub fn takes(p: *const Panel, d: *const Drawn, row: usize, col: usize) bool {
        if (p.state != .open) return false;
        if (p.board) |b| return row < b.drawn and b.shows(b.lines[row]);
        if (row == 0) for (d.tabs) |t| if (t[0] != Drawn.none and col >= t[0] and col < t[1]) return true;
        for (d.at) |from| if (from != Drawn.none and row >= from and row < d.end) return true;
        return p.tab == p.qs.len and row == d.end + 1; // "Send"
    }

    /// The wheel over it: the mark goes up (less than 0) or down, and stops at the ends.
    pub fn turn(p: *Panel, by: isize) void {
        if (p.board) |b| return b.turn(by);
        if (p.tab == p.qs.len) {
            p.last = @intCast(std.math.clamp(@as(isize, @intCast(@min(p.last, p.qs.len))) + by, 0, @as(isize, @intCast(p.qs.len))));
            return;
        }
        const last: isize = @intCast(count(p.qs[p.tab]) -| 1);
        p.cur[p.tab] = @intCast(std.math.clamp(@as(isize, @intCast(p.cur[p.tab])) + by, 0, last));
    }

    /// The rows, a '\n' after each, at most `width` columns and `high` rows.
    pub fn draw(p: *Panel, w: *std.Io.Writer, cols: usize, high: usize, color: bool) !Drawn {
        if (p.board) |b| return b.draw(w, cols, high, color);
        const width = @min(cols, @import("screen.zig").cap);
        var out: Drawn = .{};
        const ink: Ink = if (color) .{ .dim = theme.dim, .bold = theme.bold, .picked = theme.picked, .mark = theme.live, .off = theme.reset } else .{};
        var row: usize = 0;
        if (!p.alone()) {
            try p.tabs(w, width, color, &out);
            try w.writeAll("\n");
            row += 2;
        }
        if (p.tab == p.qs.len) {
            try p.lastPage(w, row, width, ink, &out);
            return out;
        }
        var cut: [600]u8 = undefined;
        const i = p.tab;
        const q = p.qs[i];
        const n = count(q);
        var lines: [6][]const u8 = undefined;
        for (lines[0..@min(6, wrap.tail(q.text, width - 3, &lines))]) |l| {
            try w.print("  {s}{f}{s}\n", .{ ink.bold, text.safe(l), ink.off });
            row += 1;
        }
        const whys: usize = if (high < 9 and q.also.len > 0) 0 else if (high < 12) 1 else 3; // rows
        var left = q.note;
        for (0..whys) |k| {
            left = std.mem.trimStart(u8, left, " ");
            if (left.len == 0) break;
            const l = if (k + 1 == whys) wrap.truncate(&cut, left, width - 3) else firstRow(left, width - 3);
            try w.print("  {s}{f}{s}\n", .{ ink.dim, text.safe(l), ink.off });
            left = left[@min(l.len, left.len)..];
            row += 1;
        }
        left = q.also;
        while (left.len > 0) : (row += 1) {
            const l = firstRow(left, width - 3);
            if (l.len == 0) break;
            try w.print("  {s}{f}{s}\n", .{ ink.dim, text.safe(l), ink.off });
            left = std.mem.trimStart(u8, left[l.len..], " ");
        }
        if (q.block.len > 0) {
            const spare = high -| (row + n + 4); // for it, once there is room around it
            const most = @max(1, if (p.all == null) @min(6, spare) else spare);
            const air = spare > 0;
            if (air) try w.writeAll("\n");
            const d = try block.draw(p.gpa, w, q.block, q.hot, .{ .width = width, .most = most, .from = p.all, .color = color });
            row += d.rows + @intFromBool(air);
            p.next_row = d.next;
        }
        if (high > row + n + 3) { // room before the answers
            try w.writeAll("\n");
            row += 1;
        }
        // as many as fit, the marked one among them; without their notes when it is tight
        const room = high -| (row + 2);
        const marks: usize = if (q.many) 4 else 0;
        const beside = p.column(q, width -| (6 + marks));
        var notes: usize = 0;
        var rows2: [2][]const u8 = undefined;
        if (beside == null) for (q.choices[0..@min(q.choices.len, max_choices)]) |c| {
            notes += @min(2, wrap.tail(c.note, width -| (6 + marks), &rows2));
        };
        const with_notes = beside == null and n + notes <= room;
        const show = @min(n, @max(1, room));
        const first = @min(p.cur[i] -| (show -| 1), n - show);
        out.first = first;
        for (first..first + show) |c| {
            out.at[c] = @intCast(row);
            const on = c == p.cur[i];
            const own = q.other.len > 0 and c + 1 == n;
            try w.print("{s}{s}{s} ", .{ ink.mark, if (on) theme.pick else " ", ink.off });
            try w.print("{s}{d}. ", .{ if (on) ink.picked else ink.dim, c + 1 });
            if (q.many) try w.writeAll(if (p.chose(i, c)) "[x] " else "[ ] ");
            try w.writeAll(ink.off);
            const lead: usize = 4 + digits(c + 1) + marks;
            const have = width -| (lead + 1);
            if (own) {
                const t = if (q.secret) hidden[0..@min(p.typed[i].items.len, hidden.len)] else p.typed[i].items;
                if (t.len > 0) { // its end shows
                    var from: usize = 0;
                    while (text.width(t[from..]) > have -| 1) from = text.next(t, from);
                    try w.print("{s}{f}{s}", .{ if (on) ink.picked else "", text.safe(t[from..]), ink.off });
                    if (on) out.cursor = .{ .row = row, .col = lead + text.width(t[from..]) };
                } else {
                    try w.print("{s}{s}{s}", .{ ink.dim, wrap.truncate(&cut, q.other, have), ink.off });
                    if (on) out.cursor = .{ .row = row, .col = lead };
                }
            } else {
                const x = q.choices[c];
                const label = wrap.truncate(&cut, x.label, have);
                const wide = text.width(label);
                try w.print("{s}{f}{s}", .{ if (on) ink.picked else "", text.safe(label), ink.off });
                if (beside) |col| if (x.note.len > 0) {
                    try w.splatByteAll(' ', col - wide);
                    try w.print(sep ++ "{s}{f}{s}", .{ ink.dim, text.safe(x.note), ink.off });
                };
                if (x.first and (beside != null or wide + sep.len + recommended.len <= have)) try w.print(sep ++ "{s}" ++ recommended ++ "{s}", .{ ink.dim, ink.off });
                if (with_notes) {
                    // two rows at most, the second cut
                    var from: usize = 0;
                    for (0..2) |k| {
                        const rest = std.mem.trimStart(u8, x.note[from..], " ");
                        if (rest.len == 0) break;
                        const l = if (k == 0) firstRow(rest, have) else wrap.truncate(&cut, rest, have);
                        try w.print("\n{s}", .{ink.dim});
                        try w.splatByteAll(' ', lead);
                        try w.print("{f}{s}", .{ text.safe(l), ink.off });
                        row += 1;
                        from = x.note.len - rest.len + l.len;
                    }
                }
            }
            try w.writeAll("\n");
            row += 1;
        }
        out.end = row;
        const hint = if (p.onOther()) "enter takes what you typed" ++ sep ++ "esc cancels" else if (q.many) "space marks" ++ sep ++ "→ goes on" ++ sep ++ "esc cancels" else if (!p.alone()) "enter takes it" ++ sep ++ "←→ switch" ++ sep ++ "esc cancels" else if (saysNo(q)) "enter takes it" ++ sep ++ "esc says no" else if (p.own) "enter takes it" ++ sep ++ "esc leaves" else "enter takes it" ++ sep ++ "esc cancels";
        try w.print("\n  {s}{s}{s}\n", .{ ink.dim, whole(hint, width - 3), ink.off });
        return out;
    }

    const recommended = "recommended";
    const Ink = struct { dim: []const u8 = "", bold: []const u8 = "", picked: []const u8 = "", mark: []const u8 = "", off: []const u8 = "" };

    /// How wide the choices are when all their notes stand beside them, in `have` columns; null: they do not fit.
    fn column(_: *const Panel, q: Question, have: usize) ?usize {
        var wide: usize = 0;
        const all = q.choices[0..@min(q.choices.len, max_choices)];
        for (all) |c| if (c.note.len > 0) {
            wide = @max(wide, text.width(c.label));
        };
        for (all) |c| {
            const mark = if (c.first) sep.len + recommended.len else 0;
            const n = if (c.note.len > 0) wide + sep.len + text.width(c.note) else text.width(c.label);
            if (n + mark > have) return null;
        }
        return wide;
    }

    /// As many of the keys as fit, each whole.
    fn whole(hint: []const u8, width: usize) []const u8 {
        var s = hint;
        while (text.width(s) > width) s = s[0 .. std.mem.lastIndexOf(u8, s, sep) orelse return ""];
        return s;
    }

    /// The last page: each question with its answer beside it, or under it where there is no room.
    fn lastPage(p: *const Panel, w: *std.Io.Writer, from: usize, width: usize, ink: Ink, out: *Drawn) !void {
        var row = from;
        var cut: [600]u8 = undefined;
        var b: [400]u8 = undefined;
        var wide: usize = 0;
        var said: usize = 0;
        for (p.qs, 0..) |q, i| {
            wide = @max(wide, text.width(q.text));
            said = @max(said, text.width(p.answer(&b, i)));
        }
        const beside = wide + sep.len + @min(said, 24) <= width - 3;
        const at = @min(p.last, p.qs.len);
        for (p.qs, 0..) |q, i| {
            out.at[i] = @intCast(row);
            const on = i == at;
            const t = wrap.truncate(&cut, q.text, width - 3);
            try w.print("{s}{s}{s} {s}{f}{s}", .{ ink.mark, if (on) theme.pick else " ", ink.off, if (on) "" else ink.dim, text.safe(t), ink.off });
            if (beside) try w.splatByteAll(' ', wide - text.width(t) + sep.len) else try w.writeAll("\n    ");
            const a = wrap.truncate(&cut, if (p.answered(i)) p.answer(&b, i) else "no answer", if (beside) width - 3 - wide - sep.len else width - 5);
            try w.print("{s}{f}{s}\n", .{ if (!p.answered(i)) ink.dim else if (on) ink.picked else "", text.safe(a), ink.off });
            row += if (beside) 1 else 2;
        }
        out.end = row;
        const on = at == p.qs.len;
        try w.print("\n{s}{s}{s} {s}Send{s}\n", .{ ink.mark, if (on) theme.pick else " ", ink.off, if (on) ink.picked else "", ink.off });
        const hint = if (on) "enter sends them" ++ sep ++ "↑ changes one" ++ sep ++ "esc cancels" else "enter changes it" ++ sep ++ "↓ to send" ++ sep ++ "esc cancels";
        try w.print("\n  {s}{s}{s}\n", .{ ink.dim, whole(hint, width - 3), ink.off });
    }

    /// As many words of `s` as fit in `width`.
    fn firstRow(s: []const u8, width: usize) []const u8 {
        if (text.width(s) <= width) return s;
        var i: usize = 0;
        var end: usize = 0;
        while (i < s.len and text.width(s[0..text.next(s, i)]) <= width) {
            i = text.next(s, i);
            if (i < s.len and s[i] == ' ') end = i;
        }
        return s[0..if (end > 0) end else i];
    }

    fn digits(n: usize) usize {
        return if (n < 10) 1 else 2;
    }

    fn tabs(p: *const Panel, w: *std.Io.Writer, width: usize, color: bool, out: *Drawn) !void {
        const bold = if (color) theme.bold else "";
        const off = if (color) theme.reset else "";
        var used = text.width(p.title) + 3;
        try w.print("  {s}{f}{s} ", .{ bold, text.safe(p.title), off });
        var x = text.width(p.title) + 3;
        // from the tab that lets the open one fit
        var from: usize = 0;
        while (from < p.tab) : (from += 1) {
            var need = used;
            for (from..p.tab + 1) |i| need += text.width(p.tabName(i)) + 5;
            if (need <= width) break;
        }
        for (from..p.qs.len + 1) |i| {
            const name = p.tabName(i);
            used += text.width(name) + 5;
            if (used > width) break;
            const wide = text.width(name) + @as(usize, if (i == p.tab and !color) 4 else 2);
            out.tabs[i] = .{ @intCast(x), @intCast(x + wide) };
            x += wide + 2;
            const done = i < p.qs.len and p.answered(i);
            if (i == p.tab) {
                try w.print("{s} {f} {s}", .{ if (color) theme.invert ++ theme.bold else "[", text.safe(name), if (color) off else "]" });
            } else try w.print(" {s}{f}{s} ", .{ "", text.safe(name), off });
            try w.writeAll(if (done) "✓ " else "  ");
        }
        try w.writeAll("\n");
    }

    fn tabName(p: *const Panel, i: usize) []const u8 {
        if (i == p.qs.len) return "Send";
        const h = p.qs[i].head;
        return if (h.len > 0 and h.len <= 24) h else ([_][]const u8{ "First", "Second", "Third", "Fourth" })[i];
    }

    /// The answer to question `i` in words.
    pub fn answer(p: *const Panel, buf: []u8, i: usize) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        const q = p.qs[i];
        for (q.choices[0..@min(q.choices.len, max_choices)], 0..) |c, j| if (p.chose(i, j)) {
            w.print("{s}{s}", .{ if (w.end > 0) ", " else "", c.label }) catch break;
        };
        const t = p.words(i);
        if (t.len > 0) w.print("{s}{s}", .{ if (w.end > 0) ", " else "", t }) catch {};
        return if (w.end > 0) text.completePrefix(w.buffered()) else "(no answer)";
    }
};

fn press(p: *Panel, s: []const u8) !void {
    var ps: keys.Parser = .{};
    for (s) |b| if (ps.feed(b)) |k| try p.key(k);
}

const two = [_]Question{
    .{ .head = "Start mode", .text = "Which mode should it start in?", .choices = &.{ .{ .label = "Auto", .note = "It just works." }, .{ .label = "Ask first" } } },
    .{ .head = "Extras", .text = "Which of these?", .many = true, .choices = &.{ .{ .label = "Tests" }, .{ .label = "Docs" }, .{ .label = "Types" } } },
};

test "a panel: one question is answered by its choice, its number, its letter or by typing" {
    const a = std.testing.allocator;
    const q = [_]Question{.{ .text = "Allow this?", .other = "No, do this instead", .choices = &.{ .{ .label = "Yes", .letter = 'y' }, .{ .label = "Always" }, .{ .label = "No", .letter = 'n' } } }};
    for ([_]struct { []const u8, []const u8 }{ .{ "\r", "Yes" }, .{ "\x1b[B\r", "Always" }, .{ "3", "No" }, .{ "n", "No" }, .{ "Y", "Yes" }, .{ "\x1b[Ause make\x7f\x7fx\r", "use max" }, .{ "4then go\r", "then go" } }) |x| {
        var p: Panel = .init(a, "Ask", &q);
        defer p.deinit();
        try press(&p, x[0]);
        var b: [64]u8 = undefined;
        try std.testing.expect(p.state == .done);
        try std.testing.expectEqualStrings(x[1], p.answer(&b, 0));
    }
    var p: Panel = .init(a, "Ask", &q);
    defer p.deinit();
    try press(&p, "4\rz"); // nothing typed: no answer yet
    try std.testing.expect(p.state == .open);
    try p.key(.escape);
    try std.testing.expect(p.state == .closed);
}

test "a panel: a click marks, a click on the marked one takes, tabs open, and the wheel stops at the ends" {
    const a = std.testing.allocator;
    var p: Panel = .init(a, "Ask", &two);
    defer p.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var d = try p.draw(&out.writer, 70, 30, false);
    // tabs, "", the question, "", Auto with its note, Ask first, Something else, "", the keys
    for ([_]struct { usize, usize, bool }{ .{ 5, 1, false }, .{ 4, 0, false }, .{ 4, 0, true }, .{ 6, 2, false }, .{ 7, 2, false }, .{ 2, 2, false } }) |x| {
        try std.testing.expectEqual(x[2], p.click(&d, x[0], 5));
        try std.testing.expectEqual(x[1], p.cur[0]);
    }
    var row = std.mem.splitScalar(u8, out.written(), '\n');
    const names = row.first(); // "  Ask [ Start mode ]   Extras    Send   "
    for ([_][]const u8{ "Start", "Extras", "Send" }, 0..) |n, i| {
        try std.testing.expect(!p.click(&d, 0, std.mem.indexOf(u8, names, n).? + 1));
        try std.testing.expectEqual(i, p.tab);
    }
    out.clearRetainingCapacity();
    d = try p.draw(&out.writer, 70, 30, false); // the answers: a click on one goes back to it, one on the last row sends
    for (d.end..d.end + 8) |y| { // only what the pointer is a hand over sends them, not the keys under it
        errdefer std.debug.print("row {d}, end {d}\n", .{ y, d.end });
        try std.testing.expectEqual(p.takes(&d, y, 5), p.click(&d, y, 5));
    }
    try std.testing.expect(p.click(&d, 5, 5) and !p.click(&d, 3, 5) and p.tab == 1);
    for ([_]isize{ -1, 1, 1, 1, 1, 1 }) |by| p.turn(by);
    try std.testing.expect(p.cur[1] == 3 and p.state == .open);
}

test "a panel: a paste is an answer in words, never a choice" {
    const a = std.testing.allocator;
    const q = [_]Question{.{ .text = "Run this?", .other = "No, do this instead", .choices = &.{ .{ .label = "Yes", .letter = 'y' }, .{ .label = "No", .letter = 'n' } } }};
    var p: Panel = .init(a, "", &q);
    defer p.deinit();
    try press(&p, "\x1b[200~yes, but\r1 test\x03 first\r\x1b[201~");
    try std.testing.expect(p.state == .open and !p.pasting);
    try press(&p, "\r");
    try std.testing.expectEqualStrings("yes, but 1 test first", p.words(0));
    const only = [_]Question{.{ .text = "Which?", .other = "", .choices = q[0].choices }}; // nowhere to type
    var o: Panel = .init(a, "", &only);
    defer o.deinit();
    try press(&o, "\x1b[200~y\r\x1b[201~");
    try std.testing.expect(o.state == .open);
}

test "a panel: several questions go tab by tab, some with several answers, and end at Send" {
    const a = std.testing.allocator;
    var p: Panel = .init(a, "Ask", &two);
    defer p.deinit();
    try press(&p, "\r"); // Auto, and on
    try std.testing.expectEqual(@as(usize, 1), p.tab);
    try press(&p, "1 \x1b[B\r3"); // Tests on and off, Docs, Types
    try std.testing.expect(!p.chose(1, 0) and p.chose(1, 1) and p.chose(1, 2));
    try press(&p, "\x1b[C");
    try std.testing.expect(p.tab == 2 and p.state == .open);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    _ = try p.draw(&out.writer, 60, 30, false);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Docs, Types") != null);
    try press(&p, "\x1b[D");
    try std.testing.expectEqual(@as(usize, 1), p.tab);
    try press(&p, "\x1b[C\r");
    try std.testing.expect(p.state == .done);
}

test "a panel: what it draws, and that it keeps to the window" {
    const a = std.testing.allocator;
    var p: Panel = .init(a, "Ask", &two);
    defer p.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    _ = try p.draw(&out.writer, 70, 30, false);
    try std.testing.expectEqualStrings(
        \\  Ask [ Start mode ]   Extras    Send   
        \\
        \\  Which mode should it start in?
        \\
        \\› 1. Auto   It just works.
        \\  2. Ask first
        \\  3. Something else
        \\
        \\  enter takes it   ←→ switch   esc cancels
        \\
    , out.written());
    const long = [_]Question{.{ .text = "Which?", .choices = &.{.{ .label = "Auto", .note = "Edits and commands just run, and what cannot come back asks." }}, .other = "" }};
    var lp: Panel = .init(a, "", &long);
    defer lp.deinit();
    out.clearRetainingCapacity();
    _ = try lp.draw(&out.writer, 44, 30, false);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\n     Edits and commands just run, and what\n     cannot come back asks.\n") != null);
    try press(&p, "\x1b[Ahello wörld");
    for ([_]usize{ 70, 30, 20 }) |w| for ([_]usize{ 30, 8, 5 }) |h| {
        out.clearRetainingCapacity();
        const d = try p.draw(&out.writer, w, h, false);
        var it = std.mem.splitScalar(u8, out.written(), '\n');
        while (it.next()) |l| try std.testing.expect(text.width(l) <= w);
        try std.testing.expect(d.cursor.?.col < w and std.mem.indexOf(u8, out.written(), "wörld") != null);
        var row = std.mem.splitScalar(u8, out.written(), '\n');
        for (0..d.cursor.?.row) |_| _ = row.next();
        try std.testing.expect(std.mem.endsWith(u8, row.next().?, "wörld"));
    };
}

test "a panel: there is room between the question and its answers, where the window has it" {
    const a = std.testing.allocator;
    const q = [_]Question{.{ .text = "Run this?", .note = "It deletes files.", .other = "No, do this instead", .choices = &.{ .{ .label = "Yes", .letter = 'y' }, .{ .label = "No", .letter = 'n' } } }};
    var p: Panel = .init(a, "", &q);
    defer p.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    _ = try p.draw(&out.writer, 60, 20, false);
    try std.testing.expect(std.mem.startsWith(u8, out.written(), "  Run this?\n  It deletes files.\n\n› 1. Yes\n  2. No\n  3. No, do this instead\n\n"));
    out.clearRetainingCapacity();
    _ = try p.draw(&out.writer, 60, 7, false);
    try std.testing.expect(std.mem.startsWith(u8, out.written(), "  Run this?\n  It deletes files.\n› 1. Yes\n"));
    try press(&p, "\x1b[Ause b\r");
    var b: [32]u8 = undefined;
    try std.testing.expect(p.state == .done);
    try std.testing.expectEqualStrings("use b", p.answer(&b, 0));
}

test "a panel: a key that is typed does not show, and can be read once it is taken" {
    const a = std.testing.allocator;
    const q = [_]Question{.{ .text = "The key", .choices = &.{}, .other = "Paste it here", .secret = true }};
    var p: Panel = .init(a, "", &q);
    defer p.deinit();
    try press(&p, "sk-abc\x1b[200~123\x1b[201~");
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const d = try p.draw(&out.writer, 40, 20, false);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "*********") != null and std.mem.indexOf(u8, out.written(), "sk-") == null and std.mem.indexOf(u8, out.written(), "123") == null);
    try std.testing.expect(d.cursor != null);
    try press(&p, "\r");
    try std.testing.expectEqualStrings("sk-abc123", p.words(0));
}

const three = [_]Question{
    .{ .head = "Git", .text = "Keep your name in ~/.gitconfig?", .note = "The one in utils has none.", .choices = &.{ .{ .label = "Keep it, add the rest", .note = "your name, and the aliases from utils", .first = true }, .{ .label = "Take the one from utils", .note = "git no longer knows who you are" } } },
    .{ .head = "Zshrc", .text = "Keep your two lines in ~/.zshrc?", .choices = &.{ .{ .label = "Keep them" }, .{ .label = "Drop them" } } },
    .{ .head = "Shell", .text = "Switch to zsh?", .choices = &.{ .{ .label = "Switch" }, .{ .label = "Stay" } } },
};

fn shows(p: *Panel, width: usize, high: usize, want: []const u8) !Panel.Drawn {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const d = try p.draw(&out.writer, width, high, false);
    try std.testing.expectEqualStrings(want, out.written());
    return d;
}

test "a panel: the notes stand beside the answers where there is room, else under them, and the one to take is named at the end" {
    const a = std.testing.allocator;
    var p: Panel = .init(a, "Ask", three[0..1]);
    defer p.deinit();
    _ = try shows(&p, 100, 30,
        \\  Keep your name in ~/.gitconfig?
        \\  The one in utils has none.
        \\
        \\› 1. Keep it, add the rest     your name, and the aliases from utils   recommended
        \\  2. Take the one from utils   git no longer knows who you are
        \\  3. Something else
        \\
        \\  enter takes it   esc cancels
        \\
    );
    const d = try shows(&p, 60, 30,
        \\  Keep your name in ~/.gitconfig?
        \\  The one in utils has none.
        \\
        \\› 1. Keep it, add the rest   recommended
        \\     your name, and the aliases from utils
        \\  2. Take the one from utils
        \\     git no longer knows who you are
        \\  3. Something else
        \\
        \\  enter takes it   esc cancels
        \\
    );
    try std.testing.expect(!p.click(&d, 6, 9) and p.cur[0] == 1); // a note belongs to its answer
}

test "a panel: the last page has a row for each question, Up and Enter change one, and then it is there again" {
    const a = std.testing.allocator;
    var p: Panel = .init(a, "Ask", &three);
    defer p.deinit();
    try press(&p, "\r\x1b[C2"); // the second one stays open
    const d = try shows(&p, 80, 30,
        \\  Ask  Git ✓  Zshrc    Shell ✓ [ Send ]  
        \\
        \\  Keep your name in ~/.gitconfig?    Keep it, add the rest
        \\  Keep your two lines in ~/.zshrc?   no answer
        \\  Switch to zsh?                     Stay
        \\
        \\› Send
        \\
        \\  enter sends them   ↑ changes one   esc cancels
        \\
    );
    try press(&p, "\x1b[A\x1b[A");
    _ = try shows(&p, 40, 30,
        \\  Ask  Zshrc    Shell ✓ [ Send ]  
        \\
        \\  Keep your name in ~/.gitconfig?
        \\    Keep it, add the rest
        \\› Keep your two lines in ~/.zshrc?
        \\    no answer
        \\  Switch to zsh?
        \\    Stay
        \\
        \\  Send
        \\
        \\  enter changes it   ↓ to send
        \\
    );
    try press(&p, "\r");
    try std.testing.expect(p.tab == 1 and p.state == .open);
    try press(&p, "1"); // and back, not on to the third
    try std.testing.expect(p.tab == 3 and p.state == .open and p.answered(1));
    try std.testing.expect(!p.click(&d, 4, 5) and p.tab == 2);
    try press(&p, "1");
    try std.testing.expect(p.tab == 3);
    p.turn(-1);
    p.turn(5);
    try press(&p, "\r");
    var b: [64]u8 = undefined;
    try std.testing.expect(p.state == .done);
    try std.testing.expectEqualStrings("Switch", p.answer(&b, 2));
}

test "a panel: a command stands over its answers, Ctrl+O has all of a long one, and no key of that answers" {
    const a = std.testing.allocator;
    const cmd = "a\nb\nc\nd\ne\nf\ng\nsudo h\ni";
    const q = [_]Question{.{ .text = "Run this with sudo?", .note = "It asks for more rights.", .block = cmd, .hot = &.{.{ 14, 18 }}, .other = "Say what to do instead", .choices = &.{ .{ .label = "Run it", .letter = 'y' }, .{ .label = "Do not run it", .letter = 'n' } } }};
    var p: Panel = .init(a, "", &q);
    defer p.deinit();
    const d = try shows(&p, 60, 30,
        \\  Run this with sudo?
        \\  It asks for more rights.
        \\
        \\    a
        \\    b
        \\    c
        \\    … 4 more lines
        \\    sudo h
        \\    … 1 more line   ctrl+o shows all of it
        \\
        \\› 1. Run it
        \\  2. Do not run it
        \\  3. Say what to do instead
        \\
        \\  enter takes it   esc says no
        \\
    );
    try std.testing.expect(d.at[0] == 10 and !p.click(&d, 7, 5) and p.cur[0] == 0);
    for ([_][]const u8{ "sudo h\n    i\n    ctrl+o folds it", "ctrl+o shows all of it" }) |want| {
        try press(&p, "\x0f");
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        _ = try p.draw(&out.writer, 60, 30, false);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), want) != null and p.state == .open);
    }
    // in a low window something of the command is still there, and the answers too
    for ([_]usize{ 12, 9, 7 }) |high| for ([_]bool{ false, true }) |all| {
        p.all = if (all) 0 else null;
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        const x = try p.draw(&out.writer, 60, high, false);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), if (all) "    a\n" else "    sudo h") != null and std.mem.indexOf(u8, out.written(), "1. Run it") != null);
        try std.testing.expect(x.at[0] < x.end);
        var it = std.mem.splitScalar(u8, out.written(), '\n');
        for (0..x.at[0]) |_| _ = it.next();
        try std.testing.expect(std.mem.indexOf(u8, it.next().?, "1. Run it") != null);
    };
}
