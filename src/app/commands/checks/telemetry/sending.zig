//! A report on its way, with a time limit.
const std = @import("std");
const libc = @import("../../../../operating_systems/pc.zig").c;
const telemetry_zig = @import("../telemetry.zig");
const outbox = @import("outbox.zig");
const send_timeout_ms = telemetry_zig.send_timeout_ms;
pub const state = telemetry_zig.state;
const endpoint = telemetry_zig.endpoint;
const nowMs = telemetry_zig.nowMs;
pub const drainOutbox = outbox.drainOutbox;
const run = telemetry_zig.run;

const SendCtx = struct {
    io: std.Io,
    a: std.mem.Allocator,
    home: []u8,
    url: []u8,
};

var send_started: std.atomic.Value(bool) = .init(false);

/// On the next `zn` start: when on, hand the outbox to a background thread (5 s timeout,
/// at most 5 reports, each <= 64 KB). Never blocks the caller; a no-op when off or absent.
pub fn maybeSend(io: std.Io, a: std.mem.Allocator, home: []const u8) void {
    if (!state(io, home).active()) return;
    if (send_started.swap(true, .acq_rel)) return;
    const h = a.dupe(u8, home) catch return;
    const u = a.dupe(u8, endpoint()) catch {
        a.free(h);
        return;
    };
    const th = std.Thread.spawn(.{}, sendLoop, .{SendCtx{ .io = io, .a = a, .home = h, .url = u }}) catch {
        a.free(h);
        a.free(u);
        return;
    };
    th.detach();
}

fn sendLoop(ctx: SendCtx) void {
    defer {
        ctx.a.free(ctx.home);
        ctx.a.free(ctx.url);
    }
    _ = drainOutbox(ctx.io, ctx.a, ctx.home, ctx.url);
}

const Watchdog = struct {
    fd: libc.fd_t,
    deadline: i64,
    done: std.atomic.Value(bool) = .init(false),
    fired: std.atomic.Value(bool) = .init(false),
    fn run(d: *Watchdog) void {
        while (!d.done.load(.acquire)) {
            if (nowMs() >= d.deadline) {
                d.fired.store(true, .release);
                @import("../../../../operating_systems/pc.zig").cut(d.fd);
                return;
            }
            var ts: libc.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
            _ = libc.nanosleep(&ts, null);
        }
    }
};

/// One POST with a 5 s deadline, over ONE socket we open ourselves: the watchdog
/// can then shut down that fd while connect, the TLS handshake, or the read is
/// blocked (std.http.Client's own connect+handshake happens inside `request`,
/// before any socket is visible to us — a watchdog started there cannot help).
/// Plain http writes the request by hand; https wraps the same socket in
/// std.crypto.tls.Client (system CA bundle, host verified) and writes through it.
pub fn postReport(io: std.Io, a: std.mem.Allocator, url: []const u8, body: []const u8) !u16 {
    const deadline = nowMs() + send_timeout_ms;
    const uri = try std.Uri.parse(url);
    var hb: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = try std.Io.net.HostName.fromUri(uri, &hb);
    const is_tls = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    if (!is_tls and !std.ascii.eqlIgnoreCase(uri.scheme, "http")) return error.UnsupportedProtocol;
    const port = uri.port orelse @as(u16, if (is_tls) 443 else 80);
    try reachDeadline(io, host, port, deadline);
    var raw = try host.connect(io, port, .{ .mode = .stream });
    // watchdog first, on THE socket (see above); joined before the socket closes
    const dog_fd = @import("../../../../operating_systems/pc.zig").fdOf(raw.socket.handle);
    var dog: Watchdog = .{ .fd = dog_fd, .deadline = deadline };
    const th = try std.Thread.spawn(.{}, Watchdog.run, .{&dog});
    defer {
        dog.done.store(true, .release);
        th.join();
        raw.close(io);
    }
    var wbuf: [8192]u8 = undefined;
    // the TLS client asserts the underlying input reader's buffer is at least
    // min_buffer_len; the plain path needs far less
    var rbuf: [std.crypto.tls.Client.min_buffer_len]u8 = undefined;
    var sw = raw.writer(io, &wbuf);
    var sr = raw.reader(io, &rbuf);
    // the request head (Host carries the port only when the URL named one)
    var headbuf: [1024]u8 = undefined;
    var pb: [512]u8 = undefined;
    const path = blk: {
        const p = uri.path.toRaw(&pb) catch break :blk "/";
        break :blk if (p.len == 0) "/" else p;
    };
    const head = try std.fmt.bufPrint(&headbuf, "POST {s} HTTP/1.1\r\nHost: {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ path, host.bytes, body.len });
    if (is_tls) {
        var bundle: std.crypto.Certificate.Bundle = .empty;
        defer bundle.deinit(a);
        try loadRoots(&bundle, a, io);
        var lock: std.Io.RwLock = .init;
        var ent: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined;
        io.random(&ent);
        var tlsrb: [std.crypto.tls.Client.min_buffer_len]u8 = undefined;
        var tlswb: [std.crypto.tls.Client.min_buffer_len]u8 = undefined;
        var tls: std.crypto.tls.Client = try std.crypto.tls.Client.init(&sr.interface, &sw.interface, .{
            .host = .{ .explicit = host.bytes },
            .ca = .{ .bundle = .{ .gpa = a, .io = io, .lock = &lock, .bundle = &bundle } },
            .read_buffer = &tlsrb,
            .write_buffer = &tlswb,
            .entropy = &ent,
            .realtime_now = std.Io.Timestamp.now(io, .real),
            .allow_truncation_attacks = true,
        });
        try tls.writer.writeAll(head);
        try tls.writer.writeAll(body);
        try tls.writer.flush();
        return statusLine(&tls.reader);
    }
    try sw.interface.writeAll(head);
    try sw.interface.writeAll(body);
    try sw.interface.flush();
    return statusLine(&sr.interface);
}

/// The system's CA roots, loaded as std.http.Client loads them before a TLS connect.
/// An empty bundle verifies nothing, and only Windows has an OS fallback: on Linux and
/// macOS every https report failed with TlsCertificateNotVerified.
pub fn loadRoots(bundle: *std.crypto.Certificate.Bundle, a: std.mem.Allocator, io: std.Io) !void {
    bundle.rescan(a, io, std.Io.Clock.real.now(io)) catch |e| switch (e) {
        error.Canceled => return e,
        else => return error.CertificateBundleLoadFailure,
    };
}

/// The status code from an HTTP response's first line ("HTTP/1.1 200 OK").
fn statusLine(r: *std.Io.Reader) !u16 {
    var line: [256]u8 = undefined;
    const got = try r.readSliceShort(&line);
    var it = std.mem.tokenizeScalar(u8, line[0..got], ' ');
    _ = it.next();
    const raw = it.next() orelse return error.BadResponse;
    const code_s = std.mem.trim(u8, raw, "\r\n"); // a bare "204\r" status line
    return std.fmt.parseInt(u16, code_s, 10) catch return error.BadResponse;
}

fn reachDeadline(io: std.Io, host: std.Io.net.HostName, port: u16, deadline: i64) !void {
    const Probe = union(enum) { conn: anyerror!void, tick: anyerror!void };
    const left = deadline - nowMs();
    if (left <= 0) return error.Timeout;
    var buf: [2]Probe = undefined;
    var sel = std.Io.Select(Probe).init(io, &buf);
    const connFn = struct {
        fn go(i: std.Io, h: std.Io.net.HostName, p: u16) anyerror!void {
            var s = try h.connect(i, p, .{ .mode = .stream });
            s.close(i);
        }
        fn tick(i: std.Io, ms: i64) anyerror!void {
            try i.sleep(.fromMilliseconds(ms), .awake);
        }
    };
    sel.async(.conn, connFn.go, .{ io, host, port });
    sel.async(.tick, connFn.tick, .{ io, left });
    defer sel.cancelDiscard();
    switch (try sel.await()) {
        .conn => |r| try r,
        .tick => return error.Timeout,
    }
}
