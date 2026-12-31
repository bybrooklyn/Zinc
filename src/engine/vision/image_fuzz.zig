//! Fuzz targets for pictures (PNG, JPEG, WebP): the decoder (Wuffs, C), EXIF, the resize for the
//! vision encoder, and the smaller copy that is sent to a provider.
const std = @import("std");
const fuzz = @import("../../tests/broken_input/fuzz.zig");
const image = @import("image.zig");
const exif = @import("exif.zig");
const picture = @import("../../agent_tools/files/picture.zig");

const jpg = @embedFile("testdata/grad16.jpg");
/// The same with EXIF that turns it (orientation 6), in either byte order.
fn turned(comptime order: []const u8, comptime v: []const u8) []const u8 {
    return comptime blk: {
        const le = order[0] == 'I';
        const tiff = order ++ (if (le) "\x2a\x00\x08\x00\x00\x00\x01\x00\x12\x01\x03\x00\x01\x00\x00\x00" else "\x00\x2a\x00\x00\x00\x08\x00\x01\x01\x12\x00\x03\x00\x00\x00\x01") ++ v ++ "\x00\x00\x00\x00";
        const n = tiff.len + 8;
        break :blk jpg[0..2] ++ "\xff\xe1" ++ [2]u8{ n >> 8, n & 0xff } ++ "Exif\x00\x00" ++ tiff ++ jpg[2..];
    };
}

const words = [_][]const u8{ "IHDR", "IDAT", "IEND", "PLTE", "tRNS", "eXIf", "acTL", "\xff\xd8", "\xff\xd9", "\xff\xe1", "\xff\xda", "\xff\xc0", "\xff\xc2", "\xff\xc4", "\xff\xdd", "RIFF", "WEBP", "VP8 ", "VP8L", "VP8X", "EXIF", "Exif\x00\x00", "II*\x00", "MM\x00*", "\x00\x00\x00\x00", "\xff\xff\xff\xff", "\x7f\xff\xff\xff", "\x00\x00\x20\x00" };

fn one(_: void, gpa: std.mem.Allocator, in: []const u8) !void {
    const o = exif.orientation(in);
    if (o < 1 or o > 8) return error.Invariant;
    _ = picture.kindOf(in);
    const size = image.size(in) catch null;
    const rgb = image.decode(in) catch return;
    defer rgb.deinit();
    // what the header says is what comes, or the prompt has room for another picture
    if (size == null or size.?[0] != rgb.h or size.?[1] != rgb.w) return error.Invariant;
    if (rgb.w * rgb.h > image.max_area or rgb.pixels.len != rgb.w * rgb.h * 3) return error.Invariant;
    if (image.decodeOver(in, .{ 1, 2, 3 })) |x| x.deinit() else |_| return error.Invariant;
    var out: std.ArrayList(f32) = .empty;
    defer out.deinit(gpa);
    if (rgb.w * rgb.h <= 256 * 256) if (image.patches(gpa, rgb.pixels, rgb.h, rgb.w, image.min_pixels, &out)) |g| {
        if (out.items.len != g[0] * g[1] * 3 * 16 * 16) return error.Invariant;
    } else |_| {};
    switch (picture.open("a.png", in)) {
        .no => {},
        .ok => |p| if (p.w * p.h <= 256 * 256) {
            var ar: std.heap.ArenaAllocator = .init(gpa);
            defer ar.deinit();
            const small = try picture.scaled(ar.allocator(), rgb, picture.at(rgb.w, 0.7), picture.at(rgb.h, 0.7));
            const again = image.decode(small) catch return error.Invariant; // our own PNG
            again.deinit();
        },
    }
}

test "fuzz: pictures" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const seeds = [_][]const u8{
        jpg,
        @embedFile("testdata/grad16.webp"),
        @embedFile("testdata/alpha.webp"),
        turned("II", "\x06\x00\x00\x00"),
        turned("MM", "\x00\x06\x00\x00"),
        try picture.sample(ar.allocator(), 40, 30),
    };
    try fuzz.run("picture", &seeds, .{ .iters = 400, .words = &words, .cap = 256 << 20 }, {}, one);
}
