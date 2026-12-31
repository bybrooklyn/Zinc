//! Tests of devstep.zig.
const std = @import("std");
const Gpu = @import("../../hardware/gpu.zig").Gpu;
const State = @import("../../models/qwen4/state.zig").State;
const placement = @import("../../memory_planner/placement.zig");
const State_module = @import("../../models/qwen4/state.zig");
const devstep = @import("devstep.zig");
const Ptr = devstep.Ptr;
const Dev = devstep.Dev;
const plannedMb = devstep.plannedMb;

test "Dev defaults: undefined fields are zero or null, not garbage" {
    const t = std.testing;
    const d: Dev = .{};
    try t.expectEqual(@as(usize, 0), d.cap);
    try t.expectEqual(@as(usize, 0), d.scr_cap);
    try t.expectEqual(@as(u64, 0), d.bias_swaps);
    try t.expectEqual(@as(u64, 0), d.ple_steps);
    try t.expectEqual(@as(usize, 0), d.bank);
    try t.expectEqual(@as(u32, 0), d.step_id);
    try t.expect(d.fuse_hc);
    try t.expectEqual(@as(usize, 0), d.host_xl.len);
    try t.expectEqual(@as(usize, 0), d.host_ple.len);
    try t.expectEqual(@as(Ptr, 0), d.scr);
    try t.expectEqual(@as(Ptr, 0), d.hid_norm);
    try t.expectEqual(@as(Ptr, 0), d.logits_dst);
    try t.expectEqual(@as(Ptr, 0), d.am_part);
    try t.expectEqual(@as(Ptr, 0), d.c_raw);
    try t.expectEqual(@as(Ptr, 0), d.pf.streams);
    try t.expectEqual(@as(usize, 0), d.pf.cap);
    try t.expect(d.ad == null);
    try t.expect(d.ad_cap == null);
    try t.expect(d.xc == null);
    try t.expect(d.xpf == null);
    try t.expect(d.pfa == null);
    try t.expect(d.pfs == null);
    try t.expect(d.vf == null);
    try t.expect(d.dfr == null);
    try t.expect(d.qd == null);
    try t.expect(d.xr == null);
    try t.expect(d.ple_state == null);
    try t.expect(d.k_ple == null);
    try t.expect(d.k_argmax == null);
    try t.expect(d.kn == null);
    try t.expect(d.owned.items.len == 0);
    try t.expect(d.pinned[0].host_ptr == null);
    try t.expect(!d.gdn_on_dev);
    try t.expect(!d.want_streams);
    try t.expect(!d.greedy_step);
}

test "plan and planned() agree on what is built (min_slots, 256 MB steps)" {
    const t = std.testing;
    const MiB: u64 = 1 << 20;
    const slot: u64 = 1_359_872;
    const per = slot * 256;
    // generous free VRAM: the built cache is the plan's, slots >= min_slots
    {
        const p = placement.plan(placement.qwen4, 4400 * MiB, null, .{ .ctx = 32768 });
        const built = plannedMb(p, 4400 * MiB, p.xres_layers, per, slot, 40);
        try t.expectEqual(p.xcache_mb, built);
        if (built > 0) try t.expect(built * MiB / slot / (40 - p.xres_layers) >= placement.min_slots);
    }
    // tight now (desktop grew): built is the plan shrunk to whole 256 MB steps, or 0
    // below min_slots - never a 1-7 slot cache (that is xadapt's adaptive path alone)
    {
        const p = placement.plan(placement.qwen4, 4400 * MiB, null, .{ .ctx = 32768 });
        for ([_]u64{ 3000 * MiB, 3500 * MiB, 4000 * MiB }) |free| {
            const built = plannedMb(p, free, p.xres_layers, per, slot, 40);
            try t.expect(built == 0 or built % 256 == 0);
            try t.expect(built <= p.xcache_mb);
            if (built > 0) try t.expect(built * MiB / slot / (40 - p.xres_layers) >= placement.min_slots);
        }
    }
    // the adaptive plan (1-7 slots) is never what devstep builds: planned() zeroes it
    {
        const pa = placement.plan(placement.qwen4, 4250 * MiB, null, .{ .ctx = 32768, .adaptive = true });
        try t.expect(pa.xcache_slots >= 1 and pa.xcache_slots < placement.min_slots);
        try t.expectEqual(@as(u64, 0), plannedMb(pa, 4250 * MiB, pa.xres_layers, per, slot, 40));
    }
}

test "warps64 covers every 64-group: one warp per group, 8 warps a block" {
    const t = std.testing;
    // the kernels guard on g*64 >= n, so the grid must reach the last group
    // (and at least one block): (n/64 + 7)/8 missed n < 64 entirely (0 blocks)
    // and sizes just past a multiple of 512.
    for ([_]usize{ 0, 1, 63, 64, 65, 511, 512, 513, 1024, 4096 }) |n| {
        const g = Dev.warps64(n);
        const groups = (n + 63) / 64;
        try t.expectEqual(@as(u32, 1), g[1]);
        try t.expectEqual(@as(u32, 1), g[2]);
        try t.expectEqual(@as(u32, @intCast(@max(@as(usize, 1), (groups + 7) / 8))), g[0]);
        try t.expect(@as(usize, g[0]) * 8 >= groups);
    }
    try t.expectEqual(@as(u32, 1), Dev.warps64(64)[0]);
    try t.expectEqual(@as(u32, 1), Dev.warps64(512)[0]);
    try t.expectEqual(@as(u32, 2), Dev.warps64(513)[0]);
    try t.expectEqual(@as(u32, 8), Dev.warps64(4096)[0]);
}

test "grid and off: element launches and byte offsets agree" {
    const t = std.testing;
    // grid(n): one 256-thread block per 256 elements (0 elements: no blocks;
    // every caller launches with n > 0)
    try t.expectEqual([3]u32{ 0, 1, 1 }, Dev.grid(0));
    try t.expectEqual([3]u32{ 1, 1, 1 }, Dev.grid(1));
    try t.expectEqual([3]u32{ 1, 1, 1 }, Dev.grid(256));
    try t.expectEqual([3]u32{ 2, 1, 1 }, Dev.grid(257));
    try t.expectEqual([3]u32{ 16, 1, 1 }, Dev.grid(4096));
    // off(p, f floats) is p + 4f bytes: the packed-buffer arithmetic init relies on
    try t.expectEqual(@as(Ptr, 1000), Dev.off(1000, 0));
    try t.expectEqual(@as(Ptr, 1004), Dev.off(1000, 1));
    try t.expectEqual(@as(Ptr, 1000 + 4 * 37), Dev.off(1000, 37));
    try t.expectEqual(Dev.off(Dev.off(64, 10), 5), Dev.off(64, 15));
}

test "scratchLen rounds tokens up to whole 64-chunks per head" {
    const t = std.testing;
    const per = 2 * 128 + 1;
    try t.expectEqual(@as(usize, 0), Dev.scratchLen(4, 0));
    try t.expectEqual(@as(usize, 0), Dev.scratchLen(0, 100));
    try t.expectEqual(@as(usize, 4 * 64 * per), Dev.scratchLen(4, 1));
    try t.expectEqual(@as(usize, 4 * 64 * per), Dev.scratchLen(4, 64));
    try t.expectEqual(@as(usize, 4 * 128 * per), Dev.scratchLen(4, 65));
    try t.expectEqual(@as(usize, 4 * 128 * per), Dev.scratchLen(4, 128));
    try t.expectEqual(@as(usize, 1 * 192 * per), Dev.scratchLen(1, 129));
    // monotone in n, and a multiple of the per-chunk row
    var prev: usize = 0;
    for (0..300) |n| {
        const s = Dev.scratchLen(3, n);
        try t.expect(s >= prev);
        try t.expectEqual(@as(usize, 0), s % (64 * per));
        prev = s;
    }
}

test "plannedMb edges: no free VRAM, every layer resident, zero slot" {
    const t = std.testing;
    const MiB: u64 = 1 << 20;
    var p = placement.plan(placement.qwen4, 4400 * MiB, null, .{ .ctx = 32768 });
    p.xcache_mb = 1024;
    p.keep = 0;
    p.attn_bytes = 0;
    // nothing free (keep eats it all): saturating subtraction, no wraparound to a huge cache
    try t.expectEqual(@as(u64, 0), plannedMb(p, 0, 0, 0, 1_359_872, 40));
    try t.expectEqual(@as(u64, 0), plannedMb(p, 100 * MiB, 0, 0, 1_359_872, 40));
    // every layer resident: no layers left for slots, so no slot cache
    try t.expectEqual(@as(u64, 0), plannedMb(p, 4400 * MiB, 40, 0, 1_359_872, 40));
    try t.expectEqual(@as(u64, 0), plannedMb(p, 4400 * MiB, 41, 0, 1_359_872, 40));
    // no layers at all: nres (0) >= layers (0), so the resident check fires first
    try t.expectEqual(@as(u64, 0), plannedMb(p, 4400 * MiB, 0, 0, 1_359_872, 0));
    // exactly at the min_slots floor for the remaining layers: kept; one MB step below: 0
    const slot: u64 = 1_359_872;
    const floor_mb = (placement.min_slots * slot * 39 + MiB - 1) / MiB;
    const mb256 = (floor_mb + 255) / 256 * 256;
    p.xcache_mb = mb256;
    // free must cover keep (headroom 700 MiB here) plus the plan's mb
    try t.expectEqual(mb256, plannedMb(p, 4400 * MiB, 1, 0, slot, 40));
    p.xcache_mb = mb256 - 256;
    try t.expectEqual(@as(u64, 0), plannedMb(p, 4400 * MiB, 1, 0, slot, 40));
}

const fakeState = struct {
    pub fn make(a: std.mem.Allocator, layers: []State_module.LayerState) !State {
        const e: []f32 = &.{};
        const eu: []u32 = &.{};
        return .{
            .allocator = a,
            .arena = std.heap.ArenaAllocator.init(a),
            .inv_freq = e,
            .layers = layers,
            .streams = e,
            .logits = e,
            .x = e,
            .y = e,
            .inj = e,
            .hc_normed = e,
            .hc_rank = e,
            .hc_gate = e,
            .cos = e,
            .sin = e,
            .cos2 = e,
            .sin2 = e,
            .gdn_raw = e,
            .gdn_qkv = e,
            .gdn_z = e,
            .gdn_a = e,
            .gdn_b = e,
            .gdn_o = e,
            .attn_qg = e,
            .attn_q = e,
            .attn_gate = e,
            .attn_k = e,
            .attn_v = e,
            .attn_out = e,
            .attn_w = e,
            .idx_qk = e,
            .idx_sel = eu,
            .moe_logits = e,
            .moe_sel = eu,
            .moe_w = e,
            .moe_gu = e,
            .moe_y = e,
            .moe_sg = e,
            .moe_su = e,
            .ple_emb = e,
            .ple_a = e,
            .ple_b = e,
        };
    }
};

test "pleIs: identity, copies sharing rings, and mismatches" {
    const t = std.testing;
    const a = t.allocator;
    const ring_a = try a.alloc(f32, 8);
    defer a.free(ring_a);
    const ring_b = try a.alloc(f32, 8);
    defer a.free(ring_b);
    const ring_c = try a.alloc(f32, 4);
    defer a.free(ring_c);
    const hist_a: []u32 = &.{};
    var la = [_]State_module.LayerState{ .{}, .{} };
    la[0].ple = .{ .hist = hist_a, .ring = ring_a };
    la[1].ple = .{ .hist = hist_a, .ring = ring_b };
    var sa = try fakeState.make(a, la[0..]);
    defer sa.arena.deinit();
    // a copy by value keeps the ring buffers: same state
    var lb = la;
    var sb = try fakeState.make(a, lb[0..]);
    defer sb.arena.deinit();
    // pleIs is a free function in Dev's scope: it reads only the two states
    try t.expect(Dev.pleIs(&sa, &sa));
    try t.expect(Dev.pleIs(&sa, &sb));
    try t.expect(Dev.pleIs(&sb, &sa));
    // different ring buffer: another state's rings, host current
    var lc = la;
    lc[1].ple.?.ring = ring_c;
    var sc = try fakeState.make(a, lc[0..]);
    defer sc.arena.deinit();
    try t.expect(!Dev.pleIs(&sa, &sc));
    try t.expect(!Dev.pleIs(&sc, &sa));
    // same pointer but a different length is not the same state
    var ld = la;
    ld[0].ple.?.ring = ring_a[0..4];
    var sd = try fakeState.make(a, ld[0..]);
    defer sd.arena.deinit();
    try t.expect(!Dev.pleIs(&sa, &sd));
    // no PLE anywhere: lengths match but nothing is shared -> false
    var le = [_]State_module.LayerState{ .{}, .{} };
    var se = try fakeState.make(a, le[0..]);
    defer se.arena.deinit();
    var lf = [_]State_module.LayerState{ .{}, .{} };
    var sf = try fakeState.make(a, lf[0..]);
    defer sf.arena.deinit();
    try t.expect(!Dev.pleIs(&se, &sf));
    // PLE on one side only
    try t.expect(!Dev.pleIs(&sa, &se));
    try t.expect(!Dev.pleIs(&se, &sa));
    // fewer layers
    const lg = la[0..1];
    var sg = try fakeState.make(a, lg);
    defer sg.arena.deinit();
    try t.expect(!Dev.pleIs(&sa, &sg));
    // zero layers on both sides
    var lh: [0]State_module.LayerState = .{};
    var sh = try fakeState.make(a, lh[0..]);
    defer sh.arena.deinit();
    var li2: [0]State_module.LayerState = .{};
    var si = try fakeState.make(a, li2[0..]);
    defer si.arena.deinit();
    try t.expect(!Dev.pleIs(&sh, &si));
}

test "pleInvalidate and plePullLayer guards (no GPU needed)" {
    const t = std.testing;
    const a = t.allocator;
    var gpu: Gpu = undefined;
    @memset(std.mem.asBytes(&gpu)[0..@sizeOf(Gpu)], 0);
    gpu.gpa = a;
    var d: Dev = .{};
    d.gpa = a;
    d.gpu = &gpu;
    const ring = try a.alloc(f32, 16);
    defer a.free(ring);
    const other_ring = try a.alloc(f32, 16);
    defer a.free(other_ring);
    var layers = [_]State_module.LayerState{.{}};
    layers[0].ple = .{ .hist = &.{}, .ring = ring };
    var st = try fakeState.make(a, layers[0..]);
    defer st.arena.deinit();
    var other_layers = [_]State_module.LayerState{.{}};
    other_layers[0].ple = .{ .hist = &.{}, .ring = other_ring };
    var other = try fakeState.make(a, other_layers[0..]);
    defer other.arena.deinit();
    // nothing resident: invalidate and layer pulls are no-ops
    d.pleInvalidate(&st);
    try t.expect(d.ple_state == null);
    try t.expect(!(try d.plePullLayer(&st, 0)));
    try d.plePull(&st);
    try d.plePushLayer(&st, 0);
    // claiming st (as a GPU PLE step would), then invalidate only for st
    d.ple_state = &st;
    d.pleInvalidate(&other);
    try t.expect(d.ple_state == &st);
    d.pleInvalidate(&st);
    try t.expect(d.ple_state == null);
    // claim again: a layer with no device ring does not pull
    d.ple_state = &st;
    try t.expect(!(try d.plePullLayer(&st, 0)));
    try t.expect(d.ple_state == &st);
    // a different state never pulls st's rings
    try t.expect(!(try d.plePullLayer(&other, 0)));
    try d.plePull(&other);
    try t.expect(d.ple_state == &st);
    // reset the claim so nothing here touches the (fake) GPU
    d.ple_state = null;
}

test "dropScratch and freeChunk: zeroed is a no-op, set pointers clear" {
    const t = std.testing;
    const a = t.allocator;
    var gpu: Gpu = undefined;
    @memset(std.mem.asBytes(&gpu)[0..@sizeOf(Gpu)], 0);
    gpu.gpa = a;
    var d: Dev = .{};
    d.gpa = a;
    d.gpu = &gpu;
    // nothing allocated: both are silent no-ops
    d.dropScratch();
    try t.expectEqual(@as(Ptr, 0), d.scr);
    try t.expectEqual(@as(usize, 0), d.scr_cap);
    d.freeChunk();
    try t.expectEqual(@as(usize, 0), d.cap);
    // stale-looking pointers clear to zero (freeDev is a no-op for a
    // pointer the backend never allocated: no GPU is touched here)
    d.scr = 0x1000;
    d.scr_cap = 99;
    d.dropScratch();
    try t.expectEqual(@as(Ptr, 0), d.scr);
    try t.expectEqual(@as(usize, 0), d.scr_cap);
    d.c_raw = 0x2000;
    d.cap = 7;
    d.freeChunk();
    try t.expectEqual(@as(Ptr, 0), d.c_raw);
    try t.expectEqual(@as(usize, 0), d.cap);
}

test "retire on a default Dev: flags set, nothing touched" {
    const t = std.testing;
    const a = t.allocator;
    var gpu: Gpu = undefined;
    @memset(std.mem.asBytes(&gpu)[0..@sizeOf(Gpu)], 0);
    gpu.gpa = a;
    gpu.mode = .direct;
    var d: Dev = .{};
    d.gpa = a;
    d.gpu = &gpu;
    d.retire();
    try t.expect(d.ad_failed);
    try t.expect(d.xpf_off);
    try t.expect(!gpu.graphs_on);
    try t.expect(d.ad == null);
    try t.expect(d.pfa == null);
    try t.expect(d.pfs == null);
    try t.expect(d.xpf == null);
    try t.expectEqual(@as(Ptr, 0), d.scr);
    try t.expectEqual(@as(usize, 0), d.cap);
    try t.expectEqual(@as(usize, 0), d.pf.cap);
}
