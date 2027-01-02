//! Numbers: "xychart-beta" (either way round) and "pie", read here; drawn by bars.zig and lines.zig.
const std = @import("std");
const text = @import("../screen/text.zig");
const theme = @import("../screen/theme.zig");
const canvas = @import("canvas.zig");
const graph = @import("graph.zig");
const Allocator = std.mem.Allocator;

pub const Series = struct { name: []const u8 = "", line: bool, at: []const f64, said: []const []const u8 };

pub const Chart = struct {
    a: Allocator,
    title: []const u8 = "",
    names: []const []const u8 = &.{},
    x: []const u8 = "",
    y: []const u8 = "",
    from: ?f64 = null, // of the y axis
    to: ?f64 = null,
    span: ?[2][]const u8 = null, // of the x axis, where it has no names
    horizontal: bool = false, // "xychart-beta horizontal": names on y, values on x
    series: std.ArrayList(Series) = .empty,
    parts: bool = false, // a pie: of the whole
};

const most = 400; // numbers of one series

/// The source may still carry its "xychart-beta" head line, which says whether it is horizontal.
pub fn parse(a: Allocator, src: []const u8) !Chart {
    var c: Chart = .{ .a = a };
    const say: graph.Reader = .{ .a = a, .s = "" };
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t\r;");
        if (l.len == 0 or std.mem.startsWith(u8, l, "%%")) continue;
        const w = l[0 .. std.mem.indexOfAny(u8, l, " \t[") orelse l.len];
        const rest = std.mem.trim(u8, l[w.len..], " \t");
        const list = if (std.mem.indexOfScalar(u8, rest, '[')) |i| rest[i + 1 .. std.mem.indexOfScalarPos(u8, rest, i, ']') orelse rest.len] else null;
        const label = try say.words(rest[0 .. std.mem.indexOfScalar(u8, rest, '[') orelse rest.len]);
        if (eql(w, "xychart-beta")) {
            var tok = std.mem.tokenizeAny(u8, rest, " \t;");
            while (tok.next()) |t| {
                if (std.ascii.eqlIgnoreCase(t, "horizontal")) c.horizontal = true;
            }
        } else if (eql(w, "title")) c.title = try say.words(rest) else if (eql(w, "x-axis") or eql(w, "y-axis")) {
            // horizontal swaps the axes (values on x, names on y); a list is the
            // names on either axis, and a range after them can only be the values
            const values = if (c.horizontal) eql(w, "x-axis") else eql(w, "y-axis");
            if (list) |x| {
                c.names = try pieces(a, x);
                c.x = label;
            } else if (range(rest)) |r| {
                if (values or c.names.len > 0) {
                    c.from = std.fmt.parseFloat(f64, r[0]) catch null;
                    c.to = std.fmt.parseFloat(f64, r[1]) catch null;
                    c.y = try say.words(r[2]);
                } else {
                    c.span = .{ r[0], r[1] };
                    c.x = try say.words(r[2]);
                }
            } else if (values) c.y = label else c.x = label;
        } else if (eql(w, "bar") or eql(w, "line")) {
            const said = try pieces(a, list orelse rest);
            var at: std.ArrayList(f64) = .empty;
            for (said) |x| try at.append(a, number(x) orelse return error.NoNumber);
            if (at.items.len == 0) continue;
            if (at.items.len > most or c.series.items.len == 6) return error.TooLarge;
            try c.series.append(a, .{ .name = if (list != null) label else "", .line = eql(w, "line"), .at = at.items, .said = said });
        }
    }
    return c;
}

/// "pie title Pets" and a line for each: "\"Dogs\" : 386"
pub fn parsePie(a: Allocator, head: []const u8, src: []const u8) !Chart {
    var c: Chart = .{ .a = a, .parts = true };
    const say: graph.Reader = .{ .a = a, .s = "" };
    if (std.mem.indexOf(u8, head, "title ")) |i| c.title = try say.words(head[i + 6 ..]);
    var names: std.ArrayList([]const u8) = .empty;
    var said: std.ArrayList([]const u8) = .empty;
    var at: std.ArrayList(f64) = .empty;
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t\r;");
        if (std.mem.startsWith(u8, l, "title ")) c.title = try say.words(l[6..]);
        const colon = std.mem.lastIndexOfScalar(u8, l, ':') orelse continue;
        const x = std.mem.trim(u8, l[colon + 1 ..], " \t");
        if (at.items.len == 60) return error.TooLarge;
        try at.append(a, number(x) orelse continue);
        try names.append(a, try say.words(l[0..colon]));
        try said.append(a, x);
    }
    c.names = names.items;
    if (at.items.len > 0) try c.series.append(a, .{ .line = false, .at = at.items, .said = said.items });
    return c;
}

fn pieces(a: Allocator, s: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    var from: usize = 0;
    var quoted = false;
    while (i <= s.len) : (i += 1) {
        if (i < s.len and s[i] == '"') quoted = !quoted;
        if (i < s.len and (s[i] != ',' or quoted)) continue;
        const x = std.mem.trim(u8, s[from..i], " \t\"'");
        if (x.len > 0 or i < s.len) try out.append(a, x);
        if (out.items.len > most) return error.TooLarge;
        from = i + 1;
    }
    return out.items;
}

/// "\"Tokens\" 0 --> 100"
fn range(s: []const u8) ?[3][]const u8 {
    const i = std.mem.indexOf(u8, s, "-->") orelse return null;
    const l = std.mem.trimEnd(u8, s[0..i], " \t");
    const sp = std.mem.lastIndexOfAny(u8, l, " \t\"");
    const lo = l[if (sp) |k| k + 1 else 0..];
    return .{ lo, std.mem.trim(u8, s[i + 3 ..], " \t"), l[0 .. l.len - lo.len] };
}

pub fn number(s_: []const u8) ?f64 {
    var b: [40]u8 = undefined;
    var n: usize = 0;
    const s = std.mem.trim(u8, s_, " \t$%+");
    for (s) |c| if (c != ',' and c != '_') {
        if (n == b.len) return null;
        b[n] = c;
        n += 1;
    };
    const x = std.fmt.parseFloat(f64, b[0..n]) catch return null;
    return if (@abs(x) < 1e15) x else null;
}

pub fn draw(a: Allocator, c: *Chart, wide: usize, th: *const theme.Theme) !?[]const []const u8 {
    if (c.series.items.len == 0 or wide < 16) return null;
    // the same numbers as bars and as a line are one series
    var lines = false;
    for (c.series.items) |s| lines = lines or s.line and for (c.series.items) |o| {
        if (!o.line and std.mem.eql(f64, o.at, s.at)) break false;
    } else true;
    if (!lines) {
        var k: usize = 0;
        for (c.series.items) |s| if (!s.line) {
            c.series.items[k] = s;
            k += 1;
        };
        c.series.items.len = k;
    }
    const rows = (if (lines) try @import("lines.zig").draw(a, c, wide, th) else try @import("bars.zig").draw(a, c, wide, th)) orelse return null;
    // what is counted, and by what (the lines have the latter under their axis)
    const unit = if (c.parts) "" else if (lines or c.x.len == 0) c.y else if (c.y.len == 0) try std.fmt.allocPrint(a, "by {s}", .{c.x}) else try std.fmt.allocPrint(a, "{s} by {s}", .{ c.y, c.x });
    return try canvas.titled(a, c.title, unit, wide, rows);
}

fn name(c: *const Chart, i: usize) []const u8 {
    return if (i < c.names.len) c.names[i] else "";
}

/// The number as it was written, with commas in its thousands: "15,200".
pub fn grouped(a: Allocator, s: []const u8) ![]const u8 {
    const from = std.mem.indexOfAny(u8, s, "0123456789") orelse return s;
    var to = from;
    while (to < s.len and std.ascii.isDigit(s[to])) to += 1;
    if (to - from < 4 or (from > 0 and s[from - 1] == '.') or std.mem.indexOfAny(u8, s[to..], "eE") != null) return s;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, s[0..from]);
    for (s[from..to], 0..) |d, i| {
        if (i > 0 and (to - from - i) % 3 == 0) try out.append(a, ',');
        try out.append(a, d);
    }
    try out.appendSlice(a, s[to..]);
    return out.items;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}
