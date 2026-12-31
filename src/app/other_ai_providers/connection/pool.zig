//! Connections that stay open between two requests: a new one costs several round trips, and on a
//! bad line it is one more thing that can break. One is given back when its answer came to a proper
//! end, and the next request to the same place takes it. (std's client has a pool, too, but does not
//! know how old a connection is, nor whether anybody is still at its other end.)
const std = @import("std");
const builtin = @import("builtin");
const pc = @import("../../../operating_systems/pc.zig");
const libc = pc.c;
const Client = std.http.Client;
const Connection = Client.Connection;

/// Anthropic, OpenAI and OpenRouter close one after 400 s without a request, Google after 240; the
/// first three after 15 s when it never had one (measured in December 2026). Tests shorten them.
pub var used_ms: i64 = 200_000;
pub var new_ms: i64 = 12_000;

/// Where a request goes: scheme, name and port.
pub const Place = struct {
    host: std.Io.net.HostName,
    port: u16,
    protocol: Client.Protocol,
    key: u64,

    /// `buf` holds the name.
    pub fn of(uri: std.Uri, buf: *[std.Io.net.HostName.max_len]u8) !Place {
        const protocol = Client.Protocol.fromUri(uri) orelse return error.BadAddress;
        const host = std.Io.net.HostName.fromUri(uri, buf) catch return error.BadAddress;
        const port = uri.port orelse @as(u16, if (protocol == .tls) 443 else 80);
        var h: std.hash.Wyhash = .init(port);
        for (host.bytes) |c| h.update(&.{std.ascii.toLower(c)});
        h.update(@tagName(protocol));
        return .{ .host = host, .port = port, .protocol = protocol, .key = h.final() };
    }
};

pub const Pool = struct {
    mu: std.Io.Mutex = .init,
    kept: [most]?Kept = @splat(null),
    slow: [4]u64 = @splat(0), // places whose answers do not end with their last word: nothing to wait for
    made: std.atomic.Value(usize) = .init(0), // how many were opened

    const most = 16; // (a chat and its subagents)
    const Kept = struct { c: *Connection, key: u64, at: i64, slept: i64, used: bool };

    /// One that stands ready; null: none does. Who takes it owns it.
    pub fn take(p: *Pool, client: *Client, key: u64) ?*Connection {
        p.mu.lockUncancelable(client.io);
        defer p.mu.unlock(client.io);
        p.sweep(client);
        var best: ?usize = null;
        for (p.kept, 0..) |x, i| if (x != null and x.?.key == key and (best == null or x.?.at > p.kept[best.?].?.at)) {
            best = i;
        };
        const i = best orelse return null;
        defer p.kept[i] = null;
        const c = p.kept[i].?.c;
        impatient(c);
        return c;
    }

    /// `used`: an answer came over it.
    pub fn give(p: *Pool, client: *Client, key: u64, c: *Connection, used: bool) void {
        if (c.reader().bufferedLen() > 0) return drop(client, c); // more than the answer: whose is it?
        p.mu.lockUncancelable(client.io);
        defer p.mu.unlock(client.io);
        p.sweep(client);
        var at: usize = 0; // a free place, else the oldest one's
        for (p.kept, 0..) |x, i| if (x == null) {
            at = i;
            break;
        } else if (x.?.at < p.kept[at].?.at) {
            at = i;
        };
        if (p.kept[at]) |x| drop(client, x.c);
        p.kept[at] = .{ .c = c, .key = key, .at = now(client.io), .slept = slept(client.io), .used = used };
    }

    pub fn has(p: *Pool, client: *Client, key: u64) bool {
        p.mu.lockUncancelable(client.io);
        defer p.mu.unlock(client.io);
        p.sweep(client);
        return for (p.kept) |x| {
            if (x != null and x.?.key == key) break true;
        } else false;
    }

    /// Those that are too old, outlived a sleep of this computer or have nobody at the other end.
    fn sweep(p: *Pool, client: *Client) void {
        for (&p.kept) |*x| if (x.*) |k| {
            const age = now(client.io) - k.at;
            if (age < (if (k.used) used_ms else new_ms) and slept(client.io) - k.slept < 3000 and there(k.c)) continue;
            drop(client, k.c);
            x.* = null;
        };
    }

    /// The others there are as old as the one that was dead.
    pub fn forget(p: *Pool, client: *Client, key: ?u64) void {
        p.mu.lockUncancelable(client.io);
        defer p.mu.unlock(client.io);
        for (&p.kept) |*x| if (x.*) |k| if (key == null or k.key == key.?) {
            drop(client, k.c);
            x.* = null;
        };
    }

    pub fn isSlow(p: *Pool, io: std.Io, key: u64) bool {
        p.mu.lockUncancelable(io);
        defer p.mu.unlock(io);
        return std.mem.indexOfScalar(u64, &p.slow, key) != null;
    }

    pub fn setSlow(p: *Pool, io: std.Io, key: u64) void {
        p.mu.lockUncancelable(io);
        defer p.mu.unlock(io);
        std.mem.copyBackwards(u64, p.slow[1..], p.slow[0 .. p.slow.len - 1]);
        p.slow[0] = key;
    }
};

pub fn drop(client: *Client, c: *Connection) void {
    c.closing = true;
    client.connection_pool.release(c, client.io);
}

fn now(io: std.Io) i64 {
    return @import("wire.zig").ms(io);
}

fn slept(io: std.Io) i64 {
    return @import("wire.zig").slept(io);
}

/// Whether the other side is still there, as far as it said. (One that went without a word shows
/// when it is written to: wire.zig opens another one then.)
fn there(c: *Connection) bool {
    const tls = c.protocol == .tls;
    const had = c.stream_reader.interface.buffered(); // read along with the last answer
    if (had.len > 0 and (!tls or ends(had))) return false;
    if (comptime pc.windows) return true;
    const fd = pc.fdOf(c.stream_reader.stream.socket.handle);
    const gone: i16 = if (builtin.os.tag == .linux) 0x2000 else 0; // POLLRDHUP
    var p = [1]libc.pollfd{.{ .fd = fd, .events = libc.POLL.IN | gone, .revents = 0 }};
    const n = libc.poll(&p, 1, 0);
    if (n == 0) return true;
    if (n < 0 or p[0].revents & (libc.POLL.ERR | libc.POLL.HUP | libc.POLL.NVAL | gone) != 0) return false;
    var b: [8192]u8 = undefined;
    const got = libc.recv(fd, &b, b.len, libc.MSG.PEEK | libc.MSG.DONTWAIT);
    return got > 0 and tls and !ends(b[0..@intCast(got)]);
}

/// Whether TLS records say goodbye. Others may wait there: a server sends tickets when it likes.
fn ends(s: []const u8) bool {
    var i: usize = 0;
    while (i + 5 <= s.len) {
        const len = std.mem.readInt(u16, s[i + 3 ..][0..2], .big);
        if (s[i] == 21 or (s[i] == 23 and len == 2 + 1 + 16)) return true; // an alert, open or as TLS 1.3 wraps it
        i += 5 + @as(usize, len);
    }
    return false;
}

/// What nobody confirms for five seconds has nobody at the other end: the way there can be gone
/// without a word, after a change of the network.
fn impatient(c: *Connection) void {
    const fd = pc.fdOf(c.stream_reader.stream.socket.handle);
    const s: c_int = 5;
    switch (builtin.os.tag) {
        .linux => _ = libc.setsockopt(fd, libc.IPPROTO.TCP, std.os.linux.TCP.USER_TIMEOUT, &(s * 1000), @sizeOf(c_int)),
        .macos => _ = libc.setsockopt(fd, libc.IPPROTO.TCP, 0x80, &s, @sizeOf(c_int)), // TCP_RXT_CONNDROPTIME
        else => {},
    }
}

test "pool: a goodbye among tickets is seen" {
    const ticket = [_]u8{ 23, 3, 3, 0, 40 } ++ @as([40]u8, @splat(7));
    const bye = [_]u8{ 23, 3, 3, 0, 19 } ++ @as([19]u8, @splat(7));
    try std.testing.expect(!ends(&ticket) and !ends("") and !ends(&.{ 23, 3 }));
    try std.testing.expect(ends(&(ticket ++ ticket ++ bye)) and ends(&.{ 21, 3, 3, 0, 2, 1, 0 }));
    var a: [std.Io.net.HostName.max_len]u8 = undefined;
    var b: [std.Io.net.HostName.max_len]u8 = undefined;
    const P = Place;
    const x = try P.of(try std.Uri.parse("https://Api.example.com/v1/messages"), &a);
    try std.testing.expect(x.port == 443 and x.key == (try P.of(try std.Uri.parse("https://api.example.com:443/v2?x"), &b)).key);
    for ([_][]const u8{ "http://api.example.com:443/", "https://api.example.com:8443/", "https://api.example.org/" }) |u|
        try std.testing.expect(x.key != (try P.of(try std.Uri.parse(u), &b)).key);
}
