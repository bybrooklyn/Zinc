//! How /context looks: how full it is, in figures and as a bar, the parts with their tokens, the
//! largest single pieces, and what comes next. Every line fits the width.
const std = @import("std");
const text = @import("../screen/text.zig");
const wrap = @import("../screen/wrap.zig");
const theme = @import("../screen/theme.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const Row = struct { name: []const u8, n: usize };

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

pub const Look = struct { color: bool = false, margin: usize = 0, width: usize = 80 };

const widest = 88;
const name_least = 21; // the longest name of a part
const n_wide = 7;

pub fn draw(a: Allocator, w: *Writer, v: View, k: Look) !void {
    const wide = std.math.clamp(k.width -| k.margin, 24, widest);
    const dim = if (k.color) theme.dim else "";
    const off = if (k.color) theme.reset else "";
    var rows: std.ArrayList(Row) = .empty;
    defer rows.deinit(a);
    try rows.appendSlice(a, v.rows);
    if (v.server > 0) try rows.append(a, .{ .name = "Added by the server", .n = v.server });

    // how full
    var b1: [24]u8 = undefined;
    var b2: [24]u8 = undefined;
    const bold = if (k.color) theme.bold else "";
    try w.splatByteAll(' ', k.margin);
    try w.print("{s}{s}{s}{s}", .{ bold, if (v.known) "" else "About ", amount(&b1, v.used), off });
    if (v.limit > 0) try w.print("{s} of {s}{s}\n", .{ dim, amount(&b2, v.limit), off }) else try w.print("{s} tokens{s}\n", .{ dim, off });
    try bar(w, rows.items, v, k, wide);
    try w.writeByte('\n');

    // the parts; what is less than one in a hundred of them together
    var sum: usize = 0;
    for (rows.items) |x| sum += x.n;
    var other: usize = 0;
    var small: usize = 0;
    var name_w: usize = 0;
    for (rows.items) |x| if (x.n * 100 < sum) {
        other += x.n;
        small += 1;
    } else {
        name_w = @max(name_w, text.width(x.name));
    };
    if (small == 1) other = 0; // (alone it keeps its name)
    const spare = wide - n_wide;
    name_w = @min(@max(name_w, @min(name_least, spare)), spare);
    for (rows.items) |x| if (other == 0 or x.n * 100 >= sum) try row(w, x, name_w, k, "");
    if (other > 0) try row(w, .{ .name = "Other", .n = other }, name_w, k, "");
    if (v.limit > v.used) try row(w, .{ .name = "Free room", .n = v.limit - v.used }, name_w, k, dim);

    // the largest pieces: their names are longer
    if (v.largest.len > 0) {
        try w.writeByte('\n');
        try w.splatByteAll(' ', k.margin);
        try w.print("{s}Largest pieces{s}\n", .{ dim, off });
        var long: usize = name_w;
        for (v.largest) |x| long = @max(long, text.width(x.name));
        long = @min(long, wide - n_wide);
        for (v.largest) |x| {
            try w.splatByteAll(' ', k.margin);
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
    if (!v.exact) try notes.append(a, try a.dupe(u8, "Sizes are estimates."));
    if (!v.known) try notes.append(a, try a.dupe(u8, "What the server adds is counted with the next answer."));
    if (v.shrinks) try notes.append(a, try a.dupe(u8, "/compact shortens it now."));
    if (notes.items.len > 0) try w.writeByte('\n');
    for (notes.items) |s| try lines(w, s, k.margin, wide, dim, off);
}

/// When old output is set aside, and the chat shortened.
fn coming(a: Allocator, v: View) !?[]const u8 {
    var b1: [24]u8 = undefined;
    var b2: [24]u8 = undefined;
    const x = v.aside orelse 0;
    // (at which size, for the size now stands above: "44.7K more" beside "253K free" was a riddle)
    const y = v.shorter orelse return if (x > 0) try std.fmt.allocPrint(a, "Old output goes out at {s}.", .{amount(&b1, v.used + x)}) else null;
    if (y == 0) return try a.dupe(u8, "The chat is shortened soon, by itself.");
    if (x > 0) return try std.fmt.allocPrint(a, "Old output goes out at {s}, and the chat is shortened at {s}.", .{ amount(&b1, v.used + x), amount(&b2, v.used + y) });
    return try std.fmt.allocPrint(a, "{s}The chat is shortened at {s}.", .{ if (v.trimmed) "Old output is out already. " else "", amount(&b1, v.used + y) });
}

/// How much of the room is taken; what is free stays thin and dim.
fn bar(w: *Writer, rows: []const Row, v: View, k: Look, wide: usize) !void {
    try w.splatByteAll(' ', k.margin);
    var sum: usize = 0;
    for (rows) |x| sum += x.n;
    const full_ = @max(v.used, sum);
    const all = @max(v.limit, full_, 1);
    const n = @min(wide, @max((full_ * wide + all / 2) / all, @intFromBool(full_ > 0))); // something is never nothing
    for (0..n) |_| try w.writeAll("━");
    if (k.color) try w.writeAll(theme.dim);
    for (n..wide) |_| try w.writeAll("─");
    if (k.color) try w.writeAll(theme.reset);
    try w.writeByte('\n');
}

fn row(w: *Writer, x: Row, name_w: usize, k: Look, tone: []const u8) !void {
    var b: [24]u8 = undefined;
    try w.splatByteAll(' ', k.margin);
    try w.writeAll(tone);
    try cell(w, x.name, name_w);
    try w.print("{s: >7}{s}\n", .{ amount(&b, x.n), if (tone.len > 0) theme.reset else "" });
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
