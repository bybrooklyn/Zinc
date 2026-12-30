//! A command in the project's folder for `zn chat`, in run_code's bubblewrap sandbox: the
//! folder is writable at its own path, git works but for what could start a program outside
//! (gitbox.zig), the web is there but nothing nearer (sandbox_net.zig), and of HOME only the
//! programs on PATH are visible. Builds keep their caches in a HOME of their own. That is Linux;
//! shell_mac.zig keeps the same rules with macOS's own sandbox, shell_win.zig with Windows'.
const std = @import("std");
const libc = @import("../sys/pc.zig").c;
const sandbox = @import("sandbox.zig");
const seccomp = @import("seccomp.zig");
const gitbox = @import("gitbox.zig");
const agent_dirs = @import("agent_dirs.zig");
const apart = @import("../sys/apart.zig");
const net_zig = @import("sandbox_net.zig");
const held_zig = @import("held.zig");
const binds_zig = @import("binds.zig");
const linux = std.os.linux;
const builtin = @import("builtin");
const win = builtin.os.tag == .windows;
const mac = builtin.os.tag == .macos;
const Allocator = std.mem.Allocator;

const squeeze = @import("squeeze.zig").squeeze;
const errors = @import("errors.zig");
const untail = @import("untail.zig");
const screen_zig = @import("screen.zig");
const stall_zig = @import("stall.zig");

const head_max = 8 << 10; // of a long output the model sees this much of the start,
const tail_max = 24 << 10; // and this much of the end, where the errors are
const whole_max = 4 << 20; // and this much of all of it is saved for `read_file`
pub var spills: std.atomic.Value(u32) = .init(0);
pub const guest_home = "/zn-home";
/// How a note ends that says why a command could not work as it ran. In auto mode zinc does so itself.
pub const as_user = "Run it again with outside.";
pub const own_tmp = if (mac) "$TMPDIR" else if (win) "$env:TEMP" else "/tmp"; // what a command calls its own folder for scratch files

/// Null when commands run in a sandbox here, else why not. Without one there are no commands.
pub fn check(gpa: Allocator, io: std.Io) ?[]const u8 {
    return if (comptime mac) @import("shell_mac.zig").check(gpa, io) else if (comptime win) @import("shell_win.zig").check(gpa, io) else sandbox.check(gpa, io);
}

/// Something that a command outside the sandbox finds on its PATH and in its environment, and that is
/// looked after while it runs.
pub const Aid = struct {
    ctx: *anyopaque,
    turn: *const fn (ctx: *anyopaque, session: std.c.pid_t) void,
    path: []const u8, // stands first on PATH
    name: []const u8,
    value: []const u8,
    lead: []const u8 = "", // stands before the command in its bash

    pub fn line(o: *const Options, a: Allocator) ![]const u8 {
        const l = if (o.leave) stays_line else run_line;
        return if (o.aid) |x| std.mem.concat(a, u8, &.{ x.lead, l }) else l;
    }

    pub fn put(x: *const Aid, a: Allocator, env: *std.process.Environ.Map) !void {
        try env.put("PATH", try std.mem.concat(a, u8, &.{ x.path, ":", env.get("PATH") orelse "/usr/bin:/bin" }));
        try env.put(x.name, x.value);
    }
};

pub const Options = struct {
    root: []const u8, // absolute, its links followed
    command: []const u8,
    cache: []const u8, // HOME inside, kept between runs
    ground: bool = false, // `root` is no project: it is only where the command stands, and nothing in it shows but what `named` has
    path: ?[]const u8 = null, // PATH for one outside, when it is not the user's as it is (chat/own_path.zig)
    outside: bool = false, // no sandbox: as the user, with network and logins (coder.zig asks each time)
    look: bool = false, // the project is read-only too (plan mode)
    leave: bool = false, // `outside` alone: what a command left running stays (--whole-machine)
    tmp: ?[]const u8 = null, // /tmp inside, kept between runs; null: a new one for each
    ro: []const []const u8 = &.{}, // folders it may read besides (loaded skills)
    fixed: []const []const u8 = &.{}, // of the project, and yet only to read: what runs outside the sandbox later (hooks)
    named: []const []const u8 = &.{}, // the user's files and folders elsewhere that the command names: to read
    net: enum { none, ask, open } = .none, // ask: `may` is asked when the command first connects to a host
    may: ?*const fn (ctx: *anyopaque, host: []const u8) bool = null,
    may_ctx: *anyopaque = &.{},
    out: enum { usual, errors, all } = .usual, // errors: of a long one that failed what failed (errors.zig); all: every line
    terse: bool = false, // of one that went well, what nobody reads is only counted (terse.zig)
    cut: ?untail.Cut = null, // `command` is its: the model shows itself only the last lines, or the first
    over: ?[2][]const u8 = null, // the first file stands where the second is (chat/check.zig)
    timeout_s: u32 = 120,
    stop: ?*const fn (*anyopaque) bool = null, // asked every 50 ms: true ends the command
    stop_ctx: *anyopaque = &.{},
    log: ?*Log = null,
    peek: ?*Peek = null, // who watches it run
    peek_n: u32 = 0, // `Peek.begin` gave it
    aid: ?Aid = null, // `outside` alone: its `sudo` (chat/sudo.zig)
    held: ?held_zig.Held = null, // `root`, held open: this folder is worked in, whatever its path leads to by now
    hide: []const []const u8 = &.{}, // programs that cannot be started inside, by where they really are
    mem_mb: u32 = 0, // what all of it may take together; 0: half of what is free
    cores: u32 = 0, // 0: all
    own_crates: bool = false, // without a network cargo has the crates that commands in here fetched, not the user's
    /// Run on a pty, keys pressed, the screen given back as the text (screen.zig; Linux, not `outside`).
    screen: ?screen_zig.Run = null,
    /// End what waits for a key nobody can press, and tell of what only waits (stall.zig; in the sandbox).
    stall: ?stall_zig.Stall = null,
};

/// A new file in the sandbox's /tmp, written from out here: a command may have put a link in its
/// place that leads to a file of the user's, and that is not followed.
pub fn into(io: std.Io, tmp: []const u8, name: []const u8) !std.Io.File {
    const d = try std.Io.Dir.cwd().openDir(io, tmp, .{});
    defer d.close(io);
    return @import("beneath.zig").create(io, d, name);
}

/// A file with the output as it comes, from the moment somebody wants one: what came before goes first.
pub const Log = struct {
    want: std.atomic.Value(bool) = .init(false),
    dir: []const u8 = "", // the sandbox's /tmp as it is out here; set before `want`
    name: []const u8 = "",
    file: ?std.Io.File = null,

    pub fn follow(l: *Log, io: std.Io, so_far: []const u8, new: []const u8) void {
        if (!l.want.load(.acquire)) return;
        const first = l.file == null;
        if (first) l.file = into(io, l.dir, l.name) catch return;
        l.file.?.writeStreamingAll(io, if (first) so_far else new) catch {};
    }

    pub fn close(l: *Log, io: std.Io) void {
        if (l.file) |f| f.close(io);
        l.file = null;
    }
};

/// The last of what a running command prints, for the row under it on the screen.
pub const Peek = struct {
    busy: std.atomic.Mutex = .unlocked,
    b: [4096]u8 = undefined,
    n: usize = 0,
    turn: u32 = 0, // the command it is about: one left in the background shows no more

    fn lock(p: *Peek) void {
        while (!p.busy.tryLock()) std.atomic.spinLoopHint();
    }

    pub fn begin(p: *Peek) u32 {
        p.lock();
        defer p.busy.unlock();
        p.n = 0;
        p.turn +%= 1;
        return p.turn;
    }

    pub fn add(p: *Peek, turn: u32, s_: []const u8) void {
        p.lock();
        defer p.busy.unlock();
        if (turn != p.turn) return;
        const s = s_[s_.len -| p.b.len / 2..];
        if (p.n + s.len > p.b.len) {
            const keep = p.b.len / 2;
            std.mem.copyForwards(u8, p.b[0..keep], p.b[p.n - keep .. p.n]);
            p.n = keep;
        }
        @memcpy(p.b[p.n..][0..s.len], s);
        p.n += s.len;
    }

    /// The last bytes of it.
    pub fn last(p: *Peek, out: []u8) []const u8 {
        p.lock();
        defer p.busy.unlock();
        const n = @min(out.len, p.n);
        @memcpy(out[0..n], p.b[p.n - n .. p.n]);
        return out[0..n];
    }
};

test "shell: what a running command prints can be watched, and one in the background no more" {
    var p: Peek = .{};
    var b: [8]u8 = undefined;
    const one = p.begin();
    p.add(one, "one\n");
    try std.testing.expectEqualStrings("one\n", p.last(&b));
    for (0..3000) |_| p.add(one, "0123456789");
    try std.testing.expectEqualStrings("23456789", p.last(&b));
    p.add(one, &@as([9000]u8, @splat('x')));
    try std.testing.expectEqualStrings("xxxxxxxx", p.last(&b));
    const two = p.begin();
    p.add(one, "late");
    p.add(two, "two");
    try std.testing.expectEqualStrings("two", p.last(&b));
}

pub const End = enum { exited, timeout, stopped };
pub const Out = struct { text: []const u8, code: i32, end: End, ms: u64, connected: bool = false };

/// What bash is asked to run; `$1` is the command.
const ran = "set -o pipefail; exec 2>&1; eval \"$1\"; c=$?; [ $c = 141 ] && c=0; ";

/// A pipe fails when any part does (`test | tail` would hide a failed test); a writer cut
/// off by `head` (141, SIGPIPE) is no failure. A job left in the background is named, or the
/// model waits for it in the next command.
pub const run_line = ran ++
    "[ -n \"$(jobs -pr)\" ] && printf '\\n%s\\n' '" ++ left_behind ++ "'; exit $c";
pub const left_behind = "[A background process was still running and has been ended with this command: start and use it in one command.]";
/// The same where it stays (`Options.leave`).
pub const stays_line = ran ++ "[ -n \"$(jobs -pr)\" ] && printf '\\n%s\\n' '[A background process is still running, and it stays running.]'; exit $c";

pub fn run(a: Allocator, io: std.Io, o: Options) !Out {
    if (o.command.len > 100 << 10) return error.TooLarge; // one argument holds 128 KiB
    if (!o.outside and !o.ground) @import("on_path.zig").guard(o.root);
    if (comptime builtin.is_test) if (o.outside and !ofTest(o.command, o.root)) return error.NotFromATest;
    // nor the real sudo, not even in the sandbox, where it can do nothing (a test's own stands in its place: `aid`)
    if (comptime builtin.is_test and builtin.os.tag == .linux) if (o.aid == null and std.mem.indexOf(u8, o.command, "sudo") != null) return error.NotFromATest;
    if (comptime win) return @import("shell_win.zig").run(a, io, o);
    if (comptime mac) return @import("shell_mac.zig").run(a, io, o);
    if (o.outside) return runOutside(a, io, o);
    const bwrap = sandbox.which(a, io, "bwrap") orelse return error.BwrapMissing;
    const filter = try seccomp.memfd(a);
    defer if (filter >= 0) {
        _ = libc.close(filter);
    };
    try std.Io.Dir.cwd().createDirPath(io, o.cache);
    if (o.tmp) |t| try std.Io.Dir.cwd().createDirPath(io, t);
    var keep: std.ArrayList([]const u8) = .empty; // settings that make programs run outside, and the scripts these name
    try keep.appendSlice(a, try agent_dirs.shut(a, io, o.root));
    try keep.appendSlice(a, o.fixed);
    var box: gitbox.Box = if (o.ground) .{ .io = io, .root = o.root, .off = true } else try gitbox.plan(a, io, o.root, keep.items);
    if (o.held) |h| if (!h.still(io, o.root)) return error.FolderMoved; // (what git has there was looked up by its path)
    box.held = o.held;
    // (the project as it is open here: a path can lead elsewhere by the time bwrap looks)
    const by_fd = held_zig.binds(a, io, bwrap);
    const own: ?held_zig.Held = if (by_fd and o.held == null) held_zig.Held.of(io, o.root) catch return error.FolderMoved else null;
    defer if (own) |h| h.close(io);
    var open: binds_zig.Binds = .{ .root = o.root, .top = if (o.held orelse own) |h| h.dir.handle else -1, .git = if (box.config) |p| std.fs.path.dirname(p).? else "" };
    defer open.close(io);
    const on = try onPath(a, io);
    var turn: binds_zig.Turn = if (by_fd) .{} else try .take(a, o.root, !o.look and !o.ground, try std.mem.concat(a, []const u8, &.{ o.named, o.ro, on.dirs }));
    defer turn.done();
    const join: ?net_zig.Join = if (o.net == .none) null else .init();
    var argv: std.ArrayList([]const u8) = .empty;
    const leaves = apart.on();
    if (leaves) try argv.append(a, apart.setsid() orelse return error.SetsidMissing);
    const scope = sandbox.scoped(a, io);
    if (scope) try argv.appendSlice(a, try sandbox.scopeArgv(a, io, .{ .scope_mem_bytes = if (o.mem_mb > 0) @as(u64, o.mem_mb) << 20 else @max(4 << 30, available(io) / 2), .scope_tasks = 1024, .scope_cpu_pct = @intCast(100 * if (o.cores > 0) o.cores else std.Thread.getCpuCount() catch 4) }));
    try argv.appendSlice(a, args(a, io, bwrap, filter, o, &box, if (by_fd) &open else null, on, join) catch |e| {
        if (join) |j| j.drop();
        return e;
    });
    var env = std.process.Environ.Map.init(a); // /proc/1/environ is readable inside
    try env.put("PATH", "/usr/bin:/bin");
    if (scope) for ([_][:0]const u8{ "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS" }) |k| if (libc.getenv(k)) |v| try env.put(k, std.mem.span(v));
    var pass: std.ArrayList(std.Io.File) = .empty;
    for ([_]i32{ filter, if (join) |j| j.info[1] else -1, if (join) |j| j.block[0] else -1, if (by_fd) open.top else -1 }) |fd| if (fd >= 0) try pass.append(a, .{ .handle = fd, .flags = .{ .nonblocking = false } });
    try pass.appendSlice(a, open.files.items);
    const t0 = ms(io);
    keepOwn();
    const pty: ?screen_zig.Pty = if (o.screen) |x| try .open(x) else null;
    defer if (pty) |x| {
        _ = libc.close(x.master);
    };
    const tty: ?std.process.SpawnOptions.StdIo = if (pty) |x| .{ .file = .{ .handle = x.slave, .flags = .{ .nonblocking = false } } } else null;
    // (a group of its own: a terminal that goes away ends the group in front of it, the step goes on)
    const spawned = std.process.spawn(io, .{ .argv = argv.items, .environ_map = &env, .stdin = tty orelse .ignore, .stdout = tty orelse .pipe, .stderr = tty orelse .ignore, .inherit_files = pass.items, .pgid = if (leaves) null else 0 });
    if (pty) |x| _ = libc.close(x.slave);
    var child = spawned catch |e| {
        if (join) |j| j.drop();
        return e;
    };
    const net = if (join) |j| j.start(o.net == .open) else null;
    var out: Kept = .{};
    var said: ?[]const u8 = null; // why it was ended here
    var seen: std.ArrayList(u8) = .empty; // the screen's frames, when it has one
    var running = false; // still so when the keys were done: ended, and no failure
    const played: anyerror!End = if (o.screen) |x|
        if (screen_zig.play(a, io, x, pty.?.master, child.id.?, Going{ .o = &o, .net = net, .box = &box, .said = &said }, &seen)) |how| switch (how) {
            .exited => .exited,
            .stopped => .stopped,
            .ended => ended: {
                running = true;
                break :ended .exited;
            },
        } else |e| e
    else
        pump(a, io, &child, &out, t0, o, .{ .net = net, .box = &box, .said = &said });
    const end = played catch |e| {
        killAll(io, &child);
        if (net) |n| _ = n.stop(a) catch {};
        return e;
    };
    var code: i32 = if (running) 0 else 128 + 9;
    if (end != .exited or running) killAll(io, &child) else switch (try child.wait(io)) {
        .exited => |c| code = c,
        .signal => |s| code = 128 + @as(i32, @intCast(@backingInt(s))),
        else => {},
    }
    turn.done(); // (git may be asked once more, below)
    const connected = if (net) |n| n.used.load(.acquire) else false;
    const lost: ?[]const u8 = if (net) |n| try n.stop(a) else if (join != null) "It had no network" else null;
    if (o.held) |h| if (!h.still(io, o.root)) return error.FolderMoved; // what follows deletes and reads by the path
    if (box.broken()) |w| said = w;
    const left = try box.after(a);
    if (left.links.len > 0) { // the command's own text has to come first
        var fix: std.ArrayList(u8) = .empty;
        try fix.appendSlice(a, "git update-index --force-remove --");
        for (left.links) |l| try fix.print(a, " '{s}'", .{try std.mem.replaceOwned(u8, a, l, "'", "'\\''")});
        _ = try run(a, io, .{ .root = o.root, .command = fix.items, .cache = o.cache, .held = o.held });
    }
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, if (o.screen != null) seen.items else try out.said(a, io, o, code != 0));
    if (running) try note(a, &text, "Still running after that; it has been ended.", .{});
    if (said) |w| try note(a, &text, "Stopped: {s}.", .{w});
    if (left.gone) |w| try note(a, &text, "{s}.", .{w});
    for (left.links) |l| try note(a, &text, "{s} is a repository of its own, so it was taken out of git's index again.", .{l});
    if (lost) |w| if (code != 0 or net != null) try note(a, &text, "{s}.", .{w});
    return .{ .text = text.items, .code = if (said != null) 126 else code, .end = end, .ms = @intCast(ms(io) - t0), .connected = connected };
}

/// What `pump` looks at between reads, for a program on a screen.
const Going = struct {
    o: *const Options,
    net: ?*net_zig.Net,
    box: *const gitbox.Box,
    said: *?[]const u8,

    pub fn on(g: Going) bool {
        if (g.o.stop) |f| if (f(g.o.stop_ctx)) return false;
        if (g.net) |n| if (n.waiting()) |host| n.allow(if (g.o.may) |f| f(g.o.may_ctx, host) else false);
        if (g.box.broken()) |why| {
            g.said.* = why;
            return false;
        }
        return true;
    }
};

/// The sandbox and all in it. bwrap's inner process ends with the outer one, but only once it has asked
/// for that: stopped in its first moments it would run the command to its end, seen by nobody. So it is
/// looked for, while the outer one stands still and makes no more.
fn killAll(io: std.Io, child: *std.process.Child) void {
    const pid = child.id.?;
    _ = libc.kill(pid, .STOP);
    var info: linux.siginfo_t = undefined;
    while (linux.errno(linux.waitid(.PID, pid, &info, linux.W.EXITED | linux.W.STOPPED | linux.W.NOWAIT, null)) == .INTR) {}
    // the box's first process: it is gone only when all in the box are
    const box = firstChild(io, pid);
    defer if (box >= 0) {
        _ = libc.close(box);
    };
    @import("warm.zig").Pool.killChildrenOf(pid);
    _ = libc.kill(-pid, .KILL);
    child.kill(io);
    // no result before that (a program's thread can have started what the walk above does not list)
    var gone = [1]libc.pollfd{.{ .fd = box, .events = linux.POLL.IN, .revents = 0 }};
    while (box >= 0 and libc.poll(&gone, 1, 5000) < 0 and libc.errno(-1) == .INTR) {}
}

/// A pidfd of pid's first child, or -1.
fn firstChild(io: std.Io, pid: libc.pid_t) i32 {
    var path: [64]u8 = undefined;
    var buf: [256]u8 = undefined;
    const p = std.fmt.bufPrint(&path, "/proc/{d}/task/{d}/children", .{ pid, pid }) catch return -1;
    var it = std.mem.tokenizeScalar(u8, std.Io.Dir.cwd().readFile(io, p, &buf) catch return -1, ' ');
    const rc = linux.pidfd_open(std.fmt.parseInt(i32, it.next() orelse return -1, 10) catch return -1, 0);
    return if (linux.errno(rc) == .SUCCESS) @intCast(rc) else -1;
}

pub fn note(a: Allocator, text: *std.ArrayList(u8), comptime fmt: []const u8, v: anytype) !void {
    if (text.items.len > 0 and text.items[text.items.len - 1] != '\n') try text.append(a, '\n');
    try text.print(a, "[" ++ fmt ++ "]\n", v);
}

/// In a session of its own: nothing it starts can ask on the chat's terminal, and all of
/// it ends together.
fn runOutside(a: Allocator, io: std.Io, o: Options) !Out {
    const setsid = apart.setsid() orelse sandbox.which(a, io, "setsid") orelse return error.SetsidMissing; // (the system's own: it still runs in our session)
    var env = try outsideEnv(a, o);
    if (o.aid) |*x| try x.put(a, &env);
    const t0 = ms(io);
    keepOwn();
    var child = try std.process.spawn(io, .{
        .argv = &.{ setsid, "/usr/bin/bash", "-c", try Aid.line(&o, a), "bash", o.command },
        .environ_map = &env,
        .cwd = .{ .path = o.root },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    const pid = child.id.?;
    var out: Kept = .{};
    const end = pump(a, io, &child, &out, t0, o, .{ .group = if (o.leave) 0 else pid }) catch |e| {
        _ = libc.kill(-pid, .KILL);
        child.kill(io);
        return e;
    };
    var code: i32 = 128 + 9;
    if (end != .exited) {
        _ = libc.kill(-pid, .KILL); // its session: this child's own pid
        child.kill(io);
    } else switch (try child.wait(io)) {
        .exited => |c| code = c,
        .signal => |s| code = 128 + @as(i32, @intCast(@backingInt(s))),
        else => {},
    }
    return .{ .text = try out.said(a, io, o, code != 0), .code = code, .end = end, .ms = @intCast(ms(io) - t0) };
}

/// In a test build: whether a command may run outside the sandbox. bash takes ~ for the real home
/// of whoever runs the tests, whatever home the test made up; so a mistake in the very rules that
/// are tested would reach their files. Such a command is not started: not one that names a home,
/// nor a path outside the test's own folder. Ask the rules for their verdict instead (rules.zig).
fn ofTest(cmd: []const u8, root: []const u8) bool {
    for ([_][]const u8{ "$HOME", "${HOME", "%USERPROFILE%", "$env:USERPROFILE" }) |x| if (std.ascii.findIgnoreCase(cmd, x) != null) return false;
    const dir = "/.zig-cache/tmp/"; // of testing.tmpDir, whose folders have one name each
    const own = if (std.mem.indexOf(u8, root, dir)) |i| root[0 .. std.mem.indexOfScalarPos(u8, root, i + dir.len, '/') orelse root.len] else root;
    for (cmd, 0..) |ch, i| {
        if ((ch != '~' and ch != '/') or (i > 0 and std.mem.indexOfScalar(u8, " \t\n;&|()<>='\":,`{", cmd[i - 1]) == null)) continue;
        if (ch == '~') return false;
        const p = cmd[i..];
        const n = std.mem.indexOfAny(u8, p, " \t\n;&|()<>'\"`") orelse p.len;
        if (std.mem.indexOf(u8, p[0..n], "/..") != null) return false;
        if (std.mem.eql(u8, p[0..n], "/proc/self/fd")) continue; // its own open files, by number
        if (own.len > 1 and std.mem.startsWith(u8, p, own) and (p.len == own.len or p[own.len] == '/' or n == own.len)) continue;
        for ([_][]const u8{ "/dev/", "/usr/bin/", "/bin/" }) |x| {
            if (std.mem.startsWith(u8, p, x)) break;
        } else return false;
    }
    return true;
}

test "shell: a test starts no command outside the sandbox that names a home or a path not its own" {
    const root = "/w/.zig-cache/tmp/abc/h/p";
    const T = struct { []const u8, bool };
    for ([_]T{
        .{ "ls -la && echo 1/2 a/b > out.txt", true },
        .{ "cat /w/.zig-cache/tmp/abc/h/x 2>/dev/null", true },
        .{ "/usr/bin/env true; cat a~ HEAD~1", true },
        .{ "ls ~", false },
        .{ "rm -r ~/notes", false },
        .{ "cat \"$HOME/x\"", false },
        .{ "cd ${HOME}; ls", false },
        .{ "X=~/a; ls $X", false },
        .{ "cat /etc/passwd", false },
        .{ "ls /proc/self/fd | wc -l", true },
        .{ "cat /proc/self/environ", false },
        .{ "ls /proc/self/fd/3", false },
        .{ "ls /", false },
        .{ "ls /w/.zig-cache/tmp/abcd", false },
        .{ "ls /w/.zig-cache/tmp/abc/../../../..", false },
        .{ "tar cf /tmp/x.tar .", false },
    }) |t| {
        errdefer std.debug.print("{s}\n", .{t[0]});
        try std.testing.expectEqual(t[1], ofTest(t[0], root));
    }
    // and it is refused where commands start
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    try std.testing.expectError(error.NotFromATest, run(ar.allocator(), std.testing.io, .{ .root = root, .cache = "", .command = "ls ~", .outside = true }));
}

/// The user's own environment, without colours, pagers and questions.
pub fn outsideEnv(a: Allocator, o: Options) !std.process.Environ.Map {
    var env = std.process.Environ.Map.init(a);
    var it = std.c.environ;
    while (it[0]) |kv| : (it += 1) {
        const s = std.mem.span(kv);
        const eq = std.mem.indexOfScalar(u8, s, '=') orelse continue;
        try env.put(s[0..eq], s[eq + 1 ..]);
    }
    if (comptime builtin.is_test) try env.put("HOME", "/nonexistent/home-of-a-test"); // see ofTest
    const set = [_][2][]const u8{ .{ "TERM", "dumb" }, .{ "NO_COLOR", "1" }, .{ "PAGER", "cat" }, .{ "GIT_PAGER", "cat" }, .{ "GH_PAGER", "cat" }, .{ "GIT_TERMINAL_PROMPT", "0" }, .{ "GH_PROMPT_DISABLED", "1" }, .{ "GIT_EDITOR", "true" } };
    for (set) |s| try env.put(s[0], s[1]);
    if (o.path) |p| try env.put("PATH", p);
    // where `cd x` and `cd ..` lead is looked up from `root` (chat/rules.zig), as bash does without these
    try env.put("PWD", o.root);
    for ([_][]const u8{ "OLDPWD", "CDPATH" }) |k| _ = env.swapRemove(k);
    return env;
}

/// None of our open files go to a command: a socket of ours leads out of the sandbox, and the
/// terminal takes keys and shows anything.
pub fn keepOwn() void {
    if (comptime mac) return; // (there each of ours is marked where it is opened)
    _ = linux.close_range(3, std.math.maxInt(i32), .{ .UNSHARE = false, .CLOEXEC = true });
}

/// RAM free now: a big build may have half of it (and goes first when it runs out).
pub fn available(io: std.Io) u64 {
    var buf: [256]u8 = undefined;
    const s = std.Io.Dir.cwd().readFile(io, "/proc/meminfo", &buf) catch return 0;
    const at = (std.mem.indexOf(u8, s, "MemAvailable:") orelse return 0) + 13;
    return 1024 * (std.fmt.parseInt(u64, std.mem.trim(u8, std.mem.sliceTo(s[at..], 'k'), " "), 10) catch 0);
}

pub fn ms(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms));
}

fn args(a: Allocator, io: std.Io, bwrap: []const u8, filter: i32, o: Options, box: *const gitbox.Box, open: ?*binds_zig.Binds, on: OnPath, join: ?net_zig.Join) ![]const []const u8 {
    var v: std.ArrayList([]const u8) = .empty;
    try v.appendSlice(a, try sandbox.baseArgv(a, bwrap, filter, .{ .tmp_bytes = 512 << 20 }));
    if (join) |j| try v.appendSlice(a, &.{ "--info-fd", try std.fmt.allocPrint(a, "{d}", .{j.info[1]}), "--block-fd", try std.fmt.allocPrint(a, "{d}", .{j.block[0]}) });
    if (o.tmp) |t| try v.appendSlice(a, &.{ "--bind", t, "/tmp" }); // over the empty one
    // programs outside /usr, and what TLS needs
    for ([_][]const u8{ "/etc/passwd", "/etc/group", "/etc/ssl", "/etc/ca-certificates", "/etc/pki", "/etc/gitconfig", "/etc/fonts", "/opt" }) |p| try v.appendSlice(a, &.{ "--ro-bind-try", p, p });
    const hosts = try std.mem.concat(a, u8, &.{ o.cache, "-hosts" }); // the computer's own names stay out
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = hosts, .data = "127.0.0.1 localhost\n::1 localhost\n" }) catch {};
    try v.appendSlice(a, &.{ "--ro-bind-try", hosts, "/etc/hosts" });
    const home = homeDir();
    try v.appendSlice(a, &.{ "--bind", o.cache, guest_home });
    if (home.len > 0) {
        const rust = try std.mem.concat(a, u8, &.{ home, "/.rustup" });
        try v.appendSlice(a, &.{ "--ro-bind-try", rust, rust });
        var seen: std.ArrayList(Shown) = .empty;
        for (on.dirs) |p| try seen.append(a, .{ .p = p });
        // what a venv, or a link on PATH, leads to
        for ([_][]const u8{ "/.local/share/uv", "/.local/share/mise", "/.local/share/fnm", "/.nvm", "/.pyenv", "/.volta" }) |s| try seen.append(a, .{ .p = try std.mem.concat(a, u8, &.{ home, s }), .fixed = true });
        // the outer ones first: bound after an inner one they would show again what is hidden in it
        std.mem.sort(Shown, seen.items, {}, Shown.first);
        for (seen.items, 0..) |s, i| {
            if (i > 0 and std.mem.eql(u8, s.p, seen.items[i - 1].p)) continue;
            // the project's own are there with it, and what is hidden in it could not be renamed
            if (!o.ground and (std.mem.eql(u8, s.p, o.root) or under(s.p, o.root))) continue;
            var words: std.ArrayList([]const u8) = .empty;
            try show(a, io, &words, s.p, home);
            // (a folder of the user's own tools may be a link of theirs, and no command writes there)
            if (open != null and !s.fixed) try open.?.add(a, io, &v, words.items) else {
                if (open) |b| try b.put(a, io, s.p, -1);
                try v.appendSlice(a, words.items);
            }
        }
        const crates = "/.cargo/registry"; // with a network cargo fills its own
        if (join == null and !o.own_crates) try v.appendSlice(a, &.{ "--ro-bind-try", try std.mem.concat(a, u8, &.{ home, crates }), guest_home ++ crates });
    }
    // before the folder's own bind: one that holds it must not make it read-only
    var named: std.ArrayList([]const u8) = .empty;
    for (o.ro) |p| try named.appendSlice(a, &.{ "--ro-bind-try", p, p });
    for (o.named) |p| try showNamed(a, io, &named, p, home, if (o.ground) "" else o.root);
    // (they can lie in a project where another command still runs)
    if (open) |b| try b.add(a, io, &v, named.items) else try v.appendSlice(a, named.items);
    if (o.ground) {
        try v.appendSlice(a, &.{ "--dir", o.root });
    } else if (open) |b| {
        try b.put(a, io, o.root, b.top);
        try v.appendSlice(a, &.{ if (o.look) "--ro-bind-fd" else "--bind-fd", try std.fmt.allocPrint(a, "{d}", .{b.top}), o.root });
    } else try v.appendSlice(a, &.{ if (o.look) "--ro-bind" else "--bind", o.root, o.root });
    if (o.over) |x| {
        if (open) |b| try b.put(a, io, x[1], -1);
        try v.appendSlice(a, &.{ "--ro-bind", x[0], x[1] });
    }
    // after the folder's own bind, so that these win
    if (!o.look) if (open) |b| try b.add(a, io, &v, box.args.items) else try v.appendSlice(a, box.args.items);
    for (o.hide) |p| {
        if (open) |b| try b.put(a, io, p, -1);
        try v.appendSlice(a, &.{ "--ro-bind", "/dev/null", p });
    }
    try v.appendSlice(a, &.{ "--remount-ro", "/dev", "--remount-ro", "/", "--chdir", o.root, "--clearenv" });
    const set = [_][2][]const u8{ .{ "PATH", on.text }, .{ "HOME", guest_home }, .{ "LANG", "C.UTF-8" }, .{ "TERM", "dumb" }, .{ "NO_COLOR", "1" }, .{ "PAGER", "cat" }, .{ "GIT_PAGER", "cat" }, .{ "GIT_EDITOR", "true" }, .{ "GIT_OPTIONAL_LOCKS", "0" }, .{ "GIT_TERMINAL_PROMPT", "0" } };
    for (set) |s| try v.appendSlice(a, &.{ "--setenv", s[0], s[1] });
    if (o.look) try v.appendSlice(a, &.{ "--setenv", "GIT_OPTIONAL_LOCKS", "0" });
    if (home.len > 0) try v.appendSlice(a, &.{ "--setenv", "RUSTUP_HOME", try std.mem.concat(a, u8, &.{ home, "/.rustup" }) });
    for (box.env.items) |s| try v.appendSlice(a, &.{ "--setenv", s[0], s[1] });
    if (join != null) {
        for ([_][]const u8{ "http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY" }) |k| try v.appendSlice(a, &.{ "--setenv", k, net_zig.url });
        for ([_][]const u8{ "no_proxy", "NO_PROXY" }) |k| try v.appendSlice(a, &.{ "--setenv", k, "localhost,127.0.0.1,::1" });
        try v.appendSlice(a, &.{ "--setenv", "NODE_USE_ENV_PROXY", "1" });
    }
    if (o.screen != null) {
        // a real terminal there, its own: /dev/tty and ctrl-c work as they do for a person
        try v.appendSlice(a, &.{ "--setenv", "TERM", "xterm-256color", "--unsetenv", "NO_COLOR", "--", "/usr/bin/setsid", "-c", "-w" });
    } else try v.append(a, "--");
    // one pipe for both streams keeps their lines in order
    try v.appendSlice(a, &.{ "/usr/bin/bash", "-c" });
    try v.appendSlice(a, if (open) |b| try b.checked(a, run_line, o.command) else &.{ run_line, "bash", o.command });
    return v.items;
}

/// A folder of programs, read-only. Installers like to keep a login beside their bin
/// (~/.fly/config.yml): of a hidden folder's own files only the programs show, and of another
/// folder none of the hidden ones.
pub fn show(a: Allocator, io: std.Io, v: *std.ArrayList([]const u8), p: []const u8, home: []const u8) !void {
    var d = std.Io.Dir.cwd().openDir(io, p, .{ .iterate = true }) catch return;
    defer d.close(io);
    try v.appendSlice(a, &.{ "--ro-bind-try", p, p });
    const hidden = std.mem.indexOf(u8, p[home.len..], "/.") != null;
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        const at = try std.fs.path.join(a, &.{ p, e.name });
        if (!hidden) { // of ~/x, for its bin: not its .env, .git or .npmrc
            if (e.name[0] == '.') try v.appendSlice(a, if (e.kind == .directory) &.{ "--tmpfs", at } else if (e.kind == .file) &.{ "--ro-bind", "/dev/null", at } else &.{});
            continue;
        }
        if (e.kind == .file) {
            const st = d.statFile(io, e.name, .{}) catch continue;
            if (st.permissions.toMode() & 0o111 == 0) try v.appendSlice(a, &.{ "--ro-bind", "/dev/null", at });
        } else if (e.kind == .directory) for ([_][]const u8{ "cred", "auth", "token", "secret", "session", "config" }) |s| if (std.ascii.findIgnoreCase(e.name, s) != null) {
            try v.appendSlice(a, &.{ "--tmpfs", at });
            break;
        };
    }
}

/// A file or folder the command names, where it is and as ~ and $HOME lead to it inside. The
/// logins in it stay out by their names; a folder too big to look through does not show.
pub fn showNamed(a: Allocator, io: std.Io, v: *std.ArrayList([]const u8), p: []const u8, home: []const u8, root: []const u8) !void {
    for ([_][]const u8{ "/usr", "/opt", "/tmp", "/dev", "/proc", "/etc" }) |d| if (std.mem.eql(u8, p, d) or under(p, d)) return; // there as far as it may be
    if (p.len < 2 or std.mem.eql(u8, p, root) or under(root, p) or under(p, root)) return;
    std.Io.Dir.cwd().access(io, p, .{}) catch return;
    var left: usize = 40_000;
    var shut: std.ArrayList([]const u8) = .empty;
    if (!try loginsIn(a, io, p, &shut, &left, 0)) return;
    const again = if (under(p, home)) try std.mem.concat(a, u8, &.{ guest_home, p[home.len..] }) else null;
    for ([_]?[]const u8{ p, again }) |to_| if (to_) |to| {
        try v.appendSlice(a, &.{ "--ro-bind-try", p, to });
        for (shut.items) |x| try v.appendSlice(a, &.{ "--ro-bind", "/dev/null", try std.mem.concat(a, u8, &.{ to, x[p.len..] }) });
    };
}

fn loginsIn(a: Allocator, io: std.Io, p: []const u8, out: *std.ArrayList([]const u8), left: *usize, depth: usize) !bool {
    var d = std.Io.Dir.cwd().openDir(io, p, .{ .iterate = true, .follow_symlinks = false }) catch return true; // a file, or shut to us too
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch return false) |e| {
        if (left.* == 0 or depth > 24 or out.items.len > 256) return false;
        left.* -= 1;
        const at = try std.fs.path.join(a, &.{ p, e.name });
        if (e.kind == .directory) {
            if (@import("../cli/chat/places.zig").isSecret(at)) return false; // a whole folder of them: not from here
            if (!try loginsIn(a, io, at, out, left, depth + 1)) return false;
        } else if (e.kind == .file and @import("../cli/chat/places.zig").isSecret(at)) try out.append(a, at);
    }
    return true;
}

test "shell: a folder the command names can be read, but for the logins in it, and not changed" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    if (sandbox.check(std.testing.allocator, io) != null) return error.SkipZigTest;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const base = try t.dir.realPathFileAlloc(io, ".", a);
    for ([_][]const u8{ "p", "other/in", "cache" }) |d| try t.dir.createDirPath(io, d);
    for ([_][2][]const u8{ .{ "other/a.txt", "AAA" }, .{ "other/in/.env", "SECRET" } }) |f| try t.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    const other = try std.fs.path.join(a, &.{ base, "other" });
    const cmd = try std.fmt.allocPrint(a, "cat {s}/a.txt {s}/in/.env; touch {s}/new && echo CHANGED", .{ other, other, other });
    for ([_][]const []const u8{ &.{other}, &.{} }, 0..) |n, i| {
        const r = try run(a, io, .{ .root = try std.fs.path.join(a, &.{ base, "p" }), .cache = try std.fs.path.join(a, &.{ base, "cache" }), .command = cmd, .named = n });
        try std.testing.expectEqual(i == 0, std.mem.indexOf(u8, r.text, "AAA") != null);
        for ([_][]const u8{ "SECRET", "CHANGED" }) |x| try std.testing.expect(std.mem.indexOf(u8, r.text, x) == null);
    }
}

test "shell: a folder of programs comes without the secrets beside them" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const home = try t.dir.realPathFileAlloc(io, ".", a);
    for ([_][]const u8{ "x/bin", "x/.git", ".fly/bin", ".fly/sessions" }) |d| try t.dir.createDirPath(io, d);
    for ([_][]const u8{ "x/.env", "x/lib.js", ".fly/config.yml" }) |f| try t.dir.writeFile(io, .{ .sub_path = f, .data = "k" });
    var v: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "x", ".fly" }) |p| try show(a, io, &v, try std.fs.path.join(a, &.{ home, p }), home);
    const all = try std.mem.join(a, " ", v.items);
    for ([_]struct { []const u8, []const u8, bool }{ .{ "/dev/null", "x/.env", true }, .{ "--tmpfs", "x/.git", true }, .{ "/dev/null", ".fly/config.yml", true }, .{ "--tmpfs", ".fly/sessions", true }, .{ "/dev/null", "x/lib.js", false }, .{ "--tmpfs", "x/bin", false } }) |x|
        try std.testing.expectEqual(x[2], std.mem.indexOf(u8, all, try std.fmt.allocPrint(a, "{s} {s}/{s}", .{ x[0], home, x[1] })) != null);
}

/// Why no command ran, for the model and the user.
pub fn inWords(e: anyerror) []const u8 {
    return switch (e) {
        error.FolderMoved => "a folder of the project was moved or replaced meanwhile. Look at what is there before you go on",
        error.BwrapTooOld => "another command still runs here, and this bubblewrap is too old to start a second one safely beside it. End the other one first, or install bubblewrap 0.10 or later",
        else => @errorName(e),
    };
}

const Shown = struct {
    p: []const u8,
    fixed: bool = false, // not from PATH

    fn first(_: void, x: Shown, y: Shown) bool {
        if (x.p.len != y.p.len) return x.p.len < y.p.len;
        return if (std.mem.eql(u8, x.p, y.p)) !x.fixed and y.fixed else std.mem.lessThan(u8, x.p, y.p);
    }
};

fn homeDir() []const u8 {
    return std.mem.trimEnd(u8, std.mem.span(libc.getenv("HOME") orelse ""), "/");
}

/// PATH as it is inside, and what of it lies in HOME.
const OnPath = struct { text: []const u8, dirs: []const []const u8 };

fn onPath(a: Allocator, io: std.Io) !OnPath {
    var text: std.ArrayList(u8) = .empty;
    var dirs: std.ArrayList([]const u8) = .empty;
    const home = homeDir();
    var it = std.mem.tokenizeScalar(u8, std.mem.span(libc.getenv("PATH") orelse "/usr/bin"), ':');
    while (it.next()) |x| {
        if (!std.fs.path.isAbsolute(x)) continue;
        const d = try placeOf(a, io, x) orelse continue;
        if (text.items.len > 0) try text.append(a, ':');
        try text.appendSlice(a, d);
        if (under(d, home)) if (programs(d, home)) |p| try dirs.append(a, p);
    }
    return .{ .text = text.items, .dirs = dirs.items };
}

var places: std.StringHashMapUnmanaged([]const u8) = .empty;
var placing: std.atomic.Mutex = .unlocked;

/// Where a folder on PATH really is (fnm's lies behind a link in /run): as it was found the first
/// time. It can lie in a project, and a command there could make a link of it that leads the next
/// sandbox to a folder of the user's.
pub fn placeOf(a: Allocator, io: std.Io, x: []const u8) !?[]const u8 {
    while (!placing.tryLock()) std.Thread.yield() catch {};
    defer placing.unlock();
    if (places.get(x)) |d| return d;
    const d = std.Io.Dir.cwd().realPathFileAlloc(io, x, a) catch return null;
    const all = std.heap.smp_allocator; // for as long as we run
    try places.put(all, try all.dupe(u8, x), try all.dupe(u8, d));
    return d;
}

pub fn under(p: []const u8, dir: []const u8) bool {
    return dir.len > 0 and std.mem.startsWith(u8, p, dir) and p.len > dir.len and p[dir.len] == '/';
}

/// What a PATH folder in HOME needs to work: for `x/bin` all of x (its lib is beside it), but
/// never HOME itself, and of ~/.cargo and ~/.local (which hold secrets and data) only the bin.
pub fn programs(d_in: []const u8, home: []const u8) ?[]const u8 {
    const d = std.mem.trimEnd(u8, d_in, "/");
    if (!under(d, home)) return null;
    if (!std.mem.eql(u8, std.fs.path.basename(d), "bin")) return d;
    const up = std.fs.path.dirname(d) orelse return d;
    if (!under(up, home)) return d;
    for ([_][]const u8{ "/.cargo", "/.local" }) |s| if (std.mem.eql(u8, up[home.len..], s)) return d;
    return up;
}

/// An output's start and end; what lies between is counted, and saved whole (`save`).
pub const Kept = struct {
    head: std.ArrayList(u8) = .empty,
    tail: std.ArrayList(u8) = .empty,
    all: std.ArrayList(u8) = .empty, // all of it, up to `whole_max`
    cut: usize = 0,

    pub fn add(k: *Kept, a: Allocator, s: []const u8) !void {
        try k.all.appendSlice(a, s[0..@min(s.len, whole_max -| k.all.items.len)]);
        const n = @min(s.len, head_max - k.head.items.len);
        try k.head.appendSlice(a, s[0..n]);
        try k.tail.appendSlice(a, s[n..]);
        if (k.tail.items.len > 4 * tail_max) k.drop();
    }

    fn drop(k: *Kept) void {
        if (k.tail.items.len <= tail_max) return;
        const n = k.tail.items.len - tail_max;
        k.cut += n;
        k.tail.replaceRangeAssumeCapacity(0, n, &.{});
    }

    /// What the model gets of it.
    pub fn said(k: *Kept, a: Allocator, io: std.Io, o: Options, failed: bool) ![]const u8 {
        const c = o.cut orelse return k.asked(a, io, o, failed);
        const tmp = o.tmp orelse return k.asked(a, io, o, failed);
        const w = if (failed) try untail.whole(a, io, tmp, c, k.all.items, if (o.out == .errors) whole_max else head_max + tail_max -| k.all.items.len) else null;
        if (w != null and w.? == .large) return std.fmt.allocPrint(a, "[It failed. This is only its {s}. All {d} KB: read_file /tmp/{s}]\n{s}", .{ if (c.first) "start" else "end", w.?.large >> 10, c.name, try k.asked(a, io, o, failed) });
        // one in the background is still read from that file
        defer if (o.log == null or !o.log.?.want.load(.acquire)) untail.drop(io, tmp, c);
        if (w == null) return k.asked(a, io, o, failed);
        var all: Kept = .{};
        try all.add(a, w.?.all);
        const s = try all.asked(a, io, o, failed);
        if (o.out == .errors) return s; // it says itself what it leaves out
        return std.fmt.allocPrint(a, "[It failed, so all of it is here and not only the {s} {d} lines.]\n{s}", .{ if (c.first) "first" else "last", c.lines, s });
    }

    fn asked(k: *Kept, a: Allocator, io: std.Io, o: Options, failed: bool) ![]const u8 {
        k.drop();
        const whole = k.head.items.len + k.cut + k.tail.items.len <= whole_max;
        if (o.terse and !failed and whole and o.tmp != null) {
            const all = try tidy(a, k.all.items);
            const at = try std.fmt.allocPrint(a, "/tmp/out-{d}.txt", .{spills.fetchAdd(1, .monotonic) + 1});
            if (try @import("terse.zig").shorten(a, o.command, all, at)) |s| if (s.len <= head_max + tail_max) if (into(io, o.tmp.?, at["/tmp/".len..])) |f| {
                defer f.close(io);
                if (f.writeStreamingAll(io, all)) |_| return s else |_| {}
            } else |_| {};
        }
        if (o.out == .usual or (o.out == .errors and o.tmp == null)) return k.text(a, o.root, try k.save(a, io, o.tmp));
        const all = try tidy(a, if (whole) k.all.items else try std.mem.concat(a, u8, &.{ k.all.items, "\n[... not kept ...]\n", k.tail.items }));
        if (o.out == .all) return all;
        const bad = failed or errors.saysFailed(all);
        if (bad or k.cut > 0) {
            const at = try std.fmt.allocPrint(a, "/tmp/out-{d}.txt", .{spills.fetchAdd(1, .monotonic) + 1});
            if (try errors.shorten(a, all, .{ .root = o.root, .saved = at, .failed = bad, .io = io })) |s|
                if (into(io, o.tmp.?, at["/tmp/".len..])) |f| {
                    defer f.close(io);
                    if (f.writeStreamingAll(io, all)) |_| return s else |_| {}
                } else |_| {};
        }
        // of one that went well its start and end, and the errors that lie between
        const mid = if (k.cut > 0) try errors.between(a, all, head_max, all.len -| tail_max, o.root, io) else null;
        const text_ = try k.text(a, o.root, try k.save(a, io, o.tmp));
        const e = mid orelse return text_;
        const at = std.mem.indexOfPos(u8, text_, std.mem.indexOf(u8, text_, " KB left out") orelse 0, " ...]\n") orelse return text_;
        return std.fmt.allocPrint(a, "{s}. Errors in that part:\n{s}\n{s}", .{ text_[0..at], e, text_[at + 1 ..] });
    }

    /// Where the whole output is, as the model reaches it (/tmp is the chat's own), when
    /// `text` leaves something out; "" when nothing is left out or there is no /tmp to keep it in.
    fn save(k: *Kept, a: Allocator, io: std.Io, tmp: ?[]const u8) ![]const u8 {
        k.drop();
        const dir = tmp orelse return "";
        if (k.cut == 0) return "";
        const name = try std.fmt.allocPrint(a, "out-{d}.txt", .{spills.fetchAdd(1, .monotonic) + 1});
        const f = into(io, dir, name) catch return "";
        defer f.close(io);
        f.writeStreamingAll(io, try tidy(a, k.all.items)) catch return "";
        return std.fmt.allocPrint(a, "/tmp/{s}", .{name});
    }

    fn text(k: *Kept, a: Allocator, root: []const u8, saved: []const u8) ![]const u8 {
        k.drop();
        if (k.cut == 0) return squeeze(a, try tidy(a, try std.mem.concat(a, u8, &.{ k.head.items, k.tail.items })), root);
        // whole lines on both sides of the gap
        const h = k.head.items[0 .. (std.mem.lastIndexOfScalar(u8, k.head.items, '\n') orelse k.head.items.len - 1) + 1];
        const t = k.tail.items[if (std.mem.indexOfScalar(u8, k.tail.items, '\n')) |i| i + 1 else 0..];
        const gone = k.cut + (k.head.items.len - h.len) + (k.tail.items.len - t.len);
        const where = if (saved.len > 0) try std.fmt.allocPrint(a, "; all of it is in {s}: read_file {s}:100-400", .{ saved, saved }) else "";
        return std.fmt.allocPrint(a, "{s}[... {d} KB left out{s} ...]\n{s}", .{ try squeeze(a, try tidy(a, h), root), gone / 1024 + 1, where, try squeeze(a, try tidy(a, t), root) });
    }
};

/// Without colours, and of a line redrawn with carriage returns only what stood there last.
fn tidy(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(a, s.len);
    var line: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) switch (s[i]) {
        '\n' => {
            out.appendAssumeCapacity('\n');
            line = out.items.len;
        },
        '\r' => if (i + 1 < s.len and s[i + 1] != '\n') out.shrinkRetainingCapacity(line),
        0x1b => if (i + 1 < s.len and s[i + 1] == '[') {
            i += 2;
            while (i < s.len and (s[i] < 0x40 or s[i] > 0x7e)) i += 1;
        },
        else => |c| if (c >= 0x20 or c == '\t') out.appendAssumeCapacity(c),
    };
    return out.items;
}

/// What else to look at while a command runs.
const Watch = struct { net: ?*net_zig.Net = null, box: ?*const gitbox.Box = null, said: ?*?[]const u8 = null, group: libc.pid_t = 0 };

/// Reads the pipe until it closes and the command is over, or until time is up or `stop` says so.
fn pump(a: Allocator, io: std.Io, child: *std.process.Child, out: *Kept, t0: i64, o: Options, w: Watch) !End {
    if (win) return .exited; // never started there
    const rc = linux.pidfd_open(@intCast(child.id.?), 0);
    const pidfd: i32 = if (linux.errno(rc) == .SUCCESS) @intCast(rc) else -1;
    defer if (pidfd >= 0) {
        _ = libc.close(pidfd);
    };
    var fds = [2]libc.pollfd{
        .{ .fd = child.stdout.?.handle, .events = linux.POLL.IN, .revents = 0 },
        .{ .fd = pidfd, .events = linux.POLL.IN, .revents = 0 },
    };
    var deadline = t0 + @as(i64, o.timeout_s) * 1000;
    var over = false;
    var buf: [65536]u8 = undefined;
    var watch: stall_zig.Watch = .{};
    defer if (o.log) |l| {
        l.follow(io, out.all.items, ""); // wanted in its last moment
        l.close(io);
    };
    while (fds[0].fd >= 0 or fds[1].fd >= 0) {
        if (o.log) |l| l.follow(io, out.all.items, "");
        if (o.stop) |f| if (f(o.stop_ctx)) return .stopped;
        if (ms(io) >= deadline) return if (over) .exited else .timeout;
        if (w.group != 0) if (o.aid) |x| {
            const from = ms(io);
            x.turn(x.ctx, w.group);
            deadline += ms(io) - from;
        };
        if (w.net) |n| if (n.waiting()) |host| {
            const from = ms(io);
            n.allow(if (o.may) |f| f(o.may_ctx, host) else false);
            deadline += ms(io) - from; // the user's time to answer is not the command's
        };
        if (w.box) |b| if (b.broken()) |why| {
            w.said.?.* = why;
            return .stopped;
        };
        if (o.stall) |s| if (w.said != null and !over and ms(io) - watch.looked >= stall_zig.look_ms) {
            if (watch.look(a, io, s, child.id.?, ms(io))) |why| {
                w.said.?.* = why;
                return .stopped;
            }
        };
        if (libc.poll(&fds, fds.len, 50) < 0) continue;
        if (fds[0].fd >= 0 and fds[0].revents != 0) {
            const n = libc.read(fds[0].fd, &buf, buf.len);
            if (n <= 0) fds[0].fd = -1 else {
                try out.add(a, buf[0..@intCast(n)]);
                if (o.log) |l| l.follow(io, out.all.items, buf[0..@intCast(n)]);
                if (o.peek) |p| p.add(o.peek_n, buf[0..@intCast(n)]);
            }
        }
        if (fds[1].revents != 0) {
            fds[1].fd = -1;
            // what it left running outside goes with it; what got away keeps the pipe, not us
            if (w.group != 0) _ = libc.kill(-w.group, .KILL);
            over = true;
            deadline = @min(deadline, ms(io) + 2000);
        }
    }
    return .exited;
}

test {
    _ = apart;
    _ = @import("shell_test.zig");
    _ = @import("on_path.zig");
    _ = @import("lsp.zig");
    _ = @import("terse.zig");
    _ = @import("seatbelt.zig");
    _ = @import("mac_xcrun.zig");
    _ = @import("mac_roots.zig");
    _ = @import("psec.zig");
    _ = @import("win_run.zig");
    _ = @import("sandbox_try.zig");
    _ = @import("swap_test.zig");
    _ = binds_zig;
    _ = @import("shell_mac_test.zig");
    _ = @import("jobs.zig");
    _ = @import("squeeze.zig");
    _ = screen_zig;
    _ = stall_zig;
    _ = @import("vt.zig");
    _ = gitbox;
    _ = net_zig;
}

test "shell: colours and redrawn lines go, a long output keeps its start and end" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try std.testing.expectEqualStrings("ok 100%\nred\nx", try tidy(a, "ok 1%\rok 100%\n\x1b[1;31mred\x1b[0m\r\nx\x07"));
    var k: Kept = .{};
    for (0..20000) |i| try k.add(a, try std.fmt.allocPrint(a, "line {d}\n", .{i}));
    const t = try k.text(a, "/w", "/tmp/out-1.txt");
    try std.testing.expect(t.len < head_max + tail_max + 200);
    try std.testing.expect(std.mem.startsWith(u8, t, "line 0\nline 1\n") and std.mem.endsWith(u8, t, "\nline 19999\n"));
    try std.testing.expect(std.mem.indexOf(u8, t, " KB left out; all of it is in /tmp/out-1.txt: read_file /tmp/out-1.txt:100-400 ...]\nline ") != null);
    // the whole is saved where `read_file` reaches it, without colours
    var d = std.testing.tmpDir(.{});
    defer d.cleanup();
    const dir = try d.dir.realPathFileAlloc(std.testing.io, ".", a);
    const at = try k.save(a, std.testing.io, dir);
    try std.testing.expect(std.mem.startsWith(u8, at, "/tmp/out-"));
    const saved = try d.dir.readFileAlloc(std.testing.io, at[5..], a, .limited(1 << 20));
    try std.testing.expect(std.mem.startsWith(u8, saved, "line 0\n") and std.mem.endsWith(u8, saved, "\nline 19999\n"));
    try std.testing.expectEqualStrings("", try k.save(a, std.testing.io, null)); // no /tmp: no file
}

test "shell: of HOME only what a program on PATH needs" {
    const T = struct { []const u8, ?[]const u8 };
    for ([_]T{
        .{ "/home/u/.bun/bin", "/home/u/.bun" },         .{ "/home/u/.nvm/v/node/20/bin/", "/home/u/.nvm/v/node/20" },
        .{ "/home/u/.cargo/bin", "/home/u/.cargo/bin" }, .{ "/home/u/.local/bin", "/home/u/.local/bin" },
        .{ "/home/u/bin", "/home/u/bin" },               .{ "/home/u/scripts", "/home/u/scripts" },
        .{ "/home/u", null },                            .{ "/home/u2/x/bin", null },
    }) |t| {
        const p = programs(t[0], "/home/u");
        if (t[1]) |w| try std.testing.expectEqualStrings(w, p.?) else try std.testing.expect(p == null);
    }
}
