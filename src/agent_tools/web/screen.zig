//! A program with a screen: it runs on a pty, keys are pressed with pauses between them,
//! and what the screen shows comes back as text. Always ended (Linux; in shell.zig's sandbox).
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
const vt = @import("vt.zig");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;

extern "c" fn posix_openpt(flags: c_int) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;

const default_limit_ms = 5_000;
const max_limit_ms = 30_000;
const max_frames = 6; // the last one included
const max_steps = 200;
const between_keys_ms = 100; // a game reads one key at a time
const settle_ms = 300;
const unkeyed_ms = 1_000;

pub const Step = struct {
    word: []const u8,
    do: union(enum) { wait: u32, type: []const u8, arrow: u8, show },
};

pub const Run = struct { cols: u16 = 80, rows: u16 = 24, colours: bool = false, steps: []const Step = &.{} };

/// `size` is "80x24", with "colors" to have them named; `keys` is words: a pause (500ms, 2s),
/// a key's name, `|` to show the screen there, anything else is typed as it stands.
pub fn parse(a: Allocator, size: []const u8, keys: []const u8) !Run {
    var r: Run = .{ .colours = std.mem.indexOf(u8, size, "colo") != null };
    var sizes = std.mem.tokenizeAny(u8, size, " ,");
    while (sizes.next()) |w| {
        const x = std.mem.indexOfScalar(u8, w, 'x') orelse continue;
        r.cols = std.math.clamp(std.fmt.parseInt(u16, w[0..x], 10) catch continue, 2, vt.max_cols);
        r.rows = std.math.clamp(std.fmt.parseInt(u16, w[x + 1 ..], 10) catch continue, 2, vt.max_rows);
    }
    var steps: std.ArrayList(Step) = .empty;
    var words = std.mem.tokenizeAny(u8, keys, " \n\t");
    while (words.next()) |w| {
        if (steps.items.len == max_steps) return error.TooManyKeys;
        try steps.append(a, .{ .word = w, .do = try step(a, w) });
    }
    r.steps = steps.items;
    return r;
}

fn step(a: Allocator, w: []const u8) !@FieldType(Step, "do") {
    if (std.mem.eql(u8, w, "|")) return .show;
    if (pause(w)) |ms| return .{ .wait = ms };
    const eq = std.ascii.eqlIgnoreCase;
    const named = [_][2][]const u8{ .{ "enter", "\r" }, .{ "esc", "\x1b" }, .{ "tab", "\t" }, .{ "space", " " }, .{ "backspace", "\x7f" }, .{ "delete", "\x1b[3~" }, .{ "pageup", "\x1b[5~" }, .{ "pagedown", "\x1b[6~" } };
    for (named) |k| if (eq(w, k[0])) return .{ .type = k[1] };
    const arrows = [_]struct { []const u8, u8 }{ .{ "up", 'A' }, .{ "down", 'B' }, .{ "right", 'C' }, .{ "left", 'D' }, .{ "end", 'F' }, .{ "home", 'H' } };
    for (arrows) |k| if (eq(w, k[0])) return .{ .arrow = k[1] };
    if (w.len == 6 and std.ascii.startsWithIgnoreCase(w, "ctrl-") and std.ascii.isAlphabetic(w[5]))
        return .{ .type = try a.dupe(u8, &.{w[5] & 0x1f}) };
    return .{ .type = w };
}

/// "500ms", "2s", "1.5s".
fn pause(w: []const u8) ?u32 {
    const scale: f32, const n = if (std.mem.endsWith(u8, w, "ms")) .{ 1, w[0 .. w.len - 2] } else if (std.mem.endsWith(u8, w, "s")) .{ 1000, w[0 .. w.len - 1] } else return null;
    if (n.len == 0 or !std.ascii.isDigit(n[0])) return null;
    const v = std.fmt.parseFloat(f32, n) catch return null;
    if (!(v >= 0 and v <= 1e6)) return null;
    return @trunc(@min(v * scale, max_limit_ms));
}

/// The pauses asked for and a little more: 5 s unless they need longer, never over 30.
fn limit(r: Run) u32 {
    var ms: u64 = 2_000;
    for (r.steps) |s| ms += switch (s.do) {
        .wait => |w| w,
        .show => 0,
        else => between_keys_ms,
    };
    return @intCast(std.math.clamp(ms, default_limit_ms, max_limit_ms));
}

pub const Pty = struct {
    master: i32,
    slave: i32,

    pub fn open(r: Run) !Pty {
        const m = posix_openpt(@bitCast(libc.O{ .ACCMODE = .RDWR, .NOCTTY = true, .NONBLOCK = true, .CLOEXEC = true }));
        if (m < 0) return error.NoPty;
        errdefer _ = libc.close(m);
        if (grantpt(m) != 0 or unlockpt(m) != 0) return error.NoPty;
        const s = libc.open(ptsname(m) orelse return error.NoPty, .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true });
        if (s < 0) return error.NoPty;
        const size: std.posix.winsize = .{ .row = r.rows, .col = r.cols, .xpixel = 0, .ypixel = 0 };
        _ = libc.ioctl(m, std.c.T.IOCSWINSZ, &size);
        return .{ .master = m, .slave = s };
    }
};

pub const End = enum { exited, ended, stopped };

const Shown = struct {
    a: Allocator,
    out: *std.ArrayList(u8),
    screen: *vt.Screen,
    colours: bool,
    frames: usize = 0,
    last: []const u8 = "",

    fn frame(s: *Shown, label: []const u8) !void {
        var f: std.ArrayList(u8) = .empty;
        try s.screen.render(s.a, &f, s.colours);
        if (label.len > 0) {
            try s.out.print(s.a, "-- {s}:{s}\n", .{ label, if (std.mem.eql(u8, f.items, s.last)) " the same" else "" });
            if (!std.mem.eql(u8, f.items, s.last)) try s.out.appendSlice(s.a, f.items);
        } else try s.out.appendSlice(s.a, f.items);
        s.last = f.items;
        s.frames += 1;
    }

    /// "after right right 500ms", from the words since the frame before.
    fn after(s: *Shown, steps: []const Step) ![]const u8 {
        var t: std.ArrayList(u8) = .empty;
        try t.appendSlice(s.a, "after");
        for (steps) |x| {
            if (t.items.len > 60) {
                try t.appendSlice(s.a, " ...");
                break;
            }
            try t.print(s.a, " {s}", .{x.word});
        }
        return t.items;
    }
};

/// Press the keys and read the screen until they are done, the program is, or time is up.
/// `going` is asked every few ms and ends it by saying no. The caller kills what is left.
/// `a` is an arena.
pub fn play(a: Allocator, io: std.Io, r: Run, master: i32, pid: linux.pid_t, going: anytype, out: *std.ArrayList(u8)) !End {
    var screen = try vt.Screen.init(a, r.cols, r.rows);
    var shown: Shown = .{ .a = a, .out = out, .screen = &screen, .colours = r.colours };
    const rc = linux.pidfd_open(pid, 0);
    const pidfd: i32 = if (linux.errno(rc) == .SUCCESS) @intCast(rc) else -1;
    defer if (pidfd >= 0) {
        _ = libc.close(pidfd);
    };
    var fds = [2]libc.pollfd{
        .{ .fd = master, .events = linux.POLL.IN, .revents = 0 },
        .{ .fd = pidfd, .events = linux.POLL.IN, .revents = 0 },
    };
    const t0 = now(io);
    const max = limit(r);
    // a key pressed before the program listens is lost or echoed: first it draws and rests
    var starting = r.steps.len > 0 and r.steps[0].do != .wait;
    var drew: ?i64 = null;
    var next: usize = 0;
    var since: usize = 0; // the first step after the last frame
    var until: i64 = t0;
    var last_wait = false;
    var end: End = .ended;
    var buf: [16384]u8 = undefined;
    while (true) {
        if (!going.on()) return .stopped;
        const t = now(io);
        if (t - t0 >= max) {
            if (next < r.steps.len) try out.print(a, "[Time limit of {d}s: not all keys were pressed.]\n", .{max / 1000});
            break;
        }
        if (starting) {
            if ((drew != null and t - drew.? >= 150) or t - t0 >= 1500) starting = false;
            until = t;
        }
        if (!starting and t >= until) {
            if (next < r.steps.len) {
                switch (r.steps[next].do) {
                    .wait => |ms| until = t + ms,
                    .type => |k| {
                        send(master, k);
                        until = t + between_keys_ms;
                    },
                    .arrow => |c| {
                        send(master, &.{ 0x1b, if (screen.app_keys) 'O' else '[', c });
                        until = t + between_keys_ms;
                    },
                    .show => if (shown.frames < max_frames - 1) {
                        try shown.frame(try shown.after(r.steps[since..next]));
                        since = next + 1;
                    },
                }
                last_wait = r.steps[next].do == .wait;
                next += 1;
            } else if (!last_wait) { // time to draw what the last key did
                until = t + @as(i64, if (r.steps.len == 0) unkeyed_ms else settle_ms);
                last_wait = true;
            } else break;
        }
        if (libc.poll(&fds, fds.len, 10) <= 0) continue;
        if (fds[0].fd >= 0 and fds[0].revents != 0) {
            const n = libc.read(master, &buf, buf.len);
            if (n > 0) {
                screen.feed(buf[0..@intCast(n)]);
                send(master, screen.answer());
                drew = now(io);
            } else fds[0].fd = -1;
        }
        if (fds[1].revents != 0) {
            var left: usize = 64; // what it wrote last (another may still be writing)
            while (fds[0].fd >= 0 and left > 0) : (left -= 1) {
                const n = libc.read(master, &buf, buf.len);
                if (n <= 0) break;
                screen.feed(buf[0..@intCast(n)]);
            }
            end = .exited;
            break;
        }
    }
    try shown.frame(if (shown.frames == 0) "" else try shown.after(r.steps[since..next]));
    // a full-screen program takes its picture with it when it ends
    if (end == .exited and screen.left_alt and !screen.alt) {
        screen.alt = true;
        try shown.frame("its full screen just before it ended");
    }
    return end;
}

fn send(fd: i32, bytes: []const u8) void {
    if (bytes.len > 0) _ = libc.write(fd, bytes.ptr, bytes.len); // (a program that reads nothing loses keys, not us)
}

fn now(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms));
}

test "screen: sizes, pauses and names of keys" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const r = try parse(ar.allocator(), "40x10 colors", "1.5s right | ctrl-c q 200ms");
    try std.testing.expect(r.cols == 40 and r.rows == 10 and r.colours and r.steps.len == 6);
    try std.testing.expectEqual(@as(u32, 1500), r.steps[0].do.wait);
    try std.testing.expectEqual(@as(u8, 'C'), r.steps[1].do.arrow);
    try std.testing.expect(r.steps[2].do == .show);
    try std.testing.expectEqualStrings("\x03", r.steps[3].do.type);
    try std.testing.expectEqualStrings("q", r.steps[4].do.type);
    try std.testing.expectEqual(@as(u32, default_limit_ms), limit(r));
    const d = try parse(ar.allocator(), "true", "99s");
    try std.testing.expect(d.cols == 80 and d.rows == 24 and limit(d) == max_limit_ms);
}
