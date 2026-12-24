//! `search` as the model calls it (never a question, also in manual mode) and /find.
const std = @import("std");
const testing = std.testing;
const io = testing.io;
const t = @import("coder_test.zig");

test "find: the model searches without being asked, and /find shows file:line rows" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // the scripted server is POSIX sockets
    var g: t.Rig = undefined;
    try g.init(&.{
        t.calls(&.{.{ "search", "{\\\"pattern\\\":\\\"tw.\\\",\\\"glob\\\":\\\"*.txt\\\"}" }}),
        t.says("found"),
    });
    defer g.deinit();
    try g.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\ntwo\n" });
    try g.tmp.dir.writeFile(io, .{ .sub_path = "b.md", .data = "two\n" });
    try testing.expect(g.k.mode == .manual); // an edit or a command would ask now, and nobody answers
    try g.c.send("where is two");
    try t.has(g.s.seen.items[1], "a.txt\\n2: two\\n");
    try testing.expect(std.mem.indexOf(u8, g.s.seen.items[1], "b.md") == null);
    try t.has(g.out.written(), "Searched \"tw.\": 1 hit in 1 file");
    _ = try g.c.run(.{ .find = "TWO" });
    try testing.expect(std.mem.indexOf(u8, g.out.written(), "a.txt:2") == null); // a capital: case counts
    _ = try g.c.run(.{ .find = "two" });
    try t.has(g.out.written(), "a.txt:2  two");
    try t.has(g.out.written(), "b.md:1  two");
}
