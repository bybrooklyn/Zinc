//! A folder held open, so that work goes on in that one and not in what its name leads to later.
//! A path is only a name: whoever can write in the folder above can put a link in its place
//! between a check and the work that was checked (audit of 2026-12-24, cli/mcp_server).
const std = @import("std");
const linux = std.os.linux;
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;
const is_linux = @import("builtin").os.tag == .linux;

pub const Held = struct {
    dir: Dir,
    id: Id,

    pub const Id = struct { dev: u64 = 0, ino: u64 };

    /// `path` is a full one. No part of it may be a link.
    pub fn of(io: std.Io, path: []const u8) !Held {
        const d = try open(io, path);
        errdefer d.close(io);
        return .{ .dir = d, .id = try idOf(io, d) };
    }

    /// The folder that is open as `d`, for as long as that is. Null where it cannot be told.
    pub fn from(io: std.Io, d: Dir, path: []const u8) ?Held {
        if (comptime !is_linux) return null;
        const h: Held = .{ .dir = d, .id = idOf(io, d) catch return null };
        return if (h.still(io, path)) h else null;
    }

    fn open(io: std.Io, path: []const u8) !Dir {
        if (!std.fs.path.isAbsolute(path)) return error.NotThere;
        if (comptime is_linux) {
            const top = try Dir.openDirAbsolute(io, "/", .{});
            defer top.close(io);
            const rel = std.mem.trimStart(u8, path, "/");
            return .{ .handle = try @import("../undo/listing.zig").openIn(top.handle, if (rel.len > 0) rel else ".", .{ .PATH = true, .DIRECTORY = true, .CLOEXEC = true }) };
        }
        const d = try Dir.openDirAbsolute(io, path, .{ .follow_symlinks = false });
        errdefer d.close(io);
        var b: [std.fs.max_path_bytes]u8 = undefined; // where it really is: the same, if there was no link
        if (!std.mem.eql(u8, b[0..try d.realPath(io, &b)], path)) return error.NotThere;
        return d;
    }

    pub fn idOf(io: std.Io, d: Dir) !Id {
        if (comptime !is_linux) return .{ .ino = @intCast((try d.stat(io)).inode) };
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(d.handle, "", linux.AT.EMPTY_PATH, .{ .INO = true, .TYPE = true }, &st)) != .SUCCESS) return error.NotThere;
        return .{ .dev = @as(u64, st.dev_major) << 32 | st.dev_minor, .ino = st.ino };
    }

    pub fn close(h: *const Held, io: std.Io) void {
        h.dir.close(io);
    }

    /// Whether `d` is this very folder.
    pub fn is(h: *const Held, io: std.Io, d: Dir) bool {
        return std.meta.eql(h.id, idOf(io, d) catch return false);
    }

    /// Whether `path` leads here still, and through no link.
    pub fn still(h: *const Held, io: std.Io, path: []const u8) bool {
        const d = open(io, path) catch return false;
        defer d.close(io);
        return h.is(io, d);
    }
};

pub var can: std.atomic.Value(u8) = .init(0); // 0: not known yet

/// Whether this bwrap can bind a folder that is open here (0.10 and later), not only a path.
pub fn binds(a: Allocator, io: std.Io, bwrap: []const u8) bool {
    if (can.load(.acquire) == 0) {
        const r = std.process.run(a, io, .{ .argv = @import("../permissions/apart.zig").argv(a, &.{ bwrap, "--help" }) catch return false, .stdout_limit = .limited(1 << 16), .stderr_limit = .limited(1 << 16) }) catch return false;
        can.store(if (std.mem.indexOf(u8, r.stdout, "--bind-fd") != null or std.mem.indexOf(u8, r.stderr, "--bind-fd") != null) 1 else 2, .release);
    }
    return can.load(.acquire) == 1;
}

test "held: a folder is known again, and a link in any part of its path is no way to it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const top = try t.dir.realPathFileAlloc(io, ".", a);
    for ([_][]const u8{ "p/sub/in", "other/in" }) |d| try t.dir.createDirPath(io, d);
    const sub = try std.fs.path.join(a, &.{ top, "p/sub" });
    const h = try Held.of(io, sub);
    defer h.close(io);
    const d = try t.dir.openDir(io, "p/sub", .{});
    defer d.close(io);
    try std.testing.expect(h.is(io, d) and h.still(io, sub) and !h.is(io, t.dir));
    try t.dir.rename("p/sub", t.dir, "p/old", io);
    try std.testing.expect(!h.still(io, sub)); // nothing there
    try t.dir.createDirPath(io, "p/sub/in");
    try std.testing.expect(!h.still(io, sub)); // another folder
    try t.dir.deleteTree(io, "p/sub");
    try t.dir.symLink(io, "old", "p/sub", .{});
    try std.testing.expect(!h.still(io, sub)); // the same one, by a link
    try std.testing.expect(h.still(io, try std.fs.path.join(a, &.{ top, "p/old" })));
    for ([_][]const u8{ "p/sub", "p/sub/in", "none", "" }) |x| if (Held.of(io, if (x.len > 0) try std.fs.path.join(a, &.{ top, x }) else "p")) |g| {
        g.close(io);
        return error.TestUnexpectedResult;
    } else |_| {};
}

test "held: the sandbox works in the folder that is open, and gets no handle that leads out of it" {
    const io = std.testing.io;
    const shell = @import("../shell/shell.zig");
    if (@import("../sandbox/sandbox.zig").check(std.testing.allocator, io) != null) return error.SkipZigTest;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const u8{ "p", "c", "other" }) |d| try t.dir.createDirPath(io, d);
    try t.dir.writeFile(io, .{ .sub_path = "secret", .data = "OUTSIDE" });
    const top = try t.dir.realPathFileAlloc(io, ".", a);
    var o: shell.Options = .{ .root = try std.fs.path.join(a, &.{ top, "p" }), .cache = try std.fs.path.join(a, &.{ top, "c" }), .command = "touch made; for p in self 1 2; do for f in /proc/$p/fd/*; do cat $f/../secret 2>/dev/null; done; done; ls" };
    const h = try Held.of(io, o.root);
    defer h.close(io);
    o.held = h;
    const r = try shell.run(a, io, o);
    try std.testing.expectEqualStrings("made\n", r.text);
    try t.dir.access(io, "p/made", .{});
    o.look = true;
    o.command = "touch more 2>/dev/null || echo no";
    try std.testing.expectEqualStrings("no\n", (try shell.run(a, io, o)).text);
    // its name leads to another folder now
    try t.dir.rename("p", t.dir, "old", io);
    try t.dir.symLink(io, "other", "p", .{});
    try std.testing.expectError(error.FolderMoved, shell.run(a, io, o));
}
