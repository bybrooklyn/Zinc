//! pictures.zig: the bytes a terminal gets.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const picture = @import("../../../agent_tools/files/picture.zig");
const pictures = @import("pictures.zig");
const Dock = @import("dock.zig").Dock;
const Picture = picture.Picture;
const testing = std.testing;
const io = testing.io;
const noise = @embedFile("../../../engine/vision/testdata/noise16.png");
const cell = [2]usize{ 10, 20 };

fn drawn(a: std.mem.Allocator, p: *pictures.Pictures, list: []const Picture, k: pictures.Look) !?[]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    return if (try p.show(a, io, &out.writer, list, k)) out.written() else null;
}

/// What a person sees: a "#" for each cell of a picture.
fn seen(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (std.mem.startsWith(u8, s[i..], "\x1b_")) {
            i = std.mem.indexOfPos(u8, s, i, "\x1b\\").? + 2;
        } else if (s[i] == 0x1b) {
            i = std.mem.indexOfScalarPos(u8, s, i, 'm').? + 1;
        } else if (std.mem.startsWith(u8, s[i..], "\u{10eeee}")) {
            try o.append(a, '#');
            i += 4;
            for (0..2) |_| i += try std.unicode.utf8ByteSequenceLength(s[i]);
        } else {
            try o.append(a, s[i]);
            i += 1;
        }
    }
    return o.items;
}

test "pictures: one picture, byte for byte" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var p: pictures.Pictures = .{ .first = 0x010203 };
    const got = (try drawn(a, &p, &.{picture.open("/home/u/x/n.png", noise).ok}, .{ .width = 60, .indent = 2, .cell = cell, .home = "/home/u" })).?;
    const enc = std.base64.standard.Encoder;
    const data = enc.encode(try a.alloc(u8, enc.calcSize(noise.len)), noise);
    const g = "\u{10eeee}";
    const ink = "\x1b[0;38;2;1;2;3m";
    const want = try std.mem.concat(a, u8, &.{
        "\x1b_Ga=T,U=1,q=2,f=100,i=66051,c=6,r=3,m=0;", data,
        "\x1b\\",
        "  \x1b[2m╭──────╮\x1b[0m\n",
        "  \x1b[2m│" ++ ink ++ g ++ "\u{305}\u{305}" ++ g ++ "\u{305}\u{30d}" ++ g ++ "\u{305}\u{30e}" ++ g ++ "\u{305}\u{310}" ++ g ++ "\u{305}\u{312}" ++ g ++ "\u{305}\u{33d}" ++ "\x1b[0;2m│\x1b[0m\n",
        "  \x1b[2m│" ++ ink ++ g ++ "\u{30d}\u{305}" ++ g ++ "\u{30d}\u{30d}" ++ g ++ "\u{30d}\u{30e}" ++ g ++ "\u{30d}\u{310}" ++ g ++ "\u{30d}\u{312}" ++ g ++ "\u{30d}\u{33d}" ++ "\x1b[0;2m│\x1b[0m\n",
        "  \x1b[2m│" ++ ink ++ g ++ "\u{30e}\u{305}" ++ g ++ "\u{30e}\u{30d}" ++ g ++ "\u{30e}\u{30e}" ++ g ++ "\u{30e}\u{310}" ++ g ++ "\u{30e}\u{312}" ++ g ++ "\u{30e}\u{33d}" ++ "\x1b[0;2m│\x1b[0m\n",
        "  \x1b[2m╰──────╯\x1b[0m\n",
        "  \x1b[2m~/x/n.png\x1b[0m\n",
    });
    try testing.expectEqualStrings(want, got);
    var out: std.Io.Writer.Allocating = .init(a);
    try p.free(&out.writer);
    try testing.expectEqualStrings("\x1b_Ga=d,d=I,q=2,i=66051\x1b\\", out.written());
    try testing.expect(p.n == 0 and p.first == 0x010204); // the next chat's do not take old places
}

test "pictures: several stand on one line and wrap to the width; too narrow is said" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const list = [_]Picture{
        picture.open("shots/wide.png", try picture.sample(a, 300, 60)).ok,
        picture.open("b.png", try picture.sample(a, 60, 60)).ok,
        picture.open("a/very/long/way/to/c.png", noise).ok,
    };
    var p: pictures.Pictures = .{};
    try testing.expectEqualStrings(
        \\                                           ╭────────────╮
        \\                                           │############│
        \\╭────────────────────────────────────────╮ │############│
        \\│########################################│ │############│ ╭──────╮
        \\│########################################│ │############│ │######│
        \\│########################################│ │############│ │######│
        \\│########################################│ │############│ │######│
        \\╰────────────────────────────────────────╯ ╰────────────╯ ╰──────╯
        \\shots/wide.png                             b.png          …ery/long/way/to/c.png
        \\
    , try seen(a, (try drawn(a, &p, &list, .{ .width = 80, .cell = cell })).?));
    // each on its own line at 24 columns, smaller where it has to be
    const narrow = try seen(a, (try drawn(a, &p, &list, .{ .width = 24, .indent = 2, .cell = cell })).?);
    var it = std.mem.splitScalar(u8, narrow, '\n');
    while (it.next()) |l| try testing.expect(std.unicode.utf8CountCodepoints(l) catch unreachable <= 24);
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, narrow, "╭"));
    try testing.expect(std.mem.indexOf(u8, narrow, "│####################│") != null and std.mem.indexOf(u8, narrow, "│#####################│") == null);
    try testing.expect(std.mem.indexOf(u8, narrow, "\n  …ery/long/way/to/c.png\n") != null);
    try testing.expect(try drawn(a, &p, &list, .{ .width = 9, .indent = 2, .cell = cell }) == null);
    try testing.expectEqual(@as(u24, 6), p.n);
}

test "pictures: a big one is made small first, and goes in whole pieces of 4096" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const dec = std.base64.standard.Decoder;
    const big = picture.open("b.png", try picture.sample(a, 1600, 1200)).ok;
    const jpg = picture.open("g.jpg", @embedFile("../../../engine/vision/testdata/grad16.jpg")).ok;
    for ([_]Picture{ big, jpg }, [_][2]usize{ .{ 533, 400 }, .{ 16, 16 } }) |x, size| {
        var p: pictures.Pictures = .{};
        const s = (try drawn(a, &p, &.{x}, .{ .width = 100, .cell = .{ 20, 40 } })).?;
        var data: std.ArrayList(u8) = .empty;
        var it = std.mem.splitSequence(u8, s[0..std.mem.lastIndexOf(u8, s, "\x1b\\").?], "\x1b\\");
        var first = true;
        while (it.next()) |c| : (first = false) {
            const at = std.mem.indexOfScalar(u8, c, ';').?;
            const n = c.len - at - 1;
            const last = it.peek() == null;
            if (!first) try testing.expectEqualStrings(if (last) "\x1b_Gq=2,m=0" else "\x1b_Gq=2,m=1", c[0..at]);
            try testing.expect(std.mem.startsWith(u8, c, "\x1b_G") and (if (last) n <= 4096 else n == 4096));
            try data.appendSlice(a, c[at + 1 ..]);
        }
        const png = try a.alloc(u8, try dec.calcSizeForSlice(data.items));
        try dec.decode(png, data.items);
        const got = picture.open("", png).ok;
        try testing.expect(got.kind == .png);
        try testing.expectEqual(size, .{ got.w, got.h });
    }
}

test "pictures: a name cannot drive the terminal or start a line" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var p: pictures.Pictures = .{};
    const s = (try drawn(a, &p, &.{picture.open("a\x1b]52;c;QQ==\x07b\nc\r\x9b2J\u{202e}.png", noise).ok}, .{ .width = 60, .cell = cell })).?;
    try testing.expect(std.mem.endsWith(u8, s, "\x1b[2mab c2J.png\x1b[0m\n") or std.mem.endsWith(u8, s, "\x1b[2mab c.png\x1b[0m\n"));
}

test "pictures: who draws them" {
    const ok = "\x1b_Gi=31;OK\x1b\\";
    try testing.expect(pictures.answered(ok ++ "\x1b[?62c", true));
    try testing.expect(!pictures.answered(ok ++ "\x1b[?62c", false)); // draws, but maybe not by placeholders
    try testing.expect(pictures.answered(ok ++ "\x1b_Gi=32,e=T,U=1;OK\x1b\\\x1b[?62c", false));
    try testing.expect(!pictures.answered(ok ++ "\x1b_Gi=32,e=T;OK\x1b\\\x1b[?62c", false));
    try testing.expect(!pictures.answered("\x1b[?62c", true));
    try testing.expect(!pictures.answered("\x1b_Gi=31;ENOTSUPPORTED\x1b\\", true));
}

test "pictures: one passes the dock in one piece" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var fds: [2]libc.fd_t = undefined;
    try testing.expect(libc.pipe(&fds) == 0);
    defer _ = libc.close(fds[0]);
    var d: Dock = .{ .gpa = testing.allocator, .io = io, .fd = fds[1] };
    d.start();
    var p: pictures.Pictures = .{ .first = 7 };
    const x = picture.open("n.png", try picture.sample(a, 90, 90)).ok;
    try d.w.writeAll("  before");
    try testing.expect(try p.show(testing.allocator, io, &d.w, &.{x}, .{ .width = 60, .cell = cell }));
    try d.w.flush();
    d.stop();
    _ = libc.close(fds[1]);
    var got: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = libc.read(fds[0], &buf, buf.len);
        if (n <= 0) break;
        try got.appendSlice(a, buf[0..@intCast(n)]);
    }
    p.done(testing.allocator);
    p = .{ .first = 7 };
    const alone = (try drawn(a, &p, &.{x}, .{ .width = 60, .cell = cell })).?;
    try testing.expect(alone.len > 8192); // more than the dock's buffer, and than one piece
    try testing.expect(std.mem.indexOf(u8, got.items, alone) != null);
}

test "pictures: a big grid fits where it is told and keeps the shape" {
    for ([_]struct { w: usize, h: usize, room: usize, rows: usize, want: [2]usize }{
        .{ .w = 300, .h = 60, .room = 96, .rows = 20, .want = .{ 96, 10 } },
        .{ .w = 60, .h = 300, .room = 96, .rows = 20, .want = .{ 8, 20 } },
        .{ .w = 16, .h = 16, .room = 20, .rows = 6, .want = .{ 12, 6 } },
        .{ .w = 4000, .h = 3000, .room = 500, .rows = 200, .want = .{ 297, 111 } }, // (297: every mark there is)
    }) |c| try testing.expectEqual(c.want, pictures.bigGrid(c.w, c.h, cell, c.room, c.rows));
    try testing.expectEqual([2]usize{ 0, 0 }, pictures.bigGrid(0, 10, cell, 10, 10));
    try testing.expectEqual([2]usize{ 0, 0 }, pictures.bigGrid(10, 10, cell, 0, 10));
    try testing.expectEqual([2]usize{ 0, 0 }, pictures.bigGrid(10, 10, cell, 10, 0));
}

test "pictures: a kept picture stands large under a new id, and a cell on it names the small one" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var p: pictures.Pictures = .{ .first = 0x010203 };
    defer p.done(a);
    const x = picture.open("shots/wide.png", try picture.sample(a, 300, 60)).ok;
    const small = (try drawn(a, &p, &.{x}, .{ .width = 100, .indent = 2, .cell = cell })).?;
    const saved = p.find(0x010203) orelse return error.NotKept;
    try testing.expect(saved.cols < 96 and saved.rows < 20);
    var out: std.Io.Writer.Allocating = .init(a);
    const big_id = try p.showBig(a, io, &out.writer, saved.pic, .{ .width = 100, .indent = 2, .cell = cell, .rows = 20 });
    try testing.expect(big_id != 0x010203);
    const seen_big = try seen(a, out.written());
    const g = pictures.bigGrid(300, 60, cell, 96, 20);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, seen_big, "\n"), '\n');
    var first: ?[]const u8 = null;
    while (lines.next()) |l| {
        try testing.expect(@import("text.zig").width(l) <= 100);
        if (std.mem.indexOf(u8, l, "#") != null) {
            try testing.expectEqual(g[0], std.mem.count(u8, l, "#"));
            if (first == null) first = l;
        }
    }
    try testing.expect(first != null);
    var head: [80]u8 = undefined;
    const want_head = try std.fmt.bufPrint(&head, "\x1b_Ga=T,U=1,q=2,f=100,i={d},c={d},r={d},m=", .{ big_id, g[0], g[1] }); // (more pieces may follow than one)
    try testing.expect(std.mem.indexOf(u8, out.written(), want_head) != null);
    try testing.expect(p.find(big_id) == null); // (the large one's copy is the small one's, kept once)
    // a cell of the small one, in a screen: its id, and the frame beside it has none
    var s: @import("screen.zig").Screen = .{ .gpa = a, .width = 100 };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    defer past.deinit(a);
    try s.add(small, &past);
    try testing.expectEqual(@as(?u24, 0x010203), s.pictureAt(.{ .row = 1, .col = 3 }));
    try testing.expectEqual(@as(?u24, 0x010203), s.pictureAt(.{ .row = 1, .col = 3 + saved.cols - 1 }));
    try testing.expect(s.pictureAt(.{ .row = 1, .col = 2 }) == null);
    try testing.expect(s.pictureAt(.{ .row = 1, .col = 3 + saved.cols }) == null);
    try testing.expect(s.pictureAt(.{ .row = 0, .col = 3 }) == null);
    try testing.expect(s.pictureAt(.{ .row = 99, .col = 3 }) == null);
}

test "pictures: every mark that names a cell takes no room, so two wide pictures keep their rows" {
    const a = testing.allocator;
    var s: @import("screen.zig").Screen = .{ .gpa = a, .width = 100 };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    defer past.deinit(a);
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(a);
    for (0..2) |_| {
        try line.appendSlice(a, " │");
        for (pictures.marks[0..40]) |m| try line.print(a, "\u{10eeee}{u}{u}", .{ pictures.marks[0], m });
        try line.appendSlice(a, "│");
    }
    try testing.expectEqual(2 * (40 + 3), @import("text.zig").width(line.items));
    for (pictures.marks) |m| { // every mark, at the last column as at the first: its cell is one column
        var cell_line: [32]u8 = undefined;
        const one = try std.fmt.bufPrint(&cell_line, "\u{10eeee}{u}{u}", .{ m, pictures.marks[0] });
        try testing.expectEqual(@as(usize, 1), @import("text.zig").width(one));
    }
    try line.append(a, '\n');
    try s.add(line.items, &past);
    try testing.expectEqual(@as(usize, 1), s.rows.items.len);
}
