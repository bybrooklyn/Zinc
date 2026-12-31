//! The turn a camera notes beside its pixels (EXIF orientation): a phone's portrait photo is stored
//! lying down. The reference (transformers' load_image: ImageOps.exif_transpose) turns the picture
//! first; without that the model reads it sideways. JPEG, PNG and WebP keep the same TIFF block.
const std = @import("std");

/// 1 to 8 as EXIF numbers them; 1 (as stored) when there is none or it cannot be read.
pub fn orientation(b: []const u8) u8 {
    @setRuntimeSafety(true);
    const t = block(b) orelse return 1;
    return tiff(t) orelse 1;
}

/// The TIFF block of a JPEG's APP1, a PNG's eXIf chunk or a WebP's EXIF chunk.
fn block(b: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, b, "\xff\xd8")) {
        var i: usize = 2;
        while (i + 4 <= b.len and b[i] == 0xff) {
            const m = b[i + 1];
            if (m == 0xff) { // (a fill byte)
                i += 1;
                continue;
            }
            if (m == 0xda or m == 0xd9) return null; // the picture itself
            const n = std.mem.readInt(u16, b[i + 2 ..][0..2], .big);
            if (n < 2 or i + 2 + n > b.len) return null;
            const d = b[i + 4 .. i + 2 + n];
            if (m == 0xe1 and std.mem.startsWith(u8, d, "Exif\x00\x00")) return d[6..];
            i += 2 + @as(usize, n);
        }
        return null;
    }
    if (std.mem.startsWith(u8, b, "\x89PNG\r\n\x1a\n")) {
        var i: usize = 8;
        while (i + 12 <= b.len) {
            const n: usize = std.mem.readInt(u32, b[i..][0..4], .big);
            if (n > b.len - i - 12) return null;
            if (std.mem.eql(u8, b[i + 4 ..][0..4], "eXIf")) return b[i + 8 ..][0..n];
            i += 12 + n;
        }
        return null;
    }
    if (b.len >= 12 and std.mem.eql(u8, b[0..4], "RIFF") and std.mem.eql(u8, b[8..12], "WEBP")) {
        var i: usize = 12;
        while (i + 8 <= b.len) {
            const n: usize = std.mem.readInt(u32, b[i + 4 ..][0..4], .little);
            if (n > b.len - i - 8) return null;
            const d = b[i + 8 ..][0..n];
            if (std.mem.eql(u8, b[i..][0..4], "EXIF")) return if (std.mem.startsWith(u8, d, "Exif\x00\x00")) d[6..] else d;
            i += 8 + n + (n & 1);
        }
    }
    return null;
}

/// Tag 0x0112 (a SHORT) of the block's first directory.
fn tiff(t: []const u8) ?u8 {
    if (t.len < 8) return null;
    const e: std.builtin.Endian = if (std.mem.startsWith(u8, t, "II*\x00")) .little else if (std.mem.startsWith(u8, t, "MM\x00*")) .big else return null;
    const at: usize = std.mem.readInt(u32, t[4..8], e);
    if (at > t.len -| 2) return null;
    const n: usize = std.mem.readInt(u16, t[at..][0..2], e);
    for (0..n) |k| {
        const p = at + 2 + 12 * k;
        if (p + 12 > t.len) return null;
        if (std.mem.readInt(u16, t[p..][0..2], e) != 0x0112) continue;
        const v = std.mem.readInt(u16, t[p + 8 ..][0..2], e);
        return if (std.mem.readInt(u16, t[p + 2 ..][0..2], e) == 3 and v >= 1 and v <= 8) @intCast(v) else null;
    }
    return null;
}

/// Whether the turned picture's sides swap.
pub fn swaps(o: u8) bool {
    return o >= 5;
}

/// `src` (w x h, three bytes a pixel) as it is to be seen, into `dst` (h x w where the sides swap).
pub fn turn(o: u8, src: []const u8, w: usize, h: usize, dst: []u8) void {
    std.debug.assert(src.len == 3 * w * h and dst.len == src.len);
    const tw = if (swaps(o)) h else w;
    const th = if (swaps(o)) w else h;
    for (0..th) |y| for (0..tw) |x| {
        const sx, const sy = switch (o) {
            2 => .{ w - 1 - x, y },
            3 => .{ w - 1 - x, h - 1 - y },
            4 => .{ x, h - 1 - y },
            5 => .{ y, x },
            6 => .{ y, h - 1 - x },
            7 => .{ w - 1 - y, h - 1 - x },
            8 => .{ w - 1 - y, x },
            else => .{ x, y },
        };
        dst[3 * (y * tw + x) ..][0..3].* = src[3 * (sy * w + sx) ..][0..3].*;
    };
}

const t_ = std.testing;

test "exif: the eight turns, as PIL's exif_transpose gives them" {
    // 3 x 2: a b c / d e f
    const want = [8][]const u8{ "abcdef", "cbafed", "fedcba", "defabc", "adbecf", "daebfc", "fcebda", "cfbead" };
    var src: [18]u8 = undefined;
    for ("abcdef", 0..) |c, i| @memset(src[3 * i ..][0..3], c);
    for (want, 1..) |s, o| {
        var dst: [18]u8 = undefined;
        turn(@intCast(o), &src, 3, 2, &dst);
        for (s, 0..) |c, i| try t_.expectEqualSlices(u8, &@as([3]u8, @splat(c)), dst[3 * i ..][0..3]);
    }
}

/// A TIFF block with an entry before the orientation.
fn testTiff(e: std.builtin.Endian, o: u16) [34]u8 {
    var b: [34]u8 = @splat(0);
    b[0..4].* = if (e == .little) "II*\x00".* else "MM\x00*".*;
    std.mem.writeInt(u32, b[4..8], 8, e);
    std.mem.writeInt(u16, b[8..10], 2, e);
    for ([_][2]u16{ .{ 0x0100, 640 }, .{ 0x0112, o } }, 0..) |x, k| {
        const p = b[10 + 12 * k ..];
        std.mem.writeInt(u16, p[0..2], x[0], e);
        std.mem.writeInt(u16, p[2..4], 3, e);
        std.mem.writeInt(u32, p[4..8], 1, e);
        std.mem.writeInt(u16, p[8..10], x[1], e);
    }
    return b;
}

test "exif: found in JPEG, PNG and WebP, either byte order; damaged or missing is as stored" {
    const a = t_.allocator;
    for ([_]std.builtin.Endian{ .little, .big }) |e| for (0..10) |o| {
        const x = testTiff(e, @intCast(o));
        const want: u8 = if (o >= 1 and o <= 8) @intCast(o) else 1;
        const jpg = try std.mem.concat(a, u8, &.{ "\xff\xd8\xff\xe0\x00\x04ab\xff\xff\xe1\x00\x2aExif\x00\x00", &x, "\xff\xda\x00\x02" });
        defer a.free(jpg);
        const png = try std.mem.concat(a, u8, &.{ "\x89PNG\r\n\x1a\n\x00\x00\x00\x02IHDRab\x00\x00\x00\x00\x00\x00\x00\x22eXIf", &x, "\x00\x00\x00\x00" });
        defer a.free(png);
        const webp = try std.mem.concat(a, u8, &.{ "RIFF\x00\x00\x00\x00WEBPVP8L\x01\x00\x00\x00a\x00EXIF\x22\x00\x00\x00", &x });
        defer a.free(webp);
        for ([_][]const u8{ jpg, png, webp }) |b| {
            try t_.expectEqual(want, orientation(b));
            for (0..b.len - 24) |n| _ = orientation(b[0..n]); // cut anywhere: no read past the end
        }
    };
    try t_.expectEqual(@as(u8, 1), orientation("\xff\xd8\xff\xda\x00\x02\xff\xe1"));
    try t_.expectEqual(@as(u8, 1), orientation(""));
}
