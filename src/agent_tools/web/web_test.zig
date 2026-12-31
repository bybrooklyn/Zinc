//! web.get against the loopback fake server: redirects, the size cap, the deadline, the guard.
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
const testing = std.testing;
const web = @import("web.zig");
const Server = @import("fake_server.zig").Server;

test "get follows redirects, caps the size, gives up on a server that never answers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big = try a.alloc(u8, 300_000);
    @memset(big, 'x');
    var s: Server = .{ .sock = -1, .port = 0, .replies = &.{
        .{ .path = "/page", .body = "<p>hello</p>" },
        .{ .path = "/r1", .status = "302 Found", .extra = "Location: /r2\r\n" },
        .{ .path = "/r2", .status = "301 Moved", .extra = "Location: page\r\n" },
        .{ .path = "/big", .ctype = "text/plain", .body = big },
        .{ .path = "/slow", .hang = true },
    } };
    try s.start();
    defer s.stop();
    var b: [128]u8 = undefined;
    const o: web.Options = .{ .allow_private = true, .timeout_ms = 3000, .max_bytes = 100_000 };
    const p = try web.get(a, testing.io, s.url(&b, "/r1"), o);
    try testing.expectEqual(@as(u16, 200), p.status);
    try testing.expectEqualStrings("<p>hello</p>", p.body);
    try testing.expect(std.mem.endsWith(u8, p.url, "/page"));
    const g = try web.get(a, testing.io, s.url(&b, "/big"), o);
    try testing.expect(g.cut and g.body.len == 100_000);
    var slow = o;
    slow.timeout_ms = 300;
    try testing.expectError(error.Timeout, web.get(a, testing.io, s.url(&b, "/slow"), slow));
    // a host that sends no first byte is cut at first_byte_ms, not the whole deadline
    var fb = o;
    fb.timeout_ms = 3000;
    fb.first_byte_ms = 250;
    const ft0 = nowMs();
    try testing.expectError(error.FirstByteTimeout, web.get(a, testing.io, s.url(&b, "/slow"), fb));
    try testing.expect(nowMs() - ft0 < 1500);
    // the deadline still applies once bytes flow
    var dl = o;
    dl.timeout_ms = 250;
    dl.first_byte_ms = 2500;
    try testing.expectError(error.Timeout, web.get(a, testing.io, s.url(&b, "/slow"), dl));
    // without the test override, loopback is refused
    try testing.expectError(error.PrivateAddress, web.get(a, testing.io, s.url(&b, "/page"), .{}));
    // a name that passed the check but connects to loopback (DNS rebinding) is refused too
    try testing.expectError(error.PrivateAddress, web.get(a, testing.io, s.url(&b, "/page"), .{ .name_check = false }));
    try testing.expectError(error.UnsupportedScheme, web.get(a, testing.io, "file:///etc/passwd", o));
}

test "web: a redirect loop stops at max_redirects; body exactly at the cap is not cut" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const exact = try a.alloc(u8, 100_000);
    @memset(exact, 'y');
    var s: Server = .{ .sock = -1, .port = 0, .replies = &.{
        .{ .path = "/loop", .status = "302 Found", .extra = "Location: /loop\r\n" },
        .{ .path = "/exact", .ctype = "text/plain", .body = exact },
    } };
    try s.start();
    defer s.stop();
    defer s.freeReqs();
    var b: [128]u8 = undefined;
    const o: web.Options = .{ .allow_private = true, .timeout_ms = 3000 };
    // max_redirects=3: 4 requests (initial + 3 follows), then TooManyRedirects
    var loop_o = o;
    loop_o.max_redirects = 3;
    try testing.expectError(error.TooManyRedirects, web.get(a, testing.io, s.url(&b, "/loop"), loop_o));
    try testing.expectEqual(@as(usize, 4), s.reqCount());
    // max_redirects=0 (an engine's setting): no follow at all, first redirect errors
    s.freeReqs();
    var nofollow = o;
    nofollow.max_redirects = 0;
    try testing.expectError(error.TooManyRedirects, web.get(a, testing.io, s.url(&b, "/loop"), nofollow));
    try testing.expectEqual(@as(usize, 1), s.reqCount());
    s.freeReqs();
    // a body that ends exactly at max_bytes was not cut (cut means more was coming)
    var cap = o;
    cap.max_bytes = 100_000;
    const p = try web.get(a, testing.io, s.url(&b, "/exact"), cap);
    try testing.expect(!p.cut);
    try testing.expectEqual(@as(usize, 100_000), p.body.len);
    try testing.expectEqual(@as(u16, 200), p.status);
}

test "web: a body one byte past the cap is cut; headers go only on the first hop" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const over = try a.alloc(u8, 100_001);
    @memset(over, 'z');
    var s: Server = .{ .sock = -1, .port = 0, .replies = &.{
        .{ .path = "/over", .ctype = "text/plain", .body = over },
        .{ .path = "/hop", .status = "302 Found", .extra = "Location: /page\r\n" },
        .{ .path = "/page", .body = "<p>hi</p>" },
    } };
    try s.start();
    defer s.stop();
    defer s.freeReqs();
    var b: [128]u8 = undefined;
    const o: web.Options = .{ .allow_private = true, .timeout_ms = 3000, .max_bytes = 100_000 };
    const p = try web.get(a, testing.io, s.url(&b, "/over"), o);
    try testing.expect(p.cut);
    try testing.expectEqual(@as(usize, 100_000), p.body.len);
    // a search backend's own headers (an API key) are never sent on a redirect
    const hdrs = [_]std.http.Header{.{ .name = "Authorization", .value = "Bearer SECRETKEY" }};
    var ho = o;
    ho.headers = &hdrs;
    _ = try web.get(a, testing.io, s.url(&b, "/hop"), ho);
    try testing.expectEqual(@as(usize, 3), s.reqCount()); // /over, /hop, /page
    try testing.expect(std.mem.indexOf(u8, s.reqAt(1), "Bearer SECRETKEY") != null);
    try testing.expect(std.mem.indexOf(u8, s.reqAt(2), "SECRETKEY") == null); // not on the redirect hop
    try testing.expect(std.mem.indexOf(u8, s.reqAt(2), "/page") != null);
}

test "web: getFlag abandoned returns Canceled at once, not the deadline" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Server = .{ .sock = -1, .port = 0, .replies = &.{
        .{ .path = "/slow", .hang = true },
    } };
    try s.start();
    defer s.stop();
    var b: [128]u8 = undefined;
    const o: web.Options = .{ .allow_private = true, .timeout_ms = 30_000 };
    var abandoned: std.atomic.Value(bool) = .init(true); // already set before the call
    const t0 = nowMs();
    try testing.expectError(error.Canceled, web.getFlag(a, testing.io, s.url(&b, "/slow"), o, &abandoned));
    try testing.expect(nowMs() - t0 < 2000); // not 30 s
    _ = &abandoned;
    // the same when the user breaks in, asked for on the way
    const Esc = struct {
        at: i64,
        fn now(ctx: *anyopaque) bool {
            const e: *@This() = @ptrCast(@alignCast(ctx));
            return nowMs() >= e.at;
        }
    };
    var esc: Esc = .{ .at = nowMs() + 100 };
    var h = o;
    h.halt = .{ .ctx = &esc, .f = Esc.now };
    try testing.expectError(error.Canceled, web.get(a, testing.io, s.url(&b, "/slow"), h));
    try testing.expect(nowMs() - esc.at < 1000);
}

fn nowMs() i64 {
    var ts: libc.timespec = undefined;
    _ = libc.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}
