//! A server that lost the graphics card (a failed round, engine/text_generation/many_chats/replay.zig; a sleep that cleared its
//! memory, engine/text_generation/many_chats/after_sleep.zig) goes on on the CPU, much slower. Its driver context is dead for
//! good, so only a new process gets the card back: when nobody needs the server and a child process
//! finds the card in order, serve ends as at POST /zinc/admin/restart (chats saved) and execs itself.
//! At most once in 30 minutes. ZINC_GPU_RESTART=0 or "gpu_restart": 0 in config.json turns it off.
const std = @import("std");
const builtin = @import("builtin");
const libc = @import("../../operating_systems/pc.zig").c;
const hal = @import("../../engine/hardware/hal.zig");
const fallbacks = @import("../../server/api/status/fallbacks.zig");
const shutdown = @import("../../operating_systems/shutdown.zig");
const dg = @import("doctor_gpu.zig");

const gap_s = 30 * 60;
const calm_s = 10; // no request this long: nobody needs the server now
/// The card did not answer, or another program holds its memory: asked again after these, then no
/// more (a driver that hangs keeps every child that asks it).
const again_s = [_]i64{ 60, 300, 1800 };

/// The starts by this file before this one, over the exec: "count@unix time".
pub const Past = struct {
    n: u32 = 0,
    at: i64 = 0,

    const name = "ZINC_GPU_BACK";

    pub fn parse(v: []const u8) Past {
        const i = std.mem.indexOfScalar(u8, v, '@') orelse return .{};
        return .{ .n = std.fmt.parseInt(u32, v[0..i], 10) catch return .{}, .at = std.fmt.parseInt(i64, v[i + 1 ..], 10) catch return .{} };
    }

    /// Of this process's environment, and out of it: a program zn starts is not this server.
    fn take() Past {
        const v = libc.getenv(name) orelse return .{};
        const p = parse(std.mem.span(v));
        forget();
        return p;
    }

    /// Emptied in place, not taken out: that shifts the array, which Zig's spawn reads with its
    /// length at startup (operating_systems/child.zig), and the next program zn starts would end zn.
    fn forget() void {
        _ = @import("../../operating_systems/pc.zig").setenv(name, "", 1);
    }

    fn leave(p: Past) void {
        var b: [48]u8 = undefined;
        _ = @import("../../operating_systems/pc.zig").setenv(name, (std.fmt.bufPrintSentinel(&b, "{d}@{d}", .{ p.n, p.at }, 0) catch return).ptr, 1);
    }

    /// Once in 30 minutes; after three, a day: a card that dies each time is not helped by a fourth.
    fn next(p: Past) i64 {
        return p.at + if (p.n >= 3) @as(i64, 24 * 3600) else gap_s;
    }

    fn plus(p: Past, now: i64) Past {
        return .{ .n = if (now - p.at >= 24 * 3600) 1 else p.n + 1, .at = now };
    }
};

/// `w` is this machine (Here), or a test's: lost, calm, time, card, pause, restart.
fn watch(w: anytype, need: u64, past: Past) void {
    fallbacks.tries(past.n < 3); // what is said of a card once it is lost
    while (!w.lost()) if (!w.pause()) return;
    fallbacks.tries(past.n < 3 or w.time() >= past.next());
    var asked: usize = 0;
    var not_before = past.next();
    while (true) {
        var calm: i64 = 0;
        while (calm < calm_s or w.time() < not_before) {
            if (!w.pause()) return;
            calm = if (w.calm()) calm + 1 else 0;
        }
        if (w.card()) |free| if (free >= need) {
            if (!w.calm()) continue; // somebody came meanwhile
            past.plus(w.time()).leave();
            return w.restart();
        };
        if (asked == again_s.len) return fallbacks.tries(false);
        not_before = w.time() + again_s[asked];
        asked += 1;
    }
}

const Here = struct {
    io: std.Io,
    again: *const fn () void,
    was: bool, // it came back from a restart without the card

    fn lost(w: Here) bool {
        return w.was or hal.isRetired();
    }

    fn calm(_: Here) bool {
        return @import("../../server/api/http.zig").nobody();
    }

    fn time(_: Here) i64 {
        return @divTrunc(@as(i64, @intCast(std.Io.Timestamp.now(std.Io.Threaded.global_single_threaded.io(), .real).nanoseconds)), std.time.ns_per_s);
    }

    /// Free VRAM without what this process still holds; null: the card does not answer.
    fn card(w: Here) ?u64 {
        var ar = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer ar.deinit();
        const vk = hal.vulkan();
        var p: dg.Pending = .start(w.io, ar.allocator(), if (vk) .vulkan else .cuda);
        const got = switch (p.wait(dg.deadlineFrom(@import("../../operating_systems/os.zig").monoNs()), @import("../../engine/hardware/init_watch.zig").limitS())) {
            .ok => |x| x,
            else => return null,
        };
        if (if (vk) !got.vk else !got.cuda.gpu_available) return null;
        const ours = if (vk) 0 else @import("../commands/server/ctl.zig").vramMib(ar.allocator(), w.io, libc.getpid()) orelse 0;
        return (if (vk) got.vk_free else got.cuda.vram_free_bytes) + (ours << 20);
    }

    fn pause(_: Here) bool {
        var f = [_]libc.pollfd{.{ .fd = shutdown.fd(), .events = libc.POLL.IN, .revents = 0 }};
        _ = libc.poll(&f, 1, 1000);
        return !shutdown.requested();
    }

    fn restart(w: Here) void {
        std.debug.print("zn serve: the graphics card answers again; starting anew to use it\n", .{});
        w.again();
    }
};

/// Once serve is up. `need`: VRAM below which the card would be no gain; `on`: this start has the
/// card; `again`: ends serve and execs it with the same arguments (null: not here).
pub fn start(io: std.Io, need: u64, on: bool, off: bool, again: ?*const fn () void) void {
    const past = Past.take();
    if (past.n > 0) if (on) fallbacks.back() else fallbacks.stillLost();
    if (off or hal.metal or builtin.os.tag == .windows or (!on and past.n == 0)) return;
    const w: Here = .{ .io = io, .again = again orelse return, .was = !on };
    // detached: it touches nothing of serve's that ends before the process does
    if (std.Thread.spawn(.{}, watch, .{ w, need, past })) |th| th.detach() else |_| {}
}

const t = std.testing;

/// A machine whose clock runs a second a pause.
const Fake = struct {
    now: i64 = 1_000_000,
    lost_at: i64 = 1_000_000,
    busy_until: i64 = 0,
    free: []const ?u64, // the card's answers, the last one for good
    asked: usize = 0,
    ends: i64 = 1_000_000 + 7 * 24 * 3600,
    started: ?i64 = null,

    fn lost(w: *Fake) bool {
        return w.now >= w.lost_at;
    }
    fn calm(w: *Fake) bool {
        return w.now >= w.busy_until;
    }
    fn time(w: *Fake) i64 {
        return w.now;
    }
    fn card(w: *Fake) ?u64 {
        defer w.asked += 1;
        return w.free[@min(w.asked, w.free.len - 1)];
    }
    fn pause(w: *Fake) bool {
        w.now += 1;
        return w.now < w.ends;
    }
    fn restart(w: *Fake) void {
        w.started = w.now;
    }
};

test "gpu back: a lost card starts the server again once nobody needs it and the card answers" {
    defer _ = @import("../../operating_systems/pc.zig").unsetenv(Past.name);
    defer fallbacks.tries(false);
    const t0: i64 = 1_000_000;
    // lost at +50, a reply until +200: ten quiet seconds after it
    var a: Fake = .{ .lost_at = t0 + 50, .busy_until = t0 + 200, .free = &.{100} };
    watch(&a, 100, .{});
    try t.expectEqual(@as(?i64, t0 + 209), a.started);
    try t.expectEqual(Past{ .n = 1, .at = t0 + 209 }, Past.take());
    try t.expectEqual(Past{}, Past.take()); // said once
    // lost again at once: not before 30 minutes have passed
    var b: Fake = .{ .free = &.{100} };
    watch(&b, 100, .{ .n = 1, .at = t0 - 60 });
    try t.expectEqual(@as(?i64, t0 - 60 + gap_s), b.started);
    // the third in a row: a day; and a day later it counts from one
    var c: Fake = .{ .free = &.{100} };
    watch(&c, 100, .{ .n = 3, .at = t0 });
    try t.expectEqual(@as(?i64, t0 + 24 * 3600), c.started);
    try t.expectEqual(@as(u32, 1), Past.take().n);
}

test "gpu back: a card that does not answer or is full is asked four times, then left alone" {
    defer _ = @import("../../operating_systems/pc.zig").unsetenv(Past.name);
    defer fallbacks.tries(false);
    var a: Fake = .{ .free = &.{ null, 99 } };
    watch(&a, 100, .{});
    try t.expect(a.started == null and a.asked == 1 + again_s.len);
    try t.expect(!fallbacks.waits.load(.monotonic));
    var b: Fake = .{ .free = &.{ null, 99, 100 } }; // room at the third time
    watch(&b, 100, .{});
    try t.expectEqual(@as(?i64, 1_000_000 + 10 + 60 + 300), b.started);
    // a card that is never lost: nothing until the stop
    var c: Fake = .{ .lost_at = std.math.maxInt(i64), .free = &.{100}, .ends = 1_000_100 };
    watch(&c, 100, .{});
    try t.expect(c.started == null and c.asked == 0);
}

test "gpu back: what is taken out of the environment does not shift it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const S = struct {
        fn count() usize {
            var n: usize = 0;
            while (std.c.environ[n] != null) n += 1;
            return n;
        }
    };
    defer _ = @import("../../operating_systems/pc.zig").unsetenv(Past.name);
    (Past{ .n = 2, .at = 77 }).leave();
    const n = S.count();
    try t.expectEqual(Past{ .n = 2, .at = 77 }, Past.take());
    try t.expectEqual(n, S.count());
    try t.expectEqual(Past{}, Past.take()); // and it is gone
}

test "gpu back: what stands in the environment is read, junk is nothing" {
    try t.expectEqual(Past{ .n = 2, .at = 1766600000 }, Past.parse("2@1766600000"));
    for ([_][]const u8{ "", "2", "@", "x@1", "1@x" }) |v| try t.expectEqual(Past{}, Past.parse(v));
}
