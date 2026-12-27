//! move.zig on real files in a temporary folder.
const std = @import("std");
const move = @import("move.zig");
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
        const root = try b.tmp.dir.realPathFileAlloc(io, ".", b.ar.allocator());
        b.p = try Project.open(testing.allocator, io, root);
    }

    fn deinit(b: *Box) void {
        b.p.deinit();
        b.ar.deinit();
        b.tmp.cleanup();
    }

    /// A file as the model has read it.
    fn file(b: *Box, name: []const u8, data: []const u8) !void {
        try b.tmp.dir.writeFile(io, .{ .sub_path = name, .data = data });
        try testing.expect((try b.p.read(b.ar.allocator(), name, 0, std.math.maxInt(u32))).ok);
    }

    fn text(b: *Box, name: []const u8) ![]const u8 {
        return b.tmp.dir.readFileAlloc(io, name, b.ar.allocator(), .limited(1 << 16));
    }

    /// Plan and make: what the model is told.
    fn run(b: *Box, path: []const u8, r: move.Ref) ![]const u8 {
        const a = b.ar.allocator();
        switch (try move.plan(&b.p, a, path, r)) {
            .no => |x| return x.text,
            .plan => |g| {
                if (g.src) |s| try testing.expect((try b.p.commit(a, s)).ok);
                const x = try b.p.commit(a, g.dst);
                try testing.expect(x.ok);
                return x.summary;
            },
        }
    }

    fn refused(b: *Box, path: []const u8, r: move.Ref, why: []const u8) !void {
        const got = try b.run(path, r);
        if (std.mem.indexOf(u8, got, why) == null) {
            std.debug.print("want \"{s}\" in: {s}\n", .{ why, got });
            return error.TestUnexpectedResult;
        }
    }
};

const src = "def one():\n    return 1111\n\ndef two():\n    return 2222\n\ndef three():\n    return 3333\n";

test "move: down and up in one file, by numbers and by text, with the new places" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    try b.file("a.py", src);
    try testing.expectEqualStrings("Moved lines 1-3 of a.py to lines 4-6; what followed them is at line 1 now.", try b.run("a.py", .{ .from = "a.py:1-3", .after = "6", .move = true }));
    try testing.expectEqualStrings("def two():\n    return 2222\n\ndef one():\n    return 1111\n\ndef three():\n    return 3333\n", try b.text("a.py"));
    // up, by text: the numbers are stale by now
    try b.refused("a.py", .{ .from = "a.py:4-6", .after = "0", .move = true }, "line numbers are stale: give old and until");
    // (by text a block ends with its last line that says something: the blank one stays)
    try testing.expectEqualStrings("Moved lines 4-5 of a.py to lines 1-2; what followed them is at line 6 now.", try b.run("a.py", .{ .from = "a.py", .old = "def one():", .until = "return 1111", .after = "0", .move = true }));
    try testing.expectEqualStrings("def one():\n    return 1111\ndef two():\n    return 2222\n\n\ndef three():\n    return 3333\n", try b.text("a.py"));
}

test "move: refused when nothing or nonsense would come of it" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    try b.file("a.py", src);
    try b.refused("a.py", .{ .from = "a.py:1-5", .after = "3", .move = true }, "after is inside the lines 1-5");
    try b.refused("a.py", .{ .from = "a.py:4-6", .after = "3", .move = true }, "stand there already");
    try b.refused("a.py", .{ .from = "a.py:4-6", .after = "6", .move = true }, "stand there already");
    try b.refused("a.py", .{ .from = "a.py:4-99" }, "has 8 lines");
    try b.refused("a.py", .{ .from = "a.py" }, "Give old and until");
    try b.refused("a.py", .{ .from = "a.py", .old = "    return" }, "3 times");
    try b.refused("a.py", .{ .from = "a.py", .old = "two():" }, "whole lines");
    try b.refused("a.py", .{ .from = "a.py:1", .after = "nothing like it" }, "after was not found");
    try b.refused("a.py", .{ .from = "none.py:1" }, "no such file");
    try b.refused("a.py", .{ .from = "../x.py:1" }, "");
    try b.refused(".git/config", .{ .from = "a.py:1" }, "read-only");
    try testing.expectEqualStrings(src, try b.text("a.py"));
}

test "move: across files, a new one, a copy, indentation" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    try b.file("a.py", src);
    try testing.expectEqualStrings("Moved lines 4-5 of a.py to the new file b.py, lines 1-2 there; what followed them in a.py is at line 4 now.", try b.run("b.py", .{ .from = "a.py", .old = "def two():", .until = "return 2222", .move = true }));
    try testing.expectEqualStrings("def two():\n    return 2222\n", try b.text("b.py"));
    try testing.expectEqualStrings("def one():\n    return 1111\n\n\ndef three():\n    return 3333\n", try b.text("a.py"));
    try testing.expectEqualStrings("Copied lines 1-2 of a.py to b.py, lines 3-4 there.", try b.run("b.py", .{ .from = "a.py", .old = "def one():", .until = "return 1111", .indent = 4 }));
    try testing.expectEqualStrings("def two():\n    return 2222\n    def one():\n        return 1111\n", try b.text("b.py"));
    try testing.expectEqualStrings("Copied lines 3-4 of b.py to lines 5-6; the originals start at line 3.", try b.run("b.py", .{ .from = "b.py", .old = "    def one():", .until = "return 1111", .indent = -4 }));
    try b.refused("b.py", .{ .from = "a.py", .old = "def one():", .until = "return 1111", .indent = -1 }, "indented by only 0");
}

test "move: a file has to have been read, both of them; a change since makes numbers stale" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    try b.tmp.dir.writeFile(io, .{ .sub_path = "a.py", .data = src });
    try b.file("b.py", "x = 1\n");
    try b.refused("b.py", .{ .from = "a.py:1-2" }, "a.py: read it first.");
    try b.tmp.dir.writeFile(io, .{ .sub_path = "c.py", .data = "y\n" });
    try b.refused("c.py", .{ .from = "b.py:1" }, "c.py: read it first.");
    try b.file("a.py", src);
    // somebody else changes it: numbers no, ends that still stand yes
    try b.tmp.dir.writeFile(io, .{ .sub_path = "a.py", .data = "import os\n" ++ src });
    try b.refused("b.py", .{ .from = "a.py:1-2" }, "stale");
    try testing.expectEqualStrings("Copied lines 2-3 of a.py to b.py, lines 2-3 there.", try b.run("b.py", .{ .from = "a.py", .old = "def one():", .until = "return 1111" }));
    // the model's own edit does the same; reading it again mends it
    try b.file("a.py", "import os\n" ++ src);
    try testing.expect((try b.p.change(b.ar.allocator(), "a.py", "1111", "1")).ok);
    try b.refused("b.py", .{ .from = "a.py:1", .after = "0" }, "stale");
    try testing.expect((try b.p.read(b.ar.allocator(), "a.py", 0, std.math.maxInt(u32))).ok);
    try testing.expectEqualStrings("Copied lines 1-1 of a.py to b.py, lines 1-1 there.", try b.run("b.py", .{ .from = "a.py:1", .after = "0" }));
}

test "move: no newline at the end, CRLF, a byte order mark" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    try b.file("a.txt", "one\ntwo\nthree");
    _ = try b.run("a.txt", .{ .from = "a.txt:3", .after = "0", .move = true });
    try testing.expectEqualStrings("three\none\ntwo", try b.text("a.txt"));
    try b.file("a.txt", "three\none\ntwo");
    _ = try b.run("a.txt", .{ .from = "a.txt:1", .move = true });
    try testing.expectEqualStrings("one\ntwo\nthree", try b.text("a.txt"));
    try b.file("d.txt", "\xef\xbb\xbfa\r\nb\r\n");
    try b.file("a.txt", "one\ntwo\nthree");
    _ = try b.run("d.txt", .{ .from = "a.txt:2-3", .after = "0", .move = true });
    try testing.expectEqualStrings("\xef\xbb\xbftwo\r\nthree\r\na\r\nb\r\n", try b.text("d.txt"));
    try testing.expectEqualStrings("one", try b.text("a.txt"));
    try b.file("d.txt", "\xef\xbb\xbfa\r\nb\r\n");
    _ = try b.run("e.txt", .{ .from = "d.txt:1-2" });
    try testing.expectEqualStrings("a\r\nb\r\n", try b.text("e.txt"));
}
