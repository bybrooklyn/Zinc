//! How /context looks: how full it is, one bar with a stretch for each part, the parts with their
//! tokens, the largest single pieces, and what comes next. Every line fits the width.
const std = @import("std");
const text = @import("text.zig");
const wrap = @import("wrap.zig");
const theme = @import("theme.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const Row = struct { name: []const u8, n: usize, server: bool = false };

pub const View = struct {
    used: usize = 0,
    limit: usize = 0, // 0: not known
    known: bool = false, // `used` is the server's own count
    exact: bool = false, // the parts were counted, not reckoned from their length
    rows: []const Row = &.{}, // the largest first
    server: usize = 0, // what it counted beyond them
    fewer: usize = 0, // or how much less
    largest: []const Row = &.{},
    aside: ?usize = null, // tokens until old output is set aside
    trimmed: bool = false, // some was
    shorter: ?usize = null, // until the chat is shortened
    shrinks: bool = false, // /compact can do something
};

pub const Look = struct { color: bool = false, light: bool = false, margin: usize = 0, width: usize = 80 };

/// Tints of the accent and greys, neighbours far apart; and without colour, other strokes.
const dark = [_][]const u8{ "\x1b[36m", "\x1b[38;5;250m", "\x1b[38;5;30m", "\x1b[38;5;244m", "\x1b[38;5;116m", "\x1b[38;5;66m", "\x1b[38;5;253m", "\x1b[38;5;23m", "\x1b[38;5;109m" };
const light = [_][]const u8{ "\x1b[36m", "\x1b[38;5;240m", "\x1b[38;5;73m", "\x1b[38;5;247m", "\x1b[38;5;23m", "\x1b[38;5;66m", "\x1b[38;5;236m", "\x1b[38;5;109m", "\x1b[38;5;30m" };
const strokes = [_][]const u8{ "━", "=", "▬", "~", "≈", "+", "#" };

fn shade(k: Look, x: Row, i: usize) []const u8 {
    if (!k.color) return "";
    if (x.server) return if (k.light) "\x1b[38;5;250m" else "\x1b[38;5;240m"; // the dimmest: it ends the bar
    return if (k.light) light[i % light.len] else dark[i % dark.len];
}

fn stroke(k: Look, i: usize) []const u8 {
    return if (k.color) strokes[0] else strokes[i % strokes.len];
}

const widest = 88;
const name_least = 21; // the longest name of a part
const n_wide = 7;
const pct_wide = 7;

pub fn draw(a: Allocator, w: *Writer, v: View, k: Look) !void {
    const wide = std.math.clamp(k.width -| k.margin, 24, widest);
    const dim = if (k.color) theme.dim else "";
    const off = if (k.color) theme.reset else "";
    var rows: std.ArrayList(Row) = .empty;
    defer rows.deinit(a);
    try rows.appendSlice(a, v.rows);
    if (v.server > 0) try rows.append(a, .{ .name = "The server's own part", .n = v.server, .server = true });

    // how full
    var b1: [24]u8 = undefined;
    var b2: [24]u8 = undefined;
    var l: [64]u8 = undefined;
    var r: [64]u8 = undefined;
    const say = if (v.known) "" else "about ";
    const left = if (v.limit > 0) try std.fmt.bufPrint(&l, "{s}{s} used", .{ say, percent(&b1, v.used, v.limit) }) else try std.fmt.bufPrint(&l, "{s}{s} tokens", .{ say, amount(&b1, v.used) });
    const right = if (v.limit > 0) try std.fmt.bufPrint(&r, "{s} of {s}", .{ amount(&b1, v.used), amount(&b2, v.limit) }) else "";
    try w.splatByteAll(' ', k.margin);
    try w.print("{s}{s}{s}", .{ if (k.color) "\x1b[1m" else "", left, off });
    try w.splatByteAll(' ', wide -| (left.len + right.len));
    try w.print("{s}{s}{s}\n", .{ dim, right, off });
    try bar(w, rows.items, v, k, wide);
    try w.writeByte('\n');

    // the parts
    var name_w: usize = 0;
    for (rows.items) |x| name_w = @max(name_w, text.width(x.name));
    const spare = wide - 2 - n_wide - pct_wide;
    name_w = @min(@max(name_w, @min(name_least, spare)), spare);
    const of = if (v.limit > 0) v.limit else v.used;
    for (rows.items, 0..) |x, i| {
        try w.splatByteAll(' ', k.margin);
        try w.print("{s}{s}{s} ", .{ shade(k, x, i), stroke(k, i), off });
        try row(w, x, name_w, of, k, "");
    }
    if (v.limit > v.used) {
        try w.splatByteAll(' ', k.margin + 2);
        try row(w, .{ .name = "Free room", .n = v.limit - v.used }, name_w, of, k, dim);
    }

    // the largest pieces: their names are longer
    if (v.largest.len > 0) {
        try w.writeByte('\n');
        try w.splatByteAll(' ', k.margin);
        try w.print("{s}Largest pieces{s}\n", .{ dim, off });
        var long: usize = name_w;
        for (v.largest) |x| long = @max(long, text.width(x.name));
        long = @min(long, wide - 2 - n_wide);
        for (v.largest) |x| {
            try w.splatByteAll(' ', k.margin + 2);
            try cell(w, x.name, long);
            try w.print("{s: >7}\n", .{amount(&b1, x.n)});
        }
    }

    // what comes by itself, and what there is to know about the numbers
    var notes: std.ArrayList([]const u8) = .empty;
    defer {
        for (notes.items) |s| a.free(s);
        notes.deinit(a);
    }
    if (try coming(a, v)) |s| try notes.append(a, s);
    if (v.fewer > v.used / 100) try notes.append(a, try std.fmt.allocPrint(a, "The server counted {s} fewer than these parts.", .{amount(&b1, v.fewer)}));
    if (!v.exact) try notes.append(a, try a.dupe(u8, "The parts are reckoned from their length, so they are not exact."));
    if (!v.known) try notes.append(a, try a.dupe(u8, "The server's own part is known after the next answer."));
    if (v.shrinks) try notes.append(a, try a.dupe(u8, "/compact makes room."));
    if (notes.items.len > 0) try w.writeByte('\n');
    for (notes.items) |s| try lines(w, s, k.margin, wide, dim, off);
}

/// When old output is set aside, and the chat shortened.
fn coming(a: Allocator, v: View) !?[]const u8 {
    var b1: [24]u8 = undefined;
    var b2: [24]u8 = undefined;
    const x = v.aside orelse 0;
    const y = v.shorter orelse return if (x > 0) try std.fmt.allocPrint(a, "{s} more until old output is set aside.", .{amount(&b1, x)}) else null;
    if (y == 0) return try a.dupe(u8, "The chat is shortened soon, by itself.");
    if (x > 0) return try std.fmt.allocPrint(a, "{s} more until old output is set aside, {s} until the chat is shortened.", .{ amount(&b1, x), amount(&b2, y) });
    return try std.fmt.allocPrint(a, "{s}{s} more until the chat is shortened.", .{ if (v.trimmed) "Old output is set aside already. " else "", amount(&b1, y) });
}

/// A stretch for each part, in cells of one column; what is free stays thin and dim.
fn bar(w: *Writer, rows: []const Row, v: View, k: Look, wide: usize) !void {
    try w.splatByteAll(' ', k.margin);
    var sum: usize = 0;
    for (rows) |x| sum += x.n;
    const all = @max(v.limit, v.used, sum, 1);
    var at: usize = 0;
    var gone: usize = 0;
    for (rows, 0..) |x, i| {
        gone += x.n;
        const end = @min(wide, @max((gone * wide + all / 2) / all, @intFromBool(gone > 0))); // something is never nothing
        if (end == at) continue;
        try w.writeAll(shade(k, x, i));
        for (at..end) |_| try w.writeAll(stroke(k, i));
        if (k.color) try w.writeAll(theme.reset);
        at = end;
    }
    if (k.color) try w.writeAll(theme.dim);
    for (at..wide) |_| try w.writeAll("─");
    if (k.color) try w.writeAll(theme.reset);
    try w.writeByte('\n');
}

fn row(w: *Writer, x: Row, name_w: usize, of: usize, k: Look, tone: []const u8) !void {
    var b1: [24]u8 = undefined;
    var b2: [24]u8 = undefined;
    const dim = if (k.color) theme.dim else "";
    try w.writeAll(tone);
    try cell(w, x.name, name_w);
    try w.print("{s: >7}{s}{s: >7}{s}\n", .{ amount(&b1, x.n), dim, percent(&b2, x.n, of), if (k.color) theme.reset else "" });
}

/// `s` in just `wide` columns.
fn cell(w: *Writer, s: []const u8, wide: usize) !void {
    var b: [400]u8 = undefined;
    const cut = wrap.truncate(&b, text.completePrefix(s[0..@min(s.len, 380)]), wide);
    try w.print("{f}", .{text.safe(cut)});
    try w.splatByteAll(' ', wide -| text.width(cut));
}

/// Words of plain letters, wrapped.
fn lines(w: *Writer, s: []const u8, margin: usize, wide: usize, dim: []const u8, off: []const u8) !void {
    var it = std.mem.tokenizeScalar(u8, s, ' ');
    var col: usize = 0;
    try w.splatByteAll(' ', margin);
    try w.writeAll(dim);
    while (it.next()) |x| {
        if (col > 0 and col + 1 + x.len > wide) {
            try w.print("{s}\n", .{off});
            try w.splatByteAll(' ', margin);
            try w.writeAll(dim);
            col = 0;
        } else if (col > 0) {
            try w.writeByte(' ');
            col += 1;
        }
        try w.writeAll(x);
        col += x.len;
    }
    try w.print("{s}\n", .{off});
}

/// "812", "4.1K", "29.4K", "262K", "1M": one digit more than in the bottom row.
pub fn amount(b: []u8, n: usize) []const u8 {
    const f: f64 = @floatFromInt(n);
    if (n < 1024) return std.fmt.bufPrint(b, "{d}", .{n}) catch "?";
    const big = n >= 1023 << 10; // (1023.6K would be 1024K)
    const x = f / @as(f64, if (big) 1 << 20 else 1 << 10);
    const s = (if (x < 99.95) std.fmt.bufPrint(b, "{d:.1}", .{x}) else std.fmt.bufPrint(b, "{d:.0}", .{x})) catch return "?";
    const n1 = if (std.mem.endsWith(u8, s, ".0")) s.len - 2 else s.len;
    b[n1] = if (big) 'M' else 'K';
    return b[0 .. n1 + 1];
}

pub fn percent(b: []u8, n: usize, of: usize) []const u8 {
    if (n == 0 or of == 0) return "0%";
    const p = @as(f64, @floatFromInt(n)) * 100 / @as(f64, @floatFromInt(of));
    if (p < 0.1) return "<0.1%";
    return (if (p < 9.95) std.fmt.bufPrint(b, "{d:.1}%", .{p}) else std.fmt.bufPrint(b, "{d:.0}%", .{p})) catch "?";
}

const t = std.testing;

test "context: amounts and percents" {
    var b: [24]u8 = undefined;
    for ([_]struct { usize, []const u8 }{ .{ 0, "0" }, .{ 812, "812" }, .{ 1024, "1K" }, .{ 4200, "4.1K" }, .{ 30106, "29.4K" }, .{ 65536, "64K" }, .{ 268_435, "262K" }, .{ 1_048_000, "1M" }, .{ 1 << 20, "1M" }, .{ 5 << 19, "2.5M" } }) |x| try t.expectEqualStrings(x[1], amount(&b, x[0]));
    try t.expectEqualStrings("45%", percent(&b, 45, 100));
    try t.expectEqualStrings("3.2%", percent(&b, 32, 1000));
    try t.expectEqualStrings("<0.1%", percent(&b, 1, 1 << 20));
}

const full: View = .{
    .used = 30106,
    .limit = 65536,
    .known = true,
    .exact = true,
    .rows = &.{ .{ .name = "Files read", .n = 12390 }, .{ .name = "Commands and output", .n = 6554 }, .{ .name = "Zinc's answers", .n = 3100 }, .{ .name = "The tools", .n = 1900 }, .{ .name = "Zinc's instructions", .n = 1500 }, .{ .name = "Your messages", .n = 240 } },
    .server = 4422,
    .largest = &.{ .{ .name = "src/cli/chat/a_file_with_a_long_name_that_does_not_fit.zig", .n = 4198 }, .{ .name = "cargo test", .n = 2355 }, .{ .name = "日本語の名前の長いファイル.txt", .n = 900 } },
    .aside = 2662,
    .shorter = 15360,
    .shrinks = true,
};

fn drawn(a: Allocator, v: View, k: Look) ![]const u8 {
    var o: Writer.Allocating = .init(a);
    try draw(a, &o.writer, v, k);
    return o.written();
}

/// The columns a line takes, its colours left out.
fn columns(l: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < l.len) {
        if (l[i] == 0x1b) {
            while (i < l.len and l[i] != 'm') i += 1;
            i += 1;
            continue;
        }
        const j = text.next(l, i);
        n += text.seqWidth(l[i..j]);
        i = j;
    }
    return n;
}

test "context: nothing is wider than the window, and the bar fills it" {
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    for ([_]View{ full, .{}, .{ .used = 900, .rows = &.{.{ .name = "The tools", .n = 900 }} }, .{ .used = 70000, .limit = 65536, .rows = full.rows, .fewer = 4000, .shorter = 0, .shrinks = true }, .{ .used = 40, .limit = 1 << 20, .rows = &.{.{ .name = "Your messages", .n = 40 }}, .aside = 32000 } }) |v| {
        for ([_]bool{ false, true }) |color| for ([_]usize{ 40, 41, 57, 80, 100, 300 }) |width| {
            const s = try drawn(ar.allocator(), v, .{ .color = color, .light = width == 57, .margin = 2, .width = width });
            var it = std.mem.splitScalar(u8, s, '\n');
            var i: usize = 0;
            while (it.next()) |l| : (i += 1) {
                errdefer std.debug.print("{d}: {s}\n", .{ width, s });
                try t.expect(columns(l) <= width);
                if (i == 1) try t.expectEqual(@min(width, 2 + widest), columns(l));
                try t.expect(std.mem.indexOf(u8, l, "\u{b7}") == null and std.mem.indexOf(u8, l, "\u{2014}") == null);
            }
        };
    }
}

test "context: a full chat in a narrow window" {
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    try t.expectEqualStrings(
        \\46% used                    29.4K of 64K
        \\━━━━━━━━====▬~~≈##──────────────────────
        \\
        \\━ Files read             12.1K    19%
        \\= Commands and output     6.4K    10%
        \\▬ Zinc's answers            3K   4.7%
        \\~ The tools               1.9K   2.9%
        \\≈ Zinc's instructions     1.5K   2.3%
        \\+ Your messages            240   0.4%
        \\# The server's own part   4.3K   6.7%
        \\  Free room              34.6K    54%
        \\
        \\Largest pieces
        \\  src/cli/chat/a_file_with_a_lon…   4.1K
        \\  cargo test                        2.3K
        \\  日本語の名前の長いファイル.txt     900
        \\
        \\2.6K more until old output is set aside,
        \\15K until the chat is shortened.
        \\/compact makes room.
        \\
    , try drawn(ar.allocator(), full, .{ .width = 40 }));
}

test "context: the server's part has a shade no other part has" {
    for ([_]bool{ false, true }) |l| {
        const k: Look = .{ .color = true, .light = l };
        const own = shade(k, .{ .name = "", .n = 1, .server = true }, 0);
        for (0..15) |i| try t.expect(!std.mem.eql(u8, own, shade(k, .{ .name = "", .n = 1 }, i)));
    }
}
