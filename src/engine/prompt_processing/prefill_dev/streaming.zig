//! The streamer of a chunk, and the experts it finds on the card.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
pub const Model = @import("../../models/qwen4/model.zig").Model;
pub const State = @import("../../models/qwen4/state.zig").State;
pub const xpf = @import("../experts/xpf.zig");
const xcache = @import("../../experts/vram_cache/xcache.zig");
const prefill_dev = @import("../prefill_dev.zig");
const planning = @import("planning.zig");
pub const Dev = prefill_dev.Dev;
const Ptr = prefill_dev.Ptr;
pub const resCount = planning.resCount;

/// The expert streamer for chunks of up to `cap` tokens (made on first use), or null: the
/// routed experts stay on the CPU (hooks that need them there, no bitplane experts, too
/// small a chunk, or a refused budget).
pub fn streamer(m: *const Model, st: *State, d: *Dev, cap: usize) ?*xpf.XPf {
    if (st.calib != null or st.collect != null or st.weight_probe != null or st.bf16_experts or d.xpf_off) return null;
    const o = xpf.Opts.fromEnv() orelse return null;
    const n_res = resCount(m, d);
    if (cap < o.min_tokens) return null;
    const res_opt: ?xpf.XPf.Res = if (n_res > 0) .{ .ptrs = d.xc.?.res, .stride = d.xc.?.slot_bytes, .off = d.xc.?.off, .rat = &d.xc.?.rat } else null;
    if (d.xpf) |x| {
        // (experts attached again since: its spans are stale)
        const same = if (x.spans.len == 0) true else for (m.layers, 0..) |*l, li| {
            if (x.has(li)) break if (l.moe.bp) |bp| x.spans[0][0].ptr == bp.gu[0].data else false;
        } else false;
        const rewarm = x.unpinned_warm and !@import("../../experts/loading/warm.zig").pinUnsafe(); // can pin now
        if (x.cap >= cap and same and !rewarm and x.matchesRes(res_opt)) return x;
        x.deinit();
        d.xpf = null;
    }
    const c = &m.cfg;
    var layers: [256]?@import("../../experts/loading/bpx.zig").Layer = undefined;
    if (m.layers.len > layers.len) return null;
    for (m.layers, layers[0..m.layers.len]) |*l, *o2| o2.* = if (l.moe.bp) |bp| bp else null;
    const io: ?std.Io = if (st.pool) |p| p.io else null;
    const want_ring = cap >= o.min_tokens;
    // before the streamer's own lock: the cache's range holds its, and a range is locked once
    if (d.xc) |cache| if (cache.hreg_again and !@import("../../experts/loading/warm.zig").pinUnsafe()) cache.registerExperts(layers[0..m.layers.len]);
    d.xpf = xpf.XPf.initRes(d.gpa, d.gpu, io, layers[0..m.layers.len], c.num_experts, c.hidden_size, c.moe_inter, c.top_k, cap, o, res_opt, want_ring) catch |e| blk: {
        @import("../../hardware/diag.zig").set("{s}", .{@errorName(e)});
        break :blk null;
    };
    const x = d.xpf orelse {
        // VRAM short now: this prompt's experts on the CPU, the next asks again
        if (!xpf.XPf.short) d.xpf_off = true;
        if (!@import("builtin").is_test) std.debug.print("prefill experts stay on the CPU{s}: {s}\n", .{ if (xpf.XPf.short) " for this prompt" else "", @import("../../hardware/diag.zig").last });
        return null;
    };
    x.min_tokens = o.min_tokens;
    attachCache(x, d, m); // held experts copy device-to-device (B3); null: as before
    if (!@import("builtin").is_test) std.debug.print("prefill experts on the GPU: {d} layers resident, {d} streamed ({d} of {d} a layer, {d} slots of {d} ({d} MB), {s}, copy {d:.1} GB/s{s})\n", .{ x.n_res, x.spans.len, x.eg, c.num_experts, x.R, x.pe, x.R * x.slot_bytes >> 20, if (x.spans.len == 0) "all resident" else if (x.reg != null) "pinned in place" else "through a pinned ring", x.cost.copy_gbs, if (xpf.measured_copy_gbs != null) " measured" else "" });
    return x;
}

/// The decode cache (d.xc) as the streamer sees it: experts it holds copy
/// device-to-device into the ring instead of re-streaming from RAM (audit B3, ~25% of
/// a copy-bound layer on a small card). Only when the slot layout is the streamer's:
/// same H/I/E, slot bytes equal to one expert's four spans, spans at the slot's
/// offsets (bits square: streamer BP3/Q4, cache widest bits BP3/Q4). Else null, and
/// the streamer copies exactly as before.
fn attachCache(x: *xpf.XPf, d: *Dev, m: *const Model) void {
    const cs = cacheSrc(d, m, x) orelse {
        x.attachCache(null);
        return;
    };
    x.attachCache(cs);
}

fn cacheSrc(d: *Dev, m: *const Model, x: *const xpf.XPf) ?xpf.CacheSrc {
    // ZINC_XPF_REUSE=0: every expert from RAM (A/B)
    const on = if (libc.getenv("ZINC_XPF_REUSE")) |v| std.mem.span(v)[0] != '0' else true;
    if (!on) return null;
    const xcch = d.xc orelse return null;
    const c = &m.cfg;
    if (xcch.hidden != x.H or xcch.inter != x.I or xcch.experts != x.E) return null;
    var xb: usize = 0;
    for (x.per) |p| xb += p;
    if (xcch.slot_bytes != xb) return null;
    var co: usize = 0;
    for (x.per, xcch.off) |p, o| {
        if (o != co) return null;
        co += p;
    }
    if (c.num_experts == 0 or xcch.layers != m.layers.len) return null;
    const Ad = struct {
        fn held(ctx: *anyopaque, li: usize, e: usize) ?Ptr {
            const a: *xcache.XCache = @ptrCast(@alignCast(ctx));
            return a.held(li, e);
        }
        fn share(ctx: *anyopaque, li: usize) f32 {
            const a: *xcache.XCache = @ptrCast(@alignCast(ctx));
            return a.heldShare(li); // occupancy (landed slots), not the quota
        }
        fn ready(ctx: *anyopaque) anyerror!void {
            const a: *xcache.XCache = @ptrCast(@alignCast(ctx));
            return a.waitFills();
        }
        fn tight(ctx: *anyopaque, li: usize) bool {
            const a: *xcache.XCache = @ptrCast(@alignCast(ctx));
            return a.tight(li);
        }
    };
    return .{ .ctx = xcch, .held = Ad.held, .held_share = Ad.share, .ready = Ad.ready, .tight = Ad.tight };
}
