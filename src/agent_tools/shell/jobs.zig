//! Commands in threads of their own. The agent waits for one as long as it likes; one it no
//! longer waits for (Ctrl+B, its time limit, the model's own wish) goes on in the background,
//! and its output goes into a file that the model can read.
const std = @import("std");
const shell = @import("shell.zig");
const stall = @import("../web/stall.zig");
const Allocator = std.mem.Allocator;
const Flag = std.atomic.Value(bool);
const win = @import("builtin").os.tag == .windows;

pub const max = 8; // in the background at once

/// Called in a command's own thread once it has ended: the chat may be asleep. Set before the first one starts.
pub var on_end: ?*const fn () void = null;

pub const Job = struct {
    ar: std.heap.ArenaAllocator,
    io: std.Io,
    name: []const u8, // the command's first line
    id: u32 = 0, // 0: it never went to the background
    o: shell.Options,
    ask: ?*const fn (*anyopaque, []const u8) bool, // may it reach this host? Only while somebody waits
    ask_ctx: *anyopaque,
    got: anyerror!shell.Out = error.Unfinished,
    quiet: stall.Told = .{}, // that it only waits, and for what
    log: shell.Log = .{},
    over: if (win) void else [2]std.c.fd_t = undefined, // a byte once it ended (Windows looks at `done`)
    done: Flag = .init(false),
    halt: Flag = .init(false),
    late: bool = false, // halted by its time limit
    told: bool = false, // the model knows that it ended
    said: bool = false, // the user does, in a later chat than its own
    heard: u64 = 0, // bytes it had printed when the model last waited for it
    busy: std.atomic.Mutex = .unlocked, // for the two below
    asking: bool = false,
    back: bool = false,
    from: i64,
    thread: std.Thread = undefined,
    joined: bool = false, // it is at its end: only the memory is left
    track: shell.Track = .{}, // the child and its output fd (shell.zig), for a restart
    pid: c_int = -1, // an adopted job's child (the running one is in `track`)
    out_fd: c_int = -1, // an adopted job's output pipe, read by `watch`

    fn lock(j: *Job) void {
        while (!j.busy.tryLock()) std.atomic.spinLoopHint();
    }

    fn work(j: *Job) void {
        j.got = shell.run(j.ar.allocator(), j.io, j.o);
        j.done.store(true, .release);
        const ring = on_end;
        if (comptime !win) _ = std.c.write(j.over[1], "x", 1);
        if (ring) |f| f(); // (`j` can be gone by now)
    }

    fn halted(ctx: *anyopaque) bool {
        const j: *Job = @ptrCast(@alignCast(ctx));
        return j.halt.load(.acquire);
    }

    fn may(ctx: *anyopaque, host: []const u8) bool {
        const j: *Job = @ptrCast(@alignCast(ctx));
        const f = j.ask orelse return false;
        j.lock();
        const alone = j.back;
        j.asking = !alone;
        j.busy.unlock();
        if (alone) return false; // the question's own memory went with the turn
        defer {
            j.lock();
            j.asking = false;
            j.busy.unlock();
        }
        return f(j.ask_ctx, host);
    }

    /// Not while it asks the user something.
    fn leave(j: *Job, id: u32) bool {
        j.lock();
        defer j.busy.unlock();
        if (j.asking) return false;
        j.back = true;
        j.id = id;
        j.log.want.store(true, .release);
        return true;
    }

    /// Bytes in its file: from outside, so a link that the command put there is not followed.
    pub fn printed(j: *const Job) u64 {
        const d = std.Io.Dir.cwd().openDir(j.io, j.o.tmp orelse return 0, .{}) catch return 0;
        defer d.close(j.io);
        const st = d.statFile(j.io, if (j.o.cut) |x| x.name else j.log.name, .{ .follow_symlinks = false }) catch return 0;
        return if (st.kind == .file) st.size else 0;
    }

    pub fn ms(j: *const Job) i64 {
        if (j.done.load(.acquire)) if (j.got) |r| return @intCast(r.ms) else |_| {};
        return clock(j.io) - j.from;
    }

    /// Ends it and frees it. Its thread sees the wish within 50 ms.
    pub fn drop(j: *Job) void {
        j.halt.store(true, .release);
        if (!j.joined) j.thread.join();
        if (comptime !win) for (j.over) |fd| {
            _ = std.c.close(fd);
        };
        var ar = j.ar;
        ar.deinit();
    }
};

pub const Wait = struct {
    limit_s: u32,
    stop: ?*const fn (*anyopaque) bool = null, // the user's Ctrl+C
    ctx: *anyopaque = &.{},
    leave: ?*Flag = null, // Ctrl+B, taken back here once it is done
};

pub const Jobs = struct {
    gpa: Allocator,
    io: std.Io,
    list: std.ArrayList(*Job) = .empty, // those in the background, till the chat ends
    busy: std.atomic.Mutex = .unlocked, // for the list: the composer's thread reads it too
    last: u32 = 0,
    before: std.atomic.Value(u32) = .init(0), // up to this one an earlier chat began them: this one's model hears nothing of them
    key: Flag = .init(false), // Ctrl+B
    waits: Flag = .init(false), // a command is waited for now: the key has something to do
    waiting: std.atomic.Value(u32) = .init(0), // so many are: subagents' commands run side by side

    pub fn lock(s: *Jobs) void {
        while (!s.busy.tryLock()) std.atomic.spinLoopHint();
    }

    /// The chat ends, and what it started with it. The list stays: the box still draws it, until its
    /// own thread is at its end.
    pub fn stop(s: *Jobs) void {
        for (s.list.items) |j| j.halt.store(true, .release); // all at once, then one by one
        for (s.list.items) |j| if (!j.joined) {
            j.thread.join();
            j.joined = true;
        };
    }

    pub fn deinit(s: *Jobs) void {
        s.stop();
        for (s.list.items) |j| j.drop();
        s.list.deinit(s.gpa);
    }

    pub fn start(s: *Jobs, name: []const u8, o: shell.Options) !*Job {
        var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        errdefer ar.deinit();
        const a = ar.allocator();
        const j = try a.create(Job);
        j.* = .{ .ar = undefined, .io = s.io, .name = try a.dupe(u8, name), .o = o, .ask = o.may, .ask_ctx = o.may_ctx, .from = clock(s.io) };
        // it can outlive the turn, and the turn's memory
        j.o.root = try a.dupe(u8, o.root);
        j.o.command = try a.dupe(u8, o.command);
        j.o.cache = try a.dupe(u8, o.cache);
        if (o.tmp) |t| j.o.tmp = try a.dupe(u8, t);
        if (o.path) |p| j.o.path = try a.dupe(u8, p);
        j.o.ro = try all(a, o.ro);
        j.o.named = try all(a, o.named);
        j.o.fixed = try all(a, o.fixed);
        if (o.cut) |c| j.o.cut.?.name = try a.dupe(u8, c.name); // (its command is `command`)
        j.o.may = if (o.may != null) Job.may else null;
        j.o.may_ctx = j;
        j.o.track = &j.track;
        j.o.stop = Job.halted;
        j.o.stop_ctx = j;
        j.o.timeout_s = 24 * 3600; // `wait` has the limit
        j.o.log = &j.log;
        if (j.o.stall) |*x| {
            x.told = &j.quiet;
            x.hint = try a.dupe(u8, x.hint);
        }
        if (comptime !win) if (std.c.pipe(&j.over) != 0) return error.SystemResources;
        errdefer if (comptime !win) for (j.over) |fd| {
            _ = std.c.close(fd);
        };
        j.ar = ar;
        j.thread = try std.Thread.spawn(.{}, Job.work, .{j});
        return j;
    }

    /// Until it ends (true: read `got`, then `drop` it) or goes to the background (false).
    pub fn wait(s: *Jobs, j: *Job, w: Wait) !bool {
        if (w.leave != null) s.key.store(false, .release); // pressed before this one
        if (w.leave != null) _ = s.waiting.fetchAdd(1, .acq_rel);
        s.waits.store(w.leave != null, .release);
        defer s.waits.store(w.leave != null and s.waiting.fetchSub(1, .acq_rel) > 1, .release);
        var end = clock(s.io) + @as(i64, w.limit_s) * 1000;
        var was = clock(s.io);
        while (!j.done.load(.acquire)) {
            if (comptime win) std.Io.sleep(s.io, .fromMilliseconds(15), .awake) catch {} else {
                var fds = [_]std.posix.pollfd{.{ .fd = j.over[0], .events = std.posix.POLL.IN, .revents = 0 }};
                _ = std.c.poll(&fds, fds.len, 50);
            }
            const now = clock(s.io);
            defer was = now;
            j.lock();
            const asking = j.asking;
            j.busy.unlock();
            if (asking) end += now - was; // the user's time to answer is not the command's
            if (w.stop) |f| if (f(w.ctx)) j.halt.store(true, .release);
            if (j.halt.load(.acquire) or asking) continue;
            const key = if (w.leave) |l| l.swap(false, .acq_rel) else false;
            const idle = j.quiet.idle.load(.acquire); // it does nothing (stall.zig)
            if (!key and !idle and now < end) continue;
            if (try s.leave(j)) return false;
            if (key or now < end) continue; // no room for it: it stays here
            j.late = true;
            j.halt.store(true, .release);
        }
        return true;
    }

    /// To the background. False: there is no place for its output, too many are there, or it asks something.
    pub fn leave(s: *Jobs, j: *Job) !bool {
        const tmp = j.o.tmp orelse return false;
        if (s.running() >= max) return false;
        s.lock();
        defer s.busy.unlock();
        try s.list.ensureUnusedCapacity(s.gpa, 1);
        j.log.dir = tmp;
        j.log.name = try std.fmt.allocPrint(j.ar.allocator(), "job-{d}.txt", .{s.last + 1});
        if (!j.leave(s.last + 1)) return false;
        s.last += 1;
        s.list.appendAssumeCapacity(j);
        return true;
    }

    /// One handed over by a restart (restart.zig): its child kept running through
    /// the exec, its output pipe with it. pid < 0: it was already over.
    pub const Adopt = struct {
        id: u32,
        name: []const u8,
        command: []const u8,
        tmp: []const u8,
        log_name: []const u8,
        pid: c_int = -1,
        fd: c_int = -1,
        from_ms: i64 = 0,
        told: bool = false,
        said: bool = false,
        heard: u64 = 0,
        late: bool = false,
        halted: bool = false,
        got_text: []const u8 = "",
        got_code: i32 = 0,
        got_end: shell.End = .exited,
        got_ms: u64 = 0,
        root: []const u8 = ".",
    };

    pub fn adopt(s: *Jobs, list: []const Adopt, last_id: u32, before_id: u32) !void {
        s.lock();
        defer s.busy.unlock();
        try s.list.ensureUnusedCapacity(s.gpa, list.len);
        for (list) |x| {
            var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
            errdefer ar.deinit();
            const a = ar.allocator();
            const j = try a.create(Job);
            j.* = .{
                .ar = undefined,
                .io = s.io,
                .name = try a.dupe(u8, x.name),
                .id = x.id,
                .o = .{ .root = try a.dupe(u8, x.root), .command = try a.dupe(u8, x.command), .cache = "", .tmp = try a.dupe(u8, x.tmp) },
                .ask = null,
                .ask_ctx = j,
                .from = x.from_ms,
                .told = x.told,
                .said = x.said,
                .heard = x.heard,
                .late = x.late,
                .halt = .init(x.halted),
                .back = true,
                .pid = x.pid,
                .out_fd = x.fd,
            };
            j.log.dir = j.o.tmp.?;
            j.log.name = try a.dupe(u8, x.log_name);
            j.log.want.store(true, .release);
            if (comptime !win) if (std.c.pipe(&j.over) != 0) return error.SystemResources;
            j.ar = ar;
            if (x.pid >= 0) {
                j.thread = try std.Thread.spawn(.{}, watch, .{j});
            } else {
                j.got = .{ .text = try a.dupe(u8, x.got_text), .code = x.got_code, .end = x.got_end, .ms = x.got_ms };
                j.done.store(true, .release);
                j.joined = true;
            }
            s.list.appendAssumeCapacity(j);
        }
        s.last = @max(s.last, last_id);
        s.before.store(before_id, .release);
    }

    /// An adopted job's thread: read its pipe into its file until its child ends.
    fn watch(j: *Job) void {
        if (win) return; // (no job is ever adopted there: /restart does not take over)
        const a = j.ar.allocator();
        const io = j.io;
        var kept: shell.Kept = .{};
        defer {
            if (j.out_fd >= 0) _ = std.c.close(j.out_fd);
        }
        defer j.log.close(io);
        var status: c_int = 0;
        var exited = false;
        var drained_at: i64 = 0;
        var buf: [65536]u8 = undefined;
        while (true) {
            if (j.halt.load(.acquire)) {
                _ = std.c.kill(-j.pid, .KILL);
                _ = std.c.kill(j.pid, .KILL);
            }
            j.log.follow(io, kept.all.items, "");
            if (j.out_fd >= 0 and !exited) {
                var p = [_]std.posix.pollfd{.{ .fd = j.out_fd, .events = std.posix.POLL.IN, .revents = 0 }};
                _ = std.c.poll(&p, p.len, 50);
                if (p[0].revents != 0) {
                    const n = std.c.read(j.out_fd, &buf, buf.len);
                    if (n == 0 or (n < 0 and std.c.errno(n) != .INTR)) {
                        _ = std.c.close(j.out_fd);
                        j.out_fd = -1;
                    } else if (n > 0) {
                        kept.add(a, buf[0..@intCast(n)]) catch {};
                        j.log.follow(io, kept.all.items, buf[0..@intCast(n)]);
                    }
                }
            } else if (j.out_fd >= 0) { // the child ended: take the rest, briefly
                const n = std.c.read(j.out_fd, &buf, buf.len);
                if (n > 0) {
                    kept.add(a, buf[0..@intCast(n)]) catch {};
                    j.log.follow(io, kept.all.items, buf[0..@intCast(n)]);
                    continue;
                }
                if (n == 0 or clock(io) - drained_at > 2000) break;
            } else {
                std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
            }
            if (!exited) {
                var st: c_int = 0;
                const wr = std.c.waitpid(j.pid, &st, 1); // WNOHANG
                if (wr > 0) {
                    exited = true;
                    status = st;
                    drained_at = clock(io);
                    if (j.out_fd < 0) break;
                } else if (wr < 0 and @backingInt(std.c.errno(wr)) == 10) { // ECHILD: reaped elsewhere
                    break; // reaped elsewhere: the pipe already told all it had
                }
            }
        }
        const halted = j.halt.load(.acquire);
        var code: i32 = 128 + 9;
        if (status & 0x7f == 0) code = (status >> 8) & 0xff else if (status & 0x7f != 0x7f) code = 128 + (status & 0x7f);
        j.log.follow(io, kept.all.items, "");
        j.got = .{ .text = kept.said(a, io, j.o, code != 0) catch &.{}, .code = code, .end = if (halted) .stopped else .exited, .ms = @intCast(clock(io) - j.from) };
        j.done.store(true, .release);
        if (comptime !win) _ = std.c.write(j.over[1], "x", 1);
        if (on_end) |f| f();
    }

    pub fn get(s: *Jobs, id: u32) ?*Job {
        s.lock();
        defer s.busy.unlock();
        for (s.list.items) |j| if (j.id == id) return j;
        return null;
    }

    /// One that ended and that the model has not heard of.
    pub fn news(s: *Jobs) ?*Job {
        s.lock();
        defer s.busy.unlock();
        for (s.list.items) |j| if (!j.told and j.id > s.before.load(.acquire) and j.done.load(.acquire)) return j;
        return null;
    }

    /// One that ended and that an earlier chat began: a word to the user, once. (Its model hears of
    /// it if that chat comes back.)
    pub fn stray(s: *Jobs) ?*Job {
        s.lock();
        defer s.busy.unlock();
        for (s.list.items) |j| if (!j.told and !j.said and j.id <= s.before.load(.acquire) and j.done.load(.acquire)) return j;
        return null;
    }

    /// Whether one was ever begun in this chat.
    pub fn any(s: *Jobs) bool {
        s.lock();
        defer s.busy.unlock();
        return s.list.items.len > 0;
    }

    pub fn running(s: *Jobs) usize {
        s.lock();
        defer s.busy.unlock();
        var n: usize = 0;
        for (s.list.items) |j| n += @intFromBool(!j.done.load(.acquire));
        return n;
    }
};

fn all(a: Allocator, l: []const []const u8) ![]const []const u8 {
    const out = try a.alloc([]const u8, l.len);
    for (out, l) |*x, s| x.* = try a.dupe(u8, s);
    return out;
}

fn clock(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms));
}

test {
    _ = @import("jobs_test.zig");
}
