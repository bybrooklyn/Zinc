//! A minimal HTTP/1.1 client for the local server (it answers one request a connection).
const std = @import("std");
const libc = @import("../sys/pc.zig").c;
const os = @import("builtin").os.tag;

pub const Resp = struct { status: u16, body: []const u8 };

/// A connected socket to 127.0.0.1:port, or null. No child gets it: with it a program in the
/// sandbox could reach this computer.
pub fn connect(port: u16, timeout_s: i64) ?libc.fd_t {
    const fd = libc.socket(libc.AF.INET, libc.SOCK.STREAM | (if (os == .linux) @as(u32, libc.SOCK.CLOEXEC) else 0), 0);
    if (fd < 0) return null;
    if (os != .linux and os != .windows) _ = libc.fcntl(fd, libc.F.SETFD, @as(c_int, libc.FD_CLOEXEC));
    var tv: libc.timeval = .{ .sec = @intCast(timeout_s), .usec = 0 };
    _ = libc.setsockopt(fd, libc.SOL.SOCKET, libc.SO.RCVTIMEO, &tv, @sizeOf(libc.timeval));
    _ = libc.setsockopt(fd, libc.SOL.SOCKET, libc.SO.SNDTIMEO, &tv, @sizeOf(libc.timeval));
    var addr: libc.sockaddr.in = .{ .family = libc.AF.INET, .port = std.mem.nativeToBig(u16, port), .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    if (libc.connect(fd, @ptrCast(&addr), @sizeOf(libc.sockaddr.in)) != 0) {
        _ = libc.close(fd);
        return null;
    }
    return fd;
}

pub fn writeAll(fd: libc.fd_t, bytes: []const u8) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = libc.write(fd, bytes[off..].ptr, bytes.len - off);
        if (n <= 0) return error.WriteFailed;
        off += @intCast(n);
    }
}

/// Send one request; the reply is read from fd.
pub fn send(a: std.mem.Allocator, fd: libc.fd_t, method: []const u8, port: u16, path: []const u8, key: ?[]const u8, body: []const u8) !void {
    try sendHead(a, fd, method, port, path, key, "", body);
}

/// Send one request with extra headers (e.g. `X-Zinc-Mode: harness`); reply read from fd.
pub fn sendHead(a: std.mem.Allocator, fd: libc.fd_t, method: []const u8, port: u16, path: []const u8, key: ?[]const u8, extra: []const u8, body: []const u8) !void {
    try head(a, fd, method, port, path, key, extra, body.len);
    try writeAll(fd, body);
}

/// Only the head of a request with a body of `len` bytes, which the caller writes.
pub fn head(a: std.mem.Allocator, fd: libc.fd_t, method: []const u8, port: u16, path: []const u8, key: ?[]const u8, extra: []const u8, len: usize) !void {
    const text = try headText(a, method, port, path, key, extra, len);
    defer a.free(text);
    try writeAll(fd, text);
}

pub fn headText(a: std.mem.Allocator, method: []const u8, port: u16, path: []const u8, key: ?[]const u8, extra: []const u8, len: usize) ![]u8 {
    const auth = if (key) |k| try std.fmt.allocPrint(a, "Authorization: Bearer {s}\r\n", .{k}) else "";
    defer if (key != null) a.free(auth);
    return std.fmt.allocPrint(a, "{s} {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n{s}{s}Content-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ method, path, port, auth, extra, len });
}

/// The status code of a reply's first line.
pub fn status(first: []const u8) u16 {
    if (!std.mem.startsWith(u8, first, "HTTP/1.") or first.len < 12) return 0;
    return std.fmt.parseInt(u16, first[9..12], 10) catch 0;
}

/// One whole request and reply (the body allocated in `a`).
pub fn fetch(a: std.mem.Allocator, method: []const u8, port: u16, path: []const u8, key: ?[]const u8, body: []const u8, timeout_s: i64) !Resp {
    const fd = connect(port, timeout_s) orelse return error.ConnectionRefused;
    defer _ = libc.close(fd);
    try send(a, fd, method, port, path, key, body);
    var all: std.ArrayList(u8) = .empty;
    var buf: [16384]u8 = undefined;
    while (all.items.len < 64 << 20) {
        const n = libc.read(fd, &buf, buf.len);
        if (n <= 0) break;
        try all.appendSlice(a, buf[0..@intCast(n)]);
    }
    const at = std.mem.indexOf(u8, all.items, "\r\n\r\n") orelse return error.BadReply;
    return .{ .status = status(all.items), .body = all.items[at + 4 ..] };
}

test "status line" {
    try std.testing.expectEqual(@as(u16, 200), status("HTTP/1.1 200 OK\r\n"));
    try std.testing.expectEqual(@as(u16, 401), status("HTTP/1.1 401 Unauthorized"));
    try std.testing.expectEqual(@as(u16, 0), status("garbage"));
}
