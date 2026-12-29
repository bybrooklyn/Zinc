//! What a sign-in in the browser needs: a secret nobody else has (PKCE), a door on this
//! computer for the answer, and the browser itself.
const std = @import("std");
const builtin = @import("builtin");
const pc = @import("../../../operating_systems/pc.zig");
const libc = pc.c;
const wire = @import("../connection/wire.zig");
const Allocator = std.mem.Allocator;
const b64 = std.base64.url_safe_no_pad;

pub fn random(io: std.Io) [43]u8 {
    var r: [32]u8 = undefined;
    io.random(&r);
    var out: [43]u8 = undefined;
    _ = b64.Encoder.encode(&out, &r);
    return out;
}

/// The part of the secret that goes ahead: only who has the secret can use the answer.
pub fn challenge(verifier: *const [43]u8) [43]u8 {
    var h: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier, &h, .{});
    var out: [43]u8 = undefined;
    _ = b64.Encoder.encode(&out, &h);
    return out;
}

/// `s` as a value in an address or a form.
pub fn quoted(w: *std.Io.Writer, s: []const u8) !void {
    for (s) |c| if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') try w.writeByte(c) else try w.print("%{X:0>2}", .{c});
}

pub fn form(a: Allocator, fields: []const [2][]const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    for (fields, 0..) |f, i| {
        if (i > 0) try out.writer.writeByte('&');
        try out.writer.writeAll(f[0]);
        try out.writer.writeByte('=');
        try quoted(&out.writer, f[1]);
    }
    return out.written();
}

/// The value of `key` in "?a=b&c=d", "%" and "+" undone.
pub fn param(a: Allocator, query: []const u8, key: []const u8) !?[]const u8 {
    var it = std.mem.tokenizeAny(u8, if (std.mem.indexOfScalar(u8, query, '?')) |i| query[i + 1 ..] else query, "&#");
    while (it.next()) |x| {
        const eq = std.mem.indexOfScalar(u8, x, '=') orelse continue;
        if (!std.mem.eql(u8, x[0..eq], key)) continue;
        const v = try a.dupe(u8, x[eq + 1 ..]);
        std.mem.replaceScalar(u8, v, '+', ' ');
        return std.Uri.percentDecodeInPlace(v);
    }
    return null;
}

const page = "<!doctype html><meta charset=utf-8><title>Zinc</title><style>body{font:18px system-ui;margin:20vh auto;max-width:28em;text-align:center;color-scheme:light dark}</style>";

/// The door: it takes one answer, for one path, with the state it was opened for.
pub const Door = struct {
    fd: libc.fd_t,
    port: u16,

    pub fn open() !Door {
        const fd = libc.socket(libc.AF.INET, libc.SOCK.STREAM | (if (builtin.os.tag == .linux) @as(u32, libc.SOCK.CLOEXEC) else 0), 0);
        if (fd < 0) return error.NoDoor;
        errdefer _ = libc.close(fd);
        var addr: libc.sockaddr.in = .{ .family = libc.AF.INET, .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
        if (libc.bind(fd, @ptrCast(&addr), @sizeOf(libc.sockaddr.in)) != 0 or libc.listen(fd, 8) != 0) return error.NoDoor;
        var len: libc.socklen_t = @sizeOf(libc.sockaddr.in);
        _ = libc.getsockname(fd, @ptrCast(&addr), &len);
        return .{ .fd = fd, .port = std.mem.bigToNative(u16, addr.port) };
    }

    pub fn close(d: *const Door) void {
        _ = libc.close(d.fd);
    }

    /// The query of the answer; null: `stop` said so first.
    pub fn wait(d: *const Door, a: Allocator, path: []const u8, state: []const u8, stop: wire.Stop) !?[]const u8 {
        while (!stop.now()) {
            var p = [1]libc.pollfd{.{ .fd = d.fd, .events = libc.POLL.IN, .revents = 0 }};
            if (libc.poll(&p, 1, 100) <= 0) continue;
            const c = libc.accept(d.fd, null, null);
            if (c < 0) continue;
            defer _ = libc.close(c);
            var b: [16384]u8 = undefined;
            var n: usize = 0;
            var left: usize = 20; // two seconds: a connection that says nothing holds nobody up
            while (n < b.len and std.mem.indexOf(u8, b[0..n], "\r\n\r\n") == null and left > 0) {
                var q = [1]libc.pollfd{.{ .fd = c, .events = libc.POLL.IN, .revents = 0 }};
                if (libc.poll(&q, 1, 100) <= 0) {
                    left -= 1;
                    continue;
                }
                const k = libc.read(c, b[n..].ptr, b.len - n);
                if (k <= 0) break;
                n += @intCast(k);
            }
            var words = std.mem.tokenizeScalar(u8, b[0 .. std.mem.indexOf(u8, b[0..n], "\r\n") orelse n], ' ');
            const get = std.mem.eql(u8, words.next() orelse "", "GET");
            const target = words.next() orelse "";
            const at = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
            if (!get or !std.mem.eql(u8, target[0..at], path)) {
                answer(c, "404 Not Found", "Nothing here.");
                continue;
            }
            // somebody else's answer is not taken, and does not end the wait
            if (!std.mem.eql(u8, try param(a, target[at..], "state") orelse "", state)) {
                answer(c, "400 Bad Request", "This is not the sign-in Zinc waits for.");
                continue;
            }
            answer(c, "200 OK", if (try param(a, target[at..], "error") != null) "It was not allowed. You can close this page." else "Zinc has it. You can close this page.");
            return try a.dupe(u8, target[at..]);
        }
        return null;
    }

    fn answer(c: libc.fd_t, status: []const u8, say: []const u8) void {
        var b: [1024]u8 = undefined;
        const s = std.fmt.bufPrint(&b, "HTTP/1.1 {s}\r\nContent-Type: text/html\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}{s}", .{ status, page.len + say.len, page, say }) catch return;
        @import("../../commands/server/hclient.zig").writeAll(c, s) catch {};
    }
};

/// Whether a browser was started (that it shows the page nobody can tell).
pub fn browse(io: std.Io, url: []const u8) bool {
    const desktop = @import("../../../operating_systems/desktop.zig");
    var b: [desktop.most][]const u8 = undefined;
    const argv: []const []const u8 = switch (builtin.os.tag) {
        .macos => &.{ "open", url },
        .windows => &.{ "rundll32", "url.dll,FileProtocolHandler", url },
        else => &.{ "xdg-open", url },
    };
    if (builtin.os.tag == .linux and libc.getenv("DISPLAY") == null and libc.getenv("WAYLAND_DISPLAY") == null) return false;
    var p = std.process.spawn(io, .{ .argv = desktop.may(&b, argv) orelse return false, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch return false;
    const t = std.Thread.spawn(.{}, reap, .{ io, p }) catch {
        _ = p.wait(io) catch {};
        return true;
    };
    t.detach();
    return true;
}

fn reap(io: std.Io, p_: std.process.Child) void {
    var p = p_;
    _ = p.wait(io) catch {};
}

test "oauth: the challenge of RFC 7636, forms and answers" {
    try std.testing.expectEqualStrings("E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", &challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"));
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try std.testing.expectEqualStrings("a=x%20y%26&b=%C3%A9~", try form(a, &.{ .{ "a", "x y&" }, .{ "b", "\u{e9}~" } }));
    const q = "http://localhost:1/callback?code=a%2Fb&scope=x+y&state=s#z=1";
    try std.testing.expectEqualStrings("a/b", (try param(a, q, "code")).?);
    try std.testing.expectEqualStrings("x y", (try param(a, q, "scope")).?);
    try std.testing.expectEqualStrings("s", (try param(a, q, "state")).?);
    try std.testing.expect(try param(a, q, "co") == null);
    try std.testing.expect(!std.mem.eql(u8, &random(std.testing.io), &random(std.testing.io)));
}

test "oauth: the door takes the answer it waits for, and no other" {
    const io = std.testing.io;
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const d: Door = try .open();
    defer d.close();
    const T = struct {
        fn go(port: u16, st: *[3]u16) void {
            var w: wire.Wire = .init(std.testing.allocator, std.testing.io);
            defer w.deinit();
            var r: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer r.deinit();
            for ([_][]const u8{ "/favicon.ico", "/callback?code=evil&state=other", "/callback?code=c-1&state=mine" }, st) |p, *s| {
                const u = std.fmt.allocPrint(r.allocator(), "http://127.0.0.1:{d}{s}", .{ port, p }) catch return;
                s.* = (w.fetch(r.allocator(), .{ .method = .GET, .url = u }) catch return).status;
            }
        }
        fn never(_: *anyopaque) bool {
            return false;
        }
        fn now(_: *anyopaque) bool {
            return true;
        }
    };
    _ = io;
    var st: [3]u16 = @splat(0);
    const th = try std.Thread.spawn(.{}, T.go, .{ d.port, &st });
    const q = (try d.wait(a, "/callback", "mine", .{ .ctx = &st, .f = T.never })).?;
    th.join();
    try std.testing.expectEqualStrings("c-1", (try param(a, q, "code")).?);
    try std.testing.expectEqualSlices(u16, &.{ 404, 400, 200 }, &st);
    try std.testing.expect(try d.wait(a, "/callback", "mine", .{ .ctx = &st, .f = T.now }) == null);
}
