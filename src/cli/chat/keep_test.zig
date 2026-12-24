//! A provider keeps what it has read of a chat, and reading it again costs a fifth as much or
//! less; the newest Claude also ties its thinking to all that stood before it. So a chat's
//! requests go on from each other: what was sent once is not changed any more.
const std = @import("std");
const t = std.testing;
const win = @import("builtin").os.tag == .windows;
const rig = @import("coder_test.zig");
const calls = rig.calls;
const says = rig.says;
const has = rig.has;
const Two = @import("who_test.zig").Two;

test "keep: /compact with a model that calls a tool all the same: it is told again, and nothing is run" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &.{
        .{ .body = comptime says("a.txt has one line.") },
        .{ .body = comptime calls(&.{.{ "write_file", "{\\\"path\\\":\\\"notes.md\\\",\\\"content\\\":\\\"x\\\"}" }}) },
        .{ .body = comptime says("The user asked what a.txt holds. It has one line, and nothing is left to do.") },
    });
    defer s.deinit();
    try s.connect();
    try s.w.use(&s.g.r, "at-x/big");
    try s.g.c.changed();
    s.g.k.mode = .auto;
    try s.g.c.send("what is in a.txt?");
    try t.expect(try s.g.c.line("/compact"));
    try t.expectEqual(@as(usize, 3), s.f.seen.items.len);
    try has(s.f.seen.items[2].body, "Not run. No tool now");
    try has(s.g.out.written(), "made room");
    const m = s.g.c.convo.msgs.items;
    try t.expect(m.len == 2 and std.mem.endsWith(u8, m[1].content, "nothing is left to do."));
    try t.expectError(error.FileNotFound, s.g.tmp.dir.access(t.io, "notes.md", .{}));
}
