//! A small HTTP server inside the chat process, on its own thread, so another screen (the
//! web page at /remote) can follow and steer a running chat. It listens on loopback, this
//! machine's Tailscale IPv4 and its private LAN IPv4s only: never 0.0.0.0, never a public address.
//! Sign-in is an authenticator code (remote_auth.zig); after it the token travels as a cookie.
//! The chat itself is behind `Chat`, so this file knows no terminal: tests drive a double.
//!
//! Routes: GET / and /remote (the web page, from the embedded UI bundle; its assets too),
//! POST /remote/login {code}; GET /remote/state; GET /remote/snapshot (the state, plus the
//! events still kept, for a screen that joins late); GET /remote/events?after=N (SSE);
//! POST /remote/message {text}; POST /remote/stop; POST /remote/answer {gen,answers};
//! POST /remote/logout; GET+POST /remote/transcribe (speech to text, asr.zig). Everything but login and the page itself needs the cookie. Nothing
//! here may block or crash the chat: every thread is detached and capped, every error is
//! caught, and stop() revokes all tokens and closes all connections before returning (bounded).
const std = @import("std");
const builtin = @import("builtin");
const libc = @import("../../../operating_systems/pc.zig").c;
const sys_os = @import("../../../operating_systems/os.zig");
const access = @import("../../../server/access/access.zig");
const events = @import("../events.zig");
const remote_auth = @import("remote_auth.zig");
const panel = @import("../screen/panel.zig");
const files = @import("../typing/files.zig");
const static_ui = @import("../../../server/web_page/static_ui.zig");
const ui_embed = @import("../../../server/web_page/ui_embed.zig");
const loop = @import("../loop.zig");
const asr = @import("../../../server/asr.zig");
const Auth = remote_auth.Auth;
const Allocator = std.mem.Allocator;

pub const cookie_name = "zinc-remote";
const max_head = 16 << 10; // request line and headers
const max_body = 64 << 10; // one JSON body: a line, a code, a few answers
const max_conns = 16; // connection threads at once
const max_sse = 4; // of those, waiting on events
const read_ms: i64 = 10_000; // a request (head, then body) must arrive within this
const sse_ping_ms: i64 = 15_000;
const max_listeners = 8;

/// The chat, as this server needs it. Calls come from connection threads; the real ones
/// (loop.zig) lock the composer's dock themselves.
pub const Chat = struct {
    ctx: *anyopaque,
    push: *const fn (ctx: *anyopaque, text: []const u8) anyerror!bool,
    stop: *const fn (ctx: *anyopaque) void,
    answer: *const fn (ctx: *anyopaque, gen: u64, answers: []const []const u8) anyerror!bool,
    state: *const fn (ctx: *anyopaque, arena: Allocator) anyerror!State,
};

pub const Standing = struct { gen: u64, questions: []const panel.Question };
/// `project` is the project folder's name (not its path), `branch` the branch standing on it.
pub const State = struct { busy: bool, standing: ?Standing = null, project: []const u8 = "", branch: []const u8 = "" };

/// The real chat (loop.zig) behind `Chat`; its standing questions are a copy that holds no
/// typed words, secret or not (loop.zig `standing`).
pub fn forComposer(b: *loop.Composer) Chat {
    return .{ .ctx = b, .push = pushComposer, .stop = stopComposer, .answer = answerComposer, .state = stateComposer };
}

fn composer(ctx: *anyopaque) *loop.Composer {
    return @ptrCast(@alignCast(ctx));
}

fn pushComposer(ctx: *anyopaque, text: []const u8) anyerror!bool {
    return composer(ctx).remotePush(text);
}

fn stopComposer(ctx: *anyopaque) void {
    composer(ctx).remoteStop();
}

fn answerComposer(ctx: *anyopaque, gen: u64, answers: []const []const u8) anyerror!bool {
    return composer(ctx).remoteAnswer(gen, answers);
}

fn stateComposer(ctx: *anyopaque, arena: Allocator) anyerror!State {
    const b = composer(ctx);
    var root: []const u8 = "";
    b.dock.lock();
    const busy = b.busy;
    if (b.c.coder) |k| root = arena.dupe(u8, k.project.root) catch ""; // copied under the lock; the branch is read below, outside it
    b.dock.unlock();
    const st = try b.standing(arena); // locks the dock itself
    var bb: [256]u8 = undefined;
    return .{
        .busy = busy,
        .standing = if (st) |s| .{ .gen = s.gen, .questions = s.questions } else null,
        .project = if (root.len > 0) std.fs.path.basename(root) else "",
        .branch = if (root.len > 0) arena.dupe(u8, files.branch(b.c.io, root, &bb)) catch "" else "",
    };
}

pub const Config = struct {
    gpa: Allocator,
    io: std.Io,
    auth: *Auth,
    log: *events.Log,
    chat: Chat,
    port: u16 = 0, // 0: an ephemeral port, read back into Server.port
    home: []const u8 = "", // whose data folder the lockout state is saved in ("": ephemeral, as zn host's children: save nothing)
    addrs: ?[]const [4]u8 = null, // null: loopback, Tailscale, private LAN (tests pass loopback)
    ui: *const ui_embed.Bundle = &ui_embed.embedded, // the page at / and /remote (tests pass the test bundle)
};

pub const Server = struct {
    cfg: Config,
    listeners: []libc.fd_t,
    bound: [][4]u8, // the address of each listener, in order
    port: u16,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    stopped: std.atomic.Value(bool) = .init(false),
    open: std.atomic.Value(usize) = .init(0), // connection threads running
    streaming: std.atomic.Value(usize) = .init(0), // of those, on /remote/events
    mu: std.Io.Mutex = .init, // guards `fds`
    fds: std.ArrayList(libc.fd_t) = .empty, // live connection sockets, so stop() can close them
    auth_mu: std.Io.Mutex = .init, // Auth has no lock of its own

    /// Bind every listener, then accept on its own thread. The loopback listener must bind;
    /// a Tailscale or LAN address that fails (gone, taken) is skipped, as access.zig skips.
    pub fn start(cfg: Config) !*Server {
        const a = cfg.gpa;
        const s = try a.create(Server);
        errdefer a.destroy(s);
        s.* = .{ .cfg = cfg, .listeners = &.{}, .bound = &.{}, .port = 0 };
        var want: [max_listeners][4]u8 = undefined;
        var n_want: usize = 0;
        if (cfg.addrs) |addrs| {
            for (addrs[0..@min(addrs.len, max_listeners)]) |ad| {
                want[n_want] = ad;
                n_want += 1;
            }
        } else {
            access.learnName(); // the MagicDNS name, for gateOk
            const found = try discover(a);
            defer a.free(found);
            for (found) |ad| {
                want[n_want] = ad;
                n_want += 1;
            }
        }
        if (n_want == 0) return error.NoBindAddress;
        var fds: [max_listeners]libc.fd_t = undefined;
        var ads: [max_listeners][4]u8 = undefined;
        var n: usize = 0;
        var port = cfg.port;
        for (want[0..n_want], 0..) |ad, i| {
            const fd = listenOn(ad, port) orelse {
                if (i == 0) return error.BindFailed;
                continue; // a later address failing takes nothing else with it
            };
            if (i == 0 and port == 0) port = boundPort(fd);
            fds[n] = fd;
            ads[n] = ad;
            n += 1;
        }
        errdefer {
            for (fds[0..n]) |fd| _ = libc.close(fd);
        }
        s.listeners = try a.dupe(libc.fd_t, fds[0..n]);
        errdefer a.free(s.listeners);
        s.bound = try a.dupe([4]u8, ads[0..n]);
        errdefer a.free(s.bound);
        s.port = port;
        s.thread = std.Thread.spawn(.{}, acceptLoop, .{s}) catch return error.ThreadFailed;
        return s;
    }

    /// A restart's listeners, already bound at this port: accept on them as before.
    /// The sockets stay the caller's until the accept loop ends, as in `start`.
    pub fn adopt(cfg: Config, listeners: []libc.fd_t, bound: [][4]u8, port: u16) !*Server {
        const s = try cfg.gpa.create(Server);
        errdefer cfg.gpa.destroy(s);
        s.* = .{ .cfg = cfg, .listeners = listeners, .bound = bound, .port = port };
        s.thread = std.Thread.spawn(.{}, acceptLoop, .{s}) catch return error.ThreadFailed;
        return s;
    }

    /// Revoke every token, close every connection, end the accept thread. Bounded: a
    /// connection thread that will not end within two seconds is left detached on a socket
    /// already shut down, never waited on forever. Safe to call twice.
    pub fn stop(s: *Server) void {
        if (s.stopped.swap(true, .acq_rel)) return;
        s.stopping.store(true, .release);
        s.revokeAll();
        s.mu.lockUncancelable(s.cfg.io);
        for (s.fds.items) |fd| _ = libc.shutdown(fd, libc.SHUT.RDWR);
        s.mu.unlock(s.cfg.io);
        if (s.thread) |t| t.join();
        s.thread = null;
        const end = monoMs(s.cfg.io) + 2000;
        while (s.open.load(.acquire) > 0 and monoMs(s.cfg.io) < end)
            std.Io.sleep(s.cfg.io, .fromMilliseconds(10), .awake) catch {};
    }

    pub fn deinit(s: *Server) void {
        s.stop();
        if (s.open.load(.acquire) > 0) return; // kept, not freed under a thread that did not end
        const a = s.cfg.gpa;
        a.free(s.listeners);
        a.free(s.bound);
        s.fds.deinit(a);
        a.destroy(s);
    }

    fn acceptLoop(s: *Server) void {
        // the listeners are closed here, when the loop ends
        defer {
            for (s.listeners) |fd| _ = libc.close(fd);
        }
        while (!s.stopping.load(.acquire)) {
            var p: [max_listeners]libc.pollfd = undefined;
            for (s.listeners, 0..) |fd, i| p[i] = .{ .fd = fd, .events = libc.POLL.IN, .revents = 0 };
            if (libc.poll(&p, s.listeners.len, 100) <= 0) continue;
            for (s.listeners, 0..) |lfd, i| {
                if (p[i].revents & @as(i16, libc.POLL.IN) == 0) continue;
                const fd = libc.accept(lfd, null, null);
                if (fd < 0) continue;
                _ = libc.fcntl(fd, libc.F.SETFD, @as(c_int, libc.FD_CLOEXEC));
                const tv: libc.timeval = .{ .sec = 20, .usec = 0 }; // one that does not read holds nobody up for long
                _ = libc.setsockopt(fd, libc.SOL.SOCKET, libc.SO.SNDTIMEO, &tv, @sizeOf(libc.timeval));
                if (peerKind(fd) == null) { // not loopback, private LAN or Tailscale: a peer we never bind for
                    _ = libc.close(fd);
                    continue;
                }
                if (s.open.fetchAdd(1, .acq_rel) >= max_conns) {
                    _ = s.open.fetchSub(1, .acq_rel);
                    respond(fd, "503 Service Unavailable", "Retry-After: 1\r\n", "{\"error\":\"too many connections\"}");
                    _ = libc.close(fd);
                    continue;
                }
                s.mu.lockUncancelable(s.cfg.io);
                s.fds.append(s.cfg.gpa, fd) catch {};
                s.mu.unlock(s.cfg.io);
                if (std.Thread.spawn(.{}, Conn.run, .{ s, fd })) |t| {
                    t.detach();
                } else |_| {
                    s.unregister(fd);
                    _ = s.open.fetchSub(1, .acq_rel);
                    respond(fd, "503 Service Unavailable", "Retry-After: 1\r\n", "{\"error\":\"no thread for this connection\"}");
                    _ = libc.close(fd);
                }
            }
        }
    }

    fn unregister(s: *Server, fd: libc.fd_t) void {
        s.mu.lockUncancelable(s.cfg.io);
        defer s.mu.unlock(s.cfg.io);
        if (std.mem.indexOfScalar(libc.fd_t, s.fds.items, fd)) |i| _ = s.fds.swapRemove(i);
    }

    fn revokeAll(s: *Server) void {
        s.auth_mu.lockUncancelable(s.cfg.io);
        defer s.auth_mu.unlock(s.cfg.io);
        s.cfg.auth.revokeAll();
    }

    fn tokenOk(s: *Server, head: []const u8) bool {
        const token = cookieToken(head) orelse return false;
        if (token.len != 64) return false;
        s.auth_mu.lockUncancelable(s.cfg.io);
        defer s.auth_mu.unlock(s.cfg.io);
        return s.cfg.auth.checkToken(token, nowS(s.cfg.io));
    }

    fn seqNow(s: *Server) u64 {
        const l = s.cfg.log;
        l.mu.lockUncancelable(s.cfg.io);
        defer l.mu.unlock(s.cfg.io);
        return l.last;
    }

    fn logShut(s: *Server) bool {
        const l = s.cfg.log;
        l.mu.lockUncancelable(s.cfg.io);
        defer l.mu.unlock(s.cfg.io);
        return l.shut;
    }
};

const Conn = struct {
    fn run(s: *Server, fd: libc.fd_t) void {
        defer _ = s.open.fetchSub(1, .acq_rel);
        defer s.unregister(fd);
        defer _ = libc.close(fd);
        serve(s, fd) catch {};
        // answered: half-close our side, and take what it still sends, or the system throws
        // the answer away with it unread (http.zig's refuse pattern, bounded tighter)
        _ = libc.shutdown(fd, libc.SHUT.WR);
        var b: [4096]u8 = undefined;
        var got: usize = 0;
        const end = monoMs(s.cfg.io) + 1000;
        while (got < 1 << 20 and !s.stopping.load(.acquire)) {
            var p = [_]libc.pollfd{.{ .fd = fd, .events = libc.POLL.IN, .revents = 0 }};
            const left = end - monoMs(s.cfg.io);
            if (left <= 0 or libc.poll(&p, p.len, @intCast(@min(left, 100))) <= 0) {
                if (left <= 0) break;
                continue;
            }
            const n = libc.read(fd, &b, b.len);
            if (n <= 0) break;
            got += @intCast(n);
        }
    }
};

fn serve(s: *Server, fd: libc.fd_t) !void {
    const io = s.cfg.io;
    var a_arena = std.heap.ArenaAllocator.init(s.cfg.gpa);
    defer a_arena.deinit();
    const a = a_arena.allocator();
    const tv: libc.timeval = .{ .sec = 20, .usec = 0 };
    _ = libc.setsockopt(fd, libc.SOL.SOCKET, libc.SO.RCVTIMEO, &tv, @sizeOf(libc.timeval));

    var buf: std.ArrayList(u8) = .empty;
    const head_end: usize = blk: {
        const deadline = monoMs(io) + read_ms;
        while (true) {
            if (std.mem.indexOf(u8, buf.items, "\r\n\r\n")) |i| break :blk i + 4;
            if (buf.items.len > max_head) {
                respond(fd, "431 Request Header Fields Too Large", "", "{\"error\":\"headers too large\"}");
                return;
            }
            if (!more(s, fd, a, &buf, deadline)) {
                if (buf.items.len > 0) respond(fd, "400 Bad Request", "", "{\"error\":\"request incomplete\"}");
                return;
            }
        }
    };
    const head = buf.items[0..head_end];
    if (head_end > max_head) return respond(fd, "431 Request Header Fields Too Large", "", "{\"error\":\"headers too large\"}");
    const line_end = std.mem.indexOfScalar(u8, head, '\r') orelse return respond(fd, "400 Bad Request", "", "{\"error\":\"bad request line\"}");
    var parts = std.mem.splitScalar(u8, head[0..line_end], ' ');
    const method = parts.next() orelse return respond(fd, "400 Bad Request", "", "{\"error\":\"bad request line\"}");
    const target = parts.next() orelse return respond(fd, "400 Bad Request", "", "{\"error\":\"bad request line\"}");
    const version = parts.next() orelse return respond(fd, "400 Bad Request", "", "{\"error\":\"bad request line\"}");
    if (!std.mem.startsWith(u8, version, "HTTP/")) return respond(fd, "400 Bad Request", "", "{\"error\":\"bad request line\"}");
    const path = target[0..(std.mem.indexOfScalar(u8, target, '?') orelse target.len)];
    const query = if (std.mem.indexOfScalar(u8, target, '?')) |q| target[q + 1 ..] else "";

    // who may ask is decided on the request line and headers alone (access.zig, http.zig):
    // a refused peer's body is never read
    if (hdr(head, "Transfer-Encoding") != null) return respond(fd, "411 Length Required", "", "{\"error\":\"send Content-Length, not Transfer-Encoding\"}");
    if (!gateOk(s, head)) return respond(fd, "403 Forbidden", "", "{\"error\":\"forbidden\"}");
    const cl = parseContentLength(head) catch |e| return respond(fd, if (e == error.TooLarge) "413 Content Too Large" else "400 Bad Request", "", if (e == error.TooLarge) "{\"error\":\"body too large\"}" else "{\"error\":\"invalid Content-Length\"}");
    // a recording is the one body here that is not a line of JSON (asr.zig's own limit)
    const is_asr = std.mem.eql(u8, path, "/remote/transcribe");
    if (cl > @as(usize, if (is_asr) asr.max_audio else max_body)) return respond(fd, "413 Content Too Large", "", "{\"error\":\"body too large\"}");

    // the page and its assets: no cookie yet (sign-in happens in it), but the gate above stands
    if (std.mem.eql(u8, method, "GET")) if (pageEntry(s, target)) |e| return servePage(fd, a, head, e);

    const is_login = std.mem.eql(u8, method, "POST") and std.mem.eql(u8, path, "/remote/login");
    if (!is_login and !s.tokenOk(head)) return respond(fd, "401 Unauthorized", "", "{\"error\":\"unauthorized\"}");

    const routed = (std.mem.eql(u8, method, "POST") and (std.mem.eql(u8, path, "/remote/login") or std.mem.eql(u8, path, "/remote/message") or std.mem.eql(u8, path, "/remote/stop") or std.mem.eql(u8, path, "/remote/answer") or std.mem.eql(u8, path, "/remote/logout") or is_asr)) or
        (std.mem.eql(u8, method, "GET") and (std.mem.eql(u8, path, "/remote/state") or std.mem.eql(u8, path, "/remote/snapshot") or std.mem.eql(u8, path, "/remote/events") or is_asr));
    if (!routed) return respond(fd, "404 Not Found", "", "{\"error\":\"not found\"}");

    const post = std.mem.eql(u8, method, "POST");
    if (!post and cl != 0) return respond(fd, "400 Bad Request", "", "{\"error\":\"a GET has no body here\"}");
    if (post and cl > 0 and !is_asr) {
        const ct = hdr(head, "Content-Type") orelse "";
        if (!std.ascii.startsWithIgnoreCase(ct, "application/json"))
            return respond(fd, "415 Unsupported Media Type", "", "{\"error\":\"application/json only\"}");
    }
    const body: []const u8 = if (cl == 0) "" else (bodyOf(s, fd, a, &buf, head, head_end, cl) orelse return respond(fd, "400 Bad Request", "", "{\"error\":\"request incomplete\"}"));

    if (std.mem.eql(u8, path, "/remote/login")) return login(s, fd, a, body);
    if (std.mem.eql(u8, path, "/remote/logout")) {
        s.revokeAll(); // Auth holds sessions only: this signs every screen out
        var extra: [256]u8 = undefined;
        const clear = std.fmt.bufPrint(&extra, "Set-Cookie: {s}=; HttpOnly; SameSite=Strict; Path=/; Max-Age=0\r\n", .{cookie_name}) catch "";
        return respond(fd, "200 OK", clear, "{\"ok\":true}");
    }
    if (is_asr) {
        const r = (asr.handle(a, io, method, hdr(head, "Content-Type"), body) catch return respond(fd, "500 Internal Server Error", "", "{\"error\":\"internal\"}")) orelse return respond(fd, "404 Not Found", "", "{\"error\":\"not found\"}");
        return respond(fd, r.status, "", r.body);
    }
    if (std.mem.eql(u8, path, "/remote/state")) return stateRoute(s, fd, a);
    if (std.mem.eql(u8, path, "/remote/snapshot")) return snapshotRoute(s, fd, a);
    if (std.mem.eql(u8, path, "/remote/events")) return eventsRoute(s, fd, head, query);
    if (std.mem.eql(u8, path, "/remote/message")) {
        const Msg = struct { text: []const u8 };
        const v = std.json.parseFromSliceLeaky(Msg, a, body, .{ .ignore_unknown_fields = true }) catch return respond(fd, "400 Bad Request", "", "{\"error\":\"bad body\"}");
        const ok = s.cfg.chat.push(s.cfg.chat.ctx, v.text) catch return respond(fd, "500 Internal Server Error", "", "{\"error\":\"internal\"}");
        return respond(fd, if (ok) "202 Accepted" else "400 Bad Request", "", if (ok) "{\"ok\":true}" else "{\"error\":\"refused\",\"message\":\"empty, or starting with / or !, it is not queued from here\"}");
    }
    if (std.mem.eql(u8, path, "/remote/stop")) {
        s.cfg.chat.stop(s.cfg.chat.ctx);
        return respond(fd, "200 OK", "", "{\"ok\":true}");
    }
    // /remote/answer
    const Ans = struct { gen: u64, answers: []const []const u8 };
    const v = std.json.parseFromSliceLeaky(Ans, a, body, .{ .ignore_unknown_fields = true }) catch return respond(fd, "400 Bad Request", "", "{\"error\":\"bad body\"}");
    const ok = s.cfg.chat.answer(s.cfg.chat.ctx, v.gen, v.answers) catch return respond(fd, "500 Internal Server Error", "", "{\"error\":\"internal\"}");
    // any refusal is told as stale: nothing stands with that generation any more, or the
    // answers did not fit the one that does; either way the screen should re-read state
    return respond(fd, if (ok) "200 OK" else "409 Conflict", "", if (ok) "{\"ok\":true}" else "{\"error\":\"stale\"}");
}

fn login(s: *Server, fd: libc.fd_t, a: Allocator, body: []const u8) void {
    const Login = struct { code: []const u8 };
    const v = std.json.parseFromSliceLeaky(Login, a, body, .{ .ignore_unknown_fields = true }) catch return respond(fd, "400 Bad Request", "", "{\"error\":\"bad body\"}");
    s.auth_mu.lockUncancelable(s.cfg.io);
    const tok = s.cfg.auth.verify(s.cfg.io, v.code, nowS(s.cfg.io)) catch {
        if (s.cfg.home.len > 0 and s.cfg.auth.dirty) s.cfg.auth.saveState(s.cfg.gpa, s.cfg.io, s.cfg.home) catch {};
        s.auth_mu.unlock(s.cfg.io); // never held across a socket write (the save above is to a file, not the socket)
        return respond(fd, "500 Internal Server Error", "", "{\"error\":\"internal\"}");
    };
    if (s.cfg.home.len > 0 and s.cfg.auth.dirty) s.cfg.auth.saveState(s.cfg.gpa, s.cfg.io, s.cfg.home) catch {}; // a restart keeps the lock and the used step
    s.auth_mu.unlock(s.cfg.io);
    const token = tok orelse return respond(fd, "401 Unauthorized", "", "{\"error\":\"bad code\"}"); // wrong, used, or locked out: one answer
    var extra: [256]u8 = undefined;
    const cookie = std.fmt.bufPrint(&extra, "Set-Cookie: {s}={s}; HttpOnly; SameSite=Strict; Path=/; Max-Age={d}\r\n", .{ cookie_name, token[0..], remote_auth.token_ttl_s }) catch return;
    respond(fd, "200 OK", cookie, "{\"ok\":true}");
}

fn stateRoute(s: *Server, fd: libc.fd_t, a: Allocator) void {
    const st = s.cfg.chat.state(s.cfg.chat.ctx, a) catch return respond(fd, "500 Internal Server Error", "", "{\"error\":\"internal\"}");
    var w: std.Io.Writer.Allocating = .init(a);
    w.writer.print("{{\"seq\":{d},", .{s.seqNow()}) catch return respond(fd, "500 Internal Server Error", "", "{\"error\":\"internal\"}");
    writeState(&w.writer, st) catch return;
    w.writer.writeAll("}") catch return;
    const body = w.toOwnedSlice() catch return respond(fd, "500 Internal Server Error", "", "{\"error\":\"internal\"}");
    respond(fd, "200 OK", "", body);
}

/// `busy`, `project`, `branch`, `standing` as JSON fields (no braces): state and snapshot share them.
fn writeState(w: *std.Io.Writer, st: State) !void {
    try w.print("\"busy\":{s},\"project\":", .{if (st.busy) "true" else "false"});
    try std.json.Stringify.value(st.project, .{}, w);
    try w.writeAll(",\"branch\":");
    try std.json.Stringify.value(st.branch, .{}, w);
    try w.writeAll(",\"standing\":");
    if (st.standing) |stand| {
        try w.print("{{\"gen\":{d},\"questions\":", .{stand.gen});
        try std.json.Stringify.value(stand.questions, .{}, w);
        try w.writeAll("}");
    } else try w.writeAll("null");
}

/// The state, plus the events still kept (each a whole event object): a screen that joins
/// late, or missed some, renders these, then follows `/remote/events?after=seq`.
fn snapshotRoute(s: *Server, fd: libc.fd_t, a: Allocator) void {
    const st = s.cfg.chat.state(s.cfg.chat.ctx, a) catch return respond(fd, "500 Internal Server Error", "", "{\"error\":\"internal\"}");
    const kept = s.cfg.log.snapshot(a) catch return respond(fd, "500 Internal Server Error", "", "{\"error\":\"internal\"}");
    var w: std.Io.Writer.Allocating = .init(a);
    w.writer.print("{{\"seq\":{d},", .{kept.seq}) catch return;
    writeState(&w.writer, st) catch return;
    w.writer.writeAll(",\"events\":[") catch return;
    for (kept.events, 0..) |e, i| {
        if (i > 0) w.writer.writeByte(',') catch return;
        w.writer.writeAll(e.data) catch return;
    }
    w.writer.writeAll("]}") catch return;
    const body = w.toOwnedSlice() catch return respond(fd, "500 Internal Server Error", "", "{\"error\":\"internal\"}");
    respond(fd, "200 OK", "", body);
}

/// The bundle entry a GET target names: an asset, the index at `/`, or the index at `/remote`.
/// Null: no such entry (the API routes and unknown assets fall through to the cookie check).
fn pageEntry(s: *Server, target: []const u8) ?*const ui_embed.Entry {
    var buf: [4096]u8 = undefined;
    const rel = static_ui.path(target, &buf) catch return null;
    if (s.cfg.ui.get(rel)) |e| return e;
    if (std.mem.eql(u8, std.mem.trimEnd(u8, rel, "/"), "remote")) return s.cfg.ui.get("index.html");
    return null;
}

/// One bundle file, as serve_files.zig sends embedded ones: stored gzip when the client takes
/// it, else inflated; the index whole, so its Content-Security-Policy can hash its own scripts.
fn servePage(fd: libc.fd_t, a: Allocator, head: []const u8, e: *const ui_embed.Entry) void {
    const gz = e.gzipped and ui_embed.acceptsGzip(head);
    const html: ?[]u8 = if (std.mem.eql(u8, e.path, "index.html")) ui_embed.plain(e, a) catch return else null;
    var guard_buf: [static_ui.headers_max]u8 = undefined;
    var hb: [static_ui.headers_max + 1024]u8 = undefined;
    const h = std.fmt.bufPrint(&hb, "HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\n{s}{s}{s}{s}Connection: close\r\n\r\n", .{
        e.mime,
        if (gz) e.bytes.len else e.size,
        if (gz) "Content-Encoding: gzip\r\n" else "",
        if (e.gzipped) "Vary: Accept-Encoding\r\n" else "",
        static_ui.headersFor(&guard_buf, e.path, html),
        static_ui.cacheControl(e.path),
    }) catch return;
    if (!put(fd, h)) return;
    if (gz or !e.gzipped) {
        _ = put(fd, e.bytes);
        return;
    }
    var z: ui_embed.Inflater = undefined;
    z.init(e.bytes);
    var buf: [16 << 10]u8 = undefined;
    while (true) {
        const n = z.read(&buf) catch return;
        if (n == 0) return;
        if (!put(fd, buf[0..n])) return;
    }
}

fn eventsRoute(s: *Server, fd: libc.fd_t, head: []const u8, query: []const u8) void {
    var after: u64 = 0;
    var qs = std.mem.splitScalar(u8, query, '&');
    while (qs.next()) |kv| {
        if (!std.mem.startsWith(u8, kv, "after=")) continue;
        const v = kv["after=".len..];
        if (v.len == 0) return respond(fd, "400 Bad Request", "", "{\"error\":\"bad after\"}");
        for (v) |c| if (!std.ascii.isDigit(c)) return respond(fd, "400 Bad Request", "", "{\"error\":\"bad after\"}");
        after = std.fmt.parseInt(u64, v, 10) catch return respond(fd, "400 Bad Request", "", "{\"error\":\"bad after\"}");
    }
    if (s.streaming.fetchAdd(1, .acq_rel) >= max_sse) {
        _ = s.streaming.fetchSub(1, .acq_rel);
        return respond(fd, "503 Service Unavailable", "Retry-After: 1\r\n", "{\"error\":\"too many event streams\"}");
    }
    defer _ = s.streaming.fetchSub(1, .acq_rel);
    if (!put(fd, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n")) return;
    var r: events.Reader = .{ .log = s.cfg.log, .after = after };
    var pinged = monoMs(s.cfg.io);
    // signing out, or a token running out, ends a stream already open too
    while (!s.stopping.load(.acquire) and s.tokenOk(head)) {
        // one event on its own arena: a stream that runs for days must not grow this
        // request's arena by every token the chat prints
        var sent = false;
        {
            var ear: std.heap.ArenaAllocator = .init(s.cfg.gpa);
            defer ear.deinit();
            const ev = r.next(ear.allocator(), false) catch |e| {
                if (e == error.Missed) _ = put(fd, "event: missed\ndata: {\"type\":\"zinc.missed\"}\n\n");
                return;
            };
            if (ev) |e| {
                var line: [40]u8 = undefined;
                const id = std.fmt.bufPrint(&line, "id: {d}\ndata: ", .{e.seq}) catch return;
                if (!put(fd, id) or !put(fd, e.data) or !put(fd, "\n\n")) return;
                sent = true;
            }
        }
        if (sent) {
            pinged = monoMs(s.cfg.io);
            continue;
        }
        // nothing new: checked in short sleeps, so stop() and a closed log end the stream
        // promptly without ever blocking inside Reader.next(wait)
        if (monoMs(s.cfg.io) - pinged >= sse_ping_ms) {
            if (s.logShut()) return;
            if (!put(fd, ": keep-alive\n\n")) return;
            pinged = monoMs(s.cfg.io);
        }
        std.Io.sleep(s.cfg.io, .fromMilliseconds(25), .awake) catch {};
    }
}

/// The rest of the body (what the head read already holds counts). Null: incomplete by the
/// deadline, or the peer went away.
fn bodyOf(s: *Server, fd: libc.fd_t, a: Allocator, buf: *std.ArrayList(u8), head: []const u8, head_end: usize, cl: usize) ?[]const u8 {
    if (std.ascii.eqlIgnoreCase(hdr(head, "Expect") orelse "", "100-continue")) _ = put(fd, "HTTP/1.1 100 Continue\r\n\r\n");
    const deadline = monoMs(s.cfg.io) + read_ms;
    while (buf.items.len < head_end + cl) if (!more(s, fd, a, buf, deadline)) return null;
    return buf.items[head_end..][0..cl];
}

/// More of the request. False: it ended, the deadline passed, or this server is stopping.
fn more(s: *Server, fd: libc.fd_t, a: Allocator, buf: *std.ArrayList(u8), deadline_ms: i64) bool {
    // the deadline stands however the bytes arrive: a peer dripping a byte at a time
    // (each poll waking on data) must not hold the connection past it
    while (!s.stopping.load(.acquire)) {
        if (monoMs(s.cfg.io) >= deadline_ms) return false;
        var p = [_]libc.pollfd{.{ .fd = fd, .events = libc.POLL.IN, .revents = 0 }};
        if (libc.poll(&p, p.len, 100) > 0) break;
    }
    if (s.stopping.load(.acquire)) return false;
    if (monoMs(s.cfg.io) >= deadline_ms) return false;
    buf.ensureUnusedCapacity(a, 8192) catch return false;
    const room = buf.unusedCapacitySlice();
    const n = libc.read(fd, room.ptr, room.len);
    if (n <= 0) return false;
    buf.items.len += @intCast(n);
    return true;
}

/// access.zig's checks, for this server's peers and addresses: no forwarded/proxy headers,
/// exactly one Host that is loopback, a bound address, this machine's Tailscale address or
/// its MagicDNS name, no foreign Origin, and no cross-site fetch. Stricter than access.zig
/// in one place: cross-site is refused on every route here, there being no UI file to open.
fn gateOk(s: *Server, head: []const u8) bool {
    // effective() only inspects headers (a stand-in peer says whether any forwarded one stands)
    if (access.effective(.loopback, head) == .other) return false;
    var hosts: usize = 0;
    var origins: usize = 0;
    var host: []const u8 = "";
    var origin: ?[]const u8 = null;
    var it = hdrs(head);
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "Host")) {
            hosts += 1;
            host = h.val;
            if (!hostOkBound(s.bound, h.val)) return false;
        } else if (std.ascii.eqlIgnoreCase(h.name, "Origin")) {
            origins += 1;
            const rest = if (std.mem.startsWith(u8, h.val, "http://")) h.val[7..] else if (std.mem.startsWith(u8, h.val, "https://")) h.val[8..] else return false;
            origin = rest;
        } else if (std.ascii.eqlIgnoreCase(h.name, "Sec-Fetch-Site")) {
            if (!std.mem.eql(u8, h.val, "same-origin") and !std.mem.eql(u8, h.val, "none")) return false;
        }
    }
    if (origin) |o| {
        if (!std.ascii.eqlIgnoreCase(o, host) and !(loopName(o) and loopName(host) and std.mem.eql(u8, portOf(o), portOf(host)))) return false;
    }
    return hosts == 1 and origins <= 1;
}

fn hostOkBound(bound: []const [4]u8, val: []const u8) bool {
    // localhost, 127.0.0.1, [::1], this machine's Tailscale address (access.zig)
    if (access.hostOk(.loopback, val)) return true;
    // its MagicDNS name, for Tailscale peers (access.zig, own_name learned at serve start)
    if (access.hostOk(.tailscale, val)) return true;
    // a bound address literal: loopback above, Tailscale above, so what is left is a LAN one
    const h = hostPart(val) orelse return false;
    const a = access.parse4(h) orelse return false;
    for (bound) |b| if (std.meta.eql(a, b)) return true;
    return false;
}

/// The host of a host[:port], port checked as access.zig checks it; null: a bad port.
fn hostPart(val: []const u8) ?[]const u8 {
    var host = val;
    if (std.mem.lastIndexOfScalar(u8, val, ':')) |c| if (!std.mem.endsWith(u8, val, "]")) {
        host = val[0..c];
        const p = val[c + 1 ..];
        if (p.len == 0 or p.len > 5) return null;
        for (p) |ch| if (!std.ascii.isDigit(ch)) return null;
        const n = std.fmt.parseInt(u32, p, 10) catch return null;
        if (n < 1 or n > 65535) return null;
    };
    return host;
}

fn loopName(v: []const u8) bool {
    const h = hostPart(v) orelse return false;
    return std.ascii.eqlIgnoreCase(h, "localhost") or std.mem.eql(u8, h, "127.0.0.1") or std.mem.eql(u8, h, "[::1]");
}

fn portOf(v: []const u8) []const u8 {
    const c = std.mem.lastIndexOfScalar(u8, v, ':') orelse return "";
    return if (std.mem.endsWith(u8, v, "]")) "" else v[c + 1 ..];
}

const PeerKind = enum { loopback, tailscale, lan };

/// Loopback and (only when it reached this machine's Tailscale address) Tailscale, by
/// access.zig; a private LAN peer besides; anything else, null. A 100.64/10 source that is
/// not Tailscale's never reaches the Tailscale answer, and is not private LAN either.
fn peerKind(fd: libc.fd_t) ?PeerKind {
    const p = access.ofFd(fd);
    if (p == .loopback) return .loopback;
    if (p == .tailscale or p == .owner) return .tailscale; // .owner: this computer by its Tailscale address
    const a16 = access.addrOfFd(fd);
    const mapped = std.mem.eql(u8, a16[0..12], &[12]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff });
    if (!mapped) return null;
    return if (privateLan(a16[12..16].*)) .lan else null;
}

/// 10/8, 172.16/12, 192.168/16: the private LAN ranges, and no other address is bound for them.
fn privateLan(a: [4]u8) bool {
    return a[0] == 10 or (a[0] == 172 and a[1] >= 16 and a[1] <= 31) or (a[0] == 192 and a[1] == 168);
}

/// Loopback first (the port is chosen there), then Tailscale, then each private LAN address.
fn discover(a: Allocator) ![][4]u8 {
    var out: std.ArrayList([4]u8) = .empty;
    errdefer out.deinit(a);
    try out.append(a, .{ 127, 0, 0, 1 });
    if (access.tailscaleAddr()) |ts| try appendOnce(a, &out, ts);
    if (comptime builtin.os.tag != .windows) lanAddrs(a, &out) catch {};
    return out.toOwnedSlice(a);
}

fn appendOnce(a: Allocator, out: *std.ArrayList([4]u8), ad: [4]u8) !void {
    for (out.items) |x| if (std.meta.eql(x, ad)) return;
    if (out.items.len < max_listeners) try out.append(a, ad);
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

fn lanAddrs(a: Allocator, out: *std.ArrayList([4]u8)) !void {
    var list: ?*IfAddrs = null;
    if (getifaddrs(&list) != 0) return;
    defer if (list) |l| freeifaddrs(l);
    var p = list;
    while (p) |e| : (p = e.next) {
        const sa = e.addr orelse continue;
        if (sa.family != libc.AF.INET) continue;
        const ad: [4]u8 = @bitCast(@as(*const libc.sockaddr.in, @ptrCast(@alignCast(sa))).addr);
        if (privateLan(ad)) try appendOnce(a, out, ad);
    }
}

fn listenOn(host: [4]u8, port: u16) ?libc.fd_t {
    const sock = sys_os.tcpSocket();
    if (sock < 0) return null;
    errdefer _ = libc.close(sock);
    var one: c_int = 1;
    _ = libc.setsockopt(sock, libc.SOL.SOCKET, libc.SO.REUSEADDR, &one, @sizeOf(c_int));
    var addr: libc.sockaddr.in = .{ .family = libc.AF.INET, .port = std.mem.nativeToBig(u16, port), .addr = @bitCast(host) };
    if (libc.bind(sock, @ptrCast(&addr), @sizeOf(libc.sockaddr.in)) < 0) return null;
    if (libc.listen(sock, 16) < 0) return null;
    return sock;
}

fn boundPort(fd: libc.fd_t) u16 {
    var sa: libc.sockaddr.in = .{ .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    var len: libc.socklen_t = @sizeOf(libc.sockaddr.in);
    _ = libc.getsockname(fd, @ptrCast(&sa), &len);
    return std.mem.bigToNative(u16, sa.port);
}

const Hdr = struct { name: []const u8, val: []const u8 };
const HdrIt = struct {
    lines: std.mem.SplitIterator(u8, .sequence),
    fn next(it: *HdrIt) ?Hdr {
        while (it.lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            return .{ .name = std.mem.trim(u8, line[0..colon], " \t"), .val = std.mem.trim(u8, line[colon + 1 ..], " \t") };
        }
        return null;
    }
};

fn hdrs(head: []const u8) HdrIt {
    var it: HdrIt = .{ .lines = std.mem.splitSequence(u8, head, "\r\n") };
    _ = it.lines.next(); // request line
    return it;
}

fn hdr(head: []const u8, name: []const u8) ?[]const u8 {
    var it = hdrs(head);
    while (it.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.val;
    return null;
}

/// Our token in a Cookie header: the value of the first `zinc-remote=`.
fn cookieToken(head: []const u8) ?[]const u8 {
    var it = hdrs(head);
    while (it.next()) |h| {
        if (!std.ascii.eqlIgnoreCase(h.name, "Cookie")) continue;
        var parts = std.mem.splitScalar(u8, h.val, ';');
        while (parts.next()) |part| {
            const kv = std.mem.trim(u8, part, " \t");
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
            if (std.mem.eql(u8, std.mem.trim(u8, kv[0..eq], " \t"), cookie_name))
                return std.mem.trim(u8, kv[eq + 1 ..], " \t");
        }
    }
    return null;
}

/// Content-Length (0 when absent). Digits only; repeats must agree; as http.zig checks it.
fn parseContentLength(head: []const u8) error{ BadLength, TooLarge }!usize {
    var found: ?usize = null;
    var it = hdrs(head);
    while (it.next()) |h| {
        if (!std.ascii.eqlIgnoreCase(h.name, "Content-Length")) continue;
        const val = h.val;
        if (val.len == 0) return error.BadLength;
        for (val) |ch| if (!std.ascii.isDigit(ch)) return error.BadLength;
        const n = std.fmt.parseInt(usize, val, 10) catch return error.TooLarge;
        if (found != null and found.? != n) return error.BadLength;
        found = n;
    }
    return found orelse 0;
}

fn respond(fd: libc.fd_t, status: []const u8, extra: []const u8, body: []const u8) void {
    var hb: [640]u8 = undefined;
    const h = std.fmt.bufPrint(&hb, "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n{s}\r\n", .{ status, body.len, extra }) catch return;
    if (put(fd, h)) _ = put(fd, body);
}

fn put(fd: libc.fd_t, data: []const u8) bool {
    var off: usize = 0;
    while (off < data.len) {
        const n = libc.write(fd, data[off..].ptr, data.len - off);
        if (n > 0) {
            off += @intCast(n);
        } else if (n == 0 or libc.errno(n) != .INTR) return false;
    }
    return true;
}

fn monoMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms));
}

fn nowS(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
}

// ---- tests: real loopback sockets, a double for the composer ----

fn testAuth() Auth {
    var auth: Auth = .{ .secret = @splat(0) };
    const rfc = "12345678901234567890";
    @memcpy(auth.secret[0..rfc.len], rfc);
    return auth;
}

fn wrongCode(secret: []const u8, now_s: i64) [6]u8 {
    const near = [_][6]u8{ remote_auth.totp(secret, now_s - 30), remote_auth.totp(secret, now_s), remote_auth.totp(secret, now_s + 30) };
    for ([_][]const u8{ "000000", "111111", "222222", "333333", "444444", "555555" }) |x| {
        var clash = false;
        for (near) |n| if (std.mem.eql(u8, &n, x)) {
            clash = true;
        };
        if (!clash) return x[0..6].*;
    }
    unreachable;
}

const Fake = struct {
    mu: std.Io.Mutex = .init,
    text: [512]u8 = undefined,
    text_len: usize = 0,
    pushes: usize = 0,
    stops: usize = 0,
    busy: bool = false,
    has: bool = false,
    gen: u64 = 0,
    qs: []const panel.Question = &.{},
    ans_ok: bool = false,
    got_gen: u64 = 0,
    got_n: usize = 0,
    got_buf: [4][128]u8 = undefined,
    got_lens: [4]usize = @splat(0),

    fn chat(f: *Fake) Chat {
        return .{ .ctx = f, .push = pushFn, .stop = stopFn, .answer = answerFn, .state = stateFn };
    }
    fn cast(ctx: *anyopaque) *Fake {
        return @ptrCast(@alignCast(ctx));
    }
    fn pushFn(ctx: *anyopaque, text: []const u8) anyerror!bool {
        const f = cast(ctx);
        const t = std.mem.trimStart(u8, text, " \t\r\n");
        if (t.len == 0 or t[0] == '/' or t[0] == '!') return false; // as remotePush refuses
        f.mu.lockUncancelable(std.testing.io);
        defer f.mu.unlock(std.testing.io);
        const n = @min(text.len, f.text.len);
        @memcpy(f.text[0..n], text[0..n]);
        f.text_len = n;
        f.pushes += 1;
        return true;
    }
    fn stopFn(ctx: *anyopaque) void {
        const f = cast(ctx);
        f.mu.lockUncancelable(std.testing.io);
        defer f.mu.unlock(std.testing.io);
        f.stops += 1;
    }
    fn answerFn(ctx: *anyopaque, gen: u64, answers: []const []const u8) anyerror!bool {
        const f = cast(ctx);
        f.mu.lockUncancelable(std.testing.io);
        defer f.mu.unlock(std.testing.io);
        f.got_gen = gen;
        f.got_n = @min(answers.len, 4);
        for (answers[0..f.got_n], 0..) |ans, i| {
            const n = @min(ans.len, f.got_buf[i].len);
            @memcpy(f.got_buf[i][0..n], ans[0..n]);
            f.got_lens[i] = n;
        }
        return f.ans_ok and gen == f.gen;
    }
    fn stateFn(ctx: *anyopaque, _: Allocator) anyerror!State {
        const f = cast(ctx);
        return .{ .busy = f.busy, .standing = if (f.has) .{ .gen = f.gen, .questions = f.qs } else null };
    }
};

fn connectFd(port: u16) !libc.fd_t {
    const fd = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
    if (fd < 0) return error.ConnectFailed;
    var sa: libc.sockaddr.in = .{ .family = libc.AF.INET, .port = std.mem.nativeToBig(u16, port), .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    if (libc.connect(fd, @ptrCast(&sa), @sizeOf(libc.sockaddr.in)) != 0) {
        _ = libc.close(fd);
        return error.ConnectFailed;
    }
    return fd;
}

/// One request, the whole answer: the server closes, so read to its close.
fn exchange(port: u16, req: []const u8) ![]u8 {
    const a = std.testing.allocator;
    const fd = try connectFd(port);
    defer _ = libc.close(fd);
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

fn request(a: Allocator, port: u16, method: []const u8, path: []const u8, headers: []const u8, body: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{s} {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\n{s}Content-Length: {d}\r\n\r\n{s}", .{ method, path, port, headers, body.len, body });
}

fn hasStatus(resp: []const u8, code: []const u8) bool {
    return resp.len >= 9 + code.len and std.mem.startsWith(u8, resp, "HTTP/1.1 ") and std.mem.eql(u8, resp[9..][0..code.len], code);
}

fn cookieOf(resp: []const u8) ?[64]u8 {
    const i = std.mem.indexOf(u8, resp, cookie_name ++ "=") orelse return null;
    const rest = resp[i + cookie_name.len + 1 ..];
    if (rest.len < 64) return null;
    return rest[0..64].*;
}

fn respBody(resp: []const u8) []const u8 {
    const i = std.mem.indexOf(u8, resp, "\r\n\r\n") orelse return resp;
    return resp[i + 4 ..];
}

fn startTestServer(a: Allocator, auth: *Auth, log: *events.Log, fake: *Fake) !*Server {
    return Server.start(.{ .gpa = a, .io = std.testing.io, .auth = auth, .log = log, .chat = fake.chat(), .addrs = &.{.{ 127, 0, 0, 1 }} });
}

test "remote_srv: gate, login, token, message and answer over loopback" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var auth = testAuth();
    var fake: Fake = .{ .busy = true, .has = true, .gen = 7, .ans_ok = true };
    const qs = [_]panel.Question{.{ .text = "Which?", .choices = &.{ .{ .label = "Yes" }, .{ .label = "No" } } }};
    fake.qs = &qs;
    var log: events.Log = .{ .gpa = a, .io = io };
    defer log.deinit();
    _ = try log.add("zinc.note", .{ .line = "hello" });
    const srv = try startTestServer(a, &auth, &log, &fake);
    defer srv.deinit();
    const port = srv.port;
    const now = nowS(io);

    // no token
    {
        const rq = try request(a, port, "GET", "/remote/state", "", "");
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "401"));
    }
    // wrong code: refused, and neither the code nor a cookie comes back
    const bad = wrongCode(&auth.secret, now);
    {
        var body: [32]u8 = undefined;
        const rq = try request(a, port, "POST", "/remote/login", "", try std.fmt.bufPrint(&body, "{{\"code\":\"{s}\"}}", .{bad[0..]}));
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "401"));
        try std.testing.expect(std.mem.indexOf(u8, resp, "Set-Cookie") == null);
        try std.testing.expect(std.mem.indexOf(u8, resp, &bad) == null);
    }
    // good code: a cookie, and the body carries neither code, token nor secret
    const code = remote_auth.totp(&auth.secret, now);
    // the same code without a JSON Content-Type is refused before it is read (and stays usable)
    {
        var body: [32]u8 = undefined;
        const b = try std.fmt.bufPrint(&body, "{{\"code\":\"{s}\"}}", .{code[0..]});
        const rq = try std.fmt.allocPrint(a, "POST /remote/login HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Length: {d}\r\n\r\n{s}", .{ port, b.len, b });
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "415"));
        try std.testing.expect(std.mem.indexOf(u8, resp, "Set-Cookie") == null);
    }
    var token: [64]u8 = undefined;
    {
        var body: [32]u8 = undefined;
        const rq = try request(a, port, "POST", "/remote/login", "", try std.fmt.bufPrint(&body, "{{\"code\":\"{s}\"}}", .{code[0..]}));
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "200"));
        token = cookieOf(resp) orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.mem.indexOf(u8, resp, "HttpOnly") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp, "SameSite=Strict") != null);
        try std.testing.expect(std.mem.indexOf(u8, respBody(resp), &code) == null);
        try std.testing.expect(std.mem.indexOf(u8, respBody(resp), &token) == null);
        var enc: [32]u8 = undefined;
        try std.testing.expect(std.mem.indexOf(u8, resp, remote_auth.base32Encode(&enc, &auth.secret)) == null);
    }
    var cookie_hdr: [96]u8 = undefined;
    const cookie = try std.fmt.bufPrint(&cookie_hdr, "Cookie: {s}={s}\r\n", .{ cookie_name, token[0..] });

    // the gate, cookie or not: a foreign Host, Origin, cross-site fetch, forwarded header
    const refused = [_][]const u8{
        try std.fmt.allocPrint(a, "GET /remote/state HTTP/1.1\r\nHost: evil.example\r\n{s}\r\n", .{cookie}),
        try std.fmt.allocPrint(a, "GET /remote/state HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: https://evil.example\r\n{s}\r\n", .{ port, cookie }),
        try std.fmt.allocPrint(a, "GET /remote/state HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nSec-Fetch-Site: cross-site\r\n{s}\r\n", .{ port, cookie }),
        try std.fmt.allocPrint(a, "GET /remote/state HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Forwarded-For: 1.2.3.4\r\n{s}\r\n", .{ port, cookie }),
    };
    for (refused) |rq| {
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "403"));
    }
    // state: seq, busy, the standing question and its generation
    {
        const rq = try request(a, port, "GET", "/remote/state", cookie, "");
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "200"));
        for ([_][]const u8{ "\"seq\":1", "\"busy\":true", "\"gen\":7", "\"label\":\"Yes\"" }) |want|
            try std.testing.expect(std.mem.indexOf(u8, resp, want) != null);
    }
    // a command line is refused and queues nothing; a plain line reaches the queue
    {
        const rq = try request(a, port, "POST", "/remote/message", cookie, "{\"text\":\"/quit\"}");
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "400"));
        try std.testing.expectEqual(@as(usize, 0), fake.pushes);
    }
    {
        const rq = try request(a, port, "POST", "/remote/message", cookie, "{\"text\":\"hello chat\"}");
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "202"));
        try std.testing.expectEqual(@as(usize, 1), fake.pushes);
        try std.testing.expectEqualStrings("hello chat", fake.text[0..fake.text_len]);
    }
    // a stale answer is 409; the standing generation's answer goes whole
    {
        const rq = try request(a, port, "POST", "/remote/answer", cookie, "{\"gen\":8,\"answers\":[\"Yes\"]}");
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "409"));
    }
    {
        const rq = try request(a, port, "POST", "/remote/answer", cookie, "{\"gen\":7,\"answers\":[\"Yes\"]}");
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "200"));
        try std.testing.expectEqual(@as(u64, 7), fake.got_gen);
        try std.testing.expectEqualStrings("Yes", fake.got_buf[0][0..fake.got_lens[0]]);
    }
    // stop reaches the chat; logout takes the token back
    {
        const rq = try request(a, port, "POST", "/remote/stop", cookie, "");
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "200"));
        try std.testing.expectEqual(@as(usize, 1), fake.stops);
    }
    {
        const rq = try request(a, port, "POST", "/remote/logout", cookie, "");
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "200"));
    }
    {
        const rq = try request(a, port, "GET", "/remote/state", cookie, "");
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "401"));
    }
}

test "remote_srv: five wrong codes lock out the right one too" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var auth = testAuth();
    var fake: Fake = .{};
    var log: events.Log = .{ .gpa = a, .io = io };
    defer log.deinit();
    const srv = try startTestServer(a, &auth, &log, &fake);
    defer srv.deinit();
    const port = srv.port;
    const now = nowS(io);
    var body: [32]u8 = undefined;
    for (0..5) |_| {
        const bad = wrongCode(&auth.secret, now);
        const rq = try request(a, port, "POST", "/remote/login", "", try std.fmt.bufPrint(&body, "{{\"code\":\"{s}\"}}", .{bad[0..]}));
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "401"));
        try std.testing.expect(std.mem.indexOf(u8, resp, "Set-Cookie") == null);
    }
    try std.testing.expect(auth.locked_until > now);
    const code = remote_auth.totp(&auth.secret, nowS(io));
    const rq = try request(a, port, "POST", "/remote/login", "", try std.fmt.bufPrint(&body, "{{\"code\":\"{s}\"}}", .{code[0..]}));
    defer a.free(rq);
    const resp = try exchange(port, rq);
    defer a.free(resp);
    try std.testing.expect(hasStatus(resp, "401")); // right code, locked out
    try std.testing.expect(std.mem.indexOf(u8, resp, "Set-Cookie") == null);
}

test "remote_srv: events stream over a socket, and stop closes it and revokes the token" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var auth = testAuth();
    var fake: Fake = .{};
    var log: events.Log = .{ .gpa = a, .io = io };
    defer log.deinit();
    _ = try log.add("zinc.note", .{ .line = "streamed" });
    const srv = try startTestServer(a, &auth, &log, &fake);
    defer srv.deinit();
    const port = srv.port;
    const code = remote_auth.totp(&auth.secret, nowS(io));
    var token: [64]u8 = undefined;
    {
        var body: [32]u8 = undefined;
        const rq = try request(a, port, "POST", "/remote/login", "", try std.fmt.bufPrint(&body, "{{\"code\":\"{s}\"}}", .{code[0..]}));
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "200"));
        token = cookieOf(resp) orelse return error.TestUnexpectedResult;
    }
    try std.testing.expect(auth.checkToken(&token, nowS(io)));
    // a stream from the start: the one event that is there comes at once
    const fd = try connectFd(port);
    defer _ = libc.close(fd);
    {
        var cookie_hdr: [96]u8 = undefined;
        const cookie = try std.fmt.bufPrint(&cookie_hdr, "Cookie: {s}={s}\r\n", .{ cookie_name, token[0..] });
        const rq = try std.fmt.allocPrint(a, "GET /remote/events?after=0 HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n{s}\r\n", .{ port, cookie });
        defer a.free(rq);
        try std.testing.expect(put(fd, rq));
    }
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(a);
    var b: [2048]u8 = undefined;
    const end = monoMs(io) + 4000;
    while (std.mem.indexOf(u8, got.items, "streamed") == null and monoMs(io) < end) {
        var p = [_]libc.pollfd{.{ .fd = fd, .events = libc.POLL.IN, .revents = 0 }};
        if (libc.poll(&p, p.len, 200) <= 0) continue;
        const n = libc.read(fd, &b, b.len);
        if (n <= 0) break;
        try got.appendSlice(a, b[0..@intCast(n)]);
    }
    try std.testing.expect(std.mem.indexOf(u8, got.items, "id: 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, got.items, "streamed") != null);
    srv.stop();
    try std.testing.expectEqual(@as(usize, 0), srv.open.load(.acquire));
    try std.testing.expect(!auth.checkToken(&token, nowS(io))); // stop revokes every token
}

test "remote_srv: only loopback, Tailscale and the private LAN ranges are bound or let in" {
    try std.testing.expect(privateLan(.{ 10, 0, 0, 1 }));
    try std.testing.expect(privateLan(.{ 172, 16, 0, 1 }) and privateLan(.{ 172, 31, 255, 254 }));
    try std.testing.expect(privateLan(.{ 192, 168, 1, 2 }));
    try std.testing.expect(!privateLan(.{ 172, 15, 0, 1 }) and !privateLan(.{ 172, 32, 0, 1 }));
    try std.testing.expect(!privateLan(.{ 192, 169, 0, 1 }) and !privateLan(.{ 8, 8, 8, 8 }));
    try std.testing.expect(!privateLan(.{ 127, 0, 0, 1 }) and !privateLan(.{ 100, 64, 0, 1 }) and !privateLan(.{ 0, 0, 0, 0 }));
    const a = std.testing.allocator;
    const bound = try discover(a);
    defer a.free(bound);
    try std.testing.expect(bound.len >= 1);
    try std.testing.expectEqual([4]u8{ 127, 0, 0, 1 }, bound[0]);
    for (bound) |ad| {
        try std.testing.expect(!std.meta.eql(ad, [4]u8{ 0, 0, 0, 0 }));
        try std.testing.expect(ad[0] == 127 or access.classify4(ad) == .tailscale or privateLan(ad));
    }
}

test "remote_srv more: the deadline stands even when data is already waiting" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var auth = testAuth();
    var fake: Fake = .{};
    var log: events.Log = .{ .gpa = a, .io = io };
    defer log.deinit();
    var srv: Server = .{ .cfg = .{ .gpa = a, .io = io, .auth = &auth, .log = &log, .chat = fake.chat() }, .listeners = &.{}, .bound = &.{}, .port = 0 };
    var fds: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), libc.pipe(&fds));
    defer _ = libc.close(fds[0]);
    defer _ = libc.close(fds[1]);
    try std.testing.expect(libc.write(fds[1], "x", 1) == 1);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    // data waiting does not buy past a deadline already gone (a dripping peer)
    try std.testing.expect(!more(&srv, fds[0], a, &buf, monoMs(io) - 1));
    try std.testing.expectEqual(@as(usize, 0), buf.items.len);
    // and before the deadline the waiting byte is read, as before
    try std.testing.expect(more(&srv, fds[0], a, &buf, monoMs(io) + 10_000));
    try std.testing.expectEqualStrings("x", buf.items);
}
