//! What streaming needs on the card, made at the start and given back at the end.
const std = @import("std");
const hal = @import("../../../hardware/hal.zig");
const xpf_wide = @import("../xpf_wide.zig");
pub const Gpu = @import("../../../hardware/gpu.zig").Gpu;
const bpx = @import("../../../experts/loading/bpx.zig");
pub const Stager = @import("../xpf_stage.zig").Stager;
pub const Seg = @import("../xpf_stage.zig").Seg;
const diag = @import("../../../hardware/diag.zig");
const xl = @import("../../../experts/loading/file/xlayout.zig");
const gpu_mix = @import("../../../hardware/nvidia/gpu_mix.zig");
const xpf = @import("../xpf.zig");
const B = xpf.B;
const Ptr = xpf.Ptr;
const TN = xpf.TN;
const max_ring = xpf.max_ring;
const rot_max = xpf.rot_max;
const reserve = xpf.reserve;
const carve_align = xpf.carve_align;
const measuredCost = xpf.measuredCost;
const Opts = xpf.Opts;
const Spans = xpf.Spans;
const Fmt = xpf.Fmt;
const fmt_base = xpf.fmt_base;
const fmtOf = xpf.fmtOf;
const fmtMix = xpf.fmtMix;
const perOf = xpf.perOf;
const XPf = xpf.XPf;
const refuseX = xpf.refuseX;
const refuse = xpf.refuse;
const gu4Resident = xpf.gu4Resident;
const layerEligibleAs = xpf.layerEligibleAs;
const mixEligible = xpf.mixEligible;
const backToBack = xpf.backToBack;
const tileStarts = xpf.tileStarts;
const mixSpans = xpf.mixSpans;
const fmtName = xpf.fmtName;
const spansOf = xpf.spansOf;
const Res = XPf.Res;

/// init with optional VRAM-resident layers (XCache.res) run directly without PCIe copies;
/// want_ring false allocates only work buffers for resident layers (short prompts).
pub fn initRes(gpa: std.mem.Allocator, gpu: *Gpu, io: ?std.Io, layers: []const ?bpx.Layer, E: usize, H: usize, I: usize, k: usize, cap: usize, o: Opts, res: ?Res, want_ring: bool) !?*XPf {
    XPf.short = false;
    if (E > xl.max_experts) return refuse("experts past the stack buffers");
    const P = cap * k;
    if (P == 0 or P > 65535 or H % 128 != 0 or I % 128 != 0) return refuse("chunk or expert shape out of range");
    const any_wide = for (layers) |l| {
        if (l) |ly| if (bpx.isWide(ly)) break true;
    } else false;
    // the streamer's formats: the first eligible layer's; layers in others stay on the CPU
    const q46 = o.q46 and !hal.vulkan(); // (Vulkan streams BP3/Q4 and the trellises)
    // (wide layers: CUDA's tensor cores, resident or streamed; streamed ones as the trellis mix, q46)
    const k_wide = if (any_wide and !hal.vulkan() and !hal.metal) try xpf_wide.load(gpu) else null;
    const wide_streams = k_wide != null and q46;
    const mixed = if (q46 or hal.vulkan()) fmtMix(layers, if (wide_streams) .{ .E = E, .H = H, .I = I } else null) else null;
    const fmt: Fmt = mixed orelse for (layers) |l| {
        if (layerEligibleAs(l, E, H, I, null, q46)) break fmtOf(l.?, q46).?;
    } else fmt_base;
    const base_fmt = std.meta.eql(fmt, fmt_base);
    if (!base_fmt and !(hal.vulkan() and mixed != null) and !(gpu.hasTc() and !@import("../../../hardware/gpu.zig").tc_off and gpu.mod80 != null))
        return refuse("Q4/Q6 experts need the sm_80 tensor-core kernels (this GPU has none)");
    const per = perOf(fmt, H, I);
    const eg = E - @as(usize, @intFromFloat(@round((o.cpu orelse 0) * @as(f32, @floatFromInt(E)))));
    if (eg == 0 and res == null) return refuse("every expert on the CPU (ZINC_XPF_CPU=1)");
    const pe = @max(1, @min(o.piece, @max(1, eg)));
    const ppl = if (eg > 0) (eg + pe - 1) / pe else 1;
    const slot_bytes = pe * (per[0] + per[1] + per[2] + per[3]);
    // (wide layers keep two work lists a chunk, one a half)
    const wmax = (P / TN + E) * @as(usize, if (any_wide) 2 else 1);
    const tab_words = 4 * wmax + 3 * P;
    const gu_b: usize = if (!XPf.no_alias_gu and 2 * I <= H) 0 else 8 * I;
    const act = P / k * (H + H / 16) + P * (gu_b + I + I / 16 + 4 * H) + 4 * tab_words + 4;
    const want_r = @min(2 * ppl, max_ring);
    // a ring of less than a layer leaves most copies outside the trunk: slower than the
    // CPU in the bench below 512 tokens
    const min_r = if (XPf.min_ring) |r| @max(1, r) else @max(2, @min(ppl, max_ring));
    const x = try gpa.create(XPf);
    x.* = .{ .gpa = gpa, .gpu = gpu, .E = E, .H = H, .I = I, .k = k, .eg = eg, .auto = o.cpu == null, .pe = pe, .ppl = ppl, .R = 0, .per = per, .slot_bytes = slot_bytes, .lix = &.{}, .spans = &.{}, .seeds = &.{}, .cap = cap, .host = &.{}, .wstart = &.{}, .wmax = wmax, .act = act, .min_r = min_r, .want_r = want_r, .mb = o.mb };
    errdefer x.deinit();
    x.mix = mixed != null;
    x.ppos = try gpa.alloc(u32, if (x.mix) 2 * (pe + 1) else 0);
    x.tcq4_bytes = .{ perOf(.{ .tcq4, .tcq4 }, H, I)[0], perOf(.{ .tcq4, .tcq4 }, H, I)[2] };
    if (x.mix) {
        x.res_four = try gpa.alloc(u8, layers.len * E);
        @memset(x.res_four, 0);
        for (layers, 0..) |ol, li| if (ol) |l| if (l.gu.len == E and l.dn.len == E) for (l.gu, l.dn, x.res_four[li * E ..][0..E]) |g, d, *v| {
            v.* = @as(u8, @intFromBool(g.kind == .tcq4)) | @as(u8, @intFromBool(d.kind == .tcq4)) << 1;
        };
    }
    x.lix = try gpa.alloc(i32, layers.len);
    x.res = try gpa.alloc(Ptr, layers.len);
    @memset(x.res, 0);
    x.res_elig = try gpa.alloc(bool, layers.len);
    @memset(x.res_elig, false);
    x.res_gu4 = try gpa.alloc(bool, layers.len);
    @memset(x.res_gu4, false);
    x.res_seeds = try gpa.alloc(?[2]u32, layers.len);
    @memset(x.res_seeds, null);
    const can_res = res != null and !hal.metal;
    x.wide = try gpa.alloc(bool, layers.len);
    @memset(x.wide, false);
    x.k_wide = k_wide;
    if (k_wide != null) {
        x.wcode = try gpa.alloc(u8, layers.len * E);
        x.wlists = try gpa.alloc(xpf_wide.Lists, ppl);
        for (layers, 0..) |ol, li| if (xpf_wide.eligible(ol, E, H, I, rot_max)) {
            for (x.wcode[li * E ..][0..E], 0..) |*v, e| v.* = bpx.wideCode(ol.?, e);
        };
        if (can_res) x.rat = res.?.rat;
    }
    var n: usize = 0;
    for (layers, x.lix, 0..) |l, *ix, li| {
        ix.* = -1;
        const streams = if (x.mix) mixEligible(l, E, H, I) else layerEligibleAs(l, E, H, I, fmt, q46);
        if (x.k_wide != null and xpf_wide.eligible(l, E, H, I, rot_max)) {
            x.wide[li] = true;
            x.res_elig[li] = x.rat != null;
            if (x.rat != null and li < res.?.ptrs.len and res.?.ptrs[li] != 0) {
                x.res[li] = res.?.ptrs[li];
                x.res_seeds[li] = if (l.?.rot) |r| .{ r.gu_seed, r.dn_seed } else null;
                x.n_res += 1;
            } else if (eg > 0 and wide_streams and backToBack(l.?, E, H, I)) {
                ix.* = @intCast(n);
                n += 1;
            }
        } else if (streams or gu4Resident(l, E, H, I)) {
            x.res_elig[li] = true;
            x.res_gu4[li] = gu4Resident(l, E, H, I);
            if (can_res and li < res.?.ptrs.len and res.?.ptrs[li] != 0) {
                x.res[li] = res.?.ptrs[li];
                x.res_seeds[li] = if (l.?.rot) |r| .{ r.gu_seed, r.dn_seed } else null;
                x.n_res += 1;
            } else if (eg > 0 and streams) {
                ix.* = @intCast(n);
                n += 1;
            }
        }
    }
    if ((n == 0 and x.n_res == 0) or (n > 0 and !o.pin and io == null)) {
        x.deinit();
        return refuse("no layer's experts in the streamable formats");
    }
    const use_tc = gpu.hasTc() and !@import("../../../hardware/gpu.zig").tc_off;
    var use_tc120 = use_tc and gpu.mod120 != null and base_fmt;
    if (use_tc120) { // the 120 tiles need tn=64 (below); commit only when both streamed and resident pairs load
        const gu = try gpu.func120("k_xpf_gu_tc120");
        const dn = try gpu.func120("k_xpf_dn_tc120");
        const nofn: hal.Func = null;
        const gu_r = if (x.n_res > 0) try gpu.func120("k_xpf_gu_res_tc120") else nofn;
        const dn_r = if (x.n_res > 0) try gpu.func120("k_xpf_dn_res_tc120") else nofn;
        if (gu == null or dn == null or (x.n_res > 0 and (gu_r == null or dn_r == null))) {
            use_tc120 = false;
        } else {
            x.tc120_pair = .{ gu.?, dn.? };
            if (x.n_res > 0) x.res_tc120_pair = .{ gu_r.?, dn_r.? };
        }
    }
    if (x.n_res > 0) {
        x.res_live = res.?.ptrs;
        x.res_stride = res.?.stride;
        x.res_off = res.?.off;
        if (use_tc120) {
            x.k_res = x.res_tc120_pair.?;
        } else if (x.mix) {
            x.k_res = try gpu_mix.prompt(gpu) orelse return refuseX(x);
        } else if (!base_fmt) {
            x.k_res = .{ (try gpu.func80(fmtName(fmt, 0, true))).?, (try gpu.func80(fmtName(fmt, 1, true))).? };
        } else if (use_tc) {
            x.k_res[0] = (try gpu.func80("k_xpf_gu_res_tc80")) orelse try gpu.func("k_xpf_gu_res_tc");
            x.k_res[1] = (try gpu.func80("k_xpf_dn_res_tc80")) orelse try gpu.func("k_xpf_dn_res_tc");
        } else {
            x.k_res[0] = try gpu.func("k_xpf_gu_res");
            x.k_res[1] = try gpu.func("k_xpf_dn_res");
        }
        if (hal.vulkan()) x.k_res_gu4 = try gpu.func(if (use_tc) "k_xpf_gu4_res_tc" else "k_xpf_gu4_res");
        if (hal.vulkan() and use_tc and !x.mix and !@import("../../../hardware/gpu.zig").tcf_off) f16: { // f16 cooperative matrices, where the device has them
            const gu = gpu.func("k_xpf_gu4_res_tcf") catch break :f16;
            const dn = gpu.func("k_xpf_dn_res_tcf") catch break :f16;
            if (2 * I % 128 == 0) {
                x.k_res_gu4 = gu;
                x.res_rows[0] = 128;
            }
            if (H % 128 == 0) {
                x.k_res[1] = dn;
                x.res_rows[1] = 128;
            }
        }
    }
    if (n == 0) {
        x.min_r = 0;
        x.want_r = 0;
    }
    x.spans = try gpa.alloc(Spans, n);
    x.seeds = try gpa.alloc(?[2]u32, n);
    x.toff = try gpa.alloc(u32, if (x.mix) n * 2 * (E + 1) else 0);
    for (per) |p| x.xb += p;
    if (x.mix and n > 0) {
        var sum: u64 = 0;
        for (layers, x.lix) |l, ix| if (ix >= 0) {
            sum += tileStarts(l.?, x.toff[@as(usize, @intCast(ix)) * 2 * (E + 1) ..][0 .. 2 * (E + 1)]) / E;
        };
        x.xb = @intCast(sum / n + per[1] + per[3]);
    }
    for (layers, x.lix) |l, ix| if (ix >= 0) {
        x.spans[@intCast(ix)] = if (x.mix) mixSpans(l.?, x.toff[@as(usize, @intCast(ix)) * 2 * (E + 1) ..][0 .. 2 * (E + 1)]) else spansOf(l.?, E, H, I, fmt).?;
        x.seeds[@intCast(ix)] = if (l.?.rot) |r| .{ r.gu_seed, r.dn_seed } else null;
    };
    x.rank = try gpa.alloc(u16, n * E);
    x.ids = try gpa.alloc(u16, n * E);
    x.hsc = try gpa.alloc(f32, n * E);
    x.ranked = try gpa.alloc(bool, n);
    x.pst = try gpa.alloc(u32, E + 1);
    x.segs = try gpa.alloc(Seg, 4 * pe);
    x.pshare = try gpa.alloc(f32, n * E);
    x.last = try gpa.alloc(u32, n * E);
    x.je = try gpa.alloc(u16, n);
    x.tr = try gpa.alloc(f32, n);
    x.used = try gpa.alloc(bool, E);
    @memset(x.je, @intCast(ppl));
    @memset(x.tr, 0);
    x.ev_beg = try gpa.alloc(hal.Event, n);
    @memset(x.ev_beg, null);
    x.ev_end = try gpa.alloc(hal.Event, n);
    @memset(x.ev_end, null);
    x.skip = o.skip;
    x.early = o.early;
    if (o.skip and n > 0) for (x.ev_beg, x.ev_end) |*a, *b| {
        a.* = B.createTimedEvent() orelse return error.GpuEventFailed;
        b.* = B.createTimedEvent() orelse return error.GpuEventFailed;
    };
    if (o.skip and n > 0) for (&x.ev_l) |*e| {
        e.* = B.createTimedEvent() orelse return error.GpuEventFailed;
    };
    x.cost = measuredCost();
    x.adapt = o.adapt;
    x.order = o.order;
    @memset(x.pshare, 1 / @as(f32, @floatFromInt(E)));
    x.forget();
    if (o.hot) |p| if (n > 0) x.loadHot(p);
    x.host = try gpa.alloc(u32, tab_words);
    x.wstart = try gpa.alloc(u32, ppl + 1);
    x.all = try gpu.allocFor(.prefill, 1);
    try gpu.put(x.all, &.{@bitCast(@as(u32, 0xffffffff))});
    if (n > 0) {
        x.copy = B.createStream() orelse return error.NoGpu;
        for (x.ev_free[0..want_r], x.ev_copied[0..want_r]) |*a, *b| {
            a.* = B.createEvent() orelse return error.GpuEventFailed;
            b.* = B.createEvent() orelse return error.GpuEventFailed;
        }
    }
    inline for (.{ "k_quant_x", "k_rot_quant_xn", "k_xpf_gu", "k_xc_act", "k_xc_act_rot", "k_xpf_dn", "k_xpf_sum" }, 0..) |name, i| x.k_[i] = try gpu.func(name);
    if (use_tc120) {
        x.k_[2] = x.tc120_pair.?[0];
        x.k_[5] = x.tc120_pair.?[1];
        x.tn = 64;
        x.xpf_smem = 47616;
    } else if (x.mix) {
        const km = try gpu_mix.prompt(gpu) orelse return refuseX(x);
        x.k_[2], x.k_[5] = km;
    } else if (!base_fmt) {
        x.k_[2] = (try gpu.func80(fmtName(fmt, 0, false))).?;
        x.k_[5] = (try gpu.func80(fmtName(fmt, 1, false))).?;
    } else if (use_tc) { // the tensor cores, same floats
        x.k_[2] = (try gpu.func80("k_xpf_gu_tc80")) orelse try gpu.func("k_xpf_gu_tc");
        x.k_[5] = (try gpu.func80("k_xpf_dn_tc80")) orelse try gpu.func("k_xpf_dn_tc");
        if (hal.vulkan()) x.tn = 64;
    }
    if (gpu.mod120 != null and H % 8 == 0 and k <= 64) {
        x.k_sum_120 = try gpu.func120("k_xpf_sum_120");
    }
    const need_ring = n > 0 and want_ring;
    var ok = try x.acquireMode(need_ring);
    x.syncRes();
    if (!ok and need_ring and x.n_res > 0) {
        ok = try x.acquireMode(false);
        x.syncRes();
    }
    if (!ok) {
        x.deinit();
        XPf.short = true;
        return null;
    }
    if (n > 0) {
        // no page-lock over pages warm.zig or xtier is about to replace (mremap, mmap)
        x.unpinned_warm = o.pin and @import("../../../experts/loading/warm.zig").pinUnsafe();
        if (o.pin and !x.unpinned_warm) x.pin();
        if (x.reg == null) {
            const i = io orelse {
                x.deinit();
                return refuse("cannot page-lock the experts, and no thread pool for the pinned ring");
            };
            x.stager = try Stager.init(gpa, i, x.copy, 4 * pe);
        }
    }
    return x;
}

/// The ring (if with_ring) and work buffers, as many slots as the budget gives (false: refused).
pub fn acquireMode(x: *XPf, with_ring: bool) !bool {
    if (!with_ring or x.spans.len == 0) {
        x.R = 0;
        const lb = if (xpf.lent) |l| l.bytes else 0;
        x.carve = lb >= x.act + 8 * carve_align;
        if (!x.carve) {
            const got: u64 = if (xpf.planner) |p| p(x.act, x.act) else if (x.mb) |mb| mb << 20 else @import("../../../memory_planner/placement.zig").avail(x.gpu) -| reserve;
            if (got < x.act) {
                diag.set("{d} MB of VRAM for the work buffers, {d} MB granted", .{ x.act >> 20, got >> 20 });
                return false;
            }
        }
        x.allocAll() catch |e| {
            x.release();
            if (e != error.GpuOom) return e;
            diag.set("{d} MB of VRAM for the work buffers refused", .{x.act >> 20});
            return false;
        };
        if (x.carve) XPf.carves += 1;
        return true;
    }
    const lb = if (xpf.lent) |l| l.bytes else 0;
    const carve_min = @min(x.min_r, @max(2, x.ppl / 2));
    const beside = @min(x.want_r, (lb -| (x.act + 8 * carve_align)) / x.slot_bytes);
    const alone = @min(x.want_r, lb / x.slot_bytes);
    x.carve = beside >= carve_min or alone >= carve_min;
    if (x.carve) {
        x.R = if (beside >= carve_min) beside else alone;
        const drv = x.driverBytes();
        const got: u64 = if (drv == 0) 0 else if (xpf.planner) |p| p(drv, drv) else if (x.mb) |mb| mb << 20 else @import("../../../memory_planner/placement.zig").avail(x.gpu) -| reserve;
        if (got < drv) {
            diag.set("{d} MB of VRAM for the work buffers, {d} MB granted", .{ drv >> 20, got >> 20 });
            x.carve = false;
            return false;
        }
    } else {
        const min = x.act + x.min_r * x.slot_bytes;
        const want = x.act + x.want_r * x.slot_bytes;
        const got: u64 = if (xpf.planner) |p| p(min, want) else if (x.mb) |mb| mb << 20 else @import("../../../memory_planner/placement.zig").avail(x.gpu) -| reserve;
        if (got < min) {
            diag.set("{d} MB of VRAM for the ring and buffers, {d} MB granted", .{ min >> 20, got >> 20 });
            return false;
        }
        x.R = @intCast(@min(x.want_r, (got - x.act) / x.slot_bytes));
    }
    x.allocAll() catch |e| {
        x.release();
        if (e != error.GpuOom) return e;
        // (VRAM taken since it was counted: the chunk's experts run on the CPU)
        diag.set("{d} MB of VRAM for the ring and buffers refused", .{(x.act + x.R * x.slot_bytes) >> 20});
        return false;
    };
    if (x.carve) XPf.carves += 1;
    return true;
}

pub fn bufs(x: *XPf) [8]*Ptr {
    return .{ &x.ring, &x.xq, &x.xs, &x.gu, &x.aq, &x.as, &x.yk, &x.tab };
}

pub fn aliasGu(x: *const XPf) bool {
    return !XPf.no_alias_gu and 2 * x.I <= x.H;
}

pub fn sizes(x: *const XPf) [8]usize {
    const P = x.cap * x.k;
    return .{ x.R * x.slot_bytes, x.cap * x.H, x.cap * x.H / 16, if (x.aliasGu()) 0 else P * 8 * x.I, P * x.I, P * x.I / 16, P * 4 * x.H, 4 * x.host.len };
}

/// Where each buffer sits in the lent VRAM, as offset + 1 (0: the driver's), ring first.
pub fn carved(x: *const XPf) [8]usize {
    var r: [8]usize = @splat(0);
    if (!x.carve) return r;
    const lb = xpf.lent.?.bytes;
    var at: usize = 0;
    for (x.sizes(), &r) |sz, *o| {
        if (sz == 0) continue;
        const a = std.mem.alignForward(usize, at, carve_align);
        if (a + sz > lb) continue;
        o.* = a + 1;
        at = a + sz;
    }
    return r;
}

pub fn driverBytes(x: *const XPf) usize {
    var n: usize = 0;
    for (x.sizes(), x.carved()) |sz, cv| n += if (cv == 0) sz else 0;
    return n;
}

pub fn allocAll(x: *XPf) !void {
    const cv = x.carved();
    x.own = 0;
    for (x.bufs(), x.sizes(), cv, 0..) |p, sz, o, i| {
        if (sz == 0) {
            p.* = 0;
            continue;
        }
        if (o > 0) {
            p.* = xpf.lent.?.dev + (o - 1);
        } else {
            p.* = try B.allocFor(.prefill, sz);
            x.own |= @as(u8, 1) << @intCast(i);
        }
    }
    if (x.aliasGu()) x.gu = x.yk;
    // xpTile reads rows of xq and aq (H, I multiples of 128) 16 bytes at a time
    if (comptime !hal.metal) if (!hal.vulkan()) std.debug.assert(x.xq % 16 == 0 and x.aq % 16 == 0);
}

/// Give the VRAM back between prefills (decode's cache and attention want it); the next
/// begin asks again. Lent VRAM is the lender's again once this returns (every stream
/// that wrote it synced).
pub fn release(x: *XPf) void {
    B.syncStream(x.gpu.stream) catch {};
    if (x.stager) |st| {
        const n = st.pushed.load(.acquire);
        if (n > 0) st.wait(n - 1) catch {};
    }
    if (x.copy != null) B.syncStream(x.copy) catch {};
    for (x.bufs(), 0..) |p, i| {
        if (x.own & (@as(u8, 1) << @intCast(i)) != 0) B.free(p.*);
        p.* = 0;
    }
    x.own = 0;
    x.carve = false;
    x.rewind();
    x.forget(); // the next prefill is another prompt
}

/// Nothing in flight (the streams drained): the ring from its start.
pub fn rewind(x: *XPf) void {
    x.cur = 0;
    x.issued = 0;
    x.known = .{ 0, 0 };
    x.last_ix = null;
    x.from_ix = null;
    x.late_ix = null;
}

/// Page-lock the RAM every span lies in (one range: the experts file).
pub fn pin(x: *XPf) void {
    var all: std.ArrayList([]const u8) = .empty;
    defer all.deinit(x.gpu.gpa);
    for (x.spans) |sp| for (sp) |s| all.append(x.gpu.gpa, s) catch return;
    const r = @import("../../../experts/loading/file/xrange.zig").block(x.gpu.gpa, all.items, &.{}) orelse return;
    if (@import("../../../experts/loading/file/xhost.zig").acquire(r)) x.reg = r;
}

/// k_route_n's picks and weights ([n][k] each) on their way to the host, and an event
/// behind them: later launches run meanwhile. False: no ring, the caller gets them itself.
pub fn routeAhead(x: *XPf, n: usize, rsel: Ptr, rw: Ptr) !bool {
    const bytes = n * x.k * 4;
    if (x.rt_ring.host_ptr == null or x.rt_ring.bytes < 2 * bytes) {
        try B.syncStream(x.gpu.stream); // (a copy into the old one is over)
        if (x.rt_ring.host_ptr != null) B.freeHostRing(&x.rt_ring);
        x.rt_ring = .{};
        x.rt_ring = B.allocHostRing(2 * @max(n, x.cap) * x.k * 4) catch return false;
    }
    if (x.ev_rt == null) x.ev_rt = B.createEvent();
    if (x.ev_go == null) x.ev_go = B.createEvent();
    if (x.ev_rt == null or x.ev_go == null) return false;
    try x.gpu.segEnd();
    try B.copy(x.rt_ring.dev_ptr, rsel, bytes, x.gpu.stream);
    try B.copy(x.rt_ring.dev_ptr + bytes, rw, bytes, x.gpu.stream);
    try B.recordEvent(x.ev_rt, x.gpu.stream);
    return true;
}

/// routeAhead's rows, once they are down (everything launched before them is done too).
pub fn routeLand(x: *XPf, sel: []u32, wts: []f32) !void {
    try x.gpu.segEnd();
    try B.recordEvent(x.ev_go, x.gpu.stream); // (what was launched since starts now)
    try B.syncEvent(x.ev_rt);
    const bytes = sel.len * 4;
    const from = @as([*]const u8, @ptrCast(x.rt_ring.host_ptr.?));
    @memcpy(std.mem.sliceAsBytes(sel), from[0..bytes]);
    @memcpy(std.mem.sliceAsBytes(wts), from[bytes..][0..bytes]);
    x.gpu.trips += 1;
}

pub fn deinit(x: *XPf) void {
    x.release();
    if (x.rt_ring.host_ptr != null) B.freeHostRing(&x.rt_ring);
    if (x.ev_rt != null) B.destroyEvent(x.ev_rt);
    if (x.ev_go != null) B.destroyEvent(x.ev_go);
    if (x.stager) |s| s.deinit();
    if (x.copy != null) {
        B.syncStream(x.copy) catch {};
        B.destroyStream(x.copy);
    }
    if (x.reg) |r| @import("../../../experts/loading/file/xhost.zig").release(r);
    for (x.ev_free, x.ev_copied) |a, b| {
        if (a != null) B.destroyEvent(a);
        if (b != null) B.destroyEvent(b);
    }
    for (x.ev_l) |e| if (e != null) B.destroyEvent(e);
    for ([_][]hal.Event{ x.ev_beg, x.ev_end }) |s| {
        for (s) |e| if (e != null) B.destroyEvent(e);
        x.gpa.free(s);
    }
    x.gpa.free(x.je);
    x.gpa.free(x.tr);
    x.gpa.free(x.used);
    B.free(x.all);
    x.gpa.free(x.lix);
    x.gpa.free(x.res);
    x.gpa.free(x.res_elig);
    x.gpa.free(x.res_gu4);
    x.gpa.free(x.wide);
    x.gpa.free(x.wcode);
    x.gpa.free(x.wlists);
    x.gpa.free(x.res_seeds);
    x.gpa.free(x.spans);
    x.gpa.free(x.toff);
    x.gpa.free(x.ppos);
    x.gpa.free(x.res_four);
    x.gpa.free(x.seeds);
    x.gpa.free(x.host);
    x.gpa.free(x.wstart);
    for ([_][]u16{ x.rank, x.ids }) |s| x.gpa.free(s);
    for ([_][]f32{ x.hsc, x.pshare }) |s| x.gpa.free(s);
    x.gpa.free(x.ranked);
    x.gpa.free(x.last);
    x.gpa.free(x.pst);
    x.gpa.free(x.segs);
    x.gpa.destroy(x);
}
