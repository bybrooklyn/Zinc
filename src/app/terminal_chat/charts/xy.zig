//! Numbers: "xychart-beta" (either way round) and "pie". Bars lie, each with its name before it and its number behind it:
//! so they can be read off, and long names have room. Lines are drawn in dots, with their axes grey.
const std = @import("std");
const text = @import("../screen/text.zig");
const theme = @import("../screen/theme.zig");
const canvas = @import("canvas.zig");
const graph = @import("graph.zig");
const Canvas = canvas.Canvas;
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
    const rows = (if (lines) try plot(a, c, wide, th) else try bars(a, c, wide, th)) orelse return null;
    return try canvas.titled(a, c.title, if (c.parts) "" else c.y, wide, rows);
}

fn name(c: *const Chart, i: usize) []const u8 {
    return if (i < c.names.len) c.names[i] else "";
}

fn bars(a: Allocator, c: *const Chart, wide: usize, th: *const theme.Theme) !?[]const []const u8 {
    const many = c.series.items.len > 1;
    var n: usize = 0;
    var high: f64 = 0;
    var low: f64 = 0;
    var sum: f64 = 0;
    for (c.series.items) |s| {
        n = @max(n, s.at.len);
        for (s.at) |x| {
            high = @max(high, x);
            low = @min(low, x);
            sum += x;
        }
    }
    if (n * c.series.items.len > 120 or low < 0 or high <= 0) return null; // (what goes below zero is a line's)
    var left: usize = 0;
    for (0..n) |i| left = @max(left, text.width(name(c, i)));
    if (many) for (c.series.items) |s| {
        left = @max(left, text.width(s.name) + 2);
    };
    left = @min(left, @max(8, wide * 2 / 5));
    const said = try a.alloc([]const []const u8, c.series.items.len);
    var right: usize = 0;
    for (c.series.items, said) |s, *l| {
        const o = try a.alloc([]const u8, s.at.len);
        for (s.said, s.at, o) |x, v, *t| {
            t.* = if (c.parts and sum > 0) try std.fmt.allocPrint(a, "{d:.0}%", .{v * 100 / sum}) else x;
            right = @max(right, text.width(t.*));
        }
        l.* = o;
    }
    if (left + right + 14 > wide) return null;
    const room: usize = @min(wide - left - right - 4, 60);
    const rows = if (many) n * (c.series.items.len + 1) + n - 1 else n;
    var k = Canvas.init(a, wide, rows) catch return null;
    var y: usize = 0;
    for (0..n) |i| {
        if (many) {
            k.put(0, y, name(c, i), .words);
            y += 1;
        }
        for (c.series.items, said) |s, l| {
            if (i < s.at.len) {
                const label = if (many) s.name else name(c, i);
                const cut = (try canvas.wrap(a, label, if (many) left - 2 else left))[0];
                k.put(if (many) 2 else 0, y, cut, if (many) .quiet else .words);
                const half: usize = @intFromFloat(@round(s.at[i] / high * @as(f64, @floatFromInt(room * 2))));
                for (0..half / 2) |x| k.put(left + 2 + x, y, "━", .mark);
                if (half % 2 == 1) k.put(left + 2 + half / 2, y, "╸", .mark);
                if (half == 0) k.put(left + 2, y, "╴", .line);
                k.put(left + 2 + @max((half + 1) / 2, 1) + 1, y, l[i], .words);
            }
            y += 1;
        }
        if (many) y += 1;
    }
    return try k.rows(th);
}

/// Lines over their axes.
fn plot(a: Allocator, c: *const Chart, wide: usize, th: *const theme.Theme) !?[]const []const u8 {
    var n: usize = 0;
    var low: f64 = std.math.floatMax(f64);
    var high: f64 = -std.math.floatMax(f64);
    for (c.series.items) |s| {
        n = @max(n, s.at.len);
        for (s.at) |x| {
            low = @min(low, x);
            high = @max(high, x);
        }
    }
    if (n < 2) return null;
    if (c.from) |x| low = @min(low, x);
    if (c.to) |x| high = @max(high, x);
    if (c.from == null and low > 0 and low < high * 0.3) low = 0; // (near zero it begins there)
    if (high <= low) high = low + 1;
    const step = nice((high - low) / 4);
    low = @floor(low / step) * step;
    high = @ceil(high / step) * step;
    const ticks: usize = @intFromFloat(@round((high - low) / step));
    if (ticks == 0 or ticks > 12) return null;
    const rows = ticks * @max(1, 12 / ticks);
    var left: usize = 0;
    const said = try a.alloc([]const u8, ticks + 1);
    for (said, 0..) |*t, i| {
        t.* = try short(a, low + step * @as(f64, @floatFromInt(i)), step);
        left = @max(left, text.width(t.*));
    }
    const row = struct {
        fn f(v: f64, lo: f64, hi: f64, h: usize) usize {
            const y: f64 = @floatFromInt(h);
            return @intFromFloat(@round(y - y * (v - lo) / (hi - lo)));
        }
    }.f;
    // the last number stands behind its line, and its name, where each has a row of its own
    const many = c.series.items.len > 1;
    const named = many and all: for (c.series.items, 0..) |s, i| {
        if (s.name.len == 0 or s.at.len != n) break false;
        for (c.series.items[0..i]) |o| if (row(s.at[n - 1], low, high, rows) == row(o.at[o.at.len - 1], low, high, rows)) break :all false;
    } else true;
    const ends = try a.alloc([]const u8, c.series.items.len);
    var right: usize = 0;
    for (c.series.items, ends) |s, *e| {
        const v = s.said[s.said.len - 1];
        e.* = if (named) try std.fmt.allocPrint(a, "{s}  {s}", .{ v, s.name }) else v;
        right = @max(right, text.width(e.*) + 1);
    }
    if (left + right + 14 > wide) return null;
    const room: usize = @min(wide - left - right - 3, @max(36, @min(96, (n - 1) * 10 + 1)));
    var k = Canvas.init(a, wide, rows + 6) catch return null;
    k.along(left + 1, 0, rows, .{});
    k.across(rows, left + 1, left + 1 + room, .{});
    for (said, 0..) |t, i| {
        const y = rows - i * (rows / ticks);
        k.put(left - text.width(t), y, t, .quiet);
        if (i > 0) k.arm(left + 1, y, canvas.left, .{});
    }
    const looks = [_]canvas.Look{ .mark, .words, .quiet };
    var s_: usize = c.series.items.len;
    while (s_ > 0) { // the first one over the others
        s_ -= 1;
        const s = c.series.items[s_];
        const X: f64 = @floatFromInt(room - 1);
        var was: ?usize = null;
        for (0..room) |x| {
            const t = @as(f64, @floatFromInt(x)) / X * @as(f64, @floatFromInt(n - 1));
            const i: usize = @intFromFloat(t);
            if (i >= s.at.len) break;
            const p = t - @as(f64, @floatFromInt(i));
            const v = if (i + 1 < s.at.len) s.at[i] + (s.at[i + 1] - s.at[i]) * p else s.at[i];
            const y = row(v, low, high, rows);
            const at = left + 2 + x;
            const k_: Canvas.Kind = .{ .round = true, .look = looks[@min(s_, looks.len - 1)] };
            const o = was orelse y;
            if (o == y) k.arm(at, y, canvas.left | canvas.right, k_) else {
                k.along(at, o, y, k_);
                k.arm(at, o, canvas.left, k_);
                k.arm(at, y, canvas.right, k_);
            }
            was = y;
        }
        if (was) |y| k.put(left + 2 + room + 1, y, ends[s_], .words);
    }
    // the names under it, as many as have room
    var y = rows + 1;
    if (c.names.len > 0) {
        var every: usize = 1;
        const at = struct {
            fn f(i: usize, all: usize, r: usize) usize {
                return i * (r - 1) / @max(all - 1, 1);
            }
        }.f;
        fit: while (every < n) : (every += 1) {
            var end: usize = 0;
            var i: usize = 0;
            while (i < n) : (i += every) {
                const w = text.width(name(c, i));
                const x = (left + 2 + at(i, n, room)) -| w / 2;
                if (i > 0 and x < end + 2) continue :fit;
                end = x + w;
            }
            break;
        }
        var i: usize = 0;
        while (i < n) : (i += every) {
            const w = text.width(name(c, i));
            const x = @min((left + 2 + at(i, n, room)) -| w / 2, wide -| w);
            k.put(x, y, name(c, i), .quiet);
        }
        y += 1;
    } else if (c.span) |x| {
        k.put(left + 2, y, x[0], .quiet);
        k.put((left + 2 + room) -| text.width(x[1]), y, x[1], .quiet);
        y += 1;
    }
    if (many and !named) {
        y += 1;
        var x: usize = 0;
        for (c.series.items, 0..) |s, i| {
            k.put(x, y, "━━", looks[@min(i, looks.len - 1)]);
            const label = if (s.name.len > 0) s.name else try std.fmt.allocPrint(a, "{d}", .{i + 1});
            k.put(x + 3, y, label, .words);
            x += 3 + text.width(label) + 3;
        }
    }
    return try k.rows(th);
}

/// 1, 2 or 5 times a power of ten, at least `x`.
fn nice(x: f64) f64 {
    const p = std.math.pow(f64, 10, @floor(std.math.log10(x)));
    for ([_]f64{ 1, 2, 5, 10 }) |m| if (m * p >= x * 0.999) return m * p;
    return 10 * p;
}

/// "1.5K", "2M", "0.25"
fn short(a: Allocator, x: f64, step: f64) ![]const u8 {
    for ([_]struct { f64, []const u8 }{ .{ 1e9, "G" }, .{ 1e6, "M" }, .{ 1e3, "K" } }) |u| if (@abs(x) >= u[0] and step >= u[0] / 10) {
        const v = x / u[0];
        return if (@abs(v - @round(v)) < 0.001) std.fmt.allocPrint(a, "{d:.0}{s}", .{ v, u[1] }) else std.fmt.allocPrint(a, "{d:.1}{s}", .{ v, u[1] });
    };
    if (step >= 1) return std.fmt.allocPrint(a, "{d:.0}", .{x});
    return if (step >= 0.1) std.fmt.allocPrint(a, "{d:.1}", .{x}) else if (step >= 0.01) std.fmt.allocPrint(a, "{d:.2}", .{x}) else std.fmt.allocPrint(a, "{d:.4}", .{x});
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}
