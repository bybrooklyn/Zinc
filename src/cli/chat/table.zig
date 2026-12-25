//! A Markdown table in the terminal: one line under its head, no empty rows but around those that wrap,
//! numbers to the right, each column as wide as the fewest rows ask for. When the columns would get
//! narrower than their words it is a list: the first column, and under it "name  value".
const std = @import("std");
const text = @import("text.zig");
const theme = @import("theme.zig");
const Renderer = @import("render.zig").Renderer;
const Allocator = std.mem.Allocator;

const most_cols = 64;
const gap = 3;

const Cell = struct {
    src: []const u8 = "",
    words: []const usize = &.{}, // the columns of each of its words
    wide: usize = 0,
};

pub fn draw(a: Allocator, src: []const u8, room: usize, th: *const theme.Theme) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var from: usize = 0; // where this table begins; a second line under a head begins another one
    var row: usize = 0; // where the row before begins
    var i: usize = 0;
    var n: usize = 0;
    while (i < src.len) {
        const e = std.mem.indexOfScalarPos(u8, src, i, '\n') orelse src.len;
        const l = std.mem.trim(u8, src[i..e], " \t\r");
        if (l.len > 0) {
            var cells: [most_cols][]const u8 = undefined;
            if (n > 1 and isRule(cells[0..split(l, &cells)])) {
                try out.appendSlice(a, try one(a, src[from..row], room, th));
                try out.append(a, "");
                from = row;
                n = 1;
            }
            row = i;
            n += 1;
        }
        i = e + 1;
    }
    try out.appendSlice(a, try one(a, src[from..], room, th));
    return out.items;
}

fn one(a: Allocator, src: []const u8, room: usize, th: *const theme.Theme) ![]const []const u8 {
    var rows: std.ArrayList([]Cell) = .empty;
    var cols: usize = 0;
    var right: [most_cols]bool = @splat(false);
    var fixed: [most_cols]bool = @splat(false); // the source says to which side
    var head = false;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, src, "\n"), '\n');
    while (lines.next()) |l| {
        var cells: [most_cols][]const u8 = undefined;
        const n = split(std.mem.trim(u8, l, " \t\r"), &cells);
        if (n == 0) continue;
        if (isRule(cells[0..n])) {
            if (rows.items.len == 1) for (cells[0..n], 0..) |c, i| {
                right[i] = c.len > 1 and c[c.len - 1] == ':' and c[0] != ':';
                fixed[i] = right[i] or (c.len > 0 and c[0] == ':');
            };
            head = head or rows.items.len == 1;
            continue;
        }
        const row = try a.alloc(Cell, n);
        for (row, cells[0..n]) |*c, s| c.* = try measured(a, try broken(a, s), th);
        cols = @max(cols, n);
        try rows.append(a, row);
    }
    if (rows.items.len == 0) return &.{};
    if (rows.items.len > 1 and !head) head = for (rows.items[0]) |c| { // the line under the head was left out
        if (number(c.src) == .yes) break false;
    } else true;
    for (rows.items) |*r| if (r.len < cols) {
        const full = try a.alloc(Cell, cols);
        @memcpy(full[0..r.len], r.*);
        @memset(full[r.len..], .{});
        r.* = full;
    };
    for (0..cols) |i| if (!fixed[i]) {
        var some = false;
        right[i] = for (rows.items[@intFromBool(head)..]) |r| {
            const k = number(r[i].src);
            if (k == .no) break false;
            some = some or k == .yes;
        } else some;
    };
    const w = try widths(a, rows.items, cols, room, head) orelse return list(a, rows.items, cols, room, head, th);
    var out: std.ArrayList([]const u8) = .empty;
    var tall = false; // the row before took several
    for (rows.items, 0..) |r, k| {
        const drawn = try a.alloc([]const []const u8, cols);
        var high: usize = 1;
        for (drawn, r, w) |*d, c, cw| {
            d.* = try cellLines(a, c.src, cw, th, head and k == 0);
            high = @max(high, d.len);
        }
        if (k > @as(usize, @intFromBool(head)) and (tall or high > 1)) try out.append(a, "");
        tall = high > 1;
        for (0..high) |y| {
            var o: std.ArrayList(u8) = .empty;
            var owed: usize = 0; // spaces, once something stands after them
            for (drawn, w, right[0..cols]) |d, cw, rt| {
                const l = if (y < d.len) d[y] else "";
                const n = Renderer.shown(l);
                const pad = cw -| n;
                if (n > 0) {
                    try o.appendNTimes(a, ' ', owed + if (rt) pad else 0);
                    try o.appendSlice(a, l);
                    owed = if (rt) 0 else pad;
                } else owed += cw;
                owed += gap;
            }
            try out.append(a, o.items);
        }
        if (head and k == 0) {
            var o: std.ArrayList(u8) = .empty;
            try o.appendSlice(a, th.rule.seq());
            for (0..gap * (cols - 1) + sum(w)) |_| try o.appendSlice(a, "─");
            try o.appendSlice(a, theme.reset);
            try out.append(a, o.items);
            tall = false;
        }
    }
    return out.items;
}

/// "<br>" is a new line.
fn broken(a: Allocator, s: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '<') == null) return s;
    var o: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const e = if (std.ascii.startsWithIgnoreCase(s[i..], "<br")) std.mem.indexOfScalarPos(u8, s, i, '>') else null;
        if (e != null and std.mem.trim(u8, s[i + 3 .. e.?], " /").len == 0) {
            try o.append(a, '\n');
            i = e.? + 1;
        } else {
            try o.append(a, s[i]);
            i += 1;
        }
    }
    return o.items;
}

fn cellLines(a: Allocator, s: []const u8, w: usize, th: *const theme.Theme, head: bool) ![]const []const u8 {
    return Renderer.lines(a, s, w, .{ .out = undefined, .cell = true, .th = th, .base = if (head) theme.bold else "" });
}

fn measured(a: Allocator, s: []const u8, th: *const theme.Theme) !Cell {
    var c: Cell = .{ .src = s };
    var words: std.ArrayList(usize) = .empty;
    for (try cellLines(a, s, 1 << 16, th, false)) |l| {
        var it = std.mem.tokenizeScalar(u8, l, ' ');
        while (it.next()) |x| {
            const n = Renderer.shown(x);
            if (n > 0) try words.append(a, n);
        }
        c.wide = @max(c.wide, Renderer.shown(l));
    }
    c.words = words.items;
    return c;
}

/// In how many rows it stands at `w` columns.
fn rowsAt(c: *const Cell, w: usize) usize {
    if (c.wide <= w) return 1;
    var n: usize = 1;
    var at: usize = 0;
    for (c.words) |x| {
        if (at > 0 and at + 1 + x <= w) {
            at += 1 + x;
            continue;
        }
        if (at > 0) n += 1;
        n += (x - 1) / w;
        at = if (x > w) (x - 1) % w + 1 else x;
    }
    return n;
}

/// The narrowest columns that give the fewest rows. Null: not even the words fit side by side.
fn widths(a: Allocator, rows: []const []Cell, cols: usize, room: usize, head: bool) !?[]usize {
    const w = try a.alloc(usize, cols);
    const least = try a.alloc(usize, cols);
    @memset(w, 1);
    @memset(least, 1);
    for (rows) |r| for (r, w, least) |c, *x, *m| {
        x.* = @max(x.*, c.wide);
        for (c.words) |n| m.* = @max(m.*, @min(n, 28)); // (a path or an address may be cut)
    };
    const have = room -| gap * (cols - 1);
    if (sum(w) > have) {
        if (sum(least) > have) return null;
        @memcpy(w, if (rows.len * cols > 1500) try shared(a, w, least, have) else least);
        while (rows.len * cols <= 1500) { // the step that spares the most rows for its columns
            const now = cost(rows, w, head);
            var best: ?struct { col: usize, by: usize, gain: f64 } = null;
            for (0..cols) |i| {
                const was = w[i];
                defer w[i] = was;
                const free = have - sum(w);
                var by: usize = 1;
                while (by <= free) : (by += @max(1, by / 8)) {
                    w[i] = was + by;
                    const c = cost(rows, w, head);
                    if (c >= now) continue;
                    const gain = @as(f64, @floatFromInt(now - c)) / @as(f64, @floatFromInt(by));
                    if (best == null or gain > best.?.gain) best = .{ .col = i, .by = by, .gain = gain };
                    if (by > 60) break;
                }
            }
            const b = best orelse break;
            w[b.col] += b.by;
        }
    }
    // no wider than the rows need: a single long cell leaves no hole beside all the others
    const rows_ = height(rows, w, head);
    if (rows.len * cols <= 1500) for (0..cols) |i| while (w[i] > least[i]) {
        w[i] -= 1;
        if (height(rows, w, head) == rows_) continue;
        w[i] += 1;
        break;
    };
    return w;
}

/// For a long table, where trying takes too long: what is left goes to those that want more.
fn shared(a: Allocator, w: []const usize, least: []const usize, have: usize) ![]usize {
    const o = try a.dupe(usize, least);
    const wants = sum(w) - sum(least);
    const free = have - sum(least);
    for (o, w, least) |*x, y, m| x.* += (y - m) * free / @max(wants, 1);
    return o;
}

fn sum(w: []const usize) usize {
    var n: usize = 0;
    for (w) |x| n += x;
    return n;
}

fn height(rows: []const []Cell, w: []const usize, head: bool) usize {
    var n: usize = 0;
    for (rows, 0..) |r, k| {
        var most: usize = 1;
        for (r, w) |*c, x| most = @max(most, rowsAt(c, x));
        n += if (head and k == 0) most * 2 else most;
    }
    return n;
}

/// The rows, and for less the cells that wrap: two in one row have to get wider together.
fn cost(rows: []const []Cell, w: []const usize, head: bool) usize {
    var n: usize = 0;
    for (rows) |r| for (r, w) |*c, x| {
        n += rowsAt(c, x);
    };
    return height(rows, w, head) * 8 + n;
}

fn list(a: Allocator, rows: []const []Cell, cols: usize, room: usize, head_: bool, th: *const theme.Theme) ![]const []const u8 {
    const head = head_ and rows.len > 1 and cols > 1;
    var out: std.ArrayList([]const u8) = .empty;
    var names: usize = 0;
    // a first column that only counts stands before the second one
    const counts = cols > 2 and for (rows[@intFromBool(head)..]) |r| {
        if (r[0].wide > 3 or r[1].src.len == 0) break false;
    } else true;
    const first: usize = if (counts) 2 else 1;
    const title = try a.alloc(Cell, cols); // of the columns, each in one row
    for (title, rows[0]) |*t, c| {
        const s = try a.dupe(u8, if (head) c.src else "");
        std.mem.replaceScalar(u8, s, '\n', ' ');
        t.* = try measured(a, s, th);
    }
    for (title[first..]) |c| names = @max(names, c.wide);
    const beside = names > 0 and names * 3 <= room; // else each name stands before its words
    for (rows[@intFromBool(head)..], 0..) |r, k| {
        if (k > 0) try out.append(a, "");
        const top = if (counts and r[0].src.len > 0) try std.fmt.allocPrint(a, "{s} {s}", .{ r[0].src, r[1].src }) else r[first - 1].src;
        for (try cellLines(a, top, room, th, true)) |l| try out.append(a, l);
        for (first..cols) |i| {
            if (r[i].src.len == 0) continue;
            const name = title[i];
            const in = 2 + if (beside) names + 2 else 0;
            const s = if (beside or name.src.len == 0) r[i].src else try std.fmt.allocPrint(a, "{s}: {s}", .{ name.src, r[i].src });
            for (try cellLines(a, s, @max(room -| in, 1), th, false), 0..) |l, y| {
                var o: std.ArrayList(u8) = .empty;
                try o.appendSlice(a, "  ");
                if (beside) {
                    if (y == 0) for (try cellLines(a, name.src, 1 << 16, th, false)) |x| try o.print(a, "{s}{s}{s}", .{ theme.dim, try plain(a, x), theme.reset });
                    try o.appendNTimes(a, ' ', names + 2 - if (y == 0) name.wide else 0);
                }
                try o.appendSlice(a, l);
                try out.append(a, o.items);
            }
        }
    }
    return out.items;
}

/// Without its colours.
fn plain(a: Allocator, s: []const u8) ![]const u8 {
    const b = try a.alloc(u8, s.len);
    return @import("live.zig").strip(b, s);
}

/// "42", "$5.00", "1.4 GB", "~12%"; `none`: "-", "n/a" or nothing, which stands with either.
fn number(s_: []const u8) enum { yes, no, none } {
    const s = std.mem.trim(u8, s_, " *_`~<>+-$≈≤≥±€£");
    if (s.len == 0 or std.mem.eql(u8, s, "n/a") or std.mem.eql(u8, s, "\u{2013}") or std.mem.eql(u8, s, "\u{2014}")) return .none;
    if (!std.ascii.isDigit(s[0])) return .no;
    const e = std.mem.indexOfNone(u8, s, "0123456789.,_") orelse s.len;
    if (std.mem.count(u8, s[0..e], ".") > 1) return .no; // (a version)
    if (e == s.len) return .yes;
    const unit = std.mem.trimStart(u8, s[e..], " ");
    return if (unit.len <= 5 and std.mem.indexOfAny(u8, unit, " 0123456789:-") == null) .yes else .no;
}

/// The cells of "| a | b |"; "\|" and a bar in backticks are text. What is more than there are
/// columns for stands in the last one.
fn split(l: []const u8, row: *[most_cols][]const u8) usize {
    var n: usize = 0;
    var from: usize = @intFromBool(l.len > 0 and l[0] == '|');
    var i: usize = from;
    var tick = false;
    while (i <= l.len) : (i += 1) {
        if (i < l.len and l[i] == '`') tick = !tick;
        if (i < l.len and (l[i] != '|' or (tick and std.mem.indexOfScalarPos(u8, l, i, '`') != null) or (i > 0 and l[i - 1] == '\\'))) continue;
        const c = std.mem.trim(u8, l[@min(from, i)..i], " \t");
        if (i == l.len and c.len == 0) break;
        if (n < row.len) {
            row[n] = c;
            n += 1;
        } else row[n - 1] = l[@intFromPtr(row[n - 1].ptr) - @intFromPtr(l.ptr) .. i];
        from = i + 1;
    }
    return n;
}

fn isRule(cells: []const []const u8) bool {
    var some = false;
    for (cells) |c| {
        var i: usize = 0;
        while (i < c.len) {
            if (c[i] == '-' or c[i] == ':' or c[i] == '=' or c[i] == ' ') i += 1 else if (std.mem.startsWith(u8, c[i..], "\u{2014}") or std.mem.startsWith(u8, c[i..], "\u{2013}")) i += 3 else return false;
        }
        some = some or c.len > 1;
    }
    return some;
}

test {
    _ = @import("table_test.zig");
}
