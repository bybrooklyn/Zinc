//! Pictures in the chat, for terminals that draw them (Ghostty, kitty): the Kitty graphics
//! protocol, https://sw.kovidgoyal.net/kitty/graphics-protocol/. A picture is sent once and
//! shows wherever its Unicode placeholders stand. Those are ordinary characters, so it
//! scrolls with the text and never lands on the box at the bottom.
const std = @import("std");
const theme = @import("theme.zig");
const libc = @import("../../../operating_systems/pc.zig").c;
const image = @import("../../../engine/vision/image.zig");
const picture = @import("../../../agent_tools/files/picture.zig");
const text = @import("text.zig");
const term = @import("term.zig");
const Picture = picture.Picture;
const Allocator = std.mem.Allocator;

/// Two questions: does it draw pictures at all (a 1x1 one, not kept), and by placeholders.
/// They go out before the request that every terminal answers (theme.ask).
pub const ask = "\x1b_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\" ++ "\x1b_Ga=q,i=32,e=T,U=1\x1b\\";

/// Whether the answers say yes. Ghostty and older kittys do not know the second question
/// (kitty 0.50 brought it), so their names count.
pub fn answered(s: []const u8, known: bool) bool {
    if (std.mem.indexOf(u8, s, "\x1b_Gi=31;OK") == null) return false;
    const at = std.mem.indexOf(u8, s, "\x1b_Gi=32,") orelse return known;
    const end = std.mem.indexOfScalarPos(u8, s, at, ';') orelse return known;
    return known or std.mem.indexOf(u8, s[at..end], ",U=1") != null;
}

/// tmux and screen show the text of one terminal in another: no pictures through them.
pub fn wrapped() bool {
    const t = env("TERM");
    return env("TMUX").len > 0 or std.mem.startsWith(u8, t, "tmux") or std.mem.startsWith(u8, t, "screen");
}

pub fn known_name() bool {
    const t = env("TERM"); // it comes along over ssh
    return std.mem.indexOf(u8, t, "ghostty") != null or std.mem.indexOf(u8, t, "kitty") != null or std.mem.eql(u8, env("TERM_PROGRAM"), "ghostty");
}

fn env(name: [*:0]const u8) []const u8 {
    return std.mem.span(libc.getenv(name) orelse return "");
}

pub const Look = struct { width: usize, indent: usize = 0, cell: [2]usize, home: []const u8 = "" };

/// A character's size in pixels. It changes with the font size, so it is asked each time.
pub fn cellSize(fd: libc.fd_t) [2]usize {
    const s = term.size(fd);
    if (s.xpixel < s.cols or s.ypixel < s.rows) return .{ 10, 20 };
    return .{ s.xpixel / s.cols, s.ypixel / s.rows };
}

const max_rows = 10;
const max_cols = 44;
const min_cols = 6;

/// The cells a picture takes: its shape kept, at most twice its size, but not a mere dot.
fn grid(w: usize, h: usize, cell: [2]usize, room: usize) [2]usize {
    const fw: f64 = @floatFromInt(w);
    const fh: f64 = @floatFromInt(h);
    const cw: f64 = @floatFromInt(cell[0]);
    const ch: f64 = @floatFromInt(cell[1]);
    const most: f64 = @floatFromInt(@min(max_cols, room));
    const k = @min(max_rows * ch / fh, most * cw / fw, @max(2, 3 * ch / fh));
    const rows = std.math.clamp(@round(fh * k / ch), 1, max_rows);
    const cols = std.math.clamp(@round(rows * ch / fh * fw / cw), min_cols, most); // as wide as whole rows make it
    return .{ @intFromFloat(cols), @intFromFloat(rows) };
}

pub const Pictures = struct {
    on: bool = false,
    bg: [3]u8 = .{ 0, 0, 0 },
    /// this chat's pictures have the ids first .. first + n: 24 bits, as a colour carries them
    first: u24 = 0,
    n: u24 = 0,

    /// Side by side as the width allows, each in a frame with its path under it. False: too
    /// narrow for that.
    pub fn show(p: *Pictures, gpa: Allocator, io: std.Io, out: *std.Io.Writer, list: []const Picture, k: Look) !bool {
        const room = k.width -| (k.indent + 2);
        if (room < min_cols) return false;
        var ar: std.heap.ArenaAllocator = .init(gpa);
        defer ar.deinit();
        const a = ar.allocator();
        var o: std.ArrayList(u8) = .empty;
        const boxes = try a.alloc(Box, list.len);
        for (list, boxes) |x, *b| {
            const g = grid(x.w, x.h, k.cell, room);
            b.* = .{ .id = p.next(io), .cols = g[0], .rows = g[1], .path = try label(a, x.path, k.home) };
            try transmit(a, &o, b.*, thumb(a, x, .{ g[0] * k.cell[0], g[1] * k.cell[1] }, p.bg) catch |e| switch (e) {
                error.OutOfMemory => return e,
                else => x.bytes, // it opened before: the terminal may try
            });
        }
        var i: usize = 0;
        while (i < boxes.len) {
            var w = k.indent + boxes[i].cols + 2;
            var j = i + 1;
            while (j < boxes.len and w + 1 + boxes[j].cols + 2 <= k.width) : (j += 1) w += 1 + boxes[j].cols + 2;
            try row(a, &o, boxes[i..j], k);
            i = j;
        }
        try out.writeAll(o.items); // in one piece: no sequence is cut in two on its way
        return true;
    }

    fn next(p: *Pictures, io: std.Io) u24 {
        if (p.first == 0) { // other programs number from 1 up: start somewhere else
            var b: [2]u8 = undefined;
            io.random(&b);
            p.first = 0x100000 + @as(u24, std.mem.readInt(u16, &b, .little)) * 0x80;
        }
        defer p.n += 1;
        return p.first + p.n;
    }

    /// Take them all out of the terminal's memory; their frames stay in the text, empty.
    pub fn free(p: *Pictures, out: *std.Io.Writer) !void {
        for (0..p.n) |i| try out.print("\x1b_Ga=d,d=I,q=2,i={d}\x1b\\", .{p.first + i});
        p.first = if (p.n > 0) p.first + p.n else p.first;
        p.n = 0;
    }
};

const Box = struct { id: u24, cols: usize, rows: usize, path: []const u8 };

/// The path in one line, HOME as ~.
fn label(a: Allocator, path: []const u8, home: []const u8) ![]const u8 {
    const in = home.len > 1 and std.mem.startsWith(u8, path, home) and path.len > home.len and std.fs.path.isSep(path[home.len]);
    const s = try std.fmt.allocPrint(a, "{s}{f}", .{ if (in) "~" else "", text.safe(if (in) path[home.len..] else path) });
    for (s) |*c| if (c.* < 0x20) {
        c.* = ' ';
    };
    return s;
}

/// The end of `s` that fits `w` columns: a path says most there.
fn ending(a: Allocator, s: []const u8, w: usize) ![]const u8 {
    if (text.width(s) <= w) return s;
    var i: usize = 0;
    while (i < s.len and text.width(s[i..]) + 1 > w) i = text.next(s, i);
    return std.mem.concat(a, u8, &.{ "…", s[i..] });
}

/// What the terminal gets: a small PNG as it is, else one made for `box` pixels.
fn thumb(a: Allocator, x: Picture, box: [2]usize, bg: [3]u8) ![]const u8 {
    const k = @min(@as(f64, @floatFromInt(box[0])) / @as(f64, @floatFromInt(x.w)), @as(f64, @floatFromInt(box[1])) / @as(f64, @floatFromInt(x.h)));
    if (x.kind == .png and k >= 0.5 and x.bytes.len <= 256 << 10) return x.bytes;
    const rgb = try image.decodeOver(x.bytes, bg);
    defer rgb.deinit();
    return picture.scaled(a, rgb, picture.at(x.w, @min(k, 1)), picture.at(x.h, @min(k, 1)));
}

/// Send a picture and say how many cells it fits in. q=2: no answer, it would be read as keys.
fn transmit(a: Allocator, o: *std.ArrayList(u8), b: Box, png: []const u8) !void {
    const enc = std.base64.standard.Encoder;
    const data = enc.encode(try a.alloc(u8, enc.calcSize(png.len)), png);
    var i: usize = 0;
    while (true) {
        const n = @min(4096, data.len - i);
        const more = @intFromBool(i + n < data.len);
        if (i == 0) try o.print(a, "\x1b_Ga=T,U=1,q=2,f=100,i={d},c={d},r={d},m={d};", .{ b.id, b.cols, b.rows, more }) else try o.print(a, "\x1b_Gq=2,m={d};", .{more});
        try o.appendSlice(a, data[i..][0..n]);
        try o.appendSlice(a, "\x1b\\");
        i += n;
        if (more == 0) return;
    }
}

/// Pictures side by side, standing on one line, and their paths.
fn row(a: Allocator, o: *std.ArrayList(u8), boxes: []const Box, k: Look) !void {
    var tall: usize = 0;
    for (boxes) |b| tall = @max(tall, b.rows);
    var pad: usize = 0; // blanks to come before the next thing on the line
    for (0..tall + 2) |y| {
        pad = k.indent;
        for (boxes) |b| {
            const top = tall - b.rows;
            if (y < top) {
                pad += b.cols + 3;
                continue;
            }
            try o.appendNTimes(a, ' ', pad);
            pad = 1;
            if (y == top or y == tall + 1) {
                try o.appendSlice(a, if (y == top) theme.dim ++ "╭" else theme.dim ++ "╰");
                for (0..b.cols) |_| try o.appendSlice(a, "─");
                try o.appendSlice(a, if (y == top) "╮" ++ theme.reset else "╯" ++ theme.reset);
            } else {
                // each cell says where in the picture it is: a line that is wrapped later still shows its part
                try o.print(a, theme.dim ++ "│\x1b[0;38;2;{d};{d};{d}m", .{ b.id >> 16, b.id >> 8 & 255, b.id & 255 });
                for (0..b.cols) |x| try o.print(a, "\u{10eeee}{u}{u}", .{ marks[y - top - 1], marks[x] });
                try o.appendSlice(a, theme.off_dim ++ "│" ++ theme.reset);
            }
        }
        try o.append(a, '\n');
    }
    pad = k.indent;
    var x: usize = k.indent;
    for (boxes, 1..) |b, n| {
        const s = try ending(a, b.path, if (n == boxes.len) k.width - x else b.cols + 2);
        x += b.cols + 3;
        try o.appendNTimes(a, ' ', pad);
        try o.print(a, theme.dim ++ "{s}" ++ theme.reset, .{s});
        pad = b.cols + 3 -| text.width(s);
    }
    try o.append(a, '\n');
}

/// The marks that number rows and columns, from 0: the start of
/// https://sw.kovidgoyal.net/kitty/_downloads/f0a0de9ec8d9ff4456206db8e0814937/rowcolumn-diacritics.txt
pub const marks = [_]u21{
    0x0305, 0x030d, 0x030e, 0x0310, 0x0312, 0x033d, 0x033e, 0x033f, 0x0346, 0x034a, 0x034b, 0x034c,
    0x0350, 0x0351, 0x0352, 0x0357, 0x035b, 0x0363, 0x0364, 0x0365, 0x0366, 0x0367, 0x0368, 0x0369,
    0x036a, 0x036b, 0x036c, 0x036d, 0x036e, 0x036f, 0x0483, 0x0484, 0x0485, 0x0486, 0x0487, 0x0592,
    0x0593, 0x0594, 0x0595, 0x0597, 0x0598, 0x0599, 0x059c, 0x059d,
};

comptime {
    std.debug.assert(marks.len == max_cols and max_rows <= max_cols);
}

test {
    _ = @import("pictures_test.zig");
}
