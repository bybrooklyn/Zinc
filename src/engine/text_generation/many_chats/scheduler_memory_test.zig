//! Many chats when memory is short, or the card fails.
const std = @import("std");
const engine = @import("../../models/qwen4/model.zig");
pub const Slots = @import("slots.zig").Slots;
pub const Scheduler = @import("scheduler.zig").Scheduler;
const devstep = @import("../one_step/devstep.zig");
const scheduler_test = @import("scheduler_test.zig");
pub const testing = scheduler_test.testing;
pub const together = scheduler_test.together;
pub const Rig = scheduler_test.Rig;
pub const Client = scheduler_test.Client;
pub const alone = scheduler_test.alone;
pub const runAll = scheduler_test.runAll;
pub const long = scheduler_test.long;
const expectAlone = scheduler_test.expectAlone;

pub var room_fake: ?u64 = null;

pub fn roomAvail() ?u64 {
    return room_fake;
}

test "scheduler: a BF16 and an NVFP4 conversation in one batch, each as alone" {
    const gpa = testing.allocator;
    const kv_room = engine.kv_room;
    const saved = .{ kv_room.avail, kv_room.margin, kv_room.nvfp4_after };
    defer {
        kv_room.avail = saved[0];
        kv_room.margin = saved[1];
        kv_room.nvfp4_after = saved[2];
    }
    var rig: Rig = undefined;
    try rig.init(gpa, false);
    defer rig.deinit();
    // the long one's BF16 KV does not fit, its NVFP4 does; the short one's BF16 fits
    const m = &rig.model;
    const key = kv_room.groupBytes(m) / m.cfg.idx_group;
    const nv = kv_room.tokenBytes(m, .nvfp4) + key;
    const bf = kv_room.tokenBytes(m, .bf16) + key;
    var cs = [_]Client{ .{ .prompt = long[0..30], .max = 12 }, .{ .prompt = &.{ 1, 2, 3 }, .max = 5 } };
    defer for (&cs) |*c| c.got.deinit(gpa);
    room_fake = 42 * nv;
    try testing.expect(8 * bf <= room_fake.? and room_fake.? < 42 * bf);
    kv_room.avail = roomAvail;
    kv_room.margin = 0;
    kv_room.nvfp4_after = 20;
    var slots = try Slots.init(gpa, m, rig.settings(), 2, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 5 });
    defer s.destroy();
    try s.start();
    try runAll(s, m, &cs);
    var codecs: [2]@import("../../models/qwen4/state.zig").KvCodec = undefined;
    for (slots.sessions, &codecs) |x, *k| k.* = x.?.st.kv_codec;
    try testing.expect(codecs[0] != codecs[1]); // one of each
    for (&cs) |*c| {
        try testing.expectEqual(@as(?anyerror, null), c.err);
        const want = try alone(gpa, &rig, c);
        defer gpa.free(want);
        try testing.expectEqualSlices(u32, want, c.got.items);
    }
}

test "scheduler: overlapping requests through the governor's gate (serve's wiring)" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa, false);
    defer rig.deinit();
    const gov = @import("../../memory_planner/governor.zig");
    var g = gov.Governor.init(testing.io, .{ .psi_trigger = false });
    defer g.deinit();
    var slots = try Slots.init(gpa, &rig.model, rig.settings(), 2, std.math.maxInt(usize));
    defer slots.deinit();
    slots.hook = g.hook();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 5 });
    defer s.destroy();
    try s.start();
    var cs = [_]Client{ .{ .prompt = long[0..30] }, .{ .prompt = &.{ 11, 22, 33 }, .max = 20 } };
    defer for (&cs) |*c| c.got.deinit(gpa);
    try runAll(s, &rig.model, &cs);
    for (&cs) |*c| try testing.expectEqual(@as(?anyerror, null), c.err);
    try testing.expect(s.max_batch >= 2);
    try testing.expectEqual(@as(u32, 0), g.gate.load(.acquire));
    g.leave(); // unpaired: stays open
    try testing.expectEqual(@as(u32, 0), g.gate.load(.acquire));
}

// A short side request (title/summary/classifier) between a long conversation's
// turns must not evict it: with the slots budget scaled to one conversation,
// B goes to a free slot, and A's next turn reuses its cached prefix instead
// of re-prefilling the whole long prompt.
test "scheduler: a side request does not evict a long conversation under a tight budget" {
    const gpa = testing.allocator;
    const kv_room = engine.kv_room;
    const saved_avail = kv_room.avail;
    const saved_margin = kv_room.margin;
    defer kv_room.avail = saved_avail;
    defer kv_room.margin = saved_margin;
    kv_room.avail = roomAvail;
    kv_room.margin = 0;
    room_fake = std.math.maxInt(u64);
    var rig: Rig = undefined;
    try rig.init(gpa, false);
    defer rig.deinit();
    // A's long prompt (several K tokens on the tiny model) and its next turn.
    const n_long = 512;
    var longA: [n_long]u32 = undefined;
    for (&longA, 0..) |*t, i| t.* = @intCast((i * 37 + 5) % 250);
    var a_first = [_]Client{.{ .prompt = &longA, .max = 6 }};
    defer a_first[0].got.deinit(gpa);
    // budget: exactly one conversation's footprint (A after its first turn) --
    // scaled down from a 16 GB box's default slots budget.
    var probe = try Slots.init(gpa, &rig.model, rig.settings(), 3, std.math.maxInt(usize));
    defer probe.deinit();
    const s_probe = try Scheduler.create(gpa, testing.io, &probe, .{ .prefix_every = 0 });
    defer s_probe.destroy();
    try s_probe.start();
    try runAll(s_probe, &rig.model, &a_first);
    try testing.expectEqual(@as(?anyerror, null), a_first[0].err);
    const one = probe.usedBytes();
    try testing.expect(one > 0);
    // A's next prompt: the first prompt plus its reply plus a new token.
    var a_next_buf: [n_long + 8]u32 = undefined;
    @memcpy(a_next_buf[0..n_long], &longA);
    @memcpy(a_next_buf[n_long .. n_long + a_first[0].got.items.len], a_first[0].got.items);
    a_next_buf[n_long + a_first[0].got.items.len] = 99;
    const a_next = a_next_buf[0 .. n_long + a_first[0].got.items.len + 1];
    var a_second = [_]Client{.{ .prompt = a_next, .max = 6, .seed = 1 }};
    defer a_second[0].got.deinit(gpa);
    // the real rig: 3 slots (the default), budget = one conversation.
    var slots = try Slots.init(gpa, &rig.model, rig.settings(), 3, one);
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 256 });
    defer s.destroy();
    try s.start();
    var a1 = [_]Client{.{ .prompt = &longA, .max = 6 }};
    defer a1[0].got.deinit(gpa);
    try runAll(s, &rig.model, &a1);
    try testing.expectEqual(@as(?anyerror, null), a1[0].err);
    try testing.expectEqualSlices(u32, a_first[0].got.items, a1[0].got.items);
    // B: a short unrelated side request.
    var b = [_]Client{.{ .prompt = &.{ 201, 202, 203, 204 }, .max = 4 }};
    defer b[0].got.deinit(gpa);
    try runAll(s, &rig.model, &b);
    try testing.expectEqual(@as(?anyerror, null), b[0].err);
    // A's next turn must reuse its cached prefix, not re-prefill it all.
    var a2 = [_]Client{.{ .prompt = a_next, .max = 6 }};
    defer a2[0].got.deinit(gpa);
    try runAll(s, &rig.model, &a2);
    try testing.expectEqual(@as(?anyerror, null), a2[0].err);
    try testing.expect(a2[0].reused + 2 >= a_next.len); // only the tail is prefilled, not the whole long prompt
    // A kept its slot through B (a later turn may evict the side slot itself)
    var a_live = false;
    for (slots.sessions) |x0| if (x0) |*x| if (x.history.items.len >= a_next.len - 1) {
        a_live = true;
    };
    try testing.expect(a_live);
}

/// Free RAM on a fake machine of `machine_ram` bytes: what the slots and the shared
/// prefixes hold is in use (as the OS counts it), nothing else is.
var machine_ram: u64 = 0;

var machine_slots: ?*Slots = null;

var machine_sched: ?*Scheduler = null;

fn machineAvail() ?u64 {
    const used = (if (machine_slots) |sl| sl.usedBytes() else 0) + (if (machine_sched) |s| s.cache.held else 0);
    return machine_ram -| used;
}

fn ampleRam() ?u64 {
    return std.math.maxInt(u64) - 1;
}

test "scheduler: a conversation refused for RAM gets what idle conversations held" {
    const gpa = testing.allocator;
    const kv_room = engine.kv_room;
    const saved = .{ kv_room.avail, kv_room.margin, kv_room.nvfp4_after };
    defer kv_room.avail, kv_room.margin, kv_room.nvfp4_after = saved;
    defer machine_slots, machine_sched = .{ null, null };
    kv_room.margin = 0;
    kv_room.nvfp4_after = std.math.maxInt(usize); // BF16 or refuse: no 4-bit rescue
    var rig: Rig = undefined;
    try rig.init(gpa, false);
    defer rig.deinit();
    const n_long = 512;
    var long_a: [n_long]u32 = undefined;
    var long_b: [n_long]u32 = undefined;
    for (&long_a, &long_b, 0..) |*a, *b, i| {
        a.* = @intCast((i * 37 + 5) % 250);
        b.* = @intCast((i * 53 + 11) % 250);
    }
    var slots = try Slots.init(gpa, &rig.model, rig.settings(), 3, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{ .prefix_every = 0 });
    defer s.destroy();
    try s.start();
    kv_room.avail = ampleRam;
    var a = [_]Client{.{ .prompt = &long_a, .max = 6 }};
    defer a[0].got.deinit(gpa);
    try runAll(s, &rig.model, &a);
    try testing.expectEqual(@as(?anyerror, null), a[0].err);
    // A stays idle in its slot. The machine has room for B's KV only once A's is gone.
    const sl_mod = @import("slots.zig");
    const per = sl_mod.perConversation(&rig.model, 1) - sl_mod.perConversation(&rig.model, 0);
    const held_a = slots.usedBytes() + s.cache.held;
    try testing.expect(held_a > 400 * per);
    machine_ram = held_a + 300 * per;
    machine_slots = &slots;
    machine_sched = s;
    kv_room.avail = machineAvail;
    var b = [_]Client{.{ .prompt = &long_b, .max = 6 }};
    defer b[0].got.deinit(gpa);
    try runAll(s, &rig.model, &b);
    try testing.expectEqual(@as(?anyerror, null), b[0].err);
    try testing.expect(b[0].got.items.len > 0);
    try testing.expect(slots.evictions >= 1); // A went (saved first when a store is set)
    // the reply is the one B gets alone
    kv_room.avail = ampleRam;
    const want = try alone(gpa, &rig, &b[0]);
    defer gpa.free(want);
    try testing.expectEqualSlices(u32, want, b[0].got.items);
}

test "scheduler: a stop ends decoding and prefilling streams at the next tick, refuses new ones" {
    const shutdown = @import("../../../operating_systems/shutdown.zig");
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa, false);
    defer rig.deinit();
    var slots = try Slots.init(gpa, &rig.model, rig.settings(), 3, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 5 });
    defer s.destroy();
    try s.start();
    defer shutdown.reset();
    var big: [3000]u32 = undefined; // thousands of ticks to prefill in 5-token chunks
    for (&big, 0..) |*t, i| t.* = @intCast((i * 31 + 7) % 250);
    var cs = [_]Client{
        .{ .prompt = &.{ 1, 2, 3 }, .max = 4000 },
        .{ .prompt = &big, .max = 10 },
        .{ .prompt = big[1..], .max = 10 },
    };
    defer for (&cs) |*c| c.got.deinit(gpa);
    var ts: [3]std.Thread = undefined;
    s.hold.store(true, .release); // the short one admitted first: it decodes, the others prefill
    for (&cs, 0..) |*c, i| {
        ts[i] = try std.Thread.spawn(.{}, Client.run, .{ c, s, &rig.model });
        while (s.waiting() < i + 1) std.Thread.yield() catch {};
    }
    s.hold.store(false, .release);
    while (@atomicLoad(usize, &cs[0].got.items.len, .acquire) < 3) std.Thread.yield() catch {};
    shutdown.request();
    for (ts) |t| t.join();
    try testing.expect(cs[0].got.items.len < 4000);
    for (&cs) |*c| try testing.expectEqual(@as(?anyerror, error.ShuttingDown), c.err); // not finished: broken off
    try testing.expectEqual(@as(usize, 0), cs[1].got.items.len + cs[2].got.items.len);
    for (slots.busy) |b| try testing.expect(!b);
    // one that comes after the stop is refused
    var late = [_]Client{.{ .prompt = &.{ 4, 5 } }};
    defer late[0].got.deinit(gpa);
    late[0].run(s, &rig.model);
    try testing.expectEqual(@as(?anyerror, error.ShuttingDown), late[0].err);
}

test "scheduler: an injected GPU fault mid-decode recovers on the host, later requests still work" {
    const gpa = testing.allocator;
    const hal = @import("../../hardware/hal.zig");
    var rig: Rig = undefined;
    try rig.init(gpa, true);
    defer rig.deinit();
    defer devstep.gpu_attn = false;
    var slots = try Slots.init(gpa, &rig.model, rig.settings(), 4, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 5 });
    defer s.destroy();
    if (s.bd) |*b| b.margin = 0;
    try s.start();
    defer s.stop();
    // arm one failure: the next device sync/transfer fails (a batched round)
    hal.fail_ops = 1;
    defer hal.resetForTest();
    var cs = [_]Client{
        .{ .prompt = long[0..30], .max = 20 },
        .{ .prompt = &.{ 11, 22, 33, 44, 55 }, .max = 20 },
        .{ .prompt = long[0..9], .max = 16 },
        .{ .prompt = &.{ 3, 141, 59, 26, 5 }, .max = 16 },
    };
    defer for (&cs) |*c| c.got.deinit(gpa);
    try runAll(s, &rig.model, &cs);
    hal.fail_ops = 0;
    for (&cs) |*c| {
        try testing.expectEqual(@as(?anyerror, null), c.err);
        const want = try alone(gpa, &rig, c);
        defer gpa.free(want);
        try testing.expectEqualSlices(u32, want, c.got.items);
    }
    // the device path retired: the scheduler is on the host now, and a fresh
    // request still completes correctly (it is not poisoned)
    try testing.expect(s.bd == null);
    try expectAlone(s, &rig, .{ .prompt = long[0..12], .max = 20 });
    try expectAlone(s, &rig, .{ .prompt = &.{ 9, 8, 7, 6 }, .max = 20 });
}

test "scheduler: ZINC_KV_VRAM_ONLY refuses a mirror VRAM cannot hold, never the CPU core" {
    const gpa = testing.allocator;
    const hal = @import("../../hardware/hal.zig");
    const attn_dev = @import("../../attention/sparse/attn_dev.zig");
    var rig: Rig = undefined;
    try rig.init(gpa, true);
    defer rig.deinit();
    if (!attn_dev.Dims.of(&rig.model.cfg).ok()) return error.SkipZigTest;
    const saved = .{ devstep.gpu_attn, attn_dev.vram_only, hal.fake_free, hal.oom_hook };
    defer devstep.gpu_attn, attn_dev.vram_only, hal.fake_free, hal.oom_hook = saved;
    devstep.gpu_attn = true;
    attn_dev.vram_only = true;
    hal.oom_hook = null;
    var slots = try Slots.init(gpa, &rig.model, rig.settings(), 2, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 5 });
    defer s.destroy();
    if (s.bd) |*b| b.margin = 0;
    try s.start();
    defer s.stop();
    // VRAM short of the mirror: refused up front with the fit, not run on the CPU
    hal.fake_free = attn_dev.vram_keep + 1024;
    var refused = [_]Client{.{ .prompt = long[0..40], .max = 8 }};
    defer refused[0].got.deinit(gpa);
    try runAll(s, &rig.model, &refused);
    try testing.expectEqual(@as(?anyerror, error.ContextTooLargeForVram), refused[0].err);
    try testing.expectEqual(@as(usize, 0), refused[0].got.items.len);
    try testing.expect(attn_dev.last_vram_fit.? < 40);
    try testing.expectEqual(@as(u64, 0), s.bd.?.cpu_rows);
    // room again: answered on the mirror, as alone
    hal.fake_free = null;
    var ok = [_]Client{.{ .prompt = long[0..40], .max = 8 }};
    defer ok[0].got.deinit(gpa);
    try runAll(s, &rig.model, &ok);
    try testing.expectEqual(@as(?anyerror, null), ok[0].err);
    try testing.expectEqual(@as(u64, 0), s.bd.?.cpu_rows);
    attn_dev.vram_only = false;
    const want = try alone(gpa, &rig, &ok[0]);
    defer gpa.free(want);
    try testing.expectEqualSlices(u32, want, ok[0].got.items);
}

test "scheduler: VRAM pressure at admission runs 4 streams on the host path, no NotAttached" {
    const gpa = testing.allocator;
    const hal = @import("../../hardware/hal.zig");
    var rig: Rig = undefined;
    try rig.init(gpa, true);
    defer rig.deinit();
    defer devstep.gpu_attn = false;

    // no pressure: 4 streams take VRAM slots and decode through the device path
    {
        var slots = try Slots.init(gpa, &rig.model, rig.settings(), 4, std.math.maxInt(usize));
        defer slots.deinit();
        const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 5 });
        defer s.destroy();
        if (s.bd) |*b| b.margin = 0;
        try s.start();
        defer s.stop();
        var cs: [4]Client = undefined;
        for (cs[0..4], 0..) |*c, i| c.* = .{ .prompt = long[0 .. 6 + i * 3], .max = 32 };
        defer for (&cs) |*c| c.got.deinit(gpa);
        try runAll(s, &rig.model, &cs);
        for (&cs) |*c| {
            try testing.expectEqual(@as(?anyerror, null), c.err);
            const want = try alone(gpa, &rig, c);
            defer gpa.free(want);
            try testing.expectEqualSlices(u32, want, c.got.items);
        }
        if (together) try testing.expect(s.bd.?.steps > 0); // the batched device path ran
        try testing.expectEqual(@as(u64, 0), s.bd.?.on_host);
        if (together) try testing.expect(s.max_batch >= 2);
    }

    // pressure at admission: no room for a slot, so none is attached; the
    // decode tick must run those streams on the host path, not the device path
    // (the branch bug: NotAttached from batch_dev.makeResident / batch_round.run)
    const saved = hal.refuse_above;
    defer hal.refuse_above = saved;
    hal.refuse_above = 1; // every device allocation refused
    const saved_free = hal.fake_free;
    defer hal.fake_free = saved_free;
    hal.fake_free = 0; // planning sees no VRAM: nothing fits
    {
        var slots = try Slots.init(gpa, &rig.model, rig.settings(), 4, std.math.maxInt(usize));
        defer slots.deinit();
        const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 5 });
        defer s.destroy();
        if (s.bd) |*b| b.margin = 0;
        try s.start();
        defer s.stop();
        var cs: [4]Client = undefined;
        for (cs[0..4], 0..) |*c, i| c.* = .{ .prompt = long[0 .. 6 + i * 3], .max = 32 };
        defer for (&cs) |*c| c.got.deinit(gpa);
        try runAll(s, &rig.model, &cs);
        hal.fake_free = saved_free;
        hal.refuse_above = saved;
        for (&cs) |*c| {
            try testing.expectEqual(@as(?anyerror, null), c.err);
            const want = try alone(gpa, &rig, c);
            defer gpa.free(want);
            try testing.expectEqualSlices(u32, want, c.got.items);
        }
        try testing.expect(s.bd.?.on_host > 0); // planned away from VRAM slots
    }
}

test "scheduler: 4/8/16 concurrent streams under VRAM pressure all complete (greedy)" {
    const gpa = testing.allocator;
    const hal = @import("../../hardware/hal.zig");
    var rig: Rig = undefined;
    try rig.init(gpa, true);
    defer rig.deinit();
    defer devstep.gpu_attn = false;
    // pressure: allocations above 1 MiB refused -> slots/buffers stay small, the
    // host path serves the overflow; every stream must still complete correctly
    const saved = hal.refuse_above;
    defer hal.refuse_above = saved;
    hal.refuse_above = 1 << 20;
    for ([_]usize{ 4, 8, 16 }) |n| {
        var slots = try Slots.init(gpa, &rig.model, rig.settings(), n, std.math.maxInt(usize));
        defer slots.deinit();
        const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 5 });
        defer s.destroy();
        if (s.bd) |*b| b.margin = 0;
        try s.start();
        defer s.stop();
        var cs: [16]Client = undefined;
        for (cs[0..n], 0..n) |*c, i| {
            c.* = .{ .prompt = long[0 .. 5 + (i % 20)], .max = 16 };
        }
        try runAll(s, &rig.model, cs[0..n]);
        for (cs[0..n]) |*c| {
            try testing.expectEqual(@as(?anyerror, null), c.err);
            const want = try alone(gpa, &rig, c);
            defer gpa.free(want);
            try testing.expectEqualSlices(u32, want, c.got.items);
        }
        for (cs[0..n]) |*c| c.got.deinit(gpa);
    }
}

test "kv budget: one conversation's own prefix-cache entries do not count twice" {
    // One client, two turns. The cache's periodic entries hold the conversation's own
    // pages (shared, refcounted). The share holds the whole second turn plus every
    // entry's copied state, so counting each KV page once, it fits.
    const gpa = testing.allocator;
    const pages = @import("../../kv_cache/pages.zig");
    pages.default_shift = 2; // 4 rows a page: page bytes track tokens
    defer pages.default_shift = 8;
    var rig: Rig = undefined;
    try rig.init(gpa, false);
    defer rig.deinit();
    const kv_room = engine.kv_room;
    const rb = engine.ram_budget;
    const saved = .{ kv_room.avail, kv_room.reply_horizon, kv_room.nvfp4_after, rb.current };
    defer kv_room.avail, kv_room.reply_horizon, kv_room.nvfp4_after, rb.current = saved;
    kv_room.reply_horizon = 64;
    kv_room.nvfp4_after = std.math.maxInt(usize);
    kv_room.avail = struct {
        fn f() ?u64 {
            return std.math.maxInt(u64) - 1;
        }
    }.f;
    const per = kv_room.tokenBytes(&rig.model, .bf16) + kv_room.groupBytes(&rig.model) / rig.model.cfg.idx_group;
    rb.current = .{ .total = 0, .fixed = 0, .experts = 0, .experts_file = 0, .hot_per_layer = 0, .ple = 0, .kv = 1000 * per, .sessions = 0 };
    var slots = try Slots.init(gpa, &rig.model, rig.settings(), 1, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 8, .prefix_every = 16 });
    defer s.destroy();
    s.cache.min_len = 8;
    try s.start();
    var p1: [48]u32 = undefined;
    for (&p1, 0..) |*x, i| x.* = @intCast((i * 37 + 5) % 250);
    var one = [_]Client{.{ .prompt = &p1, .max = 8, .params = .{ .temperature = 0, .given = 1 } }};
    defer one[0].got.deinit(gpa);
    try runAll(s, &rig.model, &one);
    try testing.expectEqual(@as(?anyerror, null), one[0].err);
    try testing.expect(s.cache.entries.items.len > 0); // its own periodic entries
    var copies: usize = 0;
    for (s.cache.entries.items) |e| copies += e.snap.copy_bytes;
    // turn 2: the history plus 24 new tokens, 8 reply: 88 tokens of a 100-token share
    var p2: std.ArrayList(u32) = .empty;
    defer p2.deinit(gpa);
    try p2.appendSlice(gpa, &p1);
    try p2.appendSlice(gpa, one[0].got.items);
    for (0..24) |i| try p2.append(gpa, @intCast((i * 13 + 70) % 250));
    rb.current.?.kv = 100 * per + copies;
    var two = [_]Client{.{ .prompt = p2.items, .max = 8, .params = .{ .temperature = 0, .given = 1 } }};
    defer two[0].got.deinit(gpa);
    try runAll(s, &rig.model, &two);
    try testing.expectEqual(@as(?anyerror, null), two[0].err);
    try testing.expectEqual(@as(usize, 8), two[0].got.items.len);
}

test "pause gets in within a few ticks while a stream keeps the loop busy (#155)" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa, false);
    defer rig.deinit();
    var slots = try Slots.init(gpa, &rig.model, rig.settings(), 1, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{});
    defer s.destroy();
    try s.start();
    var c: Client = .{ .prompt = long[0..6], .max = 4000 };
    defer c.got.deinit(gpa);
    const th = try std.Thread.spawn(.{}, Client.run, .{ &c, s, &rig.model });
    while (c.seen.load(.acquire) < 8) std.Thread.yield() catch {};
    // (rounds, not tokens the client has seen: its thread may be far behind, as on Windows)
    const before = s.beat.load(.acquire);
    s.pause(); // old code: waits for the whole reply
    const gap = s.beat.load(.acquire) - before;
    s.unpause();
    th.join();
    try testing.expect(gap <= 64);
    try testing.expect(c.got.items.len > gap); // the reply carries on after unpause
    try testing.expect(c.err == null);
}
