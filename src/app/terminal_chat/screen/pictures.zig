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

pub const Look = struct { width: usize, indent: usize = 0, cell: [2]usize, home: []const u8 = "", rows: usize = max_rows };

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

/// The cells a picture takes when it is shown whole: as large as `room` columns and
/// `rows` rows allow, its shape kept, and no more marks than a cell can name.
pub fn bigGrid(w: usize, h: usize, cell: [2]usize, room: usize, rows: usize) [2]usize {
    if (w == 0 or h == 0 or room == 0 or rows == 0 or cell[0] == 0 or cell[1] == 0) return .{ 0, 0 };
    const fw: f64 = @floatFromInt(w);
    const fh: f64 = @floatFromInt(h);
    const cw: f64 = @floatFromInt(cell[0]);
    const ch: f64 = @floatFromInt(cell[1]);
    const most_c: f64 = @floatFromInt(@min(room, marks.len));
    const most_r: f64 = @floatFromInt(@min(rows, marks.len));
    const k = @min(most_c * cw / fw, most_r * ch / fh);
    const cols = std.math.clamp(@round(fw * k / cw), 1, most_c);
    const rows_got = std.math.clamp(@round(fh * k / ch), 1, most_r);
    return .{ @intFromFloat(cols), @intFromFloat(rows_got) };
}

pub const Pictures = struct {
    on: bool = false,
    bg: [3]u8 = .{ 0, 0, 0 },
    /// this chat's pictures have the ids first .. first + n: 24 bits, as a colour carries them
    first: u24 = 0,
    n: u24 = 0,
    /// Kept so a clicked picture can be sent again, larger (composer/mouse.zig). The
    /// oldest go once they take too much room; a click on one of those does nothing.
    saved: std.ArrayList(Saved) = .empty,
    saved_bytes: usize = 0,
    gpa: Allocator = undefined,

    pub const Saved = struct { id: u24, pic: Picture, cols: usize, rows: usize };
    const max_saved = 48 << 20;

    fn keep(p: *Pictures, gpa: Allocator, id: u24, x: Picture, cols: usize, rows: usize, path: []const u8) !void {
        p.gpa = gpa;
        const bytes = try gpa.dupe(u8, x.bytes);
        errdefer gpa.free(bytes);
        const own_path = try gpa.dupe(u8, path);
        errdefer gpa.free(own_path);
        try p.saved.append(gpa, .{ .id = id, .pic = .{ .path = own_path, .bytes = bytes, .kind = x.kind, .w = x.w, .h = x.h }, .cols = cols, .rows = rows });
        p.saved_bytes += bytes.len + own_path.len;
        while (p.saved_bytes > max_saved and p.saved.items.len > 1) {
            const old = p.saved.orderedRemove(0);
            p.saved_bytes -= old.pic.bytes.len + old.pic.path.len;
            gpa.free(old.pic.bytes);
            gpa.free(old.pic.path);
        }
    }

    /// The kept copy of the picture with this id, if it is still kept.
    pub fn find(p: *Pictures, id: u24) ?*const Saved {
        for (p.saved.items) |*x| if (x.id == id) return x;
        return null;
    }

    /// Let go of every kept copy. The caller passes the allocator `show` got.
    pub fn done(p: *Pictures, gpa: Allocator) void {
        for (p.saved.items) |x| {
            gpa.free(x.pic.bytes);
            gpa.free(x.pic.path);
        }
        p.saved.deinit(gpa);
        p.saved = .empty;
        p.saved_bytes = 0;
    }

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
            p.keep(gpa, b.id, x, g[0], g[1], b.path) catch {}; // (a copy kept for enlarging; the showing itself does not wait on it)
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

    /// One picture, as large as `k` allows, under a new id: the small one keeps its own.
    /// What it returns is the id the large one's cells carry.
    pub fn showBig(p: *Pictures, gpa: Allocator, io: std.Io, out: *std.Io.Writer, x: Picture, k: Look) !u24 {
        const room = k.width -| (k.indent + 2);
        if (room < min_cols or k.rows == 0) return error.NoRoom;
        var ar: std.heap.ArenaAllocator = .init(gpa);
        defer ar.deinit();
        const a = ar.allocator();
        const g = bigGrid(x.w, x.h, k.cell, room, k.rows);
        if (g[0] == 0 or g[1] == 0) return error.NoRoom;
        const b = Box{ .id = p.next(io), .cols = g[0], .rows = g[1], .path = try label(a, x.path, k.home) };
        var o: std.ArrayList(u8) = .empty;
        try transmit(a, &o, b, thumb(a, x, .{ g[0] * k.cell[0], g[1] * k.cell[1] }, p.bg) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => x.bytes,
        });
        try row(a, &o, &.{b}, k);
        try out.writeAll(o.items);
        return b.id;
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

/// The marks that number rows and columns, from 0: kitty's list, whole (297, as a wide or tall window may need)
/// https://sw.kovidgoyal.net/kitty/_downloads/f0a0de9ec8d9ff4456206db8e0814937/rowcolumn-diacritics.txt
pub const marks = [_]u21{
    0x0305,  0x030d,  0x030e,  0x0310,  0x0312,  0x033d,  0x033e,  0x033f,  0x0346,  0x034a,  0x034b,  0x034c,
    0x0350,  0x0351,  0x0352,  0x0357,  0x035b,  0x0363,  0x0364,  0x0365,  0x0366,  0x0367,  0x0368,  0x0369,
    0x036a,  0x036b,  0x036c,  0x036d,  0x036e,  0x036f,  0x0483,  0x0484,  0x0485,  0x0486,  0x0487,  0x0592,
    0x0593,  0x0594,  0x0595,  0x0597,  0x0598,  0x0599,  0x059c,  0x059d,  0x059e,  0x059f,  0x05a0,  0x05a1,
    0x05a8,  0x05a9,  0x05ab,  0x05ac,  0x05af,  0x05c4,  0x0610,  0x0611,  0x0612,  0x0613,  0x0614,  0x0615,
    0x0616,  0x0617,  0x0657,  0x0658,  0x0659,  0x065a,  0x065b,  0x065d,  0x065e,  0x06d6,  0x06d7,  0x06d8,
    0x06d9,  0x06da,  0x06db,  0x06dc,  0x06df,  0x06e0,  0x06e1,  0x06e2,  0x06e4,  0x06e7,  0x06e8,  0x06eb,
    0x06ec,  0x0730,  0x0732,  0x0733,  0x0735,  0x0736,  0x073a,  0x073d,  0x073f,  0x0740,  0x0741,  0x0743,
    0x0745,  0x0747,  0x0749,  0x074a,  0x07eb,  0x07ec,  0x07ed,  0x07ee,  0x07ef,  0x07f0,  0x07f1,  0x07f3,
    0x0816,  0x0817,  0x0818,  0x0819,  0x081b,  0x081c,  0x081d,  0x081e,  0x081f,  0x0820,  0x0821,  0x0822,
    0x0823,  0x0825,  0x0826,  0x0827,  0x0829,  0x082a,  0x082b,  0x082c,  0x082d,  0x0951,  0x0953,  0x0954,
    0x0f82,  0x0f83,  0x0f86,  0x0f87,  0x135d,  0x135e,  0x135f,  0x17dd,  0x193a,  0x1a17,  0x1a75,  0x1a76,
    0x1a77,  0x1a78,  0x1a79,  0x1a7a,  0x1a7b,  0x1a7c,  0x1b6b,  0x1b6d,  0x1b6e,  0x1b6f,  0x1b70,  0x1b71,
    0x1b72,  0x1b73,  0x1cd0,  0x1cd1,  0x1cd2,  0x1cda,  0x1cdb,  0x1ce0,  0x1dc0,  0x1dc1,  0x1dc3,  0x1dc4,
    0x1dc5,  0x1dc6,  0x1dc7,  0x1dc8,  0x1dc9,  0x1dcb,  0x1dcc,  0x1dd1,  0x1dd2,  0x1dd3,  0x1dd4,  0x1dd5,
    0x1dd6,  0x1dd7,  0x1dd8,  0x1dd9,  0x1dda,  0x1ddb,  0x1ddc,  0x1ddd,  0x1dde,  0x1ddf,  0x1de0,  0x1de1,
    0x1de2,  0x1de3,  0x1de4,  0x1de5,  0x1de6,  0x1dfe,  0x20d0,  0x20d1,  0x20d4,  0x20d5,  0x20d6,  0x20d7,
    0x20db,  0x20dc,  0x20e1,  0x20e7,  0x20e9,  0x20f0,  0x2cef,  0x2cf0,  0x2cf1,  0x2de0,  0x2de1,  0x2de2,
    0x2de3,  0x2de4,  0x2de5,  0x2de6,  0x2de7,  0x2de8,  0x2de9,  0x2dea,  0x2deb,  0x2dec,  0x2ded,  0x2dee,
    0x2def,  0x2df0,  0x2df1,  0x2df2,  0x2df3,  0x2df4,  0x2df5,  0x2df6,  0x2df7,  0x2df8,  0x2df9,  0x2dfa,
    0x2dfb,  0x2dfc,  0x2dfd,  0x2dfe,  0x2dff,  0xa66f,  0xa67c,  0xa67d,  0xa6f0,  0xa6f1,  0xa8e0,  0xa8e1,
    0xa8e2,  0xa8e3,  0xa8e4,  0xa8e5,  0xa8e6,  0xa8e7,  0xa8e8,  0xa8e9,  0xa8ea,  0xa8eb,  0xa8ec,  0xa8ed,
    0xa8ee,  0xa8ef,  0xa8f0,  0xa8f1,  0xaab0,  0xaab2,  0xaab3,  0xaab7,  0xaab8,  0xaabe,  0xaabf,  0xaac1,
    0xfe20,  0xfe21,  0xfe22,  0xfe23,  0xfe24,  0xfe25,  0xfe26,  0x10a0f, 0x10a38, 0x1d185, 0x1d186, 0x1d187,
    0x1d188, 0x1d189, 0x1d1aa, 0x1d1ab, 0x1d1ac, 0x1d1ad, 0x1d242, 0x1d243, 0x1d244,
};

comptime {
    std.debug.assert(max_cols <= marks.len and max_rows <= marks.len);
}

test {
    _ = @import("pictures_test.zig");
}
