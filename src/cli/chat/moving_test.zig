//! edit_file with `from` in a chat (moving.zig).
const std = @import("std");
const coder = @import("coder.zig");
const moving = @import("moving.zig");
const rig = @import("coder_test.zig");
const Rig = rig.Rig;
const calls = rig.calls;
const says = rig.says;
const has = rig.has;
const testing = std.testing;
const io = testing.io;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;
const pc = @import("../../sys/pc.zig").c;

const mv = "{\\\"path\\\":\\\"b.py\\\",\\\"from\\\":\\\"a.py\\\",\\\"old\\\":\\\"def two():\\\",\\\"until\\\":\\\"return 2222\\\",\\\"move\\\":\\\"True\\\"}";
const src = "def one():\n    return 1111\ndef two():\n    return 2222\n";
const both = calls(&.{ .{ "read_file", "{\\\"paths\\\":[\\\"a.py\\\"]}" }, .{ "edit_file", mv } });

test "moving: the tools differ by what is told of from, and by nothing else" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const off = coder.toolsJson(.{ .run = true, .user = true });
    const on = try moving.with(a, off);
    _ = try std.json.parseFromSliceLeaky(std.json.Value, a, on, .{});
    try has(on, "\"move\":{\"type\":\"boolean\"}");
    try testing.expect(std.mem.indexOf(u8, off, "\"from\"") == null);
    try testing.expect(on.len - off.len < 700);
}

test "moving: off without ZINC_MOVE, and from is then no more than any unknown word" {
    if (@import("builtin").os.tag == .windows or pc.getenv("ZINC_MOVE") != null) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{ both, says("ok") });
    defer g.deinit();
    try g.tmp.dir.writeFile(io, .{ .sub_path = "a.py", .data = src });
    g.k.mode = .auto;
    try g.c.send("go");
    // edit_file goes out byte for byte as it is written
    const t = coder.toolsJson(.{});
    try has(g.s.seen.items[0], t[std.mem.indexOf(u8, t, "\"name\":\"edit_file\"").?..std.mem.indexOf(u8, t, "\"name\":\"write_file\"").?]);
    try testing.expect(std.mem.indexOf(u8, g.s.seen.items[0], "\"after\":{") == null);
    try has(g.s.seen.items[1], "new is missing");
    try testing.expectEqualStrings(src, try g.file("a.py"));
}

test "moving: asked once in Manual, both files change, /undo takes both back" {
    if (@import("builtin").os.tag == .windows or pc.getenv("ZINC_MOVE") != null) return error.SkipZigTest;
    _ = setenv("ZINC_MOVE", "1", 1);
    defer _ = unsetenv("ZINC_MOVE");
    var g: Rig = undefined;
    try g.init(&.{ both, says("ok"), both, says("ok") });
    defer g.deinit();
    try g.tmp.dir.writeFile(io, .{ .sub_path = "a.py", .data = src });
    g.answers = &.{"n"};
    try g.c.send("go");
    try has(g.s.seen.items[0], "\"after\":{");
    try has(g.s.seen.items[1], "The user said no");
    try testing.expectError(error.FileNotFound, g.file("b.py"));
    try testing.expectEqualStrings(src, try g.file("a.py"));
    g.answers = &.{"y"};
    try g.c.send("again");
    try has(g.s.seen.items[3], "Moved lines 3-4 of a.py to the new file b.py, lines 1-2 there; they were the last lines, a.py has 2 now.");
    try testing.expectEqualStrings("def two():\n    return 2222\n", try g.file("b.py"));
    try testing.expectEqualStrings("def one():\n    return 1111\n", try g.file("a.py"));
    _ = try g.c.run(.undo);
    try testing.expectEqualStrings(src, try g.file("a.py"));
    try testing.expectError(error.FileNotFound, g.file("b.py"));
}
