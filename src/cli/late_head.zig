//! `mtp: auto` whose head found no room on the card at startup (serve.zig autoFits) joins
//! later: once a restart would take it, its RAM part loads on a helper thread beside
//! requests, its VRAM part on the scheduler's thread between them, and every request after
//! that drafts with it. ZINC_MTP_LATE=0: the start decides alone.
const std = @import("std");
const libc = @import("../sys/pc.zig").c;
const engine = @import("../engine/model.zig");
const hal = @import("../gpu/hal.zig");
const mem = @import("../mem/mem.zig");
const bpe = @import("../tok/bpe.zig");
const load = @import("load.zig");
const placement = engine.placement;
const xadapt = engine.xadapt;
const Mtp = @import("gen.zig").Mtp;
const Idle = @import("../gov/idle.zig").Idle;
const Scheduler = @import("../server/scheduler.zig").Scheduler;
const nowMs = @import("../gov/governor.zig").nowMs;

const poll_ms = 1_000;
const calm_ms = 5_000; // the room must have been there this long
const hold_ms = 60_000; // loaded, but no room after all: its RAM goes back after this
const retry_ms = 600_000; // after a failure, doubled each time
const max_fails = 3;

/// When to look, and whether the room has lasted.
pub const Watch = struct {
    since: ?u64 = null, // there has been room since
    next: u64 = 0,
    fails: u6 = 0,

    fn due(w: *Watch, now: u64) bool {
        if (now < w.next) return false;
        w.next = now + poll_ms;
        return true;
    }

    fn lasted(w: *Watch, now: u64, room: bool) bool {
        if (!room) w.since = null else if (w.since == null) w.since = now;
        return if (w.since) |t| now - t >= calm_ms else false;
    }

    fn rest(w: *Watch, now: u64) void {
        w.since = null;
        w.next = now + retry_ms;
    }

    /// False: no more tries.
    fn failed(w: *Watch, now: u64) bool {
        w.since = null;
        w.next = now + (@as(u64, retry_ms) << w.fails);
        w.fails += 1;
        return w.fails < max_fails;
    }
};

/// The plan a restart would make now if it takes the head with its experts: `free` VRAM and
/// what zn holds, at most `cap`. null: no room, or only out of the mirror's planned share.
pub fn planNow(z: placement.Sizes, free: u64, held: u64, cap: u64, w: placement.Want, cur: placement.Plan) ?placement.Plan {
    var o = w;
    o.mtp = true;
    o.mtp_auto = true;
    const p = placement.plan(z, @min(free +| held, cap), null, o);
    return if (p.mtp_x and p.attn_bytes >= cur.attn_bytes) p else null;
}

pub const Late = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    model: *const engine.Model,
    pool: *engine.Pool,
    gpu: *engine.Gpu,
    tok: *const bpe.Tokenizer,
    path: []const u8,
    head: *Mtp, // serve's: empty until it loads here
    idle: *const Idle,
    keep_lookup: bool,
    sizes: placement.Sizes,
    ram_spare: u64 = 3 << 30, // RAM left once its rows are in
    // tests swap these
    clock: *const fn () u64 = nowMs,
    room: *const fn (*const Late) ?placement.Plan = roomNow,
    grant: *const fn (u64) bool = xadapt.mtpGrant,
    // the scheduler's thread only
    state: enum { watch, loading, loaded, joined, off } = .watch,
    w: Watch = .{},
    loaded_at: u64 = 0,
    // the helper
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),
    err: ?anyerror = null, // read once `done`
    cancel: std.atomic.Value(bool) = .init(false),

    /// Whether this machine drafts with a head on the card at all (serve.zig autoFits), and
    /// nothing asks for it elsewhere.
    pub fn wanted() bool {
        if (hal.api != .cuda or hal.hip or engine.ram_budget.current != null) return false; // (--ram: its rows are in no budget)
        if (libc.getenv("ZINC_MTP_LATE")) |v| if (std.mem.eql(u8, std.mem.span(v), "0")) return false;
        for ([_][*:0]const u8{ "ZINC_MTP_XHOST", "ZINC_MTP_HOST", "ZINC_MTP_BF16" }) |k| if (libc.getenv(k) != null) return false;
        return true;
    }

    pub fn job(l: *Late) Scheduler.IdleJob {
        return .{ .ctx = l, .f = poll };
    }

    /// After the scheduler, before the head goes.
    pub fn deinit(l: *Late) void {
        l.cancel.store(true, .release);
        if (l.thread) |t| t.join();
        l.thread = null;
    }

    fn poll(ctx: *anyopaque, s: *Scheduler) bool {
        const l: *Late = @ptrCast(@alignCast(ctx));
        const now = l.clock();
        switch (l.state) {
            .joined, .off => return false,
            .loading => {
                if (!l.done.load(.acquire)) return false;
                l.thread.?.join();
                l.thread = null;
                if (l.err) |e| {
                    l.fail(now, @errorName(e));
                    return false;
                }
                l.state = .loaded;
                l.loaded_at = now;
                l.w.next = 0;
            },
            else => {},
        }
        if (!l.w.due(now)) return false;
        // idle or paused: that VRAM was given back on purpose
        const room = l.idle.state.load(.acquire) == .active and l.room(l) != null;
        if (l.state == .loaded) {
            if (room and l.join(s, now)) return true;
            if (now - l.loaded_at < hold_ms) return false; // (the cache could not give its part back, too)
            l.unload();
            l.w.rest(now);
            l.state = .watch;
            return true;
        }
        if (l.w.lasted(now, room) and l.ramFits()) l.start(now);
        return false;
    }

    fn roomNow(l: *const Late) ?placement.Plan {
        if (hal.ctxDead() or @import("gpu_opt.zig").pending.missing > 0) return null; // (the trunk's rest goes first)
        const a = xadapt.active orelse return null;
        const m = hal.Backend.memInfo() orelse return null;
        return planNow(l.sizes, m.free, mem.vramHeld(), a.cap.load(.monotonic), placement.want.fromEnv(), placement.current orelse return null);
    }

    /// Its experts stay in RAM twice (the CPU's rows and the card's), its other rows once.
    fn ramFits(l: *const Late) bool {
        return load.availableRam(l.io) >= 2 * l.sizes.mtp_experts + l.sizes.mtp_dense + l.ram_spare;
    }

    fn start(l: *Late, now: u64) void {
        l.done.store(false, .monotonic);
        l.err = null;
        l.thread = std.Thread.spawn(.{}, loadRam, .{l}) catch |e| return l.fail(now, @errorName(e));
        l.state = .loading;
    }

    /// The helper: no pool and no GPU, those are the requests'.
    fn loadRam(l: *Late) void {
        _ = @import("../gov/prio.zig").set(.helper);
        l.head.loadHost(l.io, l.gpa, l.model, null, l.path, l.tok, true, &l.cancel) catch |e| {
            l.err = e;
        };
        l.done.store(true, .release);
    }

    /// On the scheduler's thread with nothing running; the governor kept out meanwhile.
    fn join(l: *Late, s: *Scheduler, now: u64) bool {
        if (s.slots.hook) |h| h.enter(h.ctx);
        defer if (s.slots.hook) |h| h.leave(h.ctx);
        const p = l.room(l) orelse return false; // (the governor may have moved it)
        const cur = if (placement.current) |*c| c else return false;
        // the matrices' upload keeps 512 MiB and the operator's keep free (Mtp.useGpu)
        const dense = p.mtp_bytes - l.sizes.mtp_experts + (512 << 20) + placement.keepBytes();
        xadapt.claimStep();
        if (!l.grant(@max(p.mtp_bytes, dense -| xadapt.keepFor()))) return false;
        cur.mtp_bytes = p.mtp_bytes;
        cur.mtp_cap = p.mtp_cap;
        cur.mtp_x = true;
        l.finish(s) catch |e| {
            cur.mtp_bytes = 0;
            cur.mtp_cap = 0;
            cur.mtp_x = false;
            l.fail(now, @errorName(e));
            return true;
        };
        placement.want.mtp = true;
        l.state = .joined;
        if (!@import("builtin").is_test) std.debug.print("zn: the MTP head joined: the card has room for it now ({d} MB); replies draft with it from here\n", .{mem.vram.getPtrConst(.mtp).get() >> 20});
        return true;
    }

    fn finish(l: *Late, s: *Scheduler) !void {
        l.head.head.?.setPool(l.pool);
        const o = try l.head.attach(l.gpa, l.gpu, 0);
        if (!l.head.head.?.expertsHeld()) return error.ExpertsDidNotFit; // on the CPU they cost more than drafts give
        try s.joinHead(&l.head.head.?, o, l.keep_lookup);
    }

    fn unload(l: *Late) void {
        if (l.head.head) |*h| h.giveExperts();
        l.head.deinit(l.gpa);
        l.head.* = .{};
    }

    fn fail(l: *Late, now: u64, why: []const u8) void {
        l.unload();
        l.state = if (l.w.failed(now)) .watch else .off;
        if (!@import("builtin").is_test) std.debug.print("zn: the MTP head could not join ({s}){s}\n", .{ why, if (l.state == .off) "; no more tries" else "" });
    }
};

const testing = std.testing;
const MiB = 1 << 20;

test "late head: joins where a restart would take it, not at the mirror's cost" {
    const z = placement.qwen4;
    const w: placement.Want = .{ .ctx = 32768 };
    const cur = placement.plan(z, 3700 * MiB, null, .{ .ctx = 32768, .mtp = true, .mtp_auto = true });
    try testing.expect(!cur.mtp_x and cur.mtp_bytes == 0);
    try testing.expect(planNow(z, 700 * MiB, 3000 * MiB, std.math.maxInt(u64), w, cur) == null); // as at the start
    const p = planNow(z, 2700 * MiB, 3000 * MiB, std.math.maxInt(u64), w, cur) orelse return error.TestUnexpectedResult;
    try testing.expect(p.mtp_x and p.mtp_bytes > z.mtp_experts and p.attn_bytes >= cur.attn_bytes);
    try testing.expect(planNow(z, 2700 * MiB, 3000 * MiB, 3700 * MiB, w, cur) == null); // the admin's cap
    var keep = w;
    keep.keep = 2000 * MiB; // the operator's room for other programs
    try testing.expect(planNow(z, 2700 * MiB, 3000 * MiB, std.math.maxInt(u64), keep, cur) == null);
    var wide = cur;
    wide.attn_bytes = p.attn_bytes + 1;
    try testing.expect(planNow(z, 2700 * MiB, 3000 * MiB, std.math.maxInt(u64), w, wide) == null);
}

test "late head: the room must last, a failure waits longer each time, then no more" {
    var w: Watch = .{};
    try testing.expect(w.due(10) and !w.due(10 + poll_ms - 1) and w.due(10 + poll_ms));
    try testing.expect(!w.lasted(0, true) and !w.lasted(calm_ms - 1, true) and w.lasted(calm_ms, true));
    try testing.expect(!w.lasted(calm_ms + 1, false) and !w.lasted(calm_ms + 2, true)); // it went: from the start
    try testing.expect(w.failed(0) and !w.due(retry_ms - 1) and w.due(retry_ms));
    try testing.expect(w.failed(0) and !w.due(2 * retry_ms - 1) and w.due(2 * retry_ms));
    try testing.expect(!w.failed(0));
}

/// A host-only Late over a head file; time and room as the test sets them.
const Fake = struct {
    var ms: u64 = 0;
    var free = false;

    var slots: @import("../server/slots.zig").Slots = undefined; // no hook: all a refused join reads
    var sched: Scheduler = undefined;

    fn clock() u64 {
        return ms;
    }
    fn room(_: *const Late) ?placement.Plan {
        return if (free) std.mem.zeroes(placement.Plan) else null;
    }
    fn tick(l: *Late, by: u64) void {
        ms += by;
        _ = Late.poll(l, &sched);
        while (l.state == .loading and !l.done.load(.acquire)) std.Thread.yield() catch {};
    }
};

test "late head: loads beside requests once the room lasted, lets go when it leaves, undoes a failure" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var ckpt = engine.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(gpa, &ckpt, engine.testdata.config);
    defer model.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "mtp.safetensors", .data = try @import("../engine/mtp.zig").tinyMtpFile(arena.allocator(), model.cfg) });
    const path = try tmp.dir.realPathFileAlloc(testing.io, "mtp.safetensors", arena.allocator());
    var head: Mtp = .{};
    defer head.deinit(gpa);
    var idle: Idle = .{};
    var l: Late = .{ .io = testing.io, .gpa = gpa, .model = &model, .pool = undefined, .gpu = undefined, .tok = undefined, .path = path, .head = &head, .idle = &idle, .keep_lookup = false, .sizes = std.mem.zeroes(placement.Sizes), .clock = Fake.clock, .room = Fake.room, .ram_spare = 0 };
    defer l.deinit();
    const plan0 = placement.current;
    defer placement.current = plan0;
    placement.current = null;
    Fake.slots.hook = null;
    Fake.sched.slots = &Fake.slots;
    Fake.ms = 1;
    Fake.free = false;
    Fake.tick(&l, 0);
    try testing.expect(l.state == .watch and l.w.since == null);
    Fake.free = true;
    Fake.tick(&l, poll_ms);
    Fake.tick(&l, calm_ms - 1);
    try testing.expect(l.state == .watch);
    idle.state.store(.idle, .release); // given back on purpose: not ours to take
    Fake.tick(&l, poll_ms);
    try testing.expect(l.state == .watch and l.w.since == null);
    idle.state.store(.active, .release);
    Fake.tick(&l, poll_ms);
    Fake.tick(&l, calm_ms);
    try testing.expect(l.state == .loading and l.err == null);
    Fake.free = false;
    Fake.tick(&l, poll_ms);
    try testing.expect(l.state == .loaded and head.head != null and head.drafter == null);
    Fake.tick(&l, hold_ms);
    try testing.expect(l.state == .watch and head.head == null and l.w.fails == 0);

    // room to see, but it cannot be taken (no plan here): the RAM goes back too
    Fake.free = true;
    Fake.tick(&l, retry_ms);
    Fake.tick(&l, calm_ms);
    Fake.tick(&l, poll_ms);
    try testing.expect(l.state == .loaded);
    Fake.tick(&l, hold_ms);
    try testing.expect(l.state == .watch and head.head == null and l.w.fails == 0);

    l.path = "/nonexistent/mtp.safetensors";
    Fake.free = true;
    Fake.tick(&l, retry_ms);
    Fake.tick(&l, calm_ms);
    Fake.tick(&l, poll_ms);
    try testing.expect(l.state == .watch and l.w.fails == 1 and head.ckpt == null);
    Fake.tick(&l, retry_ms - 1);
    try testing.expect(l.w.since == null); // backs off

    l.path = path; // and a shutdown while it loads
    Fake.tick(&l, poll_ms);
    Fake.ms += calm_ms;
    _ = Late.poll(&l, &Fake.sched);
    try testing.expect(l.state == .loading);
}

test "late head on the GPU: a refused join is undone, the next one drafts between the same replies" {
    const gpa = testing.allocator;
    const kit = @import("../server/scheduler_test.zig");
    const devstep = engine.devstep;
    var w: @import("../engine/determinism_test.zig").Wide = undefined; // experts the card can hold
    try w.init();
    defer w.deinit();
    const gpu = engine.Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    if (hal.api != .cuda or hal.hip) return @import("../testkit.zig").skip("CUDA only", .{});
    if (gpu.freeVram() < 1536 * MiB) return @import("../testkit.zig").skip("gpu: needs 1.5 GiB of free VRAM", .{});
    _ = try engine.offload.upload(gpu, &w.model, .{ .reserve = 0 });
    const dev = try devstep.Dev.init(gpa, gpu, &w.model);
    defer dev.deinit();
    const attn = devstep.gpu_attn;
    defer devstep.gpu_attn = attn;
    devstep.gpu_attn = true;
    const plan0 = placement.current;
    const mtp0 = placement.want.mtp;
    defer placement.current = plan0;
    defer placement.want.mtp = mtp0;
    placement.current = .{ .vram = 4 << 30 }; // planned without the head

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "mtp.safetensors", .data = try @import("../engine/mtp.zig").tinyMtpFile(w.arena.allocator(), w.model.cfg) });
    const pool = try engine.Pool.create(gpa, testing.io, 2);
    defer pool.destroy();
    var head: Mtp = .{};
    defer head.deinit(gpa);
    const idle: Idle = .{};
    const T = struct {
        var ms: std.atomic.Value(u64) = .init(1);
        var step: std.atomic.Value(u64) = .init(poll_ms); // a poll's worth a look
        var open: std.atomic.Value(bool) = .init(false);
        fn clock() u64 {
            return ms.fetchAdd(step.load(.monotonic), .monotonic);
        }
        fn room(_: *const Late) ?placement.Plan {
            return if (open.load(.acquire)) .{ .mtp_x = true, .mtp_bytes = 64 * MiB, .mtp_cap = 4096 } else null;
        }
        fn grant(_: u64) bool {
            return true;
        }
        /// Wait for `state` (or a failure), read with the loop held off.
        fn until(s: *Scheduler, l: *Late, state: @FieldType(Late, "state"), fails: u6) !void {
            for (0..4000) |_| {
                s.pause();
                const yes = l.state == state and l.w.fails == fails;
                s.unpause();
                if (yes) return;
                std.Io.sleep(testing.io, .fromMilliseconds(5), .awake) catch {};
            }
            return error.TimedOut;
        }
    };
    var l: Late = .{ .io = testing.io, .gpa = gpa, .model = &w.model, .pool = pool, .gpu = gpu, .tok = undefined, .path = try tmp.dir.realPathFileAlloc(testing.io, "mtp.safetensors", w.arena.allocator()), .head = &head, .idle = &idle, .keep_lookup = false, .sizes = std.mem.zeroes(placement.Sizes), .clock = T.clock, .room = T.room, .grant = T.grant, .ram_spare = 0 };
    defer l.deinit();
    var slots = try @import("../server/slots.zig").Slots.init(gpa, &w.model, .{ .max_context = 4096, .gpu = gpu, .dev = dev, .prefill_chunk = 4, .lookup_depth = 8 }, 2, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 5 });
    defer s.destroy();
    s.idle_job = l.job();
    try s.start();
    var rep: [24]u32 = undefined;
    for (&rep, 0..) |*t, i| t.* = @intCast(10 + i % 6);
    var before = [_]kit.Client{.{ .prompt = &rep, .max = 16 }};
    defer before[0].got.deinit(gpa);
    try kit.runAll(s, &w.model, &before);
    try testing.expectEqual(@as(?anyerror, null), before[0].err);

    // its matrices fit, its experts are refused: everything it took goes back
    const held = mem.vram.getPtrConst(.mtp).get();
    hal.refuse_above = engine.mtp_x.gpuBytes(&w.model.cfg) - 1;
    defer hal.refuse_above = null;
    T.open.store(true, .release);
    try T.until(s, &l, .watch, 1);
    try testing.expectEqual(held, mem.vram.getPtrConst(.mtp).get());
    try testing.expect(placement.current.?.mtp_bytes == 0 and !placement.current.?.mtp_x and s.drafts.base == null);
    hal.refuse_above = null;
    T.step.store(retry_ms, .monotonic); // the wait after it, in one look
    try T.until(s, &l, .joined, 1);
    try testing.expect(head.head.?.dev != null and head.head.?.expertsHeld() and placement.current.?.mtp_x);
    try testing.expect(mem.vram.getPtrConst(.mtp).get() > held);

    const next = try std.mem.concat(gpa, u32, &.{ &rep, before[0].got.items, &.{ 11, 22, 33 } });
    defer gpa.free(next);
    const d0 = s.drafted;
    var after = [_]kit.Client{ .{ .prompt = next, .max = 30 }, .{ .prompt = kit.long[0..14], .max = 24 } };
    defer for (&after) |*c| c.got.deinit(gpa);
    try kit.runAll(s, &w.model, &after);
    for (&after) |*c| {
        try testing.expectEqual(@as(?anyerror, null), c.err);
        const want = try kit.aloneOn(gpa, &w.model, gpu, dev, c);
        defer gpa.free(want);
        try testing.expectEqualSlices(u32, want, c.got.items);
    }
    try testing.expect(s.drafted > d0 and head.head.?.expertsHeld());
}
