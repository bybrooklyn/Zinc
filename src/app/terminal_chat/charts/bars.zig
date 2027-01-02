//! Bars lie, each with its name before the axis and its number behind it. Series are told apart by
//! what the bar is made of and by their names, never by colour alone. Below zero they go left.
const std = @import("std");
const text = @import("../screen/text.zig");
const theme = @import("../screen/theme.zig");
const canvas = @import("canvas.zig");
const xy = @import("xy.zig");
const Canvas = canvas.Canvas;
const Allocator = std.mem.Allocator;

const fills = [_][]const u8{ "█", "▓", "▒", "░", "▚", "▞" };
const looks = [_]canvas.Look{ .mark, .sand, .words, .quiet, .mark, .sand };
const parts = [_][]const u8{ "", "▏", "▎", "▍", "▌", "▋", "▊", "▉" };

pub fn draw(a: Allocator, c: *const xy.Chart, wide: usize, th: *const theme.Theme) !?[]const []const u8 {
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
    if (n * c.series.items.len > 120 or high - low <= 0 or (c.parts and (low < 0 or sum <= 0))) return null;

    // what stands behind each bar
    const said = try a.alloc([]const []const u8, c.series.items.len);
    var right: usize = 0;
    var less: usize = 0; // and before one that goes left
    for (c.series.items, said) |s, *l| {
        const o = try a.alloc([]const u8, s.at.len);
        for (s.said, s.at, o) |x, v, *t| {
            if (c.parts) {
                const share = v * 100 / sum;
                const p = if (share > 0 and share < 0.95) "<1%" else try std.fmt.allocPrint(a, "{d:.0}%", .{share});
                // the number itself too, where it says more than its share does
                t.* = if (@abs(sum - 100) < 0.5) p else try std.fmt.allocPrint(a, "{s: >4}  {s}", .{ p, try xy.grouped(a, x) });
            } else t.* = try xy.grouped(a, x);
            if (v < 0) less = @max(less, text.width(t.*) + 1) else right = @max(right, text.width(t.*) + 1);
        }
        l.* = o;
    }

    // the names before the axis; long ones take more rows
    var left: usize = 0;
    for (0..n) |i| left = @max(left, text.width(name(c, i)));
    if (many) for (c.series.items) |s| {
        left = @max(left, text.width(s.name));
    };
    left = @min(left, @max(8, wide / 3));
    const edge = if (left > 0) left + 1 else 0; // where the axis stands, less what goes left
    if (edge + less + right + 9 > wide) return null;
    const room: usize = @min(wide - edge - less - right - 1, 80);
    const under: usize = if (low < 0) @max(1, @as(usize, @intFromFloat(@round(@as(f64, @floatFromInt(room)) * -low / (high - low))))) else 0;
    const over = room - under;
    const scale = @as(f64, @floatFromInt(room)) / (high - low);
    const axis = edge + less + under;

    const airy = n <= 12; // room between them; where there are many, a lower bar does it
    const names = try a.alloc([]const []const u8, n);
    var rows: usize = 0;
    for (names, 0..) |*o, i| {
        o.* = try canvas.wrap(a, name(c, i), @max(left, 1));
        rows += if (many) o.len + c.series.items.len else @max(o.len, 1);
        if ((airy or many) and i + 1 < n) rows += 1;
    }
    var k = Canvas.init(a, wide, rows) catch return null;
    var y: usize = 0;
    for (0..n) |i| {
        const top = y;
        if (many) for (names[i]) |l| {
            k.put(left - @min(left, text.width(l)), y, l, .strong);
            y += 1;
        };
        for (c.series.items, said, 0..) |s, l, j| {
            if (i < s.at.len) {
                if (many) {
                    const cut = (try canvas.wrap(a, s.name, @max(left, 1)))[0];
                    k.put(left - @min(left, text.width(cut)), y, cut, .quiet);
                }
                const v = s.at[i];
                const fill = if (!many and !airy) "▆" else fills[j];
                const eighths: usize = @intFromFloat(@round(@abs(v) * scale * 8));
                const fine = j == 0 and std.mem.eql(u8, fill, "█") and v > 0;
                if (v < 0) {
                    const len = @min(under, @max(1, (eighths + 4) / 8));
                    for (0..len) |x| k.put(axis - 1 - x, y, fill, looks[j]);
                    k.put((axis -| len) -| (text.width(l[i]) + 1), y, l[i], .words);
                } else {
                    var len = if (fine) eighths / 8 else (eighths + 4) / 8;
                    len = @min(len, over);
                    for (0..len) |x| k.put(axis + 1 + x, y, fill, looks[j]);
                    var end = len;
                    const rest = if (fine and len < over) eighths % 8 else 0;
                    if (rest > 0 or (len == 0 and v > 0)) {
                        k.put(axis + 1 + len, y, parts[@max(rest, 1)], looks[j]);
                        end += 1;
                    }
                    k.put(axis + 1 + end + @intFromBool(end > 0), y, l[i], .words);
                }
            }
            y += 1;
        }
        if (!many) {
            for (names[i], 0..) |l, x| k.put(left - @min(left, text.width(l)), top + x, l, .words);
            y = top + @max(names[i].len, 1);
        }
        if ((airy or many) and i + 1 < n) y += 1;
    }
    // the axis, through what is empty
    for (0..rows) |r| if (k.free(axis, r, 1, 1)) k.put(axis, r, "│", .line);
    k.trim();
    return try k.rows(th);
}

fn name(c: *const xy.Chart, i: usize) []const u8 {
    return if (i < c.names.len) c.names[i] else "";
}
