//! Whether a Tailscale peer is one of this user's own devices (docs/29, "Access"). Only
//! tailscaled's LocalAPI says so, over its socket; no header is ever asked. Its node must
//! belong to the user this computer belongs to: not another user's, not one shared in from
//! another tailnet, not a tagged one. Anything unclear, late or failed is a no.
const std = @import("std");
const builtin = @import("builtin");
const libc = @import("../operating_systems/pc.zig").c;
const Value = std.json.Value;

/// Where tailscaled listens (Linux; tailscaled on macOS). Tests: a fake one.
pub var sockets: []const []const u8 = &.{ "/var/run/tailscale/tailscaled.sock", "/var/run/tailscaled.socket" };
/// The whole question may take this long.
pub var limit_ms: i64 = 1000;
/// How long an answer holds for an address.
pub const keep_ms: i64 = 30_000;

/// Whether the peer of `fd` is this user's own device.
pub fn owns(fd: libc.fd_t) bool {
    var ss: libc.sockaddr.storage = undefined;
    var len: libc.socklen_t = @sizeOf(libc.sockaddr.storage);
    if (libc.getpeername(fd, @ptrCast(&ss), &len) != 0) return false;
    const fam = @as(*const libc.sockaddr, @ptrCast(&ss)).family;
    var key: [16]u8 = @splat(0);
    var buf: [64]u8 = undefined;
    const at = if (fam == libc.AF.INET) v4: {
        const sa: *const libc.sockaddr.in = @ptrCast(&ss);
        const a: [4]u8 = @bitCast(sa.addr);
        key[10..12].* = .{ 0xff, 0xff };
        key[12..16].* = a;
        break :v4 text4(&buf, a, std.mem.bigToNative(u16, sa.port));
    } else if (fam == libc.AF.INET6) v6: {
        const sa: *const libc.sockaddr.in6 = @ptrCast(&ss);
        key = sa.addr;
        const port = std.mem.bigToNative(u16, sa.port);
        if (std.mem.eql(u8, key[0..12], &[12]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff })) break :v6 text4(&buf, key[12..16].*, port);
        break :v6 text6(&buf, key, port);
    } else return false;
    return ownsAddr(key, at orelse return false, nowMs());
}

fn text4(buf: []u8, a: [4]u8, port: u16) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}:{d}", .{ a[0], a[1], a[2], a[3], port }) catch null;
}

fn text6(buf: []u8, a: [16]u8, port: u16) ?[]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.writeByte('[') catch return null;
    for (0..8) |i| w.print("{s}{x}", .{ if (i > 0) ":" else "", std.mem.readInt(u16, a[2 * i ..][0..2], .big) }) catch return null;
    w.print("]:{d}", .{port}) catch return null;
    return w.buffered();
}

const Entry = struct { addr: [16]u8 = @splat(0), until: i64 = 0, own: bool = false };
var cache: [32]Entry = @splat(.{});
var next: usize = 0;
var lock: std.atomic.Mutex = .unlocked;

fn take() void {
    while (!lock.tryLock()) std.atomic.spinLoopHint();
}

pub fn forget() void {
    take();
    defer lock.unlock();
    cache = @splat(.{});
}

/// `at`: the peer as "address:port"; `addr`: what the answer is kept under.
pub fn ownsAddr(addr: [16]u8, at: []const u8, now: i64) bool {
    {
        take();
        defer lock.unlock();
        for (cache) |e| if (e.until > now and std.mem.eql(u8, &e.addr, &addr)) return e.own;
    }
    const own = ask(at) orelse return false; // a failure is not kept: the next one asks again
    take();
    defer lock.unlock();
    cache[next % cache.len] = .{ .addr = addr, .until = now + keep_ms, .own = own };
    next +%= 1;
    return own;
}

/// null: tailscaled did not answer (in time).
fn ask(at: []const u8) ?bool {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const deadline = nowMs() + limit_ms;
    const self_body = get(a, "/localapi/v0/status?peers=false", deadline) orelse return null;
    const path = std.fmt.allocPrint(a, "/localapi/v0/whois?addr={s}", .{at}) catch return null;
    const who_body = get(a, path, deadline) orelse return null;
    return judge(a, self_body, who_body);
}

/// The two answers: this computer's own node, and the peer's.
pub fn judge(a: std.mem.Allocator, status: []const u8, whois: []const u8) bool {
    const me = object(a, status, "Self") orelse return false;
    const node = object(a, whois, "Node") orelse return false;
    const mine = userOf(me, "UserID") orelse return false;
    const theirs = userOf(node, "User") orelse return false;
    if (tagged(me) or tagged(node)) return false;
    // shared in from another tailnet
    if (node.get("Sharer")) |s| if (!(s == .integer and s.integer == 0)) return false;
    if (node.get("ShareeNode")) |s| if (!(s == .bool and !s.bool)) return false;
    return mine == theirs;
}

fn object(a: std.mem.Allocator, body: []const u8, key: []const u8) ?std.json.ObjectMap {
    const v = std.json.parseFromSliceLeaky(Value, a, body, .{}) catch return null;
    if (v != .object) return null;
    const o = v.object.get(key) orelse return null;
    return if (o == .object) o.object else null;
}

fn userOf(o: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = o.get(key) orelse return null;
    return if (v == .integer and v.integer > 0) v.integer else null;
}

fn tagged(o: std.json.ObjectMap) bool {
    const t = o.get("Tags") orelse return false;
    return switch (t) {
        .null => false,
        .array => |l| l.items.len > 0,
        else => true,
    };
}

/// GET `path` over the socket; the body of a 200, or null. Ends at `deadline`.
pub fn get(a: std.mem.Allocator, path: []const u8, deadline: i64) ?[]const u8 {
    if (comptime builtin.os.tag == .windows) return null; // a named pipe there: not asked
    const c = std.c;
    for (sockets) |sock| {
        var sa: c.sockaddr.un = .{ .path = @splat(0) };
        if (sock.len >= sa.path.len) continue;
        @memcpy(sa.path[0..sock.len], sock);
        const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
        if (fd < 0) return null;
        defer _ = c.close(fd);
        // (a full backlog holds up connect and write too)
        const left = @max(1, deadline - nowMs());
        const tv: c.timeval = .{ .sec = @intCast(@divFloor(left, 1000)), .usec = @intCast(@mod(left, 1000) * 1000) };
        _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.SNDTIMEO, std.mem.asBytes(&tv), @sizeOf(c.timeval));
        if (c.connect(fd, @ptrCast(&sa), @sizeOf(c.sockaddr.un)) != 0) continue;
        const req = std.fmt.allocPrint(a, "GET {s} HTTP/1.0\r\nHost: local-tailscaled.sock\r\n\r\n", .{path}) catch return null;
        if (c.write(fd, req.ptr, req.len) != req.len) return null;
        var got: std.ArrayList(u8) = .empty;
        var chunk: [4096]u8 = undefined;
        while (true) {
            const wait = deadline - nowMs();
            if (wait <= 0) return null;
            var pf = [1]c.pollfd{.{ .fd = fd, .events = c.POLL.IN, .revents = 0 }};
            if (c.poll(&pf, 1, @intCast(wait)) <= 0) return null;
            const n = c.read(fd, &chunk, chunk.len);
            if (n < 0) return null;
            if (n == 0) break;
            if (got.items.len + @as(usize, @intCast(n)) > 1 << 20) return null;
            got.appendSlice(a, chunk[0..@intCast(n)]) catch return null;
        }
        const all = got.items;
        if (!std.mem.startsWith(u8, all, "HTTP/1.0 200") and !std.mem.startsWith(u8, all, "HTTP/1.1 200")) return null;
        const at = std.mem.indexOf(u8, all, "\r\n\r\n") orelse return null;
        return all[at + 4 ..];
    }
    return null;
}

pub fn nowMs() i64 {
    var ts: libc.timespec = undefined;
    _ = libc.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divFloor(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

test {
    _ = @import("tailnet_test.zig");
}
