//! `zn serve` on another computer of the user's: a port on 127.0.0.1 here leads through the system's
//! own ssh to 127.0.0.1 there, and nothing listens on a network. ssh uses its own keys and its own
//! list of known computers, and is told to ask nothing: Zinc sees no password. What it starts there
//! (there.zig) ends with its input, a pipe that only this process holds. So the tunnel is gone on
//! both sides however Zinc ends. A tunnel that worked once is opened again when it breaks, at the
//! same port here: a chat goes on with it.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const libc = @import("../../operating_systems/pc.zig").c;
const wire = @import("../other_ai_providers/connection/wire.zig");
const there_zig = @import("there.zig");
const Word = there_zig.Word;
const win = builtin.os.tag == .windows;

/// The program, looked up in PATH. A test starts only a stand-in that it names itself.
pub var program: ?[]const u8 = if (builtin.is_test) null else "ssh";

/// The least that the other end has to know (there.zig, `speaks`).
const needs = 1;

/// zn is mostly not in the PATH of a shell that nobody sits at.
const posix = "exec sh -c 'PATH=\"$PATH:$HOME/.local/bin:/usr/local/bin:/opt/homebrew/bin\"; export PATH; exec zn over-ssh'";
const plain = "zn over-ssh"; // for a shell that is none of these: Windows

pub const Stop = wire.Stop;

/// How it stands there.
pub const End = enum {
    up, // a server runs there, and `here` leads to it
    stopped,
    no_model,
    failed, // it did not start; `why`
    old_server, // it runs, but is from before a chat could be elsewhere
    old_zinc,
    no_zinc,
    lost, // ssh did not get there: `err`, or there is no ssh (`missing`)
    left, // `stop`
};

pub const View = struct {
    state: enum { opening, in, over } = .opening,
    words: usize = 0, // that came from there
    code: u8 = 0, // ssh's own, once it is over; 255: it did not get in, or was cut off
    missing: bool = false, // there is no ssh on this computer
};

pub const Tunnel = struct {
    io: std.Io,
    to_buf: [160]u8 = undefined,
    to_n: usize = 0,
    here: u16,
    there: u16,
    windows: bool = false, // `plain` is the way to call zn there
    mu: std.Io.Mutex = .init,
    child: ?std.process.Child = null,
    v: View = .{},
    turn: u64 = 0, // which connection `v` is about
    word: [8192]u8 = undefined, // the last line that came from there
    word_n: usize = 0,
    err: [2048]u8 = undefined, // the end of what ssh said
    err_n: usize = 0,
    stays: std.atomic.Value(bool) = .init(false), // it worked: it is opened again when it breaks
    closing: std.atomic.Value(bool) = .init(false),
    now: std.atomic.Value(bool) = .init(false), // the next try is not waited for
    th: ?std.Thread = null,
    slept: std.atomic.Value(i64) = .init(0),
    since: i64 = 0, // when this connection was begun
    took: i64 = 0, // ms until it stood: how slow the line is
    heard: i64 = 0, // when the last word came

    const pages = std.heap.page_allocator;

    /// `to`: as ssh takes it (names.zig made sure of it); `there`: the server's port, as far as it is known.
    pub fn open(io: std.Io, to: []const u8, there: u16) !*Tunnel {
        const t = try pages.create(Tunnel);
        errdefer pages.destroy(t);
        t.* = .{ .io = io, .here = try freePort(io), .there = if (there > 0) there else 8080 };
        if (to.len > t.to_buf.len) return error.NameTooLong;
        @memcpy(t.to_buf[0..to.len], to);
        t.to_n = to.len;
        t.slept.store(wire.slept(io), .release);
        t.th = try std.Thread.spawn(.{}, run, .{t});
        return t;
    }

    /// It is gone when this returns.
    pub fn close(t: *Tunnel) void {
        t.closing.store(true, .release);
        t.lock();
        t.end();
        t.mu.unlock(t.io);
        if (t.th) |th| th.join();
        pages.destroy(t);
    }

    pub fn name(t: *const Tunnel) []const u8 {
        return t.to_buf[0..t.to_n];
    }

    fn lock(t: *Tunnel) void {
        t.mu.lockUncancelable(t.io);
    }

    pub fn view(t: *Tunnel) View {
        t.lock();
        defer t.mu.unlock(t.io);
        return t.v;
    }

    /// What came last from there.
    pub fn said(t: *Tunnel, a: Allocator) Word {
        t.lock();
        defer t.mu.unlock(t.io);
        return there_zig.parse(a, t.word[0..t.word_n]) orelse .{};
    }

    /// What ssh, or the shell there, had to say.
    pub fn trouble(t: *Tunnel, a: Allocator) []const u8 {
        t.lock();
        defer t.mu.unlock(t.io);
        return a.dupe(u8, t.err[0..t.err_n]) catch "";
    }

    fn tell(t: *Tunnel, line: []const u8) void {
        t.lock();
        defer t.mu.unlock(t.io);
        if (t.child) |*c| if (c.stdin) |f| f.writeStreamingAll(t.io, line) catch {};
    }

    /// The connection is made anew, at once.
    pub fn again(t: *Tunnel) void {
        t.lock();
        defer t.mu.unlock(t.io);
        t.v = .{};
        t.turn += 1;
        t.err_n = 0;
        t.now.store(true, .release);
        t.end();
    }

    /// (with the lock) ssh ends, and with it what it started here. Its own thread sees that.
    fn end(t: *Tunnel) void {
        const c = if (t.child) |*x| x else return;
        if (c.stdin) |f| f.close(t.io); // (what holds on to ssh's output ends with this)
        c.stdin = null;
        const id = c.id orelse return;
        if (win) {
            _ = std.os.windows.ntdll.NtTerminateProcess(id, @fromBackingInt(1));
        } else if (libc.kill(-id, .TERM) != 0) _ = libc.kill(id, .TERM);
    }

    /// Before a request: when this computer has slept the way may be dead, and ssh finds that out
    /// only after a while. And who writes now does not wait for the next try.
    pub fn wake(t: *Tunnel, stop: ?Stop) void {
        if (!t.stays.load(.acquire)) return;
        const v = t.view();
        if (v.state == .over) t.now.store(true, .release);
        const s = wire.slept(t.io);
        if (s - t.slept.swap(s, .acq_rel) < 3000 or v.state != .in) return;
        t.tell("look\n");
        const until = wire.ms(t.io) + std.math.clamp(t.took, 2000, 10_000);
        while (wire.ms(t.io) < until) : (nap(t.io, 10)) {
            const x = t.view();
            if (x.state != .in or x.words > v.words) return;
            if (stop) |y| if (y.now()) return;
        }
        t.again();
    }

    /// It was told a moment ago that the server runs.
    fn fresh(t: *Tunnel) bool {
        if (!t.stays.load(.acquire) or wire.ms(t.io) - t.heard > fresh_ms) return false;
        var ar: std.heap.ArenaAllocator = .init(pages);
        defer ar.deinit();
        return t.said(ar.allocator()).state == .up;
    }

    /// How it stands there now. `tick`: every now and then, with the seconds.
    pub fn reach(t: *Tunnel, stop: ?Stop, tick: ?Tick) End {
        const v = t.view();
        if (v.state == .in and t.fresh()) return .up;
        if (v.state == .over) t.again();
        if (v.state == .in) t.tell("look\n");
        return t.settle(if (v.state == .in) v.words else 0, stop, tick);
    }

    /// The server is started there.
    pub fn start(t: *Tunnel, stop: ?Stop, tick: ?Tick) End {
        const n = t.view().words;
        t.tell("start\n");
        return t.settle(n, stop, tick);
    }

    /// Until there is a word after the first `old` of this connection, and what it says is so.
    fn settle(t: *Tunnel, old: usize, stop: ?Stop, tick: ?Tick) End {
        const t0 = wire.ms(t.io);
        var known = old;
        var ports: usize = 0;
        while (true) : (nap(t.io, 20)) {
            if (stop) |s| if (s.now()) return .left;
            if (tick) |x| x.f(x.ctx, @divTrunc(wire.ms(t.io) - t0, 1000));
            const v = t.view();
            if (v.words < known) known = 0; // (it is another connection)
            switch (v.state) {
                .opening => {},
                .over => {
                    if (v.missing or v.code == 255) return .lost;
                    var b: [t_err]u8 = undefined;
                    if (std.mem.indexOf(u8, t.errIn(&b), "unknown command") != null) return .old_zinc;
                    if (v.code == 127 or t.windows) return .no_zinc;
                    t.windows = true; // no shell that took the first way
                    t.again();
                },
                .in => if (v.words > known) {
                    var ar: std.heap.ArenaAllocator = .init(pages);
                    defer ar.deinit();
                    const w = t.said(ar.allocator());
                    if (w.speaks < needs) return .old_zinc;
                    switch (w.state) {
                        .old => return .old_server,
                        .stopped => return .stopped,
                        .no_model => return .no_model,
                        .failed => return .failed,
                        .up => {},
                    }
                    if (w.port != 0 and w.port != t.there) {
                        t.there = w.port;
                        t.again();
                        continue;
                    }
                    // (ssh opens the port before it starts anything there; what it says of that comes another way)
                    nap(t.io, 20);
                    var b: [t_err]u8 = undefined;
                    if (std.mem.indexOf(u8, t.errIn(&b), "cannot listen to port") != null) {
                        if (ports == 3) return .lost;
                        ports += 1;
                        t.here = freePort(t.io) catch return .lost;
                        t.again();
                        continue;
                    }
                    t.stays.store(true, .release);
                    return .up;
                },
            }
        }
    }

    const t_err = 2048;

    fn errIn(t: *Tunnel, b: *[t_err]u8) []const u8 {
        t.lock();
        defer t.mu.unlock(t.io);
        @memcpy(b[0..t.err_n], t.err[0..t.err_n]);
        return b[0..t.err_n];
    }

    // ---- its thread ----

    fn run(t: *Tunnel) void {
        var wait: i64 = 500;
        while (true) {
            const t0 = wire.ms(t.io);
            t.once();
            if (wire.ms(t.io) - t0 > 30_000) wait = 500;
            const since = wire.ms(t.io);
            while (!t.now.swap(false, .acq_rel)) {
                if (t.closing.load(.acquire)) return;
                if (t.stays.load(.acquire) and wire.ms(t.io) - since >= wait) break;
                nap(t.io, if (t.stays.load(.acquire)) 200 else 500);
            }
            if (t.closing.load(.acquire)) return;
            wait = @min(wait * 2, 15_000);
        }
    }

    /// One connection, from its beginning to its end.
    fn once(t: *Tunnel) void {
        var fb: [64]u8 = undefined;
        t.lock();
        const turn = t.turn;
        t.v = .{};
        t.since = wire.ms(t.io);
        t.err_n = 0;
        const fwd = std.fmt.bufPrint(&fb, "127.0.0.1:{d}:127.0.0.1:{d}", .{ t.here, t.there }) catch unreachable;
        const made = t.spawn(fwd);
        if (made) |c| t.child = c else |e| {
            t.v = .{ .state = .over, .code = 255, .missing = e == error.FileNotFound };
            return t.mu.unlock(t.io);
        }
        const out = t.child.?.stdout.?;
        const err = t.child.?.stderr.?;
        t.mu.unlock(t.io);
        const side = std.Thread.spawn(.{}, readErr, .{ t, err, turn }) catch null;
        t.readOut(out, turn);
        if (side) |s| s.join() else t.readErr(err, turn);
        // (both are at their end, so it is over; its pid is the system's again after `wait`)
        t.lock();
        t.end();
        var c = t.child.?;
        t.child = null;
        t.mu.unlock(t.io);
        const how = c.wait(t.io) catch std.process.Child.Term{ .unknown = 0 };
        t.lock();
        defer t.mu.unlock(t.io);
        if (t.turn != turn) return; // somebody asked for the next one already
        t.v.state = .over;
        t.v.code = if (how == .exited) how.exited else 255;
    }

    fn spawn(t: *Tunnel, fwd: []const u8) !std.process.Child {
        if (t.closing.load(.acquire)) return error.Closing;
        return std.process.spawn(t.io, .{
            .argv = &.{
                program orelse return error.FileNotFound,
                // of its own, not through a connection that is shared and stays; no agent, no X, no terminal
                "-S",
                "none",
                "-a",
                "-x",
                "-T",
                "-C",
                "-o",
                "BatchMode=yes",
                "-o",
                "ConnectTimeout=30",
                "-o",
                "ServerAliveInterval=15",
                "-o",
                "ServerAliveCountMax=3",
                // (a forward or a command of the user's own for this computer is not to end it)
                "-o",
                "ExitOnForwardFailure=no",
                "-o",
                "RemoteCommand=none",
                "-o",
                "PermitLocalCommand=no",
                "-o",
                "LogLevel=ERROR",
                "-L",
                fwd,
                "--",
                t.name(),
                if (t.windows) plain else posix,
            },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = if (win) null else 0, // a Ctrl+C in the terminal is not for it
            .create_no_window = true,
        });
    }

    fn readOut(t: *Tunnel, f: std.Io.File, turn: u64) void {
        var b: [8192]u8 = undefined;
        var r = f.readerStreaming(t.io, &b);
        while (true) {
            const l = (r.interface.takeDelimiter('\n') catch |e| {
                if (e != error.StreamTooLong) return;
                r.interface.tossBuffered();
                continue;
            }) orelse return;
            const at = std.mem.indexOf(u8, l, there_zig.mark) orelse continue;
            t.lock();
            defer t.mu.unlock(t.io);
            if (t.turn != turn) continue;
            t.word_n = l.len - at;
            @memcpy(t.word[0..t.word_n], l[at..]);
            if (t.v.state != .in) t.took = wire.ms(t.io) - t.since;
            t.v.state = .in;
            t.v.words += 1;
            t.heard = wire.ms(t.io);
        }
    }

    /// The end of it: ssh says last why it gave up.
    fn readErr(t: *Tunnel, f: std.Io.File, turn: u64) void {
        var b: [512]u8 = undefined;
        var r = f.readerStreaming(t.io, &b);
        while (true) {
            const s = r.interface.peekGreedy(1) catch return;
            t.lock();
            if (t.turn == turn) {
                const keep = @min(t.err_n, t.err.len - s.len);
                std.mem.copyForwards(u8, t.err[0..keep], t.err[t.err_n - keep .. t.err_n]);
                @memcpy(t.err[keep..][0..s.len], s);
                t.err_n = keep + s.len;
            }
            t.mu.unlock(t.io);
            r.interface.toss(s.len);
        }
    }
};

pub var fresh_ms: i64 = 5000; // (a test asks each time)

pub const Tick = struct { ctx: *anyopaque, f: *const fn (*anyopaque, i64) void };

fn nap(io: std.Io, ms: i64) void {
    std.Io.sleep(io, .fromMilliseconds(ms), .awake) catch {};
}

pub var taken: ?u16 = null; // (tests) looks free, and is not

/// Below those that a system gives to connections: while the tunnel is broken nobody else gets it.
fn freePort(io: std.Io) !u16 {
    if (builtin.is_test) if (taken) |p| {
        taken = null;
        return p;
    };
    var seed: [2]u8 = undefined;
    for (0..100) |_| {
        io.random(&seed);
        const p = 20_000 + std.mem.readInt(u16, &seed, .little) % 12_000;
        const fd = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
        if (fd < 0) return error.NoPort;
        defer _ = libc.close(fd);
        const addr: libc.sockaddr.in = .{ .family = libc.AF.INET, .port = std.mem.nativeToBig(u16, p), .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
        if (libc.bind(fd, @ptrCast(&addr), @sizeOf(libc.sockaddr.in)) == 0) return p;
    }
    return error.NoPort;
}

test {
    _ = there_zig;
    _ = @import("names.zig");
    _ = @import("tunnel_test.zig");
}
