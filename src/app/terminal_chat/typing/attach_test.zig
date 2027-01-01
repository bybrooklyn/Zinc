//! attach.zig on real files in a temporary folder.
const std = @import("std");
const Attached = @import("attach.zig").Attached;
const testing = std.testing;
const io = testing.io;
const png = @embedFile("../../../engine/vision/testdata/noise16.png");
const jpg = @embedFile("../../../engine/vision/testdata/grad16.jpg");
const clip = "\x00\x00\x00\x18ftypisom\x00\x00\x00\x00video-bytes";
const song = "ID3\x03\x00\x00\x00\x00\x00\x00audio-bytes";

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
        try b.tmp.dir.writeFile(io, .{ .sub_path = "clip.mp4", .data = clip });
        try b.tmp.dir.writeFile(io, .{ .sub_path = "song.mp3", .data = song });
        try b.tmp.dir.writeFile(io, .{ .sub_path = "bad.mp4", .data = "not a video" });
        try b.tmp.dir.writeFile(io, .{ .sub_path = "none.mp4", .data = "" });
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
        return (try b.x.pasted(b.ar.allocator(), try b.t(s), .{ .eyes = true })).text;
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
    try testing.expectEqualStrings("cut.jpg is damaged", (try b.x.pasted(b.ar.allocator(), try b.t("@D/cut.jpg"), .{ .eyes = true })).no.?);
    try testing.expectEqualStrings("none.png is empty", (try b.x.pasted(b.ar.allocator(), try b.t("@D/none.png"), .{ .eyes = true })).no.?);
    const no = try b.x.pasted(b.ar.allocator(), try b.t("@D/a.png"), .{});
    try testing.expect(no.text == null and no.no != null);
}

test "attach: @file.png in a line, and what the model gets: where the file is" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    const line = try b.t("is @@D/sub/a.png like (@@D/a.png)? not me@@D/a.png or @gone.png, @\"@D/my pic (1).PNG\"!");
    const r = try b.x.mentioned(a, line, .{ .eyes = true });
    try testing.expect(r.no == null);
    try testing.expectEqualStrings(try b.t("is [a.png] like ([a-2.png])? not me@@D/a.png or @gone.png, [my pic (1).PNG]!"), r.text.?);
    try testing.expectEqualStrings(line, try b.x.spelled(a, r.text.?)); // the history's
    try testing.expect((try b.x.mentioned(a, "no picture: @a.zig a@b.c", .{ .eyes = true })).text == null);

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
    const again = try y.restored(b, kept, .{ .eyes = true });
    try std.testing.expect(std.mem.indexOf(u8, again, one) != null and std.mem.indexOf(u8, again, two) != null); // "[clipboard.png]" again
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "c1.clip-1.png", .{}));
    const got = try y.take(b, again, null);
    try std.testing.expectEqual(@as(usize, 2), got.pics.len);
    for (got.pics) |p| try std.testing.expectEqualSlices(u8, png, p.bytes);
}

test "attach: a video and a sound by paste, @path and /image; refused plainly where the model takes neither" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    const Attach = @import("attach.zig");
    // by paste: a video where the model sees or takes video, a sound only where it hears
    try testing.expectEqualStrings("[clip.mp4] ", (try b.x.pasted(a, try b.t("@D/clip.mp4"), .{ .eyes = true })).text.?);
    try testing.expectEqualStrings("[song.mp3] ", (try b.x.pasted(a, try b.t("@D/song.mp3"), .{ .audio = true })).text.?);
    const deaf = try b.x.pasted(a, try b.t("@D/song.mp3"), .{ .eyes = true });
    try testing.expect(deaf.text == null and std.mem.eql(u8, deaf.no.?, Attach.no_audio));
    const blind = try b.x.pasted(a, try b.t("@D/clip.mp4"), .{});
    try testing.expect(blind.text == null and std.mem.eql(u8, blind.no.?, Attach.no_video));
    // @path in a line: the video is taken, the sound stays a word and is said
    const line = try b.t("watch @@D/clip.mp4, hear @@D/song.mp3?");
    const r = try b.x.mentioned(a, line, .{ .eyes = true });
    try testing.expect(std.mem.eql(u8, r.no.?, Attach.no_audio));
    try testing.expect(std.mem.indexOf(u8, r.text.?, "[clip.mp4]") != null and std.mem.indexOf(u8, r.text.?, "@song.mp3") == null and std.mem.indexOf(u8, r.text.?, "song.mp3") != null);
    // what was not sent comes back as a path, and goes again
    const kept = try b.x.later(a, r.text.?, try b.t("@D/c1"));
    try testing.expect(std.mem.indexOf(u8, kept, "clip.mp4") != null and std.mem.indexOf(u8, kept, "[clip.mp4]") == null);
    const again = try b.x.restored(a, kept, .{ .eyes = true, .audio = true });
    try testing.expect(std.mem.indexOf(u8, again, "[clip.mp4]") != null);
    const got = try b.x.take(a, again, b.dir);
    try testing.expectEqual(@as(usize, 1), got.videos.len);
    try testing.expectEqualStrings("clip.mp4", got.videos[0].path);
    try testing.expectEqualStrings("video/mp4", got.videos[0].mime);
    try testing.expectEqualSlices(u8, clip, got.videos[0].bytes);
    try testing.expectEqual(@as(usize, 1), got.audios.len); // restored where audio is heard: its mark is back, so it goes
    // /image's way: a loose sound goes with the next message, whatever its text
    const w = (try b.x.file(a, try b.t("@D/song.mp3"), true)).?;
    try testing.expectEqualStrings("audio, 1 KB", w.ok.facts);
    const loose = try b.x.take(a, "hi", b.dir);
    try testing.expectEqualStrings("hi\n[song.mp3]", loose.text);
    try testing.expectEqual(@as(usize, 0), loose.noted); // `noted` counts loose pictures only
    try testing.expectEqual(@as(usize, 1), loose.audios.len);
    // not a video, empty: said with the name
    try testing.expectEqualStrings("bad.mp4 is not a video file", (try b.x.file(a, try b.t("@D/bad.mp4"), true)).?.no);
    try testing.expectEqualStrings("none.mp4 is empty", (try b.x.file(a, try b.t("@D/none.mp4"), true)).?.no);
}

test "attach: maybe() sees a video and a sound in a line, and only those" {
    const Attach = @import("attach.zig");
    try std.testing.expect(Attach.maybe("open clip.MP4 now") and Attach.maybe("a song.ogg") and Attach.maybe("x.png"));
    try std.testing.expect(!Attach.maybe("notes.txt") and !Attach.maybe("no file here"));
}
