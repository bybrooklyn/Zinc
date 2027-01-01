//! Tests of access.zig.
const std = @import("std");
const builtin = @import("builtin");
const libc = @import("../../operating_systems/pc.zig").c;
const peer_uid = @import("peer_uid.zig");
const access = @import("access.zig");
const Peer = access.Peer;
const Verdict = access.Verdict;
const classify4 = access.classify4;
const classify6 = access.classify6;
const viaTailscale = access.viaTailscale;
const check = access.check;
const caller = access.caller;
const owner = access.owner;
const toolsVerdict = access.toolsVerdict;
const tenantOf = access.tenantOf;
const hereOverTailscale = access.hereOverTailscale;
const fromHere = access.fromHere;
const tailnetFree = access.tailnetFree;
const hostOk = access.hostOk;
const parse4 = access.parse4;
const Tunnel = access.Tunnel;
const tunnel = access.tunnel;

test "tailnet: /props is keyless (the web UI chats), admin still needs the key" {
    const host = " HTTP/1.1\r\nHost: 100.64.0.9:8080\r\n\r\n";
    try std.testing.expect(tailnetFree("GET /props" ++ host));
    try std.testing.expect(!tailnetFree("GET /zinc/admin" ++ host));
}

/// This machine on the tailnet, for the tests below: 100.101.1.2, "box.tail1234.ts.net".
fn ownForTest() void {
    access.test_addr = .{ 100, 101, 1, 2 };
    access.own_name = "box.tail1234.ts.net";
}

fn ownReset() void {
    access.test_addr = null;
    access.own_name = "";
}

test "the owner's own peer counts as this computer: everything, the same Host and Origin checks, no header" {
    ownForTest();
    defer ownReset();
    const h = "Host: box.tail1234.ts.net:8080\r\n\r\n";
    for ([_][]const u8{ "GET /zinc/settings", "GET /zinc/conversations", "PUT /zinc/settings", "POST /v1/chat/completions" }) |r| {
        const req = try std.fmt.allocPrint(std.testing.allocator, "{s} HTTP/1.1\r\n{s}", .{ r, h });
        defer std.testing.allocator.free(req);
        try std.testing.expectEqual(Verdict.ok, check("k", .owner, req));
        try std.testing.expectEqual(Verdict.ok, toolsVerdict("k", .owner, req));
        try std.testing.expect(check("k", .tailscale, req) == .ok or std.mem.indexOf(u8, r, "/zinc/") != null);
    }
    // what loopback itself may not do without the key
    for ([_][]const u8{ "PUT /zinc/mcp", "POST /zinc/admin/restart" }) |r| {
        const req = try std.fmt.allocPrint(std.testing.allocator, "{s} HTTP/1.1\r\n{s}", .{ r, h });
        defer std.testing.allocator.free(req);
        try std.testing.expectEqual(Verdict.unauthorized, check("k", .owner, req));
        try std.testing.expectEqual(Verdict.no_key, check(null, .owner, req));
    }
    try std.testing.expectEqual(Verdict.forbidden, check("k", .owner, "GET /zinc/settings HTTP/1.1\r\nHost: evil.example\r\n\r\n"));
    try std.testing.expectEqual(Verdict.forbidden, check("k", .owner, "GET /zinc/settings HTTP/1.1\r\nOrigin: https://other.ts.net\r\n" ++ h));
    // through `tailscale serve` or Funnel: a proxy's request, key or nothing
    for ([_][]const u8{ "X-Forwarded-For: 100.64.0.3", "Tailscale-User-Login: a@b", "Tailscale-Funnel-Request: ?1" }) |x| {
        const req = try std.fmt.allocPrint(std.testing.allocator, "GET /zinc/settings HTTP/1.1\r\n{s}\r\nHost: 127.0.0.1\r\n\r\n", .{x});
        defer std.testing.allocator.free(req);
        try std.testing.expectEqual(Verdict.unauthorized, check("k", .loopback, req));
        try std.testing.expectEqual(Verdict.unauthorized, check("k", .owner, req));
    }
}

test "MCP edits and restarts need the key from every peer" {
    ownForTest();
    defer ownReset();
    const put = "PUT /zinc/mcp HTTP/1.1\r\nHost: localhost\r\n";
    const rst = "POST /zinc/admin/restart?x=1 HTTP/1.1\r\nHost: 100.101.1.2\r\n";
    for ([_]Peer{ .loopback, .tailscale, .other }) |p| {
        try std.testing.expectEqual(Verdict.no_key, check(null, p, put ++ "\r\n"));
        try std.testing.expectEqual(Verdict.unauthorized, check("k", p, put ++ "\r\n"));
        try std.testing.expectEqual(Verdict.ok, check("k", p, put ++ "x-api-key: k\r\n\r\n"));
    }
    try std.testing.expectEqual(Verdict.unauthorized, check("k", .tailscale, rst ++ "\r\n"));
    try std.testing.expectEqual(Verdict.ok, check("k", .tailscale, rst ++ "Authorization: Bearer k\r\n\r\n"));
    try std.testing.expectEqual(Verdict.forbidden, check("k", .loopback, "PUT /zinc/mcp HTTP/1.1\r\nHost: evil.com\r\nx-api-key: k\r\n\r\n"));
    // reads stay keyless there
    try std.testing.expectEqual(Verdict.ok, check("k", .loopback, "GET /zinc/mcp HTTP/1.1\r\nHost: localhost\r\n\r\n"));
    try std.testing.expectEqual(Verdict.ok, check(null, .loopback, "PUT /zinc/settings HTTP/1.1\r\nHost: localhost\r\n\r\n"));
}

test "a 100.64/10 address on another interface (CGNAT) is not the Tailscale address" {
    const ts: [4]u8 = .{ 100, 101, 1, 2 };
    try std.testing.expectEqual(Tunnel.exact, tunnel("tailscale0", ts));
    try std.testing.expectEqual(Tunnel.maybe, tunnel("utun4", ts));
    try std.testing.expectEqual(Tunnel.maybe, tunnel("tailscale1", ts));
    for ([_][]const u8{ "eth0", "wlan0", "ppp0", "enp5s0", "en0" }) |n| try std.testing.expectEqual(Tunnel.no, tunnel(n, ts));
    try std.testing.expectEqual(Tunnel.no, tunnel("tailscale0", .{ 192, 168, 1, 2 }));
}

test "a 100.64/10 source that did not reach the Tailscale address is not trusted" {
    try std.testing.expectEqual(Peer.other, viaTailscale(.tailscale, false));
    try std.testing.expectEqual(Peer.tailscale, viaTailscale(.tailscale, true));
    try std.testing.expectEqual(Peer.loopback, viaTailscale(.loopback, false));
}

test "peers: loopback, Tailscale v4 and v6, others" {
    try std.testing.expectEqual(Peer.loopback, classify4(.{ 127, 0, 0, 1 }));
    try std.testing.expectEqual(Peer.tailscale, classify4(.{ 100, 64, 0, 1 }));
    try std.testing.expectEqual(Peer.tailscale, classify4(.{ 100, 127, 255, 254 }));
    try std.testing.expectEqual(Peer.other, classify4(.{ 100, 128, 0, 1 }));
    try std.testing.expectEqual(Peer.other, classify4(.{ 100, 63, 0, 1 }));
    try std.testing.expectEqual(Peer.other, classify4(.{ 192, 168, 1, 5 }));
    var v6: [16]u8 = @splat(0);
    v6[15] = 1;
    try std.testing.expectEqual(Peer.loopback, classify6(v6));
    v6 = .{ 0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 9 }; // fd7a:115c:a1e0::/48 (tailscale ip -6)
    try std.testing.expectEqual(Peer.tailscale, classify6(v6));
    v6[5] = 0xe4; // the old, wrong prefix is not tailnet
    try std.testing.expectEqual(Peer.other, classify6(v6));
    v6 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 100, 100, 1, 2 };
    try std.testing.expectEqual(Peer.tailscale, classify6(v6));
}

test "access: keyless for loopback, chat-only for Tailscale, key for the rest" {
    ownForTest();
    defer ownReset();
    const get = "GET /zinc/admin HTTP/1.1\r\n";
    const chat = "POST /v1/chat/completions HTTP/1.1\r\n";
    const T = struct { key: ?[]const u8, peer: Peer, req: []const u8, want: Verdict };
    const cases = [_]T{
        .{ .key = null, .peer = .loopback, .req = get ++ "Host: localhost:8080\r\n\r\n", .want = .ok },
        .{ .key = "k", .peer = .loopback, .req = get ++ "Host: localhost\r\n\r\n", .want = .ok },
        .{ .key = "k", .peer = .tailscale, .req = chat ++ "Host: 100.101.1.2:8080\r\n\r\n", .want = .ok },
        .{ .key = null, .peer = .tailscale, .req = chat ++ "Host: box.tail1234.ts.net\r\nOrigin: http://box.tail1234.ts.net\r\n\r\n", .want = .ok },
        .{ .key = null, .peer = .tailscale, .req = chat ++ "Host: evil.com\r\n\r\n", .want = .forbidden },
        .{ .key = null, .peer = .loopback, .req = get ++ "Host: box\r\n\r\n", .want = .forbidden },
        .{ .key = null, .peer = .loopback, .req = get ++ "Host: localhost\r\nOrigin: https://evil.com\r\n\r\n", .want = .forbidden },
        // a page on another origin: anyone's Funnel site (*.ts.net), another tailnet host
        .{ .key = null, .peer = .tailscale, .req = chat ++ "Host: 100.101.1.2:8080\r\nOrigin: https://evil.tail99.ts.net\r\n\r\n", .want = .forbidden },
        .{ .key = null, .peer = .tailscale, .req = chat ++ "Host: box:8080\r\nOrigin: http://other:8080\r\n\r\n", .want = .forbidden },
        .{ .key = null, .peer = .loopback, .req = get ++ "Host: localhost:8080\r\nOrigin: http://100.64.0.7:8080\r\n\r\n", .want = .forbidden },
        // another local page (a dev server on :3000) is not this origin; same port, other spelling is
        .{ .key = null, .peer = .loopback, .req = chat ++ "Host: 127.0.0.1:8080\r\nOrigin: http://localhost:3000\r\n\r\n", .want = .forbidden },
        .{ .key = null, .peer = .loopback, .req = chat ++ "Host: 127.0.0.1:8080\r\nOrigin: http://localhost:8080\r\n\r\n", .want = .ok },
        .{ .key = null, .peer = .tailscale, .req = chat ++ "Host: Box:8080\r\nOrigin: http://box:8080\r\n\r\n", .want = .ok },
        .{ .key = null, .peer = .other, .req = get ++ "Host: 192.168.1.5\r\n\r\n", .want = .forbidden },
        .{ .key = "k", .peer = .other, .req = get ++ "Host: 192.168.1.5\r\n\r\n", .want = .unauthorized },
        .{ .key = "k", .peer = .other, .req = get ++ "Host: x\r\nAuthorization: Bearer k\r\n\r\n", .want = .ok },
        .{ .key = "k", .peer = .other, .req = get ++ "Host: x\r\nx-api-key: kk\r\n\r\n", .want = .unauthorized },
    };
    for (cases) |c| try std.testing.expectEqual(c.want, check(c.key, c.peer, c.req));
    try std.testing.expectEqual(@as(?[4]u8, .{ 100, 64, 1, 2 }), parse4("100.64.1.2"));
    try std.testing.expect(parse4("1.2.3") == null and parse4("1.2.3.256") == null);
}

test "a Tailscale peer without the key may chat, nothing else (owner, 2026-12-11)" {
    ownForTest();
    defer ownReset();
    const host = " HTTP/1.1\r\nHost: box:8080\r\n\r\n";
    const free = [_][]const u8{
        "POST /v1/chat/completions",    "POST /v1/messages?beta=true", "POST /v1/responses", "GET /v1/models",
        "GET /v1/models/qwen4-35b-a3b", "GET /health",                 "GET /",              "GET /_app/immutable/a.js",
        "HEAD /index.html",
    };
    inline for (free) |r| try std.testing.expectEqual(Verdict.ok, check("k", .tailscale, r ++ host));
    const keyed = [_][]const u8{
        "GET /zinc/admin",                   "PUT /zinc/admin",                      "GET /zinc/settings",      "PUT /zinc/settings",
        "GET /zinc/mcp",                     "GET /zinc/mcp/tools",                  "GET /zinc/conversations", "POST /zinc/conversations",
        "GET /zinc/conversations/c1/stream", "POST /zinc/conversations/c1/messages", "POST /zinc/files",        "GET /zinc/files/abc",
        "GET /zinc/system-prompt",           "POST /zinc/setup/start",               "GET /zinc/setup/status",  "POST /zinc/tools/approve",
        "GET /slots",                        "POST /tokenize",                       "POST /zinc/pause",        "GET /v1/model/placement",
        "GET /zinc/transcribe",              "POST /zinc/transcribe",                "GET //zinc/admin",        "OPTIONS /v1/chat/completions",
        "GET http://box/zinc/admin",         "POST /v1/chat/completions/x",
    };
    inline for (keyed) |r| {
        try std.testing.expectEqual(Verdict.unauthorized, check("k", .tailscale, r ++ host));
        try std.testing.expectEqual(Verdict.no_key, check(null, .tailscale, r ++ host));
        const with = try std.mem.concat(std.testing.allocator, u8, &.{ r, " HTTP/1.1\r\nHost: box:8080\r\nx-api-key: k\r\n\r\n" });
        defer std.testing.allocator.free(with);
        try std.testing.expectEqual(Verdict.ok, check("k", .tailscale, with));
        // loopback is unchanged: keyless
        try std.testing.expectEqual(Verdict.ok, check("k", .loopback, r ++ " HTTP/1.1\r\nHost: localhost:8080\r\n\r\n"));
    }
}

test "another user of this computer chats without the key, and needs it for the rest" {
    const T = struct { []const u8, Verdict, Verdict }; // no key set; a key set and not given
    for ([_]T{
        .{ "POST /v1/chat/completions", .ok, .ok },
        .{ "GET /v1/models", .ok, .ok },
        .{ "GET /", .ok, .ok },
        .{ "GET /zinc/conversations", .no_key, .unauthorized },
        .{ "GET /zinc/conversations/c1/export?format=md", .no_key, .unauthorized },
        .{ "DELETE /zinc/conversations/c1", .no_key, .unauthorized },
        .{ "GET /zinc/system-prompt", .no_key, .unauthorized },
        .{ "PUT /zinc/settings", .no_key, .unauthorized },
        .{ "PUT /zinc/admin", .no_key, .unauthorized },
        .{ "POST /zinc/tools/approve", .no_key, .unauthorized },
        .{ "GET /zinc/files/w/c1/notes.txt", .no_key, .unauthorized },
    }) |t| {
        const req = try std.mem.concat(std.testing.allocator, u8, &.{ t[0], " HTTP/1.1\r\nHost: 127.0.0.1:8080\r\n\r\n" });
        defer std.testing.allocator.free(req);
        try std.testing.expectEqual(t[1], check(null, .neighbour, req));
        try std.testing.expectEqual(t[2], check("k", .neighbour, req));
        try std.testing.expectEqual(Verdict.ok, check("k", .loopback, req)); // the owner's own programs: as ever
        const keyed = try std.mem.concat(std.testing.allocator, u8, &.{ req[0 .. req.len - 2], "x-api-key: k\r\n\r\n" });
        defer std.testing.allocator.free(keyed);
        try std.testing.expectEqual(Verdict.ok, check("k", .neighbour, keyed));
    }
    // Zinc's own tools run as the owner
    const chat = "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost\r\nX-Zinc-Mode: harness\r\n\r\n";
    try std.testing.expectEqual(Verdict.unauthorized, toolsVerdict("k", .neighbour, chat));
    try std.testing.expectEqual(Verdict.ok, toolsVerdict("k", .loopback, chat));
    // nor may one cancel the owner's replies
    try std.testing.expect(!owner("k", .neighbour, @splat(0), chat).eql(owner("k", .loopback, @splat(0), chat)));
}

test "a page of another site: no request reaches the API, not even a GET without an Origin" {
    const T = struct { req: []const u8, site: []const u8, want: Verdict };
    for ([_]T{
        // <img src="http://127.0.0.1:8080/zinc/conversations?q=...">, on any site or another local port
        .{ .req = "GET /zinc/conversations?q=secret", .site = "cross-site", .want = .forbidden },
        .{ .req = "GET /zinc/conversations?q=secret", .site = "same-site", .want = .forbidden },
        .{ .req = "GET /zinc/conversations/c1/export", .site = "cross-site", .want = .forbidden },
        .{ .req = "GET /v1/models", .site = "cross-site", .want = .forbidden },
        .{ .req = "HEAD /health", .site = "cross-site", .want = .forbidden },
        .{ .req = "POST /v1/chat/completions", .site = "cross-site", .want = .forbidden },
        .{ .req = "POST /", .site = "cross-site", .want = .forbidden },
        // the UI, and an address typed into the bar
        .{ .req = "GET /zinc/conversations?q=secret", .site = "same-origin", .want = .ok },
        .{ .req = "GET /health", .site = "none", .want = .ok },
        // a link to the UI on another page
        .{ .req = "GET /", .site = "cross-site", .want = .ok },
    }) |t| for ([_]Peer{ .loopback, .neighbour }) |p| {
        const req = try std.mem.concat(std.testing.allocator, u8, &.{ t.req, " HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nSec-Fetch-Site: ", t.site, "\r\nx-api-key: k\r\n\r\n" });
        defer std.testing.allocator.free(req);
        try std.testing.expectEqual(t.want, check("k", p, req));
    };
    // a rebound name is stopped by the Host, whatever the page says about itself
    try std.testing.expectEqual(Verdict.forbidden, check(null, .loopback, "GET /zinc/conversations HTTP/1.1\r\nHost: evil.example:8080\r\nSec-Fetch-Site: same-origin\r\n\r\n"));
}

test "a Tailscale peer's Host is this machine's own address or MagicDNS name" {
    ownForTest();
    defer ownReset();
    for ([_][]const u8{ "100.101.1.2", "100.101.1.2:8080", "box", "BOX:8080", "box.tail1234.ts.net", "box.tail1234.ts.net.", "localhost:8080" }) |h|
        try std.testing.expect(hostOk(.tailscale, h));
    for ([_][]const u8{ "100.99.1.1", "100.64.0.7:8080", "other", "anything", "attacker.tail999.ts.net", "box.tail999.ts.net", "evil", "tail1234.ts.net", "" }) |h|
        try std.testing.expect(!hostOk(.tailscale, h));
    // loopback: its own names, and this machine's Tailscale address only
    try std.testing.expect(hostOk(.loopback, "100.101.1.2:8080") and !hostOk(.loopback, "100.99.1.1") and !hostOk(.loopback, "box"));
    // no name learned (no tailscaled): the address alone
    access.own_name = "";
    try std.testing.expect(hostOk(.tailscale, "100.101.1.2") and !hostOk(.tailscale, "box") and !hostOk(.tailscale, "box.tail1234.ts.net"));
}

test "a proxied request needs the key, whatever its peer or Host" {
    ownForTest();
    defer ownReset();
    for ([_][]const u8{ "X-Forwarded-For: 8.8.8.8", "x-forwarded-for: 127.0.0.1", "Forwarded: for=8.8.8.8", "X-Real-IP: 8.8.8.8", "X-Forwarded-Host: box", "X-Forwarded-Proto: https", "Via: 1.1 nginx" }) |h| {
        for ([_]Peer{ .loopback, .tailscale }) |p| for ([_][]const u8{ "GET /zinc/admin", "POST /v1/chat/completions" }) |r| {
            const req = try std.mem.concat(std.testing.allocator, u8, &.{ r, " HTTP/1.1\r\nHost: 127.0.0.1:8080\r\n", h, "\r\n\r\n" });
            defer std.testing.allocator.free(req);
            try std.testing.expectEqual(Verdict.unauthorized, check("k", p, req));
            try std.testing.expectEqual(Verdict.forbidden, check(null, p, req));
            const keyed = try std.mem.concat(std.testing.allocator, u8, &.{ req[0 .. req.len - 2], "Authorization: Bearer k\r\n\r\n" });
            defer std.testing.allocator.free(keyed);
            try std.testing.expectEqual(Verdict.ok, check("k", p, keyed));
            try std.testing.expectEqual(Peer.other, caller("k", p, req).peer);
        };
    }
}

test "toolsVerdict: a keyless Tailscale peer may chat plain but not run Zinc tools or harness mode" {
    ownForTest();
    defer ownReset();
    const plain = "POST /v1/chat/completions HTTP/1.1\r\n\r\n{}";
    const zinc = "POST /v1/chat/completions HTTP/1.1\r\n\r\n{\"zinc_tools\":true}";
    const harness = "POST /v1/chat/completions HTTP/1.1\r\nX-Zinc-Mode: harness\r\n\r\n{}";
    for ([_][]const u8{ plain, zinc, harness }) |r| {
        try std.testing.expectEqual(Verdict.ok, toolsVerdict("k", .loopback, r));
        try std.testing.expectEqual(Verdict.ok, toolsVerdict(null, .loopback, r));
        try std.testing.expectEqual(Verdict.ok, toolsVerdict(null, .other, r));
    }
    // http.zig only consults toolsVerdict for harness/all turns; its contract
    // here: a Tailscale peer is allowed only when keyed.
    try std.testing.expectEqual(Verdict.no_key, toolsVerdict(null, .tailscale, plain));
    try std.testing.expectEqual(Verdict.unauthorized, toolsVerdict("k", .tailscale, plain));
    const keyed = "POST /v1/chat/completions HTTP/1.1\r\nAuthorization: Bearer k\r\n\r\n{}";
    try std.testing.expectEqual(Verdict.ok, toolsVerdict("k", .tailscale, keyed));
    // a forwarded Tailscale request counts as .other: ordinary check() applies the key
    const fwd = "POST /v1/chat/completions HTTP/1.1\r\nX-Forwarded-For: 1.2.3.4\r\n\r\n{}";
    try std.testing.expectEqual(Verdict.ok, toolsVerdict(null, .tailscale, fwd));
}

test "tenantOf: the owner is 0, each guest its own number" {
    const t = std.testing;
    try t.expectEqual(0, tenantOf(.{}, 5));
    try t.expectEqual(0, tenantOf(.{ .peer = .other, .keyed = true }, 0));
    const a = tenantOf(.{ .peer = .neighbour }, 1001);
    try t.expect(a != 0 and a != tenantOf(.{ .peer = .neighbour }, 1002));
    try t.expect(tenantOf(.{ .peer = .tailscale, .addr = @splat(1) }, 0) != tenantOf(.{ .peer = .tailscale, .addr = @splat(2) }, 0));
}

test "another user of this computer is no owner by the way of its own Tailscale address" {
    const t = std.testing;
    try t.expectEqual(Peer.owner, hereOverTailscale(.me, true));
    try t.expectEqual(Peer.tailscale, hereOverTailscale(.me, false));
    for ([_]bool{ true, false }) |on| {
        try t.expectEqual(Peer.neighbour, hereOverTailscale(.stranger, on));
        try t.expectEqual(Peer.tailscale, hereOverTailscale(.unknown, on));
    }
    for ([_]Peer{ .neighbour, .tailscale }) |p| try t.expect(check("k", p, "GET /zinc/conversations HTTP/1.1\r\nHost: localhost\r\n\r\n") != .ok);
    // both ends of a real connection from this computer have one address
    if (comptime builtin.os.tag != .linux) return;
    const l = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
    defer _ = libc.close(l);
    var sa: libc.sockaddr.in = .{ .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    var len: libc.socklen_t = @sizeOf(libc.sockaddr.in);
    try t.expect(libc.bind(l, @ptrCast(&sa), len) == 0 and libc.listen(l, 1) == 0 and libc.getsockname(l, @ptrCast(&sa), &len) == 0);
    const c = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
    defer _ = libc.close(c);
    try t.expect(!fromHere(c));
    try t.expect(libc.connect(c, @ptrCast(&sa), len) == 0);
    const s = libc.accept(l, null, null);
    defer _ = libc.close(s);
    try t.expect(fromHere(s));
    const who = peer_uid.of(s);
    if (who == .unknown) return error.SkipZigTest; // this kernel does not say (peer_uid.zig's test skips too)
    try t.expectEqual(peer_uid.Owner.me, who);
}

test "loopback whose program nobody can name is a neighbour on a real TCP socket, the owner where he is known" {
    const demote = access.demoteLoopback;
    // not Linux / WSL / no sock_diag: `unknown` on a TCP peer is not the owner
    try std.testing.expectEqual(Peer.neighbour, demote(.loopback, .unknown, true));
    try std.testing.expectEqual(Peer.neighbour, demote(.loopback, .stranger, true));
    try std.testing.expectEqual(Peer.loopback, demote(.loopback, .me, true));
    // AF_UNIX and in-process peers keep the old trust: no network peer stands there
    try std.testing.expectEqual(Peer.loopback, demote(.loopback, .unknown, false));
    try std.testing.expectEqual(Peer.loopback, demote(.loopback, .me, false));
    for ([_]Peer{ .tailscale, .owner, .other }) |p|
        try std.testing.expectEqual(p, demote(p, .unknown, true));
    // and a neighbour so judged may chat but needs the key for settings and tools
    const as_nn = demote(.loopback, .unknown, true);
    const req = "GET /zinc/settings HTTP/1.1\r\nHost: localhost\r\n\r\n";
    try std.testing.expectEqual(Verdict.no_key, check(null, as_nn, req));
    try std.testing.expectEqual(Verdict.unauthorized, check("k", as_nn, req));
    try std.testing.expectEqual(Verdict.ok, check(null, .loopback, req));
}
