//! Who may use the server (docs/29). Loopback peers need no key, and neither do the owner's
//! own Tailscale devices (tailnet.zig). Other Tailscale peers and other
//! users of this computer need none to chat (/v1 chat routes, /v1/models, /health, the UI's
//! files) and the key for the rest. Any other peer, and any request a proxy forwarded, needs
//! the key. Host, Origin and Sec-Fetch-Site are checked for keyless peers (a guard against
//! DNS rebinding and pages of other sites); MCP edits and restarts need the key from every peer.
const std = @import("std");
const builtin = @import("builtin");
const libc = @import("../../operating_systems/pc.zig").c;
const peer_uid = @import("peer_uid.zig");

/// neighbour: loopback, but another user's program (peer_uid.zig; http.zig asks once a connection).
/// owner: a Tailscale device of the user this computer belongs to (tailnet.zig).
pub const Peer = enum { loopback, neighbour, tailscale, owner, other };
/// no_key: a route that needs the key while none is set.
pub const Verdict = enum { ok, forbidden, unauthorized, no_key };

pub fn classify4(a: [4]u8) Peer {
    if (a[0] == 127) return .loopback;
    if (a[0] == 100 and a[1] & 0xc0 == 64) return .tailscale; // 100.64.0.0/10
    return .other;
}

pub fn classify6(a: [16]u8) Peer {
    const lo: [16]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    if (std.mem.eql(u8, &a, &lo)) return .loopback;
    if (std.mem.eql(u8, a[0..12], &[12]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff })) return classify4(a[12..16].*);
    if (std.mem.eql(u8, a[0..6], &[6]u8{ 0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0 })) return .tailscale; // fd7a:115c:a1e0::/48
    return .other;
}

/// The peer of a connected socket; AF_UNIX (tests, local tools) counts as loopback.
pub fn ofFd(fd: libc.fd_t) Peer {
    var ss: libc.sockaddr.storage = undefined;
    var len: libc.socklen_t = @sizeOf(libc.sockaddr.storage);
    if (libc.getpeername(fd, @ptrCast(&ss), &len) != 0) return .other;
    const fam = @as(*const libc.sockaddr, @ptrCast(&ss)).family;
    if (fam == libc.AF.UNIX) return .loopback;
    const p: Peer = if (fam == libc.AF.INET) classify4(@bitCast(@as(*const libc.sockaddr.in, @ptrCast(&ss)).addr)) else if (fam == libc.AF.INET6) classify6(@as(*const libc.sockaddr.in6, @ptrCast(&ss)).addr) else .other;
    return if (p == .tailscale) viaTailscale(p, localIsTailscale(fd)) else p;
}

/// Canonical 16-byte peer address of a connected socket (IPv4-mapped for AF_INET, zeroed for AF_UNIX/error).
pub fn addrOfFd(fd: libc.fd_t) [16]u8 {
    return addrOf(fd, false);
}

/// Whether both ends of a connected socket have one address: the client runs on this computer.
pub fn fromHere(fd: libc.fd_t) bool {
    const peer = addrOf(fd, false);
    return !std.mem.eql(u8, &peer, &@as([16]u8, @splat(0))) and std.mem.eql(u8, &peer, &addrOf(fd, true));
}

/// A program on this computer that came by its Tailscale address: the same person as over
/// loopback, but only when the system says so (`unknown` chats, like a device that is not theirs).
pub fn hereOverTailscale(program: peer_uid.Owner, owner_on: bool) Peer {
    return switch (program) {
        .me => if (owner_on) .owner else .tailscale,
        .stranger => .neighbour,
        .unknown => .tailscale,
    };
}

fn addrOf(fd: libc.fd_t, own_end: bool) [16]u8 {
    var out: [16]u8 = @splat(0);
    var ss: libc.sockaddr.storage = undefined;
    var len: libc.socklen_t = @sizeOf(libc.sockaddr.storage);
    if ((if (own_end) libc.getsockname(fd, @ptrCast(&ss), &len) else libc.getpeername(fd, @ptrCast(&ss), &len)) != 0) return out;
    const fam = @as(*const libc.sockaddr, @ptrCast(&ss)).family;
    if (fam == libc.AF.INET) {
        const a: [4]u8 = @bitCast(@as(*const libc.sockaddr.in, @ptrCast(&ss)).addr);
        out[10] = 0xff;
        out[11] = 0xff;
        @memcpy(out[12..16], &a);
    } else if (fam == libc.AF.INET6) {
        out = @as(*const libc.sockaddr.in6, @ptrCast(&ss)).addr;
    }
    return out;
}

/// A 100.64/10 source is a Tailscale peer only when it reached this machine's Tailscale
/// address: the range is also carrier-grade NAT and some cloud networks.
pub fn viaTailscale(p: Peer, local_ts: bool) Peer {
    return if (p == .tailscale and !local_ts) .other else p;
}

fn localIsTailscale(fd: libc.fd_t) bool {
    var ss: libc.sockaddr.storage = undefined;
    var len: libc.socklen_t = @sizeOf(libc.sockaddr.storage);
    if (libc.getsockname(fd, @ptrCast(&ss), &len) != 0) return false;
    const fam = @as(*const libc.sockaddr, @ptrCast(&ss)).family;
    if (fam == libc.AF.INET6) {
        const a = @as(*const libc.sockaddr.in6, @ptrCast(&ss)).addr;
        if (!std.mem.eql(u8, a[0..12], &[12]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff })) return classify6(a) == .tailscale;
        return std.meta.eql(tailscaleAddr(), a[12..16].*);
    }
    if (fam != libc.AF.INET) return false;
    const a: [4]u8 = @bitCast(@as(*const libc.sockaddr.in, @ptrCast(&ss)).addr);
    return std.meta.eql(tailscaleAddr(), a);
}

/// The access decision for one request from `peer` (only its request line and headers
/// are read: connection() decides before the body arrives).
pub fn check(key: ?[]const u8, peer_in: Peer, req: []const u8) Verdict {
    const peer = effective(peer_in, req);
    if (keyRoute(req) or (guest(peer) and !tailnetFree(req))) {
        if (peer != .other and !hostsOk(peer, req)) return .forbidden;
        const k = key orelse return .no_key;
        return if (hasKey(k, req)) .ok else .unauthorized;
    }
    if (peer != .other) return if (hostsOk(peer, req)) .ok else .forbidden;
    const k = key orelse return .forbidden; // no key set: only local and Tailscale peers
    return if (hasKey(k, req)) .ok else .unauthorized;
}

/// Keyless, these chat and no more.
fn guest(peer: Peer) bool {
    return peer == .tailscale or peer == .neighbour;
}

/// A guest who sent no key: it is told no more than it needs to chat.
pub fn keylessGuest(c: Caller) bool {
    return guest(c.peer) and !c.keyed;
}

/// Who sent a request, for routes that decide more (settings_api: bind changes, MCP view).
pub const Caller = struct { peer: Peer = .other, keyed: bool = false };

pub fn caller(key: ?[]const u8, peer: Peer, req: []const u8) Caller {
    return .{ .peer = effective(peer, req), .keyed = if (key) |k| hasKey(k, req) else false };
}

/// Per-peer ownership key for request-id cancellation so one peer can never cancel or
/// squat another peer's in-flight request. Loopback addresses normalize to one local owner.
pub const Owner = struct {
    peer: Peer = .loopback,
    addr: [16]u8 = @splat(0),
    keyed: bool = false,

    pub fn eql(a: Owner, b: Owner) bool {
        return a.peer == b.peer and a.keyed == b.keyed and std.mem.eql(u8, &a.addr, &b.addr);
    }
};

pub fn owner(key: ?[]const u8, peer_in: Peer, addr_in: [16]u8, req: []const u8) Owner {
    const c = caller(key, peer_in, req);
    if (c.peer == .loopback or c.peer == .owner) return .{ .peer = .loopback, .addr = @splat(0), .keyed = false };
    return .{ .peer = c.peer, .addr = addr_in, .keyed = c.keyed };
}

/// Whose cache a request uses (engine/tenant.zig). 0: the owner, this user's own programs and
/// every caller with the key. Else a number for this one guest; `uid` tells apart the other
/// users of this computer, who all come from the same address.
pub fn tenantOf(o: Owner, uid: u32) u64 {
    if (o.peer == .loopback or o.keyed) return 0;
    var h: std.hash.Wyhash = .init(@backingInt(o.peer));
    h.update(&o.addr);
    if (o.peer == .neighbour) h.update(std.mem.asBytes(&uid));
    return h.final() | 1;
}

/// A guest without the key chats only: Zinc's own tools (`"zinc_tools": true`,
/// X-Zinc-Tools) and harness mode (X-Zinc-Mode) on /v1 need the key from it.
pub fn toolsVerdict(key: ?[]const u8, peer: Peer, req: []const u8) Verdict {
    const c = caller(key, peer, req);
    if (!guest(c.peer) or c.keyed) return .ok;
    return if (key == null) .no_key else .unauthorized;
}

/// Headers a proxy adds: the socket is then the proxy's, not the client's, so the request
/// counts as a remote peer's (the key), whatever its address or Host.
const forwarded = [_][]const u8{ "X-Forwarded-For", "X-Forwarded-Host", "X-Forwarded-Proto", "Forwarded", "X-Real-IP", "Via" };

pub fn effective(peer: Peer, req: []const u8) Peer {
    if (peer == .other) return .other;
    var it = headers(req);
    while (it.next()) |h| {
        for (forwarded) |n| if (std.ascii.eqlIgnoreCase(h.name, n)) return .other;
        // what `tailscale serve` and Funnel add: they speak from loopback for someone else
        if (std.ascii.startsWithIgnoreCase(h.name, "Tailscale-")) return .other;
    }
    return peer;
}

/// PUT /zinc/mcp (it names commands zn runs) and POST /zinc/admin/restart: key always.
pub fn keyRoute(req: []const u8) bool {
    const r = route(req) orelse return false;
    return (std.mem.eql(u8, r.method, "PUT") and std.mem.eql(u8, r.path, "/zinc/mcp")) or
        (std.mem.eql(u8, r.method, "POST") and std.mem.eql(u8, r.path, "/zinc/admin/restart"));
}

/// First path segments the API owns: a GET of anything else is the UI's files.
pub const api_roots = std.StaticStringMap(void).initComptime(.{
    .{"health"}, .{"props"}, .{"slots"}, .{"tokenize"}, .{"v1"}, .{"tools"}, .{"cors-proxy"}, .{"zinc"},
});

/// What a guest may do without the key: chat. The /v1 chat
/// routes, /v1/models, /health, /props (so the web UI can chat; it shows only the model
/// folder's name to them) and GET/HEAD of the UI's files. Settings, admin, MCP, files,
/// conversations, the system prompt, setup and the rest need it.
pub fn tailnetFree(req: []const u8) bool {
    const r = route(req) orelse return false;
    const get = std.mem.eql(u8, r.method, "GET");
    if (std.mem.eql(u8, r.method, "POST")) {
        for ([_][]const u8{ "/v1/chat/completions", "/v1/messages", "/v1/responses" }) |p| if (std.mem.eql(u8, r.path, p)) return true;
        // keyless Tailscale peers may cancel their own in-flight chat requests;
        // request_cancel enforces per-peer Owner scoping so other peers' ids 404
        const cancel_pre = "/v1/requests/";
        const cancel_suf = "/cancel";
        if (std.mem.startsWith(u8, r.path, cancel_pre) and std.mem.endsWith(u8, r.path, cancel_suf) and r.path.len > cancel_pre.len + cancel_suf.len) {
            const id = r.path[cancel_pre.len .. r.path.len - cancel_suf.len];
            if (std.mem.indexOfScalar(u8, id, '/') == null) return true;
        }
        return false;
    }
    // /props: the web UI needs it to chat (a tailnet browser chats without the key too)
    if (get and (std.mem.eql(u8, r.path, "/health") or std.mem.eql(u8, r.path, "/props") or std.mem.eql(u8, r.path, "/v1/models") or std.mem.startsWith(u8, r.path, "/v1/models/"))) return true;
    return uiFile(r);
}

/// GET or HEAD of one of the UI's files.
fn uiFile(r: Route) bool {
    if (!std.mem.eql(u8, r.method, "GET") and !std.mem.eql(u8, r.method, "HEAD")) return false;
    if (!std.mem.startsWith(u8, r.path, "/")) return false;
    return !api_roots.has(std.mem.sliceTo(std.mem.trimStart(u8, r.path, "/"), '/'));
}

const Route = struct { method: []const u8, path: []const u8 };

fn route(req: []const u8) ?Route {
    const line = req[0 .. std.mem.indexOf(u8, req, "\r\n") orelse req.len];
    var it = std.mem.splitScalar(u8, line, ' ');
    const method = it.next() orelse return null;
    const target = it.next() orelse return null;
    return .{ .method = method, .path = target[0 .. std.mem.indexOfScalar(u8, target, '?') orelse target.len] };
}

/// `localhost`, `127.0.0.1`, `[::1]`, this machine's Tailscale address, and for Tailscale
/// peers its MagicDNS name (full, or the first label). An optional `:port` (1-65535).
pub fn hostOk(peer: Peer, val: []const u8) bool {
    var host = val;
    if (std.mem.lastIndexOfScalar(u8, val, ':')) |c| if (!std.mem.endsWith(u8, val, "]")) {
        host = val[0..c];
        const p = val[c + 1 ..];
        if (p.len == 0 or p.len > 5) return false;
        for (p) |ch| if (!std.ascii.isDigit(ch)) return false;
        const n = std.fmt.parseInt(u32, p, 10) catch return false;
        if (n < 1 or n > 65535) return false;
    };
    if (std.ascii.eqlIgnoreCase(host, "localhost") or std.mem.eql(u8, host, "127.0.0.1") or std.mem.eql(u8, host, "[::1]")) return true;
    if (parse4(host)) |a| return if (ownAddr()) |o| std.meta.eql(a, o) else false;
    return (peer == .tailscale or peer == .owner) and ownName(host);
}

/// This machine's MagicDNS name, no trailing dot ("box.tail1234.ts.net"): set once at start
/// by learnName, before any connection; "" when tailscaled could not say.
pub var own_name: []const u8 = "";
/// Tests: this machine's Tailscale address (null: from its interfaces, tailscaleAddr).
pub var test_addr: ?[4]u8 = null;

fn ownAddr() ?[4]u8 {
    return test_addr orelse tailscaleAddr();
}

fn ownName(host: []const u8) bool {
    if (own_name.len == 0) return false;
    const h = if (std.mem.endsWith(u8, host, ".")) host[0 .. host.len - 1] else host;
    return std.ascii.eqlIgnoreCase(h, own_name) or std.ascii.eqlIgnoreCase(h, std.mem.sliceTo(own_name, '.'));
}

var own_name_buf: [253]u8 = undefined;

/// Ask tailscaled (its LocalAPI socket) for this machine's MagicDNS name, once at start.
/// On any failure own_name stays "": then only the 100.x address passes the Host check.
pub fn learnName() void {
    if (comptime builtin.os.tag != .windows) {
        const tailnet = @import("../tailnet.zig");
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const body = tailnet.get(arena.allocator(), "/localapi/v0/status?peers=false", tailnet.nowMs() + 2000) orelse return;
        own_name = selfName(body, &own_name_buf) orelse return;
    }
}

/// `Self.DNSName` of a LocalAPI /status body, without the trailing dot, copied to `out`.
fn selfName(body: []const u8, out: []u8) ?[]const u8 {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), body, .{}) catch return null;
    if (v != .object) return null;
    const s = v.object.get("Self") orelse return null;
    if (s != .object) return null;
    const d = s.object.get("DNSName") orelse return null;
    if (d != .string) return null;
    const name = std.mem.trimEnd(u8, d.string, ".");
    if (name.len == 0 or name.len > out.len) return null;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '.') return null;
    @memcpy(out[0..name.len], name);
    return out[0..name.len];
}

/// localhost, 127.0.0.1 or [::1], any port.
fn loopName(v: []const u8) bool {
    const h = if (std.mem.lastIndexOfScalar(u8, v, ':')) |c| (if (std.mem.endsWith(u8, v, "]")) v else v[0..c]) else v;
    return std.ascii.eqlIgnoreCase(h, "localhost") or std.mem.eql(u8, h, "127.0.0.1") or std.mem.eql(u8, h, "[::1]");
}

/// The port of a host[:port] ("" when none; the bracket of an IPv6 literal is not a port).
fn portOf(v: []const u8) []const u8 {
    const c = std.mem.lastIndexOfScalar(u8, v, ':') orelse return "";
    return if (std.mem.endsWith(u8, v, "]")) "" else v[c + 1 ..];
}

fn hostsOk(peer: Peer, req: []const u8) bool {
    var hosts: usize = 0;
    var origins: usize = 0;
    var host: []const u8 = "";
    var origin: ?[]const u8 = null;
    var elsewhere = false;
    var it = headers(req);
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "Host")) {
            hosts += 1;
            host = h.val;
            if (!hostOk(peer, h.val)) return false;
        } else if (std.ascii.eqlIgnoreCase(h.name, "Origin")) {
            origins += 1;
            const rest = if (std.mem.startsWith(u8, h.val, "http://")) h.val[7..] else if (std.mem.startsWith(u8, h.val, "https://")) h.val[8..] else return false;
            origin = rest;
        } else if (std.ascii.eqlIgnoreCase(h.name, "Sec-Fetch-Site")) {
            elsewhere = elsewhere or !(std.mem.eql(u8, h.val, "same-origin") or std.mem.eql(u8, h.val, "none"));
        }
    }
    // an <img> or a link on another site's page sends no Origin, only Sec-Fetch-Site: that page
    // cannot read the answer, but it can cause the work and time it (?q= searches the chats).
    // A link to the UI itself still opens
    if (elsewhere and !uiFile(route(req) orelse return false)) return false;
    // a page of this origin (or loopback to loopback on the same port): any *.ts.net (anyone's Funnel
    // site) could otherwise POST here (simple requests need no preflight)
    if (origin) |o| if (!std.ascii.eqlIgnoreCase(o, host) and !(loopName(o) and loopName(host) and std.mem.eql(u8, portOf(o), portOf(host)))) return false;
    return hosts == 1 and origins <= 1;
}

/// The key in `Authorization: Bearer` or `x-api-key`, compared in constant time.
pub fn hasKey(key: []const u8, req: []const u8) bool {
    var ok = false;
    var it = headers(req);
    while (it.next()) |h| {
        var val = h.val;
        if (std.ascii.eqlIgnoreCase(h.name, "Authorization")) {
            if (val.len < 7 or !std.ascii.eqlIgnoreCase(val[0..7], "Bearer ")) continue;
            val = std.mem.trim(u8, val[7..], " \t");
        } else if (!std.ascii.eqlIgnoreCase(h.name, "x-api-key")) continue;
        var dv: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(val, &dv, .{});
        var dk: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(key, &dk, .{});
        var diff: u8 = 0;
        for (dv, dk) |a, b| diff |= a ^ b;
        ok = ok or diff == 0;
    }
    return ok;
}

pub fn parse4(s: []const u8) ?[4]u8 {
    var out: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, s, '.');
    var i: usize = 0;
    while (it.next()) |part| : (i += 1) {
        if (i == 4 or part.len == 0 or part.len > 3) return null;
        for (part) |ch| if (!std.ascii.isDigit(ch)) return null;
        out[i] = std.fmt.parseInt(u8, part, 10) catch return null;
    }
    return if (i == 4) out else null;
}

const Header = struct { name: []const u8, val: []const u8 };
const HeaderIt = struct {
    lines: std.mem.SplitIterator(u8, .sequence),
    fn next(it: *HeaderIt) ?Header {
        while (it.lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            return .{ .name = std.mem.trim(u8, line[0..colon], " \t"), .val = std.mem.trim(u8, line[colon + 1 ..], " \t") };
        }
        return null;
    }
};

fn headers(req: []const u8) HeaderIt {
    const end = std.mem.indexOf(u8, req, "\r\n\r\n") orelse req.len;
    var it: HeaderIt = .{ .lines = std.mem.splitSequence(u8, req[0..end], "\r\n") };
    _ = it.lines.next(); // request line
    return it;
}

extern "c" fn getifaddrs(out: *?*IfAddrs) c_int;
extern "c" fn freeifaddrs(p: *IfAddrs) void;
const IfAddrs = extern struct {
    next: ?*IfAddrs,
    name: [*:0]const u8,
    flags: c_uint,
    addr: ?*libc.sockaddr,
    netmask: ?*libc.sockaddr,
    ifu: ?*libc.sockaddr,
    data: ?*anyopaque,
};

/// This machine's Tailscale IPv4 address (tailscale0, else a 100.64/10 one on another
/// tailscale* or a macOS utun interface); null if none.
pub fn tailscaleAddr() ?[4]u8 {
    if (@import("builtin").os.tag == .windows) return null; // no getifaddrs: pass --host
    var list: ?*IfAddrs = null;
    if (getifaddrs(&list) != 0) return null;
    defer if (list) |l| freeifaddrs(l);
    var best: ?[4]u8 = null;
    var p = list;
    while (p) |e| : (p = e.next) {
        const sa = e.addr orelse continue;
        if (sa.family != libc.AF.INET) continue;
        const a: [4]u8 = @bitCast(@as(*const libc.sockaddr.in, @ptrCast(@alignCast(sa))).addr);
        switch (tunnel(std.mem.span(e.name), a)) {
            .exact => return a,
            .maybe => best = best orelse a,
            .no => {},
        }
    }
    return best;
}

/// 100.64/10 on eth0, wlan0 or ppp0 is carrier-grade NAT (or a cloud network): its other
/// hosts are not Tailscale peers. Only Tailscale's own interfaces count.
pub const Tunnel = enum { exact, maybe, no };

pub fn tunnel(name: []const u8, a: [4]u8) Tunnel {
    if (classify4(a) != .tailscale) return .no;
    if (std.mem.eql(u8, name, "tailscale0")) return .exact;
    return if (std.mem.startsWith(u8, name, "tailscale") or std.mem.startsWith(u8, name, "utun")) .maybe else .no;
}

/// This machine on the tailnet, for the tests below: 100.101.1.2, "box.tail1234.ts.net".
fn ownForTest() void {
    test_addr = .{ 100, 101, 1, 2 };
    own_name = "box.tail1234.ts.net";
}

fn ownReset() void {
    test_addr = null;
    own_name = "";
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

test {
    _ = @import("access_test.zig");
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
    try t.expect(fromHere(s) and peer_uid.of(s) == .me);
}
