//! The DevTools protocol over two pipes (--remote-debugging-pipe): each message is JSON with a NUL
//! behind it. One thread: `call` sends and reads until the answer comes; what comes before it are events.
//! POSIX only.
const std = @import("std");
const builtin = @import("builtin");
const libc = @import("../sys/pc.zig").c;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const win = builtin.os.tag == .windows;
const most = 24 << 20; // of one message: a screenshot is the largest

pub const Error = error{ BrowserGone, BrowserTimeout, BrowserSaidNo, Stopped, OutOfMemory };

pub const Conn = struct {
    gpa: Allocator,
    io: std.Io,
    r: i32, // from the browser
    w: i32, // to it
    in: std.ArrayList(u8) = .empty,
    seen: usize = 0, // of `in`, already looked through for a NUL
    id: u32 = 0,
    why: [200]u8 = undefined, // of BrowserSaidNo
    why_len: usize = 0,
    ctx: *anyopaque,
    /// An event. It may `post`, and must not `call`.
    event: *const fn (ctx: *anyopaque, method: []const u8, params: std.json.ObjectMap) void,
    stop: ?*const fn (ctx: *anyopaque) bool = null, // the user broke in
    stop_ctx: *anyopaque = undefined,
    session: []const u8 = "",

    pub fn deinit(c: *Conn) void {
        c.in.deinit(c.gpa);
    }

    pub fn said(c: *const Conn) []const u8 {
        return c.why[0..c.why_len];
    }

    /// Send, and do not wait. `params` is JSON. `to_page`: for the page, not for the browser.
    pub fn post(c: *Conn, method: []const u8, params: []const u8, to_page: bool) Error!u32 {
        if (comptime win) return error.BrowserGone;
        c.id += 1;
        const s: []const u8 = if (to_page) c.session else "";
        const msg = std.fmt.allocPrint(c.gpa, "{{\"id\":{d},\"method\":\"{s}\",\"params\":{s}{s}{s}{s}}}\x00", .{ c.id, method, params, if (s.len > 0) ",\"sessionId\":\"" else "", s, if (s.len > 0) "\"" else "" }) catch return error.OutOfMemory;
        defer c.gpa.free(msg);
        var at: usize = 0;
        while (at < msg.len) {
            const n = libc.write(c.w, msg.ptr + at, msg.len - at);
            if (n <= 0) return error.BrowserGone;
            at += @intCast(n);
        }
        return c.id;
    }

    /// The answer's `result`, allocated in `a`.
    pub fn call(c: *Conn, a: Allocator, method: []const u8, params: []const u8, to_page: bool, timeout_ms: i64) Error!std.json.ObjectMap {
        const id = try c.post(method, params, to_page);
        const until = c.now() + timeout_ms;
        while (true) {
            if (try c.one(a, id, @max(0, until - c.now()))) |m| return m;
            if (c.now() >= until) return error.BrowserTimeout;
            if (c.stop) |f| if (f(c.stop_ctx)) return error.Stopped;
        }
    }

    /// Takes in events for `ms`.
    pub fn pump(c: *Conn, ms: i64) Error!void {
        const until = c.now() + ms;
        var ar: std.heap.ArenaAllocator = .init(c.gpa);
        defer ar.deinit();
        while (true) {
            _ = try c.one(ar.allocator(), 0, @max(0, until - c.now()));
            _ = ar.reset(.retain_capacity);
            if (c.now() >= until) return;
            if (c.stop) |f| if (f(c.stop_ctx)) return error.Stopped;
        }
    }

    pub fn now(c: *const Conn) i64 {
        return @intCast(@divTrunc(std.Io.Clock.awake.now(c.io).nanoseconds, std.time.ns_per_ms));
    }

    /// One message, waiting `ms` at most (50 at a time, for `stop`). The answer to `want`, or null.
    fn one(c: *Conn, a: Allocator, want: u32, ms: i64) Error!?std.json.ObjectMap {
        if (comptime win) return error.BrowserGone;
        const end = while (true) {
            if (std.mem.indexOfScalarPos(u8, c.in.items, c.seen, 0)) |i| break i;
            c.seen = c.in.items.len;
            var fd = [1]libc.pollfd{.{ .fd = c.r, .events = libc.POLL.IN, .revents = 0 }};
            const got = libc.poll(&fd, 1, @intCast(std.math.clamp(ms, 0, 50)));
            if (got <= 0) return null;
            var buf: [64 << 10]u8 = undefined;
            const n = libc.read(c.r, &buf, buf.len);
            if (n <= 0 or c.in.items.len > most) return error.BrowserGone;
            try c.in.appendSlice(c.gpa, buf[0..@intCast(n)]);
        };
        defer {
            const rest = c.in.items.len - end - 1;
            std.mem.copyForwards(u8, c.in.items[0..rest], c.in.items[end + 1 ..]);
            c.in.items.len = rest;
            c.seen = 0;
            if (rest == 0 and c.in.capacity > 1 << 20) c.in.clearAndFree(c.gpa); // after a picture
        }
        const v = std.json.parseFromSliceLeaky(Value, a, c.in.items[0..end], .{ .allocate = .alloc_always }) catch return null;
        if (v != .object) return null;
        const o = v.object;
        if (o.get("method")) |m| {
            const p = o.get("params");
            if (m == .string) c.event(c.ctx, m.string, if (p != null and p.? == .object) p.?.object else .empty);
            return null;
        }
        const id = o.get("id") orelse return null;
        if (want == 0 or id != .integer or id.integer != want) return null;
        if (o.get("error")) |e| {
            const text = if (e == .object) if (e.object.get("message")) |x| (if (x == .string) x.string else "") else "" else "";
            c.why_len = @min(text.len, c.why.len);
            @memcpy(c.why[0..c.why_len], text[0..c.why_len]);
            return error.BrowserSaidNo;
        }
        const r = o.get("result") orelse return .empty;
        return if (r == .object) r.object else .empty;
    }
};

/// A string as JSON.
pub fn str(a: Allocator, s: []const u8) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, s, .{});
}

test "browser cdp: messages are cut at the NUL, events come first, errors are told" {
    if (win) return error.SkipZigTest;
    var to: [2]libc.fd_t = undefined;
    var from: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(0, libc.pipe(&to));
    try std.testing.expectEqual(0, libc.pipe(&from));
    defer for (to ++ from) |fd| {
        if (fd >= 0) _ = libc.close(fd);
    };
    const Got = struct {
        n: usize = 0,
        fn f(ctx: *anyopaque, method: []const u8, _: std.json.ObjectMap) void {
            const g: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.eql(u8, method, "A.b")) g.n += 1;
        }
    };
    var got: Got = .{};
    var c: Conn = .{ .gpa = std.testing.allocator, .io = std.testing.io, .r = from[0], .w = to[1], .ctx = &got, .event = Got.f, .session = "S" };
    defer c.deinit();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    // the peer's words were written before they are asked for, in pieces
    const peer = "{\"method\":\"A.b\",\"params\":{}}\x00{\"id\":99,\"result\":{}}\x00{\"id\":1,\"res" ++ "ult\":{\"x\":7}}\x00{\"method\":\"A.b\"}\x00{\"id\":2,\"error\":{\"message\":\"no such thing\"}}\x00";
    _ = libc.write(from[1], peer.ptr, 40);
    _ = libc.write(from[1], peer.ptr + 40, peer.len - 40);
    const r = try c.call(a, "Page.enable", "{}", true, 2000);
    try std.testing.expectEqual(7, r.get("x").?.integer);
    try std.testing.expectError(error.BrowserSaidNo, c.call(a, "No.such", "{}", false, 2000));
    try std.testing.expectEqualStrings("no such thing", c.said());
    try std.testing.expectEqual(2, got.n);
    var sent: [512]u8 = undefined;
    const n = libc.read(to[0], &sent, sent.len);
    try std.testing.expectEqualStrings("{\"id\":1,\"method\":\"Page.enable\",\"params\":{},\"sessionId\":\"S\"}\x00{\"id\":2,\"method\":\"No.such\",\"params\":{}}\x00", sent[0..@intCast(n)]);
    try std.testing.expectError(error.BrowserTimeout, c.call(a, "Slow.one", "{}", false, 60));
    _ = libc.close(from[1]);
    from[1] = -1;
    try std.testing.expectError(error.BrowserGone, c.call(a, "Page.enable", "{}", false, 2000));
}
