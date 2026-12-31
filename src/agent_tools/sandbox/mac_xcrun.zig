//! Apple's git, cc, make and python3 are small programs that ask `xcrun` where the real ones are.
//! It takes half a second for each, and keeps the answers in $TMPDIR/xcrun_db. A command's $TMPDIR
//! is new with each chat, so the file is kept beside the caches and put there again.
//! Both folders are the commands' own: no link of theirs is followed, in or out.
const std = @import("std");
const beneath = @import("../files/beneath.zig");
const Dir = std.Io.Dir;
const name = "xcrun_db";
const most = 1 << 20;

/// Before a command, `from` the caches; after it, `to` them.
pub fn carry(a: std.mem.Allocator, io: std.Io, from: []const u8, to: []const u8) void {
    copy(a, io, from, to) catch {};
}

fn copy(a: std.mem.Allocator, io: std.Io, from: []const u8, to: []const u8) !void {
    var d = try Dir.cwd().openDir(io, from, .{ .follow_symlinks = false });
    defer d.close(io);
    var e = try Dir.cwd().openDir(io, to, .{ .follow_symlinks = false });
    defer e.close(io);
    const f = try beneath.openRead(io, d, name);
    defer f.close(io);
    const st = try f.stat(io);
    if (st.size == 0 or st.size > most) return;
    if (e.statFile(io, name, .{ .follow_symlinks = false })) |old| {
        if (old.kind == .file and old.size >= st.size) return; // it only grows
    } else |_| {}
    const s = try a.alloc(u8, @intCast(st.size));
    defer a.free(s);
    if (try f.readPositionalAll(io, s, 0) != s.len) return;
    var b: [40]u8 = undefined;
    var r: [8]u8 = undefined;
    io.random(&r);
    const tmp = try std.fmt.bufPrint(&b, ".{s}-{x}", .{ name, r });
    try e.writeFile(io, .{ .sub_path = tmp, .data = s, .flags = .{ .exclusive = true } });
    e.rename(tmp, e, name, io) catch e.deleteFile(io, tmp) catch {};
}

test "mac xcrun: the file is carried over, and no link leads it anywhere" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const a = std.testing.allocator;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    for ([_][]const u8{ "home", "tmp" }) |d| try t.dir.createDirPath(io, d);
    var pb: [2][std.fs.max_path_bytes]u8 = undefined;
    const home = pb[0][0..try t.dir.realPathFile(io, "home", &pb[0])];
    const tmp = pb[1][0..try t.dir.realPathFile(io, "tmp", &pb[1])];
    try t.dir.writeFile(io, .{ .sub_path = "login", .data = "secret" });
    try t.dir.symLink(io, "../login", "tmp/xcrun_db", .{}); // a command's
    carry(a, io, tmp, home);
    try std.testing.expectError(error.FileNotFound, t.dir.access(io, "home/xcrun_db", .{}));
    try t.dir.writeFile(io, .{ .sub_path = "home/xcrun_db", .data = "db" });
    carry(a, io, home, tmp);
    var b: [8]u8 = undefined;
    try std.testing.expectEqualStrings("db", try t.dir.readFile(io, "tmp/xcrun_db", &b));
    try std.testing.expectEqualStrings("secret", try t.dir.readFile(io, "login", &b));
}
