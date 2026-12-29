//! A file of the project written whole or not at all (project.zig). The new text goes into a file
//! without a name in the same folder, reaches the drive, and then takes the old one's place, so a
//! full drive or a lost power supply leaves the old file or the new one, never a part. Mode,
//! owner, ACLs and other attributes go with it. A file with a second name, somebody else's, or in
//! a folder that lets nobody add one is written in place, and gets its old text back when that
//! fails. Nearly all of the time is the wait for the drive: 3 ms on an NVMe one, up to seconds while
//! something else writes much. Where the drive itself keeps that order (`ordered`), it goes on after
//! the answer.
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
    if (old == null) try beneath.folders(dir, rel, .folder);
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
    const tmp = try std.fmt.bufPrint(&b, ".zn-{d}-{x}", .{ @import("../../operating_systems/pc.zig").c.getpid(), &rnd });
    const mode: File.Permissions = .fromMode(if (f == null) 0o644 else 0o600);
    var there = with_name;
    const t = if (with_name) try at.createFile(io, tmp, .{ .read = true, .exclusive = true, .permissions = mode }) else try unnamed(at, mode.toMode());
    defer t.close(io);
    errdefer if (there) at.deleteFile(io, tmp) catch {};
    if (f) |x| try alike(io, x, t, was.?);
    // (a new file takes no old one's place: no drive promises anything for it)
    const later = if (f != null) ordered(t) else false;
    try fill(io, t, new);
    if (!later) try settle(io, t);
    if (f == null and drive == .poor) return error.OperationUnsupported;
    if (f == null) return if (there) at.renamePreserve(tmp, at, name, io) else t.hardLink(io, at, name, .{});
    if (!there) try t.hardLink(io, at, tmp, .{});
    there = true;
    const now = try at.statFile(io, name, .{ .follow_symlinks = false }); // an editor saved it while the drive was waited for
    if (now.inode != was.?.inode or now.size != was.?.size or now.mtime.nanoseconds != was.?.mtime.nanoseconds) return error.PathAlreadyExists;
    try at.rename(tmp, at, name, io);
    if (comptime is_linux) if (later) after(t);
}

/// Whether this drive writes a file's data out before a rename that puts it in another's place
/// counts. ext4 promises it for its defaults, auto_da_alloc with data=ordered (the kernel's
/// admin-guide/ext4). btrfs does not: it begins to write then and does not wait, and after a crash the
/// file can be empty, the old one gone. Apple's rename(2) promises that a file of that name is there,
/// not what is in it. So they and all others wait first.
pub fn ordered(f: File) bool {
    if (comptime !is_linux) return false;
    if (ordered_test) |x| return x;
    var fs: [15]u64 = undefined; // struct statfs: type, a block's size, how many, free, free to us
    if (linux.errno(linux.syscall2(.fstatfs, @intCast(f.handle), @intFromPtr(&fs))) != .SUCCESS) return false;
    if (fs[0] != 0xEF53 or fs[1] *| fs[4] < 1 << 30) return false; // nearly full, it may find out only while it writes
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(f.handle, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &st)) != .SUCCESS) return false;
    var pb: [64]u8 = undefined;
    var lb: [std.fs.max_path_bytes]u8 = undefined;
    const n = linux.readlink(std.fmt.bufPrintSentinel(&pb, "/sys/dev/block/{d}:{d}", .{ st.dev_major, st.dev_minor }, 0) catch return false, &lb, lb.len);
    if (linux.errno(n) != .SUCCESS) return false;
    var ob: [4096]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&lb, "/proc/fs/ext4/{s}/options", .{pb[0..copy(&pb, std.fs.path.basename(lb[0..n]))]}, 0) catch return false;
    const fd = linux.open(path, .{ .CLOEXEC = true }, 0);
    if (linux.errno(fd) != .SUCCESS) return false;
    defer _ = linux.close(@intCast(fd));
    const k = linux.read(@intCast(fd), &ob, ob.len);
    return linux.errno(k) == .SUCCESS and promises(ob[0..k]);
}

/// For tests: what `ordered` says.
pub var ordered_test: ?bool = null;

fn copy(to: []u8, s: []const u8) usize {
    const n = @min(to.len, s.len);
    @memcpy(to[0..n], s[0..n]);
    return n;
}

/// All the options that are in force stand there, one a line, the defaults too.
fn promises(options: []const u8) bool {
    var got: usize = 0;
    var it = std.mem.tokenizeAny(u8, options, "\n,");
    while (it.next()) |l| got += @intFromBool(std.mem.eql(u8, l, "auto_da_alloc") or std.mem.eql(u8, l, "data=ordered"));
    return got == 2;
}

/// The wait for the drive, on a thread of its own: only a power cut asks for it now, and that finds
/// the old file or the new one. When many wait already, the system writes it out by itself.
fn after(f: File) void {
    const fd = linux.fcntl(f.handle, linux.F.DUPFD_CLOEXEC, 0);
    if (linux.errno(fd) != .SUCCESS) return;
    if (waiting.fetchAdd(1, .acq_rel) < 4) {
        if (std.Thread.spawn(.{}, struct {
            fn run(x: i32) void {
                _ = linux.fsync(x);
                _ = linux.close(x);
                _ = waiting.fetchSub(1, .acq_rel);
            }
        }.run, .{@as(i32, @intCast(fd))})) |t| return t.detach() else |_| {}
    }
    _ = waiting.fetchSub(1, .acq_rel);
    _ = linux.close(@intCast(fd));
}

pub var waiting: std.atomic.Value(u32) = .init(0);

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
    try fill(io, f, s);
    try settle(io, f);
}

fn fill(io: std.Io, f: File, s: []const u8) !void {
    try f.writePositionalAll(io, s, 0);
    try f.setLength(io, s.len);
}

/// Until it is on the drive.
fn settle(io: std.Io, f: File) !void {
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
    const bw = @import("../../operating_systems/windows/beneath_win.zig");
    const o = old orelse {
        const f = try bw.createNew(io, dir, rel);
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
    if (!try holds(io, f, o)) return error.PathAlreadyExists; // an editor saved it meanwhile
    return within(io, f, o, new);
}

test "whole: what somebody else put there meanwhile stays, on every system" {
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    try t.dir.createDirPath(io, "a b");
    try put(io, t.dir, "a b/x.txt", null, "one\r\n");
    try std.testing.expectError(error.PathAlreadyExists, put(io, t.dir, "a b/x.txt", null, "two"));
    try std.testing.expectError(error.PathAlreadyExists, put(io, t.dir, "a b/x.txt", "other", "two"));
    try put(io, t.dir, "a b/x.txt", "one\r\n", "1\r\n");
    var b: [16]u8 = undefined;
    try std.testing.expectEqualStrings("1\r\n", try t.dir.readFile(io, "a b/x.txt", &b));
}

test "whole: ext4 as its defaults are, and no other way" {
    const all = "rw\nbsddf\nnogrpid\nblock_validity\ndioread_nolock\nnodiscard\ndelalloc\nauto_da_alloc\nbarrier\ncommit=5\ndata=ordered\ninode_readahead_blks=32\n";
    try std.testing.expect(promises(all));
    for ([_][2][]const u8{ .{ "auto_da_alloc", "noauto_da_alloc" }, .{ "data=ordered", "data=writeback" }, .{ "data=ordered\n", "" } }) |x| {
        var out: [400]u8 = undefined;
        const n = std.mem.replacementSize(u8, all, x[0], x[1]);
        _ = std.mem.replace(u8, all, x[0], x[1], &out);
        try std.testing.expect(!promises(out[0..n]));
    }
    try std.testing.expect(!promises(""));
}

test {
    if (comptime is_linux) _ = @import("whole_test.zig"); // full drives, ACLs and links as Linux has them
}
