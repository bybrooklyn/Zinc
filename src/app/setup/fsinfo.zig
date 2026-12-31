//! Filesystem facts for doctor and setup: type, free space, the btrfs no-compress flag.
const std = @import("std");
const linux = std.os.linux;
const os = @import("../../operating_systems/os.zig");

pub const btrfs_magic: u64 = 0x9123683E;
const fs_ioc_getflags: u32 = 0x80086601;
const fs_ioc_setflags: u32 = 0x40086602;
const fs_nocomp_fl: c_int = 0x400; // chattr +m
const fs_compr_fl: c_int = 0x4; // chattr +c

/// The whole file; works for procfs files, which stat as empty.
pub fn readAll(io: std.Io, a: std.mem.Allocator, path: []const u8, limit: usize) ?[]u8 {
    const f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer f.close(io);
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(a);
    while (list.items.len < limit) {
        const room = limit - list.items.len;
        list.ensureUnusedCapacity(a, @min(64 << 10, room)) catch return null;
        const slot = list.unusedCapacitySlice()[0..@min(room, list.unusedCapacitySlice().len)];
        const n = f.readPositional(io, &.{slot}, list.items.len) catch return null;
        if (n == 0) break;
        list.items.len += n;
    }
    // an exact-size copy: the caller frees with `a` by length, the list's capacity may be larger
    return a.dupe(u8, list.items) catch return null;
}

pub const Link = struct { dir: []const u8, now: f64, drive: f64, slot: f64, speed: []const u8, width: []const u8 };

/// The PCIe link of the NVMe drive behind a mount's source (/dev/nvme0n1p2, or a dm device
/// on one), from sysfs; null for other drives and where sysfs does not say.
pub fn nvmeLink(io: std.Io, a: std.mem.Allocator, source: []const u8) ?Link {
    if (!os.linux or !std.mem.startsWith(u8, source, "/dev/")) return null;
    const cwd = std.Io.Dir.cwd();
    var name = std.fs.path.basename(cwd.realPathFileAlloc(io, source, a) catch return null); // /dev/mapper/x -> dm-0
    for (0..4) |_| {
        if (!std.mem.startsWith(u8, name, "dm-")) break;
        var d = cwd.openDir(io, std.fmt.allocPrint(a, "/sys/class/block/{s}/slaves", .{name}) catch return null, .{ .iterate = true }) catch return null;
        defer d.close(io);
        var it = d.iterate();
        name = a.dupe(u8, ((it.next(io) catch return null) orelse return null).name) catch return null;
    }
    if (!std.mem.startsWith(u8, name, "nvme")) return null;
    var p: []const u8 = cwd.realPathFileAlloc(io, std.fmt.allocPrint(a, "/sys/class/block/{s}", .{name}) catch return null, a) catch return null;
    const get = struct {
        fn f(i: std.Io, al: std.mem.Allocator, dir: []const u8, what: []const u8) ?[]const u8 {
            const s = readAll(i, al, std.fmt.allocPrint(al, "{s}/{s}", .{ dir, what }) catch return null, 64) orelse return null;
            return if (s.len == 0) null else std.mem.trim(u8, s, " \n");
        }
    }.f;
    while (p.len > "/sys/devices".len) : (p = std.fs.path.dirname(p) orelse return null) {
        const speed = get(io, a, p, "current_link_speed") orelse continue; // the drive's own PCI function
        const width = get(io, a, p, "current_link_width") orelse return null;
        const up = std.fs.path.dirname(p) orelse return null;
        const chk = @import("doctor_check.zig");
        const drive = chk.linkGBs(get(io, a, p, "max_link_speed") orelse return null, get(io, a, p, "max_link_width") orelse return null) orelse return null;
        return .{
            .dir = p,
            .now = chk.linkGBs(speed, width) orelse return null,
            .drive = drive,
            .slot = chk.linkGBs(get(io, a, up, "max_link_speed") orelse "", get(io, a, up, "max_link_width") orelse "") orelse drive,
            .speed = speed,
            .width = width,
        };
    }
    return null;
}

pub const Stat = struct { magic: u64, free: u64 };

fn z(buf: []u8, path: []const u8) ?[*:0]const u8 {
    if (path.len >= buf.len) return null;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return buf[0..path.len :0];
}

/// statfs: f_type is word 0, f_bsize word 1, f_bavail word 4 (64-bit Linux).
pub fn stat(path: []const u8) ?Stat {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const p = z(&buf, path) orelse return null;
    if (!os.linux) return if (std.c.access(p, 0) != 0) null else .{ .magic = 0, .free = os.freeBytes(p) };
    var st: [16]u64 = @splat(0);
    if (linux.errno(linux.syscall2(.statfs, @intFromPtr(p), @intFromPtr(&st))) != .SUCCESS) return null;
    return .{ .magic = st[0], .free = st[4] * st[1] };
}

/// The nearest existing ancestor of `path` (statfs needs a real path).
pub fn existing(path: []const u8) []const u8 {
    var p = path;
    while (p.len > 1) {
        if (stat(p) != null) return p;
        p = std.fs.path.dirname(p) orelse return "/";
    }
    return "/";
}

pub const Flags = struct { nocomp: bool, compr: bool };

fn openDir(path: []const u8) ?i32 {
    if (!os.linux) return null;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const p = z(&buf, path) orelse return null;
    const fd = linux.open(p, .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);
    if (linux.errno(fd) != .SUCCESS) return null;
    return @intCast(fd);
}

pub fn flags(path: []const u8) ?Flags {
    const fd = openDir(path) orelse return null;
    defer _ = linux.close(fd);
    var f: c_long = 0;
    if (linux.errno(linux.ioctl(fd, fs_ioc_getflags, @intFromPtr(&f))) != .SUCCESS) return null;
    const v: c_int = @truncate(f);
    return .{ .nocomp = v & fs_nocomp_fl != 0, .compr = v & fs_compr_fl != 0 };
}

/// `chattr +m` on a directory: files created in it afterwards are not compressed.
pub fn setNoCompress(path: []const u8) bool {
    const fd = openDir(path) orelse return false;
    defer _ = linux.close(fd);
    var f: c_long = 0;
    if (linux.errno(linux.ioctl(fd, fs_ioc_getflags, @intFromPtr(&f))) != .SUCCESS) return false;
    var v: c_int = @truncate(f);
    v = (v | fs_nocomp_fl) & ~fs_compr_fl;
    f = v;
    return linux.errno(linux.ioctl(fd, fs_ioc_setflags, @intFromPtr(&f))) == .SUCCESS;
}

test "readAll: exact, truncated at the limit, empty, missing" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "data.txt", .data = "0123456789abcdef" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    const path = try std.fs.path.join(a, &.{ root, "data.txt" });
    defer a.free(path);
    const whole = readAll(io, a, path, 1 << 20).?;
    defer a.free(whole);
    try std.testing.expectEqualStrings("0123456789abcdef", whole);
    // at the limit the file is truncated silently: callers bound with limited reads
    const cut = readAll(io, a, path, 4).?;
    defer a.free(cut);
    try std.testing.expectEqualStrings("0123", cut);
    const none = readAll(io, a, path, 0).?;
    defer a.free(none);
    try std.testing.expectEqualStrings("", none);
    try std.testing.expect(readAll(io, a, "/nonexistent-zn-file", 16) == null);
    try std.testing.expect(readAll(io, a, root, 16) == null); // a directory is not a file
}

test "existing walks up to the nearest ancestor that statfs answers for" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // the paths are Linux's
    try std.testing.expectEqualStrings("/", existing("/"));
    try std.testing.expectEqualStrings("/tmp", existing("/tmp"));
    try std.testing.expectEqualStrings("/tmp", existing("/tmp/zinc-no-such-dir/x"));
    // an over-long path falls back to "/" instead of overflowing the scratch buffer
    var long_buf: [5001]u8 = undefined;
    long_buf[0] = '/';
    @memset(long_buf[1..], 'a');
    try std.testing.expectEqualStrings("/", existing(&long_buf));
}

test "stat, flags and setNoCompress refuse what does not exist" {
    try std.testing.expect(stat("/nonexistent-zn-dir-xyz") == null);
    try std.testing.expect(flags("/nonexistent-zn-dir-xyz") == null);
    try std.testing.expect(!setNoCompress("/nonexistent-zn-dir-xyz"));
    // a path that cannot be NUL-terminated in the scratch buffer is refused, not truncated
    var long_buf: [5001]u8 = undefined;
    long_buf[0] = '/';
    @memset(long_buf[1..], 'a');
    try std.testing.expect(stat(&long_buf) == null);
}

test "chattr +m on btrfs" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = buf[0..try tmp.dir.realPath(io, &buf)];
    if ((stat(path) orelse return error.SkipZigTest).magic != btrfs_magic) return error.SkipZigTest;
    try std.testing.expect(setNoCompress(path));
    try std.testing.expect(flags(path).?.nocomp);
}

test "statfs and flags on the temp dir" {
    const st = stat("/tmp") orelse return error.SkipZigTest;
    try std.testing.expect(st.free > 0);
    if (os.linux) try std.testing.expect(st.magic != 0);
    try std.testing.expectEqualStrings("/tmp", existing("/tmp/zinc-no-such-dir/x"));
}
