//! `pc.c` is std.c on POSIX and a small int-fd shim over the CRT and Winsock on Windows.
const builtin = @import("builtin");

pub const c = if (builtin.os.tag == .windows) @import("win_c.zig") else @import("std").c;
pub const windows = builtin.os.tag == .windows;

/// A socket handle from std.Io.net as a `c.fd_t` (on Windows the SOCKET's value).
pub fn fdOf(h: anytype) c.fd_t {
    return if (windows) @intCast(@intFromPtr(h)) else h;
}

pub const Tm = if (windows) c.Tm else PosixTm;
const PosixTm = extern struct { sec: c_int, min: c_int, hour: c_int, mday: c_int, mon: c_int, year: c_int, wday: c_int, yday: c_int, isdst: c_int, gmtoff: c_long, zone: ?[*:0]const u8 };

/// localtime_r: the CRT's _localtime64_s on Windows, libc's elsewhere.
pub const localtime_r = if (windows) c.localtime_r else posix_localtime_r;

fn posix_localtime_r(t: *const i64, tm: *Tm) callconv(.c) ?*Tm {
    const impl = struct {
        extern "c" fn localtime_r(t: *const i64, tm: *Tm) ?*Tm;
    };
    return impl.localtime_r(t, tm);
}

const posix_c = struct {
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    extern "c" fn getentropy(buf: [*]u8, len: usize) c_int;
};
pub const setenv = if (windows) c.setenv else posix_c.setenv;
/// Windows: an empty value removes it.
pub fn unsetenv(name: [*:0]const u8) c_int {
    return if (windows) c.setenv(name, "", 1) else posix_c.unsetenv(name);
}
pub const getentropy = if (windows) c.getentropy else posix_c.getentropy;

/// Windows: escape sequences and UTF-8 on the console (no-op elsewhere or when redirected).
pub fn initConsole() void {
    if (!windows) return;
    const con = @import("win_con.zig");
    @import("win_proc.zig").plainFiles();
    con.keepCodePage();
    _ = con.enableVt(1);
    _ = con.enableVt(2);
}

/// The console as it was before `initConsole`, for the programs that come after.
pub fn leaveConsole() void {
    if (windows) @import("win_con.zig").giveCodePage();
}

/// Wake the stopped accept loop and join it before closing its loopback listener.
pub fn closeListener(sock: c.fd_t, port: u16, thread: ?@import("std").Thread) void {
    if (thread) |t| {
        if (builtin.os.tag == .linux) {
            _ = c.shutdown(sock, c.SHUT.RDWR);
        } else {
            var woke = false;
            const w = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
            if (w >= 0) {
                const addr: c.sockaddr.in = .{ .family = c.AF.INET, .port = @import("std").mem.nativeToBig(u16, port), .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
                woke = c.connect(w, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) == 0;
                _ = c.close(w);
            }
            if (builtin.os.tag == .windows) {
                // one knock wakes one accept, and a worker may wait for the next
                cancelWaits(thread.?, 200);
            } else if (!woke) { // nothing will wake accept: closing the listener does, so join() returns
                _ = c.close(sock);
                return t.join();
            }
        }
        t.join();
    }
    _ = c.close(sock);
}

/// Windows: until `t` has ended, cancel what it waits for, after `grace_ms` in which it may end by
/// itself; join or detach it after. Our sockets are synchronous: while a thread waits in accept, recv
/// or send, any other call on that socket (shutdown and close too) waits behind it.
pub fn cancelWaits(t: @import("std").Thread, grace_ms: u32) void {
    if (!windows) return;
    const k32 = struct {
        extern "kernel32" fn WaitForSingleObject(h: *anyopaque, ms: u32) callconv(.winapi) u32;
        extern "kernel32" fn CancelSynchronousIo(thread: *anyopaque) callconv(.winapi) c_int;
    };
    var ms = grace_ms;
    while (k32.WaitForSingleObject(t.getHandle(), ms) == 0x102) : (ms = 5) _ = k32.CancelSynchronousIo(t.getHandle()); // 0x102: not yet
}

/// From another thread: end what waits on a socket of std.Io.net, which gets `fd` by `fdOf`.
pub fn cut(fd: c.fd_t) void {
    if (!windows) {
        _ = c.shutdown(fd, 2);
        return;
    }
    // std's sockets are not Winsock's, so its shutdown does not know them: the connection is aborted
    // in the driver, which completes what waits. (The handle is asynchronous: the event says when.)
    const w = @import("std").os.windows;
    const k32 = struct {
        extern "kernel32" fn CreateEventW(sa: ?*anyopaque, manual: c_int, set: c_int, name: ?[*:0]const u16) callconv(.winapi) ?*anyopaque;
        extern "kernel32" fn WaitForSingleObject(h: *anyopaque, ms: u32) callconv(.winapi) u32;
        extern "kernel32" fn CloseHandle(h: *anyopaque) callconv(.winapi) c_int;
    };
    const done = k32.CreateEventW(null, 1, 0, null) orelse return;
    defer _ = k32.CloseHandle(done);
    var iosb: w.IO_STATUS_BLOCK = undefined;
    const how: w.AFD.PARTIAL_DISCONNECT_INFO = .{ .DisconnectMode = .{ .SEND = true, .RECEIVE = true, .ABORTIVE = true }, .Timeout = -1 };
    const h: w.HANDLE = @ptrFromInt(@as(usize, @intCast(fd)));
    const rc = w.ntdll.NtDeviceIoControlFile(h, done, null, null, &iosb, w.IOCTL.AFD.PARTIAL_DISCONNECT, &how, @sizeOf(@TypeOf(how)), null, 0);
    if (rc == .PENDING) _ = k32.WaitForSingleObject(done, 0xffff_ffff);
}

test "listener shutdown keeps the descriptor open until its worker exits" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const std = @import("std");
    var fds: [2]c.fd_t = undefined;
    try std.testing.expectEqual(0, c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &fds));
    _ = c.close(fds[1]);
    const Worker = struct {
        fd: c.fd_t,
        open: bool = false,

        fn run(w: *@This()) void {
            var buf: [1]u8 = undefined;
            if (c.read(w.fd, &buf, buf.len) == 0) w.open = c.fcntl(w.fd, c.F.GETFD) >= 0;
        }
    };
    var worker: Worker = .{ .fd = fds[0] };
    const thread = std.Thread.spawn(.{}, Worker.run, .{&worker}) catch |err| {
        _ = c.close(fds[0]);
        return err;
    };
    closeListener(fds[0], 0, thread);
    try std.testing.expect(worker.open);
}

test "closing a listener ends a worker that waits in accept again after it was woken" {
    const std = @import("std");
    // elsewhere one knock wakes one accept, and this worker waits for the next: not tried on a Mac
    if (builtin.os.tag != .linux and !windows) return error.SkipZigTest;
    const sock = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    try std.testing.expect(sock >= 0);
    var addr: c.sockaddr.in = .{ .family = c.AF.INET, .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    var len: c.socklen_t = @sizeOf(c.sockaddr.in);
    try std.testing.expectEqual(0, c.bind(sock, @ptrCast(&addr), len));
    try std.testing.expectEqual(0, c.listen(sock, 4));
    try std.testing.expectEqual(0, c.getsockname(sock, @ptrCast(&addr), &len));
    const Worker = struct {
        fn run(fd: c.fd_t) void {
            while (true) {
                const got = c.accept(fd, null, null);
                if (got < 0) return;
                _ = c.close(got);
            }
        }
    };
    const thread = try std.Thread.spawn(.{}, Worker.run, .{sock});
    try std.testing.io.sleep(.fromMilliseconds(200), .awake); // it waits in accept by now
    closeListener(sock, std.mem.bigToNative(u16, addr.port), thread);
}

test "probe: what hangs on a std socket, and what ends it" {
    if (!windows) return error.SkipZigTest;
    const std = @import("std");
    const io = std.testing.io;
    const lfd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    defer _ = c.close(lfd);
    var addr: c.sockaddr.in = .{ .family = c.AF.INET, .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    var len: c.socklen_t = @sizeOf(c.sockaddr.in);
    try std.testing.expectEqual(0, c.bind(lfd, @ptrCast(&addr), len));
    try std.testing.expectEqual(0, c.listen(lfd, 4));
    try std.testing.expectEqual(0, c.getsockname(lfd, @ptrCast(&addr), &len));
    const at = try std.Io.net.IpAddress.parse("127.0.0.1", std.mem.bigToNative(u16, addr.port));
    const stream = try at.connect(io, .{ .mode = .stream });
    std.debug.print("PROBE connected\n", .{});
    const R = struct {
        done: std.atomic.Value(bool) = .init(false),
        what: []const u8 = "",
        fn run(r: *@This(), s: std.Io.net.Stream, i: std.Io) void {
            var buf: [64]u8 = undefined;
            var rd = s.reader(i, &buf);
            _ = rd.interface.takeByte() catch {
                r.what = if (rd.err) |e| @errorName(e) else "end";
            };
            r.done.store(true, .release);
        }
    };
    var r: R = .{};
    const th = try std.Thread.spawn(.{}, R.run, .{ &r, stream, io });
    try io.sleep(.fromMilliseconds(500), .awake);
    std.debug.print("PROBE read ended by itself: {}\n", .{r.done.load(.acquire)});
    const rc = c.shutdown(fdOf(stream.socket.handle), 2);
    const en = if (rc != 0) std.c._errno().* else 0;
    try io.sleep(.fromMilliseconds(2000), .awake);
    std.debug.print("PROBE winsock shutdown: rc {d}, errno {d} (128 is not a socket), read ended: {}\n", .{ rc, en, r.done.load(.acquire) });
    cut(fdOf(stream.socket.handle));
    try io.sleep(.fromMilliseconds(2000), .awake);
    std.debug.print("PROBE abort: read ended: {}, {s}\n", .{ r.done.load(.acquire), r.what });
    th.join();
    stream.close(io);
    return error.ProbeShowsItsOutput;
}
