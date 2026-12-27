//! A sandboxed command's processes on macOS, where no namespace holds them together. One that
//! starts a session of its own, or whose parent ends, still has the sandbox it was started in, and
//! nothing leaves that. So each profile allows a lookup of one made-up name (`Mark`), and a process
//! that may make this one and not another belongs to the command. 460 processes take 2 ms.
const std = @import("std");
const c = std.c;
const Allocator = std.mem.Allocator;

extern "c" fn sandbox_check(pid: c.pid_t, op: ?[*:0]const u8, kind: c_int, ...) c_int;
extern "c" fn proc_listpids(kind: u32, info: u32, buf: ?*anyopaque, size: c_int) c_int;
extern "c" fn proc_pid_rusage(pid: c_int, flavor: c_int, buf: *Rusage) c_int;
const quiet = 0x4000_0000; // no line in the system's log
const global_name = 2;
const by_uid = 4;
const Rusage = extern struct { uuid: [16]u8, user: u64, system: u64, idle_wake: u64, int_wake: u64, pageins: u64, wired: u64, resident: u64, footprint: u64, start: u64, exit: u64 };

pub const Mark = struct {
    yes: [48:0]u8 = undefined,
    no: [48:0]u8 = undefined,

    pub fn init(io: std.Io) Mark {
        var m: Mark = .{};
        var r: [12]u8 = undefined;
        io.random(&r);
        _ = std.fmt.bufPrintSentinel(&m.yes, "zinc.run.{x}", .{r}, 0) catch unreachable;
        _ = std.fmt.bufPrintSentinel(&m.no, "zinc.not.{x}", .{r}, 0) catch unreachable;
        return m;
    }

    pub fn name(m: *const Mark) []const u8 {
        return std.mem.sliceTo(&m.yes, 0);
    }

    pub fn has(m: *const Mark, pid: c.pid_t) bool {
        if (pid <= 1 or sandbox_check(pid, null, quiet) != 1) return false;
        const yes: [*:0]const u8 = &m.yes;
        const no: [*:0]const u8 = &m.no;
        return sandbox_check(pid, "mach-lookup", global_name | quiet, yes) == 0 and sandbox_check(pid, "mach-lookup", global_name | quiet, no) == 1;
    }
};

/// The user's processes. Their number bounds a command's (`room`).
fn all(buf: []c.pid_t) []c.pid_t {
    const n = proc_listpids(by_uid, c.getuid(), buf.ptr, @intCast(buf.len * @sizeOf(c.pid_t)));
    return buf[0..@min(buf.len, @as(usize, @intCast(@max(0, n))) / @sizeOf(c.pid_t))];
}

pub fn count() usize {
    var b: [8192]c.pid_t = undefined;
    return all(&b).len;
}

/// The command's processes that still run.
pub fn of(m: *const Mark, buf: []c.pid_t) []c.pid_t {
    var b: [8192]c.pid_t = undefined;
    var n: usize = 0;
    for (all(&b)) |p| if (n < buf.len and m.has(p)) {
        buf[n] = p;
        n += 1;
    };
    return buf[0..n];
}

/// "zinc": the name a process goes by.
pub fn nameOf(pid: c.pid_t, buf: []u8) []const u8 {
    const n = proc_name(pid, buf.ptr, @intCast(buf.len));
    return if (n > 0) buf[0..@intCast(n)] else "";
}
extern "c" fn proc_name(pid: c_int, buf: [*]u8, n: u32) c_int;

/// Memory they use together.
pub fn memory(m: *const Mark) u64 {
    var b: [4096]c.pid_t = undefined;
    var sum: u64 = 0;
    for (of(m, &b)) |p| {
        var r: Rusage = undefined;
        if (proc_pid_rusage(p, 0, &r) == 0) sum += r.footprint;
    }
    return sum;
}

/// What of a process's memory in RAM is pages of files (a model server's: its model), which macOS
/// counts as free although it is in use. 0 where macOS does not say.
pub fn filePages(pid: c.pid_t) u64 {
    var r: Rusage = undefined;
    return if (proc_pid_rusage(pid, 0, &r) == 0) r.resident -| r.footprint else 0;
}

/// A process group ends, stopped first. macOS signals its members one after another: ended at
/// once, a shell still running could see its job die and go on to the command's next step.
pub fn endGroup(root: c.pid_t) void {
    _ = c.kill(-root, .STOP);
    _ = c.kill(-root, .KILL);
}

/// All of it ends. They are stopped first, so that none can start another meanwhile. False:
/// some still ran after `ms`.
pub fn end(m: *const Mark, root: c.pid_t, ms: u32) bool {
    if (root > 1) endGroup(root); // its session, at once: most commands leave nothing else
    var left: u32 = ms;
    while (true) {
        var b: [4096]c.pid_t = undefined;
        const l = of(m, &b);
        if (l.len == 0) return true;
        for ([_]c.SIG{ .STOP, .KILL }) |s| for (l) |p| if (m.has(p)) {
            _ = c.kill(p, s);
        };
        if (left == 0) return false;
        const nap = @min(left, 2);
        left -= nap;
        const t: c.timespec = .{ .sec = 0, .nsec = @as(isize, nap) * std.time.ns_per_ms };
        _ = c.nanosleep(&t, null);
    }
}

pub const Child = struct {
    pid: c.pid_t,
    out: c.fd_t,
    life: c.fd_t = -1, // `alone`: the other end is its file 9, which ends when we do

    pub fn close(x: Child) void {
        for ([_]c.fd_t{ x.out, x.life }) |fd| if (fd >= 0) {
            _ = c.close(fd);
        };
    }
};

/// What a shell that runs `alone` does first: when this program goes without a word (it was
/// killed), the end of file 9 ends the shell's session. The one that waits has a group of its own,
/// so that it can stop the shell's before it ends it, and ends it twice: a process that the shell is
/// just starting can miss the first.
pub const lifeline = "set -m; { read -u 9; kill -STOP -- -$$; kill -9 -- -$$; /bin/sleep 0.1; kill -9 -- -$$; } >/dev/null 2>&1 & disown; set +m; exec 9<&-; ";

/// Starts `argv` (`alone`: without a way to launchd, and so to no service of this computer) in a session of its own, in `dir`, with what it prints in a pipe. No open file
/// of ours goes along: only 0 to 2 are there, and for `alone` 9.
pub fn start(a: Allocator, argv: []const []const u8, env: *const std.process.Environ.Map, dir: []const u8, alone: bool) !Child {
    const args = try a.allocSentinel(?[*:0]const u8, argv.len, null);
    for (args, argv) |*x, s| x.* = (try a.dupeSentinel(u8, s, 0)).ptr;
    const vars = try a.allocSentinel(?[*:0]const u8, env.count(), null);
    for (vars, env.keys(), env.values()) |*x, k, v| x.* = (try std.fmt.allocPrintSentinel(a, "{s}={s}", .{ k, v }, 0)).ptr;
    var pipe: [2]c.fd_t = undefined;
    if (c.pipe(&pipe) != 0) return error.SystemResources;
    for (pipe) |fd| _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    defer _ = c.close(pipe[1]);
    errdefer _ = c.close(pipe[0]);
    var life: [2]c.fd_t = .{ -1, -1 };
    if (alone) {
        if (c.pipe(&life) != 0) return error.SystemResources;
        for (life) |fd| _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    }
    defer if (alone) {
        _ = c.close(life[0]);
    };
    errdefer if (alone) {
        _ = c.close(life[1]);
    };

    var attr: c.posix_spawnattr_t = undefined;
    if (c.posix_spawnattr_init(&attr) != 0) return error.SystemResources;
    defer _ = c.posix_spawnattr_destroy(&attr);
    // (what we ignore or hold back it must not)
    const none = std.posix.sigemptyset();
    var usual = std.posix.sigemptyset();
    for ([_]c.SIG{ .PIPE, .HUP, .INT, .TERM, .QUIT, .USR1, .CHLD, .WINCH }) |s| std.posix.sigaddset(&usual, s);
    if (posix_spawnattr_setsigmask(&attr, &none) != 0 or posix_spawnattr_setsigdefault(&attr, &usual) != 0 or
        c.posix_spawnattr_setflags(&attr, .{ .SETSID = true, .CLOEXEC_DEFAULT = true, .SETSIGDEF = true, .SETSIGMASK = true }) != 0) return error.SystemResources;
    if (alone and posix_spawnattr_setspecialport_np(&attr, 0, 4) != 0) return error.SystemResources; // MACH_PORT_NULL, TASK_BOOTSTRAP_PORT
    var acts: c.posix_spawn_file_actions_t = undefined;
    if (c.posix_spawn_file_actions_init(&acts) != 0) return error.SystemResources;
    defer _ = c.posix_spawn_file_actions_destroy(&acts);
    if (c.posix_spawn_file_actions_addopen(&acts, 0, "/dev/null", 0, 0) != 0 or
        c.posix_spawn_file_actions_adddup2(&acts, pipe[1], 1) != 0 or
        c.posix_spawn_file_actions_adddup2(&acts, pipe[1], 2) != 0 or // (what sandbox-exec itself says)
        // (one that is 9 already: a dup2 onto itself would leave it closed there)
        (alone and (if (life[0] == 9) c.posix_spawn_file_actions_addinherit_np(&acts, 9) else c.posix_spawn_file_actions_adddup2(&acts, life[0], 9)) != 0) or
        c.posix_spawn_file_actions_addchdir_np(&acts, (try a.dupeSentinel(u8, dir, 0)).ptr) != 0) return error.SystemResources;
    var pid: c.pid_t = 0;
    const rc = c.posix_spawn(&pid, args[0].?, &acts, &attr, args.ptr, vars.ptr);
    if (rc != 0) return if (rc == @backingInt(c.E.NOENT)) error.FileNotFound else error.CannotStart;
    return .{ .pid = pid, .out = pipe[0], .life = life[1] };
}
extern "c" fn posix_spawnattr_setspecialport_np(attr: *c.posix_spawnattr_t, port: c_uint, which: c_int) c_int;
extern "c" fn posix_spawnattr_setsigmask(attr: *c.posix_spawnattr_t, set: *const c.sigset_t) c_int;
extern "c" fn posix_spawnattr_setsigdefault(attr: *c.posix_spawnattr_t, set: *const c.sigset_t) c_int;

/// Whether it has ended. Its number stays its own until `reap`, so that a kill of its session
/// cannot meet another.
pub fn ended(pid: c.pid_t) bool {
    var b: [128]u8 align(8) = @splat(0); // siginfo_t: the pid is the fourth number
    if (waitid(1, @intCast(pid), &b, 0x04 | 0x01 | 0x20) != 0) return c._errno().* != @as(c_int, @backingInt(c.E.INTR)); // WEXITED, WNOHANG, WNOWAIT
    return std.mem.readInt(i32, b[12..16], .native) == pid;
}
extern "c" fn waitid(kind: c_uint, id: c_uint, info: *align(8) [128]u8, options: c_int) c_int;

/// Its exit code, 128+N after signal N. It has ended, or was killed.
pub fn reap(pid: c.pid_t) i32 {
    var st: c_int = 0;
    while (true) {
        const r = c.waitpid(pid, &st, 0);
        if (r == pid) break;
        if (std.posix.errno(r) != .INTR) return 128 + 9;
    }
    return if (st & 0x7f != 0) 128 + (st & 0x7f) else (st >> 8) & 0xff;
}
