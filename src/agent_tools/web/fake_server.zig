//! A loopback HTTP server for tests: canned replies by path, no internet needed.
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;

pub const Reply = struct { path: []const u8, status: []const u8 = "200 OK", ctype: []const u8 = "text/html", body: []const u8 = "", extra: []const u8 = "", hang: bool = false, delay_ms: u32 = 0 };

pub const Server = struct {
    sock: libc.fd_t,
    port: u16,
    replies: []const Reply,
    thread: ?std.Thread = null,
    quit: std.atomic.Value(bool) = .init(false),
    answers: [64]?std.Thread = @splat(null), // joined in stop: they read the server
    n: usize = 0,
    /// Requests seen (full head + body), for tests that assert what a client sent.
    req_lock: std.atomic.Mutex = .unlocked,
    reqs: [16][]u8 = @splat(&.{}),
    req_n: usize = 0,

    pub fn recordReq(s: *Server, raw: []const u8) void {
        while (!s.req_lock.tryLock()) std.atomic.spinLoopHint();
        defer s.req_lock.unlock();
        if (s.req_n >= s.reqs.len) return;
        const copy = std.heap.c_allocator.dupe(u8, raw) catch return;
        s.reqs[s.req_n] = copy;
        s.req_n += 1;
    }

    pub fn reqCount(s: *Server) usize {
        while (!s.req_lock.tryLock()) std.atomic.spinLoopHint();
        defer s.req_lock.unlock();
        return s.req_n;
    }

    pub fn reqAt(s: *Server, i: usize) []const u8 {
        while (!s.req_lock.tryLock()) std.atomic.spinLoopHint();
        defer s.req_lock.unlock();
        return if (i < s.req_n) s.reqs[i] else "";
    }

    pub fn freeReqs(s: *Server) void {
        for (s.reqs[0..s.req_n]) |r| std.heap.c_allocator.free(r);
        s.req_n = 0;
    }

    pub fn start(s: *Server) !void {
        s.sock = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
        var addr: libc.sockaddr.in = .{ .family = libc.AF.INET, .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
        if (libc.bind(s.sock, @ptrCast(&addr), @sizeOf(libc.sockaddr.in)) < 0) return error.BindFailed;
        var len: libc.socklen_t = @sizeOf(libc.sockaddr.in);
        _ = libc.getsockname(s.sock, @ptrCast(&addr), &len);
        s.port = std.mem.bigToNative(u16, addr.port);
        if (libc.listen(s.sock, 16) < 0) return error.ListenFailed;
        s.thread = try std.Thread.spawn(.{}, loop, .{s});
    }

    pub fn stop(s: *Server) void {
        s.quit.store(true, .release);
        @import("../../operating_systems/pc.zig").closeListener(s.sock, s.port, s.thread);
        for (s.answers[0..s.n]) |t| if (t) |x| x.join();
    }

    pub fn url(s: *const Server, buf: []u8, path: []const u8) []const u8 {
        return std.fmt.bufPrint(buf, "http://127.0.0.1:{d}{s}", .{ s.port, path }) catch unreachable;
    }

    fn loop(s: *Server) void {
        while (!s.quit.load(.acquire)) {
            const fd = libc.accept(s.sock, null, null);
            if (fd < 0) return;
            if (s.n == s.answers.len) {
                _ = libc.close(fd);
                continue;
            }
            s.answers[s.n] = std.Thread.spawn(.{}, answer, .{ s, fd }) catch {
                _ = libc.close(fd);
                continue;
            };
            s.n += 1;
        }
    }

    fn answer(s: *Server, fd: libc.fd_t) void {
        defer _ = libc.close(fd);
        var buf: [4096]u8 = undefined;
        var n: usize = 0;
        while (std.mem.indexOf(u8, buf[0..n], "\r\n\r\n") == null and n < buf.len) {
            const r = libc.read(fd, buf[n..].ptr, buf.len - n);
            if (r <= 0) return;
            n += @intCast(r);
        }
        // record the whole request (head + any body) before replying
        if (std.mem.indexOf(u8, buf[0..n], "\r\n\r\n")) |hend| {
            var blen: usize = 0;
            var hit = std.mem.tokenizeAny(u8, buf[0..hend], "\r\n");
            while (hit.next()) |hl| {
                if (std.ascii.startsWithIgnoreCase(hl, "content-length:")) blen = std.fmt.parseInt(usize, std.mem.trim(u8, hl[15..], " \t"), 10) catch 0;
            }
            var total = hend + 4 + blen;
            if (total > buf.len) total = buf.len;
            while (n < total) {
                const r = libc.read(fd, buf[n..].ptr, buf.len - n);
                if (r <= 0) break;
                n += @intCast(r);
            }
            s.recordReq(buf[0..n]);
        }
        const line = std.mem.sliceTo(buf[0..n], '\r');
        var it = std.mem.splitScalar(u8, line, ' ');
        _ = it.next();
        const target = std.mem.sliceTo(it.next() orelse "", '?');
        for (s.replies) |r| if (std.mem.eql(u8, r.path, target)) {
            if (r.hang) {
                while (!s.quit.load(.acquire)) {
                    const ts: libc.timespec = .{ .sec = 0, .nsec = 20_000_000 };
                    _ = libc.nanosleep(&ts, null);
                }
                return;
            }
            var waited: u32 = 0;
            while (waited < r.delay_ms and !s.quit.load(.acquire)) {
                const ts: libc.timespec = .{ .sec = 0, .nsec = 20_000_000 };
                _ = libc.nanosleep(&ts, null);
                waited += 20;
            }
            if (s.quit.load(.acquire)) return;
            var head: [512]u8 = undefined;
            const h = std.fmt.bufPrint(&head, "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n{s}\r\n", .{ r.status, r.ctype, r.body.len, r.extra }) catch return;
            write(fd, h);
            write(fd, r.body);
            return;
        };
        write(fd, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    }

    fn write(fd: libc.fd_t, data: []const u8) void {
        var off: usize = 0;
        while (off < data.len) {
            const w = libc.write(fd, data[off..].ptr, data.len - off);
            if (w <= 0) return;
            off += @intCast(w);
        }
    }
};

test "fake server: unknown path is 404, query is ignored, replies are exact" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // (plain sockets)
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pix = "\x89PNG\r\n\x1a\nbody";
    var s: Server = .{ .sock = -1, .port = 0, .replies = &.{
        .{ .path = "/icon", .ctype = "image/png", .body = pix, .extra = "X-Test: 1\r\n" },
        .{ .path = "/red", .status = "302 Found", .extra = "Location: /icon\r\n" },
        .{ .path = "/empty" },
    } };
    try s.start();
    defer s.stop();
    try testing.expect(s.port != 0);
    var b: [128]u8 = undefined;
    const base = try a.dupe(u8, s.url(&b, "/icon"));
    try testing.expect(std.mem.startsWith(u8, base, "http://127.0.0.1:"));
    // unknown path: 404, empty body, connection closed
    const miss = try rawGet(a, &s, "/nope");
    try testing.expect(std.mem.startsWith(u8, miss, "HTTP/1.1 404 Not Found"));
    try testing.expect(std.mem.endsWith(u8, miss, "\r\n\r\n"));
    // a query string does not change the route
    const q = try rawGet(a, &s, "/icon?v=2");
    try testing.expectEqualStrings(pix, bodyOf(q));
    try testing.expect(std.mem.indexOf(u8, q, "Content-Type: image/png") != null);
    try testing.expect(std.mem.indexOf(u8, q, "X-Test: 1") != null);
    try testing.expect(std.mem.indexOf(u8, q, "Content-Length: 12") != null);
    // a redirect reply carries its status and extra header, no body
    const red = try rawGet(a, &s, "/red");
    try testing.expect(std.mem.startsWith(u8, red, "HTTP/1.1 302 Found"));
    try testing.expect(std.mem.indexOf(u8, red, "Location: /icon") != null);
    try testing.expectEqualStrings("", bodyOf(red));
    // an empty reply is 200 with no body
    const emp = try rawGet(a, &s, "/empty");
    try testing.expect(std.mem.startsWith(u8, emp, "HTTP/1.1 200 OK"));
    try testing.expectEqualStrings("", bodyOf(emp));
}

fn rawGet(a: std.mem.Allocator, s: *Server, path: []const u8) ![]const u8 {
    const port = s.port;
    const fd = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
    if (fd < 0) return error.ConnectFailed;
    defer _ = libc.close(fd);
    var addr: libc.sockaddr.in = .{ .family = libc.AF.INET, .port = std.mem.nativeToBig(u16, port), .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    if (libc.connect(fd, @ptrCast(&addr), @sizeOf(libc.sockaddr.in)) < 0) return error.ConnectFailed;
    const req = try std.fmt.allocPrint(a, "GET {s} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", .{path});
    if (libc.send(fd, req.ptr, req.len, 0) < 0) return error.ConnectFailed;
    var out: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (true) {
        const r = libc.recv(fd, buf[0..].ptr, buf.len, 0);
        if (r < 0) return error.ConnectFailed;
        if (r == 0) break;
        try out.appendSlice(a, buf[0..@intCast(r)]);
    }
    return out.items;
}

fn bodyOf(resp: []const u8) []const u8 {
    const i = std.mem.indexOf(u8, resp, "\r\n\r\n") orelse return resp;
    return resp[i + 4 ..];
}
