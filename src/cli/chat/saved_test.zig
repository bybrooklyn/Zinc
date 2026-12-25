//! What is written of a chat (saved.zig) beside a drive that hangs.
const std = @import("std");
const t = std.testing;
const io = t.io;
const win = @import("builtin").os.tag == .windows;
const rig = @import("coder_test.zig");
const says = rig.says;
const Store = @import("../../server/conv_store.zig").Store;
const Pen = @import("../../sys/pen.zig").Pen;
const saved = @import("saved.zig");

const Set = struct {
    g: rig.Rig,
    tmp: t.TmpDir,
    st: Store,
    pen: Pen,

    fn init(s: *Set, replies: []const []const u8) !void {
        try s.g.init(replies);
        s.tmp = t.tmpDir(.{});
        const dir = try s.tmp.dir.realPathFileAlloc(io, ".", s.g.ar.allocator());
        s.pen = .{ .gpa = t.allocator, .io = io };
        s.st = .{ .io = io, .dir = dir, .sync = false, .pen = &s.pen };
        s.g.k.project.undo.pen = &s.pen;
        s.g.c.store = &s.st;
        s.g.c.last_file = try std.fs.path.join(s.g.ar.allocator(), &.{ dir, "last.json" });
    }
    fn deinit(s: *Set) void {
        s.g.deinit();
        s.pen.end();
        s.tmp.cleanup();
    }
};

/// A drive that does not answer for up to 3 s (a large copy on btrfs beside it, 2026-12-24).
const Drive = struct {
    var back: std.atomic.Value(bool) = .init(false);
    var ms: usize = 0;
    fn hangs(_: std.mem.Allocator, _: std.Io, _: []const u8, _: []const u8) anyerror!void {
        while (!back.load(.acquire) and ms < 3000) : (ms += 1) std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
};

test "saved: while the drive hangs a message goes out, its step runs, and the next request, too; then all of it is there" {
    if (win) return error.SkipZigTest;
    var s: Set = undefined;
    try s.init(&.{ rig.calls(&.{.{ "write_file", "{\\\"path\\\":\\\"new.txt\\\",\\\"content\\\":\\\"1\\\"}" }}), says("Done.") });
    defer s.deinit();
    const c = &s.g.c;
    const a = s.g.ar.allocator();
    s.g.k.mode = .auto;
    c.leave.on = true;
    Drive.back.store(false, .release);
    s.pen.give(Drive.hangs, "", "");
    try c.send("make it");
    const waited = Drive.ms;
    try t.expectEqual(@as(usize, 2), s.g.s.seen.items.len);
    try t.expectEqualStrings("1", try s.g.file("new.txt"));
    try t.expect(waited < 3000 and s.pen.todo.items.len > 3); // nothing of it could be written yet
    const id = try a.dupe(u8, c.conv_id.?);
    try t.expectError(error.FileNotFound, s.tmp.dir.access(io, try std.mem.concat(a, u8, &.{ id, ".jsonl" }), .{}));
    Drive.back.store(true, .release);
    s.st.rest();
    for ([_][]const u8{ ".jsonl", ".sent", ".open" }) |e| try s.tmp.dir.access(io, try std.mem.concat(a, u8, &.{ id, e }), .{});
    c.leave.finish(c);
    s.st.rest();
    try t.expectError(error.FileNotFound, s.tmp.dir.access(io, try std.mem.concat(a, u8, &.{ id, ".open" }), .{}));
    try saved.resumeFrom(c, id);
    try t.expectEqual(@as(usize, 4), c.convo.msgs.items.len);
    try t.expect(try c.line("/undo")); // its account was written, too
    try t.expectError(error.FileNotFound, s.g.file("new.txt"));
}
