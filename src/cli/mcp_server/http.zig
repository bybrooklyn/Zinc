//! MCP over HTTP (Streamable HTTP), for programs on other computers of the user's. Off until
//! somebody starts it by hand. It listens on this computer, or on its Tailscale address when
//! asked to, and nowhere else. Each request needs a key (server/keyring.zig), also from here,
//! and works only in folders the user opened to the network. One request a connection; a task's
//! answer is a stream, and when the other side hangs up the task is cancelled.
const std = @import("std");
const libc = @import("../../sys/pc.zig").c;
const shutdown = @import("../../sys/shutdown.zig");
const access = @import("../../server/access.zig");
const keyring = @import("../../server/keyring.zig");
const wire = @import("wire.zig");
const tools = @import("tools.zig");
const report = @import("report.zig");
const work = @import("work.zig");
const open = @import("open.zig");
const Head = @import("head.zig").Head;
const Hub = @import("hub.zig").Hub;
const Allocator = std.mem.Allocator;

const max_head = 16 << 10;
const max_open = 24; // connections at once
const max_tasks = 3; // one model does them all
const head_ms = 10_000; // to send its head, and then its body
const a_minute = std.time.ns_per_min;
const max_asked = 120; // requests a minute, of all keys together
const max_wrong = 20; // refused ones a minute, before nobody is told anything more

pub const Config = struct {
    env: work.Env, // its `net` is filled in for each request
    addr: [4]u8,
    port: u16,
    peer: access.Peer,
    keys: []const u8, // the files
    folders: []const u8,
};

pub const Server = struct {
    c: Config,
    fd: libc.fd_t,
    port: u16,
    hub: Hub,
    mu: std.Io.Mutex = .init, // for the counts
    since: i64 = 0,
    asked: usize = 0,
    wrong: usize = 0,
    conns: std.ArrayList(*Conn) = .empty, // this server's own thread alone
    halt: std.atomic.Value(bool) = .init(false),

    pub fn listen(c: Config) !Server {
        const lo = c.addr[0] == 127;
        const ts = access.classify4(c.addr) == .tailscale;
        if (!(lo and c.peer == .loopback) and !(ts and c.peer == .tailscale)) return error.NotHere; // never 0.0.0.0, never the LAN
        const fd = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
        if (fd < 0) return error.SystemResources;
        errdefer _ = libc.close(fd);
        _ = libc.fcntl(fd, libc.F.SETFD, @as(c_int, libc.FD_CLOEXEC));
        const on: c_int = 1;
        _ = libc.setsockopt(fd, libc.SOL.SOCKET, libc.SO.REUSEADDR, &on, @sizeOf(c_int));
        var sa: libc.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, c.port), .addr = @bitCast(c.addr) };
        if (libc.bind(fd, @ptrCast(&sa), @sizeOf(@TypeOf(sa))) != 0) return error.AddressInUse;
        if (libc.listen(fd, 16) != 0) return error.SystemResources;
        var len: libc.socklen_t = @sizeOf(@TypeOf(sa));
        _ = libc.getsockname(fd, @ptrCast(&sa), &len);
        return .{ .c = c, .fd = fd, .port = std.mem.bigToNative(u16, sa.port), .hub = .{ .gpa = c.env.gpa, .io = c.env.io, .max = max_tasks } };
    }

    /// Until a signal, or `halt`. False: a task did not stop in time.
    pub fn run(s: *Server) !bool {
        const gpa = s.c.env.gpa;
        while (!s.halt.load(.acquire) and !shutdown.requested()) {
            s.reap();
            var p = [2]libc.pollfd{ .{ .fd = s.fd, .events = libc.POLL.IN, .revents = 0 }, .{ .fd = shutdown.fd(), .events = libc.POLL.IN, .revents = 0 } };
            if (libc.poll(&p, 2, 200) <= 0 or p[0].revents == 0) continue;
            const fd = libc.accept(s.fd, null, null);
            if (fd < 0) continue;
            _ = libc.fcntl(fd, libc.F.SETFD, @as(c_int, libc.FD_CLOEXEC));
            const tv: libc.timeval = .{ .sec = 20, .usec = 0 }; // one that does not read holds nobody up for long
            _ = libc.setsockopt(fd, libc.SOL.SOCKET, libc.SO.SNDTIMEO, &tv, @sizeOf(libc.timeval));
            if (s.conns.items.len >= max_open) {
                respond(fd, "503 Service Unavailable", "", "text/plain", "");
                _ = libc.close(fd);
                continue;
            }
            const x = try gpa.create(Conn);
            x.* = .{ .s = s, .fd = fd };
            try s.conns.append(gpa, x);
            x.thread = std.Thread.spawn(.{}, Conn.run, .{x}) catch {
                _ = s.conns.pop();
                _ = libc.close(fd);
                gpa.destroy(x);
                continue;
            };
        }
        _ = libc.close(s.fd);
        // the connections do their own calls: those end first
        s.halt.store(true, .release);
        const end = s.now() + 10 * std.time.ns_per_s;
        while (s.conns.items.len > 0) {
            if (s.now() > end) return false;
            s.reap();
            std.Io.sleep(s.c.env.io, .fromMilliseconds(10), .awake) catch {};
        }
        s.conns.deinit(gpa);
        return s.hub.close(100);
    }

    fn reap(s: *Server) void {
        var i: usize = 0;
        while (i < s.conns.items.len) if (s.conns.items[i].done.load(.acquire)) {
            const x = s.conns.swapRemove(i);
            x.thread.join();
            s.c.env.gpa.destroy(x);
        } else {
            i += 1;
        };
    }

    fn now(s: *const Server) i64 {
        return @intCast(std.Io.Clock.awake.now(s.c.env.io).nanoseconds);
    }

    /// Count one more of these this minute. False: it is too many.
    fn may(s: *Server, right: bool) bool {
        s.mu.lockUncancelable(s.c.env.io);
        defer s.mu.unlock(s.c.env.io);
        const t = s.now();
        if (t - s.since > a_minute) {
            s.since = t;
            s.asked = 0;
            s.wrong = 0;
        }
        const n = if (right) &s.asked else &s.wrong;
        n.* += 1;
        return n.* <= if (right) @as(usize, max_asked) else max_wrong;
    }
};

const Conn = struct {
    s: *Server,
    fd: libc.fd_t,
    thread: std.Thread = undefined,
    done: std.atomic.Value(bool) = .init(false),
    mu: std.Io.Mutex = .init, // one message at a time
    stream: bool = false, // the answer is server-sent events
    lost: std.atomic.Value(bool) = .init(false),
    who: []const u8 = "",
    checked: i64 = 0, // when the key was last seen to stand

    fn run(x: *Conn) void {
        defer x.done.store(true, .release);
        defer _ = libc.close(x.fd);
        var ar: std.heap.ArenaAllocator = .init(x.s.c.env.gpa);
        var kept = false;
        defer if (!kept) ar.deinit();
        x.serve(&ar, &kept) catch {};
        _ = libc.shutdown(x.fd, libc.SHUT.WR);
        // what it still sends is read, or the system throws our answer away with it
        var b: [4096]u8 = undefined;
        for (0..64) |_| if (!x.ready(200) or libc.read(x.fd, &b, b.len) <= 0) break;
    }

    fn ready(x: *Conn, ms: i32) bool {
        var p = [1]libc.pollfd{.{ .fd = x.fd, .events = libc.POLL.IN, .revents = 0 }};
        return libc.poll(&p, 1, ms) > 0;
    }

    fn serve(x: *Conn, ar: *std.heap.ArenaAllocator, kept: *bool) !void {
        const a = ar.allocator();
        const s = x.s;
        const io = s.c.env.io;
        var got: std.ArrayList(u8) = .empty;
        const t0 = s.now();
        const end = while (true) {
            if (std.mem.indexOf(u8, got.items, "\r\n\r\n")) |i| break i;
            if (got.items.len > max_head) return x.say("431 Request Header Fields Too Large", "", "");
            if (!try x.more(a, &got, t0 + head_ms * std.time.ns_per_ms)) return;
        };
        const h = Head.read(got.items[0..end]) orelse return x.say("400 Bad Request", "", "");
        if (access.ofFd(x.fd) != s.c.peer or !h.near(s.c.peer)) return x.say("403 Forbidden", "", "Only programs of this user's own computers may come in.\n");
        const who = (if (h.key()) |k| try keyring.who(a, io, s.c.keys, k) else null) orelse return x.stranger();
        if (!std.mem.eql(u8, who.right, "mcp")) return x.stranger();
        x.who = who.id;
        if (!s.may(true)) return x.say("429 Too Many Requests", "Retry-After: 60\r\n", "");
        if (!std.mem.eql(u8, h.path, "/mcp")) return x.say("404 Not Found", "", "");
        if (!std.mem.eql(u8, h.method, "POST")) return x.say("405 Method Not Allowed", "Allow: POST\r\n", "");
        if (!std.ascii.startsWithIgnoreCase(h.get("Content-Type") orelse "", "application/json")) return x.say("415 Unsupported Media Type", "", "");
        const len = h.length() orelse return x.say("411 Length Required", "", "");
        if (len > wire.max_message) return x.say("413 Content Too Large", "", "");
        const head_text = try a.dupe(u8, got.items[0..end]);
        if (std.ascii.eqlIgnoreCase(h.get("Expect") orelse "", "100-continue")) x.put("HTTP/1.1 100 Continue\r\n\r\n");
        const t1 = s.now();
        while (got.items.len < end + 4 + len) if (!try x.more(a, &got, t1 + head_ms * std.time.ns_per_ms)) return;
        const head = Head.read(head_text).?;

        const r = switch (try wire.read(a, got.items[end + 4 ..][0..len], head.greeting())) {
            .nothing => return x.say("202 Accepted", "", ""),
            .cancel => |id| {
                s.hub.cancel(null, x.who, id);
                return x.say("202 Accepted", "", "");
            },
            .fault => |f| return x.json("400 Bad Request", try wire.fault(a, f)),
            .request => |r| r,
        };
        if (try head.differs(a, &r)) |why| return x.json("400 Bad Request", try wire.fault(a, .{ .id = r.id, .code = .header, .text = why }));
        if (try wire.direct(a, &r, tools.list)) |t| {
            const known = std.mem.indexOf(u8, t, "\"error\":{\"code\":-32601") == null;
            return x.json(if (known or r.era == .greeting) "200 OK" else "404 Not Found", t);
        }
        const ask = switch (try tools.read(a, &r)) {
            .unknown => return x.json("200 OK", try wire.fault(a, .{ .id = r.id, .code = .params, .text = "Unknown tool: there are task, look and reply." })),
            .wrong => |why| return x.json("200 OK", try wire.answer(a, &r, try report.refusal(a, why), false)),
            .ask => |k| k,
        };
        var env = s.c.env;
        env.net = .{ .who = who.id, .folders = try open.list(a, io, s.c.folders) };
        x.checked = s.now();
        const events = std.ascii.findIgnoreCase(head.get("Accept") orelse "", "text/event-stream") != null;
        const call = try s.hub.add(ar.*, r, ask, .{ .ctx = x, .send = send, .gone = gone, .beat = beat }, env) orelse
            return x.json("200 OK", try wire.answer(a, &r, try report.refusal(a, "Zinc has three tasks at once already. Ask again when one is done."), false));
        kept.* = true;
        defer s.hub.remove(call);
        if (events) {
            x.stream = true; // from here on, so that nobody waits for a first sign of life
            x.put("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-store\r\nX-Accel-Buffering: no\r\nConnection: close\r\n\r\n");
        } else call.req.progress = null; // there is no place for it
        s.hub.perform(call);
    }

    /// More of the request. False: it ended, or took too long.
    fn more(x: *Conn, a: Allocator, got: *std.ArrayList(u8), end: i64) !bool {
        while (!x.ready(100)) if (x.s.now() > end or x.s.halt.load(.acquire)) return false;
        if (x.s.now() > end) return false;
        try got.ensureUnusedCapacity(a, 16 << 10);
        const room = got.unusedCapacitySlice();
        const n = libc.read(x.fd, room.ptr, @min(room.len, 64 << 10));
        if (n <= 0) return false;
        got.items.len += @intCast(n);
        return true;
    }

    fn stranger(x: *Conn) void {
        if (!x.s.may(false)) return x.say("429 Too Many Requests", "Retry-After: 60\r\n", "");
        x.say("401 Unauthorized", "WWW-Authenticate: Bearer\r\n", "A key is needed: Authorization: Bearer zinc_...\n");
    }

    fn say(x: *Conn, status: []const u8, more_: []const u8, text: []const u8) void {
        respond(x.fd, status, more_, "text/plain", text);
    }

    fn json(x: *Conn, status: []const u8, text: []const u8) void {
        respond(x.fd, status, "", "application/json", text);
    }

    fn put(x: *Conn, s: []const u8) void {
        if (!write(x.fd, s)) x.lost.store(true, .release);
    }

    fn of(ctx: *anyopaque) *Conn {
        return @ptrCast(@alignCast(ctx));
    }

    fn send(ctx: *anyopaque, line: []const u8) void {
        const x = of(ctx);
        x.mu.lockUncancelable(x.s.c.env.io);
        defer x.mu.unlock(x.s.c.env.io);
        if (!x.stream) return x.json("200 OK", line);
        for ([_][]const u8{ "event: message\ndata: ", line, "\n\n" }) |s| x.put(s);
    }

    fn beat(ctx: *anyopaque) void {
        const x = of(ctx);
        x.mu.lockUncancelable(x.s.c.env.io);
        defer x.mu.unlock(x.s.c.env.io);
        if (x.stream) x.put(": still at work\n\n");
    }

    /// The other side hung up, its key was taken back, or this server ends.
    fn gone(ctx: *anyopaque) bool {
        const x = of(ctx);
        if (x.lost.load(.acquire) or x.s.halt.load(.acquire) or shutdown.requested()) return true;
        x.mu.lockUncancelable(x.s.c.env.io);
        defer x.mu.unlock(x.s.c.env.io);
        var b: [1]u8 = undefined;
        if (x.ready(0) and libc.recv(x.fd, &b, 1, libc.MSG.PEEK) <= 0) return true;
        const t = x.s.now();
        if (t - x.checked < 2 * std.time.ns_per_s) return false;
        x.checked = t;
        var ar: std.heap.ArenaAllocator = .init(x.s.c.env.gpa);
        defer ar.deinit();
        return !keyring.stands(ar.allocator(), x.s.c.env.io, x.s.c.keys, x.who);
    }
};

fn respond(fd: libc.fd_t, status: []const u8, headers: []const u8, kind: []const u8, text: []const u8) void {
    var b: [600]u8 = undefined;
    const h = std.fmt.bufPrint(&b, "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n{s}\r\n", .{ status, kind, text.len, headers }) catch return;
    if (write(fd, h)) _ = write(fd, text);
}

fn write(fd: libc.fd_t, s: []const u8) bool {
    var off: usize = 0;
    while (off < s.len) {
        const n = libc.write(fd, s[off..].ptr, s.len - off);
        if (n > 0) off += @intCast(n) else if (n == 0 or libc.errno(n) != .INTR) return false;
    }
    return true;
}
