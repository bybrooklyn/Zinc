const std = @import("std");
const config = @import("../../../config.zig");
const libc = @import("../../../operating_systems/pc.zig").c;
const http = @import("../../../server/api/http.zig");
const running = @import("running.zig");
const hc = @import("hclient.zig");
const os_mod = @import("../../../operating_systems/os.zig");

const setenv = @import("../../../operating_systems/pc.zig").setenv;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;
extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn setsid() c_int;
extern "c" fn kill(pid: c_int, sig: c_int) c_int;
extern "c" fn strerror(errnum: c_int) [*:0]const u8;
extern "c" fn dprintf(fd: c_int, format: [*:0]const u8, ...) c_int;
pub extern "c" fn flock(fd: c_int, op: c_int) c_int;

pub const zinc_model = http.model_id;
pub const pi_model = "zinc/" ++ http.model_id;
pub const start_timeout_s: u64 = 600;

pub const Agent = enum { claude, codex, pi, hermes, opencode };

pub const LaunchSpec = struct {
    binary: [:0]const u8,
    env_hint: []const u8,
    default_url: []const u8,
};

/// The context a harness is told: the running server's own, at most this. It makes room as it nears
/// that size, and past 200K a reply is slow and seldom fits the RAM, whatever --ctx says.
const ctx_told_most = 200_000;

fn told(ctx: ?usize) ?usize {
    return @min(ctx orelse return null, ctx_told_most);
}

/// The exact env vars `zn <agent>` sets, as `KEY=value` (value not NUL-terminated). `ctx`: the
/// running server's context (null: not known yet).
pub fn agentEnv(a: std.mem.Allocator, agent: Agent, port: u16, ctx: ?usize) ![]const [2][]const u8 {
    const base = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{port});
    const v1 = if (agent != .claude) try std.fmt.allocPrint(a, "{s}/v1", .{base}) else base;
    if (agent == .claude) {
        const rows = [_][2][]const u8{
            .{ "ANTHROPIC_BASE_URL", base },
            .{ "ANTHROPIC_AUTH_TOKEN", "zinc" },
            .{ "ANTHROPIC_MODEL", zinc_model },
            .{ "ANTHROPIC_SMALL_FAST_MODEL", zinc_model },
            .{ "ANTHROPIC_DEFAULT_HAIKU_MODEL", zinc_model },
            .{ "ANTHROPIC_DEFAULT_SONNET_MODEL", zinc_model },
            .{ "ANTHROPIC_DEFAULT_OPUS_MODEL", zinc_model },
            .{ "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "1" },
        };
        const n = told(ctx) orelse return a.dupe([2][]const u8, &rows);
        // it does not know the model, and would take a size of its own for it
        return a.dupe([2][]const u8, &(rows ++ [_][2][]const u8{.{ "CLAUDE_CODE_MAX_CONTEXT_TOKENS", try std.fmt.allocPrint(a, "{d}", .{n}) }}));
    }
    return a.dupe([2][]const u8, &.{ .{ "OPENAI_BASE_URL", v1 }, .{ "OPENAI_API_KEY", "zinc" } });
}

pub fn envHint(a: std.mem.Allocator, agent: Agent, port: u16, ctx: ?usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (try agentEnv(a, agent, port, ctx), 0..) |kv, i| {
        if (i > 0) try out.append(a, ' ');
        try out.print(a, "{s}={s}", .{ kv[0], kv[1] });
    }
    return out.items;
}

/// pi's argv prefix: `--model zinc/<model>` unless the user passed their own
/// `--model` (or `--model=...`).
pub fn piModelArgs(args: []const []const u8) []const []const u8 {
    for (args, 0..) |x, i| {
        if (std.mem.eql(u8, x, "--")) break;
        if (std.mem.eql(u8, x, "--model") and i + 1 < args.len) return &.{};
        if (std.mem.startsWith(u8, x, "--model=")) return &.{};
    }
    return &.{ "--model", pi_model };
}

pub const ServeSpawn = struct {
    argv: []const []const u8,
    log_path: []const u8,
    scoped: bool,
};

/// `zn serve --port <port> [serve_args...]`, wrapped when possible:
/// systemd-run --user --scope -p MemoryMax=22G -p MemorySwapMax=0.
/// Linux only when `systemd-run` is on PATH; plain otherwise (macOS included).
pub fn serveSpawnArgv(a: std.mem.Allocator, exe: []const u8, port: u16, serve_args: []const []const u8, use_systemd: bool) ![]const []const u8 {
    var v: std.ArrayList([]const u8) = .empty;
    // --quiet: systemd-run's "Running as unit" line otherwise garbles the
    // serve log (two writers, independent offsets).
    if (use_systemd) try v.appendSlice(a, &.{ "systemd-run", "--user", "--scope", "--quiet", "-p", "MemoryMax=22G", "-p", "MemorySwapMax=0", "--" });
    try v.append(a, exe);
    try v.append(a, "serve");
    try v.append(a, "--port");
    try v.append(a, try std.fmt.allocPrint(a, "{d}", .{port}));
    try v.appendSlice(a, serve_args);
    return v.items;
}

fn onPath(io: std.Io, a: std.mem.Allocator, name: []const u8) bool {
    const path = std.mem.span(libc.getenv("PATH") orelse "/usr/bin:/bin");
    var it = std.mem.tokenizeScalar(u8, path, ':');
    while (it.next()) |d| {
        const p = std.fs.path.join(a, &.{ d, name }) catch return false;
        defer a.free(p);
        std.Io.Dir.cwd().access(io, p, .{ .execute = true }) catch continue;
        return true;
    }
    return false;
}

pub fn systemdWanted(io: std.Io, a: std.mem.Allocator) bool {
    if (@import("builtin").os.tag != .linux) return false;
    if (libc.getenv("ZINC_NO_SCOPE") != null) return false;
    // systemd-run --user needs the user bus; without XDG_RUNTIME_DIR /
    // DBUS_SESSION_BUS_ADDRESS it dies instantly ("Failed to connect to user
    // scope bus ..."). Say so by going plain instead of failing.
    if (libc.getenv("XDG_RUNTIME_DIR") == null and libc.getenv("DBUS_SESSION_BUS_ADDRESS") == null) return false;
    return onPath(io, a, "systemd-run");
}

/// The detached `zn serve` to start (log at ~/.zinc/serve.log).
pub fn serveSpawn(io: std.Io, a: std.mem.Allocator, home: []const u8, port: u16, serve_args: []const []const u8) !ServeSpawn {
    // selfExe points into this stack buffer: dupe it, or the returned argv
    // holds poisoned bytes and execvp fails before the child writes a byte.
    var eb: [std.fs.max_path_bytes]u8 = undefined;
    const exe = dupeExe: {
        const got = os_mod.selfExe(&eb) orelse break :dupeExe try a.dupe(u8, "zn");
        break :dupeExe try a.dupe(u8, got);
    };
    const scoped = systemdWanted(io, a);
    return .{
        .argv = try serveSpawnArgv(a, exe, port, serve_args, scoped),
        .log_path = try std.fmt.allocPrint(a, "{s}/{s}/serve.log", .{ home, config.dataDirName(io, home) }),
        .scoped = scoped,
    };
}

pub const ServerDecision = enum { alive, start, start_failed };

/// Whether a dead server must be started. Pure core of start-if-dead (mockable).
pub fn decideStart(alive: bool) ServerDecision {
    return if (alive) .alive else .start;
}

/// /health names our engine, so another process on the port does not fool us.
pub fn serverAlive(a: std.mem.Allocator, port: u16) bool {
    _ = http.isServerAlive(port);
    return running.probe(a, port) != null;
}

pub fn logTail(io: std.Io, a: std.mem.Allocator, path: []const u8, max: usize) []const u8 {
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(4 << 20)) catch return "";
    if (raw.len <= max) return raw;
    const from = raw.len - max;
    const nl = std.mem.indexOfScalarPos(u8, raw, from, '\n') orelse return raw[from..];
    return raw[nl + 1 ..];
}

pub const win = @import("builtin").os.tag == .windows;
const wp = @import("../../../operating_systems/windows/win_proc.zig");

/// `loading`: the file it writes how far it is into (engine/memory_planner/loading.zig).
pub fn spawnDetached(io: std.Io, a: std.mem.Allocator, argv: []const []const u8, log_path: []const u8, loading: ?[:0]const u8) !Detached {
    if (win) {
        var f = std.Io.Dir.cwd().createFile(io, log_path, .{ .truncate = true }) catch return error.LogOpenFailed;
        defer f.close(io);
        _ = wp.writeLogHeader(io, &f, argv);
        const child = try a.create(std.process.Child); // outlives this frame: pollChild and kill use it
        // a console of its own that nobody sees: Ctrl+C here, or this window closed, is not for the server
        child.* = std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .{ .file = f }, .stderr = .{ .file = f }, .create_no_window = true }) catch return error.SpawnFailed;
        return .{ .child = child };
    }
    // The log is opened here, before the fork: a child that cannot open it
    // used to _exit(127) in silence, and the parent could only say the exec
    // failed with an empty log tail. Failing here names the log instead.
    // mode matters: O_CREAT without one made a 000 file the owner cannot read
    // back, hiding every failure (the log stayed empty). APPEND: under
    // `systemd-run --scope` the grandchild writes through a fresh file
    // description at offset 0, which would overwrite earlier lines.
    // 0600: the argv may carry an --api-key
    const logp = try a.dupeSentinel(u8, log_path, 0);
    defer a.free(logp);
    const log = std.c.open(logp.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .APPEND = true }, @as(std.c.mode_t, 0o600));
    if (log < 0) return error.LogOpenFailed;
    _ = libc.fchmod(log, 0o600); // a log left by an older run keeps its old mode otherwise
    const forked = std.c.fork();
    if (forked != 0) {
        _ = std.c.close(log);
        return if (forked > 0) .{ .pid = forked } else error.SpawnFailed;
    }
    // child: new session, log as stdout+stderr from the first byte, detached
    // from the terminal. No chdir: the owner's cwd may hold relative paths in
    // --serve-args (e.g. --model ./m) and selfExe is absolute anyway.
    _ = setsid();
    // Post-fork in a possibly multithreaded parent (the test runner, or zn
    // after its io pool starts): the caller's allocator may hold a lock taken
    // at fork, so allocate with the lock-free page allocator instead.
    const pa = std.heap.page_allocator;
    _ = std.c.dup2(log, 1);
    _ = std.c.dup2(log, 2);
    const devnull = std.c.open("/dev/null", .{ .ACCMODE = .RDONLY });
    if (devnull >= 0) {
        _ = std.c.dup2(devnull, 0);
        if (devnull > 2) _ = std.c.close(devnull);
    }
    if (log > 2) _ = std.c.close(log);
    _ = unsetenv("ZINC_PARENT_PID");
    if (loading) |p| _ = @import("../../../operating_systems/pc.zig").setenv("ZINC_LOADING", p, 1); // (in the child alone: what a chat runs is not to have it)
    const zargs = pa.alloc(?[*:0]u8, argv.len + 1) catch std.c._exit(127);
    for (argv, 0..) |x, i| zargs[i] = (pa.dupeSentinel(u8, x, 0) catch std.c._exit(127)).ptr;
    // must be NULL: pointing at "" adds a phantom empty argument that
    // zn serve rejects as an unknown flag
    zargs[argv.len] = null;
    _ = dprintf(2, "zn-serve: starting %s", zargs[0].?);
    var hide = false; // the value after --api-key stays out of the log
    for (zargs[0..argv.len]) |z| {
        const arg = std.mem.span(z.?);
        if (hide) {
            _ = dprintf(2, " [***]");
            hide = false;
        } else if (std.mem.startsWith(u8, arg, "--api-key=")) {
            _ = dprintf(2, " [--api-key=***]");
        } else {
            _ = dprintf(2, " [%s]", z.?);
            hide = std.mem.eql(u8, arg, "--api-key");
        }
    }
    _ = dprintf(2, "\n");
    _ = execvp(zargs[0].?, @ptrCast(zargs.ptr));
    _ = dprintf(2, "zn-serve: execvp %s failed: %s\n", zargs[0].?, strerror(std.c._errno().*));
    std.c._exit(127);
    unreachable;
}

pub const ChildEnd = union(enum) { running, exited: u8, signaled: u8 };

const Detached = union(enum) { pid: libc.pid_t, child: *std.process.Child };

pub fn pollChild(d: Detached) ?ChildEnd {
    switch (d) {
        .pid => |pid| {
            if (win) return null; // unreachable: Windows children only
            if (pid <= 0) return ChildEnd{ .exited = 127 };
            var status: c_int = 0;
            if (std.c.waitpid(pid, &status, std.c.W.NOHANG) != pid) return null;
            const s: u32 = @bitCast(status);
            if (std.c.W.IFEXITED(s)) return .{ .exited = @intCast(std.c.W.EXITSTATUS(s)) };
            if (std.c.W.IFSIGNALED(s)) return .{ .signaled = @intCast(s & 0x7f) };
            return .{ .exited = 127 };
        },
        .child => |ch| {
            if (!win) return null; // unreachable: Windows children only
            const h: *anyopaque = @ptrCast(ch.id.?);
            if (!wp.waitExit(h, 0)) return null;
            var code: u32 = 0;
            _ = wp.exitCode(h, &code);
            return .{ .exited = @intCast(@min(code, 255)) };
        },
    }
}

fn signalName(s: u8) []const u8 {
    return switch (s) {
        1 => "SIGHUP",
        2 => "SIGINT",
        6 => "SIGABRT",
        9 => "SIGKILL",
        11 => "SIGSEGV",
        15 => "SIGTERM",
        else => "signal",
    };
}

/// How the child ended, with its number: an exit code, or a signal (9: the system
/// ended it, most likely because memory ran out).
fn endText(a: std.mem.Allocator, end: ChildEnd) []const u8 {
    return switch (end) {
        .running => "still running",
        .exited => |c| switch (c) {
            0 => "exited 0 without listening",
            127 => "exited 127 (exec failed)",
            else => std.fmt.allocPrint(a, "exited {d}", .{c}) catch "exited nonzero",
        },
        .signaled => |s| if (s == 9)
            "killed by SIGKILL while it loaded (most likely because memory ran out)"
        else
            std.fmt.allocPrint(a, "killed by {s} ({d})", .{ signalName(s), s }) catch "killed by a signal",
    };
}

/// A scoped start that died on the user bus: the one retry-without-scope case.
pub fn scopeBusFailure(tail: []const u8) bool {
    return std.mem.indexOf(u8, tail, "Failed to connect to user") != null or
        std.mem.indexOf(u8, tail, "Failed to connect to bus") != null or
        std.mem.indexOf(u8, tail, "not defined (consider") != null;
}

/// Take the start lock (`<home>/.zinc/serve-start.lock`, held while its holder
/// starts the server and waits for /health). -1 when unavailable: start anyway.
/// `lock_busy`: another launcher has it.
pub fn startLock(io: std.Io, a: std.mem.Allocator, home: []const u8) c_int {
    if (@import("builtin").os.tag == .windows) return -1;
    const raw = std.fmt.allocPrint(a, "{s}/{s}/serve-start.lock", .{ home, config.dataDirName(io, home) }) catch return -1;
    const path = a.dupeSentinel(u8, raw, 0) catch return -1;
    defer a.free(path);
    defer a.free(raw);
    const fd = std.c.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return -1;
    if (flock(fd, 2 | 4) != 0) { // LOCK_EX | LOCK_NB
        const busy = std.c._errno().* == @backingInt(std.c.E.AGAIN);
        _ = std.c.close(fd);
        return if (busy) lock_busy else -1;
    }
    return fd;
}

const lock_busy = -2;

/// The start lock, once the other launcher is done; null: a server answers by now. (One whose
/// launcher was stopped with Ctrl+C has the lock for as long as it runs: it is looked for, too.)
pub fn lockOrServer(io: std.Io, a: std.mem.Allocator, home: []const u8, port: u16, o: EnsureOpts) !?c_int {
    const loading = try std.fmt.allocPrint(a, "{s}/{s}/serve.loading", .{ home, config.dataDirName(io, home) });
    while (true) {
        const fd = startLock(io, a, home);
        if (fd != lock_busy) return fd;
        if (serverAlive(a, port)) return null;
        if (o.load) |l| {
            l.set(loadingState(io, a, loading));
            if (l.quit.load(.acquire)) return null;
        }
        std.Io.sleep(io, .fromMilliseconds(@intCast(o.poll_ms)), .awake) catch {};
    }
}

fn loadingState(io: std.Io, a: std.mem.Allocator, path: []const u8) @import("../../../engine/memory_planner/loading.zig").State {
    const t = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(256)) catch return .{};
    return @import("../../../engine/memory_planner/loading.zig").parse(t) orelse .{};
}

pub fn startUnlock(fd: c_int) void {
    if (fd < 0 or win) return;
    _ = flock(fd, 8); // LOCK_UN
    _ = std.c.close(fd);
}

/// Start `zn serve` detached and wait for /health. False (with the reason and
/// the log tail on `out`) when it never comes up: the caller must not exec
/// the agent. A systemd scope that dies on the user bus is retried plain
/// once (no 22G cap then; said out loud).
pub fn ensureServer(io: std.Io, a: std.mem.Allocator, home: []const u8, port: u16, serve_args: []const []const u8, out: *std.Io.Writer) !bool {
    return ensureServerOpts(io, a, home, port, serve_args, out, .{});
}

/// Test seam for autostart's fake server: exe override, timeout, poll interval.
pub const EnsureOpts = struct {
    exe_override: ?[]const u8 = null,
    /// A chat starts it by itself: it ends when unused (server/unused.zig).
    own: bool = false,
    timeout_s: u64 = start_timeout_s,
    poll_ms: u64 = 250,
    /// Is told how far it is, in place of the lines here, and can end it (chat/loading.zig).
    load: ?*@import("../../terminal_chat/screen/loading.zig").Load = null,
    /// Why it did not come up, ready to stand behind "did not start: "; for who tells it himself.
    why: ?*[]const u8 = null,
    /// /model qwen force: skip the soft guards -- the chat's memory estimate and a Mac's
    /// busy estimate (begin.zig), the 22G systemd cap here, and in the server auto-lite
    /// and the Mac busy refusal (ram_budget.zig, mac_start.zig, by --force).
    /// Kept, because they cannot load a model at all or would corrupt the start: a taken
    /// port, the start lock, a missing model, and the smallest RAM budget the engine can
    /// split (its refusal, with numbers, is in the log). VRAM and pressure only degrade
    /// a run (0 expert slots, experts unlocked); force does not change them.
    force: bool = false,

    fn because(o: EnsureOpts, s: []const u8) void {
        if (o.why) |p| p.* = s;
    }
};

/// The server's last word in its log, without its own mark: what to do about it stands indented under it.
/// A log with only indented lines gives the last of those.
pub fn lastWord(log: []const u8) []const u8 {
    var last: []const u8 = "";
    var any: []const u8 = "";
    var it = std.mem.tokenizeAny(u8, log, "\r\n");
    while (it.next()) |l| {
        const s = std.mem.trim(u8, l, " \t");
        if (s.len > 0 and !std.mem.startsWith(u8, s, "zn-serve: starting")) {
            any = s;
            if (l[0] != ' ' and l[0] != '\t') last = s;
        }
    }
    if (last.len == 0) last = any;
    for ([_][]const u8{ "zn serve: ", "zn: ", "error: " }) |x| if (std.mem.startsWith(u8, last, x)) {
        last = last[x.len..];
    };
    return last;
}

/// Why it did not come up: how the child ended, and the log's last line (a guard's
/// refusal, with its numbers, when one spoke). Never empty.
pub fn endWhy(a: std.mem.Allocator, end: ChildEnd, log: []const u8) []const u8 {
    const status = endText(a, end);
    const last = lastWord(log);
    if (last.len == 0)
        return std.fmt.allocPrint(a, "{s}; its log has no line past the starting line", .{status}) catch status;
    const cut = last[0..@min(last.len, 240)];
    return std.fmt.allocPrint(a, "{s}; last line of its log: {s}{s}", .{ status, cut, if (last.len > cut.len) "…" else "" }) catch last;
}

pub fn ensureServerOpts(io: std.Io, a: std.mem.Allocator, home: []const u8, port: u16, serve_args: []const []const u8, out: *std.Io.Writer, o: EnsureOpts) !bool {
    const dir0 = try std.fmt.allocPrint(a, "{s}/{s}", .{ home, config.dataDirName(io, home) });
    std.Io.Dir.cwd().createDirPath(io, dir0) catch {};
    // two launchers racing a dead server would both spawn `zn serve`, and both
    // load the model before one of them fails to bind: serialize the start and
    // re-probe once the lock is ours (the other one may have brought it up).
    const lock = try lockOrServer(io, a, home, port, o) orelse return true;
    defer startUnlock(lock);
    if (serverAlive(a, port)) return true;
    running.waitForOld(io, a, home, port);
    // (else it is found out only when all of the model is loaded)
    if (@import("../../setup/friendly.zig").portTaken(a, port)) |s| {
        o.because(s);
        try out.print("zn: {s}\n", .{s});
        try out.flush();
        return false;
    }
    var attempt: u8 = 0;
    var last_why: []const u8 = "";
    while (attempt < 2) : (attempt += 1) {
        // attempt 0: as decided (scoped when usable); attempt 1: plain retry
        var eb: [std.fs.max_path_bytes]u8 = undefined;
        const exe = if (o.exe_override) |ov| try a.dupe(u8, ov) else exe_blk: {
            const got = os_mod.selfExe(&eb) orelse break :exe_blk try a.dupe(u8, "zn");
            break :exe_blk try a.dupe(u8, got);
        };
        const scoped = attempt == 0 and !o.force and systemdWanted(io, a);
        var extra: std.ArrayList([]const u8) = .empty;
        if (o.own) try extra.append(a, "--own");
        if (o.force) try extra.append(a, "--force");
        const mine = if (extra.items.len > 0) try std.mem.concat(a, []const u8, &.{ serve_args, extra.items }) else serve_args;
        const argv = try serveSpawnArgv(a, exe, port, mine, scoped);
        const log_path = try std.fmt.allocPrint(a, "{s}/{s}/serve.log", .{ home, config.dataDirName(io, home) });
        if (attempt > 0) try out.print("\nzn: systemd scope unusable; retrying plain (no 22G cap)\n", .{});
        if (o.force and attempt == 0) try out.print("\nzn: forced start: no systemd scope (no 22G cap), and --force for the server\n", .{});
        const loading = try std.fmt.allocPrintSentinel(a, "{s}/{s}/serve.loading", .{ home, config.dataDirName(io, home) }, 0);
        if (o.load) |l| if (l.quit.load(.acquire)) {
            o.because("stopped before it started");
            return false;
        };
        if (o.load != null) {
            std.Io.Dir.cwd().deleteFile(io, loading) catch {};
        } else try out.print("zn: starting Zinc", .{});
        defer std.Io.Dir.cwd().deleteFile(io, loading) catch {};
        try out.flush();
        const detached = spawnDetached(io, a, argv, log_path, if (o.load != null) loading else null) catch |e| {
            if (e == error.LogOpenFailed) {
                o.because(try std.fmt.allocPrint(a, "the serve log {s} cannot be opened", .{log_path}));
                try out.print("\nzn: cannot open the serve log {s}; `zn serve` was not started. Fix it or remove it, then try again.\n", .{log_path});
            } else {
                o.because(std.fmt.allocPrint(a, "its program could not be run (see {s})", .{log_path}) catch "its program could not be run");
                try out.print("\nzn: could not start `zn serve` (see {s})\n", .{log_path});
            }
            try out.flush();
            return false;
        };
        if (o.load) |l| if (detached == .pid and !win) l.pid.store(@intCast(detached.pid), .release);
        const t0 = std.Io.Clock.awake.now(io);
        var next_report: u64 = 5;
        while (true) {
            if (serverAlive(a, port)) {
                const secs: u64 = @intCast(@divTrunc(t0.durationTo(std.Io.Clock.awake.now(io)).nanoseconds, std.time.ns_per_s));
                if (o.load == null) try out.print(" ready in {d} s\n", .{secs});
                try out.flush();
                return true;
            }
            const elapsed_s: u64 = @intCast(@divTrunc(t0.durationTo(std.Io.Clock.awake.now(io)).nanoseconds, std.time.ns_per_s));
            if (pollChild(detached)) |end| {
                const tail = logTail(io, a, log_path, 2048);
                const why = endWhy(a, end, tail);
                if (scoped and scopeBusFailure(tail)) { // -> plain retry
                    last_why = why;
                    break;
                }
                o.because(why);
                try out.print("\nzn: Zinc did not come up on 127.0.0.1:{d} ({s}). Last lines of {s}:\n{s}\n", .{ port, why, log_path, tail });
                try out.flush();
                return false;
            }
            const quit = if (o.load) |l| l.quit.load(.acquire) else false;
            if (quit or elapsed_s >= o.timeout_s) {
                const reaped = pollChild(detached) != null; // reap state is final now either way
                if (!reaped) switch (detached) { // kill first: a failing write below must not leave it loading
                    // comptime: a Debug Windows build keeps the call, and its CRT has no kill
                    .pid => |p| if (!win) {
                        _ = kill(p, 15);
                    },
                    .child => |c| c.kill(io),
                };
                if (quit) {
                    o.because("stopped while it was loading");
                    return false;
                }
                const tail = logTail(io, a, log_path, 2048);
                const last = lastWord(tail);
                o.because(std.fmt.allocPrint(a, "it was not ready after {d} s and was killed; last line of its log: {s}", .{ o.timeout_s, if (last.len > 0) last else "(none)" }) catch "it was not ready in time and was killed");
                try out.print("\nzn: Zinc did not come up on 127.0.0.1:{d} within {d} s (killed it). Last lines of {s}:\n{s}\nRun it by hand to see the full error: zn serve --port {d}\n", .{ port, o.timeout_s, log_path, tail, port });
                try out.flush();
                return false;
            }
            if (o.load) |l| l.set(loadingState(io, a, loading)) else if (elapsed_s >= next_report) {
                next_report = elapsed_s + 5;
                try out.print("\rzn: starting Zinc… {d} s (log {s})\x1b[K", .{ elapsed_s, log_path });
                try out.flush();
            }
            std.Io.sleep(io, .fromMilliseconds(@intCast(o.poll_ms)), .awake) catch {};
        }
    }
    o.because(if (last_why.len > 0) last_why else "its server did not come up; its log has no line past the starting line");
    return false;
}

pub fn splitServeArgs(args: []const []const u8) struct { rest: []const []const u8, serve: []const []const u8 } {
    for (args, 0..) |x, i| {
        if (std.mem.eql(u8, x, "--serve-args")) return .{ .rest = args[0..i], .serve = if (i + 1 < args.len) args[i + 1 ..] else &.{} };
    }
    return .{ .rest = args, .serve = &.{} };
}

pub fn specFor(agent: Agent) LaunchSpec {
    return switch (agent) {
        .claude => .{
            .binary = "claude",
            .env_hint = "ANTHROPIC_BASE_URL=http://127.0.0.1:8080 ANTHROPIC_AUTH_TOKEN=zinc ANTHROPIC_MODEL=qwen4-35b-a3b ANTHROPIC_SMALL_FAST_MODEL=qwen4-35b-a3b ANTHROPIC_DEFAULT_HAIKU_MODEL=qwen4-35b-a3b ANTHROPIC_DEFAULT_SONNET_MODEL=qwen4-35b-a3b ANTHROPIC_DEFAULT_OPUS_MODEL=qwen4-35b-a3b CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1",
            .default_url = "http://127.0.0.1:8080",
        },
        .codex => .{
            .binary = "codex",
            .env_hint = "OPENAI_BASE_URL=http://127.0.0.1:8080/v1 OPENAI_API_KEY=zinc",
            .default_url = "http://127.0.0.1:8080/v1",
        },
        .pi => .{
            .binary = "pi",
            .env_hint = "OPENAI_BASE_URL=http://127.0.0.1:8080/v1 OPENAI_API_KEY=zinc",
            .default_url = "http://127.0.0.1:8080/v1",
        },
        .opencode => .{
            .binary = "opencode",
            .env_hint = "OPENCODE_CONFIG_CONTENT='{\"provider\":{\"zinc\":...}}'",
            .default_url = "http://127.0.0.1:8080/v1",
        },
        .hermes => .{
            .binary = "hermes",
            .env_hint = "OPENAI_BASE_URL=http://127.0.0.1:8080/v1 OPENAI_API_KEY=zinc",
            .default_url = "http://127.0.0.1:8080/v1",
        },
    };
}

pub fn persistPiConfig(io: std.Io, home: []const u8, port: u16, ctx: ?usize, out: *std.Io.Writer) !void {
    var dir_buf: [512]u8 = undefined;
    const dir_path = try std.fmt.bufPrint(&dir_buf, "{s}/.pi/agent", .{home});
    try std.Io.Dir.cwd().createDirPath(io, dir_path);

    var file_buf: [512]u8 = undefined;
    const file_path = try std.fmt.bufPrint(&file_buf, "{s}/models.json", .{dir_path});

    var json_buf: [1024]u8 = undefined;
    var size_buf: [96]u8 = undefined; // without it Pi takes 128,000, and room for a reply of 16,384
    const sizes = if (told(ctx)) |n| try std.fmt.bufPrint(&size_buf, ", \"contextWindow\": {d}, \"maxTokens\": {d}", .{ n, @min(n, 16384) }) else "";
    const zinc = try std.fmt.bufPrint(&json_buf, "{{\"baseUrl\": \"http://127.0.0.1:{d}/v1\", \"apiKey\": \"zinc\", \"api\": \"openai-completions\", \"models\": [{{\"id\": \"qwen4-35b-a3b\", \"name\": \"Qwen4-35B-A3B (zinc local)\"{s}}}]}}", .{ port, sizes });
    // the user's other providers stay: only providers.zinc is set
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var root: std.json.Value = .{ .object = .empty };
    if (std.Io.Dir.cwd().readFileAlloc(io, file_path, a, .limited(4 << 20))) |old| {
        root = std.json.parseFromSliceLeaky(std.json.Value, a, old, .{}) catch return error.PiConfigNotJson;
        if (root != .object) return error.PiConfigNotJson;
    } else |e| if (e != error.FileNotFound) return e;
    const gp = try root.object.getOrPut(a, "providers");
    if (!gp.found_existing or gp.value_ptr.* != .object) gp.value_ptr.* = .{ .object = .empty };
    try gp.value_ptr.object.put(a, "zinc", try std.json.parseFromSliceLeaky(std.json.Value, a, zinc, .{}));
    const content = try std.json.Stringify.valueAlloc(a, root, .{ .whitespace = .indent_2 });
    const tmp = try std.fmt.allocPrint(a, "{s}.zinc-tmp", .{file_path});
    { // 0600: the file holds the user's other providers' keys; a plain writeFile makes it 0644
        const f = try std.Io.Dir.cwd().createFile(io, tmp, .{ .permissions = if (win) .default_file else .fromMode(0o600) });
        defer f.close(io);
        if (!win) _ = libc.fchmod(f.handle, 0o600);
        try f.writeStreamingAll(io, content);
    }
    try std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), file_path, io);
    try out.print("zn: wrote permanent pi provider config -> {s}\n", .{file_path});
    try out.flush();
}

/// Codex settings for zinc: our server as a Responses provider, and everything that adds
/// tools or prompt text a local model cannot afford off (MCP servers, apps, memories, ...).
/// MCP server names come from ~/.codex/config.toml (or $CODEX_HOME).
fn codexArgs(io: std.Io, a: std.mem.Allocator, port: u16) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    try list.appendSlice(a, &.{ "-m", http.model_id, "-c", "model_provider=zinc", "-c", "model_providers.zinc.name=zinc" });
    try list.appendSlice(a, &.{ "-c", try std.fmt.allocPrint(a, "model_providers.zinc.base_url=http://127.0.0.1:{d}/v1", .{port}) });
    try list.appendSlice(a, &.{ "-c", "model_providers.zinc.wire_api=responses", "-c", "web_search=disabled", "-c", "agents.enabled=false" });
    for ([_][]const u8{ "apps", "memories", "goals", "plugins", "image_generation", "browser_use", "computer_use", "in_app_browser" }) |f| {
        try list.appendSlice(a, &.{ "--disable", f });
    }
    const home = if (libc.getenv("CODEX_HOME")) |h| try a.dupe(u8, std.mem.span(h)) else try std.fmt.allocPrint(a, "{s}/.codex", .{@import("../../../config.zig").homeDir()});
    const cfg_path = try std.fmt.allocPrint(a, "{s}/config.toml", .{home});
    const cfg = std.Io.Dir.cwd().readFileAlloc(io, cfg_path, a, .limited(4 << 20)) catch return list.items;
    for (try mcpServers(a, cfg)) |name| {
        if (!bareKey(name)) { // codex -c splits the path on dots and takes no quotes: it would invent a broken server
            std.debug.print("zn: MCP server \"{s}\" has a name zn cannot switch off for codex; it stays on\n", .{name});
            continue;
        }
        try list.appendSlice(a, &.{ "-c", try std.fmt.allocPrint(a, "mcp_servers.{s}.enabled=false", .{name}) });
    }
    if (hasInlineMcp(cfg)) std.debug.print("zn: config.toml sets mcp_servers as an inline table; zn cannot switch those servers off\n", .{});
    return list.items;
}

/// The context the running server refuses requests at: /props default_generation_settings.n_ctx
/// (http.contextSize, the limit conv_turn and http.zig check prompts against). Null: not asked/known.
fn serverContext(io: std.Io, a: std.mem.Allocator, port: u16) ?usize {
    const t = running.target(io, a, @import("../../../config.zig").homeDir());
    const r = hc.fetch(a, "GET", port, "/props", t.key, "", 3) catch return null;
    return if (r.status == 200) ctxOfProps(a, r.body) else null;
}

pub fn ctxOfProps(a: std.mem.Allocator, body: []const u8) ?usize {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{}) catch return null;
    if (v != .object) return null;
    const d = v.object.get("default_generation_settings") orelse return null;
    if (d != .object) return null;
    const n = d.object.get("n_ctx") orelse return null;
    return if (n == .integer and n.integer > 0) @intCast(n.integer) else null;
}

/// opencode settings for zinc: an OpenAI-compatible provider pointing here as the model, and
/// the user's MCP servers (from ~/.config/opencode/opencode.json) switched off.
pub fn opencodeConfigCtx(io: std.Io, a: std.mem.Allocator, port: u16, ctx: ?usize) ![:0]const u8 {
    const limit = ctx orelse 1048576;
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{{\"model\":\"zinc/{s}\",\"provider\":{{\"zinc\":{{\"npm\":\"@ai-sdk/openai-compatible\",\"name\":\"zinc (local)\",\"options\":{{\"baseURL\":\"http://127.0.0.1:{d}/v1\",\"apiKey\":\"zinc\"}},\"models\":{{\"{s}\":{{\"name\":\"Qwen4-35B-A3B (zinc)\",\"limit\":{{\"context\":{d},\"output\":{d}}}}}}}}}}}", .{ http.model_id, port, http.model_id, limit, @min(limit, 32768) });
    const home = @import("../../../config.zig").homeDir();
    const path = try std.fmt.allocPrint(a, "{s}/.config/opencode/opencode.json", .{home});
    if (std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(4 << 20))) |raw| {
        try appendMcpOff(a, &out, raw);
    } else |_| {}
    try out.append(a, '}');
    return out.toOwnedSliceSentinel(a, 0);
}

/// `,"mcp":{NAME:{"enabled":false},...}` for every MCP server in the user's opencode.json text.
pub fn appendMcpOff(a: std.mem.Allocator, out: *std.ArrayList(u8), raw: []const u8) !void {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{}) catch return;
    if (v != .object) return;
    const m = v.object.get("mcp") orelse return;
    if (m != .object or m.object.count() == 0) return;
    try out.appendSlice(a, ",\"mcp\":{");
    var it = m.object.iterator();
    var first = true;
    while (it.next()) |kv| {
        if (!first) try out.append(a, ',');
        first = false;
        try out.print(a, "{f}:{{\"enabled\":false}}", .{std.json.fmt(kv.key_ptr.*, .{})});
    }
    try out.append(a, '}');
}

/// A name made only of what a bare TOML key allows.
pub fn bareKey(name: []const u8) bool {
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    return true;
}

/// One key segment at the start of `s` (bare, "basic" or 'literal'): its text and the rest.
fn keySegment(a: std.mem.Allocator, s: []const u8) ?struct { []const u8, []const u8 } {
    if (s.len == 0) return null;
    if (s[0] == '"') {
        var i: usize = 1;
        while (i < s.len and s[i] != '"') : (i += if (s[i] == '\\') @as(usize, 2) else 1) {}
        if (i >= s.len) return null;
        const v = std.json.parseFromSliceLeaky([]const u8, a, s[0 .. i + 1], .{}) catch return null;
        return .{ v, s[i + 1 ..] };
    }
    if (s[0] == '\'') {
        const e = std.mem.indexOfScalarPos(u8, s, 1, '\'') orelse return null;
        return .{ s[1..e], s[e + 1 ..] };
    }
    var i: usize = 0;
    while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '_' or s[i] == '-')) i += 1;
    return if (i == 0) null else .{ s[0..i], s[i..] };
}

/// `mcp_servers . NAME` at the start of `s` (spaces, quotes and dots as TOML allows): NAME and the rest.
fn mcpName(a: std.mem.Allocator, s: []const u8) ?struct { []const u8, []const u8 } {
    const k1 = keySegment(a, s) orelse return null;
    if (!std.mem.eql(u8, k1[0], "mcp_servers")) return null;
    const r = std.mem.trimStart(u8, k1[1], " \t");
    if (r.len == 0 or r[0] != '.') return null;
    const k2 = keySegment(a, std.mem.trimStart(u8, r[1..], " \t")) orelse return null;
    return if (k2[0].len == 0) null else .{ k2[0], k2[1] };
}

/// `mcp_servers = {...}` (an inline table of servers): not switched off, so the caller warns.
pub fn hasInlineMcp(toml: []const u8) bool {
    var lines = std.mem.splitScalar(u8, toml, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (!std.mem.startsWith(u8, line, "mcp_servers")) continue;
        const r = std.mem.trimStart(u8, line["mcp_servers".len..], " \t");
        if (r.len > 0 and r[0] == '=') return true;
    }
    return false;
}

/// Names of the MCP servers in a Codex config: `[mcp_servers.NAME]` tables (names may be quoted),
/// `mcp_servers.NAME.key = v` dotted keys, and `NAME = {...}` / `NAME.key = v` under `[mcp_servers]`.
pub fn mcpServers(a: std.mem.Allocator, toml: []const u8) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var in_mcp = false;
    var in_root = true; // before the first table header, dotted keys are top-level
    var lines = std.mem.splitScalar(u8, toml, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        var name: []const u8 = "";
        if (std.mem.startsWith(u8, line, "[") and !std.mem.startsWith(u8, line, "[[")) {
            const head = std.mem.trimStart(u8, line[1..], " \t");
            in_mcp = false;
            in_root = false;
            if (mcpName(a, head)) |m| name = m[0] else if (keySegment(a, head)) |k| {
                in_mcp = std.mem.eql(u8, k[0], "mcp_servers") and std.mem.startsWith(u8, std.mem.trimStart(u8, k[1], " \t"), "]");
            }
        } else if (line.len > 0 and line[0] != '#' and line[0] != '[') {
            if (in_root) {
                if (mcpName(a, line)) |m| name = m[0];
            } else if (in_mcp) {
                // only `NAME =` or `NAME.`: a line of a multi-line array is no server, and codex refuses unknown ones
                if (keySegment(a, line)) |k| {
                    const r = std.mem.trimStart(u8, k[1], " \t");
                    if (r.len > 0 and (r[0] == '=' or r[0] == '.')) name = k[0];
                }
            }
        }
        if (name.len == 0) continue;
        for (names.items) |n| {
            if (std.mem.eql(u8, n, name)) break;
        } else try names.append(a, name);
    }
    return names.items;
}

/// Set the exact env vars, start the server when it is not up, and exec the agent,
/// forwarding extra args. `--serve-args ...` goes to the auto-started `zn serve`.
/// `--dry-run` prints everything (incl. whether it would start the server).
pub fn runAgent(io: std.Io, alloc: std.mem.Allocator, agent: Agent, port: u16, persist: bool, extra_args: []const []const u8, out: *std.Io.Writer) !u8 {
    return runAgentAlive(io, alloc, agent, port, persist, extra_args, out, serverAlive(alloc, port));
}

pub fn runAgentAlive(io: std.Io, alloc: std.mem.Allocator, agent: Agent, port: u16, persist: bool, extra_args: []const []const u8, out: *std.Io.Writer, alive: bool) !u8 {
    _ = persist;
    const split = splitServeArgs(extra_args);
    const home = @import("../../../config.zig").homeDir();
    var dry_run = false;
    var passthru: std.ArrayList([]const u8) = .empty;
    defer passthru.deinit(alloc);
    for (split.rest) |x| {
        if (std.mem.eql(u8, x, "--persist")) continue;
        if (std.mem.eql(u8, x, "--dry-run")) {
            dry_run = true;
            continue;
        }
        try passthru.append(alloc, x);
    }
    const sp = specFor(agent);
    const decision = decideStart(alive);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const pre: []const []const u8 = switch (agent) {
        .codex => try codexArgs(io, a, port),
        .claude => &.{"--strict-mcp-config"},
        .pi => piModelArgs(passthru.items),
        else => &.{},
    };
    try passthru.insertSlice(alloc, 0, pre);
    var ctx = if (decision == .alive) serverContext(io, a, port) else null;
    var hint = try envHint(a, agent, port, ctx);
    if (dry_run) {
        if (decision == .alive) {
            try out.print("zn: server already running on 127.0.0.1:{d} (would not start it)\n", .{port});
        } else {
            const ss = try serveSpawn(io, a, home, port, split.serve);
            try out.print("zn: server not running on 127.0.0.1:{d}; would start the server:", .{port});
            for (ss.argv) |x| try out.print(" {s}", .{x});
            try out.print(" (log {s})\n", .{ss.log_path});
            if (agent == .pi) try out.print("zn: would write pi provider config -> {s}/.pi/agent/models.json (providers.zinc)\n", .{home});
        }
        try out.print("zn: {s} {s}", .{ hint, sp.binary });
        for (passthru.items) |x| try out.print(" {s}", .{x});
        try out.writeAll("\n");
        try out.flush();
        return 0;
    }
    if (decision == .start) {
        if (!try ensureServer(io, a, home, port, split.serve, out)) return 1;
        ctx = serverContext(io, a, port);
        hint = try envHint(a, agent, port, ctx);
    }
    switch (agent) {
        .opencode => _ = setenv("OPENCODE_CONFIG_CONTENT", (try opencodeConfigCtx(io, a, port, ctx)).ptr, 1),
        // always register the zinc provider so `zinc/qwen4-35b-a3b` resolves
        .pi => persistPiConfig(io, home, port, ctx, out) catch |e| {
            try out.print("zn: could not write pi config ({s}); continuing\n", .{@errorName(e)});
            try out.flush();
        },
        .codex => if (told(ctx)) |n| try passthru.insertSlice(alloc, 0, &.{ "-c", try std.fmt.allocPrint(a, "model_context_window={d}", .{n}) }),
        else => {},
    }
    for (try agentEnv(a, agent, port, ctx)) |kv| {
        _ = setenv((try a.dupeSentinel(u8, kv[0], 0)).ptr, (try a.dupeSentinel(u8, kv[1], 0)).ptr, 1);
    }
    var argv = try alloc.alloc(?[*:0]const u8, passthru.items.len + 2);
    defer alloc.free(argv);
    argv[0] = sp.binary.ptr;
    for (passthru.items, 0..) |x, i| {
        const z = try alloc.allocSentinel(u8, x.len, 0);
        @memcpy(z, x);
        argv[i + 1] = z.ptr;
    }
    argv[passthru.items.len + 1] = null;
    @import("../../terminal_chat/permissions/here.zig").beside(io, port); // a server that a chat started stays while the agent does
    if (win) { // no fork/exec: spawn the agent and wait for it
        var child = std.process.spawn(io, .{ .argv = blk: {
            var av = try alloc.alloc([]const u8, passthru.items.len + 1);
            av[0] = sp.binary;
            @memcpy(av[1..], passthru.items);
            break :blk av;
        } }) catch {
            try out.print("zn: could not launch '{s}' (not found in PATH). Run manually:\n  {s} {s}\n", .{ sp.binary, hint, sp.binary });
            try out.flush();
            return 127;
        };
        const term = child.wait(io) catch return 127;
        return switch (term) {
            .exited => |c| c,
            else => 127,
        };
    }
    _ = execvp(sp.binary.ptr, @ptrCast(argv.ptr));
    try out.print("zn: could not launch '{s}' (not found in PATH: install it, or run manually):\n  {s} {s}\n", .{ sp.binary, hint, sp.binary });
    try out.flush();
    return 127;
}

test {
    _ = @import("launch_test.zig");
}
