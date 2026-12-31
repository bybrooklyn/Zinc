//! One request to a provider, and its answer in pieces as they come. std's client has no
//! deadline and cannot be broken off: here a timer races the connection, and a second thread
//! shuts the socket when the user stops it or nothing came for too long. Redirects are not
//! followed: a key would go along to the other address. Connections are kept for the next request
//! (pool.zig), and one can be opened ahead of it.
const std = @import("std");
const pc = @import("../../../operating_systems/pc.zig");
const libc = pc.c;
const http = std.http;
const pool_zig = @import("pool.zig");
const Pool = pool_zig.Pool;
const Place = pool_zig.Place;
const Connection = http.Client.Connection;
const max_name = std.Io.net.HostName.max_len;

pub const Stop = struct {
    ctx: *anyopaque,
    f: *const fn (*anyopaque) bool,

    pub fn now(s: Stop) bool {
        return s.f(s.ctx);
    }
};

/// Writes the body; called twice, for its length and for the body itself, and must write the
/// same both times. (Its length goes ahead: small servers of one's own know no chunks.)
pub const Fill = struct { ctx: *const anyopaque, f: *const fn (*const anyopaque, *std.Io.Writer) anyerror!void };

pub const Ask = struct {
    method: http.Method = .POST,
    url: []const u8,
    headers: []const http.Header = &.{},
    body: []const u8 = "",
    fill: ?Fill = null, // instead of `body`: a long one goes out as it is written
    kind: []const u8 = "application/json",
    connect_ms: i64 = 20_000,
    quiet_ms: i64 = 600_000, // without a byte: a model can think for minutes before the first
    beat_ms: i64 = 0, // once its answer has begun something comes this often, if only to say that it lives (0: nobody promises that)
    far: bool = false, // on another computer: no connection there outlives a sleep of this one
    stop: ?Stop = null,
    way: ?*Way = null, // error.Unreachable: what was in the way
    zip: bool = false, // the answer may come compressed: for a large file, not for a stream
};

/// Why there is no connection: nobody answers there; nobody listens; the name leads nowhere (also when
/// there is no network, on some systems); there is no network.
pub const Way = enum { silent, refused, name, network };

fn wayOf(e: anyerror) Way {
    return switch (e) {
        error.ConnectionRefused => .refused,
        error.UnknownHostName, error.NoAddressReturned => .name,
        error.NameServerFailure, error.DetectingNetworkConfigurationFailed, error.ResolvConfParseFailed, error.NetworkUnreachable, error.NetworkDown, error.AddressUnavailable => .network,
        else => .silent,
    };
}

/// `again`: whether it says that asking again can help.
pub const Head = struct { status: u16 = 0, retry_s: ?u64 = null, again: ?bool = null };
pub const Whole = struct { status: u16, body: []const u8, retry_s: ?u64 = null };
pub const Error = error{ Interrupted, Timeout, Unreachable, NotSafe, BrokenOff, BadAddress, OutOfMemory };

pub const Wire = struct {
    http: http.Client,
    pool: Pool = .{},
    ahead: @import("ahead.zig").Ahead = .{},

    pub fn init(gpa: std.mem.Allocator, io: std.Io) Wire {
        return .{ .http = .{ .allocator = gpa, .io = io } };
    }

    pub fn deinit(w: *Wire) void {
        w.ahead.end(w.http.io);
        w.pool.forget(&w.http, null);
        w.http.deinit();
    }

    /// `to.head(Head)` once, then `to.data(bytes)` until it says true (it has all it wants) or
    /// the answer ends.
    pub fn go(w: *Wire, a: std.mem.Allocator, q: Ask, to: anytype) !void {
        const uri = std.Uri.parse(q.url) catch return error.BadAddress;
        if (uri.host == null) return error.BadAddress;
        var name: [max_name]u8 = undefined;
        const place: Place = try .of(uri, &name);
        w.ahead.rest(w.http.io);
        var heard = false;
        if (w.pool.take(&w.http, place.key)) |c| {
            if (w.once(a, uri, &place, c, q, &heard, to)) |_| return else |e| if (e != error.BrokenOff or heard) return e;
            // the other side had let it go: no failure, and nothing of an answer is lost
            w.pool.forget(&w.http, place.key);
        }
        return w.once(a, uri, &place, try w.link(&place, q), q, &heard, to);
    }

    /// Over the connection `c`, which is this request's now. `heard`: an answer had begun.
    fn once(w: *Wire, a: std.mem.Allocator, uri: std.Uri, place: *const Place, c: *Connection, q: Ask, heard: *bool, to: anytype) !void {
        const io = w.http.io;
        const opencode = @import("../models/table.zig").opencode(q.url);
        var req = w.http.request(q.method, uri, .{
            .connection = c,
            .redirect_behavior = .unhandled,
            .headers = .{ .accept_encoding = if (q.zip) .{ .override = "gzip" } else .omit, .content_type = if (q.body.len > 0 or q.fill != null) .{ .override = q.kind } else .omit, .user_agent = .{ .override = if (opencode) "zinc/" ++ @import("build_info").version else "zinc" } },
            .extra_headers = q.headers,
        }) catch |e| {
            pool_zig.drop(&w.http, c);
            return if (e == error.OutOfMemory) error.OutOfMemory else error.Unreachable;
        };
        defer req.deinit(); // (closes it, but for one that is given back)
        var dog: Dog = .{ .io = io, .fd = pc.fdOf(c.stream_reader.stream.socket.handle), .quiet_ms = q.quiet_ms, .far = q.far, .stop = q.stop, .last = .init(ms(io)), .heard = heard };
        const res = blk: {
            const th = std.Thread.spawn(.{}, Dog.run, .{&dog}) catch return error.OutOfMemory;
            defer {
                dog.done.set(io);
                th.join();
            }
            break :blk w.talk(a, &req, q, &dog, place.key, to);
        };
        const why = dog.why.load(.acquire);
        res catch |e| return switch (why) {
            .stopped => error.Interrupted,
            .quiet => error.Timeout,
            .dead => error.BrokenOff, // (it can be asked again)
            .none => e,
        };
        if (why != .none or c.closing or req.reader.state != .ready) return;
        req.connection = null;
        w.pool.give(&w.http, place.key, c, true);
    }

    fn talk(w: *Wire, a: std.mem.Allocator, req: *http.Client.Request, q: Ask, dog: *Dog, key: u64, to: anytype) !void {
        if (q.method.requestHasBody()) {
            var b: [16384]u8 = undefined;
            req.transfer_encoding = .{ .content_length = q.body.len };
            if (q.fill) |x| {
                var n: std.Io.Writer.Discarding = .init(&b);
                try x.f(x.ctx, &n.writer);
                req.transfer_encoding = .{ .content_length = n.fullCount() };
            }
            var out = req.sendBodyUnflushed(&b) catch return error.BrokenOff;
            if (q.fill) |x| x.f(x.ctx, &out.writer) catch |e| return if (e == error.OutOfMemory) e else error.BrokenOff else out.writer.writeAll(q.body) catch return error.BrokenOff;
            out.end() catch return error.BrokenOff;
            req.connection.?.flush() catch return error.BrokenOff;
        } else req.sendBodiless() catch return error.BrokenOff;
        var none: [1024]u8 = undefined;
        var resp = req.receiveHead(&none) catch return error.BrokenOff;
        dog.heard.* = true;
        dog.bump();
        dog.beat_ms.store(q.beat_ms, .release);
        var h: Head = .{ .status = @backingInt(resp.head.status) };
        var it = @import("../../../agent_tools/web/http_head.zig").of(resp.head.bytes);
        while (it.next()) |x| {
            const eql = std.ascii.eqlIgnoreCase;
            const seconds = @import("fault.zig").seconds;
            if (eql(x.name, "retry-after")) {
                h.retry_s = seconds(x.value) orelse h.retry_s;
            } else if (eql(x.name, "x-should-retry")) {
                h.again = eql(x.value, "true");
            } else if (eql(x.name, "x-ratelimit-reset") and h.retry_s == null) { // OpenRouter: when, in ms since 1970
                const at = std.fmt.parseInt(i64, x.value, 10) catch continue;
                const left = @divTrunc(at - std.Io.Clock.real.now(dog.io).toMilliseconds(), 1000);
                if (at > 1 << 40 and left >= 0) h.retry_s = @intCast(left + 1);
            }
        }
        try to.head(h);
        var tb: [16384]u8 = undefined;
        var z: http.Decompress = undefined;
        const r = if (q.zip) resp.readerDecompressing(&tb, &z, try a.alloc(u8, std.compress.flate.max_window_len)) else resp.reader(&tb);
        var piece: [16384]u8 = undefined;
        while (true) {
            var v = [1][]u8{&piece};
            const n = r.readVec(&v) catch |e| switch (e) {
                error.EndOfStream => return if (dog.why.load(.acquire) != .none) error.BrokenOff, // (it ended because we shut it)
                else => return error.BrokenOff,
            };
            dog.bump();
            if (try to.data(piece[0..n])) return w.tail(r, dog, key);
        }
    }

    /// The end of the transfer follows the last word at once, and only behind it the connection can
    /// be used again. Where it does not it is waited for once, and never again.
    fn tail(w: *Wire, r: *std.Io.Reader, dog: *Dog, key: u64) void {
        if (w.pool.isSlow(dog.io, key)) return;
        dog.bump();
        dog.beat_ms.store(tail_ms, .release);
        var piece: [4096]u8 = undefined;
        while (true) {
            var v = [1][]u8{&piece};
            _ = r.readVec(&v) catch |e| {
                if (e != error.EndOfStream or dog.why.load(.acquire) == .dead) w.pool.setSlow(dog.io, key);
                return;
            };
        }
    }
    const tail_ms = 60;

    /// A small answer, whole.
    pub fn fetch(w: *Wire, a: std.mem.Allocator, q: Ask) !Whole {
        var t: Take = .{ .a = a };
        try w.go(a, q, &t);
        return .{ .status = t.h.status, .body = t.all.items, .retry_s = t.h.retry_s };
    }

    const Take = struct {
        a: std.mem.Allocator,
        h: Head = .{},
        all: std.ArrayList(u8) = .empty,

        pub fn head(t: *Take, h: Head) !void {
            t.h = h;
        }
        pub fn data(t: *Take, b: []const u8) !bool {
            if (t.all.items.len + b.len > 64 << 20) return error.BrokenOff;
            try t.all.appendSlice(t.a, b);
            return false;
        }
    };

    const Opened = union(enum) { line: anyerror!*Connection, tick: anyerror!void };

    fn openOnce(w: *Wire, p: *const Place) anyerror!*Connection {
        if (p.protocol == .tls) try w.certificates();
        const c = try w.http.connect(p.host, p.port, p.protocol);
        _ = w.pool.made.fetchAdd(1, .monotonic);
        return c;
    }

    /// This computer's list of them, read once (as std's `request` does it for its own connections).
    fn certificates(w: *Wire) !void {
        const c = &w.http;
        {
            try c.ca_bundle_lock.lockShared(c.io);
            defer c.ca_bundle_lock.unlockShared(c.io);
            if (c.now != null) return;
        }
        var bundle: std.crypto.Certificate.Bundle = .empty;
        defer bundle.deinit(c.allocator);
        const now = std.Io.Clock.real.now(c.io);
        bundle.rescan(c.allocator, c.io, now) catch |e| return if (e == error.Canceled) e else error.CertificateBundleLoadFailure;
        try c.ca_bundle_lock.lock(c.io);
        defer c.ca_bundle_lock.unlock(c.io);
        if (c.now != null) return; // (another one was faster, and connections use its list by now)
        c.now = now;
        std.mem.swap(std.crypto.Certificate.Bundle, &c.ca_bundle, &bundle);
    }

    fn tick(io: std.Io, q: Ask) anyerror!void {
        const end = ms(io) + q.connect_ms;
        while (ms(io) < end) {
            if (q.stop) |s| if (s.now()) return;
            try io.sleep(.fromMilliseconds(30), .awake);
        }
    }

    /// A new connection: name, TCP and TLS, against the clock and the user.
    pub fn link(w: *Wire, p: *const Place, q: Ask) !*Connection {
        const io = w.http.io;
        var buf: [2]Opened = undefined;
        var sel = std.Io.Select(Opened).init(io, &buf);
        sel.concurrent(.line, openOnce, .{ w, p }) catch return error.Unreachable;
        sel.concurrent(.tick, tick, .{ io, q }) catch {
            w.drain(&sel);
            return error.Unreachable;
        };
        const first = sel.await() catch {
            w.drain(&sel);
            return error.Interrupted;
        };
        w.drain(&sel);
        switch (first) {
            .line => |r| return r catch |e| switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                error.TlsInitializationFailed, error.CertificateBundleLoadFailure => error.NotSafe,
                error.UnsupportedUriScheme, error.UriMissingHost, error.InvalidHostName => error.BadAddress,
                else => {
                    if (q.way) |x| x.* = wayOf(e);
                    return error.Unreachable;
                },
            },
            .tick => return if (q.stop != null and q.stop.?.now()) error.Interrupted else error.Unreachable,
        }
    }

    fn drain(w: *Wire, sel: *std.Io.Select(Opened)) void {
        while (sel.cancel()) |o| switch (o) {
            .line => |r| if (r) |c| pool_zig.drop(&w.http, c) else |_| {},
            .tick => {},
        };
    }
};

pub fn ms(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms));
}

/// Milliseconds this computer has slept since it was started. (Tests have their own.)
pub var slept: *const fn (std.Io) i64 = asleep;
pub var wake_ms: i64 = 15_000; // so long a connection may take to show that it outlived one

fn asleep(io: std.Io) i64 {
    return @as(i64, @intCast(@divTrunc(std.Io.Clock.boot.now(io).nanoseconds, std.time.ns_per_ms))) - ms(io);
}

/// Shuts the socket when it is over; what waits on it then ends with an error.
const Dog = struct {
    var nobody: bool = false;
    io: std.Io,
    fd: libc.fd_t,
    quiet_ms: i64,
    beat_ms: std.atomic.Value(i64) = .init(0),
    far: bool = false,
    stop: ?Stop,
    last: std.atomic.Value(i64),
    heard: *bool = &nobody, // an answer has begun
    done: std.Io.Event = .unset, // the reply is over: it wakes at once, nobody waits for its next look
    why: std.atomic.Value(enum(u8) { none, stopped, quiet, dead }) = .init(.none),

    fn bump(d: *Dog) void {
        d.last.store(ms(d.io), .release);
    }

    fn run(d: *Dog) void {
        var away = slept(d.io);
        var woke: i64 = std.math.minInt(i64) / 2;
        while (!d.done.isSet()) {
            if (d.stop) |s| if (s.now()) return d.end(.stopped);
            const now = ms(d.io); // (it stands still while the computer sleeps)
            const last = d.last.load(.acquire);
            const beat = d.beat_ms.load(.acquire);
            if (d.far and slept(d.io) - away > 5000) {
                away = slept(d.io);
                woke = now;
            }
            if ((beat > 0 and now - last > beat) or (woke >= last and now - woke > wake_ms)) return d.end(.dead);
            if (now - last > d.quiet_ms) return d.end(.quiet);
            d.done.waitTimeout(d.io, .{ .duration = .{ .raw = .fromMilliseconds(20), .clock = .awake } }) catch {};
        }
    }

    fn end(d: *Dog, why: @TypeOf(d.why.raw)) void {
        d.why.store(why, .release);
        pc.cut(d.fd);
    }
};

/// Server-sent events: the data of each, whole. Comments and names are skipped.
pub const Events = struct {
    line: std.ArrayList(u8) = .empty,
    ev: std.ArrayList(u8) = .empty,

    /// `to.event(data)` for each that ends in `bytes`; true: it wants no more.
    pub fn feed(s: *Events, a: std.mem.Allocator, bytes: []const u8, to: anytype) !bool {
        var rest = bytes;
        while (std.mem.indexOfScalar(u8, rest, '\n')) |i| {
            try s.line.appendSlice(a, rest[0..i]);
            rest = rest[i + 1 ..];
            const l = std.mem.trimEnd(u8, s.line.items, "\r");
            defer s.line.clearRetainingCapacity();
            if (l.len == 0) {
                if (s.ev.items.len == 0) continue;
                defer s.ev.clearRetainingCapacity();
                if (try to.event(s.ev.items)) return true;
            } else if (std.mem.startsWith(u8, l, "data:")) {
                if (s.ev.items.len > 0) try s.ev.append(a, '\n');
                try s.ev.appendSlice(a, if (std.mem.startsWith(u8, l, "data: ")) l[6..] else l[5..]);
            }
        }
        try s.line.appendSlice(a, rest);
        return false;
    }
};

test "no connection: what is in the way" {
    const T = struct { anyerror, Way };
    for ([_]T{ .{ error.UnknownHostName, .name }, .{ error.NameServerFailure, .network }, .{ error.NetworkUnreachable, .network }, .{ error.ConnectionRefused, .refused }, .{ error.Timeout, .silent }, .{ error.HostUnreachable, .silent }, .{ error.SystemResources, .silent } }) |x|
        try std.testing.expectEqual(x[1], wayOf(x[0]));
}

test "events: pieces of any size, both line ends, comments left out" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const T = struct {
        a: std.mem.Allocator,
        out: std.ArrayList(u8) = .empty,
        pub fn event(t: *@This(), d: []const u8) !bool {
            try t.out.print(t.a, "<{s}>", .{d});
            return std.mem.eql(u8, d, "[DONE]");
        }
    };
    const s = ": hello\n\nevent: x\r\ndata: {\"a\":1}\r\n\r\ndata:b\ndata: c\n\ndata: [DONE]\n\ndata: late\n\n";
    for ([_]usize{ 1, 3, 7, s.len }) |k| {
        var t: T = .{ .a = a };
        var e: Events = .{};
        var i: usize = 0;
        while (i < s.len) : (i += k) if (try e.feed(a, s[i..@min(s.len, i + k)], &t)) break;
        try std.testing.expectEqualStrings("<{\"a\":1}><b\nc><[DONE]>", t.out.items);
    }
}

test "the end of a reply does not wait for the watchdog's next look" {
    const io = std.testing.io;
    var least: i96 = std.math.maxInt(i96);
    for (0..8) |_| { // (the least of some: the machine may be busy)
        var d: Dog = .{ .io = io, .fd = -1, .quiet_ms = 60_000, .stop = null, .last = .init(ms(io)) };
        const th = try std.Thread.spawn(.{}, Dog.run, .{&d});
        try std.Io.sleep(io, .fromMilliseconds(3), .awake); // it naps now
        const t = std.Io.Clock.awake.now(io).nanoseconds;
        d.done.set(io);
        th.join();
        least = @min(least, std.Io.Clock.awake.now(io).nanoseconds - t);
        try std.testing.expect(d.why.load(.acquire) == .none);
    }
    try std.testing.expect(least < 8 * std.time.ns_per_ms);
}

test "wire: the watchdog ends a read that waits on a std socket" {
    const io = std.testing.io;
    const lfd = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0); // it takes the connection and says nothing
    defer _ = libc.close(lfd);
    var addr: libc.sockaddr.in = .{ .family = libc.AF.INET, .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    var len: libc.socklen_t = @sizeOf(libc.sockaddr.in);
    try std.testing.expectEqual(0, libc.bind(lfd, @ptrCast(&addr), len));
    try std.testing.expectEqual(0, libc.listen(lfd, 4));
    try std.testing.expectEqual(0, libc.getsockname(lfd, @ptrCast(&addr), &len));
    const at = try std.Io.net.IpAddress.parse("127.0.0.1", std.mem.bigToNative(u16, addr.port));
    const stream = try at.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    const t0 = ms(io);
    var dog: Dog = .{ .io = io, .fd = pc.fdOf(stream.socket.handle), .quiet_ms = 500, .stop = null, .last = .init(t0) };
    const th = try std.Thread.spawn(.{}, Dog.run, .{&dog});
    defer th.join();
    defer dog.done.set(io);
    var buf: [64]u8 = undefined;
    var r = stream.reader(io, &buf);
    try std.testing.expect(std.meta.isError(r.interface.takeByte()));
    try std.testing.expect(dog.why.load(.acquire) == .quiet and ms(io) - t0 < 5000);
}
