//! Prompts that grow while a tool runs, and their slots.
const std = @import("std");
const engine = @import("../../models/qwen4/model.zig");
pub const Slots = @import("slots.zig").Slots;
pub const Scheduler = @import("scheduler.zig").Scheduler;
const scheduler_test = @import("scheduler_test.zig");
const scheduler_memory_test = @import("scheduler_memory_test.zig");
pub const testing = scheduler_test.testing;
const Rig = scheduler_test.Rig;
const Client = scheduler_test.Client;
const alone = scheduler_test.alone;
const runAll = scheduler_test.runAll;
const long = scheduler_test.long;
const roomAvail = scheduler_memory_test.roomAvail;

/// Admit one grow ticket on a held (no-tick) scheduler: begin() runs, its
/// prompt is owned, and admission is signalled like pfTryBegin waits for.
fn admitGrow(s: *Scheduler, prompt: []const u32) !*@import("lane.zig").Ticket {
    const Ticket = @import("lane.zig").Ticket;
    const t = try testing.allocator.create(Ticket);
    errdefer testing.allocator.destroy(t);
    const owned0 = try testing.allocator.dupe(u32, prompt);
    errdefer testing.allocator.free(owned0);
    t.* = .{ .prompt = owned0, .images = &.{}, .max_tokens = 0, .stop_id = null, .params = .{}, .prng = .init(0), .grow_mode = true };
    try s.begin(t, try s.slots.pickIndex(prompt, &.{}));
    testing.allocator.free(owned0); // begin() copied owned0 into t.owned
    return t;
}

fn boundedWait(done: *std.atomic.Value(bool), timeout_ms: u64) bool {
    var waited: u64 = 0;
    while (!done.load(.acquire)) {
        if (waited >= timeout_ms) return false;
        std.Io.sleep(testing.io, .fromMilliseconds(5), .awake) catch {};
        waited += 5;
    }
    return true;
}

test "grow park: reacquire before parkGrows cancels the park (no hang)" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa, false);
    defer rig.deinit();
    var slots = try Slots.init(gpa, &rig.model, rig.settings(), 1, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{});
    defer s.destroy();
    s.hold.store(true, .release); // no scheduler thread: parkGrows never runs
    try s.start();
    defer s.hold.store(false, .release);
    const t = try admitGrow(s, long[0..6]);
    s.releaseGrow(t); // arms parked; the slot is NOT released yet
    // reacquire now: the old code returned with want_back set and waited forever
    const reacq: *std.atomic.Value(bool) = try gpa.create(std.atomic.Value(bool));
    defer gpa.destroy(reacq);
    reacq.store(false, .release);
    var slot_taken = false; // readable only after reacq fires (thread join orders it)
    const Th = struct {
        fn go(s2: *Scheduler, t2: *@import("lane.zig").Ticket, done: *std.atomic.Value(bool), taken: *bool) void {
            s2.reacquireGrow(t2) catch {};
            taken.* = slots_busy(s2.slots);
            done.store(true, .release);
        }
        fn slots_busy(sl: *Slots) bool {
            for (sl.busy) |b| if (b) return true;
            return false;
        }
    };
    const th = try std.Thread.spawn(.{}, Th.go, .{ s, t, reacq, &slot_taken });
    try testing.expect(boundedWait(reacq, 5000));
    th.join();
    try testing.expect(slot_taken); // the park was cancelled, the slot never left
    t.take();
    const flags = .{ t.parked, t.want_back, t.slot_released };
    t.lock.unlock();
    try testing.expectEqual([3]bool{ false, false, false }, flags);
    // hold stays set: ticks below are called directly, never racing the loop
    _ = s.tick(); // parkGrows must skip the cancelled park (slot_released stays false)
    t.take();
    const still = .{ t.parked, t.slot_released };
    t.lock.unlock();
    try testing.expectEqual([2]bool{ false, false }, still);
    // retire cleanly: cancel, then tick (directly, hold still set) to done
    t.cancel.store(true, .release);
    var spins: usize = 0;
    while (spins < 20000) : (spins += 1) {
        _ = s.tick();
        t.take();
        const d = t.done;
        t.lock.unlock();
        if (d) break;
        std.Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {};
    }
    t.take();
    const finished = t.done;
    t.lock.unlock();
    try testing.expect(finished);
    gpa.destroy(t);
    try testing.expect(!slots.busy[0]);
}

test "grow park: reacquire in the parkGrows gap sees the release, no strand" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa, false);
    defer rig.deinit();
    var slots = try Slots.init(gpa, &rig.model, rig.settings(), 1, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{});
    defer s.destroy();
    try s.start();
    s.hold.store(true, .release); // ticks run directly, never racing the loop
    defer s.hold.store(false, .release);
    const t = try admitGrow(s, long[0..6]);
    // park_hook parks parkGrows (a tick on its own thread) after the want
    // check: deterministic, no sleeps decide the interleaving
    const Gate = struct {
        reached: std.atomic.Value(bool) = .init(false),
        proceed: std.atomic.Value(bool) = .init(false),
        fn hook(ctx: *anyopaque) void {
            const g: *@This() = @ptrCast(@alignCast(ctx));
            g.reached.store(true, .release);
            while (!g.proceed.load(.acquire)) std.atomic.spinLoopHint();
        }
    };
    var gate: Gate = .{};
    s.park_hook = .{ .ctx = &gate, .f = Gate.hook };
    s.releaseGrow(t);
    const tick_th = try std.Thread.spawn(.{}, struct {
        fn go(s2: *Scheduler) void {
            _ = s2.tick();
        }
    }.go, .{s});
    var tick_joined = false;
    defer if (!tick_joined) {
        gate.proceed.store(true, .release);
        tick_th.join();
    };
    const gate_deadline = @import("../../../operating_systems/os.zig").monoNs() + 600 * std.time.ns_per_s;
    while (!gate.reached.load(.acquire)) {
        if (@import("../../../operating_systems/os.zig").monoNs() > gate_deadline) {
            gate.proceed.store(true, .release);
            return error.Timeout;
        }
        std.Io.sleep(testing.io, .fromMicroseconds(100), .awake) catch {};
    }
    const reacq_done = try gpa.create(std.atomic.Value(bool));
    defer gpa.destroy(reacq_done);
    reacq_done.store(false, .release);
    var reacq_err: ?anyerror = null; // written before reacq_done, read after join
    const reacq_th = try std.Thread.spawn(.{}, struct {
        fn go(s2: *Scheduler, t2: *@import("lane.zig").Ticket, done: *std.atomic.Value(bool), err: *?anyerror) void {
            if (s2.reacquireGrow(t2)) {} else |e| err.* = e;
            done.store(true, .release);
        }
    }.go, .{ s, t, reacq_done, &reacq_err });
    var reacq_joined = false;
    defer if (!reacq_joined) {
        gate.proceed.store(true, .release);
        tick_th.join();
        tick_joined = true;
        reacq_th.join();
    };
    // reacquire must take slot_released (want_back = true) and wait: it must
    // NOT return by cancelling the park. Give it a bounded chance to misbehave.
    try testing.expect(!boundedWait(reacq_done, 50));
    t.take();
    const mid = .{ t.parked, t.want_back, t.slot_released };
    t.lock.unlock();
    try testing.expectEqual([3]bool{ true, true, true }, mid);
    gate.proceed.store(true, .release);
    s.park_hook = null;
    tick_th.join();
    tick_joined = true;
    var spins2: usize = 0;
    while (spins2 < 20000) : (spins2 += 1) {
        _ = s.tick();
        if (reacq_done.load(.acquire)) break;
        std.Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {};
    }
    try testing.expect(boundedWait(reacq_done, 5000));
    reacq_th.join();
    reacq_joined = true;
    try testing.expectEqual(@as(?anyerror, null), reacq_err);
    t.take();
    const back = .{ t.parked, t.want_back, t.slot_released, t.rd != null };
    t.lock.unlock();
    try testing.expectEqual([4]bool{ false, false, false, true }, back);
    try testing.expect(slots.busy[0]);
    t.cancel.store(true, .release);
    var spins3: usize = 0;
    while (spins3 < 20000) : (spins3 += 1) {
        _ = s.tick();
        t.take();
        const d = t.done;
        t.lock.unlock();
        if (d) break;
        std.Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {};
    }
    t.take();
    const finished = t.done;
    t.lock.unlock();
    try testing.expect(finished);
    gpa.destroy(t);
    try testing.expect(!slots.busy[0]);
}

test "grow unpark: beginParked failure releases the picked slot (no leak)" {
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
    var slots = try Slots.init(gpa, &rig.model, rig.settings(), 1, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{});
    defer s.destroy();
    // first admission fits; ss.room in beginParked then fails: room short.
    // BF16 is refused, and total <= nvfp4_after so no NVFP4 rescue.
    kv_room.avail = roomAvail;
    kv_room.margin = 0;
    kv_room.nvfp4_after = std.math.maxInt(usize);
    scheduler_memory_test.room_fake = std.math.maxInt(u64);
    const t = try admitGrow(s, long[0..6]);
    s.releaseGrow(t);
    _ = s.tick(); // parkGrows releases the only slot
    t.take();
    const parked = .{ t.parked, t.slot_released, t.rd == null };
    t.lock.unlock();
    try testing.expectEqual([3]bool{ true, true, true }, parked);
    try testing.expect(!slots.busy[0]);
    // reacquire asks back on its own thread; a tick (here) unparks it, its
    // room fails, and reacquire returns that error
    scheduler_memory_test.room_fake = 0;
    const reacq_done = try gpa.create(std.atomic.Value(bool));
    defer gpa.destroy(reacq_done);
    reacq_done.store(false, .release);
    var reacq_err: ?anyerror = null; // written before reacq_done, read after join
    const reacq_th = try std.Thread.spawn(.{}, struct {
        fn go(s2: *Scheduler, t2: *@import("lane.zig").Ticket, done: *std.atomic.Value(bool), err: *?anyerror) void {
            if (s2.reacquireGrow(t2)) {} else |e| err.* = e;
            done.store(true, .release);
        }
    }.go, .{ s, t, reacq_done, &reacq_err });
    var reacq_joined = false;
    defer if (!reacq_joined) reacq_th.join();
    var ticks: usize = 0;
    while (!reacq_done.load(.acquire) and ticks < 20000) : (ticks += 1) {
        _ = s.tick(); // unparkGrows: pickIndex, beginParked fails, release + retire
        std.Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {};
    }
    try testing.expect(boundedWait(reacq_done, 5000));
    reacq_th.join();
    reacq_joined = true;
    try testing.expectEqual(@as(?anyerror, error.ContextTooLargeForMemory), reacq_err);
    t.take();
    const done1 = .{ t.done, t.err };
    t.lock.unlock();
    try testing.expect(done1[0]);
    try testing.expectEqual(@as(?anyerror, error.ContextTooLargeForMemory), done1[1]);
    try testing.expect(!slots.busy[0]); // the leak: busy forever, later requests hang
    gpa.destroy(t);
    // a second request on the one slot must complete
    scheduler_memory_test.room_fake = std.math.maxInt(u64);
    var one = [_]Client{.{ .prompt = long[0..9], .max = 4 }};
    defer one[0].got.deinit(gpa);
    try s.start();
    try runAll(s, &rig.model, &one);
    try testing.expectEqual(@as(?anyerror, null), one[0].err);
    const want = try alone(gpa, &rig, &one[0]);
    defer gpa.free(want);
    try testing.expectEqualSlices(u32, want, one[0].got.items);
    for (slots.busy) |b| try testing.expect(!b);
}

test "grow park: a cancelled parked ticket finishes without touching the released slot (H2)" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa, false);
    defer rig.deinit();
    var slots = try Slots.init(gpa, &rig.model, rig.settings(), 1, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{});
    defer s.destroy();
    const t = try admitGrow(s, long[0..6]);
    s.releaseGrow(t);
    _ = s.tick(); // parkGrows releases the only slot
    t.take();
    const parked = .{ t.parked, t.slot_released, t.rd == null };
    t.lock.unlock();
    try testing.expectEqual([3]bool{ true, true, true }, parked);
    try testing.expect(!slots.busy[0]);
    // another request takes the released slot and runs to completion
    const slot = try slots.pickIndex(long[0..9], &.{});
    try testing.expectEqual(@as(usize, 0), slot);
    // cancel the parked ticket: tick finishes it. Before the fix finish()
    // ran on the released slot (now the other request's): it appended the
    // parked fed slice, retired the slot and released it under the owner.
    t.cancel.store(true, .release);
    _ = s.tick();
    t.take();
    const done1 = .{ t.done, t.err };
    t.lock.unlock();
    try testing.expect(done1[0]);
    try testing.expectEqual(@as(?anyerror, error.ClientDisconnected), done1[1]);
    try testing.expect(slots.busy[0]); // still owned by the second request
    gpa.destroy(t);
    try testing.expectEqual(@as(usize, 0), slots.sessions[0].?.history.items.len);
    slots.release(slot);
    // the slot serves a fresh request correctly
    const s2 = s;
    try s2.start();
    var one = [_]Client{.{ .prompt = long[0..9], .max = 4 }};
    defer one[0].got.deinit(gpa);
    try runAll(s2, &rig.model, &one);
    try testing.expectEqual(@as(?anyerror, null), one[0].err);
    const want = try alone(gpa, &rig, &one[0]);
    defer gpa.free(want);
    try testing.expectEqualSlices(u32, want, one[0].got.items);
    for (slots.busy) |b| try testing.expect(!b);
}

test "grow park: a stop with a parked ticket whose tool still runs leaves the slot's new owner untouched (H2)" {
    const shutdown = @import("../../../operating_systems/shutdown.zig");
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa, false);
    defer rig.deinit();
    var slots = try Slots.init(gpa, &rig.model, rig.settings(), 1, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{});
    defer s.destroy();
    defer shutdown.reset();
    const t = try admitGrow(s, long[0..6]);
    _ = s.tick(); // prefill what arrived: fed > start, so a stray finish would append it
    try testing.expect(t.fed > t.start);
    s.releaseGrow(t); // the tool runs on (no want_back)
    _ = s.tick(); // parkGrows keeps the fed prefix in the slot's history, releases it
    try testing.expect(!slots.busy[0]);
    const slot = try slots.pickIndex(long[0..9], &.{}); // another request owns it now
    const hist = slots.sessions[slot].?.history.items.len;
    shutdown.request();
    _ = s.tick(); // a stop cancels every active ticket: the parked one only retires
    t.take();
    const after = .{ t.done, t.err };
    t.lock.unlock();
    try testing.expect(after[0]);
    try testing.expectEqual(@as(?anyerror, error.ClientDisconnected), after[1]);
    try testing.expect(slots.busy[slot]); // still the owner's
    try testing.expectEqual(hist, slots.sessions[slot].?.history.items.len); // no fed slice appended
    gpa.destroy(t);
    slots.release(slot);
}

test "grow unpark: a non-AllBusy pickIndex error ends the ticket, no spin (M1)" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa, false);
    defer rig.deinit();
    var slots = try Slots.init(gpa, &rig.model, rig.settings(), 1, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{});
    defer s.destroy();
    const t = try admitGrow(s, long[0..6]);
    s.releaseGrow(t);
    _ = s.tick(); // parkGrows releases the only slot
    t.take();
    const parked = .{ t.parked, t.slot_released };
    t.lock.unlock();
    try testing.expectEqual([2]bool{ true, true }, parked);
    // want back, with an empty prompt: pickIndex returns EmptyPrompt (not AllBusy)
    t.take();
    t.want_back = true;
    // empty prompt: pickIndex returns EmptyPrompt (not AllBusy). The tick's
    // retire frees owned/grow, so there is no restore to do afterwards.
    t.prompt = &.{};
    t.lock.unlock();
    _ = s.tick();
    // the tick above already ran unparkGrows: before the fix it looped back
    // (i += 1) and the ticket stayed parked forever; after the fix it is done
    t.take();
    const after = .{ t.done, t.err };
    t.lock.unlock();
    try testing.expect(after[0]);
    try testing.expectEqual(@as(?anyerror, error.EmptyPrompt), after[1]);
    try testing.expect(!slots.busy[0]);
    gpa.destroy(t);
    // a later request completes on the slot
    try s.start();
    var one = [_]Client{.{ .prompt = long[0..9], .max = 4 }};
    defer one[0].got.deinit(gpa);
    try runAll(s, &rig.model, &one);
    try testing.expectEqual(@as(?anyerror, null), one[0].err);
    const want = try alone(gpa, &rig, &one[0]);
    defer gpa.free(want);
    try testing.expectEqualSlices(u32, want, one[0].got.items);
    for (slots.busy) |b| try testing.expect(!b);
}

test "grow unpark: a cancelled ticket that asked back retires, never re-admitted onto a free slot" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa, false);
    defer rig.deinit();
    var slots = try Slots.init(gpa, &rig.model, rig.settings(), 1, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{});
    defer s.destroy();
    const t = try admitGrow(s, long[0..6]);
    s.releaseGrow(t);
    _ = s.tick(); // parkGrows releases the only slot
    try testing.expect(!slots.busy[0]);
    // another conversation runs on the free slot and stays cached there
    try s.start();
    var one = [_]Client{.{ .prompt = long[20..29], .max = 4 }};
    defer one[0].got.deinit(gpa);
    try runAll(s, &rig.model, &one);
    try testing.expectEqual(@as(?anyerror, null), one[0].err);
    s.hold.store(true, .release); // ticks below are direct
    defer s.hold.store(false, .release); // (before destroy: the loop retires leftovers)
    s.pause(); // wait out a tick already running
    s.unpause();
    const kept = slots.sessions[0].?.history.items.len;
    try testing.expect(kept > 0);
    // cancelGrow on a truly parked ticket: want_back and cancel
    t.take();
    t.want_back = true;
    t.lock.unlock();
    t.cancel.store(true, .release);
    _ = s.tick();
    t.take();
    const after = .{ t.done, t.err };
    t.lock.unlock();
    try testing.expect(after[0]);
    try testing.expectEqual(@as(?anyerror, error.ClientDisconnected), after[1]);
    try testing.expect(!slots.busy[0]);
    // before: unparkGrows re-admitted it (reuse cut the cached history) to finish it
    try testing.expectEqual(kept, slots.sessions[0].?.history.items.len);
    gpa.destroy(t);
}

/// A drafter that only counts the prefixes it is told (spec.Drafter.prompt).
const PromptProbe = struct {
    calls: usize = 0,
    last_len: usize = 0,
    fn drafter(p: *PromptProbe) @import("../../speculative_decoding/spec.zig").Drafter {
        return .{ .ctx = p, .propose = propose, .prompt = prompt };
    }
    fn propose(_: *anyopaque, _: []const u32, _: []u32) usize {
        return 0;
    }
    pub fn prompt(ctx: *anyopaque, prefix: []const u32, _: bool) void {
        const p: *PromptProbe = @ptrCast(@alignCast(ctx));
        p.calls += 1;
        p.last_len = prefix.len;
    }
};

test "grow unpark: the slot's drafters see the reused prefix, as at admission" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa, false);
    defer rig.deinit();
    var probe: PromptProbe = .{};
    var set = rig.settings();
    set.speculative = .{ .drafter = probe.drafter(), .max_draft = 3 };
    var slots = try Slots.init(gpa, &rig.model, set, 1, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{});
    defer s.destroy();
    const t = try admitGrow(s, long[0..6]);
    try testing.expectEqual(@as(usize, 1), probe.calls); // begin told them
    _ = s.tick(); // prefill what arrived
    s.releaseGrow(t);
    _ = s.tick(); // parkGrows releases the slot
    t.take();
    t.want_back = true; // reacquireGrow's ask, without its wait
    t.lock.unlock();
    _ = s.tick(); // unparkGrows: beginParked on the free slot
    t.take();
    const back = !t.parked and !t.slot_released;
    t.lock.unlock();
    try testing.expect(back);
    try testing.expectEqual(@as(usize, 2), probe.calls); // before: 1, beginParked skipped them
    try testing.expectEqual(t.start, probe.last_len);
    t.cancel.store(true, .release);
    _ = s.tick();
    t.take();
    const finished = t.done;
    t.lock.unlock();
    try testing.expect(finished);
    gpa.destroy(t);
    try testing.expect(!slots.busy[0]);
}

test "grow park: device kept sel long state is dropped on park (Low)" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa, true);
    defer rig.deinit();
    var slots = try Slots.init(gpa, &rig.model, rig.settings(), 1, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{});
    defer s.destroy();
    const t = try admitGrow(s, long[0..6]);
    const dev = rig.dev.?;
    const st = &s.sessionOf(t.slot).st;
    // Seed the dev's kept prefill state owned by this slot's State, plus a
    // long grant on its mirror, as a cut-short GPU prefill would leave them.
    const PfAttn = @import("../../attention/sparse/pf_attn.zig").PfAttn;
    const PfSel = @import("../../attention/sparse/pf_sel.zig").PfSel;
    const attn_dev = @import("../../attention/sparse/attn_dev.zig");
    const pfa = try gpa.create(PfAttn);
    pfa.* = .{ .gpa = gpa, .gpu = rig.gpu.?, .lix = &.{}, .kv = &.{}, .have = &.{}, .held = &.{}, .slots = 0, .cap = 0, .n_cap = 0, .nh = 0, .nkv = 0, .hd = 0, .gsz = 0, .rot = 0, .eps = 0, .kb = 0, .owner = st };
    dev.pfa = pfa;
    const pfs = try gpa.create(PfSel);
    pfs.* = .{ .gpa = gpa, .gpu = rig.gpu.?, .lix = &.{}, .keys = &.{}, .have = &.{}, .last = &.{}, .cap = 0, .n_cap = 0, .tb = 0, .ih = 0, .D = 0, .gsz = 0, .kb = 0, .owner = st };
    dev.pfs = pfs;
    const ad = try attn_dev.AttnDev.forModel(gpa, rig.gpu.?, &rig.model.cfg, rig.model.layers);
    dev.ad = ad;
    ad.st = st;
    // direct seed (setLong is private): the global total too, as setLong would,
    // or releaseLong's subtraction wraps long_total for every later test
    const total0 = attn_dev.AttnDev.long_total.load(.monotonic);
    _ = attn_dev.AttnDev.long_total.fetchAdd(12345, .monotonic);
    ad.long_held = 12345;
    // park: the cleanups finish() does on a normal release must happen here too
    s.releaseGrow(t);
    _ = s.tick();
    try testing.expect(dev.pfa == null);
    try testing.expect(dev.pfs == null);
    try testing.expectEqual(@as(usize, 0), ad.long_held);
    try testing.expectEqual(total0, attn_dev.AttnDev.long_total.load(.monotonic)); // balanced
    try testing.expect(!slots.busy[0]);
    // a new request on the slot is correct
    try s.start();
    var one = [_]Client{.{ .prompt = long[0..9], .max = 4 }};
    defer one[0].got.deinit(gpa);
    try runAll(s, &rig.model, &one);
    try testing.expectEqual(@as(?anyerror, null), one[0].err);
    const want = try alone(gpa, &rig, &one[0]);
    defer gpa.free(want);
    try testing.expectEqualSlices(u32, want, one[0].got.items);
    for (slots.busy) |bb| try testing.expect(!bb);
    // cancel the parked ticket so destroy frees it cleanly (it is done now)
    t.take();
    t.lock.unlock();
    // t is still parked in active; a final tick with cancel retires it (H2 path)
    t.cancel.store(true, .release);
    _ = s.tick();
    gpa.destroy(t);
}
