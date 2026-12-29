//! attach.zig on real files in a temporary folder.
const std = @import("std");
const Attached = @import("attach.zig").Attached;
const testing = std.testing;
const io = testing.io;
const png = @embedFile("../../../engine/vision/testdata/noise16.png");
const jpg = @embedFile("../../../engine/vision/testdata/grad16.jpg");

const Box = struct {
    tmp: std.testing.TmpDir,
    ar: std.heap.ArenaAllocator,
    dir: []const u8,
    x: Attached,

    fn init(b: *Box) !void {
        b.tmp = testing.tmpDir(.{});
        b.ar = .init(testing.allocator);
        b.dir = try b.tmp.dir.realPathFileAlloc(io, ".", b.ar.allocator());
        b.x = .{ .gpa = testing.allocator, .io = io };
        for ([_][]const u8{ "a.png", "my pic (1).PNG", "caf\u{e9}.png" }) |n| try b.tmp.dir.writeFile(io, .{ .sub_path = n, .data = png });
        try b.tmp.dir.createDirPath(io, "sub");
        try b.tmp.dir.writeFile(io, .{ .sub_path = "sub/a.png", .data = jpg });
        try b.tmp.dir.writeFile(io, .{ .sub_path = "cut.jpg", .data = jpg[0..300] });
        try b.tmp.dir.writeFile(io, .{ .sub_path = "none.png", .data = "" });
    }

    fn deinit(b: *Box) void {
        b.x.deinit();
        b.ar.deinit();
        b.tmp.cleanup();
    }

    /// `fmt` with each "@D" as the folder.
    fn t(b: *Box, s: []const u8) ![]const u8 {
        return std.mem.replaceOwned(u8, b.ar.allocator(), s, "@D", b.dir);
    }

    fn paste(b: *Box, s: []const u8) !?[]const u8 {
        return (try b.x.pasted(b.ar.allocator(), try b.t(s), true)).text;
    }
};

test "attach: a pasted path as terminals write it: bare, quoted, escaped, an address, several" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    for ([_][2][]const u8{
        .{ "@D/a.png", "[a.png] " },
        .{ " @D/a.png\n", "[a.png] " },
        .{ "@D/my pic (1).PNG", "[my pic (1).PNG] " },
        .{ "'@D/my pic (1).PNG' ", "[my pic (1).PNG] " },
        .{ "\"@D/my pic (1).PNG\"", "[my pic (1).PNG] " },
        .{ "@D/my\\ pic\\ \\(1\\).PNG", "[my pic (1).PNG] " },
        .{ "file://@D/my%20pic%20(1).PNG", "[my pic (1).PNG] " },
        .{ "file://localhost@D/caf%C3%A9.png\r\n", "[caf\u{e9}.png] " },
        .{ "@D/a.png '@D/my pic (1).PNG'", "[a.png] [my pic (1).PNG] " },
        .{ "@D/a.png\n@D/sub/a.png", "[a.png] [a-2.png] " },
    }) |c| try testing.expectEqualStrings(c[1], (try b.paste(c[0])).?);
    // text with a path in it stays text; so does a path to nothing, or to no picture
    for ([_][]const u8{ "see @D/a.png", "@D/gone.png", "@D/sub", "a.zig", "'@D/a.png", "", "fn a() void {}\n" }) |s| try testing.expect(try b.paste(s) == null);
    try testing.expectEqualStrings("cut.jpg is damaged", (try b.x.pasted(b.ar.allocator(), try b.t("@D/cut.jpg"), true)).no.?);
    try testing.expectEqualStrings("none.png is empty", (try b.x.pasted(b.ar.allocator(), try b.t("@D/none.png"), true)).no.?);
    const no = try b.x.pasted(b.ar.allocator(), try b.t("@D/a.png"), false);
    try testing.expect(no.text == null and no.no != null);
}

test "attach: @file.png in a line, and what the model gets: where the file is" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    const line = try b.t("is @@D/sub/a.png like (@@D/a.png)? not me@@D/a.png or @gone.png, @\"@D/my pic (1).PNG\"!");
    const r = try b.x.mentioned(a, line, true);
    try testing.expect(r.no == null);
    try testing.expectEqualStrings(try b.t("is [a.png] like ([a-2.png])? not me@@D/a.png or @gone.png, [my pic (1).PNG]!"), r.text.?);
    try testing.expectEqualStrings(line, try b.x.spelled(a, r.text.?)); // the history's
    try testing.expect((try b.x.mentioned(a, "no picture: @a.zig a@b.c", true)).text == null);

    try testing.expectEqual(@as(?usize, "[a-2.png]".len), b.x.wordBefore("x [a-2.png]"));
    try testing.expect(b.x.wordBefore("x [a-2.png] ") == null);

    // one taken out of the line is not sent; /image is, whatever the text
    const w = (try b.x.file(a, try b.t("@D/caf\u{e9}.png"), true)).?;
    try testing.expectEqualStrings("16×16, 1 KB", w.ok.facts);
    const got = try b.x.take(a, "is [a.png] red?", b.dir);
    try testing.expectEqualStrings("is [sub/a.png] red?\n[caf\u{e9}.png]", got.text);
    try testing.expectEqual(@as(usize, 2), got.pics.len);
    try testing.expectEqual(@as(usize, 1), got.noted);
    try testing.expectEqualStrings("caf\u{e9}.png", got.pics[0].path);
    try testing.expectEqualStrings(jpg, got.pics[1].bytes);
    try testing.expectEqual(@as(usize, 0), (try b.x.take(a, "is [a.png] red?", b.dir)).pics.len); // once
}

test "attach: the clipboard's picture, and names that would break a line" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    try testing.expectEqualStrings("[clipboard.png]", (try b.x.add(a, "", png, false)).ok.word);
    try testing.expectEqualStrings("[clipboard-2.png]", (try b.x.add(a, "", jpg, false)).ok.word);
    try testing.expectEqualStrings("the clipboard's picture is damaged", (try b.x.add(a, "", jpg[0..40], false)).no);
    try testing.expectEqualStrings("[a_b___.png]", (try b.x.add(a, "/x/a\nb[]\x1b.png", png, false)).ok.word);
    const u: [90][2]u8 = @splat("ü".*);
    const long = try std.mem.concat(a, u8, &.{ "/x/", std.mem.asBytes(&u), ".png" });
    try testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ "[", std.mem.asBytes(u[0..24]), ".png]" }), (try b.x.add(a, long, png, false)).ok.word);
    const got = try b.x.take(a, "[clipboard.png] [clipboard-2.png]", null);
    try testing.expectEqualStrings("[clipboard.png] [clipboard-2.png]", got.text);
    try testing.expectEqualStrings("clipboard-2.png", got.pics[1].path);
    for (0..40) |i| _ = try b.x.add(a, try std.fmt.allocPrint(a, "{d}.png", .{i}), png, false); // it does not grow for ever
    try testing.expectEqual(@as(usize, 32), b.x.items.items.len);
}

test "attach: over ssh nobody is told to install something for a clipboard that is elsewhere" {
    const w = @import("attach.zig").without;
    try std.testing.expect(std.mem.indexOf(u8, w(true, false), "installed") == null and std.mem.indexOf(u8, w(true, false), "@") != null);
    try std.testing.expect(std.mem.indexOf(u8, w(false, false), "xclip") != null and std.mem.indexOf(u8, w(true, true), "wl-clipboard") != null);
}

test "attach: a line that was not sent has its pictures when the chat goes on, those from the clipboard, too" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    var ar: std.heap.ArenaAllocator = .init(a);
    defer ar.deinit();
    const b = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "my pic.png", .data = png });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", b);
    var x: Attached = .{ .gpa = a, .io = io };
    defer x.deinit();
    const one = (try x.file(b, try std.fs.path.join(b, &.{ dir, "my pic.png" }), false)).?.ok.word;
    const two = (try x.add(b, "", png, false)).ok.word;
    const line = try std.mem.concat(b, u8, &.{ "what is ", one, " beside ", two, "?" });
    const kept = try x.later(b, line, try std.fs.path.join(b, &.{ dir, "c1" }));
    try std.testing.expect(std.mem.indexOf(u8, kept, one) == null and std.mem.indexOf(u8, kept, two) == null);
    try tmp.dir.access(io, "c1.clip-1.png", .{});

    var y: Attached = .{ .gpa = a, .io = io };
    defer y.deinit();
    const again = try y.restored(b, kept, true);
    try std.testing.expect(std.mem.indexOf(u8, again, one) != null and std.mem.indexOf(u8, again, two) != null); // "[clipboard.png]" again
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "c1.clip-1.png", .{}));
    const got = try y.take(b, again, null);
    try std.testing.expectEqual(@as(usize, 2), got.pics.len);
    for (got.pics) |p| try std.testing.expectEqualSlices(u8, png, p.bytes);
}
