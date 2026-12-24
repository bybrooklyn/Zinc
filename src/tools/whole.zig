//! A file of the project written whole or not at all (project.zig). The new text goes into a file
//! without a name in the same folder, reaches the drive, and then takes the old one's place, so a
//! full drive or a lost power supply leaves the old file or the new one, never a part. Mode,
//! owner, ACLs and other attributes go with it. A file with a second name, somebody else's, or in
//! a folder that lets nobody add one is written in place, and gets its old text back when that
//! fails. 3 ms on an NVMe drive with btrfs, nearly all of it the wait for the drive.
const std = @import("std");
const builtin = @import("builtin");
const beneath = @import("beneath.zig");
const linux = std.os.linux;
const Dir = std.Io.Dir;
const File = std.Io.File;
const is_linux = builtin.os.tag == .linux;

/// For tests: as on a drive that has no files without a name; and no hard links or renames that
/// spare what is there, either (exFAT, some network drives).
pub var drive: enum { good, named, poor } = .good;

/// `old`: what is in the file now; null: there is none. `rel` has no link in it (Project.plain).
/// error.PathAlreadyExists: something else is in it by now, and stays.
/// error.Torn: neither the new text nor the old one is whole in it. After any other error all is
/// as it was.
pub fn put(io: std.Io, dir: Dir, rel: []const u8, old: ?[]const u8, new: []const u8) !void {
    if (builtin.os.tag == .windows) return windows(io, dir, rel, old, new);
    if (old == null) try beneath.folders(dir, rel);
    const at = try beneath.folder(dir, std.fs.path.dirname(rel) orelse ".");
    defer at.close(io);
    const name = std.fs.path.basename(rel);
    const f: ?File = if (old == null) null else try at.openFile(io, name, .{ .mode = .read_write, .follow_symlinks = false, .allow_directory = false });
    defer if (f) |x| x.close(io);
    const was: ?File.Stat = if (f) |x| try x.stat(io) else null;
    if (was) |s| {
        if (s.kind != .file or !try holds(io, f.?, old.?)) return error.PathAlreadyExists;
        if (s.nlink > 1) return within(io, f.?, old.?, new);
    }
    var last: anyerror = undefined;
    for ([_]bool{ drive != .good or !is_linux, true }) |with_name| {
        if (beside(io, at, name, f, was, new, with_name)) |_| return else |e| switch (e) {
            error.NoSpaceLeft, error.DiskQuota, error.FileTooBig, error.InputOutput, error.HardwareFailure, error.PathAlreadyExists => return e,
            else => last = e,
        }
    }
    if (f) |x| return within(io, x, old.?, new);
    if (last == error.AccessDenied or last == error.PermissionDenied) return last;
    const x = try at.createFile(io, name, .{ .exclusive = true, .permissions = .fromMode(0o644) }); // there is nothing to lose
    defer x.close(io);
    errdefer at.deleteFile(io, name) catch {};
    try write(io, x, new);
}

fn beside(io: std.Io, at: Dir, name: []const u8, f: ?File, was: ?File.Stat, new: []const u8, with_name: bool) !void {
    var b: [48]u8 = undefined;
    var rnd: [4]u8 = undefined;
    io.random(&rnd);
    // a dot and no known ending: nothing that watches the folder takes it for a source file
    const tmp = try std.fmt.bufPrint(&b, ".zn-{d}-{x}", .{ @import("../sys/pc.zig").c.getpid(), &rnd });
    const mode: File.Permissions = .fromMode(if (f == null) 0o644 else 0o600);
    var there = with_name;
    const t = if (with_name) try at.createFile(io, tmp, .{ .read = true, .exclusive = true, .permissions = mode }) else try unnamed(at, mode.toMode());
    defer t.close(io);
    errdefer if (there) at.deleteFile(io, tmp) catch {};
    if (f) |x| try alike(io, x, t, was.?);
    try write(io, t, new);
    if (f == null and drive == .poor) return error.OperationUnsupported;
    if (f == null) return if (there) at.renamePreserve(tmp, at, name, io) else t.hardLink(io, at, name, .{});
    if (!there) try t.hardLink(io, at, tmp, .{});
    there = true;
    const now = try at.statFile(io, name, .{ .follow_symlinks = false }); // an editor saved it while the drive was waited for
    if (now.inode != was.?.inode or now.size != was.?.size or now.mtime.nanoseconds != was.?.mtime.nanoseconds) return error.PathAlreadyExists;
    try at.rename(tmp, at, name, io);
}

/// Whether `f` still has this text.
fn holds(io: std.Io, f: File, s: []const u8) !bool {
    var b: [16 << 10]u8 = undefined;
    var at: usize = 0;
    while (true) {
        const n = try f.readPositionalAll(io, &b, at);
        if (n == 0) return at == s.len;
        if (at + n > s.len or !std.mem.eql(u8, b[0..n], s[at..][0..n])) return false;
        at += n;
    }
}

fn unnamed(at: Dir, mode: std.posix.mode_t) !File {
    if (comptime !is_linux) unreachable;
    const rc = linux.openat(at.handle, ".", .{ .ACCMODE = .RDWR, .TMPFILE = true, .DIRECTORY = true, .CLOEXEC = true }, mode);
    return switch (linux.errno(rc)) {
        .SUCCESS => .{ .handle = @intCast(rc), .flags = .{ .nonblocking = false } },
        .NOSPC => error.NoSpaceLeft,
        .DQUOT => error.DiskQuota,
        else => error.NotAlike,
    };
}

fn write(io: std.Io, f: File, s: []const u8) !void {
    try f.writePositionalAll(io, s, 0);
    try f.setLength(io, s.len);
    f.sync(io) catch |e| switch (e) { // some drives cannot; others say only here that they are full
        error.NoSpaceLeft, error.DiskQuota, error.InputOutput => return e,
        else => {},
    };
}

fn within(io: std.Io, f: File, old: []const u8, new: []const u8) !void {
    write(io, f, new) catch |e| {
        write(io, f, old) catch return error.Torn;
        return e;
    };
}

/// Give `t` what `f` has besides its text, or an error: then `f` itself has to be written.
pub fn alike(io: std.Io, f: File, t: File, was: File.Stat) !void {
    const a = try owner(f);
    const b = try owner(t);
    if (a[0] != b[0]) return error.NotAlike;
    if (a[1] != b[1]) try t.setOwner(io, null, a[1]);
    if (comptime is_linux) try attributes(f.handle, t.handle) else {
        if (std.c.fcopyfile(f.handle, t.handle, null, .{ .ACL = true, .STAT = true, .XATTR = true }) != 0) return error.NotAlike;
        if (!std.meta.eql(a, try owner(t))) return error.NotAlike;
    }
    try t.setPermissions(io, .fromMode(was.permissions.toMode() & 0o7777));
}

fn owner(f: File) ![2]u32 {
    if (comptime is_linux) {
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(f.handle, "", linux.AT.EMPTY_PATH, .{ .UID = true, .GID = true }, &st)) != .SUCCESS) return error.NotAlike;
        return .{ st.uid, st.gid };
    }
    var st: std.c.Stat = undefined;
    if (std.c.fstat(f.handle, &st) != 0) return error.NotAlike;
    return .{ st.uid, st.gid };
}

/// The extended attributes; an ACL is one. What `t` got from its folder and `f` has not goes.
fn attributes(f: i32, t: i32) !void {
    var names: [2][4096]u8 = undefined;
    var v: [2][8192]u8 = undefined;
    const has = try list(f, &names[0]);
    var it = std.mem.tokenizeScalar(u8, has, 0);
    while (it.next()) |n| {
        const z: [*:0]const u8 = @ptrCast(n.ptr); // the list has a 0 after each
        const x = try value(f, z, &v[0]) orelse continue;
        if (try value(t, z, &v[1])) |y| if (std.mem.eql(u8, x, y)) continue;
        if (linux.errno(linux.fsetxattr(t, z, x.ptr, x.len, 0)) != .SUCCESS) return error.NotAlike;
    }
    it = std.mem.tokenizeScalar(u8, try list(t, &names[1]), 0);
    while (it.next()) |n| {
        const z: [*:0]const u8 = @ptrCast(n.ptr);
        if (try value(f, z, &v[0]) == null and linux.errno(linux.fremovexattr(t, z)) != .SUCCESS) return error.NotAlike;
    }
}

fn list(fd: i32, b: []u8) ![]const u8 {
    const n = linux.flistxattr(fd, b.ptr, b.len);
    return switch (linux.errno(n)) {
        .SUCCESS => b[0..n],
        .OPNOTSUPP => "", // the drive has none
        else => error.NotAlike,
    };
}

fn value(fd: i32, name: [*:0]const u8, b: []u8) !?[]const u8 {
    const n = linux.fgetxattr(fd, name, b.ptr, b.len);
    return switch (linux.errno(n)) {
        .SUCCESS => b[0..n],
        .NODATA => null,
        else => error.NotAlike,
    };
}

/// In place: so ACLs and streams stay. A rename over an open file does not work there.
fn windows(io: std.Io, dir: Dir, rel: []const u8, old: ?[]const u8, new: []const u8) !void {
    const bw = @import("../sys/beneath_win.zig");
    const o = old orelse {
        const f = try bw.create(io, dir, rel);
        const r = write(io, f, new);
        f.close(io);
        r catch |e| {
            dir.deleteFile(io, rel) catch {};
            return e;
        };
        return;
    };
    const f = try bw.openWrite(io, dir, rel);
    defer f.close(io);
    return within(io, f, o, new);
}

test {
    if (comptime is_linux) _ = @import("whole_test.zig"); // full drives, ACLs and links as Linux has them
}
