//! A command that does nothing: its processes are looked at (/proc, Linux). One that waits for
//! a key from a terminal is stopped, since nobody can press it; one that only waits is told of,
//! so that it goes to the background (jobs.zig). Never touched: processor or disk work, a socket.
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
const linux = std.os.linux;
const Allocator = std.mem.Allocator;

pub const look_ms = 1_000;

pub const Stall = struct {
    tty_ms: u32 = 10_000,
    idle_ms: u32 = 30_000,
    told: ?*Told = null, // where a long wait is reported; null: nothing can take the command over
    hint: []const u8 = "", // what to do instead of typing
};

/// Written once, then `idle` is set: another thread reads it.
pub const Told = struct {
    idle: std.atomic.Value(bool) = .init(false),
    buf: [400]u8 = undefined,
    len: usize = 0,

    pub fn text(t: *const Told) []const u8 {
        return if (t.idle.load(.acquire)) t.buf[0..t.len] else "";
    }
};

const max_procs = 128;
const busy_ticks = 2; // 20 ms of processor: a loop that only naps stays under it; a busy one starved by a loaded machine stays over it

const Tree = struct {
    pids: [max_procs]linux.pid_t = undefined,
    leaf: [max_procs]bool = undefined,
    n: usize = 0,
    cpu: u64 = 0,
    bytes: u64 = 0,
    hash: u64 = 0,
};

pub const Watch = struct {
    looked: i64 = 0,
    since: i64 = 0, // when something last happened
    cpu: u64 = 0,
    bytes: u64 = 0,
    hash: u64 = 0,

    /// Why the tree under `root` is to be stopped, or null.
    pub fn look(w: *Watch, a: Allocator, io: std.Io, s: Stall, root: linux.pid_t, now: i64) ?[]const u8 {
        w.looked = now;
        const t = tree(io, root);
        if (w.since == 0 or t.hash != w.hash or t.bytes != w.bytes or t.cpu > w.cpu + busy_ticks) {
            w.* = .{ .looked = now, .since = now, .cpu = t.cpu, .bytes = t.bytes, .hash = t.hash };
            return null;
        }
        const still = now - w.since;
        if (still < @min(s.tty_ms, s.idle_ms)) return null;
        const pids = t.pids[0..t.n];
        for (pids) |p| if (online(io, p)) return null; // a server, a download
        var cmd: [80]u8 = undefined;
        if (still >= s.tty_ms) for (pids) |p| if (blocked(io, p) == .terminal) {
            return std.fmt.allocPrint(a, "`{s}` waits for a key from a terminal and nobody can type{s}", .{ name(io, p, &cmd), s.hint }) catch "it waits for a key from a terminal";
        };
        const told = s.told orelse return null;
        if (still < s.idle_ms or told.idle.load(.acquire)) return null;
        var out = std.Io.Writer.fixed(&told.buf);
        var said: usize = 0;
        for (pids, t.leaf[0..t.n]) |p, leaf| {
            if (!leaf or said == 3) continue;
            out.print("{s}`{s}` {s}", .{ if (said > 0) ", " else "", name(io, p, &cmd), switch (blocked(io, p)) {
                .sleeping => "sleeps",
                .pipe => "reads a pipe",
                .child => "waits for a child",
                .terminal => "reads a terminal",
                .other => "waits",
            } }) catch break;
            said += 1;
        }
        told.len = out.end;
        told.idle.store(true, .release);
        return null;
    }
};

fn read(io: std.Io, comptime fmt: []const u8, v: anytype, buf: []u8) []const u8 {
    var path: [96]u8 = undefined;
    const p = std.fmt.bufPrint(&path, fmt, v) catch return "";
    return std.Io.Dir.cwd().readFile(io, p, buf) catch "";
}

fn link(comptime fmt: []const u8, v: anytype, buf: []u8) []const u8 {
    var path: [96]u8 = undefined;
    const p = std.fmt.bufPrintSentinel(&path, fmt, v, 0) catch return "";
    const n = libc.readlink(p, buf.ptr, buf.len);
    return if (n > 0) buf[0..@intCast(n)] else "";
}

/// `root` and all under it, with what they have used so far.
fn tree(io: std.Io, root: linux.pid_t) Tree {
    var t: Tree = .{ .n = 1 };
    t.pids[0] = root;
    var i: usize = 0;
    while (i < t.n) : (i += 1) {
        const pid = t.pids[i];
        const before = t.n;
        var path: [48]u8 = undefined;
        const tasks = std.fmt.bufPrint(&path, "/proc/{d}/task", .{pid}) catch unreachable;
        if (std.Io.Dir.cwd().openDir(io, tasks, .{ .iterate = true })) |dir| {
            defer dir.close(io);
            var it = dir.iterate();
            while (it.next(io) catch null) |e| {
                var buf: [2048]u8 = undefined;
                var kids = std.mem.tokenizeScalar(u8, read(io, "/proc/{d}/task/{s}/children", .{ pid, e.name }, &buf), ' ');
                while (kids.next()) |k| {
                    if (t.n == max_procs) break;
                    t.pids[t.n] = std.fmt.parseInt(linux.pid_t, k, 10) catch continue;
                    t.n += 1;
                }
            }
        } else |_| {}
        t.leaf[i] = t.n == before;
        t.hash = std.hash.Wyhash.hash(t.hash, std.mem.asBytes(&pid));

        var buf: [1024]u8 = undefined;
        const stat = read(io, "/proc/{d}/stat", .{pid}, &buf);
        if (std.mem.lastIndexOfScalar(u8, stat, ')')) |end| {
            var f = std.mem.tokenizeScalar(u8, stat[end + 1 ..], ' ');
            var k: usize = 0;
            while (f.next()) |x| : (k += 1) if (k >= 11 and k <= 14) { // utime stime cutime cstime
                t.cpu += std.fmt.parseInt(u64, x, 10) catch 0;
            };
        }
        var lines = std.mem.tokenizeScalar(u8, read(io, "/proc/{d}/io", .{pid}, &buf), '\n');
        while (lines.next()) |l| if (std.mem.startsWith(u8, l, "rchar:") or std.mem.startsWith(u8, l, "wchar:")) {
            t.bytes +%= std.fmt.parseInt(u64, std.mem.trim(u8, l[6..], " "), 10) catch 0;
        };
    }
    return t;
}

/// Whether it holds an internet socket, listening or connected.
fn online(io: std.Io, pid: linux.pid_t) bool {
    var path: [48]u8 = undefined;
    const fds = std.fmt.bufPrint(&path, "/proc/{d}/fd", .{pid}) catch unreachable;
    const dir = std.Io.Dir.cwd().openDir(io, fds, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var it = dir.iterate();
    var tables: [4][]const u8 = undefined;
    var buf: [4][16 << 10]u8 = undefined;
    var loaded = false;
    while (it.next(io) catch null) |e| {
        var to: [64]u8 = undefined;
        const s = link("/proc/{d}/fd/{s}", .{ pid, e.name }, &to);
        if (!std.mem.startsWith(u8, s, "socket:[")) continue;
        const inode = s[8 .. s.len - 1];
        if (!loaded) for ([_][]const u8{ "tcp", "tcp6", "udp", "udp6" }, &tables, &buf) |n, *table, *b| {
            table.* = read(io, "/proc/{d}/net/{s}", .{ pid, n }, b);
        };
        loaded = true;
        for (tables) |table| {
            var lines = std.mem.tokenizeScalar(u8, table, '\n');
            while (lines.next()) |l| {
                var f = std.mem.tokenizeScalar(u8, l, ' ');
                var k: usize = 0;
                while (f.next()) |x| : (k += 1) if (k == 9) {
                    if (std.mem.eql(u8, x, inode)) return true;
                    break;
                };
            }
        }
    }
    return false;
}

const Blocked = enum { terminal, pipe, sleeping, child, other };

fn terminal(pid: linux.pid_t, fd: u64) bool {
    var to: [64]u8 = undefined;
    const s = link("/proc/{d}/fd/{d}", .{ pid, fd }, &to);
    if (std.mem.eql(u8, s, "/dev/tty")) return true;
    return std.mem.startsWith(u8, s, "/dev/pts/") and !std.mem.endsWith(u8, s, "ptmx"); // not the other end
}

fn is(nr: u64, comptime names: []const []const u8) bool {
    inline for (names) |n| if (@hasField(linux.SYS, n)) {
        if (nr == @backingInt(@field(linux.SYS, n))) return true;
    };
    return false;
}

/// What its first thread is stopped in.
fn blocked(io: std.Io, pid: linux.pid_t) Blocked {
    var buf: [256]u8 = undefined;
    var f = std.mem.tokenizeAny(u8, read(io, "/proc/{d}/syscall", .{pid}, &buf), " \n");
    const nr = std.fmt.parseInt(u64, f.next() orelse return .other, 10) catch return .other; // "running"
    const arg = f.next() orelse return .other;
    const fd = std.fmt.parseInt(u64, if (std.mem.startsWith(u8, arg, "0x")) arg[2..] else arg, 16) catch return .other;
    if (is(nr, &.{ "read", "readv" })) {
        if (terminal(pid, fd)) return .terminal;
        var to: [64]u8 = undefined;
        return if (std.mem.startsWith(u8, link("/proc/{d}/fd/{d}", .{ pid, fd }, &to), "pipe:")) .pipe else .other;
    }
    // (which files these wait for is in its memory: taken to be its input)
    if (is(nr, &.{ "poll", "ppoll", "select", "pselect6", "epoll_wait", "epoll_pwait", "epoll_pwait2" })) return if (terminal(pid, 0)) .terminal else .other;
    if (is(nr, &.{ "wait4", "waitid" })) return .child;
    if (is(nr, &.{ "nanosleep", "clock_nanosleep" })) return .sleeping;
    return .other;
}

fn name(io: std.Io, pid: linux.pid_t, buf: []u8) []const u8 {
    const s = read(io, "/proc/{d}/cmdline", .{pid}, buf);
    const n = std.mem.trimEnd(u8, s, "\x00");
    for (@constCast(n)) |*c| {
        if (c.* < 0x20 or c.* == 0x7f or c.* == '`') c.* = ' ';
    }
    return n;
}
