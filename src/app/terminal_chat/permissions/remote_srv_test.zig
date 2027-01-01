//! The snapshot route and the page at /remote, over loopback sockets with a double for the
//! chat (remote_srv.zig's own tests cover login, state, message, answer, stop and events).
const std = @import("std");
const srv_mod = @import("remote_srv.zig");
const remote_auth = @import("remote_auth.zig");
const events = @import("../events.zig");
const panel = @import("../screen/panel.zig");
const ui_embed = @import("../../../server/web_page/ui_embed.zig");
const libc = @import("../../../operating_systems/pc.zig").c;

const Fake = struct {
    busy: bool = false,
    gen: u64 = 7,
    qs: []const panel.Question = &.{},
    project: []const u8 = "proj",
    branch: []const u8 = "main",

    fn chat(f: *Fake) srv_mod.Chat {
        return .{ .ctx = f, .push = pushFn, .stop = stopFn, .answer = answerFn, .state = stateFn };
    }
    fn pushFn(_: *anyopaque, _: []const u8) anyerror!bool {
        return true;
    }
    fn stopFn(_: *anyopaque) void {}
    fn answerFn(_: *anyopaque, _: u64, _: []const []const u8) anyerror!bool {
        return false;
    }
    fn stateFn(ctx: *anyopaque, _: std.mem.Allocator) anyerror!srv_mod.State {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        return .{
            .busy = f.busy,
            .standing = if (f.qs.len > 0) .{ .gen = f.gen, .questions = f.qs } else null,
            .project = f.project,
            .branch = f.branch,
        };
    }
};

fn monoMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms));
}
fn nowS(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
}
fn put(fd: libc.fd_t, data: []const u8) bool {
    var off: usize = 0;
    while (off < data.len) {
        const n = libc.write(fd, data[off..].ptr, data.len - off);
        if (n > 0) off += @intCast(n) else if (n == 0 or libc.errno(n) != .INTR) return false;
    }
    return true;
}
fn exchange(port: u16, req: []const u8) ![]u8 {
    const a = std.testing.allocator;
    const fd = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
    if (fd < 0) return error.ConnectFailed;
    defer _ = libc.close(fd);
    var sa: libc.sockaddr.in = .{ .family = libc.AF.INET, .port = std.mem.nativeToBig(u16, port), .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    if (libc.connect(fd, @ptrCast(&sa), @sizeOf(libc.sockaddr.in)) != 0) return error.ConnectFailed;
    if (!put(fd, req)) return error.ConnectFailed;
    _ = libc.shutdown(fd, libc.SHUT.WR);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var b: [4096]u8 = undefined;
    const end = monoMs(std.testing.io) + 5000;
    while (monoMs(std.testing.io) < end) {
        var p = [_]libc.pollfd{.{ .fd = fd, .events = libc.POLL.IN, .revents = 0 }};
        if (libc.poll(&p, p.len, 200) <= 0) continue;
        const n = libc.read(fd, &b, b.len);
        if (n <= 0) break;
        try out.appendSlice(a, b[0..@intCast(n)]);
    }
    return out.toOwnedSlice(a);
}
fn get(a: std.mem.Allocator, port: u16, path: []const u8, extra: []const u8) ![]u8 {
    const rq = try std.fmt.allocPrint(a, "GET {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n{s}\r\n", .{ path, port, extra });
    defer a.free(rq);
    return exchange(port, rq);
}
fn hasStatus(resp: []const u8, code: []const u8) bool {
    return resp.len >= 9 + code.len and std.mem.startsWith(u8, resp, "HTTP/1.1 ") and std.mem.eql(u8, resp[9..][0..code.len], code);
}
fn start(a: std.mem.Allocator, auth: *remote_auth.Auth, log: *events.Log, fake: *Fake) !*srv_mod.Server {
    return srv_mod.Server.start(.{
        .gpa = a,
        .io = std.testing.io,
        .auth = auth,
        .log = log,
        .chat = fake.chat(),
        .addrs = &.{.{ 127, 0, 0, 1 }},
        .ui = &ui_embed.test_bundle,
    });
}
fn login(a: std.mem.Allocator, port: u16, auth: *remote_auth.Auth, hdr: *[96]u8) ![]const u8 {
    const code = remote_auth.totp(&auth.secret, nowS(std.testing.io));
    var body: [32]u8 = undefined;
    const text = try std.fmt.bufPrint(&body, "{{\"code\":\"{s}\"}}", .{code[0..]});
    const rq = try std.fmt.allocPrint(a, "POST /remote/login HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ port, text.len, text });
    defer a.free(rq);
    const resp = try exchange(port, rq);
    defer a.free(resp);
    if (!hasStatus(resp, "200")) return error.LoginFailed;
    const at = std.mem.indexOf(u8, resp, srv_mod.cookie_name ++ "=") orelse return error.LoginFailed;
    const token = resp[at + srv_mod.cookie_name.len + 1 ..][0..64];
    return std.fmt.bufPrint(hdr, "Cookie: {s}={s}\r\n", .{ srv_mod.cookie_name, token });
}
fn testAuth() remote_auth.Auth {
    var auth: remote_auth.Auth = .{ .secret = @splat(0) };
    @memcpy(auth.secret[0..20], "12345678901234567890");
    return auth;
}

test "remote_srv: the snapshot carries state, project and branch, and the kept events; cookie required" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var auth = testAuth();
    var fake: Fake = .{ .busy = true };
    const qs = [_]panel.Question{.{ .text = "Which?", .choices = &.{ .{ .label = "Yes" }, .{ .label = "No" } } }};
    fake.qs = &qs;
    var log: events.Log = .{ .gpa = a, .io = std.testing.io };
    defer log.deinit();
    _ = try log.add("zinc.user", .{ .line = "first words" });
    _ = try log.add("zinc.note", .{ .line = "early" });
    const srv = try start(a, &auth, &log, &fake);
    defer srv.deinit();

    { // no cookie: nothing
        const resp = try get(a, srv.port, "/remote/snapshot", "");
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "401"));
    }
    var cookie_buf: [96]u8 = undefined;
    const cookie = try login(a, srv.port, &auth, &cookie_buf);
    const resp = try get(a, srv.port, "/remote/snapshot", cookie);
    defer a.free(resp);
    try std.testing.expect(hasStatus(resp, "200"));
    for ([_][]const u8{
        "\"seq\":2", "\"busy\":true",     "\"project\":\"proj\"",                                                                                       "\"branch\":\"main\"",
        "\"gen\":7", "\"label\":\"Yes\"", "\"events\":[{\"type\":\"zinc.user\",\"line\":\"first words\"},{\"type\":\"zinc.note\",\"line\":\"early\"}]",
    }) |want| try std.testing.expect(std.mem.indexOf(u8, resp, want) != null);
}

test "remote_srv: /remote and its assets are the page with no cookie; the API still needs one" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var auth = testAuth();
    var fake: Fake = .{};
    var log: events.Log = .{ .gpa = a, .io = std.testing.io };
    defer log.deinit();
    const srv = try start(a, &auth, &log, &fake);
    defer srv.deinit();

    { // the page itself
        const resp = try get(a, srv.port, "/remote", "");
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "200"));
        try std.testing.expect(std.mem.indexOf(u8, resp, "text/html; charset=utf-8") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp, "<base href=\"/\">") != null);
    }
    { // an asset of the page
        const resp = try get(a, srv.port, "/_app/immutable/app.abc123.js", "");
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "200"));
        try std.testing.expect(std.mem.indexOf(u8, resp, "text/javascript") != null);
    }
    { // the API is not the page
        const resp = try get(a, srv.port, "/remote/state", "");
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "401"));
    }
    { // a missing asset, signed in: plainly not found
        var cookie_buf: [96]u8 = undefined;
        const cookie = try login(a, srv.port, &auth, &cookie_buf);
        const resp = try get(a, srv.port, "/_app/missing.js", cookie);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "404"));
    }
}

test "remote_srv: transcribe needs the cookie, and an empty recording is refused without sherpa-onnx-offline or ffmpeg" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var auth = testAuth();
    var fake: Fake = .{};
    var log: events.Log = .{ .gpa = a, .io = std.testing.io };
    defer log.deinit();
    const srv = try start(a, &auth, &log, &fake);
    defer srv.deinit();
    const port = srv.port;
    // no cookie: nothing, status or recording alike
    {
        const resp = try get(a, port, "/remote/transcribe", "");
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "401"));
    }
    var cookie_buf: [96]u8 = undefined;
    const cookie = try login(a, port, &auth, &cookie_buf);
    { // status: it can say either way, against whatever this machine has installed
        const resp = try get(a, port, "/remote/transcribe", cookie);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "200"));
        try std.testing.expect(std.mem.indexOf(u8, resp, "\"available\":") != null);
    }
    { // an empty recording is refused before anything runs
        var rq_buf: [256]u8 = undefined;
        const rq = try std.fmt.bufPrint(&rq_buf, "POST /remote/transcribe HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n{s}Content-Type: audio/webm\r\nContent-Length: 0\r\n\r\n", .{ port, cookie });
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "400"));
    }
    { // a foreign Origin is refused at the gate, cookie or not
        var rq_buf: [256]u8 = undefined;
        const rq = try std.fmt.bufPrint(&rq_buf, "POST /remote/transcribe HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: https://evil.example\r\n{s}Content-Type: audio/webm\r\nContent-Length: 1\r\n\r\nx", .{ port, cookie });
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "403"));
    }
}

test "remote_srv: after the log was cut, a snapshot still starts a late screen where events cannot" {
    const a = std.testing.allocator;
    var log: events.Log = .{ .gpa = a, .io = std.testing.io, .max = 120 };
    defer log.deinit();
    for (0..20) |_| _ = try log.add("zinc.note", .{ .line = "a note that is kept awhile" });
    var ar: std.heap.ArenaAllocator = .init(a);
    defer ar.deinit();
    var r: events.Reader = .{ .log = &log };
    try std.testing.expectError(error.Missed, r.next(ar.allocator(), false)); // from the start: too late
    const kept = try log.snapshot(ar.allocator());
    try std.testing.expectEqual(@as(u64, 20), kept.seq);
    try std.testing.expect(kept.events.len > 0 and kept.events[0].seq > 1);
    try std.testing.expectEqual(kept.seq, kept.events[kept.events.len - 1].seq); // the page follows events from here
}
