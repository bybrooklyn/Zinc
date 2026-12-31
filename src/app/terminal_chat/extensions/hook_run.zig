//! One command of a hook: what it printed, a limit of time, and an end as soon as the user breaks
//! in, for it and for what it started. While it runs the live line says so.
const std = @import("std");
const turn = @import("../turn.zig");
const libc = @import("../../../operating_systems/pc.zig").c;
const apart = @import("../../../agent_tools/permissions/apart.zig");
const Allocator = std.mem.Allocator;

pub const Out = struct { code: u32 = 0, out: []const u8 = "", err: []const u8 = "", end: enum { ended, late, stopped } = .ended };

pub const Ask = struct {
    argv: []const []const u8,
    cwd: []const u8,
    limit_s: u32,
    says: []const u8, // for the live line
    sink: ?turn.Sink = null, // null: nobody looks, and nobody breaks in
};

pub var told_ms: i64 = 100; // one that is quicker is not told (the box waits a moment more, for flashes)

const most_out = 1 << 20;
const most_err = 1 << 16;

pub fn run(a: Allocator, io: std.Io, q: Ask) !Out {
    // a group of its own, to be ended as one; or a session of its own while sudo's ticket is here (what
    // leads a group cannot begin one: setsid would start it a second time, and its answer were lost)
    const leaves = apart.on();
    const child = try std.process.spawn(io, .{ .argv = if (leaves) try apart.always(a, q.argv) else q.argv, .cwd = .{ .path = q.cwd }, .stdin = .ignore, .stdout = .pipe, .stderr = .pipe, .pgid = if (leaves) null else 0 });
    const pid = child.id.?;
    var reaped = false;
    defer {
        if (!reaped) { // it and all that it started
            end(pid, .TERM);
            for (0..5) |_| {
                if (gone(pid)) |_| break;
                nap(10);
            } else {
                end(pid, .KILL);
                var s: c_int = 0;
                _ = std.c.waitpid(pid, &s, 0);
            }
            end(pid, .KILL);
        }
        child.stdout.?.close(io);
        child.stderr.?.close(io);
    }
    var o: Out = .{};
    var out: std.ArrayList(u8) = .empty;
    var err: std.ArrayList(u8) = .empty;
    const t0 = ms(io);
    var told = false;
    var open = [2]bool{ true, true };
    var since: i64 = 0; // it ended then; what it left behind may hold the pipes open
    while (true) {
        var p = [2]libc.pollfd{
            .{ .fd = if (open[0]) child.stdout.?.handle else -1, .events = libc.POLL.IN, .revents = 0 },
            .{ .fd = if (open[1]) child.stderr.?.handle else -1, .events = libc.POLL.IN, .revents = 0 },
        };
        const n = libc.poll(&p, 2, if (open[0] or open[1]) 20 else 5);
        if (n > 0) for (&p, &open, [2]*std.ArrayList(u8){ &out, &err }, [2]usize{ most_out, most_err }) |x, *is, to, most| {
            if (!is.* or x.revents == 0) continue;
            var b: [16384]u8 = undefined;
            const k = libc.read(x.fd, &b, b.len);
            if (k <= 0) {
                is.* = false;
                continue;
            }
            const s = b[0..@intCast(k)];
            try to.appendSlice(a, s[0..@min(s.len, most -| to.items.len)]);
        };
        const now = ms(io);
        if (!reaped) if (gone(pid)) |code| {
            reaped = true;
            o.code = code;
            since = now;
        };
        if (reaped and ((!open[0] and !open[1]) or now - since > 200)) break;
        if (reaped) continue;
        if (q.sink) |s| {
            if (s.stop(s.ctx)) {
                o.end = .stopped;
                break;
            }
            if (!told and now - t0 >= told_ms) {
                if (s.tool_start) |f| try f(s.ctx, q.says);
                told = true;
            }
        }
        if (now - t0 > @as(i64, q.limit_s) * 1000) {
            o.end = .late;
            break;
        }
    }
    o.out = out.items;
    o.err = err.items;
    return o;
}

/// Its exit code, once it has ended; a signal is 128 and its number, as a shell says it.
fn gone(pid: std.c.pid_t) ?u32 {
    var status: c_int = 0;
    if (std.c.waitpid(pid, &status, std.c.W.NOHANG) != pid) return null;
    const s: u32 = @bitCast(status);
    return if (std.c.W.IFEXITED(s)) std.c.W.EXITSTATUS(s) else 128 + (s & 0x7f);
}

/// Its group gets `s`, all of it stopped meanwhile: macOS signals one after another, and a shell
/// still running when its job died could go on to the next step.
fn end(pid: std.c.pid_t, s: std.c.SIG) void {
    _ = std.c.kill(-pid, .STOP);
    _ = std.c.kill(-pid, s);
    if (s != .KILL) _ = std.c.kill(-pid, .CONT);
}

fn ms(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms));
}

fn nap(n: u32) void {
    const ts: libc.timespec = .{ .sec = 0, .nsec = n * std.time.ns_per_ms };
    _ = libc.nanosleep(&ts, null);
}

const win = @import("builtin").os.tag == .windows;

test "a hook's command: what it says, its limit, and that the user can break in" {
    if (win) return error.SkipZigTest; // (no hook runs there)
    const io = std.testing.io;
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const S = struct {
        said: std.ArrayList(u8) = .empty,
        from: i64,
        after: i64, // then the user breaks in
        fn stop(ctx: *anyopaque) bool {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            return ms(std.testing.io) - s.from > s.after;
        }
        fn say(ctx: *anyopaque, t: []const u8) anyerror!void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            try s.said.print(std.testing.allocator, "{s}|", .{t});
        }
        fn put(_: *anyopaque, _: []const u8) anyerror!void {}
    };
    const sh = struct {
        fn f(x: Allocator, cmd: []const u8) ![]const []const u8 {
            return x.dupe([]const u8, &.{ "/bin/sh", "-c", cmd });
        }
    }.f;
    // (on macOS this program itself stands between, and a test program is not zn)
    if (apart.can() and !@import("builtin").os.tag.isDarwin()) { // the answer of a hook counts then, too, and Esc ends it
        apart.active.store(true, .release);
        defer apart.active.store(false, .release);
        const r = try run(a, io, .{ .argv = try sh(a, "echo no >&2; exit 2"), .cwd = "/", .limit_s = 5, .says = "x" });
        try std.testing.expect(r.end == .ended and r.code == 2 and std.mem.eql(u8, r.err, "no\n"));
        const t0 = ms(io);
        try std.testing.expect((try run(a, io, .{ .argv = try sh(a, "sleep 20"), .cwd = "/", .limit_s = 1, .says = "x" })).end == .late and ms(io) - t0 < 4000);
    }
    const quick = try run(a, io, .{ .argv = try sh(a, "echo out; echo err >&2; exit 3"), .cwd = "/", .limit_s = 5, .says = "x" });
    try std.testing.expect(quick.end == .ended and quick.code == 3);
    try std.testing.expectEqualStrings("out\n", quick.out);
    try std.testing.expectEqualStrings("err\n", quick.err);
    // one that leaves something behind is not waited for
    var t = ms(io);
    try std.testing.expectEqualStrings("up\n", (try run(a, io, .{ .argv = try sh(a, "sleep 5 & echo up"), .cwd = "/", .limit_s = 9, .says = "x" })).out);
    try std.testing.expect(ms(io) - t < 3000);
    t = ms(io);
    try std.testing.expect((try run(a, io, .{ .argv = try sh(a, "sleep 20"), .cwd = "/", .limit_s = 1, .says = "x" })).end == .late);
    // it takes no notice of TERM, and neither does what it started
    var s: S = .{ .from = ms(io), .after = 400 };
    defer s.said.deinit(std.testing.allocator);
    t = ms(io);
    const r = try run(a, io, .{ .argv = try sh(a, "trap '' TERM; sleep 20 & sleep 20; sleep 20"), .cwd = "/", .limit_s = 60, .says = "Your hook runs: x", .sink = .{ .ctx = &s, .thinking = S.put, .text = S.put, .stop = S.stop, .tool_start = S.say } });
    try std.testing.expect(r.end == .stopped and ms(io) - t < 3000);
    try std.testing.expectEqualStrings("Your hook runs: x|", s.said.items); // once
}
