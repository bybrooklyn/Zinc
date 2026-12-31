//! Warm run_code shells (docs/29): per conversation one persistent bash (and lazily one
//! python) inside a single bwrap, so cwd/env/vars survive between calls and a call costs
//! a pipe round-trip, not a fresh scope+bwrap+interpreter. Each command ends with a
//! random sentinel line carrying its exit code. prepare() starts the bash while the turn is
//! still being generated, which hides the spawn. None is kept in reserve: a shell is bound to
//! its workspace at launch, so it could only ever serve the conversation that has one already.
//! Every shell gets its own scope (`systemd-run --user --scope` with the one-shot limits:
//! bwrap is the scope leader, so the shell starts INSIDE the cgroup — no post-spawn join
//! can fail open. A shell whose scope cannot be proven fails to the one-shot run.)
//! Per-shell prlimit rlimits, seccomp, no network and a workspace bind. CPU is
//! charged per command from the cgroup's cpu.stat; leftover children are killed after each
//! command. A command that times out, blows its charge or kills its shell: the shell dies
//! whole (its namespace goes with bwrap) and is replaced. Shells idle 10 min, and shells
//! past the cap (4), are closed.
//!
//! bwrap's --die-with-parent fires when the spawning THREAD dies, and turns run on
//! detached connection threads, so every shell is spawned by one long-lived pool thread:
//! requesters queue a spawn there instead of holding the pool lock across it.
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
const builtin = @import("builtin");
const sb = @import("../sandbox/sandbox.zig");
const ws = @import("../sandbox/sandbox_files.zig");
const seccomp = @import("../sandbox/seccomp.zig");
const tool = @import("../tool.zig");
const output = @import("warm/output.zig");
const script_text = @import("warm/script_text.zig");
const running = @import("warm/running.zig");
const python_driver = @import("warm/python_driver.zig");
pub const ExecOut = output.ExecOut;
pub const Emitter = output.Emitter;
pub const bashSyntaxOk = script_text.bashSyntaxOk;
pub const heredocsClosed = script_text.heredocsClosed;
const failed = running.failed;
const execShell = running.execShell;
const py_driver = python_driver.py_driver;
pub const Emit = tool.Ctx.Emit;

pub const Limits = sb.Limits;
pub const Result = sb.Result;
pub const max_live = 4;
pub const idle_ms: i64 = 10 * 60 * 1000; // Pool.idle_ms default (kept for callers/tests)
pub const Stats = struct {
    live: usize = 0,
    spawns: u64 = 0,
    runs: u64 = 0,
    hits: u64 = 0, // runs a running shell served (no spawn inside the call)
};

const Kind = enum { bash, python };

pub const Shell = struct {
    key: []u8,
    work: []u8,
    kind: Kind,
    child: std.process.Child,
    /// Waste-pipe: prlimit pid (between bwrap and the interpreter), kept so leftover
    /// killing never mistakes the chain bwrap→prlimit→interpreter for leftovers.
    mid_pid: i32 = -1,
    inner_pid: i32 = -1,
    driver: ?[]u8 = null,
    /// This shell's own scope: unit name (for `systemctl stop`), cgroup path. The scope
    /// leader is bwrap itself (s.child).
    unit: ?[]u8 = null,
    cg: ?[]u8 = null,
    busy: bool = false,
    reaped: bool = false,
    last_used_ms: i64 = 0,
    /// CPU (cgroup usec, else inner-pid ticks) sampled at the end of a command
    /// that left the shell clean, paired with `idle_since_ms`: growth since then
    /// means something worked while idle (C2). Not refreshed by a use that
    /// found the shell already over budget, nor by a shell with no sample yet
    /// (just spawned): see execShell and idleCpuGrew.
    idle_cpu0: ?u64 = null,
    /// `nowMs` when `idle_cpu0` was sampled (end of last command, or last
    /// idle observation). Gap CPU is accumulated in `idle_cpu_accum` across
    /// uses, so probing a zombie every 0.6 s cannot renew it past 1 s.
    idle_since_ms: i64 = 0,
    /// Idle-gap CPU (usec) since the last conclusively clean gap (C2 review).
    idle_cpu_accum: u64 = 0,
};

/// One spawn queued on the pool's spawner thread. `key`/`work` are the pool's dupes;
/// ownership: a sync waiter frees the whole request after `done`, the spawner frees
/// everything for an async one.
const Mode = enum { sync_live, async_live };
const SpawnReq = struct {
    mode: Mode,
    key: []u8,
    work: []u8,
    kind: Kind,
    limits: Limits,
    done: bool = false,
};

pub const Pool = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    shells: std.ArrayList(*Shell) = .empty,
    spawns: u64 = 0,
    runs: u64 = 0,
    hits: u64 = 0,
    idle_ms: i64 = 10 * 60 * 1000,
    // the spawner thread (spawns every shell; see the header)
    spawn_thread: ?std.Thread = null,
    spawn_queue: std.ArrayList(*SpawnReq) = .empty,
    spawning: ?*SpawnReq = null, // the one it works on, without the lock
    spawner_stop: bool = false,

    pub fn init(gpa: std.mem.Allocator, io: std.Io) Pool {
        return .{ .gpa = gpa, .io = io };
    }

    fn ensureSpawner(p: *Pool) bool {
        if (builtin.os.tag != .linux) return false;
        if (p.spawn_thread != null) return true;
        p.spawn_thread = std.Thread.spawn(.{}, spawnerMain, .{p}) catch return false;
        return true;
    }

    fn spawnerMain(p: *Pool) void {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        while (true) {
            while (p.spawn_queue.items.len == 0 and !p.spawner_stop) {
                // timed wake every 60 s so idle shells close on time (C5);
                // reap only on a genuine timeout, not on a queue wake
                p.cond.waitTimeout(p.io, &p.mutex, .{ .duration = .{ .raw = std.Io.Duration.fromMilliseconds(60_000), .clock = .awake } }) catch |err| switch (err) {
                    error.Timeout => if (!p.spawner_stop) p.reapIdleLocked(p.nowMs()),
                    error.Canceled => {},
                };
            }
            if (p.spawn_queue.items.len == 0) break; // stop requested
            const req = p.spawn_queue.swapRemove(0);
            p.spawning = req;
            p.mutex.unlock(p.io);
            const made: ?*Shell = p.doSpawn(req) catch null;
            p.mutex.lockUncancelable(p.io);
            if (made) |s| p.shells.append(p.gpa, s) catch destroyShell(p, s);
            p.spawning = null;
            req.done = true;
            p.cond.broadcast(p.io);
            if (req.mode != .sync_live) freeSpawnReq(p, req);
        }
        // stop: fail anything still queued without spawning it
        for (p.spawn_queue.items) |req| {
            req.done = true;
            if (req.mode != .sync_live) freeSpawnReq(p, req);
        }
        p.spawn_queue.clearRetainingCapacity();
        p.cond.broadcast(p.io);
    }

    fn freeSpawnReq(p: *Pool, req: *SpawnReq) void {
        p.gpa.free(req.key);
        p.gpa.free(req.work);
        p.gpa.destroy(req);
    }

    /// Queue a spawn on the spawner thread. Sync: waits for it (still queueing our own
    /// run_code). Async: returns at once.
    fn requestSpawn(p: *Pool, mode: Mode, key: []const u8, work: []const u8, kind: Kind, limits: Limits) ?*SpawnReq {
        if (!p.ensureSpawner()) return null;
        const req = p.gpa.create(SpawnReq) catch return null;
        req.* = .{ .mode = mode, .key = p.gpa.dupe(u8, key) catch {
            p.gpa.destroy(req);
            return null;
        }, .work = p.gpa.dupe(u8, work) catch {
            p.gpa.free(req.key);
            p.gpa.destroy(req);
            return null;
        }, .kind = kind, .limits = limits };
        p.spawn_queue.append(p.gpa, req) catch {
            freeSpawnReq(p, req);
            return null;
        };
        p.cond.signal(p.io);
        if (mode != .sync_live) return req;
        while (!req.done) p.cond.waitUncancelable(p.io, &p.mutex);
        return req;
    }

    pub fn deinit(p: *Pool) void {
        p.mutex.lockUncancelable(p.io);
        p.spawner_stop = true;
        p.cond.broadcast(p.io);
        p.mutex.unlock(p.io);
        if (p.spawn_thread) |t| t.join();
        p.spawn_thread = null;
        p.mutex.lockUncancelable(p.io);
        for (p.shells.items) |s| destroyShell(p, s);
        p.shells.deinit(p.gpa);
        p.spawn_queue.deinit(p.gpa);
        p.mutex.unlock(p.io);
    }

    /// Stop every live scope (before reexec, and in deinit): each shell's cgroup goes
    /// with its unit. Takes the pool lock and spawns systemctl — call only from a
    /// normal thread, never from shutdown.exit()/force(). (destroyShell also stops
    /// a shell's own scope; this is the pool-wide pre-reexec sweep.)
    pub fn stopScopes(p: *Pool) void {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        for (p.shells.items) |s| stopShellScope(p, s);
    }

    pub fn stats(p: *Pool) Stats {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        return .{ .live = p.shells.items.len, .spawns = p.spawns, .runs = p.runs, .hits = p.hits };
    }

    pub fn nowMs(p: *Pool) i64 {
        return @intCast(@divTrunc(std.Io.Clock.awake.now(p.io).nanoseconds, std.time.ns_per_ms));
    }

    fn find(p: *Pool, key: []const u8, kind: Kind) ?*Shell {
        for (p.shells.items) |s| if (s.kind == kind and std.mem.eql(u8, s.key, key)) return s;
        return null;
    }

    /// Whether one for `key` was asked for and is not there yet (lock held). Who needs it waits for
    /// it: a second one would only take a place, and close another conversation's shell.
    fn coming(p: *Pool, key: []const u8, kind: Kind) bool {
        if (p.spawning) |q| if (q.kind == kind and std.mem.eql(u8, q.key, key)) return true;
        for (p.spawn_queue.items) |q| if (q.kind == kind and std.mem.eql(u8, q.key, key)) return true;
        return false;
    }

    /// A shell whose bwrap is dead (pidfd readable): the connection thread that spawned
    /// it died, it was killed, or it exited. Such a shell must never be written to.
    fn shellAlive(p: *Pool, s: *Shell) bool {
        if (s.reaped) return false;
        const pid = s.child.id orelse return false;
        return !childExited(p.io, pid);
    }

    /// Drop dead shells from the live list (lock held). Returns count dropped.
    fn dropDeadLocked(p: *Pool) usize {
        var dropped: usize = 0;
        var i: usize = 0;
        while (i < p.shells.items.len) {
            const s = p.shells.items[i];
            if (!s.busy and !p.shellAlive(s)) {
                _ = p.shells.swapRemove(i);
                destroyShell(p, s);
                dropped += 1;
                continue;
            }
            i += 1;
        }
        return dropped;
    }

    /// Sync spawn through the spawner thread (lock held; cond waits release it).
    /// Returns the new shell already appended to `shells`, or null.
    fn spawnSyncLocked(p: *Pool, key: []const u8, work: []const u8, kind: Kind, limits: Limits) ?*Shell {
        const req = p.requestSpawn(.sync_live, key, work, kind, limits) orelse return null;
        defer freeSpawnReq(p, req);
        for (p.shells.items) |s| if (std.mem.eql(u8, s.key, key) and s.kind == kind) return s;
        return null;
    }

    /// Evict the least-recently-used idle shell (lock held); false: none idle.
    fn evictLruLocked(p: *Pool) bool {
        var best: ?usize = null;
        for (p.shells.items, 0..) |s, i| {
            if (s.busy) continue;
            if (best == null or s.last_used_ms < p.shells.items[best.?].last_used_ms) best = i;
        }
        const i = best orelse return false;
        const s = p.shells.items[i];
        _ = p.shells.swapRemove(i);
        destroyShell(p, s);
        return true;
    }

    fn touch(p: *Pool, s: *Shell) void {
        s.last_used_ms = p.nowMs();
    }

    /// Close shells idle past `p.idle_ms` as of `now` and dead shells.
    /// Lock held.
    fn reapIdleLocked(p: *Pool, now: i64) void {
        _ = p.dropDeadLocked();
        var i: usize = 0;
        while (i < p.shells.items.len) {
            const s = p.shells.items[i];
            if (!s.busy and (now - s.last_used_ms > p.idle_ms or p.idleCpuGrew(s))) {
                destroyShell(p, s);
                _ = p.shells.swapRemove(i);
                continue;
            }
            i += 1;
        }
    }

    pub fn reapIdleAt(p: *Pool, now: i64) void {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        p.reapIdleLocked(now);
    }

    /// Make a bash shell for `key` at `work` ready ahead of its first run_code (a
    /// tool-capable turn calls this at its start). Best effort.
    pub fn prepare(p: *Pool, key: []const u8, work: []const u8, limits: Limits) void {
        if (builtin.os.tag != .linux) return;
        p.reapIdleAt(p.nowMs()); // locks itself; before taking the mutex below
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        _ = p.dropDeadLocked();
        if (p.find(key, .bash) != null or p.coming(key, .bash)) return;
        if (p.shells.items.len >= max_live) _ = p.evictLruLocked(); // the longest unused gives way
        if (p.shells.items.len < max_live) _ = p.requestSpawn(.async_live, key, work, .bash, limits);
    }

    /// Run `code` in `key`'s warm shell at `work`; falls back to a one-shot sandbox run
    /// when the pool is full or every matching shell is busy. A shell found dead at
    /// entry is dropped, and a command that dies with its shell before producing any
    /// output is retried once on a fresh shell (never a bare 127 from a dead pipe).
    pub fn run(p: *Pool, a: std.mem.Allocator, key: []const u8, work: []const u8, lang: sb.Language, code: []const u8, limits: Limits) !Result {
        return p.runEmit(a, key, work, lang, code, limits, null, 0);
    }

    /// `run` plus live stdout: `emit` receives stdout as it arrives, capped at
    /// `emit_cap` bytes (the end marker never reaches it; see Emitter). The
    /// one-shot fallback streams the same way.
    pub fn runEmit(p: *Pool, a: std.mem.Allocator, key: []const u8, work: []const u8, lang: sb.Language, code: []const u8, limits: Limits, emit: ?Emit, emit_cap: usize) !Result {
        if (builtin.os.tag != .linux) return error.BwrapMissing;
        const kind: Kind = if (lang == .python) .python else .bash;
        var attempt: usize = 0;
        while (attempt < 2) : (attempt += 1) {
            const out = p.runOnce(a, key, work, kind, code, limits, emit, emit_cap) orelse break;
            if (out.died_before_output and attempt == 0 and out.emitted == 0) {
                var r = out.result;
                r.deinit(a);
                continue;
            }
            return out.result;
        }
        return sb.run(a, p.io, .{ .workspace = work, .language = lang, .code = code, .limits = limits, .emit = tool.capEmit(a, emit, emit_cap) });
    }

    /// One warm attempt. Null: no shell could serve (pool full, matching shell busy).
    fn runOnce(p: *Pool, a: std.mem.Allocator, key: []const u8, work: []const u8, kind: Kind, code: []const u8, limits: Limits, emit: ?Emit, emit_cap: usize) ?ExecOut {
        p.reapIdleAt(p.nowMs());
        var sh: ?*Shell = null;
        p.mutex.lockUncancelable(p.io);
        _ = p.dropDeadLocked();
        if (p.find(key, kind)) |s| if (!s.busy and p.idleCpuGrew(s)) {
            _ = p.removeShellLocked(s);
            destroyShell(p, s);
            _ = p.dropDeadLocked();
        };
        const waited = p.find(key, kind) == null and p.coming(key, kind);
        if (waited) while (p.coming(key, kind)) p.cond.waitUncancelable(p.io, &p.mutex);
        const listed = p.find(key, kind) != null;
        if (p.find(key, kind)) |s| if (!s.busy) {
            sh = s;
        };
        if (sh == null and listed) {
            p.mutex.unlock(p.io);
            return null;
        }
        const fresh = waited or sh == null; // spawned inside this call: not a hit
        if (sh == null and p.shells.items.len >= max_live) _ = p.evictLruLocked();
        if (sh == null and p.shells.items.len < max_live) {
            sh = p.spawnSyncLocked(key, work, kind, limits);
            if (sh == null) {
                p.mutex.unlock(p.io);
                return null;
            }
        }
        const shell = sh orelse {
            p.mutex.unlock(p.io);
            return null;
        };
        shell.busy = true;
        p.touch(shell);
        p.runs += 1;
        if (!fresh) p.hits += 1;
        p.mutex.unlock(p.io);
        const alive = p.shellAlive(shell);
        const out = if (alive) execShell(p, shell, a, code, limits, emit, emit_cap) else failed(a);
        p.mutex.lockUncancelable(p.io);
        shell.busy = false;
        shell.last_used_ms = p.nowMs();
        if (out.died and removeShellLocked(p, shell)) {
            const key_c = p.gpa.dupe(u8, shell.key) catch {
                p.mutex.unlock(p.io);
                return out;
            };
            defer p.gpa.free(key_c);
            const work_c = p.gpa.dupe(u8, shell.work) catch {
                p.mutex.unlock(p.io);
                return out;
            };
            defer p.gpa.free(work_c);
            destroyShell(p, shell);
            _ = p.requestSpawn(.async_live, key_c, work_c, kind, limits);
        }
        p.mutex.unlock(p.io);
        return out;
    }

    fn removeShellLocked(p: *Pool, s: *Shell) bool {
        for (p.shells.items, 0..) |x, i| if (x == s) {
            _ = p.shells.swapRemove(i);
            return true;
        };
        return false;
    }

    fn destroyShell(p: *Pool, s: *Shell) void {
        var ch = s.child;
        if (ch.stdin) |f| {
            f.close(p.io);
            ch.stdin = null;
            s.child.stdin = null;
        }
        // reap (kill/wait close stdout/stderr themselves). Closing stdin first is the
        // old shutdown order for a live shell; the reaped flag avoids a double close.
        if (!s.reaped and ch.id != null) {
            if (!childExited(p.io, ch.id.?)) ch.kill(p.io) else _ = ch.wait(p.io) catch {};
        }
        stopShellScope(p, s);
        if (s.driver) |d| {
            std.Io.Dir.cwd().deleteFile(p.io, d) catch {};
            p.gpa.free(d);
        }
        if (s.unit) |u| p.gpa.free(u);
        if (s.cg) |cg| p.gpa.free(cg);
        p.gpa.free(s.key);
        p.gpa.free(s.work);
        p.gpa.destroy(s);
    }

    /// The cgroup path of `unit`'s scope (systemctl show), or null. Spawner-thread only.
    fn scopeCgOf(p: *Pool, unit: []const u8) ?[]u8 {
        const ctl = sb.which(p.gpa, p.io, "systemctl") orelse return null;
        defer p.gpa.free(ctl);
        var arena = std.heap.ArenaAllocator.init(p.gpa);
        defer arena.deinit();
        const ar = arena.allocator();
        const scoped_unit = std.fmt.allocPrint(ar, "{s}.scope", .{unit}) catch return null;
        for (0..40) |_| {
            const r = std.process.run(ar, p.io, .{ .argv = &.{ ctl, "--user", "show", "-p", "ControlGroup", "--value", scoped_unit } }) catch null;
            if (r) |rr| if (rr.term == .exited and rr.term.exited == 0) {
                const c = std.mem.trim(u8, rr.stdout, " \t\r\n");
                if (c.len > 0 and c[0] == '/') return std.fmt.allocPrint(p.gpa, "/sys/fs/cgroup{s}", .{c}) catch null;
            };
            std.Io.sleep(p.io, .fromMilliseconds(10), .awake) catch {};
        }
        return null;
    }

    /// True when `pid` is listed in the cgroup's cgroup.procs.
    fn pidInCgroup(cg: []const u8, pid_anything: anytype) bool {
        const pid: i32 = if (@TypeOf(pid_anything) == i32) @as(i32, pid_anything) else @as(i32, @intCast(@intFromPtr(pid_anything)));
        var path_buf: [512]u8 = undefined;
        const path = bufPrintZ(&path_buf, "{s}/cgroup.procs", .{cg}) orelse return false;
        const fd = libc.open(path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
        if (fd < 0) return false;
        defer _ = libc.close(fd);
        var buf: [4096]u8 = undefined;
        const n = libc.read(fd, &buf, buf.len);
        if (n <= 0) return false;
        var it = std.mem.tokenizeScalar(u8, buf[0..@intCast(n)], '\n');
        while (it.next()) |t| {
            const c = std.fmt.parseInt(i32, std.mem.trim(u8, t, " \t\r"), 10) catch continue;
            if (c == pid) return true;
        }
        return false;
    }

    /// Stop one shell's scope unit (its whole cgroup goes). The leader IS the shell
    /// (bwrap, s.child, already killed/reaped by destroyShell), so no leader to reap.
    fn stopShellScope(p: *Pool, s: *Shell) void {
        if (s.unit) |u| {
            const scoped_unit = std.fmt.allocPrint(p.gpa, "{s}.scope", .{u}) catch u;
            defer if (scoped_unit.ptr != u.ptr) p.gpa.free(scoped_unit);
            if (sb.which(p.gpa, p.io, "systemctl")) |ctl| {
                if (std.process.run(p.gpa, p.io, .{ .argv = &.{ ctl, "--user", "stop", scoped_unit } })) |r| {
                    p.gpa.free(r.stdout);
                    p.gpa.free(r.stderr);
                } else |_| {}
                p.gpa.free(ctl);
            }
        }
    }

    /// Kill leftover children of a command (everything in the shell cgroup except
    /// bwrap and its interpreter): background jobs must not survive their command
    /// and escape its wall/CPU limits. NEVER cgroup.kill: the shell lives in the
    ///_same cgroup and would die with them. No cgroup: inner pid's children.
    /// Known escape: a job that double-forks AND leaves the cgroup (setsid alone
    /// does not leave it; only writing its own pid to another cgroup's
    /// cgroup.procs does, and the seccomp filter denies the namespaces such a
    /// move needs on this path) is not reaped by killChildrenOf once reparented
    /// to pid 1 — it is bounded by MemoryMax/TasksMax only while it stays in the
    /// cgroup. Documented in docs/29; the cgroup path above is the containment.
    pub fn killLeftovers(p: *Pool, s: *Shell) void {
        _ = p;
        if (s.cg) |cg| {
            var path_buf: [512]u8 = undefined;
            const path = bufPrintZ(&path_buf, "{s}/cgroup.procs", .{cg}) orelse return;
            // repeat: a job that forks and exits between passes must not survive;
            // read to EOF (4 KiB holds ~570 pids) and loop again if it filled,
            // so a stranger past the buffer is still seen (C2 review)
            for (0..10) |_| {
                const fd = libc.open(path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
                if (fd < 0) break;
                var buf: [4096]u8 = undefined;
                var len: usize = 0;
                while (len < buf.len) {
                    const n = libc.read(fd, buf[len..].ptr, buf.len - len);
                    if (n <= 0) break;
                    len += @intCast(n);
                }
                _ = libc.close(fd);
                if (len == 0) break;
                var found = len == buf.len; // truncated: re-read next pass
                var it = std.mem.tokenizeScalar(u8, buf[0..len], '\n');
                while (it.next()) |t| {
                    const c = std.fmt.parseInt(i32, std.mem.trim(u8, t, " \t\r"), 10) catch continue;
                    if (c == s.child.id orelse -1) continue;
                    if (c == s.mid_pid) continue;
                    if (c == s.inner_pid) continue;
                    found = true;
                    _ = libc.kill(c, std.posix.SIG.KILL);
                }
                if (!found) break;
            }
        }
        // always also reap the interpreter's own children: a job whose cgroup join
        // failed (or which reparented) still dies with its command
        if (s.inner_pid > 0) killChildrenOf(s.inner_pid);
    }

    /// All below `pid`, not `pid` itself. Stopped from the top down first, then ended from the
    /// bottom up: ended at once, a job's death could reach a shell still running, which went on
    /// to the command's next step before its own turn came.
    pub fn killChildrenOf(pid: i32) void {
        if (builtin.os.tag != .linux) return;
        eachBelow(pid, .STOP);
        eachBelow(pid, .KILL);
    }

    fn eachBelow(pid: i32, sig: std.posix.SIG) void {
        if (pid <= 0) return;
        var path_buf: [64]u8 = undefined;
        const path = bufPrintZ(&path_buf, "/proc/{d}/task/{d}/children", .{ pid, pid }) orelse return;
        const fd = libc.open(path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
        if (fd < 0) return;
        defer _ = libc.close(fd);
        var buf: [4096]u8 = undefined;
        var len: usize = 0;
        while (len < buf.len) {
            const n = libc.read(fd, buf[len..].ptr, buf.len - len);
            if (n <= 0) break;
            len += @intCast(n);
        }
        if (len == 0) return;
        var it = std.mem.tokenizeScalar(u8, buf[0..len], ' ');
        while (it.next()) |t| {
            const c = std.fmt.parseInt(i32, t, 10) catch continue;
            if (sig == .STOP) _ = libc.kill(c, sig); // before its children are read: it makes no more
            eachBelow(c, sig);
            if (sig != .STOP) _ = libc.kill(c, sig);
        }
    }

    /// The shell's CPU in usec (cgroup, else inner-pid ticks normalised), so
    /// a baseline taken from one source compares against the other. (C2 review)
    fn shellCpu0(s: *Shell) ?u64 {
        if (s.cg) |cg| if (Pool.cgCpuUsec(cg)) |u| return u;
        const tk = cpuTicks(s.inner_pid) orelse return null;
        return @intFromFloat(@as(f64, @floatFromInt(tk)) * 1e6 / ticksPerSec());
    }

    /// Observe the idle gap since the last sample and report the shell
    /// suspect. Consumes the gap: advances the baseline to now and folds the
    /// gap CPU into `idle_cpu_accum`, resetting the accumulator only on a
    /// conclusively clean gap (>=250 ms wall, CPU < wall/10: a busy-loop
    /// zombie burns ~all of any gap, a clean shell ~none). A zombie probed
    /// every 0.6 s therefore crosses 1 s accumulated idle CPU instead of
    /// renewing its baseline on every use. No baseline (never sampled, or
    /// the probe sample failed) is suspect, not clean. (C2 review)
    fn idleCpuGrew(p: *Pool, s: *Shell) bool {
        const base = s.idle_cpu0 orelse return true;
        const now_cpu = Pool.shellCpu0(s) orelse return false;
        const now = p.nowMs();
        const wall_ms: u64 = @intCast(@max(0, now - s.idle_since_ms));
        const delta = now_cpu -| base;
        s.idle_cpu0 = now_cpu;
        s.idle_since_ms = now;
        if (delta > 1_000_000) return true;
        if (wall_ms >= 250 and delta * 10 < wall_ms * 1000) {
            s.idle_cpu_accum = 0;
        } else {
            s.idle_cpu_accum +|= delta;
        }
        return s.idle_cpu_accum > 1_000_000;
    }

    /// Baseline at the end of a healthy command. Preserves the accumulator:
    /// the claim-time observation already judged the preceding gap. (C2 review)
    pub fn noteIdleCpu(p: *Pool, s: *Shell) void {
        if (s.idle_cpu0 == null) s.idle_cpu_accum = 0; // first sample: no prior gap to judge
        s.idle_cpu0 = Pool.shellCpu0(s);
        s.idle_since_ms = p.nowMs();
    }

    /// CPU charge (usec) of the shell's cgroup from cpu.stat; null without one.
    pub fn cgCpuUsec(cg: []const u8) ?u64 {
        var path_buf: [512]u8 = undefined;
        const path = bufPrintZ(&path_buf, "{s}/cpu.stat", .{cg}) orelse return null;
        const fd = libc.open(path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
        if (fd < 0) return null;
        defer _ = libc.close(fd);
        var buf: [512]u8 = undefined;
        const n = libc.read(fd, &buf, buf.len);
        if (n <= 0) return null;
        var it = std.mem.tokenizeAny(u8, buf[0..@intCast(n)], " \n");
        while (it.next()) |tok| {
            if (!std.mem.eql(u8, tok, "usage_usec")) continue;
            const v = it.next() orelse return null;
            return std.fmt.parseInt(u64, v, 10) catch null;
        }
        return null;
    }

    /// Spawn one shell. Runs ONLY on the spawner thread (bwrap's PDEATHSIG parent is
    /// that thread, which outlives every connection thread).
    fn doSpawn(p: *Pool, req: *SpawnReq) !*Shell {
        const io = p.io;
        const kind = req.kind;
        const limits = req.limits;
        var handed = false;
        var arena = std.heap.ArenaAllocator.init(p.gpa);
        defer arena.deinit();
        const ar = arena.allocator();
        const bwrap = sb.which(ar, io, "bwrap") orelse return error.BwrapMissing;
        const prlimit = sb.which(ar, io, "prlimit") orelse return error.BwrapMissing;
        const work_real = try std.Io.Dir.cwd().realPathFileAlloc(io, req.work, ar);
        var driver: ?[]u8 = null;
        errdefer if (!handed) if (driver) |d| {
            std.Io.Dir.cwd().deleteFile(io, d) catch {};
            p.gpa.free(d);
        };
        var script: ?sb.ScriptBind = null;
        if (kind == .python) {
            var rnd: [8]u8 = undefined;
            io.random(&rnd);
            const tmpdir = std.mem.span(libc.getenv("TMPDIR") orelse "/tmp");
            const dp = try std.fmt.allocPrint(ar, "{s}/zinc-driver-{x}.py", .{ tmpdir, rnd });
            const f = try std.Io.Dir.cwd().createFile(io, dp, .{ .exclusive = true, .permissions = .fromMode(0o600) });
            try f.writeStreamingAll(io, py_driver);
            f.close(io);
            driver = try p.gpa.dupe(u8, dp);
            script = .{ .host = dp, .guest = "/code/driver.py" };
        }
        const filter = try seccomp.memfd(ar);
        defer if (filter >= 0) {
            _ = libc.close(filter);
        };
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(ar, try sb.bwrapArgv(ar, bwrap, work_real, if (filter >= 0) filter else -1, limits, script));
        // no --cpu: it would charge the shell's whole lifetime. execShell charges
        // each command instead (from the shell cgroup's cpu.stat).
        try argv.appendSlice(ar, &.{
            prlimit, try std.fmt.allocPrint(ar, "--as={d}", .{limits.mem_bytes}), try std.fmt.allocPrint(ar, "--fsize={d}", .{limits.file_bytes}), try std.fmt.allocPrint(ar, "--nproc={d}", .{limits.procs}), "--core=0", "--nofile=1024", "--",
        });
        if (kind == .bash) try argv.appendSlice(ar, &.{ "bash", "--noprofile", "--norc" }) else try argv.appendSlice(ar, &.{ "python3", "-u", "/code/driver.py" });
        var env = std.process.Environ.Map.init(ar);
        try env.put("PATH", "/usr/bin:/bin");
        const want_scope = sb.scoped(p.gpa, io);
        if (want_scope) for ([_][]const u8{ "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS" }) |k|
            if (libc.getenv(try ar.dupeSentinel(u8, k, 0))) |v| try env.put(k, std.mem.span(v));
        const pass: []const std.Io.File = if (filter >= 0) &.{.{ .handle = filter, .flags = .{ .nonblocking = false } }} else &.{};
        var unit_buf: [40]u8 = undefined;
        const unit_name: ?[]const u8 = blk: {
            if (!want_scope) break :blk null;
            var rnd: [8]u8 = undefined;
            io.random(&rnd);
            break :blk std.fmt.bufPrint(&unit_buf, "zinc-warm-{x}", .{rnd}) catch null;
        };
        var child = blk: {
            if (unit_name) |u| {
                var scoped_argv: std.ArrayList([]const u8) = .empty;
                try scoped_argv.appendSlice(ar, try sb.scopeBase(ar, io, limits));
                try scoped_argv.appendSlice(ar, &.{ "--unit", u, "--" });
                try scoped_argv.appendSlice(ar, argv.items);
                break :blk try std.process.spawn(io, .{ .argv = scoped_argv.items, .environ_map = &env, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe, .inherit_files = pass });
            }
            break :blk try std.process.spawn(io, .{ .argv = argv.items, .environ_map = &env, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe, .inherit_files = pass });
        };
        errdefer if (!handed) {
            child.kill(io);
            _ = child.wait(io) catch {};
        };
        const key_c = try p.gpa.dupe(u8, req.key);
        errdefer if (!handed) p.gpa.free(key_c);
        const work_c = try p.gpa.dupe(u8, work_real);
        errdefer if (!handed) p.gpa.free(work_c);
        const s = try p.gpa.create(Shell);
        errdefer if (!handed) p.gpa.destroy(s);
        s.* = .{ .key = key_c, .work = work_c, .kind = kind, .child = child, .driver = driver, .last_used_ms = p.nowMs() };
        handed = true;
        // systemd-run execs bwrap in place, so child is the scope leader; prove the
        // cgroup holds it before the shell is ever used (no join, no fail-open).
        if (unit_name) |u| {
            s.unit = p.gpa.dupe(u8, u) catch null;
            const cg = scopeCgOf(p, u);
            s.cg = cg;
            if (cg == null or !pidInCgroup(cg.?, child.id.?)) {
                destroyShell(p, s);
                return error.ScopeUnproven;
            }
        }
        s.inner_pid = innerPidRetry(child.id.?, io, &s.mid_pid);
        p.mutex.lockUncancelable(io);
        p.spawns += 1;
        p.mutex.unlock(io);
        var pl = limits;
        pl.wall_ms = 10_000;
        pl.cpu_s = 10;
        pl.quota_bytes = 0;
        const probe = execShell(p, s, p.gpa, if (kind == .bash) "true" else "pass", pl, null, 0);
        if (probe.died or probe.result.exit_code != 0) {
            if (probe.result.stdout.len > 0) p.gpa.free(probe.result.stdout);
            if (probe.result.stderr.len > 0) p.gpa.free(probe.result.stderr);
            ws.freeFiles(p.gpa, probe.result.files);
            destroyShell(p, s);
            return error.ShellDied;
        }
        if (probe.result.stdout.len > 0) p.gpa.free(probe.result.stdout);
        if (probe.result.stderr.len > 0) p.gpa.free(probe.result.stderr);
        ws.freeFiles(p.gpa, probe.result.files);
        return s;
    }
};

fn childExited(io: std.Io, pid: anytype) bool {
    _ = io;
    if (builtin.os.tag != .linux) return false;
    const pid_i: i32 = if (@TypeOf(pid) == i32) @as(i32, pid) else @as(i32, @intCast(@intFromPtr(pid)));
    const rc = std.os.linux.pidfd_open(pid_i, 0);
    if (std.os.linux.errno(rc) != .SUCCESS) return false;
    const fd: i32 = @intCast(rc);
    defer _ = libc.close(fd);
    var pf = [1]libc.pollfd{.{ .fd = fd, .events = libc.POLL.IN, .revents = 0 }};
    return libc.poll(&pf, 1, 0) > 0;
}

/// childExited with a grace period: a shell that just exited (EOF on its pipes)
/// needs a moment before pidfd reports it; without the grace we SIGKILL a corpse
/// and report 137 instead of its real exit code.
pub fn childExitedWait(io: std.Io, pid: anytype, grace_ms: i32) bool {
    _ = io;
    if (builtin.os.tag != .linux) return false;
    const pid_i: i32 = if (@TypeOf(pid) == i32) @as(i32, pid) else @as(i32, @intCast(@intFromPtr(pid)));
    const rc = std.os.linux.pidfd_open(pid_i, 0);
    if (std.os.linux.errno(rc) != .SUCCESS) return false;
    const fd: i32 = @intCast(rc);
    defer _ = libc.close(fd);
    var pf = [1]libc.pollfd{.{ .fd = fd, .events = libc.POLL.IN, .revents = 0 }};
    return libc.poll(&pf, 1, grace_ms) > 0;
}

fn bufPrintZ(buf: []u8, comptime fmt: []const u8, args: anytype) ?[:0]const u8 {
    const s = std.fmt.bufPrint(buf, fmt, args) catch return null;
    if (s.len >= buf.len) return null;
    buf[s.len] = 0;
    return buf[0..s.len :0];
}

/// Host pid of the interpreter inside bwrap, or -1. bwrap runs prlimit, prlimit runs
/// the interpreter, so walk two levels (the leaf's children are the command's jobs).
/// bwrap forks right after exec; retry briefly so a slow fork does not lose it.
fn innerPidRetry(bwrap_pid_anything: anytype, io: std.Io, mid_out: *i32) i32 {
    const bwrap_pid: i32 = if (@TypeOf(bwrap_pid_anything) == i32) @as(i32, bwrap_pid_anything) else @as(i32, @intCast(@intFromPtr(bwrap_pid_anything)));
    var tries: usize = 0;
    while (tries < 100) : (tries += 1) {
        const mid = innerPid(bwrap_pid);
        if (mid > 0) {
            mid_out.* = mid;
            const leaf = innerPid(mid);
            if (leaf > 0) return leaf;
        }
        std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
    }
    return -1;
}

/// Host pid of the interpreter inside bwrap (bwrap's direct child), or -1.
fn innerPid(bwrap_pid: i32) i32 {
    if (builtin.os.tag != .linux) return -1;
    var path_buf: [64]u8 = undefined;
    const path = bufPrintZ(&path_buf, "/proc/{d}/task/{d}/children", .{ bwrap_pid, bwrap_pid }) orelse return -1;
    const fd = libc.open(path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return -1;
    defer _ = libc.close(fd);
    var buf: [64]u8 = undefined;
    const n = libc.read(fd, &buf, buf.len);
    if (n <= 0) return -1;
    var it = std.mem.tokenizeScalar(u8, buf[0..@intCast(n)], ' ');
    const first = it.next() orelse return -1;
    return std.fmt.parseInt(i32, first, 10) catch -1;
}

/// utime+stime+cutime+cstime (clock ticks) of `pid`, or null.
pub fn cpuTicks(pid: i32) ?u64 {
    if (pid <= 0 or builtin.os.tag != .linux) return null;
    var path_buf: [64]u8 = undefined;
    const path = bufPrintZ(&path_buf, "/proc/{d}/stat", .{pid}) orelse return null;
    const fd = libc.open(path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return null;
    defer _ = libc.close(fd);
    var buf: [1024]u8 = undefined;
    const n = libc.read(fd, &buf, buf.len);
    if (n <= 0) return null;
    const text = buf[0..@intCast(n)];
    const close = std.mem.lastIndexOfScalar(u8, text, ')') orelse return null;
    var it = std.mem.tokenizeScalar(u8, text[close + 2 ..], ' ');
    var fields: [16]u64 = undefined;
    var i: usize = 0;
    while (i < fields.len) {
        const f = it.next() orelse break;
        fields[i] = std.fmt.parseInt(u64, f, 10) catch 0;
        i += 1;
    }
    if (i < 15) return null;
    // fields[0] is field 3 (state): utime 14, stime 15, cutime 16, cstime 17
    return fields[11] +% fields[12] +% fields[13] +% fields[14];
}

pub fn ticksPerSec() f64 {
    const n = libc.sysconf(2); // _SC_CLK_TCK
    return if (n > 0) @floatFromInt(n) else 100;
}

test {
    _ = @import("warm_script_text_test.zig");
}
