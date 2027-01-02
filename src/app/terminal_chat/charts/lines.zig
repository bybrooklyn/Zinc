//! Lines over their axes. Each series has its own mark at its numbers and its own stroke, so none is
//! told apart by colour alone. Where there is room, every number stands in a table under the names.
const std = @import("std");
const text = @import("../screen/text.zig");
const theme = @import("../screen/theme.zig");
const canvas = @import("canvas.zig");
const xy = @import("xy.zig");
const Canvas = canvas.Canvas;
const Allocator = std.mem.Allocator;

const marks = [_][]const u8{ "●", "◆", "■", "▲", "○", "□" };
const looks = [_]canvas.Look{ .mark, .sand, .words, .quiet, .mark, .sand };
fn stroke(i: usize) Canvas.Kind {
    return .{ .round = true, .dots = i % 3 == 1, .thick = i % 3 == 2, .look = looks[i] };
}

/// "●┄┄": how a series looks, for the legend.
fn sample(k: *Canvas, x: usize, y: usize, i: usize) void {
    k.put(x, y, marks[i], looks[i]);
    k.put(x + 1, y, ([_][]const u8{ "──", "┄┄", "━━" })[i % 3], looks[i]);
}

pub fn draw(a: Allocator, c: *const xy.Chart, wide: usize, th: *const theme.Theme) !?[]const []const u8 {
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
    const scale = try a.alloc([]const u8, ticks + 1);
    for (scale, 0..) |*t, i| {
        t.* = try short(a, low + step * @as(f64, @floatFromInt(i)), step);
        left = @max(left, text.width(t.*));
    }
    const many = c.series.items.len > 1;
    var label: usize = 0; // of the widest name in the table
    for (c.series.items) |s| label = @max(label, text.width(s.name) + 2);
    const span = @max(56, @min(110, (n - 1) * 12 + 1));

    // the table: every name and every number in its column, the numbers as written or short
    var table: ?[]const []const []const u8 = null;
    var room: usize = 0;
    var right: usize = 0;
    if (c.names.len >= n) for ([_]bool{ false, true }) |cut| {
        const t = try a.alloc([]const []const u8, c.series.items.len);
        var widest: usize = 0;
        for (c.series.items, t) |s, *o| {
            const row = try a.alloc([]const u8, s.at.len);
            for (row, s.said, s.at) |*r, w, v| {
                r.* = if (cut) try short(a, v, step / 10) else try xy.grouped(a, w);
                widest = @max(widest, text.width(r.*));
            }
            o.* = row;
        }
        var named: usize = 0;
        for (0..n) |i| named = @max(named, text.width(name(c, i)));
        const need = (@max(widest, named) + 2) * (n - 1) + 1;
        const edge = @max(widest, named) / 2 + 1; // half of the last column stands past the plot
        const margin = @max(left, label + widest / 2); // and of the first, clear of the series' name
        if (margin + 2 + need + edge > wide) continue;
        room = @max(need, @min(span, wide - margin - 2 - edge));
        table = t;
        left = margin;
        right = edge;
        break;
    };

    // else the last number stands behind its line
    const ends = try a.alloc([]const u8, c.series.items.len);
    if (table == null) {
        for (c.series.items, ends, 0..) |s, *e, i| {
            const v = try xy.grouped(a, s.said[s.said.len - 1]);
            e.* = if (many) try std.fmt.allocPrint(a, "{s} {s}", .{ marks[i], v }) else v;
            right = @max(right, text.width(e.*) + 1);
        }
        if (left + right + 14 > wide) return null;
        room = @min(wide - left - right - 3, span);
    }

    var k = Canvas.init(a, wide, rows + 6 + c.series.items.len * 2) catch return null;
    const row = struct {
        fn f(v: f64, lo: f64, hi: f64, h: usize) usize {
            const y: f64 = @floatFromInt(h);
            return @intFromFloat(@round(y - y * (v - lo) / (hi - lo)));
        }
    }.f;
    const col = struct {
        fn f(i: usize, all: usize, r: usize) usize {
            return i * (r - 1) / @max(all - 1, 1);
        }
    }.f;
    const x0 = left + 2;
    k.along(left + 1, 0, rows, .{});
    k.across(rows, left + 1, left + 1 + room, .{});
    for (scale, 0..) |t, i| {
        const y = rows - i * (rows / ticks);
        k.put(left - text.width(t), y, t, .quiet);
        if (i == 0) continue;
        k.arm(left + 1, y, canvas.left | (if (y == 0) canvas.up else 0), .{});
        var x: usize = 3;
        while (x < room) : (x += 4) k.put(x0 + x, y, "·", .line);
    }
    var s_: usize = c.series.items.len;
    while (s_ > 0) { // the first one over the others
        s_ -= 1;
        const s = c.series.items[s_];
        var was: ?usize = null;
        for (0..room) |x| {
            const t = @as(f64, @floatFromInt(x)) / @as(f64, @floatFromInt(room - 1)) * @as(f64, @floatFromInt(n - 1));
            const i: usize = @intFromFloat(t);
            if (i >= s.at.len) break;
            const p = t - @as(f64, @floatFromInt(i));
            const v = if (i + 1 < s.at.len) s.at[i] + (s.at[i + 1] - s.at[i]) * p else s.at[i];
            const y = row(v, low, high, rows);
            const at = x0 + x;
            const o = was orelse y;
            for (@min(o, y)..@max(o, y) + 1) |yy| if (k.at_(at, yy)) |cell| {
                if (std.mem.eql(u8, cell.s, "·")) cell.s = ""; // a line goes over the grid
            };
            if (o == y) k.arm(at, y, canvas.left | canvas.right, stroke(s_)) else {
                k.along(at, o, y, stroke(s_));
                k.arm(at, o, canvas.left, stroke(s_));
                k.arm(at, y, canvas.right, stroke(s_));
            }
            was = y;
        }
        if (table == null) if (was) |y| k.put(x0 + room + 1, y, ends[s_], .words);
    }
    // a mark at each number, where they are not too close to see the line
    if ((room - 1) / (n - 1) >= 4) {
        var j = c.series.items.len;
        while (j > 0) {
            j -= 1;
            const s = c.series.items[j];
            for (s.at, 0..) |v, i| k.put(x0 + col(i, n, room), row(v, low, high, rows), marks[j], looks[j]);
        }
    }

    // the names under it, as many as have room
    var y = rows + 1;
    if (c.names.len > 0) {
        var every: usize = 1;
        fit: while (every < n) : (every += 1) {
            var end: usize = 0;
            var i: usize = 0;
            while (i < n) : (i += every) {
                const w = text.width(name(c, i));
                const x = (x0 + col(i, n, room)) -| w / 2;
                if (i > 0 and x < end + 2) continue :fit;
                end = x + w;
            }
            break;
        }
        var i: usize = 0;
        while (i < n) : (i += every) {
            const w = text.width(name(c, i));
            k.put(@min((x0 + col(i, n, room)) -| w / 2, wide -| w), y, name(c, i), .quiet);
        }
        y += 1;
    } else if (c.span) |x| {
        k.put(x0, y, x[0], .quiet);
        k.put((x0 + room) -| text.width(x[1]), y, x[1], .quiet);
        y += 1;
    }
    if (c.x.len > 0) {
        k.put(x0 + (room -| text.width(c.x)) / 2, y, c.x, .quiet);
        y += 1;
    }
    if (table) |t| {
        y += 1;
        for (c.series.items, t, 0..) |s, cells, j| {
            k.put(0, y, marks[j], looks[j]);
            k.put(2, y, s.name, .words);
            for (cells, 0..) |v, i| k.put((x0 + col(i, n, room)) -| text.width(v) / 2, y, v, .words);
            y += 1;
        }
    } else if (many) {
        y += 1;
        var x: usize = 0;
        for (c.series.items, 0..) |s, i| {
            const l = if (s.name.len > 0) s.name else try std.fmt.allocPrint(a, "{d}", .{i + 1});
            if (x > 0 and x + 4 + text.width(l) > wide) {
                x = 0;
                y += 1;
            }
            sample(&k, x, y, i);
            k.put(x + 4, y, l, .words);
            x += 4 + text.width(l) + 3;
        }
    }
    return try k.rows(th);
}

fn name(c: *const xy.Chart, i: usize) []const u8 {
    return if (i < c.names.len) c.names[i] else "";
}

/// 1, 2 or 5 times a power of ten, at least `x`.
fn nice(x: f64) f64 {
    const p = std.math.pow(f64, 10, @floor(std.math.log10(x)));
    for ([_]f64{ 1, 2, 5, 10 }) |m| if (m * p >= x * 0.999) return m * p;
    return 10 * p;
}

/// "1.5K", "2M", "0.25"
fn short(a: Allocator, x: f64, step: f64) ![]const u8 {
    for ([_]struct { f64, []const u8 }{ .{ 1e9, "G" }, .{ 1e6, "M" }, .{ 1e3, "K" } }) |u| if (@abs(x) >= u[0] and step >= u[0] / 100) {
        const v = x / u[0];
        return if (@abs(v - @round(v)) < 0.001) std.fmt.allocPrint(a, "{d:.0}{s}", .{ v, u[1] }) else std.fmt.allocPrint(a, "{d:.1}{s}", .{ v, u[1] });
    };
    if (step >= 1) return std.fmt.allocPrint(a, "{d:.0}", .{x});
    return if (step >= 0.1) std.fmt.allocPrint(a, "{d:.1}", .{x}) else if (step >= 0.01) std.fmt.allocPrint(a, "{d:.2}", .{x}) else std.fmt.allocPrint(a, "{d:.4}", .{x});
}
