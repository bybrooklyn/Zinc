//! The sandbox's way onto the web. Its network stays its own and empty, but for one listening
//! socket that is made inside it and served from here: an HTTP proxy, which every program finds
//! in http_proxy. It looks a name up itself and connects only to a public address it has
//! checked, so nothing in the sandbox reaches this computer, its LAN or its tailnet. macOS has no
//! network of its own for a process: there the socket is on this computer's loopback (`listen`), and
//! the sandbox lets a command connect to that port alone (seatbelt.zig).
const std = @import("std");
const web = @import("../web/web.zig");
const mac = @import("builtin").os.tag == .macos;
const linux = if (mac) @import("../../operating_systems/mac/mac_linux.zig") else std.os.linux;
const c = std.c;
const off = @import("builtin").os.tag != .linux;
const gpa = std.heap.c_allocator;
const IN = linux.POLL.IN;

pub const url = "http://127.0.0.1:61080";
const port = 61080; // no port a program picks by itself
pub var local_ok = false; // tests: a server of their own on this computer

/// Pipes to bwrap: which process it started, and when that may go on.
pub const Join = struct {
    info: [2]i32 = .{ -1, -1 },
    block: [2]i32 = .{ -1, -1 },

    pub fn init() ?Join {
        if (comptime off) return null;
        var j: Join = .{};
        for ([_]*[2]i32{ &j.info, &j.block }) |p| if (linux.errno(linux.pipe2(p, .{ .CLOEXEC = true })) != .SUCCESS) {
            j.drop();
            return null;
        };
        return j;
    }

    pub fn drop(j: Join) void {
        for (j.info ++ j.block) |fd| _ = c.close(fd);
    }

    /// bwrap runs: give it the way out and let it start. Not `open`: its first connection to
    /// each host waits for allow(). Null: it starts without a network.
    pub fn start(j: Join, open: bool) ?*Net {
        if (comptime off) return null;
        _ = c.close(j.info[1]);
        _ = c.close(j.block[0]);
        defer _ = c.close(j.info[0]);
        defer _ = c.close(j.block[1]); // the end of the pipe is its start signal
        const fd = listener(childPid(j.info[0]) orelse return null) orelse return null;
        if (gpa.create(Net)) |n| {
            n.* = .{ .fd = fd, .gate = .init(if (open) .open else .shut) };
            if (std.Thread.spawn(.{}, Net.accept, .{n})) |t| {
                n.thread = t;
                return n;
            } else |_| gpa.destroy(n);
        } else |_| {}
        _ = c.close(fd);
        return null;
    }
};

/// macOS: the proxy on a loopback port of its own. Any local process can find that
/// port, so this run's proxy carries a per-run token (`Proxy-Authorization`, from the
/// userinfo in the proxy URL the sandboxed command is given): a local stranger who
/// lacks it gets nothing, though the gate is open. The token is this run's only.
pub fn listen(io: std.Io, open: bool) ?*Net {
    const fd = linux.socket(c.AF.INET, c.SOCK.STREAM, 0);
    if (fd < 0) return null;
    var sa: c.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    var len: c.socklen_t = @sizeOf(c.sockaddr.in);
    if (c.bind(fd, @ptrCast(&sa), len) == 0 and c.listen(fd, 128) == 0 and c.getsockname(fd, @ptrCast(&sa), &len) == 0) if (gpa.create(Net)) |n| {
        n.* = .{ .fd = fd, .port = std.mem.bigToNative(u16, sa.port), .gate = .init(if (open) .open else .shut) };
        var raw: [24]u8 = undefined;
        io.random(&raw);
        const hex = std.fmt.bytesToHex(raw, .lower);
        @memcpy(n.token[0..hex.len], &hex);
        n.token_n = hex.len;
        const cred = std.fmt.allocPrint(gpa, "zinc:{s}", .{n.token[0..n.token_n]}) catch {
            gpa.destroy(n);
            _ = c.close(fd);
            return null;
        };
        defer gpa.free(cred);
        const enc = std.base64.standard.Encoder.encode(&n.auth, cred);
        n.auth_n = enc.len;
        if (std.Thread.spawn(.{}, Net.accept, .{n})) |t| {
            n.thread = t;
            return n;
        } else |_| gpa.destroy(n);
    } else |_| {};
    _ = c.close(fd);
    return null;
}

/// From bwrap's --info-fd: {"child-pid": 123, ...}
fn childPid(fd: i32) ?i32 {
    var buf: [1024]u8 = undefined;
    var n: usize = 0;
    while (std.mem.indexOfScalar(u8, buf[0..n], '}') == null) {
        const k = if (n < buf.len and ready(fd, IN, 10_000)) c.read(fd, buf[n..].ptr, buf.len - n) else 0;
        if (k <= 0) return null;
        n += @intCast(k);
    }
    const key = "\"child-pid\": ";
    const s = buf[(std.mem.indexOf(u8, buf[0..n], key) orelse return null) + key.len .. n];
    return std.fmt.parseInt(i32, s[0 .. std.mem.indexOfNone(u8, s, "0123456789") orelse s.len], 10) catch null;
}

/// A socket that listens inside the network of process `pid`. Now and then (1 in 1,000 on a
/// busy computer) that one is not ready to be entered yet: it waits for us, so there is time.
fn listener(pid: i32) ?i32 {
    for (0..25) |_| {
        if (listenOnce(pid)) |fd| return fd;
        _ = ready(-1, 0, 10);
    }
    return null;
}

/// Only a process of its own can go in there; it shares our open files, so what it opens stays
/// open here.
fn listenOnce(pid: i32) ?i32 {
    var path: [40]u8 = undefined;
    const p = std.fmt.bufPrintSentinel(&path, "/proc/{d}/ns/net", .{pid}, 0) catch return null;
    var pipe: [2]i32 = undefined;
    if (!ok(linux.pipe2(&pipe, .{ .CLOEXEC = true }))) return null;
    defer for (pipe) |fd| {
        _ = c.close(fd);
    };
    const rc = linux.syscall5(.clone, linux.CLONE.FILES | @as(usize, @backingInt(linux.SIG.CHLD)), 0, 0, 0, 0);
    if (!ok(rc)) return null;
    if (rc == 0) { // only system calls from here on: the other threads are not here
        const s = listenIn(p);
        if (s >= 0) _ = linux.write(pipe[1], std.mem.asBytes(&s), 4);
        linux.exit(if (s >= 0) 0 else 1);
    }
    var st: c_int = 0;
    var s: i32 = -1;
    if (c.waitpid(@intCast(rc), &st, 0) < 0 or st != 0 or linux.read(pipe[0], std.mem.asBytes(&s), 4) != 4) return null;
    return s;
}

fn listenIn(path: [*:0]const u8) i32 {
    const net = linux.open(path, .{ .CLOEXEC = true }, 0);
    if (!ok(net)) return -1;
    defer _ = linux.close(@intCast(net));
    const user = linux.ioctl(@intCast(net), 0xb701, 0); // NS_GET_USERNS: who owns it
    if (!ok(user)) return -1;
    defer _ = linux.close(@intCast(user));
    if (!ok(linux.setns(@intCast(user), linux.CLONE.NEWUSER)) or !ok(linux.setns(@intCast(net), linux.CLONE.NEWNET))) return -1;
    const s = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (!ok(s)) return -1;
    const sa: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    if (ok(linux.bind(@intCast(s), @ptrCast(&sa), @sizeOf(linux.sockaddr.in))) and ok(linux.listen(@intCast(s), 128))) return @intCast(s);
    _ = linux.close(@intCast(s));
    return -1;
}

fn ok(rc: usize) bool {
    return linux.errno(rc) == .SUCCESS;
}

fn ready(fd: i32, events: i16, ms: i32) bool {
    var p = [1]c.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
    return c.poll(&p, 1, ms) > 0;
}

pub const Net = struct {
    fd: i32,
    port: u16 = port,
    token: [64]u8 = @splat(0), // hex, macOS only (listen); empty: no token asked
    token_n: usize = 0,
    auth: [128]u8 = @splat(0), // base64("zinc:" ++ token), what a client must send
    auth_n: usize = 0,
    gate: std.atomic.Value(enum(u8) { open, shut, taken, wanted, closed }),
    thread: std.Thread = undefined,
    refs: std.atomic.Value(u32) = .init(1), // a lookup can outlast the command
    stopped: std.atomic.Value(bool) = .init(false),
    used: std.atomic.Value(bool) = .init(false), // something was reached
    host: [254]u8 = undefined, // the one that waits at the gate; whoever took it writes here
    host_n: usize = 0,
    in: [32][254]u8 = undefined, // those let through, by allow() alone
    in_len: [32]u8 = undefined,
    in_n: std.atomic.Value(usize) = .init(0),
    note: Said = .{}, // the first refusal, for the model

    /// Written once, by whoever comes first.
    const Said = struct {
        b: [400]u8 = undefined,
        n: usize = 0,
        state: std.atomic.Value(u8) = .init(0),

        fn set(s: *Said, parts: []const []const u8) void {
            if (s.state.cmpxchgStrong(0, 1, .acq_rel, .monotonic) != null) return;
            for (parts) |p| {
                const k = @min(p.len, s.b.len - s.n);
                @memcpy(s.b[s.n..][0..k], p[0..k]);
                s.n += k;
            }
            s.state.store(2, .release);
        }
        fn get(s: *const Said) ?[]const u8 {
            return if (s.state.load(.acquire) == 2) s.b[0..s.n] else null;
        }
    };

    /// The command is over: what it could not reach first, if anything.
    pub fn stop(n: *Net, a: std.mem.Allocator) !?[]const u8 {
        n.stopped.store(true, .release);
        if (comptime mac) @import("../../operating_systems/pc.zig").closeListener(n.fd, n.port, n.thread) else {
            _ = c.shutdown(n.fd, linux.SHUT.RDWR);
            n.thread.join();
            _ = c.close(n.fd);
        }
        defer n.release();
        return try a.dupe(u8, n.note.get() orelse return null);
    }

    /// The proxy URL to hand a command: with this run's token in its userinfo on
    /// macOS (where any local process can reach the port), plain on Linux (where
    /// the listener sits inside the sandbox's own network namespace).
    pub fn proxyUrl(n: *Net, a: std.mem.Allocator) ![]const u8 {
        if (n.token_n == 0) return std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{n.port});
        return std.fmt.allocPrint(a, "http://zinc:{s}@127.0.0.1:{d}", .{ n.token[0..n.token_n], n.port });
    }

    /// Whether request headers `headers` carry this run's proxy token. No token
    /// configured (Linux): true. A token configured: only an exact
    /// `Proxy-Authorization: Basic <base64("zinc:" ++ token)>` passes.
    pub fn authOk(n: *Net, headers: []const u8) bool {
        if (n.auth_n == 0) return true;
        var lines = std.mem.splitSequence(u8, headers, "\r\n");
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), "Proxy-Authorization")) continue;
            const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (val.len <= 6 or !std.ascii.eqlIgnoreCase(val[0..6], "Basic ")) continue;
            const given = std.mem.trim(u8, val[6..], " \t");
            const want = n.auth[0..n.auth_n];
            if (given.len != want.len) return false;
            var diff: u8 = 0;
            for (given, want) |g, w| diff |= g ^ w;
            return diff == 0;
        }
        return false;
    }

    /// The host the command wants to reach, while that waits for an answer.
    pub fn waiting(n: *Net) ?[]const u8 {
        return if (n.gate.load(.acquire) == .wanted) n.host[0..n.host_n] else null;
    }

    /// For that host alone: the next one waits again. A no holds for the rest of the command.
    pub fn allow(n: *Net, yes: bool) void {
        const i = n.in_n.load(.monotonic);
        if (!yes or i == n.in.len) return n.gate.store(.closed, .release);
        @memcpy(n.in[i][0..n.host_n], n.host[0..n.host_n]);
        n.in_len[i] = @intCast(n.host_n);
        n.in_n.store(i + 1, .release);
        n.gate.store(.shut, .release);
    }

    fn isIn(n: *Net, host: []const u8) bool {
        for (0..n.in_n.load(.acquire)) |i| if (std.mem.eql(u8, n.in[i][0..n.in_len[i]], host)) return true;
        return false;
    }

    fn may(n: *Net, host: []const u8) bool {
        while (!n.stopped.load(.acquire)) : (_ = ready(-1, 0, 20)) switch (n.gate.load(.acquire)) {
            .open => return true,
            .closed => return n.isIn(host),
            .shut => {
                if (n.isIn(host)) return true;
                if (n.gate.cmpxchgStrong(.shut, .taken, .acq_rel, .monotonic) != null) continue;
                if (n.isIn(host)) { // let through just now
                    n.gate.store(.shut, .release);
                    return true;
                }
                n.host_n = @min(host.len, n.host.len);
                @memcpy(n.host[0..n.host_n], host[0..n.host_n]);
                n.gate.store(.wanted, .release);
            },
            .taken, .wanted => if (n.isIn(host)) return true,
        };
        return false;
    }

    fn release(n: *Net) void {
        if (n.refs.fetchSub(1, .acq_rel) == 1) gpa.destroy(n);
    }

    fn accept(n: *Net) void {
        while (true) {
            const fd = if (comptime mac) linux.accept4(n.fd) else c.accept4(n.fd, null, null, linux.SOCK.CLOEXEC);
            if (n.stopped.load(.acquire)) return if (fd >= 0) {
                _ = c.close(fd);
            };
            if (fd < 0) {
                _ = ready(-1, 0, 5);
                continue;
            }
            if (n.refs.fetchAdd(1, .acq_rel) <= 128) if (std.Thread.spawn(.{}, serve, .{ n, fd })) |t| {
                t.detach();
                continue;
            } else |_| {};
            _ = c.close(fd);
            n.release();
        }
    }

    fn refuse(n: *Net, fd: i32, host: []const u8, why: []const u8) void {
        n.note.set(&.{ host, " was not reached: ", why });
        _ = send(fd, "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    }

    fn serve(n: *Net, fd: i32) void {
        defer n.release();
        defer _ = c.close(fd);
        var buf: [16 << 10]u8 = undefined;
        var len: usize = 0;
        const end = while (true) {
            if (std.mem.indexOf(u8, buf[0..len], "\r\n\r\n")) |e| break e + 4;
            const k = if (len < buf.len and ready(fd, IN, 30_000)) c.read(fd, buf[len..].ptr, buf.len - len) else 0;
            if (k <= 0 or n.stopped.load(.acquire)) return;
            len += @intCast(k);
        };
        const line = std.mem.sliceTo(buf[0..end], '\r');
        var parts = std.mem.splitScalar(u8, line, ' ');
        const method = parts.first();
        const target = parts.next() orelse return;
        const tunnel = std.mem.eql(u8, method, "CONNECT");
        const at = if (tunnel) target else if (std.ascii.startsWithIgnoreCase(target, "http://")) target[7..] else return n.refuse(fd, target, "it is no web address");
        const cut = std.mem.indexOfAny(u8, at, "/?") orelse at.len;
        const colon = if (std.mem.endsWith(u8, at[0..cut], "]")) null else std.mem.lastIndexOfScalar(u8, at[0..cut], ':');
        const to = std.fmt.parseInt(u16, if (colon) |x| at[x + 1 .. cut] else "80", 10) catch 0;
        var lower: [254]u8 = undefined;
        const host = std.fmt.bufPrintSentinel(&lower, "{s}", .{std.mem.trim(u8, at[0 .. colon orelse cut], "[]")}, 0) catch return;
        for (host) |*ch| ch.* = std.ascii.toLower(ch.*);
        // (a 0 in it would end the name for the lookup, and not for who is asked)
        if (host.len == 0 or std.mem.indexOfNone(u8, host, "abcdefghijklmnopqrstuvwxyz0123456789.-_:") != null) return n.refuse(fd, "a name that is no host's", "it holds other letters than a host's name has");
        if (to != 80 and to != 443 and !local_ok) return n.refuse(fd, at[0..cut], "only the web's ports, 80 and 443, are open");
        if (!n.authOk(buf[0..end])) return n.refuse(fd, host, "it needs this run's proxy token, which a command here is given and a stranger is not");
        if (!n.may(host)) return n.refuse(fd, host, "it was not allowed");
        const up = n.dial(host, to) catch |e| return n.refuse(fd, host, if (e == error.PrivateAddress) "it is on this computer or its local network" else @errorName(e));
        defer _ = c.close(up);
        n.used.store(true, .release);
        if (tunnel) {
            if (!send(fd, "HTTP/1.1 200 OK\r\n\r\n")) return;
        } else {
            var h: [17 << 10]u8 = undefined;
            var w: std.Io.Writer = .fixed(&h);
            w.print("{s} {s}{s} HTTP/1.1\r\nConnection: close\r\n", .{ method, if (cut < at.len and at[cut] == '/') "" else "/", at[cut..] }) catch return;
            var it = std.mem.splitSequence(u8, buf[@min(line.len + 2, end - 4) .. end - 4], "\r\n"); // (it may have none)
            while (it.next()) |l| if (l.len > 0 and !std.ascii.startsWithIgnoreCase(l, "proxy-") and !std.ascii.startsWithIgnoreCase(l, "connection:")) w.print("{s}\r\n", .{l}) catch return;
            w.writeAll("\r\n") catch return;
            if (!send(up, w.buffered())) return;
        }
        if (!send(up, buf[end..len])) return;
        // both ways until both are done
        var p = [2]c.pollfd{ .{ .fd = fd, .events = IN, .revents = 0 }, .{ .fd = up, .events = IN, .revents = 0 } };
        while ((p[0].fd >= 0 or p[1].fd >= 0) and !n.stopped.load(.acquire)) {
            if (c.poll(&p, 2, 250) <= 0) continue;
            for (&p, [2]i32{ up, fd }) |*x, other| if (x.fd >= 0 and x.revents != 0) {
                const k = c.read(x.fd, &buf, buf.len);
                if (k < 0 or !send(other, buf[0..@intCast(k)])) return;
                if (k > 0) continue;
                _ = c.shutdown(other, linux.SHUT.WR);
                x.fd = -1;
            };
        }
    }

    /// A connection to the first public address of `host`.
    fn dial(n: *Net, host: [:0]const u8, to: u16) !i32 {
        var hints = std.mem.zeroes(c.addrinfo);
        hints.socktype = linux.SOCK.STREAM;
        var list: ?*c.addrinfo = null;
        if (@backingInt(c.getaddrinfo(host, null, &hints, &list)) != 0) return error.UnknownHost;
        defer if (list) |l| c.freeaddrinfo(l);
        var err: anyerror = error.UnknownHost;
        var it = list;
        while (it) |x| : (it = x.next) if (n.connect(x.addr orelse continue, x.addrlen, to)) |fd| return fd else |e| {
            if (err != error.PrivateAddress) err = e;
        };
        return err;
    }

    fn connect(n: *Net, sa: *c.sockaddr, len: c.socklen_t, to: u16) !i32 {
        try check(sa);
        @as(*c.sockaddr.in, @ptrCast(@alignCast(sa))).port = std.mem.nativeToBig(u16, to); // the same place in both kinds
        const fd = (if (comptime mac) linux.socket else c.socket)(sa.family, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
        if (fd < 0) return error.NoSocket;
        errdefer _ = c.close(fd);
        _ = c.connect(fd, sa, len);
        var ms: usize = 0;
        while (!ready(fd, linux.POLL.OUT, 100)) : (ms += 100) if (ms > 10_000 or n.stopped.load(.acquire)) return error.NoAnswer;
        // to an address of this computer itself, however public, both ends have the same one
        var ends: [2]c.sockaddr.storage = undefined;
        var l: c.socklen_t = @sizeOf(c.sockaddr.storage);
        if (c.getpeername(fd, @ptrCast(&ends[0]), &l) != 0) return error.NoAnswer;
        l = @sizeOf(c.sockaddr.storage);
        if (c.getsockname(fd, @ptrCast(&ends[1]), &l) != 0 or !local_ok and std.mem.eql(u8, bytesOf(@ptrCast(&ends[0])), bytesOf(@ptrCast(&ends[1])))) return error.PrivateAddress;
        _ = c.fcntl(fd, linux.F.SETFL, @as(c_int, 0));
        const tv: c.timeval = .{ .sec = 60, .usec = 0 };
        _ = c.setsockopt(fd, linux.SOL.SOCKET, linux.SO.SNDTIMEO, &tv, @sizeOf(c.timeval));
        return fd;
    }
};

fn send(fd: i32, s: []const u8) bool {
    var at: usize = 0;
    while (at < s.len) {
        const rc = linux.sendto(fd, s[at..].ptr, s.len - at, linux.MSG.NOSIGNAL, null, 0);
        if (ok(rc)) at += rc else if (linux.errno(rc) != .INTR) return false;
    }
    return true;
}

fn bytesOf(sa: *const c.sockaddr) []const u8 {
    if (sa.family == linux.AF.INET) return std.mem.asBytes(&@as(*const c.sockaddr.in, @ptrCast(@alignCast(sa))).addr);
    return &@as(*const c.sockaddr.in6, @ptrCast(@alignCast(sa))).addr;
}

/// fetch_url's rules (web.zig), and no IPv6 neighbour: on a LAN those have public addresses.
fn check(sa: *const c.sockaddr) !void {
    const b = bytesOf(sa);
    if (local_ok) return;
    if (sa.family == linux.AF.INET) return web.checkIp(.{ .ip4 = .{ .bytes = b[0..4].*, .port = 0 } });
    if (sa.family != linux.AF.INET6) return error.PrivateAddress;
    try web.checkIp(.{ .ip6 = .{ .bytes = b[0..16].*, .port = 0 } });
    if (comptime mac) return if (@import("../../operating_systems/mac/mac_linux.zig").neighbour(b[0..8].*)) error.PrivateAddress;
    const fd = c.open("/proc/net/if_inet6", .{ .CLOEXEC = true });
    defer _ = c.close(fd);
    var buf: [8192]u8 = undefined;
    const n = c.read(fd, &buf, buf.len);
    var hex: [16]u8 = undefined;
    const net = std.fmt.bufPrint(&hex, "{x}", .{b[0..8]}) catch unreachable;
    var it = std.mem.splitScalar(u8, buf[0..@intCast(@max(n, 0))], '\n');
    while (it.next()) |l| if (std.mem.startsWith(u8, l, net)) return error.PrivateAddress;
}

test {
    _ = @import("sandbox_net_test.zig");
}
