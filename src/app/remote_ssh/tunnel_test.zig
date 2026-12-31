//! The tunnel against a stand-in for ssh (fake_pc.zig).
const std = @import("std");
const t = std.testing;
const io = t.io;
const libc = @import("../../operating_systems/pc.zig").c;
const wire = @import("../other_ai_providers/connection/wire.zig");
const hc = @import("../commands/server/hclient.zig");
const Fake = @import("../other_ai_providers/connection/fake.zig").Fake;
const Pc = @import("fake_pc.zig").Pc;
const tunnel = @import("tunnel.zig");
const Tunnel = tunnel.Tunnel;

const win = @import("builtin").os.tag == .windows;

const Rig = struct {
    ar: std.heap.ArenaAllocator,
    f: Fake,
    pc: Pc,

    fn init(r: *Rig) !void {
        r.ar = .init(std.heap.page_allocator);
        errdefer r.ar.deinit();
        r.f = .{ .a = r.ar.allocator(), .answers = &.{.{ .path = "/health", .body = "{\"engine\":\"zinc\"}", .stays = true }} };
        try r.f.start();
        errdefer r.f.stop();
        try r.pc.init(r.ar.allocator(), r.f.port);
    }
    fn deinit(r: *Rig) void {
        r.pc.deinit();
        r.f.stop();
        r.ar.deinit();
    }
};

/// A test that would wait for ever ends after a while.
const Late = struct {
    var t0: i64 = 0;
    fn f(_: *anyopaque) bool {
        return wire.ms(io) - t0 > 20_000;
    }
    fn stop() tunnel.Stop {
        t0 = wire.ms(io);
        return .{ .ctx = @ptrCast(&t0), .f = f };
    }
};

fn until(ctx: anytype, f: *const fn (@TypeOf(ctx)) bool) !void {
    for (0..1000) |_| {
        if (f(ctx)) return;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    return error.TestTimedOut;
}

fn is(x: *Tunnel) bool {
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const r = hc.fetch(ar.allocator(), "GET", x.here, "/health", null, "", 1) catch return false;
    return r.status == 200;
}
fn gone(pid: libc.pid_t) bool {
    return libc.kill(pid, @fromBackingInt(0)) != 0;
}

test "tunnel: finds the server's port, comes back at the same port here when it breaks, and leaves nothing behind" {
    if (win) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const x = try Tunnel.open(io, "me@pc", 1);
    {
        errdefer x.close();
        try t.expectEqual(tunnel.End.up, x.reach(Late.stop(), null));
        try t.expectEqual(r.f.port, x.there);
        try t.expectEqual(@as(usize, 2), r.pc.times()); // the port it guessed, and the right one
        // it asks nothing, shares no connection, and listens on this computer alone
        for ([_][]const u8{ "BatchMode=yes", "-S none", "-L 127.0.0.1:", " -- me@pc exec sh -c " }) |p| try t.expect(std.mem.indexOf(u8, r.pc.get("log"), p) != null);
        try t.expectEqual(@as(c_int, libc.FD_CLOEXEC), libc.fcntl(x.child.?.stdin.?.handle, libc.F.GETFD)); // no other program holds its input
        const here = x.here;
        const first = r.pc.pid();
        _ = libc.kill(first, .KILL);
        try until(first, gone);
        try until(x, is);
        try t.expect(x.here == here and r.pc.times() == 3 and r.pc.pid() != first);
    }
    const last = r.pc.pid();
    x.close();
    try t.expect(gone(last));
    try until(&r.pc, struct {
        fn f(p: *Pc) bool {
            return std.mem.count(u8, p.get("ends"), "over") == 3; // and each zn over there ended with it
        }
    }.f);
}

test "tunnel: after the laptop has slept a dead way is given up at once" {
    if (win) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const Sleep = struct {
        var ms: i64 = 0;
        fn f(_: std.Io) i64 {
            return ms;
        }
    };
    const was = wire.slept;
    wire.slept = Sleep.f;
    defer wire.slept = was;
    const x = try Tunnel.open(io, "pc", r.f.port);
    defer x.close();
    try t.expectEqual(tunnel.End.up, x.reach(Late.stop(), null));
    try r.pc.put("dead", try std.fmt.allocPrint(r.ar.allocator(), "{d}", .{r.pc.pid()}));
    x.wake(null); // it has not slept: nothing is tried
    try t.expectEqual(@as(usize, 1), r.pc.times());
    Sleep.ms = 60_000;
    x.wake(null);
    try until(x, is);
    try t.expectEqual(@as(usize, 2), r.pc.times());
    Sleep.ms = 120_000;
    x.wake(null); // this time it lives, and stays
    try t.expect(is(x) and r.pc.times() == 2);
}

test "tunnel: no server there, and one that is started; one that does not start says why" {
    if (win) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.pc.put("state", "stopped");
    const x = try Tunnel.open(io, "pc", r.f.port);
    defer x.close();
    try t.expectEqual(tunnel.End.stopped, x.reach(Late.stop(), null));
    try r.pc.put("started", "failed");
    try t.expectEqual(tunnel.End.failed, x.start(Late.stop(), null));
    try t.expectEqualStrings("out of memory", x.said(r.ar.allocator()).why);
    try r.pc.put("started", "up");
    try t.expectEqual(tunnel.End.up, x.start(Late.stop(), null));
    tunnel.fresh_ms = 0;
    defer tunnel.fresh_ms = 5000;
    try r.pc.put("state", "stopped"); // it was stopped there meanwhile: what was said before does not count
    try t.expectEqual(tunnel.End.stopped, x.reach(Late.stop(), null));
    try t.expectEqual(@as(usize, 1), r.pc.times()); // all of it over one connection
}

test "tunnel: what stands in the way has its name, and nothing is tried over and over" {
    if (win) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const a = r.ar.allocator();
    const S = struct {
        fn one(p: *Pc, port: u16, want: tunnel.End) !*Tunnel {
            _ = p;
            const x = try Tunnel.open(io, "pc", port);
            errdefer x.close();
            try t.expectEqual(want, x.reach(Late.stop(), null));
            return x;
        }
    };
    try r.pc.put("says", "me@pc: Permission denied (publickey,password).");
    var x = try S.one(&r.pc, r.f.port, .lost);
    try t.expect(std.mem.indexOf(u8, x.trouble(a), "Permission denied") != null);
    try std.Io.sleep(io, .fromMilliseconds(700), .awake);
    try t.expectEqual(@as(usize, 1), r.pc.times());
    // the next try is one, and gets in
    try r.pc.tmp.dir.deleteFile(io, "says");
    try t.expectEqual(tunnel.End.up, x.reach(Late.stop(), null));
    x.close();
    try r.pc.put("windows", "1"); // a shell that knows no sh
    x = try S.one(&r.pc, r.f.port, .up);
    x.close();
    try r.pc.put("old", "1");
    x = try S.one(&r.pc, r.f.port, .old_zinc);
    x.close();
    try r.pc.tmp.dir.deleteFile(io, "windows");
    try r.pc.tmp.dir.deleteFile(io, "bin/zn");
    x = try S.one(&r.pc, r.f.port, .no_zinc);
    x.close();
    tunnel.program = "/nowhere/ssh";
    x = try S.one(&r.pc, r.f.port, .lost);
    try t.expect(x.view().missing);
    x.close();
    tunnel.program = null;
}

test "tunnel: a port that another program has here is left to it" {
    if (win) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    tunnel.taken = r.f.port; // (the server's own: somebody listens there)
    const x = try Tunnel.open(io, "pc", r.f.port);
    defer x.close();
    try t.expect(x.here == r.f.port);
    try t.expectEqual(tunnel.End.up, x.reach(Late.stop(), null));
    try t.expect(x.here != r.f.port and is(x) and r.pc.times() == 2);
}
