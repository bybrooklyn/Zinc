//! What the server refuses or gives up on: too large, too slow, too many.
const std = @import("std");
const pc = @import("../../operating_systems/pc.zig");
const libc = pc.c;
const ledger = @import("../../engine/memory_planner/mem.zig");
pub const shutdown = @import("../../operating_systems/shutdown.zig");
const http = @import("http.zig");
pub const ServerConfig = http.ServerConfig;
const nowMs = http.nowMs;
pub const ignoreSigpipe = http.ignoreSigpipe;
pub const writeAll = http.writeAll;
const max_connections = http.max_connections;
const dispatch = http.dispatch;
pub const connection = http.connection;

/// Send `req` to connection() over a socketpair; the reply must start with `status`.
pub fn expectConnection(cfg: ServerConfig, req: []const u8, status: []const u8) !void {
    var fds: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
    defer _ = libc.close(fds[1]);
    try writeAll(fds[1], req);
    _ = libc.shutdown(fds[1], libc.SHUT.WR);
    connection(std.testing.allocator, cfg, fds[0]); // closes fds[0]
    var buf: [256]u8 = undefined;
    const n = libc.read(fds[1], &buf, buf.len);
    try std.testing.expect(n > 0);
    try std.testing.expectStringStartsWith(buf[0..@intCast(n)], "HTTP/1.1 ");
    try std.testing.expectStringStartsWith(buf["HTTP/1.1 ".len..@intCast(n)], status);
}

test "ledger: a request's body is in `requests` while it is served, and given back" {
    const body = "{\"content\":\"" ++ @as([20000]u8, @splat('a')) ++ "\"}";
    const c = ledger.ram.getPtrConst(.requests);
    const held0 = c.get();
    const taken0 = c.taken.load(.monotonic);
    try expectConnection(.{}, std.fmt.comptimePrint("POST /tokenize HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\n\r\n", .{body.len}) ++ body, "");
    try std.testing.expect(c.taken.load(.monotonic) - taken0 >= body.len);
    try std.testing.expectEqual(held0, c.get());
}

test "Content-Length: overflow is 413, garbage or conflicting values are 400" {
    const get = "GET /health HTTP/1.1\r\nHost: localhost\r\n";
    try expectConnection(.{}, get ++ "Content-Length: 0\r\n\r\n", "200 OK");
    try expectConnection(.{}, get ++ "Content-Length: 18446744073709551615\r\n\r\n", "413");
    try expectConnection(.{}, get ++ "Content-Length: 99999999999999999999999\r\n\r\n", "413");
    try expectConnection(.{}, get ++ "Content-Length: abc\r\n\r\n", "400");
    try expectConnection(.{}, get ++ "Content-Length: +0\r\n\r\n", "400");
    try expectConnection(.{}, get ++ "Content-Length: 0\r\nContent-Length: 5\r\n\r\n", "400");
}

test "a request that drips in past the read deadline gets 408" {
    // Windows: the pair is loopback TCP; closing with the unread drip resets it and the 408 is lost
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const Drip = struct {
        fn run(fd: libc.fd_t) void {
            const t0 = nowMs();
            const line = "GET /health HTTP/1.1\r\nHost: localhost\r\n";
            var i: usize = 0;
            while (nowMs() - t0 < 3000) : (i += 1) { // headers never end
                writeAll(fd, line[i % line.len ..][0..1]) catch return;
                std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake) catch return;
            }
            _ = libc.shutdown(fd, libc.SHUT.WR);
        }
    };
    var previous: libc.Sigaction = undefined;
    try ignoreSigpipe(&previous);
    defer _ = libc.sigaction(.PIPE, &previous, null);
    var fds: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
    defer _ = libc.close(fds[1]);
    const drip = try std.Thread.spawn(.{}, Drip.run, .{fds[1]});
    connection(std.testing.allocator, .{ .read_timeout_ms = 200 }, fds[0]); // closes fds[0]
    var buf: [64]u8 = undefined;
    const n = libc.read(fds[1], &buf, buf.len);
    drip.join();
    try std.testing.expect(n > 0);
    try std.testing.expectStringStartsWith(buf[0..@intCast(n)], "HTTP/1.1 408");
}

test "a body cut before Content-Length gets 400, a chunked one 411" {
    var previous: libc.Sigaction = undefined;
    try ignoreSigpipe(&previous);
    defer _ = libc.sigaction(.PIPE, &previous, null);
    for ([_][2][]const u8{
        .{ "POST /tokenize HTTP/1.1\r\nHost: localhost\r\nContent-Length: 40\r\n\r\n{\"content\":\"ab", "400" },
        .{ "GET /health HTTP/1.1\r\nHost: localhost\r\n", "400" }, // headers never end
        .{ "POST /tokenize HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n5\r\n{\"a\":\r\n0\r\n\r\n", "411" },
        .{ "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n", "200" },
    }) |c| {
        var fds: [2]libc.fd_t = undefined;
        try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
        defer _ = libc.close(fds[1]);
        try writeAll(fds[1], c[0]);
        _ = libc.shutdown(fds[1], libc.SHUT.WR); // the client sends nothing more
        connection(std.testing.allocator, .{}, fds[0]); // closes fds[0]
        var buf: [256]u8 = undefined;
        const n = libc.read(fds[1], &buf, buf.len);
        try std.testing.expect(n > 0);
        try std.testing.expectStringStartsWith(buf["HTTP/1.1 ".len..@intCast(n)], c[1]);
    }
}

test "a chat request queued past queue_timeout gets 503/529 with Retry-After" {
    try std.testing.expect(http.model_lock.tryLock()); // a long generation holds the model
    defer http.model_lock.unlock(std.testing.io);
    const cfg: ServerConfig = .{ .io = std.testing.io, .queue_timeout_ms = 100 };
    const body = "\r\nContent-Length: 2\r\n\r\n{}";
    for ([_][2][]const u8{
        .{ "POST /v1/messages HTTP/1.1\r\nHost: localhost" ++ body, "529" },
        .{ "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost" ++ body, "503" },
        .{ "POST /zinc/conversations/c1/messages HTTP/1.1\r\nHost: localhost" ++ body, "503" },
    }) |c| {
        var fds: [2]libc.fd_t = undefined;
        try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
        defer _ = libc.close(fds[1]);
        try writeAll(fds[1], c[0]);
        connection(std.testing.allocator, cfg, fds[0]); // closes fds[0]
        var buf: [512]u8 = undefined;
        const n = libc.read(fds[1], &buf, buf.len);
        try std.testing.expect(n > 0);
        try std.testing.expectStringStartsWith(buf[0..@intCast(n)], "HTTP/1.1 ");
        try std.testing.expectStringStartsWith(buf["HTTP/1.1 ".len..@intCast(n)], c[1]);
        try std.testing.expect(std.mem.indexOf(u8, buf[0..@intCast(n)], "Retry-After: 10\r\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, buf[0..@intCast(n)], "overloaded") != null);
    }
    { // Ctrl+C while queued: 503 at once
        var fds: [2]libc.fd_t = undefined;
        try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
        defer _ = libc.close(fds[1]);
        try writeAll(fds[1], "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost" ++ body);
        const later = try std.Thread.spawn(.{}, struct {
            fn f() void {
                std.Io.sleep(std.testing.io, .fromMilliseconds(100), .awake) catch {};
                shutdown.request();
            }
        }.f, .{});
        defer later.join();
        defer shutdown.reset();
        const t0 = nowMs();
        connection(std.testing.allocator, .{ .io = std.testing.io, .queue_timeout_ms = 60_000 }, fds[0]);
        try std.testing.expect(nowMs() - t0 < 5_000);
        var buf: [512]u8 = undefined;
        const n = libc.read(fds[1], &buf, buf.len);
        try std.testing.expect(n > 0);
        try std.testing.expectStringStartsWith(buf[0..@intCast(n)], "HTTP/1.1 503");
        try std.testing.expect(std.mem.indexOf(u8, buf[0..@intCast(n)], "shutting down") != null);
    }
    // a queued client that hangs up is dropped without waiting out the timeout
    // (Windows: the pair is loopback TCP, where a close is a FIN like a half-close: no hangup)
    if (@import("builtin").os.tag == .windows) return;
    var fds: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
    try writeAll(fds[1], "POST /v1/messages HTTP/1.1\r\nHost: localhost" ++ body);
    _ = libc.close(fds[1]);
    const t0 = nowMs();
    connection(std.testing.allocator, .{ .io = std.testing.io, .queue_timeout_ms = 60_000 }, fds[0]);
    try std.testing.expect(nowMs() - t0 < 30_000);
}

test "connections past max_connections get 503, not a thread" {
    http.open_connections.store(max_connections, .monotonic);
    defer http.open_connections.store(0, .monotonic);
    var fds: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
    defer _ = libc.close(fds[1]);
    dispatch(std.testing.allocator, .{}, fds[0]); // closes fds[0]
    var buf: [64]u8 = undefined;
    const n = libc.read(fds[1], &buf, buf.len);
    try std.testing.expect(n > 0);
    try std.testing.expectStringStartsWith(buf[0..@intCast(n)], "HTTP/1.1 503");
    try std.testing.expectEqual(max_connections, http.open_connections.load(.monotonic));

    // under the cap: a thread answers and frees its slot
    http.open_connections.store(0, .monotonic);
    var fds2: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds2));
    defer _ = libc.close(fds2[1]);
    try writeAll(fds2[1], "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n");
    dispatch(std.testing.allocator, .{}, fds2[0]);
    var reply: [16]u8 = undefined;
    while (true) { // until the thread closes the socket
        const m = libc.read(fds2[1], &reply, reply.len);
        if (m <= 0) break;
    }
    while (http.open_connections.load(.acquire) != 0) std.Thread.yield() catch {};
}

test "idle remote connections leave loopback 16 slots (its /health still answers)" {
    http.open_connections.store(max_connections - 16, .monotonic);
    defer http.open_connections.store(0, .monotonic);
    var fds: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
    defer _ = libc.close(fds[1]);
    dispatch(std.testing.allocator, .{ .test_peer = .other }, fds[0]); // closes fds[0]
    var buf: [64]u8 = undefined;
    const n = libc.read(fds[1], &buf, buf.len);
    try std.testing.expect(n > 0);
    try std.testing.expectStringStartsWith(buf[0..@intCast(n)], "HTTP/1.1 503");
    // loopback gets a thread
    var fds2: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds2));
    defer _ = libc.close(fds2[1]);
    try writeAll(fds2[1], "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n");
    dispatch(std.testing.allocator, .{}, fds2[0]);
    var reply: [16]u8 = undefined;
    const m = libc.read(fds2[1], &reply, reply.len);
    try std.testing.expect(m > 0);
    try std.testing.expectStringStartsWith(reply[0..@intCast(m)], "HTTP/1.1 200");
    while (libc.read(fds2[1], &reply, reply.len) > 0) {}
    while (http.open_connections.load(.acquire) != max_connections - 16) std.Thread.yield() catch {};
}

test "transcribe: status and a recording's refusals need no whisper, ffmpeg or network" {
    // a model file that is not there: speech to text cannot be available whatever else this machine has
    const saved = pc.c.getenv("ZINC_WHISPER_MODEL");
    _ = pc.setenv("ZINC_WHISPER_MODEL", "/nonexistent-zinc-asr/model.bin", 1);
    defer if (saved) |v| {
        _ = pc.setenv("ZINC_WHISPER_MODEL", v, 1);
    } else {
        _ = pc.unsetenv("ZINC_WHISPER_MODEL");
    };
    const cfg: ServerConfig = .{ .io = std.testing.io };
    try expectConnection(cfg, "GET /zinc/transcribe HTTP/1.1\r\nHost: localhost\r\n\r\n", "200 OK");
    try expectConnection(cfg, "POST /zinc/transcribe HTTP/1.1\r\nHost: localhost\r\nContent-Type: audio/webm\r\nContent-Length: 0\r\n\r\n", "400");
    // audio bytes shaped like deep JSON are not refused as JSON: they reach the route (missing setup: 503)
    const noise: [300]u8 = @splat('[');
    try expectConnection(cfg, std.fmt.comptimePrint("POST /zinc/transcribe HTTP/1.1\r\nHost: localhost\r\nContent-Type: audio/webm\r\nContent-Length: {d}\r\n\r\n", .{noise.len}) ++ noise[0..], "503");
    // the Host/Origin check stands in front of it, as for every /zinc route
    try expectConnection(cfg, "POST /zinc/transcribe HTTP/1.1\r\nHost: localhost\r\nOrigin: https://evil.example\r\nContent-Type: audio/webm\r\nContent-Length: 1\r\n\r\nx", "403");
}
