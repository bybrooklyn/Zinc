//! /tmp is one folder in a chat, under one name: for a command, whether it runs as the user or not, for
//! read_file and write_file, and for subagents. It is a folder of the chat's own (coder.zig, `tmp`): on
//! Linux a command finds it at /tmp by itself, where it does not run as the user. Else, and on macOS, its
//! real path goes into the command, and /tmp stands in what is printed. A file of the system's own /tmp
//! that the chat has none of keeps its place.
const std = @import("std");
const places = @import("places.zig");
const Allocator = std.mem.Allocator;

const before = " \t\n;&|()<>='\":,`{[@";
const after = " \t\n;&|()<>'\"`:,}]*?";

/// The command with the folder's real path where it says /tmp.
pub fn there(a: Allocator, io: std.Io, cmd: []const u8, own: []const u8) ![]const u8 {
    for (own) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "/._-+", ch) == null) return cmd; // (it would need quotes)
    var out: std.ArrayList(u8) = .empty;
    var from: usize = 0;
    var it: Names = .{ .s = cmd };
    while (it.next()) |n| {
        if (try system(a, io, n.name, own)) continue;
        try out.appendSlice(a, cmd[from..n.at]);
        try out.appendSlice(a, own);
        from = n.at + 4;
    }
    if (from == 0) return cmd;
    try out.appendSlice(a, cmd[from..]);
    return out.items;
}

/// Whether the command names a file that only the system's /tmp has: there it has to run as the user.
pub fn theirs(a: Allocator, io: std.Io, cmd: []const u8, own: []const u8) !bool {
    var it: Names = .{ .s = cmd };
    while (it.next()) |n| if (try system(a, io, n.name, own)) return true;
    return false;
}

/// `name`: the first one behind /tmp/.
pub fn system(a: Allocator, io: std.Io, name: []const u8, own: []const u8) !bool {
    if (name.len == 0 or name.len > places.longest or std.mem.eql(u8, name, "..")) return false;
    std.Io.Dir.cwd().access(io, try std.fs.path.join(a, &.{ own, name }), .{}) catch {
        std.Io.Dir.cwd().access(io, try std.fs.path.join(a, &.{ "/tmp", name }), .{}) catch return false;
        return true;
    };
    return false;
}

/// What was printed, with /tmp for the folder's real path.
pub fn here(a: Allocator, text: []const u8, own: []const u8) ![]const u8 {
    return if (own.len < 2 or std.mem.indexOf(u8, text, own) == null) text else std.mem.replaceOwned(u8, a, text, own, "/tmp");
}

const Names = struct {
    s: []const u8,
    i: usize = 0,

    fn next(n: *Names) ?struct { at: usize, name: []const u8 } {
        while (std.mem.indexOfPos(u8, n.s, n.i, "/tmp")) |at| {
            n.i = at + 4;
            if (at > 0 and std.mem.indexOfScalar(u8, before, n.s[at - 1]) == null) continue; // /var/tmp, a//tmp
            if (n.i < n.s.len and n.s[n.i] != '/' and std.mem.indexOfScalar(u8, after, n.s[n.i]) == null) continue; // /tmpfs
            if (n.i >= n.s.len or n.s[n.i] != '/') return .{ .at = at, .name = "" };
            const rest = std.mem.trimStart(u8, n.s[n.i..], "/");
            const end = std.mem.indexOfAny(u8, rest, after ++ "/$\\") orelse rest.len;
            return .{ .at = at, .name = if (end < rest.len and std.mem.indexOfScalar(u8, "$*?\\", rest[end]) != null) "" else rest[0..end] };
        }
        return null;
    }
};

test "scratch: /tmp is the chat's folder in a command, but for what only the system's has" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][2][]const u8{
        .{ "python3 /tmp/zq.py > /tmp/zq.txt", "python3 /h/o/zq.py > /h/o/zq.txt" },
        .{ "cd /tmp && ls", "cd /h/o && ls" },
        .{ "cat <<E > /tmp/zq-a\nopen('/tmp/zq-b')\nE", "cat <<E > /h/o/zq-a\nopen('/h/o/zq-b')\nE" },
        .{ "gh pr create --body-file=/tmp/zq.md", "gh pr create --body-file=/h/o/zq.md" },
        .{ "curl -d @/tmp/zq localhost", "curl -d @/h/o/zq localhost" },
        .{ "ls /tmp/*.log \"/tmp/$X\"", "ls /h/o/*.log \"/h/o/$X\"" },
        .{ "ls /var/tmp/x /tmpfs/y ./tmp a/tmp/b", "ls /var/tmp/x /tmpfs/y ./tmp a/tmp/b" },
        .{ "make", "make" },
    }) |t| try std.testing.expectEqualStrings(t[1], try there(a, io, t[0], "/h/o"));
    try std.testing.expectEqualStrings("ls /tmp/x", try there(a, io, "ls /tmp/x", "/h/my notes")); // (then as before)
    try std.testing.expectEqualStrings("wrote /tmp/x.py", try here(a, "wrote /h/o/x.py", "/h/o"));
    // the system's own
    const name = try std.fmt.allocPrint(a, "zinc-scratch-{d}", .{std.Io.Clock.real.now(io).nanoseconds});
    const path = try std.fs.path.join(a, &.{ "/tmp", name });
    const f = std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true }) catch return error.SkipZigTest;
    f.close(io);
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};
    const cmd = try std.fmt.allocPrint(a, "cat {s}", .{path});
    try std.testing.expect(try theirs(a, io, cmd, "/h/o"));
    try std.testing.expectEqualStrings(cmd, try there(a, io, cmd, "/h/o"));
    try std.testing.expect(!try theirs(a, io, "cat /tmp/zinc-nothing-of-that-name", "/h/o"));
}
