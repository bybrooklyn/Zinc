//! Files under a directory, never outside it: openat2 RESOLVE_BENEATH on Linux (std's
//! `resolve_beneath` is ignored there, so a symlink could lead anywhere), openat
//! O_RESOLVE_BENEATH on macOS 15+. Elsewhere, and on a macOS that ignores the flag, refused.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const File = std.Io.File;
const fd_t = std.c.fd_t;
const win = builtin.os.tag == .windows;
const bw = @import("../../operating_systems/windows/beneath_win.zig");

const How = extern struct { flags: u64, mode: u64, resolve: u64 };
const no_magiclinks = 0x02;
const no_symlinks = 0x04;
const beneath = 0x08;

const Op = enum { read, dir, create, folder, names };

/// False on a Linux older than 5.6: no file of a project or a workspace opens there.
pub fn works() bool {
    if (builtin.os.tag != .linux) return true;
    const fd = open2(std.c.AT.FDCWD, ".", .dir) catch |e| return e != error.NeedsLinux5_6;
    _ = std.c.close(fd);
    return true;
}

test "the kernel here has openat2" {
    try std.testing.expect(works());
}

fn open2(dir: fd_t, rel: []const u8, op: Op) !fd_t {
    var buf: [std.fs.max_path_bytes:0]u8 = undefined;
    if (rel.len >= buf.len) return error.NameTooLong;
    @memcpy(buf[0..rel.len], rel);
    buf[rel.len] = 0;
    const mode: c_uint = if (op == .create) 0o644 else 0;
    if (builtin.os.tag == .linux) {
        const f: linux.O = switch (op) {
            .read => .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true },
            .dir, .folder => .{ .DIRECTORY = true, .PATH = true, .CLOEXEC = true },
            .names => .{ .DIRECTORY = true, .CLOEXEC = true },
            .create => .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NONBLOCK = true, .CLOEXEC = true },
        };
        const how: How = .{ .flags = @as(u32, @bitCast(f)), .mode = mode, .resolve = beneath | no_magiclinks | @as(u64, if (op == .folder or op == .names) no_symlinks else 0) };
        const r = linux.syscall4(.openat2, @as(usize, @bitCast(@as(isize, dir))), @intFromPtr(&buf), @intFromPtr(&how), @sizeOf(How));
        return switch (linux.errno(r)) {
            .SUCCESS => @intCast(r),
            .NOENT => error.FileNotFound,
            .XDEV, .LOOP, .ACCES, .PERM => error.AccessDenied,
            .ISDIR => error.IsDir,
            .NOTDIR => error.NotDir,
            .NXIO => error.NotAFile,
            .NOSYS => error.NeedsLinux5_6, // openat2 came in Linux 5.6; an unsafe plain open is not a fallback
            else => error.Unexpected,
        };
    }
    if (!builtin.os.tag.isDarwin() or !darwinBeneath(dir)) return error.AccessDenied;
    const f: std.c.O = switch (op) {
        .read => .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true, .RESOLVE_BENEATH = true },
        .dir => .{ .DIRECTORY = true, .CLOEXEC = true, .RESOLVE_BENEATH = true },
        .folder, .names => .{ .DIRECTORY = true, .CLOEXEC = true, .RESOLVE_BENEATH = true, .ALERT = true }, // this bit is O_NOFOLLOW_ANY in open(2)
        .create => .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NONBLOCK = true, .CLOEXEC = true, .RESOLVE_BENEATH = true },
    };
    const r = std.c.openat(dir, &buf, f, mode);
    if (r >= 0) return r;
    return switch (@as(u16, @backingInt(std.c.errno(r)))) {
        @backingInt(std.c.E.NOENT) => error.FileNotFound,
        107, @backingInt(std.c.E.LOOP), @backingInt(std.c.E.ACCES), @backingInt(std.c.E.PERM) => error.AccessDenied, // 107: ENOTCAPABLE
        @backingInt(std.c.E.ISDIR) => error.IsDir,
        @backingInt(std.c.E.NOTDIR) => error.NotDir,
        @backingInt(std.c.E.NXIO) => error.NotAFile,
        else => error.Unexpected,
    };
}

var honored: std.atomic.Value(u8) = .init(0); // 0 unknown, 1 yes, 2 no

/// Whether this macOS honors O_RESOLVE_BENEATH (15+; older ones ignore the bit): ".." must fail.
fn darwinBeneath(dir: fd_t) bool {
    switch (honored.load(.acquire)) {
        1 => return true,
        2 => return false,
        else => {},
    }
    const r = std.c.openat(dir, "..", .{ .DIRECTORY = true, .CLOEXEC = true, .RESOLVE_BENEATH = true }, @as(c_uint, 0));
    if (r >= 0) _ = std.c.close(r);
    honored.store(if (r < 0) 1 else 2, .release);
    return r < 0;
}

/// A regular file only: a FIFO would hang the reader.
fn regular(io: std.Io, fd: fd_t) !File {
    const f: File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    errdefer f.close(io);
    switch ((try f.stat(io)).kind) {
        .file => return f,
        .directory => return error.IsDir, // as on Windows
        else => return error.NotAFile,
    }
}

pub fn openRead(io: std.Io, dir: std.Io.Dir, rel: []const u8) !File {
    if (win) return bw.openRead(io, dir, rel);
    return regular(io, try open2(dir.handle, rel, .read));
}

/// The folder `rel` below `dir`, to work in; on Linux by no link at all.
pub fn folder(dir: std.Io.Dir, rel: []const u8) !std.Io.Dir {
    return .{ .handle = try open2(dir.handle, rel, .folder) };
}

/// The folder that `real` names, a path under `dir` with its links followed, to list what is in it.
/// It is opened through no link: a command could put one there since.
pub fn names(io: std.Io, dir: std.Io.Dir, real: []const u8) !std.Io.Dir {
    if (win) return dir.openDir(io, real, .{ .iterate = true });
    return .{ .handle = try open2(dir.handle, real, .names) };
}

/// Create (or truncate) `rel`, making its parent directories, all beneath `dir`.
pub fn create(io: std.Io, dir: std.Io.Dir, rel: []const u8) !File {
    if (win) return bw.create(io, dir, rel);
    try folders(dir, rel, .dir);
    return regular(io, try open2(dir.handle, rel, .create));
}

/// Make the folders over `rel` that are not there. `.folder`: through no link on the way.
pub fn folders(dir: std.Io.Dir, rel: []const u8, how: enum { dir, folder }) !void {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, rel, i, '/')) |s| : (i = s + 1) {
        if (s == i) continue;
        const parent = if (i == 0) dir.handle else try open2(dir.handle, rel[0 .. i - 1], if (how == .folder) .folder else .dir);
        defer if (i != 0) {
            _ = std.c.close(parent);
        };
        var nb: [256:0]u8 = undefined;
        if (s - i >= nb.len) return error.NameTooLong;
        @memcpy(nb[0 .. s - i], rel[i..s]);
        nb[s - i] = 0;
        const rc = std.c.mkdirat(parent, &nb, 0o755);
        if (rc != 0) switch (std.c.errno(rc)) {
            .EXIST => {},
            .NOSPC => return error.NoSpaceLeft,
            .DQUOT => return error.DiskQuota,
            else => return error.AccessDenied,
        };
    }
}

test "symlinks out of the directory and FIFOs are refused" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // Windows: symlinks need privilege, no FIFOs
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "w/in");
    var w = try tmp.dir.openDir(io, "w", .{});
    defer w.close(io);
    try tmp.dir.writeFile(io, .{ .sub_path = "secret", .data = "s" });
    try w.symLink(io, "../secret", "out", .{});
    try w.symLink(io, "..", "up", .{});
    try w.symLink(io, "in", "alias", .{});
    try std.testing.expectError(error.AccessDenied, openRead(io, w, "out"));
    try std.testing.expectError(error.AccessDenied, openRead(io, w, "../secret"));
    try std.testing.expectError(error.AccessDenied, create(io, w, "out"));
    try std.testing.expectError(error.AccessDenied, create(io, w, "up/x/y"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "x", .{}));
    const f = try create(io, w, "alias/a/b.txt"); // a link that stays inside is fine
    f.close(io);
    try w.access(io, "in/a/b.txt", .{});
    try std.testing.expectEqual(@as(c_int, 0), mkfifoat(w.handle, "fifo", 0o644));
    try std.testing.expectError(error.NotAFile, openRead(io, w, "fifo"));
}

extern "c" fn mkfifoat(dir: fd_t, path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "reading a directory says it is one" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "d");
    try std.testing.expectError(error.IsDir, openRead(io, tmp.dir, "d"));
}
