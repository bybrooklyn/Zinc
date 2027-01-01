//! The sandbox's way out against a server on this computer, which it must not reach by itself.
const std = @import("std");
const shell = @import("../shell/shell.zig");
const net = @import("sandbox_net.zig");
const Box = @import("../shell/shell_test.zig").Box;
const testing = std.testing;
const io = testing.io;
const c = std.c;
const mac = @import("builtin").os.tag == .macos;

const Web = struct {
    fd: i32,
    port: u16,
    n: usize = 0,
    over: std.atomic.Value(bool) = .init(false),
    t: std.Thread = undefined,

    fn start(w: *Web) !void {
        const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
        var sa: c.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
        try testing.expect(c.bind(fd, @ptrCast(&sa), @sizeOf(c.sockaddr.in)) == 0 and c.listen(fd, 8) == 0);
        var len: c.socklen_t = @sizeOf(c.sockaddr.in);
        _ = c.getsockname(fd, @ptrCast(&sa), &len);
        w.* = .{ .fd = fd, .port = std.mem.bigToNative(u16, sa.port) };
        w.t = try std.Thread.spawn(.{}, serve, .{w});
    }
    fn serve(w: *Web) void {
        while (true) {
            const fd = c.accept(w.fd, null, null);
            if (fd < 0 or w.over.load(.acquire)) return;
            var b: [4096]u8 = undefined;
            const k = c.read(fd, &b, b.len);
            if (!mac or k > 0) w.n += 1; // (there shell_mac.zig itself asks whether something listens)
            const direct = k > 0 and std.mem.startsWith(u8, b[0..@intCast(k)], "GET /x HTTP/1.1\r\n") and std.mem.indexOf(u8, b[0..@intCast(k)], "Proxy-") == null;
            const s = if (direct) "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello" else "HTTP/1.1 400 No\r\nContent-Length: 0\r\n\r\n";
            _ = c.write(fd, s.ptr, s.len);
            _ = c.close(fd);
        }
    }
    fn stop(w: *Web) void {
        w.over.store(true, .release);
        if (mac) return @import("../../operating_systems/pc.zig").closeListener(w.fd, w.port, w.t);
        _ = c.shutdown(w.fd, c.SHUT.RDWR);
        w.t.join();
        _ = c.close(w.fd);
    }
};

const Asked = struct {
    yes: bool,
    only: []const u8 = "", // yes to this host alone
    host: [64]u8 = undefined,
    len: usize = 0,
    n: usize = 0,

    fn may(ctx: *anyopaque, host: []const u8) bool {
        const x: *Asked = @ptrCast(@alignCast(ctx));
        x.n += 1;
        x.len = @min(host.len, x.host.len);
        @memcpy(x.host[0..x.len], host[0..x.len]);
        return x.yes and (x.only.len == 0 or std.mem.eql(u8, host, x.only));
    }
};

test "sandbox net: this computer, its networks and other ports are refused, by name, number and proxy" {
    if (@import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    var w: Web = undefined;
    try w.start();
    defer w.stop();
    const a = b.ar.allocator();
    for ([_][]const u8{
        "http://127.0.0.1:{d}/x", "http://127.0.0.1/x",  "http://localhost/x",      "https://localhost/x",         "http://10.0.0.1/x",
        "http://192.168.1.1/x",   "http://100.100.1.1/", "http://169.254.169.254/", "http://[::1]/x",              "http://[fd7a::1]/x",
        "http://2130706433/x",    "http://0x7f.1/x",     "http://0/x",              "http://[::ffff:127.0.0.1]/x",
    }) |u| {
        const url = try std.mem.replaceOwned(u8, a, u, "{d}", try std.fmt.allocPrint(a, "{d}", .{w.port}));
        const r = try shell.run(a, io, .{ .root = b.root, .cache = b.cache, .net = .open, .command = try std.fmt.allocPrint(a, "curl -sS -m 5 -f --noproxy '' '{s}'; e=$?; curl -sS -m 5 -f --noproxy '*' '{s}' && exit 0; exit $e", .{ url, url }) });
        if (r.code == 0 or std.mem.indexOf(u8, r.text, "was not reached") == null) {
            std.debug.print("{s}: {s}\n", .{ url, r.text });
            return error.TestUnexpectedResult;
        }
    }
    try testing.expectEqual(@as(usize, 0), w.n);
}

test "sandbox net: a request goes through, plain and by tunnel; nothing else does without a network" {
    if (@import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    var w: Web = undefined;
    try w.start();
    defer w.stop();
    net.local_ok = true;
    defer net.local_ok = false;
    const a = b.ar.allocator();
    const get = try std.fmt.allocPrint(a, "curl -sS -m 5 -f --noproxy '' http://localhost:{d}/x && curl -sS -m 5 -f --noproxy '' -p http://localhost:{d}/x", .{ w.port, w.port });
    var o: shell.Options = .{ .root = b.root, .cache = b.cache, .net = .open, .command = get };
    const all = try shell.run(a, io, o);
    try testing.expectEqualStrings("hellohello", all.text);
    try testing.expect(all.connected and !(try shell.run(a, io, .{ .root = b.root, .cache = b.cache, .net = .open, .command = "true" })).connected);
    o.net = .none;
    try testing.expect((try shell.run(a, io, o)).code != 0);
    try testing.expectEqual(@as(usize, 2), w.n);
    // asked once for a host, and only when it connects
    for ([_]bool{ true, false }) |yes| {
        var x: Asked = .{ .yes = yes };
        o.net = .ask;
        o.may = Asked.may;
        o.may_ctx = &x;
        const r = try shell.run(a, io, o);
        try testing.expectEqual(yes, r.code == 0);
        try testing.expectEqualStrings("localhost", x.host[0..x.len]);
        try testing.expectEqual(@as(usize, 1), x.n);
        o.command = "echo quiet";
        try testing.expectEqualStrings("quiet\n", (try shell.run(a, io, o)).text);
        try testing.expectEqual(@as(usize, 1), x.n);
        o.command = get;
    }
    try testing.expectEqual(@as(usize, 4), w.n);
    // a yes for one host is none for the next: a script may go anywhere after it
    var x: Asked = .{ .yes = true, .only = "localhost" };
    o.may_ctx = &x;
    o.command = try std.fmt.allocPrint(a, "{s}; curl -sS -m 5 -f --noproxy '' http://127.0.0.1:{d}/x; curl -sS -m 5 -f --noproxy '' http://localhost:{d}/x", .{ get, w.port, w.port });
    const r = try shell.run(a, io, o);
    try testing.expect(std.mem.indexOf(u8, r.text, "127.0.0.1 was not reached: it was not allowed") != null and std.mem.count(u8, r.text, "hello") == 3);
    try testing.expectEqual(@as(usize, 2), x.n);
    try testing.expectEqualStrings("127.0.0.1", x.host[0..x.len]);
    try testing.expectEqual(@as(usize, 7), w.n);
}

test "sandbox net: a request without a single header goes through" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    var w: Web = undefined;
    try w.start();
    defer w.stop();
    net.local_ok = true;
    defer net.local_ok = false;
    const a = b.ar.allocator();
    const r = try shell.run(a, io, .{ .root = b.root, .cache = b.cache, .net = .open, .command = try std.fmt.allocPrint(a, "h=${{http_proxy#*//}}; h=${{h%/}}; exec 3<>/dev/tcp/${{h%:*}}/${{h#*:}} && printf 'GET http://localhost:{d}/x HTTP/1.0\\r\\n\\r\\n' >&3; timeout 5 cat <&3", .{w.port}) });
    errdefer std.debug.print("{s}\n", .{r.text});
    try testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, r.text, "\n"), "hello"));
}

test "sandbox net: a run's proxy token is asked of macOS loopback callers, and only they hold it" {
    var n: net.Net = .{ .fd = -1, .port = 61081, .gate = .init(.open) };
    // on Linux no token is configured: every caller passes, as inside the namespace
    try testing.expect(n.authOk("CONNECT x:443 HTTP/1.1\r\n\r\n"));
    const cred = "zinc:0123456789abcdef0123456789abcdef";
    var enc_buf: [128]u8 = undefined;
    const enc = std.base64.standard.Encoder.encode(&enc_buf, cred);
    @memcpy(n.token[0..32], "0123456789abcdef0123456789abcdef");
    n.token_n = 32;
    @memcpy(n.auth[0..enc.len], enc);
    n.auth_n = enc.len;
    const good = try std.fmt.allocPrint(testing.allocator, "CONNECT x:443 HTTP/1.1\r\nProxy-Authorization: Basic {s}\r\n\r\n", .{enc});
    defer testing.allocator.free(good);
    try testing.expect(n.authOk(good));
    try testing.expect(!n.authOk("CONNECT x:443 HTTP/1.1\r\n\r\n")); // a local stranger, no token
    try testing.expect(!n.authOk("CONNECT x:443 HTTP/1.1\r\nProxy-Authorization: Basic AAAA\r\n\r\n"));
    try testing.expect(!n.authOk("CONNECT x:443 HTTP/1.1\r\nProxy-Authorization: Bearer x\r\n\r\n"));
    const url = try n.proxyUrl(testing.allocator);
    defer testing.allocator.free(url);
    try testing.expectEqualStrings("http://zinc:0123456789abcdef0123456789abcdef@127.0.0.1:61081", url);
}

test "sandbox net: a host's name with a 0 or other odd letters in it is refused before anybody is asked" {
    if (@import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    var w: Web = undefined;
    try w.start();
    defer w.stop();
    net.local_ok = true;
    defer net.local_ok = false;
    const a = b.ar.allocator();
    var x: Asked = .{ .yes = true };
    for ([_][]const u8{ "localhost\\0.github.com", "localhost\\302\\235.github.com", "localhost\\011" }) |host| {
        const cmd = try std.fmt.allocPrint(a, "exec 3<>/dev/tcp/127.0.0.1/${{https_proxy##*:}}; printf 'CONNECT {s}:{d} HTTP/1.1\\r\\n\\r\\n' >&3; head -1 <&3", .{ host, w.port });
        const r = try shell.run(a, io, .{ .root = b.root, .cache = b.cache, .net = .ask, .may = Asked.may, .may_ctx = &x, .command = cmd });
        errdefer std.debug.print("{s}: {s}\n", .{ host, r.text });
        try testing.expect(std.mem.indexOf(u8, r.text, "403") != null);
    }
    try testing.expectEqual(@as(usize, 0), x.n);
    try testing.expectEqual(@as(usize, 0), w.n);
}
