//! `zn host`'s server: sign-in like /remote (remote_auth.zig, the same secret file and
//! lockout), the same request checks as remote_srv.zig (Host, Origin, Sec-Fetch-Site,
//! forwarded headers, one Content-Length), but bound tighter: loopback and this
//! machine's Tailscale address only, never the LAN and never 0.0.0.0. It serves the
//! projects page and, under /s/<id>/remote, passes requests (and the event stream)
//! through to one child `zn chat --host-child` process per chat, running in the
//! project on its own loopback port with its own ephemeral sign-in secret. Nothing
//! is auto-approved: permission questions stand in the child, reach the page through
//! its /remote routes, and are answered there.
//!
//! Routes: GET / (to /host), /host and /s/<id>/remote (the web page), its assets;
//! POST /host/login {code}; POST /host/logout; GET /host-api/state;
//! POST /host-api/open {path,model}, /host-api/new {root,name,model}, /host-api/close {id};
//! /s/<id>/remote/<route> proxied to the child's /remote/<route> (login and logout are
//! the host's own, so the one authenticator code signs the page in everywhere).
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const sys_os = @import("../../../operating_systems/os.zig");
const access = @import("../../../server/access/access.zig");
const config = @import("../../../config.zig");
const child_mod = @import("../../../operating_systems/child.zig");
const private = @import("../../../operating_systems/private.zig");
const remote_auth = @import("../../terminal_chat/permissions/remote_auth.zig");
const remote_srv = @import("../../terminal_chat/permissions/remote_srv.zig");
const store = @import("../../other_ai_providers/models/store.zig");
const static_ui = @import("../../../server/web_page/static_ui.zig");
const ui_embed = @import("../../../server/web_page/ui_embed.zig");
const folders = @import("folders.zig");
const asr = @import("../../../server/asr.zig");
const Auth = remote_auth.Auth;
const Allocator = std.mem.Allocator;

pub const cookie_name = "zinc-host";
const max_head = 16 << 10;
const max_body = 64 << 10;
const max_conns = 16;
const max_sse = 4;
const max_sessions = 16; // child chats at once: each is a process of its own, so a signed-in screen cannot multiply them without bound
const read_ms: i64 = 10_000;
const max_listeners = 4;
pub const default_port: u16 = 8090;
pub const own_model = "zinc";

pub const Config = struct {
    gpa: Allocator,
    io: std.Io,
    home: []const u8,
    auth: *Auth,
    port: u16 = 0, // 0: ephemeral (read back into Server.port)
    addrs: ?[]const [4]u8 = null, // null: loopback and Tailscale; tests pass loopback (anything else is skipped)
    ui: *const ui_embed.Bundle = &ui_embed.embedded,
    exe_override: ?[]const u8 = null, // tests: a bogus exe makes a chat fail to start at once
    spawn_timeout_ms: i64 = 30_000,
};

/// One child chat. Its secret and child sign-in token never leave this process and
/// the child's environment (the same user's own processes).
pub const Session = struct {
    id: [32]u8 = @splat(0), // hex
    project: []const u8 = "",
    model: []const u8 = "",
    log_path: []const u8 = "",
    child: ?std.process.Child = null,
    port: u16 = 0,
    secret: [remote_auth.secret_len]u8 = @splat(0),
    token: [64]u8 = @splat(0),
    token_at: i64 = 0,
    has_token: bool = false,
    mu: std.Io.Mutex = .init, // the token above
    retired: bool = false, // closed: killed, freed once refs reach 0 (guards: sess_mu)
    refs: usize = 0,
};

pub const Server = struct {
    cfg: Config,
    listeners: []libc.fd_t = &.{},
    bound: [][4]u8 = &.{},
    port: u16 = 0,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    stopped: std.atomic.Value(bool) = .init(false),
    open: std.atomic.Value(usize) = .init(0),
    streaming: std.atomic.Value(usize) = .init(0),
    mu: std.Io.Mutex = .init, // guards `fds`
    fds: std.ArrayList(libc.fd_t) = .empty,
    auth_mu: std.Io.Mutex = .init, // Auth has no lock of its own
    sess_mu: std.Io.Mutex = .init, // guards `sessions` and each session's refs/retired
    sessions: std.ArrayList(*Session) = .empty,

    pub fn start(cfg: Config) !*Server {
        const a = cfg.gpa;
        const s = try a.create(Server);
        errdefer a.destroy(s);
        s.* = .{ .cfg = cfg };
        var want: [max_listeners][4]u8 = undefined;
        var n_want: usize = 0;
        if (cfg.addrs) |addrs| {
            for (addrs[0..@min(addrs.len, max_listeners)]) |ad| {
                if (!bindable(ad)) continue; // bound tighter than the caller asked: loopback and Tailscale only
                var dup = false;
                for (want[0..n_want]) |w| {
                    if (std.meta.eql(w, ad)) dup = true;
                }
                if (dup) continue;
                want[n_want] = ad;
                n_want += 1;
            }
        } else {
            access.learnName();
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
                continue;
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

    pub fn stop(s: *Server) void {
        if (s.stopped.swap(true, .acq_rel)) return;
        s.stopping.store(true, .release);
        s.auth_mu.lockUncancelable(s.cfg.io);
        s.cfg.auth.revokeAll();
        s.auth_mu.unlock(s.cfg.io);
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
        s.sess_mu.lockUncancelable(s.cfg.io);
        for (s.sessions.items) |sess| s.freeSession(sess);
        s.sessions.deinit(a);
        s.sess_mu.unlock(s.cfg.io);
        a.free(s.listeners);
        a.free(s.bound);
        s.fds.deinit(a);
        a.destroy(s);
    }

    /// Take a session onto the list without spawning (the spawn path, and tests).
    pub fn adopt(s: *Server, sess: *Session) !void {
        s.sess_mu.lockUncancelable(s.cfg.io);
        defer s.sess_mu.unlock(s.cfg.io);
        try s.sessions.append(s.cfg.gpa, sess);
    }

    /// End a session's child and reap it (sess_mu held, or the session not yet published).
    fn killChild(sess: *Session, io: std.Io) void {
        if (sess.child) |*c| {
            c.kill(io);
            _ = c.wait(io) catch {};
            sess.child = null;
        }
    }

    fn freeSession(s: *Server, sess: *Session) void {
        // sess_mu held: no finder can hand this out any more
        killChild(sess, s.cfg.io);
        const a = s.cfg.gpa;
        a.free(sess.project);
        a.free(sess.model);
        if (sess.log_path.len > 0) std.Io.Dir.cwd().deleteFile(s.cfg.io, sess.log_path) catch {};
        a.free(sess.log_path);
        std.crypto.secureZero(u8, &sess.secret);
        std.crypto.secureZero(u8, &sess.token);
        a.destroy(sess);
    }

    fn findSession(s: *Server, id: []const u8) ?*Session {
        const key = parseHex32(id) orelse return null;
        s.sess_mu.lockUncancelable(s.cfg.io);
        defer s.sess_mu.unlock(s.cfg.io);
        for (s.sessions.items) |sess| {
            if (!sess.retired and std.mem.eql(u8, &sess.id, &key)) {
                sess.refs += 1; // released by release()
                return sess;
            }
        }
        return null;
    }

    fn release(s: *Server, sess: *Session) void {
        s.sess_mu.lockUncancelable(s.cfg.io);
        defer s.sess_mu.unlock(s.cfg.io);
        sess.refs -= 1;
        if (!sess.retired or sess.refs > 0) return;
        if (std.mem.indexOfScalar(*Session, s.sessions.items, sess)) |i| _ = s.sessions.swapRemove(i);
        s.freeSession(sess);
    }

    /// Close a chat: gone from the list, its child ended. Freed now, or by the last
    /// proxy still holding it.
    fn closeSession(s: *Server, id: []const u8) bool {
        const key = parseHex32(id) orelse return false;
        s.sess_mu.lockUncancelable(s.cfg.io);
        defer s.sess_mu.unlock(s.cfg.io);
        for (s.sessions.items) |sess| {
            if (sess.retired or !std.mem.eql(u8, &sess.id, &key)) continue;
            sess.retired = true;
            killChild(sess, s.cfg.io); // ended now, even under a proxy still holding it: its read ends with the child
            if (sess.refs == 0) {
                if (std.mem.indexOfScalar(*Session, s.sessions.items, sess)) |i| _ = s.sessions.swapRemove(i);
                s.freeSession(sess);
            }
            return true;
        }
        return false;
    }

    fn tokenOk(s: *Server, head: []const u8) bool {
        const token = cookieValue(head, cookie_name) orelse return false;
        return s.tokenStrOk(token);
    }

    fn tokenStrOk(s: *Server, token: []const u8) bool {
        if (token.len != 64) return false;
        s.auth_mu.lockUncancelable(s.cfg.io);
        defer s.auth_mu.unlock(s.cfg.io);
        return s.cfg.auth.checkToken(token, nowS(s.cfg.io));
    }

    fn acceptLoop(s: *Server) void {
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
                const tv: libc.timeval = .{ .sec = 20, .usec = 0 };
                _ = libc.setsockopt(fd, libc.SOL.SOCKET, libc.SO.SNDTIMEO, &tv, @sizeOf(libc.timeval));
                if (peerKind(fd) == null) {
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
};

const Conn = struct {
    fn run(s: *Server, fd: libc.fd_t) void {
        defer _ = s.open.fetchSub(1, .acq_rel);
        defer s.unregister(fd);
        defer _ = libc.close(fd);
        serve(s, fd) catch {};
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

// ---- models (the model screen's list, as providers.json keeps it) ----

pub const ModelOpt = struct { id: []const u8, label: []const u8 };
pub const Models = struct { opts: []ModelOpt, default_id: []const u8 };

/// "zinc" first, then every connected provider model in use; the default is the
/// settings' `main` when it still picks, else "zinc".
pub fn modelsOf(a: Allocator, io: std.Io, home: []const u8) !Models {
    var opts: std.ArrayList(ModelOpt) = .empty;
    try opts.append(a, .{ .id = own_model, .label = "Zinc's own model" });
    const st = store.Store.load(a, io, try std.fmt.allocPrint(a, "{s}/{s}/providers.json", .{ home, config.dataDirName(io, home) }));
    for (st.d.used) |*p| {
        if (st.d.provider(p.provider) == null) continue;
        try opts.append(a, .{
            .id = try std.fmt.allocPrint(a, "{s}/{s}", .{ p.provider, p.model.id }),
            .label = p.model.label(),
        });
    }
    const def: []const u8 = if (st.d.pick(st.d.main)) |p| try std.fmt.allocPrint(a, "{s}/{s}", .{ p.provider, p.model.id }) else own_model;
    return .{ .opts = opts.items, .default_id = def };
}

pub fn modelKnown(a: Allocator, io: std.Io, home: []const u8, id: []const u8) bool {
    if (std.mem.eql(u8, id, own_model)) return true;
    const file = std.fmt.allocPrint(a, "{s}/{s}/providers.json", .{ home, config.dataDirName(io, home) }) catch return false;
    const st = store.Store.load(a, io, file);
    return st.d.pick(id) != null;
}

// ---- the child: one `zn chat --host-child` per chat ----

fn selfExe(a: Allocator) ?[]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = libc.readlink("/proc/self/exe", &buf, buf.len);
    if (n <= 0) return null;
    return a.dupe(u8, buf[0..@intCast(n)]) catch null;
}

fn spawnSession(s: *Server, project: []const u8, model: []const u8, id_out: *[32]u8) !void {
    const a = s.cfg.gpa;
    const io = s.cfg.io;
    s.sess_mu.lockUncancelable(io);
    var live: usize = 0;
    for (s.sessions.items) |x| if (!x.retired) {
        live += 1;
    };
    s.sess_mu.unlock(io);
    if (live >= max_sessions) return error.TooManySessions; // checked before anything is made; opens already in flight may still add theirs, bounded by max_conns
    const sess = try a.create(Session);
    errdefer a.destroy(sess);
    const project_c = try a.dupe(u8, project);
    const model_c = a.dupe(u8, model) catch |e| {
        a.free(project_c);
        return e;
    };
    sess.* = .{ .project = project_c, .model = model_c };
    errdefer {
        std.crypto.secureZero(u8, &sess.secret);
        std.crypto.secureZero(u8, &sess.token);
        a.free(sess.project);
        a.free(sess.model);
        a.free(sess.log_path);
    }
    var id_raw: [16]u8 = undefined;
    try io.randomSecure(&id_raw);
    sess.id = std.fmt.bytesToHex(id_raw, .lower);
    id_out.* = sess.id; // copied out before the session is published: the caller never reads it through the session
    try io.randomSecure(&sess.secret);
    const id_hex = sess.id[0..];
    const data = try std.fmt.allocPrint(a, "{s}/{s}", .{ s.cfg.home, config.dataDirName(io, s.cfg.home) });
    defer a.free(data);
    const host_dir = try std.fmt.allocPrint(a, "{s}/host", .{data});
    defer a.free(host_dir);
    try private.dirPath(io, host_dir);
    sess.log_path = try std.fmt.allocPrint(a, "{s}/{s}.log", .{ host_dir, id_hex });
    const logf = try std.Io.Dir.cwd().createFile(io, sess.log_path, .{ .exclusive = true, .permissions = private.file_perm });
    var enc: [32]u8 = undefined;
    var env = try child_mod.environ(a);
    defer env.deinit();
    try env.put("ZINC_HOST_SECRET", remote_auth.base32Encode(&enc, &sess.secret));
    const exe_owned = if (s.cfg.exe_override == null) selfExe(a) else null;
    defer if (exe_owned) |e| a.free(e);
    const exe = s.cfg.exe_override orelse exe_owned orelse "zn";
    const proj0 = try a.dupeSentinel(u8, project, 0);
    defer a.free(proj0);
    const argv = [_][]const u8{ exe, "chat", "--host-child", "--cwd", project, "--use", model };
    const ch = std.process.spawn(io, .{
        .argv = &argv,
        .environ_map = &env,
        .cwd = .{ .path = proj0 },
        .stdin = .ignore,
        .stdout = .{ .file = logf },
        .stderr = .{ .file = logf },
    }) catch |e| {
        logf.close(io);
        return e;
    };
    logf.close(io);
    sess.child = ch;
    errdefer Server.killChild(sess, io); // a failed adopt must not leave the child running
    // the child prints its loopback port as one line in its log; wait for that line
    const deadline = monoMs(io) + s.cfg.spawn_timeout_ms;
    while (monoMs(io) < deadline and !s.stopping.load(.acquire)) {
        const text = std.Io.Dir.cwd().readFileAlloc(io, sess.log_path, a, .limited(1 << 20)) catch "";
        const port = childPort(text);
        a.free(text);
        if (port) |p| {
            sess.port = p;
            try s.adopt(sess);
            return;
        }
        std.Io.sleep(io, .fromMilliseconds(100), .awake) catch break;
    }
    Server.killChild(sess, io);
    std.Io.Dir.cwd().deleteFile(io, sess.log_path) catch {};
    return error.ChildDidNotStart;
}

fn childPort(log: []const u8) ?u16 {
    const at = std.mem.indexOf(u8, log, "ZN_HOST_PORT ") orelse return null;
    var rest = log[at + "ZN_HOST_PORT ".len ..];
    var n: usize = 0;
    while (n < rest.len and std.ascii.isDigit(rest[n])) : (n += 1) {}
    if (n == 0) return null;
    rest = rest[0..n];
    const port = std.fmt.parseInt(u16, rest, 10) catch return null;
    return if (port > 0) port else null;
}

// ---- talking to the child: its sign-in, then pass-through ----

fn connectLoopback(port: u16) !libc.fd_t {
    const fd = sys_os.tcpSocket(); // CLOEXEC, so a spawned chat never inherits it
    if (fd < 0) return error.ConnectFailed;
    var sa: libc.sockaddr.in = .{ .family = libc.AF.INET, .port = std.mem.nativeToBig(u16, port), .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    if (libc.connect(fd, @ptrCast(&sa), @sizeOf(libc.sockaddr.in)) != 0) {
        _ = libc.close(fd);
        return error.ConnectFailed;
    }
    const tv: libc.timeval = .{ .sec = 20, .usec = 0 };
    _ = libc.setsockopt(fd, libc.SOL.SOCKET, libc.SO.SNDTIMEO, &tv, @sizeOf(libc.timeval));
    _ = libc.setsockopt(fd, libc.SOL.SOCKET, libc.SO.RCVTIMEO, &tv, @sizeOf(libc.timeval));
    return fd;
}

/// The child's token while it stands (it is good for 12 hours), if a sign-in got one.
fn cachedChildToken(s: *Server, sess: *Session) ?[64]u8 {
    sess.mu.lockUncancelable(s.cfg.io);
    defer sess.mu.unlock(s.cfg.io);
    if (sess.has_token and nowS(s.cfg.io) - sess.token_at < 11 * 3600) return sess.token;
    return null;
}

fn storeChildToken(s: *Server, sess: *Session, tok: [64]u8) void {
    sess.mu.lockUncancelable(s.cfg.io);
    defer sess.mu.unlock(s.cfg.io);
    sess.token = tok;
    sess.token_at = nowS(s.cfg.io);
    sess.has_token = true;
}

/// One sign-in to the child with a fresh code from its secret. The session lock is
/// held only to read the cached token and to store a new one, never across the
/// socket or the wait for the next code step: a second try in the same 30 s step
/// waits for the next step (the child accepts each step once, remote_auth.zig),
/// polling in short sleeps so another thread's sign-in, or stop(), ends the wait
/// at once instead of being stuck behind a lock held for up to half a minute.
fn childToken(s: *Server, sess: *Session) !?[64]u8 {
    const io = s.cfg.io;
    if (cachedChildToken(s, sess)) |tok| return tok;
    for (0..2) |attempt| {
        if (s.stopping.load(.acquire)) return null;
        if (cachedChildToken(s, sess)) |tok| return tok;
        sess.mu.lockUncancelable(io);
        const port = sess.port;
        const secret = sess.secret;
        sess.mu.unlock(io);
        const code = remote_auth.totp(&secret, nowS(io));
        const tok = loginChild(s, port, &code) catch |e| {
            if (e == error.ConnectFailed) return null; // not answering: a new step will not change that
            return e;
        };
        if (tok) |t| {
            storeChildToken(s, sess, t);
            return t;
        }
        if (attempt == 0) {
            const t0 = nowS(io);
            const until = t0 + (remote_auth.period_s - @mod(t0, remote_auth.period_s)) + 1;
            while (nowS(io) < until) {
                if (cachedChildToken(s, sess)) |t| return t;
                if (s.stopping.load(.acquire)) return null;
                std.Io.sleep(io, .fromMilliseconds(50), .awake) catch return null;
            }
        }
    }
    return cachedChildToken(s, sess);
}

fn loginChild(s: *Server, port: u16, code: *const [6]u8) !?[64]u8 {
    const fd = try connectLoopback(port);
    defer _ = libc.close(fd);
    var body: [24]u8 = undefined;
    const b = try std.fmt.bufPrint(&body, "{{\"code\":\"{s}\"}}", .{code[0..]});
    var hb: [256]u8 = undefined;
    const h = try std.fmt.bufPrint(&hb, "POST /remote/login HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ port, b.len });
    if (!put(fd, h) or !put(fd, b)) return null;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.heap.page_allocator);
    var buf: [4096]u8 = undefined;
    var got: usize = 0;
    while (got < 64 << 10) {
        const n = readSome(s, fd, &buf) orelse break;
        if (n == 0) break;
        got += n;
        try out.appendSlice(std.heap.page_allocator, buf[0..n]);
    }
    if (!std.mem.startsWith(u8, out.items, "HTTP/1.1 200")) return null;
    // the token comes back in a Set-Cookie header; a Cookie header is what it is sent as
    const cv = setCookieValue(out.items, remote_srv.cookie_name) orelse return null;
    if (cv.len != 64) return null;
    return cv[0..64].*;
}

/// Forward one request to the child's /remote and stream its answer back. A 401 from
/// the child (its token gone) is retried once with a fresh sign-in: the child checks
/// the token before it reads anything, so nothing was queued or answered yet.
fn proxy(s: *Server, fd: libc.fd_t, a: Allocator, sess: *Session, method: []const u8, child_target: []const u8, req_body: []const u8, host_token: ?[64]u8, content_type: ?[]const u8) void {
    for (0..2) |_| {
        const tok = childToken(s, sess) catch {
            respond(fd, "502 Bad Gateway", "", "{\"error\":\"chat sign-in failed\"}");
            return;
        };
        const token = tok orelse {
            respond(fd, "502 Bad Gateway", "", "{\"error\":\"chat sign-in failed\"}");
            return;
        };
        if (proxyTry(s, fd, a, sess, method, child_target, req_body, &token, host_token, content_type)) return;
        // drop the token this try used, if it still stands (another thread may hold a newer one)
        sess.mu.lockUncancelable(s.cfg.io);
        if (sess.has_token and std.mem.eql(u8, &sess.token, &token)) sess.has_token = false;
        sess.mu.unlock(s.cfg.io);
    }
    respond(fd, "502 Bad Gateway", "", "{\"error\":\"chat refused its sign-in\"}");
}

/// One try. True: done (the answer went back, or there is none to give). False: the
/// child said 401 before reading anything: sign in afresh and try once more.
fn proxyTry(s: *Server, fd: libc.fd_t, a: Allocator, sess: *Session, method: []const u8, child_target: []const u8, req_body: []const u8, token: *const [64]u8, host_token: ?[64]u8, content_type: ?[]const u8) bool {
    {
        const cfd = connectLoopback(sess.port) catch {
            respond(fd, "502 Bad Gateway", "", "{\"error\":\"chat is not answering\"}");
            return true;
        };
        defer _ = libc.close(cfd);
        var hb: std.ArrayList(u8) = .empty;
        defer hb.deinit(a);
        hb.print(a, "{s} {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nCookie: {s}={s}\r\nContent-Length: {d}\r\n", .{ method, child_target, sess.port, remote_srv.cookie_name, token.*[0..], req_body.len }) catch return true;
        if (content_type) |ct| hb.print(a, "Content-Type: {s}\r\n", .{ct}) catch return true;
        hb.appendSlice(a, "Connection: close\r\n\r\n") catch return true;
        if (!put(cfd, hb.items) or !put(cfd, req_body)) return true;
        // the child's head, then its body: Content-Length, or to its close (the stream)
        var head: std.ArrayList(u8) = .empty;
        defer head.deinit(a);
        const head_end = readHead(s, cfd, a, &head) orelse return true;
        const head_only = head.items[0..head_end];
        if (std.mem.startsWith(u8, head_only, "HTTP/1.1 401")) return false;
        if (!put(fd, head.items[0..head_end])) return true;
        const rest = head.items[head_end..];
        if (rest.len > 0 and !put(fd, rest)) return true;
        if (contentLengthOf(head_only)) |cl| {
            var left = cl -| rest.len;
            var buf: [8192]u8 = undefined;
            while (left > 0) {
                const want = @min(left, buf.len);
                const n = readSome(s, cfd, buf[0..want]) orelse break;
                if (n == 0) break;
                if (!put(fd, buf[0..n])) return true;
                left -= n;
            }
        } else {
            // the event stream: unbounded, so the host's own sign-in is rechecked before
            // each chunk goes on (as the child rechecks its token): signing out, or the
            // host token running out, ends a stream already open
            var buf: [8192]u8 = undefined;
            while (true) {
                const n = readSome(s, cfd, &buf) orelse break;
                if (n == 0) break;
                if (host_token) |ht| if (!s.tokenStrOk(&ht)) return true;
                if (!put(fd, buf[0..n])) return true;
                if (s.stopping.load(.acquire)) break;
            }
        }
        return true;
    }
}

/// Read until the head ends; the count kept includes any body bytes already read.
fn readHead(s: *Server, fd: libc.fd_t, a: Allocator, buf: *std.ArrayList(u8)) ?usize {
    const deadline = monoMs(s.cfg.io) + 30_000;
    var chunk: [4096]u8 = undefined;
    while (monoMs(s.cfg.io) < deadline and !s.stopping.load(.acquire)) {
        if (std.mem.indexOf(u8, buf.items, "\r\n\r\n")) |i| return i + 4;
        if (buf.items.len > max_head) return null;
        const n = readSome(s, fd, &chunk) orelse return null;
        if (n == 0) return null;
        buf.appendSlice(a, chunk[0..n]) catch return null;
    }
    return null;
}

fn readSome(s: *Server, fd: libc.fd_t, buf: []u8) ?usize {
    var p = [_]libc.pollfd{.{ .fd = fd, .events = libc.POLL.IN, .revents = 0 }};
    while (!s.stopping.load(.acquire)) {
        if (libc.poll(&p, p.len, 200) > 0) break;
    }
    if (s.stopping.load(.acquire)) return null;
    const n = libc.read(fd, buf.ptr, buf.len);
    if (n < 0) return null;
    return @intCast(n);
}

fn contentLengthOf(head: []const u8) ?usize {
    const v = hdr(head, "Content-Length") orelse return null;
    return std.fmt.parseInt(usize, v, 10) catch null;
}

// ---- requests ----

const SessPath = struct { id: []const u8, sub: []const u8 };

fn parseSessPath(path: []const u8) ?SessPath {
    if (!std.mem.startsWith(u8, path, "/s/")) return null;
    const rest = path[3..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    const id = rest[0..slash];
    if (parseHex32(id) == null) return null;
    const tail = rest[slash..];
    if (!std.mem.startsWith(u8, tail, "/remote")) return null;
    const sub = tail["/remote".len..];
    if (sub.len > 0 and sub[0] != '/') return null;
    return .{ .id = id, .sub = sub };
}

fn parseHex32(id: []const u8) ?[32]u8 {
    if (id.len != 32) return null;
    var out: [32]u8 = undefined;
    for (id, 0..) |c, i| {
        switch (c) {
            '0'...'9', 'a'...'f' => {},
            else => return null,
        }
        out[i] = c;
    }
    return out;
}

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
    for (head[0..line_end]) |ch| {
        if (ch < ' ' or ch == 127) return respond(fd, "400 Bad Request", "", "{\"error\":\"bad request line\"}");
    }
    var parts = std.mem.splitScalar(u8, head[0..line_end], ' ');
    const method = parts.next() orelse return respond(fd, "400 Bad Request", "", "{\"error\":\"bad request line\"}");
    const target = parts.next() orelse return respond(fd, "400 Bad Request", "", "{\"error\":\"bad request line\"}");
    const version = parts.next() orelse return respond(fd, "400 Bad Request", "", "{\"error\":\"bad request line\"}");
    if (!std.mem.startsWith(u8, version, "HTTP/")) return respond(fd, "400 Bad Request", "", "{\"error\":\"bad request line\"}");
    const path = target[0..(std.mem.indexOfScalar(u8, target, '?') orelse target.len)];
    const query = if (std.mem.indexOfScalar(u8, target, '?')) |q| target[q + 1 ..] else "";

    if (hdr(head, "Transfer-Encoding") != null) return respond(fd, "411 Length Required", "", "{\"error\":\"send Content-Length, not Transfer-Encoding\"}");
    if (!gateOk(s, head)) return respond(fd, "403 Forbidden", "", "{\"error\":\"forbidden\"}");
    const cl = parseContentLength(head) catch |e| return respond(fd, if (e == error.TooLarge) "413 Content Too Large" else "400 Bad Request", "", if (e == error.TooLarge) "{\"error\":\"body too large\"}" else "{\"error\":\"invalid Content-Length\"}");
    // a recording to the child's /remote/transcribe is the one large, non-JSON body (asr.zig)
    const is_asr = std.mem.endsWith(u8, path, "/remote/transcribe");
    if (cl > @as(usize, if (is_asr) asr.max_audio else max_body)) return respond(fd, "413 Content Too Large", "", "{\"error\":\"body too large\"}");

    const is_post = std.mem.eql(u8, method, "POST");
    const is_get = std.mem.eql(u8, method, "GET");

    if (is_get and std.mem.eql(u8, path, "/")) {
        _ = put(fd, "HTTP/1.1 302 Found\r\nLocation: /host\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        return;
    }
    if (is_get) if (pageEntry(s, target)) |e| return servePage(fd, a, head, e);

    const sp = parseSessPath(path);
    // copied out of the request buffer now: reading the body may move it
    const sess_id: ?[]const u8 = if (sp) |p| a.dupe(u8, p.id) catch null else null;
    const sess_sub: []const u8 = if (sp) |p| (a.dupe(u8, p.sub) catch "") else "";
    // copied out of the request buffer now, as above: the proxy rechecks it while a stream runs
    const host_token: ?[64]u8 = blk: {
        const t = cookieValue(head, cookie_name) orelse break :blk null;
        if (t.len != 64) break :blk null;
        break :blk t[0..64].*;
    };
    const host_login = is_post and std.mem.eql(u8, path, "/host/login");
    const sess_login = is_post and sp != null and std.mem.eql(u8, sp.?.sub, "/login");
    if (!host_login and !sess_login and !s.tokenOk(head)) return respond(fd, "401 Unauthorized", "", "{\"error\":\"unauthorized\"}");

    // what is routed at all
    const child_routes = [_][]const u8{ "/state", "/snapshot", "/events", "/message", "/stop", "/answer", "/transcribe" };
    var proxied_sub: ?[]const u8 = null;
    if (sp) |p| {
        for (child_routes) |r| if (std.mem.eql(u8, p.sub, r)) {
            proxied_sub = r;
        };
        const method_ok = (std.mem.eql(u8, p.sub, "/transcribe") and (is_get or is_post)) or ((is_get or is_post) and
            (std.mem.eql(u8, p.sub, "/events") or std.mem.eql(u8, p.sub, "/state") or std.mem.eql(u8, p.sub, "/snapshot")) == is_get and
            (std.mem.eql(u8, p.sub, "/message") or std.mem.eql(u8, p.sub, "/stop") or std.mem.eql(u8, p.sub, "/answer")) == is_post);
        if (proxied_sub == null or !method_ok) proxied_sub = null;
    }
    const routed = host_login or
        (is_post and (std.mem.eql(u8, path, "/host/logout") or std.mem.eql(u8, path, "/host-api/open") or std.mem.eql(u8, path, "/host-api/new") or std.mem.eql(u8, path, "/host-api/close"))) or
        (is_get and std.mem.eql(u8, path, "/host-api/state")) or
        sess_login or
        (is_post and sp != null and std.mem.eql(u8, sp.?.sub, "/logout")) or
        proxied_sub != null;
    if (!routed) return respond(fd, "404 Not Found", "", "{\"error\":\"not found\"}");

    if (!is_post and cl != 0) return respond(fd, "400 Bad Request", "", "{\"error\":\"a GET has no body here\"}");
    if (is_post and cl > 0 and !is_asr) {
        const ct = hdr(head, "Content-Type") orelse "";
        if (!std.ascii.startsWithIgnoreCase(ct, "application/json"))
            return respond(fd, "415 Unsupported Media Type", "", "{\"error\":\"application/json only\"}");
    }
    const body: []const u8 = if (cl == 0) "" else (bodyOf(s, fd, a, &buf, head, head_end, cl) orelse return respond(fd, "400 Bad Request", "", "{\"error\":\"request incomplete\"}"));

    if (host_login or sess_login) return loginHost(s, fd, a, body);
    if (std.mem.eql(u8, path, "/host/logout") or std.mem.eql(u8, sess_sub, "/logout")) return logoutHost(s, fd);
    if (std.mem.eql(u8, path, "/host-api/state")) return stateRoute(s, fd, a);
    if (std.mem.eql(u8, path, "/host-api/open")) return openRoute(s, fd, a, body, false);
    if (std.mem.eql(u8, path, "/host-api/new")) return openRoute(s, fd, a, body, true);
    if (std.mem.eql(u8, path, "/host-api/close")) return closeRoute(s, fd, a, body);

    // proxied to the child's /remote
    const sess = s.findSession(sess_id.?) orelse return respond(fd, "404 Not Found", "", "{\"error\":\"no such chat\"}");
    defer s.release(sess);
    const sub = proxied_sub.?;
    if (std.mem.eql(u8, sub, "/events")) {
        if (s.streaming.fetchAdd(1, .acq_rel) >= max_sse) {
            _ = s.streaming.fetchSub(1, .acq_rel);
            return respond(fd, "503 Service Unavailable", "Retry-After: 1\r\n", "{\"error\":\"too many event streams\"}");
        }
        defer _ = s.streaming.fetchSub(1, .acq_rel);
    }
    var child_target_buf: [8192]u8 = undefined;
    const child_target = std.fmt.bufPrint(&child_target_buf, "/remote{s}{s}{s}", .{ sub, if (query.len > 0) "?" else "", query }) catch return respond(fd, "414 URI Too Long", "", "{\"error\":\"target too long\"}");
    // a recording keeps the browser's own type (the child checks it, and ffmpeg reads either way)
    const ct: ?[]const u8 = if (std.mem.eql(u8, sub, "/transcribe")) (hdr(head, "Content-Type") orelse "application/octet-stream") else if (body.len > 0) "application/json" else null;
    return proxy(s, fd, a, sess, method, child_target, body, host_token, ct);
}

fn loginHost(s: *Server, fd: libc.fd_t, a: Allocator, body: []const u8) void {
    const Login = struct { code: []const u8 };
    const v = std.json.parseFromSliceLeaky(Login, a, body, .{ .ignore_unknown_fields = true }) catch return respond(fd, "400 Bad Request", "", "{\"error\":\"bad body\"}");
    s.auth_mu.lockUncancelable(s.cfg.io);
    const tok = s.cfg.auth.verify(s.cfg.io, v.code, nowS(s.cfg.io)) catch {
        if (s.cfg.auth.dirty) s.cfg.auth.saveState(s.cfg.gpa, s.cfg.io, s.cfg.home) catch {};
        s.auth_mu.unlock(s.cfg.io); // never held across a socket write (the save above is to a file, not the socket)
        return respond(fd, "500 Internal Server Error", "", "{\"error\":\"internal\"}");
    };
    if (s.cfg.auth.dirty) s.cfg.auth.saveState(s.cfg.gpa, s.cfg.io, s.cfg.home) catch {}; // a restart keeps the lock and the used step
    s.auth_mu.unlock(s.cfg.io);
    const token = tok orelse return respond(fd, "401 Unauthorized", "", "{\"error\":\"bad code\"}");
    var extra: [256]u8 = undefined;
    const cookie = std.fmt.bufPrint(&extra, "Set-Cookie: {s}={s}; HttpOnly; SameSite=Strict; Path=/; Max-Age={d}\r\n", .{ cookie_name, token[0..], remote_auth.token_ttl_s }) catch return;
    respond(fd, "200 OK", cookie, "{\"ok\":true}");
}

fn logoutHost(s: *Server, fd: libc.fd_t) void {
    s.auth_mu.lockUncancelable(s.cfg.io);
    s.cfg.auth.revokeAll(); // Auth holds sessions only: this signs every screen out
    s.auth_mu.unlock(s.cfg.io);
    var extra: [256]u8 = undefined;
    const clear = std.fmt.bufPrint(&extra, "Set-Cookie: {s}=; HttpOnly; SameSite=Strict; Path=/; Max-Age=0\r\n", .{cookie_name}) catch "";
    respond(fd, "200 OK", clear, "{\"ok\":true}");
}

fn stateRoute(s: *Server, fd: libc.fd_t, a: Allocator) void {
    const io = s.cfg.io;
    const roots = folders.load(a, io, s.cfg.home) catch return respond(fd, "500 Internal Server Error", "", "{\"error\":\"host-folders.json cannot be read\"}");
    const projs = folders.projects(a, io, roots) catch return respond(fd, "500 Internal Server Error", "", "{\"error\":\"internal\"}");
    const models = modelsOf(a, io, s.cfg.home) catch return respond(fd, "500 Internal Server Error", "", "{\"error\":\"internal\"}");
    const Live = struct { id: [32]u8, project: []const u8, path: []const u8, model: []const u8 };
    var live: std.ArrayList(Live) = .empty;
    s.sess_mu.lockUncancelable(io);
    for (s.sessions.items) |sess| {
        if (sess.retired) continue;
        // copied under the lock: a close may free the session's strings right after
        live.append(a, .{
            .id = sess.id,
            .project = a.dupe(u8, std.fs.path.basename(sess.project)) catch continue,
            .path = a.dupe(u8, sess.project) catch continue,
            .model = a.dupe(u8, sess.model) catch continue,
        }) catch {};
    }
    s.sess_mu.unlock(io);
    var w: std.Io.Writer.Allocating = .init(a);
    const wr = &w.writer;
    wr.writeAll("{\"folders\":[") catch return;
    for (roots, 0..) |r, i| {
        if (i > 0) wr.writeByte(',') catch return;
        std.json.Stringify.value(r, .{}, wr) catch return;
    }
    wr.writeAll("],\"projects\":[") catch return;
    for (projs, 0..) |p, i| {
        if (i > 0) wr.writeByte(',') catch return;
        wr.writeAll("{\"name\":") catch return;
        std.json.Stringify.value(p.name, .{}, wr) catch return;
        wr.writeAll(",\"path\":") catch return;
        std.json.Stringify.value(p.path, .{}, wr) catch return;
        wr.writeAll(",\"root\":") catch return;
        std.json.Stringify.value(p.root, .{}, wr) catch return;
        wr.writeByte('}') catch return;
    }
    wr.writeAll("],\"models\":[") catch return;
    for (models.opts, 0..) |m, i| {
        if (i > 0) wr.writeByte(',') catch return;
        wr.writeAll("{\"id\":") catch return;
        std.json.Stringify.value(m.id, .{}, wr) catch return;
        wr.writeAll(",\"label\":") catch return;
        std.json.Stringify.value(m.label, .{}, wr) catch return;
        wr.writeByte('}') catch return;
    }
    wr.writeAll("],\"defaultModel\":") catch return;
    std.json.Stringify.value(models.default_id, .{}, wr) catch return;
    wr.writeAll(",\"sessions\":[") catch return;
    for (live.items, 0..) |sess, i| {
        if (i > 0) wr.writeByte(',') catch return;
        wr.writeAll("{\"id\":") catch return;
        std.json.Stringify.value(sess.id[0..], .{}, wr) catch return;
        wr.writeAll(",\"project\":") catch return;
        std.json.Stringify.value(sess.project, .{}, wr) catch return;
        wr.writeAll(",\"path\":") catch return;
        std.json.Stringify.value(sess.path, .{}, wr) catch return;
        wr.writeAll(",\"model\":") catch return;
        std.json.Stringify.value(sess.model, .{}, wr) catch return;
        wr.writeByte('}') catch return;
    }
    wr.writeAll("]}") catch return;
    const text = w.toOwnedSlice() catch return respond(fd, "500 Internal Server Error", "", "{\"error\":\"internal\"}");
    respond(fd, "200 OK", "", text);
}

fn openRoute(s: *Server, fd: libc.fd_t, a: Allocator, body: []const u8, is_new: bool) void {
    const io = s.cfg.io;
    const Req = struct { path: []const u8 = "", root: []const u8 = "", name: []const u8 = "", model: []const u8 = "" };
    const v = std.json.parseFromSliceLeaky(Req, a, body, .{ .ignore_unknown_fields = true }) catch return respond(fd, "400 Bad Request", "", "{\"error\":\"bad body\"}");
    const roots = folders.load(a, io, s.cfg.home) catch return respond(fd, "500 Internal Server Error", "", "{\"error\":\"host-folders.json cannot be read\"}");
    // the model is settled before a folder is made for it: a refused open leaves nothing behind
    const models = modelsOf(a, io, s.cfg.home) catch return respond(fd, "500 Internal Server Error", "", "{\"error\":\"internal\"}");
    const model = if (v.model.len > 0) v.model else models.default_id;
    if (!modelKnown(a, io, s.cfg.home, model)) return respond(fd, "400 Bad Request", "", "{\"error\":\"unknown model\"}");
    var project: []const u8 = undefined;
    if (is_new) {
        project = folders.create(a, io, roots, v.root, v.name) catch |e| {
            return respond(fd, switch (e) {
                error.BadName => "400 Bad Request",
                error.NotAllowed => "403 Forbidden",
                error.PathAlreadyExists => "409 Conflict",
                error.FileNotFound => "404 Not Found",
                else => "500 Internal Server Error",
            }, "", switch (e) {
                error.BadName => "{\"error\":\"a name, not a path: no slash, .. or leading/trailing space\"}",
                error.NotAllowed => "{\"error\":\"not an approved folder\"}",
                error.PathAlreadyExists => "{\"error\":\"there is already a folder with that name\"}",
                error.FileNotFound => "{\"error\":\"no such folder\"}",
                else => "{\"error\":\"internal\"}",
            });
        };
        const p0 = a.dupeSentinel(u8, project, 0) catch return respond(fd, "500 Internal Server Error", "", "{\"error\":\"internal\"}");
        const r = std.process.run(a, io, .{ .argv = &.{ "git", "init", "-q" }, .cwd = .{ .path = p0 } }) catch null;
        if (r == null or !r.?.term.success()) {
            var w: std.Io.Writer.Allocating = .init(a);
            w.writer.writeAll("{\"error\":\"folder made, but git init failed\",\"path\":") catch return respond(fd, "502 Bad Gateway", "", "{\"error\":\"folder made, but git init failed\"}");
            std.json.Stringify.value(project, .{}, &w.writer) catch {};
            w.writer.writeByte('}') catch {};
            const ebdy = w.toOwnedSlice() catch return respond(fd, "502 Bad Gateway", "", "{\"error\":\"folder made, but git init failed\"}");
            return respond(fd, "502 Bad Gateway", "", ebdy);
        }
    } else {
        project = folders.resolveOpen(a, io, roots, v.path) catch |e| {
            return respond(fd, switch (e) {
                error.NotAllowed => "403 Forbidden",
                error.FileNotFound => "404 Not Found",
                else => "500 Internal Server Error",
            }, "", switch (e) {
                error.NotAllowed => "{\"error\":\"not an approved folder, nor directly inside one\"}",
                error.FileNotFound => "{\"error\":\"no such folder\"}",
                else => "{\"error\":\"internal\"}",
            });
        };
    }
    var sess_id_copy: [32]u8 = undefined;
    spawnSession(s, project, model, &sess_id_copy) catch |e| {
        return respond(fd, if (e == error.TooManySessions) "503 Service Unavailable" else "502 Bad Gateway", "", if (e == error.TooManySessions) "{\"error\":\"too many chats running\"}" else "{\"error\":\"the chat did not start\"}");
    };
    var ub: [512]u8 = undefined;
    const url = std.fmt.bufPrint(&ub, "/s/{s}/remote", .{sess_id_copy[0..]}) catch return respond(fd, "500 Internal Server Error", "", "{\"error\":\"internal\"}");
    var w: std.Io.Writer.Allocating = .init(a);
    const wr = &w.writer;
    wr.writeAll("{\"id\":") catch return;
    std.json.Stringify.value(sess_id_copy[0..], .{}, wr) catch return;
    wr.writeAll(",\"url\":") catch return;
    std.json.Stringify.value(url, .{}, wr) catch return;
    wr.writeAll(",\"project\":") catch return;
    std.json.Stringify.value(std.fs.path.basename(project), .{}, wr) catch return;
    wr.writeAll(",\"model\":") catch return;
    std.json.Stringify.value(model, .{}, wr) catch return;
    wr.writeByte('}') catch return;
    const out = w.toOwnedSlice() catch return respond(fd, "500 Internal Server Error", "", "{\"error\":\"internal\"}");
    respond(fd, "200 OK", "", out);
}

fn closeRoute(s: *Server, fd: libc.fd_t, a: Allocator, body: []const u8) void {
    const Req = struct { id: []const u8 };
    const v = std.json.parseFromSliceLeaky(Req, a, body, .{ .ignore_unknown_fields = true }) catch return respond(fd, "400 Bad Request", "", "{\"error\":\"bad body\"}");
    if (!s.closeSession(v.id)) return respond(fd, "404 Not Found", "", "{\"error\":\"no such chat\"}");
    respond(fd, "200 OK", "", "{\"ok\":true}");
}

// ---- the page (remote_srv's serving, for /host and the chat page) ----

fn pageEntry(s: *Server, target: []const u8) ?*const ui_embed.Entry {
    var buf: [4096]u8 = undefined;
    const rel = static_ui.path(target, &buf) catch return null;
    if (s.cfg.ui.get(rel)) |e| return e;
    const t = std.mem.trimEnd(u8, rel, "/");
    if (std.mem.eql(u8, t, "host")) return s.cfg.ui.get("index.html");
    if (parseSessPath(target[0..(std.mem.indexOfScalar(u8, target, '?') orelse target.len)])) |p| {
        if (p.sub.len == 0) return s.cfg.ui.get("index.html");
    }
    return null;
}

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

// ---- socket plumbing (remote_srv.zig's patterns, bound tighter) ----

fn bodyOf(s: *Server, fd: libc.fd_t, a: Allocator, buf: *std.ArrayList(u8), head: []const u8, head_end: usize, cl: usize) ?[]const u8 {
    if (std.ascii.eqlIgnoreCase(hdr(head, "Expect") orelse "", "100-continue")) _ = put(fd, "HTTP/1.1 100 Continue\r\n\r\n");
    const deadline = monoMs(s.cfg.io) + read_ms;
    while (buf.items.len < head_end + cl) if (!more(s, fd, a, buf, deadline)) return null;
    return buf.items[head_end..][0..cl];
}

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

/// remote_srv.zig's gate, for this server's bound addresses: loopback and Tailscale.
fn gateOk(s: *Server, head: []const u8) bool {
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
    if (access.hostOk(.loopback, val)) return true;
    if (access.hostOk(.tailscale, val)) return true;
    const h = hostPart(val) orelse return false;
    const a4 = access.parse4(h) orelse return false;
    for (bound) |b| if (std.meta.eql(a4, b)) return true;
    return false;
}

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

fn peerKind(fd: libc.fd_t) ?enum { loopback, tailscale } {
    const p = access.ofFd(fd);
    if (p == .loopback) return .loopback;
    if (p == .tailscale or p == .owner) return .tailscale;
    return null;
}

/// The only addresses this server ever binds: loopback, and this machine's Tailscale address.
fn bindable(ad: [4]u8) bool {
    if (std.meta.eql(ad, [4]u8{ 127, 0, 0, 1 })) return true;
    const ts = access.test_addr orelse access.tailscaleAddr();
    return if (ts) |t| std.meta.eql(ad, t) else false;
}

/// Loopback first (the port is chosen there), then this machine's Tailscale address.
pub fn discover(a: Allocator) ![][4]u8 {
    var out: std.ArrayList([4]u8) = .empty;
    errdefer out.deinit(a);
    try out.append(a, .{ 127, 0, 0, 1 });
    if (access.tailscaleAddr()) |ts| {
        var dup = false;
        for (out.items) |x| if (std.meta.eql(x, ts)) {
            dup = true;
        };
        if (!dup) try out.append(a, ts);
    }
    return out.toOwnedSlice(a);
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
    _ = it.lines.next();
    return it;
}

fn hdr(head: []const u8, name: []const u8) ?[]const u8 {
    var it = hdrs(head);
    while (it.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.val;
    return null;
}

/// Our cookie in a request's Cookie header.
fn cookieValue(head: []const u8, name: []const u8) ?[]const u8 {
    return cookieHeader(head, name, "Cookie");
}

/// Our cookie in a response's Set-Cookie header (as the child signs in).
fn setCookieValue(head: []const u8, name: []const u8) ?[]const u8 {
    return cookieHeader(head, name, "Set-Cookie");
}

fn cookieHeader(head: []const u8, name: []const u8, want: []const u8) ?[]const u8 {
    var it = hdrs(head);
    while (it.next()) |h| {
        if (!std.ascii.eqlIgnoreCase(h.name, want)) continue;
        var parts = std.mem.splitScalar(u8, h.val, ';');
        while (parts.next()) |part| {
            const kv = std.mem.trim(u8, part, " \t");
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
            if (std.mem.eql(u8, std.mem.trim(u8, kv[0..eq], " \t"), name))
                return std.mem.trim(u8, kv[eq + 1 ..], " \t");
        }
    }
    return null;
}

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

test "host_srv more: the deadline stands even when data is already waiting" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var auth: Auth = .{ .secret = @splat(0) };
    var srv: Server = .{ .cfg = .{ .gpa = a, .io = io, .home = "", .auth = &auth } };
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
