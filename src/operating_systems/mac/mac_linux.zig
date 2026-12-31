//! The few Linux calls that undo (agent_tools/undo/listing.zig, undo_*.zig) and the sandbox's way onto the
//! web (agent_tools/sandbox/sandbox_net.zig) make, on macOS under the same names and with the same answers: those
//! files import this in place of std.os.linux there, and stay as they are.
const std = @import("std");
const c = std.c;

pub const fd_t = c.fd_t;
pub const S = struct {
    pub const IFMT = 0o170000;
    pub const IFREG = 0o100000;
    pub const IFLNK = 0o120000;
    pub const IFDIR = 0o040000;
};
pub const DT = c.DT;
pub const F_OK = 0;
pub const X_OK = 1;
pub const POLL = c.POLL;
pub const SHUT = c.SHUT;
pub const AF = c.AF;
pub const SOL = c.SOL;
pub const SO = c.SO;
pub const F = c.F;
pub const SOCK = struct {
    pub const STREAM: u32 = c.SOCK.STREAM;
    pub const CLOEXEC: u32 = 0; // `socket` below sets it
    pub const NONBLOCK: u32 = 0x4000;
};
pub const MSG = struct {
    pub const NOSIGNAL: u32 = 0; // SO_NOSIGPIPE is on each socket
};
pub const AT = struct {
    pub const FDCWD = c.AT.FDCWD;
    pub const SYMLINK_NOFOLLOW: u32 = 0x20;
    pub const EMPTY_PATH: u32 = 0x1000;
    pub const NOFOLLOW_ANY: u32 = 0x0800; // by no link on the way
};

/// A result as a Linux call gives it: errors are the last 4,096 numbers.
fn rcOf(r: anytype) usize {
    if (r >= 0) return @intCast(r);
    return @bitCast(-@as(isize, c._errno().*));
}

pub fn errno(rc: usize) c.E {
    const s: isize = @bitCast(rc);
    return if (s < 0 and s > -4096) @fromBackingInt(@intCast(-s)) else .SUCCESS;
}

/// Those of Linux's flags that are used. PATH: only to look at it, or to name what is in it.
pub const O = struct {
    ACCMODE: std.posix.ACCMODE = .RDONLY,
    PATH: bool = false,
    TMPFILE: bool = false,
    DIRECTORY: bool = false,
    NOFOLLOW: bool = false,
    NONBLOCK: bool = false,
    CLOEXEC: bool = true,

    fn bits(o: O) c_int {
        var f: c.O = .{ .ACCMODE = o.ACCMODE, .NONBLOCK = o.NONBLOCK, .DIRECTORY = o.DIRECTORY, .CLOEXEC = true };
        // (NOFOLLOW of a link itself fails there; SYMLINK opens the link)
        if (o.NOFOLLOW and o.PATH) f.SYMLINK = true else f.NOFOLLOW = o.NOFOLLOW;
        if (o.PATH and !o.DIRECTORY) f.EVTONLY = true;
        return @bitCast(f);
    }
};
const search = 0x4010_0000; // O_SEARCH: a folder that may be entered, but not listed
const no_links = 0x2000_0000; // O_NOFOLLOW_ANY: by no link on the way

const darwin = struct {
    extern "c" fn openat(dir: c_int, path: [*:0]const u8, flags: c_int, ...) c_int;
    const fstatfs = @extern(*const fn (c_int, *Statfs) callconv(.c) c_int, .{ .name = if (@import("builtin").cpu.arch == .x86_64) "fstatfs$INODE64" else "fstatfs" });
    extern "c" fn faccessat(dir: c_int, path: [*:0]const u8, mode: c_int, flag: c_int) c_int;
    extern "c" fn readlinkat(dir: c_int, path: [*:0]const u8, buf: [*]u8, n: usize) isize;
};

pub fn openat(dir: fd_t, path: [*:0]const u8, o: O, mode: c_uint) usize {
    if (o.TMPFILE) return @bitCast(@as(isize, -@as(isize, @intCast(@backingInt(c.E.OPNOTSUPP))))); // the caller makes one and takes its name away
    return rcOf(darwin.openat(dir, path, o.bits(), mode));
}

/// listing.zig's openIn: under `dir`, by no link on the way. (Its paths come from a listing: no "..".)
pub fn openIn(dir: fd_t, path: [*:0]const u8, o: O) usize {
    var x = o;
    x.NOFOLLOW = false; // (the two together are refused)
    const f = if (o.PATH and o.DIRECTORY) search | @as(c_int, @bitCast(c.O{ .CLOEXEC = true })) else x.bits();
    return rcOf(darwin.openat(dir, path, f | no_links));
}

pub fn close(fd: fd_t) usize {
    return rcOf(c.close(fd));
}

pub fn read(fd: fd_t, buf: [*]u8, n: usize) usize {
    return rcOf(c.read(fd, buf, n));
}

pub fn readlinkat(dir: fd_t, path: [*:0]const u8, buf: [*]u8, n: usize) usize {
    return rcOf(darwin.readlinkat(dir, path, buf, n));
}

pub fn faccessat(dir: fd_t, path: [*:0]const u8, mode: c_int, flags: c_int) usize {
    return rcOf(darwin.faccessat(dir, path, mode, flags));
}

pub const dirent64 = c.dirent;

pub fn getdents64(fd: fd_t, buf: [*]u8, n: usize) usize {
    var at: i64 = 0;
    return rcOf(c.__getdirentries64(fd, buf, n, &at));
}

pub const STATX = struct { TYPE: bool = false, MODE: bool = false, MTIME: bool = false, CTIME: bool = false, INO: bool = false, SIZE: bool = false, BTIME: bool = false };
pub const Statx = struct {
    const Time = struct { sec: i64, nsec: i64 };
    mask: STATX,
    mode: u16,
    ino: u64,
    size: u64,
    mtime: Time,
    ctime: Time,
    btime: Time,
};

pub fn statx(dir: fd_t, path: [*:0]const u8, flags: u32, want: STATX, out: *Statx) usize {
    var st: c.Stat = undefined;
    const rc = if (path[0] == 0 and flags & AT.EMPTY_PATH != 0) c.fstat(dir, &st) else c.fstatat(dir, path, &st, flags & (AT.SYMLINK_NOFOLLOW | AT.NOFOLLOW_ANY));
    if (rc != 0) return rcOf(rc);
    out.* = .{ .mask = want, .mode = st.mode, .ino = st.ino, .size = @intCast(st.size), .mtime = time(st.mtimespec), .ctime = time(st.ctimespec), .btime = time(st.birthtimespec) };
    return 0;
}

fn time(t: c.timespec) Statx.Time {
    return .{ .sec = t.sec, .nsec = t.nsec };
}

pub const clockid_t = enum { REALTIME_COARSE, MONOTONIC };
pub const timespec = c.timespec;

pub fn clock_gettime(id: clockid_t, t: *timespec) usize {
    return rcOf(c.clock_gettime(if (id == .MONOTONIC) .MONOTONIC else .REALTIME, t));
}

const Statfs = extern struct { bsize: u32, iosize: i32, blocks: u64, bfree: u64, bavail: u64, rest: [2168 - 32]u8 align(8) };

/// Bytes free to us on the drive this file is on.
pub fn freeOf(fd: fd_t) u64 {
    var st: Statfs = undefined;
    return if (darwin.fstatfs(fd, &st) == 0) st.bavail *| st.bsize else 0;
}

/// A file without a name, in place of a memfd.
pub fn nameless() ?fd_t {
    var p = "/private/tmp/zinc-XXXXXXXXXX".*;
    const fd = mkstemp(&p);
    if (fd < 0) return null;
    _ = c.unlink(&p);
    _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    return fd;
}
extern "c" fn mkstemp(template: [*:0]u8) c_int;

/// The number a new file gets on the drive of `dir`. APFS counts them up and uses none twice, so it
/// tells what was made since; the time a file was made does not (`cp -p` takes it along). `at`: a
/// folder of our own to try it in. Null: that is another drive, or not APFS.
pub fn nextNumber(dir: fd_t, at: []const u8) ?u64 {
    var fs: Statfs = undefined;
    if (darwin.fstatfs(dir, &fs) != 0 or !std.mem.startsWith(u8, fs.rest[40..], "apfs\x00")) return null;
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const p = std.fmt.bufPrintSentinel(&b, "{s}/n-XXXXXXXXXX", .{at}, 0) catch return null;
    const fd = mkstemp(p);
    if (fd < 0) return null;
    defer _ = c.close(fd);
    _ = c.unlink(p);
    var one: c.Stat = undefined;
    var two: c.Stat = undefined;
    return if (c.fstat(fd, &one) == 0 and c.fstat(dir, &two) == 0 and one.dev == two.dev) one.ino else null;
}

// ---- sockets ----

pub fn socket(family: c_uint, kind: u32, proto: c_uint) fd_t {
    return ours(c.socket(family, kind & 0xf, proto), kind & SOCK.NONBLOCK != 0);
}

pub fn accept4(fd: fd_t) fd_t {
    return ours(c.accept(fd, null, null), false);
}

fn ours(fd: fd_t, nonblock: bool) fd_t {
    if (fd < 0) return fd;
    _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    if (nonblock) _ = c.fcntl(fd, c.F.SETFL, @as(c_int, 4)); // O_NONBLOCK
    const on: c_int = 1;
    _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, &on, @sizeOf(c_int));
    return fd;
}

pub fn sendto(fd: fd_t, buf: [*]const u8, n: usize, flags: u32, to: ?*const anyopaque, len: u32) usize {
    _ = to;
    _ = len;
    return rcOf(c.send(fd, buf, n, @intCast(flags)));
}

const Ifaddrs = extern struct { next: ?*Ifaddrs, name: [*:0]const u8, flags: c_uint, addr: ?*c.sockaddr, mask: ?*c.sockaddr, dst: ?*c.sockaddr, data: ?*anyopaque };
extern "c" fn getifaddrs(out: *?*Ifaddrs) c_int;
extern "c" fn freeifaddrs(l: *Ifaddrs) void;

/// Whether an IPv6 network (its first 64 bits) is one this computer is in. Unknown counts as yes.
pub fn neighbour(net: [8]u8) bool {
    var list: ?*Ifaddrs = null;
    if (getifaddrs(&list) != 0) return true;
    defer if (list) |l| freeifaddrs(l);
    var it = list;
    while (it) |x| : (it = x.next) {
        const sa = x.addr orelse continue;
        if (sa.family != c.AF.INET6) continue;
        if (std.mem.eql(u8, @as(*const c.sockaddr.in6, @ptrCast(@alignCast(sa))).addr[0..8], &net)) return true;
    }
    return false;
}

/// This computer's own addresses, of all its networks, and the two that stand for all of them.
pub fn addresses(a: std.mem.Allocator) ?[]c.sockaddr.storage {
    var list: ?*Ifaddrs = null;
    if (getifaddrs(&list) != 0) return null;
    defer if (list) |l| freeifaddrs(l);
    var out: std.ArrayList(c.sockaddr.storage) = .empty;
    const any = out.addManyAsArray(a, 2) catch return null;
    any.* = std.mem.zeroes([2]c.sockaddr.storage);
    @as(*c.sockaddr.in, @ptrCast(&any[0])).* = .{ .port = 0, .addr = 0 };
    @as(*c.sockaddr.in6, @ptrCast(&any[1])).* = .{ .port = 0, .flowinfo = 0, .addr = @splat(0), .scope_id = 0 };
    var it = list;
    while (it) |x| : (it = x.next) {
        const sa = x.addr orelse continue;
        const n: usize = switch (sa.family) {
            c.AF.INET => @sizeOf(c.sockaddr.in),
            c.AF.INET6 => @sizeOf(c.sockaddr.in6),
            else => continue,
        };
        const to = out.addOne(a) catch return null;
        to.* = std.mem.zeroes(c.sockaddr.storage);
        @memcpy(std.mem.asBytes(to)[0..n], @as([*]const u8, @ptrCast(sa))[0..n]);
    }
    return out.items;
}
