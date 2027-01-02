//! The terminal: raw mode, size, and reading keys without blocking generation.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const posix = std.posix;
const shutdown = @import("../../../operating_systems/shutdown.zig");
const win = @import("builtin").os.tag == .windows;
const con = @import("../../../operating_systems/windows/win_con.zig");

extern "c" fn ioctl(fd: c_int, req: c_ulong, ...) c_int;

pub fn isTty(fd: libc.fd_t) bool {
    return libc.isatty(fd) == 1;
}

/// Colors and cursor movement: a terminal that is not TERM=dumb, and NO_COLOR unset.
pub fn fancy(fd: libc.fd_t) bool {
    if (!isTty(fd)) return false;
    if (libc.getenv("NO_COLOR") != null) return false;
    if (win) return con.enableVt(fd); // no TERM on Windows
    return editable(fd);
}

/// Cursor movement (the line editor): a terminal that is not TERM=dumb.
pub fn editable(fd: libc.fd_t) bool {
    if (!isTty(fd)) return false;
    if (win) return true; // no TERM on Windows
    const term = std.mem.span(libc.getenv("TERM") orelse return false);
    return term.len > 0 and !std.mem.eql(u8, term, "dumb");
}

pub const Size = struct { cols: usize = 80, rows: usize = 24, xpixel: usize = 0, ypixel: usize = 0 };

pub fn size(fd: libc.fd_t) Size {
    if (win) return .{ .cols = con.width(fd), .rows = con.height(fd) };
    var ws: posix.winsize = undefined;
    if (ioctl(fd, posix.T.IOCGWINSZ, &ws) != 0 or ws.col == 0) return .{};
    return .{ .cols = ws.col, .rows = ws.row, .xpixel = ws.xpixel, .ypixel = ws.ypixel };
}

pub fn width(fd: libc.fd_t) usize {
    return size(fd).cols;
}

var winch: std.atomic.Value(bool) = .init(false);

fn onWinch(_: if (win) libc.SIGNAL else std.c.SIG) callconv(.c) void {
    winch.store(true, .release);
    ring();
}

var rung: std.atomic.Value(bool) = .init(false); // Windows' bell

/// A byte in it ends readSome's wait: the window changed, or there is something to draw.
var bell: [2]libc.fd_t = .{ -1, -1 };

pub fn ring() void {
    if (win) rung.store(true, .release);
    if (!win and bell[1] >= 0) _ = libc.write(bell[1], "x", 1);
}

pub fn openBell() void {
    if (win or bell[0] >= 0) return;
    var p: [2]libc.fd_t = undefined;
    if (libc.pipe(&p) != 0) return;
    for (p) |f| {
        _ = libc.fcntl(f, libc.F.SETFD, @as(c_int, libc.FD_CLOEXEC));
        _ = libc.fcntl(f, libc.F.SETFL, libc.fcntl(f, libc.F.GETFL) | @as(c_int, @bitCast(libc.O{ .NONBLOCK = true })));
    }
    bell = p;
}

/// SIGWINCH sets a flag. Other calls restart; poll never does, so readSome returns.
pub fn watchResize() void {
    if (win) return; // the console says it among the keys (win_con.zig)
    openBell();
    const act: libc.Sigaction = .{ .handler = .{ .handler = onWinch }, .mask = posix.sigemptyset(), .flags = libc.SA.RESTART };
    _ = libc.sigaction(@fromBackingInt(@intCast(28)), &act, null);
    const cont: libc.Sigaction = .{ .handler = .{ .handler = onCont }, .mask = posix.sigemptyset(), .flags = libc.SA.RESTART };
    _ = libc.sigaction(.CONT, &cont, null);
}

var cont_: std.atomic.Value(bool) = .init(false);

fn onCont(_: if (win) libc.SIGNAL else std.c.SIG) callconv(.c) void {
    cont_.store(true, .release);
    ring();
}

/// The program was stopped and goes on (`fg`): a shell had the terminal, and set it up for itself.
pub fn continued() bool {
    return cont_.swap(false, .acq_rel);
}

/// The terminal changed size since the last call.
pub fn resized() bool {
    return (if (win) con.sized else winch).swap(false, .acq_rel);
}

/// Raw input (no echo, no line buffering, Ctrl+C as a byte); output still maps \n to \r\n.
pub const Raw = struct {
    fd: libc.fd_t,
    saved: shutdown.TermState,
    out: *std.Io.Writer,
    raw: shutdown.TermState = undefined,

    // bracketed paste, focus; a word when the colours go from dark to light (2031); modifyOtherKeys 1
    // so Shift+Enter is told from Enter (keys.zig)
    const on = "\x1b[?2004h\x1b[?1004h\x1b[?2031h\x1b[>4;1m";
    const off = "\x1b[?2004l\x1b[?1004l\x1b[?2031l\x1b[>4;0m";

    pub fn enter(fd: libc.fd_t, out: *std.Io.Writer) !Raw {
        if (win) {
            const saved = con.rawIn() orelse return error.NotATerminal;
            shutdown.trackTerm(fd, saved);
            try out.writeAll("\x1b[?2004h");
            try out.flush();
            return .{ .fd = fd, .saved = saved, .out = out };
        }
        const saved = try shutdown.tcget(fd);
        var t = saved;
        t.iflag.ICRNL = false;
        t.iflag.IXON = false;
        t.iflag.BRKINT = false;
        t.iflag.ISTRIP = false;
        t.lflag.ICANON = false;
        t.lflag.ECHO = false;
        t.lflag.ISIG = false;
        t.lflag.IEXTEN = false;
        t.cc[@backingInt(posix.V.MIN)] = 1;
        t.cc[@backingInt(posix.V.TIME)] = 0;
        try shutdown.tcset(fd, t);
        errdefer shutdown.tcset(fd, saved) catch {};
        shutdown.trackTerm(fd, saved); // put back on any exit, a forced one or a panic too
        try out.writeAll(on);
        try out.flush();
        return .{ .fd = fd, .saved = saved, .out = out, .raw = t };
    }

    /// A restart (exec) kept the terminal raw and its saved settings with it: ours
    /// again, word for word, without asking the terminal afresh.
    pub fn adopt(fd: libc.fd_t, out: *std.Io.Writer, saved: shutdown.TermState, raw_: shutdown.TermState) !Raw {
        if (win) return error.NotATerminal;
        try shutdown.tcset(fd, raw_);
        shutdown.trackTerm(fd, saved);
        try out.writeAll(on);
        try out.flush();
        return .{ .fd = fd, .saved = saved, .out = out, .raw = raw_ };
    }

    /// The terminal as it was, for another program (`to`), or as it is for the chat again.
    pub fn lend(r: *Raw, to: bool) void {
        if (win) {
            r.out.writeAll(if (to) "\x1b[?2004l" else "\x1b[?2004h") catch {};
            r.out.flush() catch {};
            if (to) _ = con.setMode(0, r.saved) else _ = con.rawIn();
            return;
        }
        // ours again before a word is written: a Ctrl+S typed over there has stopped the terminal, and
        // only our settings let it go on
        if (!to) shutdown.tcset(r.fd, r.raw) catch {};
        // (while its keys are signals they are for that program: also before it stands and after it is gone)
        shutdown.deaf(to);
        // (a program that was ended in the middle leaves the arrow keys in its own mode)
        r.out.writeAll(if (to) off else "\x1b[?1l\x1b>" ++ on) catch {};
        r.out.flush() catch {};
        if (to) shutdown.tcset(r.fd, r.saved) catch {};
    }

    pub fn leave(r: *Raw) void {
        r.out.writeAll(off) catch {};
        r.out.flush() catch {};
        shutdown.restoreTerm();
    }
};

/// Whether more input is waiting on `fd` right now (a paste still arriving).
pub fn moreInput(fd: libc.fd_t) bool {
    if (win) return con.waitKey(0);
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    return libc.poll(&fds, fds.len, 0) > 0 and fds[0].revents & posix.POLL.IN != 0;
}

extern "c" fn ttyname(fd: c_int) ?[*:0]const u8;

/// The terminal once more, for writes that never stand still: a dead line takes nothing, and
/// the chat goes on without it.
pub fn reopen(fd: libc.fd_t) ?libc.fd_t {
    if (win) return null;
    const f = libc.open(ttyname(fd) orelse return null, .{ .ACCMODE = .WRONLY, .NONBLOCK = true, .NOCTTY = true, .CLOEXEC = true });
    return if (f < 0) null else f;
}

extern "c" fn tcflush(fd: c_int, queue: c_int) c_int;

/// What was written and never fetched goes: a dead line would hold the program at its last word.
pub fn discard(fd: libc.fd_t) void {
    if (win) return;
    _ = tcflush(fd, if (@import("builtin").os.tag == .linux) 1 else 2); // TCOFLUSH
}

/// Whether the terminal takes more without a wait: what was written is on its way.
pub fn takes(fd: libc.fd_t, ms: i32) bool {
    if (win) return true;
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
    return libc.poll(&fds, fds.len, ms) != 0; // (gone: the write says so)
}

/// Whether input, or its end, comes on `fd` within `ms`. (Windows: always yes, nothing is asked.)
pub fn arrives(fd: libc.fd_t, ms: i32) bool {
    if (win) return true;
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    const n = libc.poll(&fds, fds.len, ms);
    return n > 0 or (n < 0 and libc.errno(n) != .INTR); // (a signal is no input)
}

/// Wait up to `ms` (-1: forever) for input; read what is there. 0 bytes: timeout or EOF
/// (`eof` tells which; SIGTERM / SIGINT count as EOF).
pub fn readSome(fd: libc.fd_t, buf: []u8, ms: i32, eof: *bool) usize {
    if (win) return readSomeWin(fd, buf, ms, eof);
    var fds = [_]posix.pollfd{ .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }, .{ .fd = shutdown.fd(), .events = posix.POLL.IN, .revents = 0 }, .{ .fd = bell[0], .events = posix.POLL.IN, .revents = 0 } };
    const n: usize = if (shutdown.requested()) 0 else @intCast(@max(0, libc.poll(&fds, fds.len, ms)));
    if (shutdown.requested()) {
        eof.* = true;
        return 0;
    }
    if (n > 0 and fds[2].revents != 0) {
        var b: [64]u8 = undefined;
        while (libc.read(bell[0], &b, b.len) == b.len) {}
    }
    if (n == 0 or fds[0].revents == 0) return 0;
    const got = posix.read(fd, buf) catch 0;
    if (got == 0) eof.* = true;
    return got;
}

// the console has no poll: wait for a key in slices so a stop or a bell is seen
fn readSomeWin(fd: libc.fd_t, buf: []u8, ms: i32, eof: *bool) usize {
    var left = ms;
    while (!shutdown.requested()) {
        const slice: i32 = if (left < 0) 100 else @min(left, 100);
        if (con.waitKey(slice)) {
            if (con.mode(0) != null) return con.readKeys(buf);
            const got = libc.read(fd, buf.ptr, buf.len);
            if (got <= 0) eof.* = true;
            return if (got > 0) @intCast(got) else 0;
        }
        if (con.sized.load(.acquire) or rung.swap(false, .acq_rel)) return 0;
        if (left >= 0) {
            left -= slice;
            if (left <= 0) return 0;
        }
    }
    eof.* = true;
    return 0;
}

pub fn nowMs() i64 {
    var ts: libc.timespec = undefined;
    _ = libc.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(ts.nsec, std.time.ns_per_ms);
}

test "raw mode is undone by leave and by the exit path (signal, panic)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // Windows: no pty
    const Pty = @import("../../../operating_systems/shutdown_test.zig").Pty;
    const p = Pty.open() orelse return error.SkipZigTest;
    defer p.close();
    var sink: std.Io.Writer.Discarding = .init(&.{});
    for (0..2) |i| {
        var r = try Raw.enter(p.s, &sink.writer);
        try std.testing.expect(!(try shutdown.tcget(p.s)).lflag.ECHO);
        try std.testing.expect(!(try shutdown.tcget(p.s)).iflag.IXON); // (Ctrl+S arrives as a key, it does not stop the terminal)
        r.lend(true);
        try std.testing.expect((try shutdown.tcget(p.s)).lflag.ECHO);
        r.lend(false);
        try std.testing.expect(!(try shutdown.tcget(p.s)).lflag.ECHO);
        if (i == 0) r.leave() else shutdown.restoreTerm();
        const t = try shutdown.tcget(p.s);
        try std.testing.expect(t.lflag.ECHO and t.lflag.ICANON and t.lflag.ISIG);
    }
}

test "raw mode adopted over a restart: raw again, and leave puts the handed-over settings back" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // Windows: no pty
    const Pty = @import("../../../operating_systems/shutdown_test.zig").Pty;
    const p = Pty.open() orelse return error.SkipZigTest;
    defer p.close();
    var sink: std.Io.Writer.Discarding = .init(&.{});
    var first = try Raw.enter(p.s, &sink.writer);
    const saved, const raw_ = .{ first.saved, first.raw };
    first.leave(); // (the exec: no leave runs - the settings cross instead)
    var r = try Raw.adopt(p.s, &sink.writer, saved, raw_);
    try std.testing.expect(!(try shutdown.tcget(p.s)).lflag.ECHO);
    r.leave();
    const t = try shutdown.tcget(p.s);
    try std.testing.expect(t.lflag.ECHO and t.lflag.ICANON and t.lflag.ISIG);
}

test "a terminal that was stopped with Ctrl+S under another program goes on" {
    if (win) return error.SkipZigTest; // Windows: no pty
    const T = @import("../../../operating_systems/shutdown_test.zig");
    const p = T.Pty.open() orelse return error.SkipZigTest;
    defer p.close();
    const pid = libc.fork(); // (where it fails it stands still for good)
    if (pid == 0) {
        var b: [256]u8 = undefined;
        var f = std.Io.File.writerStreaming(.{ .handle = p.s, .flags = .{ .nonblocking = false } }, std.testing.io, &b);
        var r = Raw.enter(p.s, &f.interface) catch libc._exit(2);
        r.lend(true);
        _ = libc.write(p.m, "\x13", 1); // typed into it
        r.lend(false);
        libc._exit(0);
    }
    try std.testing.expect(pid > 0);
    try std.testing.expectEqual(@as(?u8, 0), T.waitExit(pid, 4000));
}

test "a stop request reads as EOF" {
    shutdown.request();
    defer shutdown.reset();
    var buf: [8]u8 = undefined;
    var eof = false;
    try std.testing.expectEqual(@as(usize, 0), readSome(0, &buf, -1, &eof));
    try std.testing.expect(eof);
}

/// The screen is on another computer (ssh, mosh): each byte travels, and so does each key.
pub fn far() bool {
    return libc.getenv("SSH_CONNECTION") != null or libc.getenv("SSH_TTY") != null;
}

test "arrives: an open socket is quiet, its end or a byte is not" {
    if (win) return error.SkipZigTest;
    var p: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &p));
    defer _ = std.c.close(p[0]);
    try std.testing.expect(!arrives(p[0], 1));
    _ = std.c.close(p[1]);
    try std.testing.expect(arrives(p[0], 1));
}
