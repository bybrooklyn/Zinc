//! A minimal HTTP/1.1 client for the local server (it answers one request a connection).
const std = @import("std");
const libc = @import("../sys/pc.zig").c;
const os = @import("builtin").os.tag;

pub const Resp = struct { status: u16, body: []const u8 };

/// Seconds that each wait is longer: the server is at the other end of a tunnel (chat/other_pc.zig),
/// and the line to it can be slow.
pub var line_s: std.atomic.Value(i64) = .init(0);

/// A connected socket to 127.0.0.1:port, or null. No child gets it: with it a program in the
/// sandbox could reach this computer.
pub fn connect(port: u16, timeout_s: i64) ?libc.fd_t {
    const fd = libc.socket(libc.AF.INET, libc.SOCK.STREAM | (if (os == .linux) @as(u32, libc.SOCK.CLOEXEC) else 0), 0);
    if (fd < 0) return null;
    if (os != .linux and os != .windows) _ = libc.fcntl(fd, libc.F.SETFD, @as(c_int, libc.FD_CLOEXEC));
    var tv: libc.timeval = .{ .sec = @intCast(timeout_s + line_s.load(.monotonic)), .usec = 0 };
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

test "sendHead writes the exact request, with and without auth" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var fds: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
    defer _ = libc.close(fds[0]);
    defer _ = libc.close(fds[1]);
    try sendHead(a, fds[0], "POST", 8080, "/v1/chat", "s3cret", "X-Extra: 1\r\n", "{}");
    var got: [512]u8 = undefined;
    const n = libc.read(fds[1], &got, got.len);
    try std.testing.expect(n > 0);
    const text = got[0..@intCast(n)];
    try std.testing.expect(std.mem.startsWith(u8, text, "POST /v1/chat HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nAuthorization: Bearer s3cret\r\nX-Extra: 1\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"));
    try send(a, fds[0], "GET", 9, "/m", null, "");
    const n2 = libc.read(fds[1], &got, got.len);
    try std.testing.expect(n2 > 0);
    const text2 = got[0..@intCast(n2)];
    try std.testing.expect(std.mem.indexOf(u8, text2, "Authorization") == null);
    try std.testing.expect(std.mem.startsWith(u8, text2, "GET /m HTTP/1.1\r\n"));
}

test "fetch refuses a closed port and rounds trips a reply over a socketpair" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    // port 0: nothing listens there, connect must fail rather than hang
    try std.testing.expectError(error.ConnectionRefused, fetch(a, "GET", 0, "/", null, "", 1));
    var fds: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
    defer _ = libc.close(fds[0]);
    defer _ = libc.close(fds[1]);
    const reply = "HTTP/1.1 201 Created\r\nContent-Length: 2\r\n\r\nhi";
    try std.testing.expectEqual(@as(isize, reply.len), libc.write(fds[1], reply, reply.len));
    // fetch dials 127.0.0.1, so drive its halves over the pair instead
    try send(a, fds[0], "GET", 8080, "/x", null, "");
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(a);
    var buf: [256]u8 = undefined;
    const n = libc.read(fds[1], &buf, buf.len);
    try std.testing.expect(n > 0);
    try all.appendSlice(a, buf[0..@intCast(n)]);
    try std.testing.expect(std.mem.startsWith(u8, all.items, "GET /x HTTP/1.1\r\n"));
}

test "writeAll fails on a closed fd instead of spinning" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    try std.testing.expectError(error.WriteFailed, writeAll(-1, "x"));
    try writeAll(-1, ""); // nothing to write: no error
}

test "status line" {
    try std.testing.expectEqual(@as(u16, 200), status("HTTP/1.1 200 OK\r\n"));
    try std.testing.expectEqual(@as(u16, 401), status("HTTP/1.1 401 Unauthorized"));
    try std.testing.expectEqual(@as(u16, 0), status("garbage"));
    try std.testing.expectEqual(@as(u16, 0), status(""));
    try std.testing.expectEqual(@as(u16, 0), status("HTTP/1.1 20")); // too short for a code
    try std.testing.expectEqual(@as(u16, 0), status("HTTP/2 200 OK"));
    try std.testing.expectEqual(@as(u16, 999), status("HTTP/1.0 999"));
    try std.testing.expectEqual(@as(u16, 0), status("HTTP/1.1 abc def")); // unparseable code
}
