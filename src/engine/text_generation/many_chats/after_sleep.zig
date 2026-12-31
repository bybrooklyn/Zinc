//! A computer that slept may wake with other contents in the card's memory, and the driver says
//! nothing (NVIDIA without PreserveVideoMemoryAllocations): the model would go on with wrong numbers.
//! A few bytes put there at the start are read again after every sleep. When they are gone the card
//! is given up as after a failed round (replay.zig), and every chat is rebuilt from its tokens.
const std = @import("std");
const builtin = @import("builtin");
const libc = @import("../../../operating_systems/pc.zig").c;
const hal = @import("../../hardware/hal.zig");
const Scheduler = @import("scheduler.zig").Scheduler;
const B = hal.Backend;
const monoNs = @import("../../../operating_systems/os.zig").monoNs;

const size = 64 << 10;

pub const Watch = struct {
    mark: hal.DevPtr,
    slept: i64, // ms, as of the last look
    clock: *const fn () i64 = sleptMs,
    doubt: bool = false, // look before the next step (a reply's numbers were no numbers)
    gone_ns: u64 = std.math.maxInt(u64), // ZINC_TEST_GPU_GONE

    pub fn init() ?Watch {
        var b: [size]u8 = undefined;
        pattern(&b);
        const p = B.allocFor(.untagged, size) catch return null;
        B.upload(p, &b, null) catch {
            B.free(p);
            return null;
        };
        return .{ .mark = p, .slept = sleptMs(), .gone_ns = if (@import("debug_env").testGpuGone()) |s| monoNs() + s * std.time.ns_per_s else std.math.maxInt(u64) };
    }

    pub fn deinit(w: *Watch) void {
        B.free(w.mark);
    }

    /// Whether the card's memory is gone. Asks the card only after a sleep, or in doubt.
    fn lost(w: *Watch) bool {
        if (w.gone_ns != std.math.maxInt(u64) and monoNs() >= w.gone_ns) return true;
        const t = w.clock();
        if (t - w.slept < 500 and !w.doubt) return false;
        w.slept = t;
        w.doubt = false;
        var want: [size]u8 = undefined;
        pattern(&want);
        var got: [size]u8 = undefined;
        B.download(&got, w.mark, null) catch return true;
        return !std.mem.eql(u8, &want, &got);
    }
};

fn pattern(b: []u8) void {
    var r = std.Random.DefaultPrng.init(0x7a696e63);
    r.random().bytes(b);
}

/// How long this computer has slept since it started: the clock that counts sleep less the one
/// that does not.
fn sleptMs() i64 {
    if (builtin.os.tag != .linux) return 0;
    return ms(.BOOTTIME) - ms(.MONOTONIC);
}

fn ms(c: libc.clockid_t) i64 {
    var t: libc.timespec = undefined;
    if (libc.clock_gettime(c, &t) != 0) return 0;
    return @as(i64, @intCast(t.sec)) * 1000 + @divTrunc(@as(i64, @intCast(t.nsec)), 1_000_000);
}

/// Before the scheduler's next step, on its thread.
pub fn check(s: *Scheduler) void {
    const w = if (s.watch) |*x| x else return;
    if (s.bd == null or !w.lost()) return;
    std.debug.print("zn: the graphics card's memory was lost while the computer slept: the processor serves from here.\n", .{});
    const e = error.GpuDead;
    const replay = @import("replay.zig");
    replay.deviceHit(s, e, 0, true);
    for (s.slots.sessions, 0..) |*x, i| if (x.*) |*ss| {
        if (!s.slots.busy[i]) ss.forget(); // what the card held of it cannot be read back
    };
    var i: usize = 0;
    while (i < s.active.items.len) {
        const t = s.active.items[i];
        if (t.slot_released or t.replay.len > 0) {
            i += 1;
        } else if (t.ended) {
            if (replay.begin(s, t, e)) i += 1; // (else it is gone from the list)
        } else { // its prompt from the start
            s.sessionOf(t.slot).forget();
            t.fed = 0;
            t.start = 0;
            i += 1;
        }
    }
}

const testing = std.testing;
const st = @import("scheduler_test.zig");

var fake: i64 = 0;
fn fakeClock() i64 {
    return fake;
}

test "after a sleep the GPU trunk: memory still there changes nothing, lost memory gives the card up and the chats go on" {
    const gpa = testing.allocator;
    const devstep = @import("../one_step/devstep.zig");
    var rig: st.Rig = undefined;
    try rig.init(gpa, true);
    defer rig.deinit();
    defer devstep.gpu_attn = false;
    devstep.gpu_attn = true;
    var slots = try @import("slots.zig").Slots.init(gpa, &rig.model, rig.settings(), 4, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 5 });
    defer s.destroy();
    if (s.bd) |*b| b.margin = 0;
    const w = &(s.watch orelse return error.SkipZigTest);
    fake = w.slept;
    w.clock = fakeClock;
    try s.start();
    defer s.stop();
    defer hal.resetForTest();
    for ([_]bool{ false, true }) |gone| {
        s.pause();
        fake += 60_000;
        if (gone) {
            const zero: [size]u8 = @splat(0);
            try B.upload(w.mark, &zero, null);
        }
        s.unpause();
        var cs = [_]st.Client{ .{ .prompt = st.long[0..14], .max = 30 }, .{ .prompt = &.{ 11, 22, 33, 11, 22 }, .max = 20 } };
        defer for (&cs) |*c| c.got.deinit(gpa);
        try st.runAll(s, &rig.model, &cs);
        try testing.expectEqual(gone, s.bd == null);
        try testing.expectEqual(gone, hal.isRetired());
        for (&cs) |*c| {
            try testing.expectEqual(@as(?anyerror, null), c.err);
            const want = try st.aloneOn(gpa, &rig.model, if (gone) null else rig.gpu, if (gone) null else rig.dev, c);
            defer gpa.free(want);
            try testing.expectEqualSlices(u32, want, c.got.items);
        }
    }
}

test "scheduler: a row of logits without a number ends the reply with an error; a masked one does not" {
    const gpa = testing.allocator;
    var rig: st.Rig = undefined;
    try rig.init(gpa, false);
    defer rig.deinit();
    var slots = try @import("slots.zig").Slots.init(gpa, &rig.model, rig.settings(), 1, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{});
    defer s.destroy();
    const row = try gpa.alloc(f32, rig.model.cfg.vocab_size);
    defer gpa.free(row);
    for ([_]f32{ 0, 0.8 }) |temp| {
        var t: @import("lane.zig").Ticket = .{ .prompt = &.{1}, .images = &.{}, .max_tokens = 4, .stop_id = null, .params = .{ .temperature = temp }, .prng = .init(1), .constraint = null };
        defer t.counts.deinit(gpa);
        @memset(row, std.math.nan(f32));
        try testing.expectError(error.BadLogits, s.verify(&t, row, null));
        row[7] = 1;
        try testing.expectEqual(@as(u32, 7), try s.verify(&t, row, null));
        @memset(row, -std.math.inf(f32));
        row[9] = 0;
        try testing.expectEqual(@as(u32, 9), try s.verify(&t, row, null));
    }
}
