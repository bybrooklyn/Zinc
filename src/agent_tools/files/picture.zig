//! A picture file: whether it can be read, and a copy of it that is small enough to send.
const std = @import("std");
const image = @import("../../engine/vision/image.zig");
const resize = @import("../../engine/vision/resize.zig");
const Allocator = std.mem.Allocator;

pub const Kind = enum {
    png,
    jpeg,
    webp,

    pub fn mime(k: Kind) []const u8 {
        return switch (k) {
            inline else => |x| "image/" ++ @tagName(x),
        };
    }
};

/// By the first bytes: a name proves nothing.
pub fn kindOf(b: []const u8) ?Kind {
    if (std.mem.startsWith(u8, b, "\x89PNG\r\n\x1a\n")) return .png;
    if (std.mem.startsWith(u8, b, "\xff\xd8\xff")) return .jpeg;
    if (b.len >= 12 and std.mem.eql(u8, b[0..4], "RIFF") and std.mem.eql(u8, b[8..12], "WEBP")) return .webp;
    return null;
}

/// Whether a path ends like one of these.
pub fn named(path: []const u8) bool {
    for ([_][]const u8{ ".png", ".jpg", ".jpeg", ".webp" }) |x| if (std.ascii.endsWithIgnoreCase(path, x)) return true;
    return false;
}

pub const max_file = 64 << 20;

pub const Picture = struct {
    path: []const u8,
    bytes: []const u8,
    kind: Kind,
    w: usize,
    h: usize,

    /// "1200×800, 84 KB"
    pub fn facts(p: Picture, buf: *[64]u8) []const u8 {
        return std.fmt.bufPrint(buf, "{d}×{d}, {d} KB", .{ p.w, p.h, (p.bytes.len + 1023) >> 10 }) catch unreachable;
    }
};

pub const Opened = union(enum) { ok: Picture, no: []const u8 };

/// Decoded once here, so that a broken one is refused now: in the chat it would fail every
/// request from then on. `no`: what is wrong, to follow the name.
pub fn open(path: []const u8, bytes: []const u8) Opened {
    if (bytes.len == 0) return .{ .no = "is empty" };
    const kind = kindOf(bytes) orelse return .{ .no = "is not a PNG, JPEG or WebP" };
    if (bytes.len > max_file) return .{ .no = too_big };
    const rgb = image.decode(bytes) catch |e| return .{ .no = switch (e) {
        error.ImageTooLarge => std.fmt.comptimePrint("is too large: at most {d} pixels a side, {d} million in all", .{ image.max_dim, image.max_area / 1_000_000 }),
        error.OutOfMemory => "does not fit in the free memory",
        error.BadImage => "is damaged",
    } };
    defer rgb.deinit();
    _ = image.smartResize(rgb.h, rgb.w, image.max_pixels) catch return .{ .no = "is too long and thin" };
    return .{ .ok = .{ .path = path, .bytes = bytes, .kind = kind, .w = rgb.w, .h = rgb.h } };
}

pub const too_big = std.fmt.comptimePrint("is too large: at most {d} MB", .{max_file >> 20});

/// A whole request may hold 16 MiB, and a chat sends its pictures again each time.
pub const max_send = 2 << 20;

/// A provider refuses a chat of more than 20 pictures if one of them has a longer side.
pub const max_side = 3000;

pub const Sent = struct { mime: []const u8, b64: []const u8 };

/// The file as it is, or a smaller PNG of it: within max_side and max_send.
pub fn send(a: Allocator, p: Picture) !Sent {
    var s: Sent = .{ .mime = p.kind.mime(), .b64 = "" };
    var bytes = p.bytes;
    const side = @max(p.w, p.h);
    if (side > max_side or bytes.len > max_send) {
        const rgb = try image.decode(p.bytes);
        defer rgb.deinit();
        const all: f64 = @floatFromInt(rgb.w * rgb.h);
        const fit = @min(1, @as(f64, max_side) / @as(f64, @floatFromInt(side)));
        var area = all * fit * fit;
        if (bytes.len > max_send) area = @min(area, 2 << 20);
        while (true) : (area *= 0.85 * @as(f64, max_send) / @as(f64, @floatFromInt(bytes.len))) {
            const k = @sqrt(area / all);
            bytes = try scaled(a, rgb, at(rgb.w, k), at(rgb.h, k));
            if (bytes.len <= max_send) break;
        }
        s.mime = Kind.png.mime();
    }
    const enc = std.base64.standard.Encoder;
    const b64 = try a.alloc(u8, enc.calcSize(bytes.len));
    s.b64 = enc.encode(b64, bytes);
    return s;
}

/// `n` pixels, `k` times as many.
pub fn at(n: usize, k: f64) usize {
    return @max(1, @as(usize, @intFromFloat(@round(@as(f64, @floatFromInt(n)) * k))));
}

/// The picture at `w` x `h`, as a PNG.
pub fn scaled(a: Allocator, rgb: image.Rgb, w: usize, h: usize) ![]const u8 {
    const planes = try resize.resize(a, rgb.pixels, rgb.h, rgb.w, h, w);
    defer a.free(planes);
    return png(a, planes, w, h);
}

/// Red, green and blue planes as a PNG; each pixel as its difference to the ones around it
/// (Paeth), which packs photos and screens alike.
pub fn png(a: Allocator, planes: []const u8, w: usize, h: usize) ![]const u8 {
    var z: std.Io.Writer.Allocating = try .initCapacity(a, 1 << 16);
    defer z.deinit();
    const window = try a.alloc(u8, std.compress.flate.max_window_len);
    defer a.free(window);
    var c = try std.compress.flate.Compress.init(&z.writer, window, .zlib, .level_4);
    const row = try a.alloc(u8, 1 + 3 * w);
    defer a.free(row);
    row[0] = 4;
    for (0..h) |y| {
        for (0..3) |ch| {
            const p = planes[ch * h * w ..];
            for (0..w) |x| {
                const i = y * w + x;
                const l: i32 = if (x > 0) p[i - 1] else 0;
                const u: i32 = if (y > 0) p[i - w] else 0;
                const ul: i32 = if (x > 0 and y > 0) p[i - w - 1] else 0;
                const dl = @abs(u - ul);
                const du = @abs(l - ul);
                const dul = @abs(l + u - 2 * ul);
                const near: u8 = @intCast(if (dl <= du and dl <= dul) l else if (du <= dul) u else ul);
                row[1 + 3 * x + ch] = p[i] -% near;
            }
        }
        try c.writer.writeAll(row);
    }
    try c.finish();

    var out: std.Io.Writer.Allocating = try .initCapacity(a, z.written().len + 64);
    errdefer out.deinit();
    const o = &out.writer;
    try o.writeAll("\x89PNG\r\n\x1a\n");
    var head: [13]u8 = undefined;
    std.mem.writeInt(u32, head[0..4], @intCast(w), .big);
    std.mem.writeInt(u32, head[4..8], @intCast(h), .big);
    head[8..].* = .{ 8, 2, 0, 0, 0 }; // 8-bit RGB
    for ([_][2][]const u8{ .{ "IHDR", &head }, .{ "IDAT", z.written() }, .{ "IEND", "" } }) |x| {
        try o.writeInt(u32, @intCast(x[1].len), .big);
        try o.writeAll(x[0]);
        try o.writeAll(x[1]);
        var crc: std.hash.Crc32 = .init();
        crc.update(x[0]);
        crc.update(x[1]);
        try o.writeInt(u32, crc.final(), .big);
    }
    return out.toOwnedSlice();
}

/// A picture for tests: a slope with some noise in it, so that it does not pack to nothing.
pub fn sample(a: Allocator, w: usize, h: usize) ![]const u8 {
    if (!@import("builtin").is_test) @compileError("for tests");
    const p = try a.alloc(u8, 3 * w * h);
    defer a.free(p);
    var rng: std.Random.DefaultPrng = .init(1);
    for (p, 0..) |*b, i| b.* = @truncate(i % (w * h) / w / 4 + rng.random().uintLessThan(u8, 40));
    return png(a, p, w, h);
}

test "picture: a PNG we write reads back pixel for pixel" {
    const a = std.testing.allocator;
    for ([_][2]usize{ .{ 1, 1 }, .{ 7, 3 }, .{ 300, 200 } }) |d| {
        const p = try a.alloc(u8, 3 * d[0] * d[1]);
        defer a.free(p);
        var rng: std.Random.DefaultPrng = .init(d[0]);
        rng.random().bytes(p);
        const b = try png(a, p, d[0], d[1]);
        defer a.free(b);
        const got = try image.decode(b);
        defer got.deinit();
        try std.testing.expectEqual(d, .{ got.w, got.h });
        for (0..d[0] * d[1]) |i| for (0..3) |c| try std.testing.expectEqual(p[c * d[0] * d[1] + i], got.pixels[i * 3 + c]);
    }
}

test "picture: what can be opened, and why not" {
    const a = std.testing.allocator;
    const jpg = @embedFile("../../engine/vision/testdata/grad16.jpg");
    const webp = @embedFile("../../engine/vision/testdata/grad16.webp");
    try std.testing.expectEqual(Kind.jpeg, open("a.jpg", jpg).ok.kind);
    try std.testing.expectEqual(Kind.webp, open("a.png", webp).ok.kind); // its bytes say so
    try std.testing.expectEqualStrings("is empty", open("a.png", "").no);
    try std.testing.expectEqualStrings("is not a PNG, JPEG or WebP", open("a.png", "GIF89a").no);
    try std.testing.expectEqualStrings("is damaged", open("a.jpg", jpg[0..200]).no);
    var huge = jpg.*;
    const sof = std.mem.indexOf(u8, &huge, "\xff\xc0").?;
    std.mem.writeInt(u16, huge[sof + 5 ..][0..2], 9000, .big);
    try std.testing.expectEqualStrings("is too large: at most 8192 pixels a side, 16 million in all", open("a.jpg", &huge).no);
    const thin = try sample(a, 1000, 2);
    defer a.free(thin);
    try std.testing.expectEqualStrings("is too long and thin", open("a.png", thin).no);
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("16×16, 1 KB", open("a.jpg", jpg).ok.facts(&b));
}

test "picture: a small file is sent as it is, a big one as a smaller PNG" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const dec = std.base64.standard.Decoder;
    const jpg = @embedFile("../../engine/vision/testdata/grad16.jpg");
    const s = try send(a, open("a.jpg", jpg).ok);
    try std.testing.expectEqualStrings("image/jpeg", s.mime);
    const back = try a.alloc(u8, try dec.calcSizeForSlice(s.b64));
    try dec.decode(back, s.b64);
    try std.testing.expectEqualSlices(u8, jpg, back);

    const big = open("b.png", try sample(a, 1600, 1000)).ok;
    try std.testing.expect(big.bytes.len > max_send);
    const t = try send(a, big);
    try std.testing.expectEqualStrings("image/png", t.mime);
    const less = try a.alloc(u8, try dec.calcSizeForSlice(t.b64));
    try dec.decode(less, t.b64);
    try std.testing.expect(less.len <= max_send and less.len > max_send / 3);
    const seen = open("b.png", less).ok;
    try std.testing.expectApproxEqAbs(@as(f64, 1.6), @as(f64, @floatFromInt(seen.w)) / @as(f64, @floatFromInt(seen.h)), 0.01);
}

test "picture: a side over max_side is made max_side, however small the file" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const dec = std.base64.standard.Decoder;
    const wide = open("w.png", try sample(a, 3001, 30)).ok;
    try std.testing.expect(wide.bytes.len <= max_send);
    const s = try send(a, wide);
    try std.testing.expectEqualStrings("image/png", s.mime);
    const back = try a.alloc(u8, try dec.calcSizeForSlice(s.b64));
    try dec.decode(back, s.b64);
    const seen = open("w.png", back).ok;
    try std.testing.expectEqual([2]usize{ 3000, 30 }, [2]usize{ seen.w, seen.h });
}
