//! The program on disk is not the one running here: say so once, and `/restart` takes
//! this same process over in place (execve: same pid, terminal and children). The chat,
//! what is typed and queued, the mode and model, background jobs and /remote are handed
//! over in a nameless file; a forked child first asks the new program to read it, so a
//! new program that cannot start leaves this chat standing. A model loaded in this
//! process (`--local`) loads again after the exec, as its startup options cross with it.
const std = @import("std");
const builtin = @import("builtin");
const libc = @import("../../operating_systems/pc.zig").c;
const pc = @import("../../operating_systems/pc.zig");
const config = @import("../../config.zig");
const os = @import("../../operating_systems/os.zig");
const Chat = @import("repl.zig").Chat;
const start = @import("saved_chats/start.zig");
const Row = start.Row;
const Sampler = @import("../../engine/text_generation/choosing_words/sampler.zig").SampleParams;
const tl = @import("../../engine/text_generation/thinking/think_level.zig");

/// What the executable file was when this chat began: replaced means another inode,
/// or another size or time at the same path.
pub const Stamp = struct {
    inode: std.Io.File.INode = 0,
    size: u64 = 0,
    mtime: i96 = 0,
    ok: bool = false,
    path: []const u8 = "", // the file that was stamped (owned by the chat, when set there)

    pub fn of(io: std.Io, path: []const u8) Stamp {
        const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return .{};
        return .{ .inode = st.inode, .size = st.size, .mtime = st.mtime.nanoseconds, .ok = true, .path = path };
    }

    pub fn same(a: Stamp, b: Stamp) bool {
        return a.ok and b.ok and a.inode == b.inode and a.size == b.size and a.mtime == b.mtime;
    }
};

/// This executable's path as it stands on disk now: what /proc/self/exe names after the
/// file was replaced is the old path with " (deleted)" on it, and the path itself is the new one.
pub fn pathOf(buf: []u8) ?[]const u8 {
    return stripDeleted(os.selfExe(buf) orelse return null);
}

pub fn stripDeleted(p: []const u8) []const u8 {
    const gone = " (deleted)";
    return if (std.mem.endsWith(u8, p, gone)) p[0 .. p.len - gone.len] else p;
}

/// Remember the executable as it is now, once: this chat began with it.
pub fn begin(c: *Chat) void {
    if (c.exe_stamp != null) return;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const p = pathOf(&buf) orelse return;
    const own = c.gpa.dupe(u8, p) catch return;
    c.exe_stamp = Stamp.of(c.io, own);
}

/// Whether the file on disk is another one than the stamp, or gone.
pub fn replaced(c: *Chat) bool {
    const was = c.exe_stamp orelse {
        begin(c);
        return false;
    };
    if (!was.ok) return false;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = if (was.path.len > 0) was.path else pathOf(&buf) orelse return false;
    const now = Stamp.of(c.io, path);
    return !now.ok or !was.same(now);
}

/// Between turns, once: the running program is not the one on disk any more.
pub fn check(c: *Chat) !void {
    if (c.exe_told or !replaced(c)) return;
    c.exe_told = true;
    try c.note("Zinc on disk has changed since this chat began. /restart starts the new one here, without leaving this chat.", .{});
}

/// What mode the new program starts in, in the words --restart-mode takes.
pub fn modeOf(c: *const Chat) []const u8 {
    const k = c.coder orelse return "auto";
    return if (k.yolo) "yolo" else if (k.planning) "plan" else if (k.mode == .manual) "manual" else "auto";
}

// ---- what crosses the exec ----

pub const LineS = struct { shown: []const u8 = "", pastes: []const []const u8 = &.{}, ours: bool = false };
pub const RowS = struct { line: u32 = 0, from: u32 = 0, to: u32 = 0 };

/// The composer's (or, cooked, nobody's): the line, the queue, the screen's text and
/// the terminal's saved settings. Taken under the dock's lock, then frozen, so what
/// stands there is what the new program draws.
pub const Snap = struct {
    typed: LineS = .{},
    typed_cur: usize = 0,
    queue: []const LineS = &.{},
    open_idx: i64 = -1, // in `queue`: the one being changed in the line
    draft: ?LineS = null, // what stood in the line under it
    queue_held: bool = false,
    kept: ?LineS = null, // the put-away draft (Ctrl+S)
    now_cmds: []const []const u8 = &.{},
    screen_b64: []const u8 = "", // the own screen's text, still standing in the terminal
    screen_style_b64: []const u8 = "",
    screen_width: usize = 0,
    screen_rows: []const RowS = &.{},
    termios_b64: []const u8 = "", // the terminal as it was before raw mode, and as raw
    termios_raw_b64: []const u8 = "",
    panel: bool = false, // a question stands: nothing is handed over under it
};

pub const JobS = struct {
    id: u32 = 0,
    name: []const u8 = "",
    command: []const u8 = "",
    tmp: []const u8 = "",
    log_name: []const u8 = "",
    pid: c_int = -1, // -1: already over
    fd: c_int = -1, // its output pipe's read end, kept open across the exec
    from_ms: i64 = 0,
    told: bool = false,
    said: bool = false,
    heard: u64 = 0,
    late: bool = false,
    halted: bool = false,
    got_text: []const u8 = "",
    got_code: i32 = 0,
    got_end: []const u8 = "exited",
    got_ms: u64 = 0,
    root: []const u8 = ".",
};

pub const SessS = struct { token: []const u8 = "", until: i64 = 0 };
pub const EvS = struct { seq: u64 = 0, kind: []const u8 = "", data: []const u8 = "" };

pub const RemoteS = struct {
    port: u16 = 0,
    bound: []const [4]u8 = &.{},
    listeners: []const c_int = &.{},
    secret: []const u8 = "", // base32, as remote-auth.json keeps it
    last_step: ?u64 = null,
    wrong: u32 = 0,
    locked_until: i64 = 0,
    next_lock_s: i64 = 300,
    sessions: []const SessS = &.{},
    events: []const EvS = &.{},
    events_last: u64 = 0,
};

pub const State = struct {
    v: u32 = 1,
    pid: c_int = 0,
    conv: []const u8 = "",
    folder: []const u8 = "",
    learn: bool = false,
    use_model: []const u8 = "", // provider/model, when one answers from elsewhere
    think: []const u8 = "",
    show_thinking: bool = false,
    system_user: []const u8 = "",
    refill: []const u8 = "",
    resume_work: bool = false, // a reply was interrupted: carry on by itself
    remote_off: bool = false, // /remote was turned off here, whatever the setting says
    params: Sampler = .{},
    seed: ?u64 = null,
    max_tokens: usize = 0,
    snap: Snap = .{},
    jobs: []const JobS = &.{},
    jobs_last: u32 = 0,
    jobs_before: u32 = 0,
    remote: ?RemoteS = null,
};

/// The state this program was exec'd with, read at its start (chat.zig). Null: none.
pub var handed: ?State = null;
/// In a test build: the exec that `run` would have made, instead of making it
/// (the state as the JSON that would cross, on the chat's allocator).
pub var test_state_json: ?[]u8 = null;
pub var test_then: ?start.Then = null;
var bad_job: u32 = 0; // the running job that cannot be handed over, when building fails

const env_name = "ZINC_RESTART_FD";

/// A file with no name, for whoever reads it next: a memfd here, a deleted
/// temp file where there is none. Null: no exec on this system.
fn anonFd() ?c_int {
    if (builtin.os.tag == .linux) {
        const rc = std.os.linux.memfd_create("zinc-restart", 0);
        return if (std.os.linux.errno(rc) == .SUCCESS) @intCast(rc) else null;
    }
    if (builtin.os.tag == .macos) {
        var p = "/tmp/zinc-restart-XXXXXX".*;
        const fd = mkstemp(&p);
        if (fd < 0) return null;
        _ = libc.unlink(&p);
        return fd;
    }
    return null;
}
extern "c" fn mkstemp(template: [*:0]u8) c_int;

fn writeAllFd(fd: c_int, bytes: []const u8) !void {
    var at: usize = 0;
    while (at < bytes.len) {
        const n = libc.write(fd, bytes.ptr + at, bytes.len - at);
        if (n <= 0) return error.WriteFailed;
        at += @intCast(n);
    }
}

fn readAllFd(fd: c_int, a: std.mem.Allocator) ![]u8 {
    _ = libc.lseek(fd, 0, libc.SEEK.SET);
    var out: std.ArrayList(u8) = .empty;
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = libc.read(fd, &buf, buf.len);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try out.appendSlice(a, buf[0..@intCast(n)]);
        if (out.items.len > 256 << 20) return error.TooLarge;
    }
    return out.toOwnedSlice(a);
}

fn writeState(fd: c_int, a: std.mem.Allocator, st: *const State) !void {
    const bytes = try std.json.Stringify.valueAlloc(a, st.*, .{});
    defer a.free(bytes);
    _ = libc.lseek(fd, 0, libc.SEEK.SET);
    if (libc.ftruncate(fd, 0) != 0) return error.WriteFailed;
    try writeAllFd(fd, bytes);
    _ = libc.lseek(fd, 0, libc.SEEK.SET);
}

fn fdLive(fd: c_int) bool {
    return fd >= 0 and libc.fcntl(fd, libc.F.GETFD, @as(c_int, 0)) >= 0;
}

fn validate(st: *const State, own_pid: bool) bool {
    if (st.v != 1) return false;
    if (own_pid and st.pid != libc.getpid()) return false;
    if (st.conv.len >= 64 or st.folder.len == 0 or st.folder.len >= std.fs.max_path_bytes) return false;
    for (st.jobs) |j| {
        if (j.pid >= 0 and !(fdLive(j.fd) and j.log_name.len > 0)) return false;
    }
    if (st.remote) |r| {
        if (r.listeners.len == 0 or r.port == 0) return false;
        for (r.listeners) |fd| if (!fdLive(fd)) return false;
    }
    return true;
}

fn readState(fd: c_int, a: std.mem.Allocator, own_pid: bool) !State {
    const bytes = try readAllFd(fd, a); // (kept: the parsed strings stand in it)
    var st = try std.json.parseFromSliceLeaky(State, a, bytes, .{ .ignore_unknown_fields = true });
    if (!validate(&st, own_pid)) return error.BadState;
    return st;
}

/// `zn __restart-check`: can this program read the handed-over state? (main.zig)
/// The probe child runs this and exits; the terminal and the chat are untouched.
pub fn checkFd(fd: c_int, a: std.mem.Allocator) bool {
    var ar: std.heap.ArenaAllocator = .init(a);
    defer ar.deinit();
    _ = readState(fd, ar.allocator(), false) catch return false;
    return true;
}

/// Empty it, not unsetenv: unsetenv memmoves the startup environment array in place,
/// leaving a null hole in the block std.Io.Threaded snapshot at start, and the first
/// spawn after the exec reads that hole and crashes. An empty value parses as no state.
fn clearEnv() void {
    _ = pc.setenv(env_name.ptr, "", 1);
}

/// At a restarted start: the state in the environment, read once and gone from
/// there, so nothing this program starts inherits it.
pub fn loadHanded(a: std.mem.Allocator) !State {
    const v = libc.getenv(env_name) orelse return error.NoState;
    const fd = std.fmt.parseInt(c_int, std.mem.span(v), 10) catch return error.NoState;
    defer {
        clearEnv();
        _ = libc.close(fd);
    }
    return readState(fd, a, true);
}

fn setCloexec(fd: c_int, on: bool) void {
    const fl = libc.fcntl(fd, libc.F.GETFD, @as(c_int, 0));
    if (fl < 0) return;
    const nf: c_int = if (on) fl | libc.FD_CLOEXEC else fl & ~@as(c_int, libc.FD_CLOEXEC);
    _ = libc.fcntl(fd, libc.F.SETFD, nf);
}

/// The fds the state names stay open across the exec; put them back when staying.
fn keepFds(st: *const State, fd: c_int, on: bool) void {
    setCloexec(fd, on);
    for (st.jobs) |j| if (j.fd >= 0) setCloexec(j.fd, on);
    if (st.remote) |r| for (r.listeners) |l| setCloexec(l, on);
}

/// Ask the new program to read the state, in a child: true only on a clean yes.
/// The child execs the new file and exits before touching anything else, so a
/// failure here costs this chat nothing.
fn probe(exe: [*:0]const u8) bool {
    const pid = libc.fork();
    if (pid < 0) return false;
    if (pid == 0) {
        const argv: [3:null]?[*:0]const u8 = .{ exe, "__restart-check", null };
        _ = libc.execve(exe, &argv, @ptrCast(libc.environ));
        libc._exit(127);
    }
    const deadline = termNow() + 10_000;
    while (true) {
        var status: c_int = 0;
        const r = libc.waitpid(pid, &status, 1); // WNOHANG
        if (r == pid) return status & 0x7f == 0 and (status >> 8) & 0xff == 0;
        if (r < 0) return false;
        if (termNow() > deadline) {
            _ = libc.kill(pid, .KILL);
            _ = libc.waitpid(pid, &status, 0);
            return false;
        }
        const req: libc.timespec = .{ .sec = 0, .nsec = 5 * std.time.ns_per_ms };
        _ = libc.nanosleep(&req, null);
    }
}

fn termNow() i64 {
    var ts: libc.timespec = undefined;
    _ = libc.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(ts.nsec, std.time.ns_per_ms);
}

/// The folder the new program works in (the learn chat's is its learning folder).
fn folderOf(c: *Chat, a: std.mem.Allocator) ?[]const u8 {
    if (c.learn_text.len > 0) {
        if (c.coder) |k| return k.project.root;
        if (c.home.len > 0) return std.fmt.allocPrint(a, "{s}/{s}/learning/lang/java", .{ c.home, config.dataDirName(c.io, c.home) }) catch return null;
    }
    if (c.coder) |k| return k.project.root; // (--cwd, when the chat was started with one)
    return std.Io.Dir.cwd().realPathFileAlloc(c.io, ".", a) catch null;
}

/// The whole hand-over, from the chat as it stands on this thread.
fn buildState(c: *Chat, a: std.mem.Allocator, snap: *const Snap) !?State {
    var st: State = .{ .pid = libc.getpid(), .conv = c.conv_id orelse "", .folder = folderOf(c, a) orelse return null, .learn = c.learn_text.len > 0 };
    st.snap = snap.*;
    st.system_user = c.system_user;
    st.refill = c.refill orelse "";
    st.show_thinking = c.disp.show_thinking;
    st.max_tokens = c.eng.knobs().max.*;
    st.seed = c.eng.knobs().seed.*;
    st.params = c.eng.knobs().params.*;
    var tb: [24]u8 = undefined;
    st.think = try a.dupe(u8, tl.name(&tb, c.convo.think));
    if (c.eng == .remote) if (c.eng.remote.far()) |x| {
        st.use_model = try std.fmt.allocPrint(a, "{s}/{s}", .{ x.entry.id, x.model.id });
    };
    const last = if (c.convo.msgs.items.len > 0) c.convo.msgs.items[c.convo.msgs.items.len - 1] else null;
    st.resume_work = (c.working.load(.acquire) or c.restart_pending.load(.acquire)) and (last == null or last.?.role != .assistant);
    // background jobs: a running one crosses with its child and its output pipe
    if (c.coder) |k| if (k.jobs) |s| {
        s.lock();
        const ptrs = try a.dupe(std.meta.Elem(@TypeOf(s.list.items)), s.list.items);
        const last_id = s.last;
        const before = s.before.load(.acquire);
        s.busy.unlock();
        st.jobs_last = last_id;
        st.jobs_before = before;
        var jobs: std.ArrayList(JobS) = .empty;
        for (ptrs) |j| {
            var js: JobS = .{
                .id = j.id,
                .name = j.name,
                .command = j.o.command,
                .tmp = j.o.tmp orelse "",
                .log_name = j.log.name,
                .from_ms = j.from,
                .told = j.told,
                .said = j.said,
                .heard = j.heard,
                .late = j.late,
                .halted = j.halt.load(.acquire),
                .root = k.project.root,
            };
            if (j.done.load(.acquire)) {
                if (j.got) |r| {
                    js.got_text = r.text;
                    js.got_code = r.code;
                    js.got_end = @tagName(r.end);
                    js.got_ms = r.ms;
                } else |_| {}
            } else {
                // a screen job reads a terminal, not a pipe: it cannot cross
                if (j.o.screen != null or j.track.pid < 0 or j.track.fd < 0) {
                    bad_job = j.id;
                    return null;
                }
                js.pid = j.track.pid;
                js.fd = j.track.fd;
            }
            try jobs.append(a, js);
        }
        st.jobs = jobs.items;
    };
    // /remote: its sockets, its secret and sign-ins, and what it has said
    if (c.ctl) |ctl| {
        if (ctl.srv) |srv| {
            srv.auth_mu.lockUncancelable(c.io);
            const auth = srv.cfg.auth.*;
            srv.auth_mu.unlock(c.io);
            var enc: [32]u8 = undefined;
            const secret = @import("permissions/remote_auth.zig").base32Encode(&enc, &auth.secret);
            var sess: std.ArrayList(SessS) = .empty;
            for (auth.sessions) |s| if (s.active) try sess.append(a, .{ .token = try a.dupe(u8, &s.token), .until = s.until });
            const kept = try srv.cfg.log.snapshot(a);
            var evs: std.ArrayList(EvS) = .empty;
            for (kept.events) |e| try evs.append(a, .{ .seq = e.seq, .kind = e.kind, .data = e.data });
            const listeners = try a.alloc(c_int, srv.listeners.len);
            for (srv.listeners, listeners) |f, *x| x.* = f;
            st.remote = .{
                .port = srv.port,
                .bound = srv.bound,
                .listeners = listeners,
                .secret = try a.dupe(u8, secret),
                .last_step = auth.last_step,
                .wrong = auth.wrong,
                .locked_until = auth.locked_until,
                .next_lock_s = auth.next_lock_s,
                .sessions = sess.items,
                .events = evs.items,
                .events_last = kept.seq,
            };
        } else st.remote_off = true;
    }
    return st;
}

/// `/restart`. True: stay in this chat (nothing was taken away). False is never
/// returned: success is the exec itself, in this process, at once - between two
/// steps of a running turn as much as at rest, with what is typed and queued
/// handed over instead of refused.
pub fn run(c: *Chat) !bool {
    defer c.restart_pending.store(false, .release); // (staying: the stop it asked for is spent; an exec never returns here)
    if (builtin.os.tag == .windows or !start.Then.can) {
        try c.note("/restart is not available on this system. Leave with /exit and start zinc again to use the new program.", .{});
        return true;
    }
    if (!c.typed) {
        try c.note("/restart only at this terminal. Nothing was restarted.", .{});
        return true;
    }
    // (a model loaded in this process (--local) is gone with the exec and loads again
    // in the new program, from the startup options that cross with it (start.zig Then))
    if (!replaced(c)) {
        try c.note("Zinc on disk is the one running here. Nothing to restart.", .{});
        return true;
    }
    c.exe_told = true;
    try c.save(); // the older saved copy is what a failure would resume
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const learn = c.learn_text.len > 0;
    const folder = folderOf(c, a) orelse {
        try c.note("/restart: this folder could not be told. Stay here, or leave with /exit and start zinc again in it.", .{});
        return true;
    };
    var snap: Snap = .{};
    if (c.restart_snap) |s| _ = try s.f(s.ctx, a, &snap);
    if (snap.panel) {
        try c.note("/restart: a question stands. Answer it first, then /restart.", .{});
        return true;
    }
    var st = (try buildState(c, a, &snap)) orelse {
        try c.note("/restart: background job {d} cannot be handed over (it runs on a screen). End it first, then /restart.", .{bad_job});
        return true;
    };
    const fd = anonFd() orelse {
        try c.note("/restart: no nameless file for the hand-over here. Stay here, or leave with /exit and start zinc again.", .{});
        return true;
    };
    // every exit path below that stays puts the fds and the box back as they were
    const stay = struct {
        fn go(c_: *Chat, fd_: c_int, st_: *const State) void {
            keepFds(st_, fd_, true);
            _ = libc.close(fd_);
            _ = pc.unsetenv(env_name.ptr); // (here setenv already moved the array: no hole in the startup block)
            if (c_.restart_freeze) |f| f.f(f.ctx, false);
        }
    }.go;
    try writeState(fd, a, &st);
    {
        var nb: [16]u8 = undefined;
        const n = std.fmt.bufPrintSentinel(&nb, "{d}", .{fd}, 0) catch unreachable;
        _ = pc.setenv(env_name.ptr, n.ptr, 1);
    }
    keepFds(&st, fd, false);
    var b: [std.fs.max_path_bytes:0]u8 = undefined;
    const exe = pathOf(&b) orelse {
        stay(c, fd, &st);
        try c.note("/restart: this program's path could not be told. Nothing was restarted.", .{});
        return true;
    };
    if (exe.len >= b.len) {
        stay(c, fd, &st);
        try c.note("/restart: this program's path does not fit. Nothing was restarted.", .{});
        return true;
    }
    if (@intFromPtr(exe.ptr) != @intFromPtr(&b)) @memcpy(b[0..exe.len], exe);
    b[exe.len] = 0;
    var t = start.Then.of(&.{ .folder = folder, .id = st.conv }) orelse {
        stay(c, fd, &st);
        try c.note("/restart: this folder or chat name does not fit. Stay here, or leave with /exit and start zinc again.", .{});
        return true;
    };
    t.setMode(modeOf(c));
    t.learn = learn;
    t.handover = true;
    if (st.use_model.len > 0) t.setUse(st.use_model);
    if (builtin.is_test) { // (exec'ing the test binary would restart the tests)
        if (test_state_json) |old| c.gpa.free(old);
        test_state_json = std.json.Stringify.valueAlloc(c.gpa, st, .{}) catch null;
        test_then = t;
        stay(c, fd, &st);
        return true;
    }
    if (!probe(&b)) {
        stay(c, fd, &st);
        try c.note("/restart: the new Zinc could not start here, or could not read what was handed to it. Nothing was restarted: this chat goes on as it was.", .{});
        return true;
    }
    try c.note("Restarting with the new Zinc, in place. This chat goes on there, with its text, queue, mode, model, background jobs and /remote; a reply that was running goes on by itself.", .{});
    if (c.restart_freeze) |f| f.f(f.ctx, true);
    {
        const req: libc.timespec = .{ .sec = 0, .nsec = 50 * std.time.ns_per_ms };
        _ = libc.nanosleep(&req, null); // (let the box finish the keys it had read)
    }
    // the box stands still now: take the last snapshot, with what was typed since
    if (c.restart_snap) |s| {
        snap = .{};
        _ = try s.f(s.ctx, a, &snap);
    }
    if (try buildState(c, a, &snap)) |st2| {
        st = st2;
        try writeState(fd, a, &st);
    }
    t.go(c.gpa, start.my_args); // only ever returns when the exec itself failed
    stay(c, fd, &st);
    try c.note("/restart: the new Zinc could not be started over this chat. Nothing was restarted: this chat goes on as it was.", .{});
    return true;
}

test "restart: a replaced program is told once; the hand-over names folder, chat and mode, and carries typed text and the queue" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "zn", .data = "old program" });
    var ar: std.heap.ArenaAllocator = .init(a);
    defer ar.deinit();
    const aa = ar.allocator();
    const exe = try tmp.dir.realPathFileAlloc(io, "zn", aa);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var r: @import("who_answers/remote.zig").Remote = .{ .gpa = a, .port = 0 };
    var c = Chat.init(a, io, .{ .remote = &r }, &out.writer, false);
    defer c.deinit();
    c.typed = true;
    c.exe_stamp = Stamp.of(io, exe);
    defer c.exe_stamp.?.path = ""; // the arena's slice: Chat.deinit must not free it
    try check(&c);
    try t.expect(std.mem.indexOf(u8, out.written(), "has changed") == null); // not replaced yet
    try tmp.dir.writeFile(io, .{ .sub_path = "zn", .data = "new program, longer" });
    try check(&c);
    try t.expect(std.mem.indexOf(u8, out.written(), "has changed") != null and std.mem.indexOf(u8, out.written(), "/restart") != null);
    const said = out.written().len;
    try check(&c);
    try t.expectEqual(said, out.written().len); // and not again
    // typed text and a queue ride along instead of refusing the restart
    const SnapOf = struct {
        fn f(_: *anyopaque, aa_: std.mem.Allocator, s: *Snap) anyerror!bool {
            var q: std.ArrayList(LineS) = .empty;
            try q.append(aa_, .{ .shown = "queued one" });
            try q.append(aa_, .{ .shown = "queued two", .ours = true });
            s.typed = .{ .shown = "half a th", .pastes = &.{} };
            s.typed_cur = 9;
            s.queue = q.items;
            return true;
        }
    };
    var dummy: u8 = 0;
    c.restart_snap = .{ .ctx = &dummy, .f = SnapOf.f };
    defer c.restart_snap = null;
    try t.expect(try run(&c)); // (in a test it stays, with the exec recorded)
    try t.expect(test_state_json != null and test_then != null);
    defer test_state_json = null;
    defer a.free(test_state_json.?);
    defer test_then = null;
    const st = try std.json.parseFromSliceLeaky(State, aa, test_state_json.?, .{ .ignore_unknown_fields = true });
    try t.expectEqualStrings("half a th", st.snap.typed.shown);
    try t.expectEqual(@as(usize, 9), st.snap.typed_cur);
    try t.expectEqual(@as(usize, 2), st.snap.queue.len);
    try t.expectEqualStrings("queued two", st.snap.queue[1].shown);
    try t.expect(st.snap.queue[1].ours);
    try t.expect(!st.resume_work); // nothing was running
    try t.expect(test_then.?.handover);
    try t.expectEqualStrings("auto", test_then.?.modeText());
    try t.expectEqualStrings("/tmp", stripDeleted("/tmp (deleted)")[0..4]);
    try t.expectEqualStrings("/tmp", stripDeleted("/tmp"));
    // a question standing: nothing is handed over
    const PanelSnap = struct {
        fn f(_: *anyopaque, _: std.mem.Allocator, s: *Snap) anyerror!bool {
            s.panel = true;
            return true;
        }
    };
    c.restart_snap = .{ .ctx = &dummy, .f = PanelSnap.f };
    try t.expect(try run(&c));
    try t.expect(test_state_json != null); // (still the first exec: none was recorded anew)
}

test "restart: a chat on this program's own model (--local) is handed over too, to load again there" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    const engine = @import("../../engine/models/qwen4/model.zig");
    const testdata = @import("../../tests/testdata.zig");
    var ar: std.heap.ArenaAllocator = .init(a);
    defer ar.deinit();
    const aa = ar.allocator();
    var ckpt = engine.Checkpoint.init(a);
    defer ckpt.deinit();
    try ckpt.addSafetensors(testdata.model);
    var model = try engine.Model.init(a, &ckpt, testdata.config);
    defer model.deinit();
    var session = try engine.Session.init(a, &model, null);
    defer session.deinit();
    var tok = try @import("chat_test.zig").tinyTokenizer(aa); // (the arena's)
    var eng: @import("turn.zig").Engine = .{ .gpa = a, .session = &session, .tok = &tok };
    defer eng.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "zn", .data = "old program" });
    const exe = try tmp.dir.realPathFileAlloc(io, "zn", aa);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var c = Chat.init(a, io, .{ .local = &eng }, &out.writer, false);
    defer c.deinit();
    c.typed = true;
    c.exe_stamp = Stamp.of(io, exe);
    defer c.exe_stamp.?.path = "";
    try tmp.dir.writeFile(io, .{ .sub_path = "zn", .data = "new program, longer" });
    try c.convo.add(.{ .role = .user, .content = "hello" });
    c.restart_pending.store(true, .release); // (/restart at Enter stopped its stream; the turn unwound)
    defer {
        if (test_state_json) |j| a.free(j);
        test_state_json = null;
    }
    defer test_then = null;
    try t.expect(try run(&c)); // (in a test the exec is recorded, not made)
    try t.expect(test_then != null and test_then.?.handover); // not refused: it loads again there
    try t.expect(std.mem.indexOf(u8, out.written(), "cannot keep this chat's model") == null);
    try t.expect(std.mem.indexOf(u8, test_state_json.?, "\"resume_work\":true") != null); // (the stopped reply goes on)
    try t.expect(!c.restart_pending.load(.acquire));
}

test "restart: the handed-over state reads back whole, and a corrupt one is refused" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const a = t.allocator;
    const fd = anonFd() orelse return error.SkipZigTest;
    defer _ = libc.close(fd);
    var st: State = .{
        .pid = libc.getpid(),
        .conv = "c9",
        .folder = "/a/site",
        .think = "low",
        .show_thinking = true,
        .system_user = "be brief",
        .resume_work = true,
        .seed = 42,
        .max_tokens = 900,
        .params = .{ .temperature = 0.7, .given = 1 },
        .snap = .{ .typed = .{ .shown = "draft", .pastes = &.{"long paste"} }, .screen_b64 = "aGVsbG8=", .screen_width = 100 },
        .jobs_last = 3,
        .jobs_before = 1,
    };
    st.jobs = &.{.{ .id = 2, .name = "build", .command = "make", .tmp = "/tmp/t", .log_name = "job-2.txt", .pid = libc.getpid(), .fd = fd, .told = true }};
    st.remote = .{ .port = 4567, .bound = &.{.{ 127, 0, 0, 1 }}, .listeners = &.{fd}, .secret = "MY", .sessions = &.{.{ .token = "abc", .until = 9 }} };
    var ar: std.heap.ArenaAllocator = .init(a);
    defer ar.deinit();
    try writeState(fd, ar.allocator(), &st);
    const back = try readState(fd, ar.allocator(), true);
    try t.expectEqualStrings("c9", back.conv);
    try t.expectEqualStrings("low", back.think);
    try t.expect(back.show_thinking and back.resume_work);
    try t.expectEqual(@as(?u64, 42), back.seed);
    try t.expectEqual(@as(usize, 900), back.max_tokens);
    try t.expect(back.params.temperature == 0.7 and back.params.given == 1);
    try t.expectEqualStrings("long paste", back.snap.typed.pastes[0]);
    try t.expectEqualStrings("aGVsbG8=", back.snap.screen_b64);
    try t.expectEqual(@as(u32, 3), back.jobs_last);
    try t.expectEqualStrings("build", back.jobs[0].name);
    try t.expect(back.jobs[0].pid == libc.getpid());
    try t.expectEqual(@as(u16, 4567), back.remote.?.port);
    try t.expectEqualStrings("abc", back.remote.?.sessions[0].token);
    try t.expect(checkFd(fd, a)); // (the probe's read)
    // another pid, or nonsense: refused
    st.pid = libc.getpid() + 1;
    try writeState(fd, ar.allocator(), &st);
    try t.expectError(error.BadState, readState(fd, ar.allocator(), true));
    try t.expect(checkFd(fd, a)); // (the probe does not know the pid)
    try writeAllFd(fd, "not json at all");
    _ = libc.lseek(fd, 0, libc.SEEK.SET);
    try t.expect(!checkFd(fd, a));
    if (readState(fd, ar.allocator(), false)) |_| return error.TestUnexpectedResult else |_| {}
}

test "restart: the probe believes only a clean exit" {
    if (builtin.os.tag == .windows or builtin.os.tag == .macos) return error.SkipZigTest;
    const yes: [*:0]const u8 = "/bin/true";
    const no: [*:0]const u8 = "/bin/false";
    const gone: [*:0]const u8 = "/no/such/program";
    try std.testing.expect(probe(yes));
    try std.testing.expect(!probe(no));
    try std.testing.expect(!probe(gone));
}

test "restart: a learn chat restarts in its learning folder, as a learn chat" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "h/.zinc/learning/lang/java");
    try tmp.dir.writeFile(io, .{ .sub_path = "zn", .data = "old program" });
    var ar: std.heap.ArenaAllocator = .init(a);
    defer ar.deinit();
    const aa = ar.allocator();
    const home = try tmp.dir.realPathFileAlloc(io, "h", aa);
    const exe = try tmp.dir.realPathFileAlloc(io, "zn", aa);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var r: @import("who_answers/remote.zig").Remote = .{ .gpa = a, .port = 0 };
    var c = Chat.init(a, io, .{ .remote = &r }, &out.writer, false);
    defer c.deinit();
    c.typed = true;
    c.learn_text = "TEACH: one idea, then the learner does something.";
    c.home = home;
    c.conv_id = try a.dupe(u8, "c9");
    const Project = @import("../../agent_tools/files/project.zig").Project;
    var k: @import("coding/coder.zig").Coder = .{ .project = try Project.onHeap(a, io, try std.fs.path.join(aa, &.{ home, ".zinc/learning/lang/java" })) };
    k.mode = .auto;
    defer k.deinit();
    c.coder = &k;
    defer c.coder = null;
    c.exe_stamp = Stamp.of(io, exe);
    defer c.exe_stamp.?.path = "";
    try tmp.dir.writeFile(io, .{ .sub_path = "zn", .data = "new program, longer" });
    defer {
        if (test_state_json) |j| a.free(j);
        test_state_json = null;
    }
    defer test_then = null;
    try t.expect(try run(&c));
    try t.expect(test_then != null and test_then.?.learn);
    try t.expectEqualStrings(k.project.root, std.mem.sliceTo(&test_then.?.folder, 0));
    try t.expect(std.mem.endsWith(u8, k.project.root, "/learning/lang/java"));
    c.coder = null;
    try tmp.dir.writeFile(io, .{ .sub_path = "zn", .data = "newer program, longer still" });
    try t.expect(try run(&c));
    try t.expect(test_then.?.learn);
    try t.expectEqualStrings(try std.fs.path.join(aa, &.{ home, ".zinc/learning/lang/java" }), std.mem.sliceTo(&test_then.?.folder, 0));
}

test "restart: the stamp tells a rewritten file from the same one" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try tmp.dir.writeFile(io, .{ .sub_path = "zn", .data = "one" });
    const exe = try tmp.dir.realPathFileAlloc(io, "zn", a);
    const first = Stamp.of(io, exe);
    try t.expect(first.ok and first.same(Stamp.of(io, exe)));
    try tmp.dir.writeFile(io, .{ .sub_path = "zn", .data = "one, but longer" });
    try t.expect(!first.same(Stamp.of(io, exe)));
    try t.expect(!Stamp.of(io, exe).same(.{}));
}
