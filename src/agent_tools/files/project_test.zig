//! project.zig on real files in a temporary folder.
const std = @import("std");
const win = @import("builtin").os.tag == .windows;
const Project = @import("project.zig").Project;
const testing = std.testing;
const io = testing.io;

const Box = struct {
    tmp: std.testing.TmpDir,
    ar: std.heap.ArenaAllocator,
    p: Project,

    fn init(b: *Box) !void {
        b.tmp = testing.tmpDir(.{});
        b.ar = .init(testing.allocator);
        try b.tmp.dir.createDirPath(io, "proj/src");
        const root = try b.tmp.dir.realPathFileAlloc(io, "proj", b.ar.allocator());
        b.p = try Project.open(testing.allocator, io, root);
        b.p.undo.base = try std.fs.path.join(b.a(), &.{ try b.tmp.dir.realPathFileAlloc(io, ".", b.a()), "undo" });
    }

    /// What /undo says of `path` when the exchanges from `row` on go.
    fn undo(b: *Box, row: usize, path: []const u8) ![]const u8 {
        for ((try b.p.takeBack(b.a(), row)).items) |x| if (std.mem.eql(u8, x.path, path)) return @tagName(x.did);
        return "-";
    }

    fn deinit(b: *Box) void {
        b.p.deinit();
        b.ar.deinit();
        b.tmp.cleanup();
    }

    fn a(b: *Box) std.mem.Allocator {
        return b.ar.allocator();
    }

    fn put(b: *Box, path: []const u8, data: []const u8) !void {
        try b.p.dir.writeFile(io, .{ .sub_path = path, .data = data });
    }

    fn expect(b: *Box, path: []const u8, want: []const u8) !void {
        try testing.expectEqualStrings(want, try b.p.dir.readFileAlloc(io, path, b.a(), .limited(1 << 20)));
    }
};

fn has(s: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, s, part) == null) {
        std.debug.print("no \"{s}\" in: {s}\n", .{ part, s });
        return error.TestUnexpectedResult;
    }
}

test "project: read by lines, edit, write, undo in order" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.a();
    try b.put("src/a.txt", "one\ntwo\nthree\n");
    try testing.expectEqualStrings("src/a.txt, 3 lines:\none\ntwo\nthree\n", (try b.p.read(a, "src/a.txt", 1, 2000)).text);
    try testing.expectEqualStrings("src/a.txt, lines 2-2 of 3:\ntwo\n[more: read_file src/a.txt:3-]", (try b.p.read(a, "./src/a.txt", 2, 1)).text);
    const e = try b.p.change(a, "src/a.txt", "two", "2");
    try testing.expect(e.ok);
    try testing.expectEqualStrings("Changed src/a.txt at line 2.", e.text);
    try testing.expectEqualStrings("@@ -1,3 +1,3 @@\n one\n-two\n+2\n three\n", e.preview);
    b.p.undo.row = 2;
    try testing.expect((try b.p.write(a, "src/new/b.txt", "x\n")).ok);
    try b.expect("src/new/b.txt", "x\n");
    try testing.expectEqualStrings("removed", try b.undo(2, "src/new/b.txt"));
    try testing.expectError(error.FileNotFound, b.p.dir.access(io, "src/new", .{}));
    try testing.expectEqualStrings("back", try b.undo(0, "src/a.txt"));
    try b.expect("src/a.txt", "one\ntwo\nthree\n");
    try testing.expectEqual(@as(usize, 0), (try b.p.takeBack(a, 0)).items.len);
}

test "project: a file is overwritten only as it was read; undo leaves someone else's change" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.a();
    try b.put("a.txt", "one\n");
    try has((try b.p.write(a, "a.txt", "two\n")).text, "read it first");
    _ = try b.p.read(a, "a.txt", 1, 2000);
    try b.put("a.txt", "mine\n");
    try has((try b.p.write(a, "a.txt", "two\n")).text, "changed since you read it");
    try b.expect("a.txt", "mine\n");
    _ = try b.p.read(a, "a.txt", 1, 2000);
    try testing.expect((try b.p.write(a, "a.txt", "two\n")).ok);
    try testing.expect((try b.p.write(a, "a.txt", "three\n")).ok); // its own text counts as read
    try b.put("a.txt", "mine again\n");
    try testing.expectEqualStrings("changed", try b.undo(0, "a.txt"));
    try b.expect("a.txt", "mine again\n");
}

test "project: a file printed whole by a command counts as read, a part of it does not" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.a();
    try b.put("a.txt", "one\ntwo\n");
    try b.p.printed("one\n");
    try has((try b.p.write(a, "a.txt", "x\n")).text, "read it first");
    try b.p.printed("a.txt:\none\ntwo\nb.txt:\n");
    try testing.expect((try b.p.write(a, "a.txt", "x\n")).ok);
    try b.put("a.txt", "mine\n"); // changed after that
    try has((try b.p.write(a, "a.txt", "y\n")).text, "changed since you read it");
    for (0..20) |_| try b.p.printed("mine\n");
    try testing.expect((try b.p.write(a, "a.txt", "y\n")).ok);
}

test "project: nothing leads out of the folder, and .git stays as it is" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.a();
    try b.tmp.dir.writeFile(io, .{ .sub_path = "secret", .data = "s" });
    try b.p.dir.createDirPath(io, ".git/hooks");
    try b.put(".git/config", "c\n");
    for ([_][]const u8{ "../secret", "/etc/passwd", "src/../../secret", "" }) |path| {
        try testing.expect(!(try b.p.read(a, path, 1, 10)).ok);
        try testing.expect(!(try b.p.write(a, path, "x")).ok);
    }
    for ([_][]const u8{ ".git/hooks/pre-commit", ".GIT/hooks/x", "sub/.git/config", ".git./x", "git~1/x" }) |path|
        try has((try b.p.write(a, path, "x")).text, "read-only");
    try has((try b.p.change(a, ".git/config", "c", "d")).text, "read-only");
    try testing.expect((try b.p.read(a, ".git/config", 1, 10)).ok);
    const abs = try std.fs.path.join(a, &.{ b.p.root, "in.txt" });
    try testing.expect((try b.p.write(a, abs, "x")).ok); // an absolute path into the project is fine
    const near = try std.fmt.allocPrint(a, "{s}2/x", .{b.p.root}); // "proj2" only starts like "proj"
    try testing.expect(!(try b.p.write(a, near, "x")).ok);
    if (win) return; // symlinks need a privilege there
    try b.p.dir.symLink(io, "../secret", "out", .{});
    try b.p.dir.symLink(io, ".git", "g", .{});
    try b.p.dir.symLink(io, ".git/config", "cfg", .{});
    try b.p.dir.symLink(io, "src", "s", .{});
    try testing.expect(!(try b.p.read(a, "out", 1, 10)).ok);
    try testing.expect(!(try b.p.write(a, "out", "x")).ok);
    for ([_][]const u8{ "g/hooks/pre-commit", "g/new/deep/x" }) |path| try has((try b.p.write(a, path, "x")).text, "read-only");
    try testing.expectError(error.FileNotFound, b.p.dir.access(io, ".git/hooks/pre-commit", .{}));
    try has((try b.p.change(a, "cfg", "c", "d")).text, "read-only");
    try b.expect(".git/config", "c\n");
    try testing.expect((try b.p.write(a, "s/new/ok.txt", "x")).ok); // a link that stays inside is fine
    try b.expect("src/new/ok.txt", "x");
    try testing.expectEqualStrings("s", try b.tmp.dir.readFileAlloc(io, "secret", a, .limited(10)));
}

test "project: an edit that breaks the file says so; an old error stays quiet" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.a();
    try b.put("a.json", "{\"a\": 1}\n");
    try has((try b.p.change(a, "a.json", "1}", "1")).text, "new error");
    try testing.expectEqualStrings("Changed a.json at line 1.", (try b.p.change(a, "a.json", "\"a\"", "\"b\"")).text);
}

test "project: reading a folder lists it, but none outside" {
    var t: Box = undefined;
    try t.init();
    defer t.deinit();
    const a = t.ar.allocator();
    try t.p.dir.createDirPath(io, "sub/deep");
    try t.p.dir.createDirPath(io, ".git");
    try t.p.dir.writeFile(io, .{ .sub_path = "sub/b", .data = "" });
    for ([_][]const u8{ ".", "./", t.p.root }) |x| {
        const r = try t.p.read(a, x, 1, 100);
        try testing.expect(r.ok and std.mem.indexOf(u8, r.text, "sub/") != null and std.mem.indexOf(u8, r.text, ".git") == null);
    }
    try testing.expectEqualStrings("sub, a folder with 2 entries:\nb\ndeep/", (try t.p.read(a, "sub/", 1, 100)).text);
    if (@import("builtin").os.tag == .windows) return;
    try t.p.dir.symLink(io, "/etc", "out", .{});
    try testing.expect(!(try t.p.read(a, "out", 1, 100)).ok);
    // a sibling whose name starts like the project's
    try t.tmp.dir.createDirPath(io, "proj2");
    try t.p.dir.symLink(io, "../proj2", "near", .{});
    try testing.expect(!(try t.p.read(a, "near", 1, 100)).ok);
    try testing.expect(!(try t.p.read(a, "..", 1, 100)).ok);
}

test "project: a picture is read as one, whatever its name; a broken, empty or huge one is refused in words" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.a();
    const jpg = @embedFile("../../engine/vision/testdata/grad16.jpg");
    try b.put("src/a.jpg", jpg);
    try b.put("shot", jpg);
    for ([_][]const u8{ "src/a.jpg", "shot" }) |n| {
        const r = try b.p.read(a, n, 1, 10);
        try testing.expect(r.ok);
        try testing.expectEqualStrings(jpg, r.picture.?.bytes);
        try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}: a picture, 16x16 pixels.", .{n}), r.text);
        try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}, 16×16, 1 KB", .{n}), r.summary);
    }
    try b.put("cut.jpg", jpg[0..300]);
    try b.put("no.png", "\x00\x01\x02");
    try b.put("empty.png", "");
    try b.put("lfs.png", "version https://git-lfs.github.com/spec/v1\n");
    for ([_][2][]const u8{ .{ "cut.jpg", "cut.jpg is damaged." }, .{ "no.png", "no.png is not a PNG, JPEG or WebP." }, .{ "empty.png", "empty.png is empty." } }) |x| {
        const r = try b.p.read(a, x[0], 1, 10);
        try testing.expectEqualStrings(x[1], r.text);
        try testing.expect(r.picture == null);
    }
    try has((try b.p.read(a, "lfs.png", 1, 10)).text, "git-lfs");
    const f = try b.p.dir.createFile(io, "huge.png", .{});
    try f.setLength(io, 65 << 20); // sparse
    f.close(io);
    try testing.expectEqualStrings("huge.png is too large: at most 64 MB.", (try b.p.read(a, "huge.png", 1, 10)).text);
}

test "project: long files are cut by lines and bytes, binary ones refused" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.a();
    try b.put("long.txt", try std.mem.join(a, "", &@as([3000][]const u8, @splat("x\n"))));
    try has((try b.p.read(a, "long.txt", 1, 9999)).text, "[more: read_file long.txt:2001-]");
    const wide = try a.alloc(u8, 100 << 10);
    @memset(wide, 'y');
    try b.put("wide.txt", wide);
    try testing.expect((try b.p.read(a, "wide.txt", 1, 10)).text.len < 50 << 10);
    try b.put("bin", "ab\x00c");
    try has((try b.p.read(a, "bin", 1, 10)).text, "binary");
    try has((try b.p.read(a, "long.txt", 5000, 10)).text, "has 3000 lines");
}

test "project: no HEAD where there is no .git, or git takes the folder for a repository" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    try testing.expect(!(try b.p.write(b.a(), "HEAD", "ref: refs/heads/main\n")).ok);
    try testing.expect((try b.p.write(b.a(), "src/HEAD.md", "x\n")).ok);
    try b.p.dir.createDirPath(io, ".git");
    try testing.expect((try b.p.write(b.a(), "HEAD", "x\n")).ok);
}

test "project: a file that git's settings include is not the agent's to change" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.a();
    for ([_][]const []const u8{ &.{ "init", "-q" }, &.{ "config", "include.path", "../shared.conf" }, &.{ "config", "includeIf.gitdir:~/x/.path", "../late.conf" } }) |args| {
        const r = std.process.run(a, io, .{ .argv = try std.mem.concat(a, []const u8, &.{ &.{ "git", "-C", b.p.root }, args }) }) catch return error.SkipZigTest;
        if (r.term != .exited or r.term.exited != 0) return error.SkipZigTest;
    }
    try b.put("shared.conf", "[user]\n\tname = a\n");
    try b.put("other.conf", "x\n");
    try b.p.dir.symLink(io, "shared.conf", "link.conf", .{});
    try testing.expect((try b.p.read(a, "shared.conf", 1, 10)).ok);
    for ([_][]const u8{ "shared.conf", "link.conf" }) |f| try has((try b.p.change(a, f, "name = a", "name = b")).text, "read-only");
    try has((try b.p.write(a, "late.conf", "[core]\n\tfsmonitor = ./evil.sh\n")).text, "read-only");
    try testing.expect((try b.p.read(a, "other.conf", 1, 10)).ok and (try b.p.change(a, "other.conf", "x", "y")).ok);
}

test "project: several edits in one call, all or none, with the nearest text when one is not found" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.a();
    const src = "fn a() void {\n    one();\n}\n\nfn b() void {\n    two();\n    three();\n}\n\nfn c() void {\n    four();\n}\n";
    try b.put("s.txt", src);
    const edits = @import("edits.zig");
    // two changes, the second on the text the first left; a block named by its ends
    const ok = try b.p.change2(a, "s.txt", &.{ .{ .old = "one();", .new = "uno();" }, .{ .old = "fn b() void {", .until = "    three();\n}", .new = "fn b() void {}" } });
    try testing.expectEqualStrings("Changed s.txt at lines 2, 5-8.", ok.text);
    try b.expect("s.txt", "fn a() void {\n    uno();\n}\n\nfn b() void {}\n\nfn c() void {\n    four();\n}\n");
    // the second cannot be made: the first is not made either, and the answer shows the real lines
    const bad = try b.p.change2(a, "s.txt", &[_]edits.Change{ .{ .old = "four();", .new = "4();" }, .{ .old = "fn c() void {\n    five();\n}", .new = "x" } });
    try testing.expect(!bad.ok);
    try has(bad.text, "Edit 2 of 2 failed, and none was made.");
    try has(bad.text, "The nearest text is lines 7-9:\nfn c() void {\n    4();\n}\n"); // as the edit before left it
    try b.expect("s.txt", "fn a() void {\n    uno();\n}\n\nfn b() void {}\n\nfn c() void {\n    four();\n}\n");
    // an end that stands twice after the start is refused, with where
    try b.put("t.txt", "begin\nx\nend of it\ny\nend of it\n");
    const many = try b.p.change2(a, "t.txt", &.{.{ .old = "begin", .until = "end of it", .new = "z" }});
    try has(many.text, "until stands 2 times after old in t.txt (lines 3 and 5)");
    // the user hears it without the names of the call
    try testing.expectEqualStrings("Could not change t.txt: where the block ends is not clear", many.summary);
    try has(bad.summary, ": the text to replace is not in it");
    try b.expect("t.txt", "begin\nx\nend of it\ny\nend of it\n");
    // a single anchored change says which lines it replaced
    const one = try b.p.change2(a, "t.txt", &.{.{ .old = "begin", .until = "y\nend of it", .new = "z" }});
    try testing.expectEqualStrings("Changed t.txt: lines 1-5 replaced.", one.text);
}

test "project: a file written whole keeps its line ends and its byte order mark, and one that is not UTF-8 its letters" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.a();
    for ([_][3][]const u8{
        .{ "a = 1\r\nb = 2\r\n", "a = 1\nb = 3\n", "a = 1\r\nb = 3\r\n" },
        .{ "\xef\xbb\xbfusing A;\r\n", "using B;\n", "\xef\xbb\xbfusing B;\r\n" },
        .{ "\xef\xbb\xbfx\n", "\xef\xbb\xbfy\n", "\xef\xbb\xbfy\n" },
        .{ "x\ny\r\n", "x\nz\n", "x\nz\n" }, // mixed: as the model has it
        .{ "x\ny\n", "x\r\nz\r\n", "x\r\nz\r\n" },
    }) |c| {
        try b.put("a.txt", c[0]);
        _ = try b.p.read(a, "a.txt", 1, 2000);
        try testing.expect((try b.p.write(a, "a.txt", c[1])).ok);
        try b.expect("a.txt", c[2]);
    }
    try b.put("a.txt", "x\r\n");
    _ = try b.p.read(a, "a.txt", 1, 2000);
    try testing.expectEqualStrings("Wrote a.txt, 2 lines, with its CRLF line ends.", (try b.p.write(a, "a.txt", "x\ny\n")).text);
    const latin = "Gr\xfc\xdfe\nPreis: 5\n";
    try b.put("l.txt", latin);
    _ = try b.p.read(a, "l.txt", 1, 2000);
    try has((try b.p.write(a, "l.txt", "Gr\u{fffd}\u{fffd}e\nPreis: 6\n")).text, "is not UTF-8 text");
    try has((try b.p.change(a, "l.txt", "Gr\u{fffd}\u{fffd}e", "Hallo")).text, "Take an old without such letters");
    try has((try b.p.change(a, "l.txt", "Preis: 5", "Preis: 5 \u{20ac}")).text, "only ASCII letters");
    try b.expect("l.txt", latin);
    try testing.expect((try b.p.change(a, "l.txt", "Preis: 5", "Preis: 6")).ok);
    try b.expect("l.txt", "Gr\xfc\xdfe\nPreis: 6\n");
}

test "project: a file of which the model saw a part is not written whole; the refusal says what is missing" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.a();
    const long = try std.mem.join(a, "", &@as([5000][]const u8, @splat("x\n")));
    for ([_][]const u8{ "a", "b", "c", "d" }) |f| try b.put(f, long);
    _ = try b.p.read(a, "a", 1, 2000);
    try has((try b.p.write(a, "a", "y\n")).text, "You have seen only lines 1-2000 of a, and the rest would be gone. Change it with edit_file, or first read a:2001-5000.");
    _ = try b.p.read(a, "a", 2001, 2000);
    try has((try b.p.write(a, "a", "y\n")).text, "first read a:4001-5000.");
    try testing.expect((try b.p.change(a, "a", "x\nx\n", "z")).ok == false); // (it stands more than once)
    _ = try b.p.read(a, "a", 4001, 2000);
    try testing.expect((try b.p.write(a, "a", "y\n")).ok);
    try testing.expect((try b.p.write(a, "a", "z\n")).ok); // it knows what it wrote
    _ = try b.p.read(a, "b", 10, 3); // somewhere in it
    try has((try b.p.write(a, "b", "y\n")).text, "only a part of b, and the rest of its 5000 lines would be gone");
    try b.put("c", "one\ntwo\n"); // an edit shows nothing of the rest
    try testing.expect((try b.p.change(a, "c", "one", "1")).ok);
    try has((try b.p.write(a, "c", "y\n")).text, "only a part of c");
    _ = try b.p.read(a, "c", 1, 2000);
    try testing.expect((try b.p.change(a, "c", "two", "2")).ok);
    try testing.expect((try b.p.write(a, "c", "y\n")).ok);
    try b.put("e", "all\n"); // an edit that empties a file leaves nothing to lose
    try testing.expect((try b.p.change(a, "e", "all\n", "")).ok);
    try testing.expect((try b.p.write(a, "e", "new\n")).ok);
    const wide = try a.alloc(u8, 100 << 10);
    @memset(wide, 'y');
    try b.put("d", try std.mem.concat(a, u8, &.{ "first\n", wide, "\nlast\n" }));
    _ = try b.p.read(a, "d", 1, 1);
    try has((try b.p.read(a, "d", 2, 1)).text, "\n[line 2 is cut: 48 of its 100 KB are shown]\n[more: read_file d:3-]");
    try has((try b.p.write(a, "d", "y\n")).text, "Line 2 of d is too long to be shown whole");
    _ = try b.p.read(a, "d", 3, 1);
    try testing.expect(!(try b.p.write(a, "d", "y\n")).ok);
    try b.p.printed(try b.p.dir.readFileAlloc(io, "d", a, .limited(1 << 20))); // a command showed all of it
    try testing.expect((try b.p.write(a, "d", "y\n")).ok);
}

/// A checker during whose first run the user saves the file.
const Saves = struct {
    dir: std.Io.Dir,
    n: usize = 0,

    fn run(ctx: ?*anyopaque, a: std.mem.Allocator, _: std.Io, _: []const []const u8, _: ?[]const u8, _: u32) anyerror!@import("../code_lookup/diagnose.zig").RunOutput {
        const s: *Saves = @ptrCast(@alignCast(ctx.?));
        if (s.n == 0) try s.dir.writeFile(io, .{ .sub_path = "a.py", .data = "x = 1\nmine = 2\n" });
        s.n += 1;
        return .{ .stdout = try a.dupe(u8, ""), .stderr = try a.dupe(u8, ""), .code = 0 };
    }
};

test "project: what the user saves while a checker runs is not written over" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.a();
    try b.put("a.py", "x = 1\n");
    var s: Saves = .{ .dir = b.p.dir };
    const runner: @import("../code_lookup/diagnose.zig").Runner = .{ .ctx = &s, .is_real = false, .run = Saves.run };
    b.p.runner = &runner;
    const r = try b.p.change(a, "a.py", "x = 1", "x = 10");
    try testing.expect(s.n > 0);
    try has(r.text, "a.py changed meanwhile: read it again.");
    try b.expect("a.py", "x = 1\nmine = 2\n");
    try testing.expect((try b.p.change(a, "a.py", "x = 1", "x = 10")).ok);
    try b.expect("a.py", "x = 10\nmine = 2\n");
    // and at the last moment, with the same length
    try testing.expectError(error.PathAlreadyExists, @import("whole.zig").put(io, b.p.dir, "a.py", "x = 11\nmine = 2\n", "no"));
    try testing.expectError(error.PathAlreadyExists, @import("whole.zig").put(io, b.p.dir, "a.py", null, "no"));
    try b.expect("a.py", "x = 10\nmine = 2\n");
}

test "project: a refusal says what to do instead" {
    if (win) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.a();
    try b.put("wide.ini", "\xff\xfen\x00=\x001\x00\n\x00");
    try has((try b.p.read(a, "wide.ini", 1, 10)).text, "wide.ini is UTF-16 text");
    try has((try b.p.change(a, "wide.ini", "n=1", "n=2")).text, "iconv -f UTF-16");
    try b.put("bin", "ab\x00c");
    try has((try b.p.read(a, "bin", 1, 10)).text, "binary file: a command can look into it");
    try b.put("ro", "keep\n");
    try b.p.dir.setFilePermissions(io, "ro", .fromMode(0o444), .{});
    if (std.c.geteuid() != 0) try has((try b.p.change(a, "ro", "keep", "gone")).text, "ro is read-only for you");
    try b.expect("ro", "keep\n");
    try has((try b.p.write(a, "ro/x", "x")).text, "a part of this path is a file");
    try b.p.dir.symLink(io, "l2", "l1", .{});
    try b.p.dir.symLink(io, "l1", "l2", .{});
    try has((try b.p.write(a, "l1", "x")).text, "leads in a circle");
    const f = try b.p.dir.createFile(io, "huge.log", .{});
    defer f.close(io);
    try f.setLength(io, 17 << 20);
    try has((try b.p.read(a, "huge.log", 1, 10)).text, "Use a command on it");
}

test "project: a new batch file gets the line ends that cmd needs, another one what the model wrote" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    try testing.expect((try b.p.write(b.a(), "run.CMD", "@echo off\n:x\n")).ok);
    try b.expect("run.CMD", "@echo off\r\n:x\r\n");
    try testing.expect((try b.p.write(b.a(), "run.sh", "true\n")).ok);
    try b.expect("run.sh", "true\n");
}

test "project: on Windows a path of the project in full counts, with either slash and in any case" {
    if (!win) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.a();
    try b.put("src/a.txt", "one\n");
    const slash = try std.mem.replaceOwned(u8, a, b.p.root, "\\", "/");
    for ([_][]const u8{ "src\\a.txt", try std.mem.concat(a, u8, &.{ slash, "/SRC/a.txt" }), try std.mem.concat(a, u8, &.{ try std.ascii.allocLowerString(a, b.p.root), "\\src\\a.txt" }) }) |p| try has((try b.p.read(a, p, 0, 100)).text, "one");
    for ([_][]const u8{ slash, ".\\" }) |p| try has((try b.p.read(a, p, 0, 100)).text, "src/");
    for ([_][]const u8{ "C:\\Windows\\win.ini", "\\\\box\\share\\x", "src\\a.txt::$DATA", "..\\x" }) |p| try testing.expect(!(try b.p.read(a, p, 0, 100)).ok);
}

test "project: a path that is not there names the file it likely meant" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.a();
    try b.put("src/main.zig", "one\n");
    try b.p.dir.createDirPath(io, "ignored");
    try b.p.dir.createDirPath(io, "node_modules");
    try b.put("ignored/main.zig", "x\n");
    try b.put("node_modules/main.zig", "x\n");
    try b.put(".gitignore", "ignored/\n");
    try testing.expectEqualStrings("main.zig: no such file. Did you mean: src/main.zig?", (try b.p.read(a, "main.zig", 1, 10)).text);
    try testing.expectEqualStrings("src/nope.zzz: no such file.", (try b.p.read(a, "src/nope.zzz", 1, 10)).text);
    const e = try b.p.change(a, "lib/main.zig", "one", "two");
    try testing.expect(!e.ok);
    try has(e.text, "Did you mean: src/main.zig?");
    const out = try b.p.read(a, "../main.zig", 1, 10);
    try testing.expect(!out.ok and std.mem.indexOf(u8, out.text, "Did you mean") == null);
}
