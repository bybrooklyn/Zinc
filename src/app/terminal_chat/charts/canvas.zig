//! A picture of characters: lines that join where they meet, and words, each cell with its look. What is
//! put outside of it is left out, so no picture can write past its edge.
const std = @import("std");
const text = @import("../screen/text.zig");
const theme = @import("../screen/theme.zig");
const Allocator = std.mem.Allocator;

pub const Look = enum { none, line, words, strong, quiet, mark, sand };

pub const up: u8 = 1;
pub const down: u8 = 2;
pub const left: u8 = 4;
pub const right: u8 = 8;

const Cell = struct {
    s: []const u8 = "", // a character; "": a line or nothing
    arms: u8 = 0, // of lines: to which sides they go
    round: bool = false,
    dots: bool = false,
    thick: bool = false,
    wide: bool = false, // the second half of the character before
    look: Look = .none,
};

/// By the arms: up 1, down 2, left 4, right 8.
const plain = [16][]const u8{ " ", "│", "│", "│", "─", "┘", "┐", "┤", "─", "└", "┌", "├", "─", "┴", "┬", "┼" };

pub const Canvas = struct {
    a: Allocator,
    w: usize,
    h: usize,
    cells: []Cell,

    pub const most = 400_000; // cells

    pub fn init(a: Allocator, w: usize, h: usize) !Canvas {
        if (w == 0 or h == 0 or w > 2000 or h > 5000 or w * h > most) return error.TooLarge;
        const cells = try a.alloc(Cell, w * h);
        @memset(cells, .{});
        return .{ .a = a, .w = w, .h = h, .cells = cells };
    }

    pub fn at_(c: *Canvas, x: usize, y: usize) ?*Cell {
        return if (x < c.w and y < c.h) &c.cells[y * c.w + x] else null;
    }

    /// Whether nothing stands in these cells.
    pub fn free(c: *Canvas, x: usize, y: usize, w: usize, h: usize) bool {
        for (y..y + h) |yy| for (x..x + w) |xx| {
            const p = c.at_(xx, yy) orelse return false;
            if (p.arms != 0 or p.s.len > 0 or p.wide) return false;
        };
        return true;
    }

    pub const Kind = struct { round: bool = false, dots: bool = false, thick: bool = false, look: Look = .line };

    /// Arms more in a cell. A word there stays.
    pub fn arm(c: *Canvas, x: usize, y: usize, arms: u8, k: Kind) void {
        const p = c.at_(x, y) orelse return;
        if (p.s.len > 0 or p.wide) return;
        const fresh = p.arms == 0;
        p.arms |= arms;
        p.round = k.round and (fresh or p.round);
        p.dots = k.dots and (fresh or p.dots);
        p.thick = k.thick and (fresh or p.thick);
        p.look = k.look;
    }

    /// From one column to the other, both among them.
    pub fn across(c: *Canvas, y: usize, x1: usize, x2: usize, k: Kind) void {
        const a, const b = .{ @min(x1, x2), @max(x1, x2) };
        if (a == b) return;
        for (a..b + 1) |x| c.arm(x, y, (if (x > a) left else 0) | (if (x < b) right else 0), k);
    }

    pub fn along(c: *Canvas, x: usize, y1: usize, y2: usize, k: Kind) void {
        const a, const b = .{ @min(y1, y2), @max(y1, y2) };
        if (a == b) return;
        for (a..b + 1) |y| c.arm(x, y, (if (y > a) up else 0) | (if (y < b) down else 0), k);
    }

    /// A row of words over whatever stands there.
    pub fn put(c: *Canvas, x_: usize, y: usize, s: []const u8, look: Look) void {
        var x = x_;
        var i: usize = 0;
        while (i < s.len) {
            const j = text.next(s, i);
            const w = text.seqWidth(s[i..j]);
            defer i = j;
            if (w == 0) continue;
            if (x + w > c.w) return;
            const p = c.at_(x, y) orelse return;
            if (p.wide and x > 0) c.at_(x - 1, y).?.* = .{};
            p.* = .{ .s = s[i..j], .look = look };
            for (1..w) |k| c.at_(x + k, y).?.* = .{ .wide = true };
            x += w;
        }
    }

    pub fn box(c: *Canvas, x: usize, y: usize, w: usize, h: usize, round: bool) void {
        if (w < 2 or h < 2) return;
        for (y..y + h) |yy| for (x..x + w) |xx| if (c.at_(xx, yy)) |p| {
            p.* = .{};
        };
        const k: Kind = .{ .round = round };
        c.across(y, x, x + w - 1, k);
        c.across(y + h - 1, x, x + w - 1, k);
        c.along(x, y, y + h - 1, k);
        c.along(x + w - 1, y, y + h - 1, k);
    }

    fn glyph(p: *const Cell) []const u8 {
        if (p.s.len > 0) return p.s;
        if (p.thick) switch (p.arms) {
            1, 2, 3 => return "┃",
            4, 8, 12 => return "━",
            else => {},
        };
        if (p.dots) switch (p.arms) {
            1, 2, 3 => return "┆",
            4, 8, 12 => return "┄",
            else => {},
        };
        if (p.round) switch (p.arms) {
            5 => return "╯",
            6 => return "╮",
            9 => return "╰",
            10 => return "╭",
            else => {},
        };
        return plain[p.arms & 15];
    }

    /// Without the empty columns at both sides.
    pub fn trim(c: *Canvas) void {
        var from = c.w;
        var to: usize = 0;
        for (c.cells, 0..) |*p, i| if (p.s.len > 0 or p.arms != 0 or p.wide) {
            from = @min(from, i % c.w);
            to = @max(to, i % c.w + 1);
        };
        if (from >= to) return;
        const w = to - from;
        for (0..c.h) |y| std.mem.copyForwards(Cell, c.cells[y * w ..][0..w], c.cells[y * c.w + from ..][0..w]);
        c.w = w;
    }

    /// The rows as they are written, without the spaces at their ends and the empty rows at the end.
    pub fn rows(c: *const Canvas, th: *const theme.Theme) ![]const []const u8 {
        const all = try c.a.alloc([]const u8, c.h);
        var n: usize = 0;
        for (all, 0..) |*o, y| {
            const row = c.cells[y * c.w ..][0..c.w];
            var end = c.w;
            while (end > 0 and row[end - 1].s.len == 0 and row[end - 1].arms == 0 and !row[end - 1].wide) end -= 1;
            var out: std.ArrayList(u8) = .empty;
            var was: Look = .none;
            for (row[0..end]) |*p| {
                if (p.wide) continue;
                const g = glyph(p);
                const look: Look = if (g.len == 1 and g[0] == ' ') was else p.look;
                if (look != was) {
                    if (was != .none) try out.appendSlice(c.a, theme.reset);
                    try out.appendSlice(c.a, seq(th, look));
                    was = look;
                }
                try out.appendSlice(c.a, g);
            }
            if (was != .none) try out.appendSlice(c.a, theme.reset);
            o.* = out.items;
            if (end > 0) n = y + 1;
        }
        return all[0..n];
    }
};

pub fn seq(th: *const theme.Theme, l: Look) []const u8 {
    return switch (l) {
        .none, .words => "",
        .line => th.rule.seq(),
        .strong => theme.bold,
        .quiet => theme.dim,
        .mark => th.blue.seq(),
        .sand => th.code_word.seq(),
    };
}

/// `s` in rows of at most `w` columns, broken at spaces where it can be; a '\n' in it breaks too.
pub fn wrap(a: Allocator, s: []const u8, w: usize) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, s, '\n');
    while (lines.next()) |l_| {
        var l = std.mem.trim(u8, l_, " \t");
        while (text.width(l) > w) {
            var i: usize = 0;
            var used: usize = 0;
            var gap: usize = 0;
            while (i < l.len) {
                const j = text.next(l, i);
                const n = text.seqWidth(l[i..j]);
                if (used + n > w) break;
                used += n;
                i = j;
                if (i < l.len and (l[i] == ' ' or l[i - 1] == '-' or l[i - 1] == '/')) gap = i;
            }
            const cut = if (gap > 0) gap else @max(i, text.next(l, 0));
            try out.append(a, std.mem.trimEnd(u8, l[0..cut], " "));
            l = std.mem.trimStart(u8, l[cut..], " ");
        }
        if (l.len > 0 or out.items.len == 0) try out.append(a, l);
    }
    return out.items;
}

/// `rows` with their title over them, and behind that what is counted.
pub fn titled(a: Allocator, title: []const u8, unit: []const u8, wide: usize, rows: []const []const u8) ![]const []const u8 {
    if (title.len == 0 and unit.len == 0) return rows;
    var out: std.ArrayList([]const u8) = .empty;
    var last: usize = 0;
    if (title.len > 0) for (try wrap(a, title, wide)) |l| {
        try out.append(a, try std.mem.concat(a, u8, &.{ theme.bold, l, theme.reset }));
        last = text.width(l);
    };
    if (unit.len > 0) for (try wrap(a, unit, wide), 0..) |l, i| {
        const s = try std.mem.concat(a, u8, &.{ theme.dim, l, theme.reset });
        if (i == 0 and last > 0 and last + 3 + text.width(l) <= wide) out.items[out.items.len - 1] = try std.mem.concat(a, u8, &.{ out.items[out.items.len - 1], "   ", s }) else try out.append(a, s);
    };
    try out.append(a, "");
    try out.appendSlice(a, rows);
    return out.items;
}

pub fn widest(rows: []const []const u8) usize {
    var w: usize = 0;
    for (rows) |r| w = @max(w, text.width(r));
    return w;
}
