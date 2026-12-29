//! A whole step as one piece of work for the card.
const std = @import("std");
const hal = @import("../../../hardware/hal.zig");
pub const Gpu = @import("../../../hardware/gpu.zig").Gpu;
pub const Model = @import("../../../models/qwen4/model.zig").Model;
pub const State = @import("../../../models/qwen4/state.zig").State;
pub const moe = @import("../../../experts/choosing/moe.zig");
const xcache = @import("../../../experts/vram_cache/xcache.zig");
const route_trace = @import("../../../experts/choosing/route_trace.zig");
const bpx = @import("../../../experts/loading/bpx.zig");
const xroute = @import("../../../experts/choosing/xroute.zig");
const xgpu = @import("../../../experts/loading/mac/xgpu.zig");
const metal_prof = @import("../../../hardware/apple/metal_prof.zig");
pub const qch = @import("../../../../model_files/quantization/fitting/qch.zig");
const attn = @import("../../../attention/sparse/attn.zig");
const attn_dev = @import("../../../attention/sparse/attn_dev.zig");
pub const ple = @import("../../../engram/ple.zig");
const devstep = @import("../devstep.zig");
const Ptr = devstep.Ptr;
pub const Dev = devstep.Dev;
const expertIn = devstep.expertIn;
const forkMoe = devstep.forkMoe;
pub const off = Dev.off;
pub const grid = Dev.grid;
const Fuse = Dev.Fuse;

/// One decode step; same result as Model.stepWithOutput.
pub fn step(d: *Dev, model: *const Model, st: *State, token: u32, want_logits: bool, output: anytype) !?[]const f32 {
    return d.stepFused(model, st, token, want_logits, output, null);
}

/// One decode step returning the greedy (argmax) token: the trunk runs as in step
/// with logits, but k_argmax picks on the device and only the id (4 bytes) comes
/// down; st.logits is left stale (nobody may read it for this step's row).
pub fn stepArgmax(d: *Dev, model: *const Model, st: *State, token: u32) !u32 {
    d.greedy_step = true;
    defer d.greedy_step = false;
    _ = try d.stepFused(model, st, token, true, null, null);
    return d.step_id;
}

/// step, from fused streams when `fuse` is set. Logits steps record in bank `d.bank`
/// (`d.bank + 2` when `fuse.hid_dev` norms d.streams on-device), and non-logit steps in `d.bank + 1`.
pub fn stepFused(d: *Dev, model: *const Model, st: *State, token: u32, want_logits: bool, output: anytype, fuse: ?Fuse) !?[]const f32 {
    const c = &model.cfg;
    d.fuse_hc = st.taps == null;
    const H = c.hidden_size;
    const E = c.num_experts;
    const gpu = d.gpu;
    defer @import("../../../hardware/gpu.zig").noteVram(.decode);
    if (hal.metal) hal.Backend.atWork(true);
    defer if (hal.metal) hal.Backend.atWork(false);
    metal_prof.begin();
    const prof0 = .{ st.step_prof.moe, st.step_prof.ple };
    defer metal_prof.end(st.step_prof.moe - prof0[0], st.step_prof.ple - prof0[1], gpu);
    const pinned_xl = d.pinned[0].host_ptr != null;
    const bank_off: usize = if (!want_logits) 1 else if (if (fuse) |f| f.hid_dev else false) 2 else 0;
    gpu.stepBeginAt(d.bank + bank_off);
    errdefer gpu.segAbort(); // no half-recorded segment outlives a failed step
    if (d.dfr) |f| try f.begin(d, model, st);
    errdefer if (d.dfr) |f| f.abort();
    if (fuse) |f| {
        try gpu.put(d.shy, f.emb);
        if (f.hid_dev) {
            // the previous draft's streams are still in d.streams: norm them there,
            // exactly as math.rmsNorm would on the host (k_rms_w keeps its order)
            if (d.k_rms_w == null) d.k_rms_w = try gpu.func("k_rms_w");
            std.debug.assert(d.hid_norm != 0);
            var streams = d.streams;
            var nrm = d.hid_norm;
            var normed = d.normed;
            var n: u32 = @intCast(H * c.hc_count);
            var eps: f32 = c.rms_norm_eps;
            var p = [_]?*anyopaque{ &streams, &nrm, &normed, &n, &eps };
            try gpu.launch(d.k_rms_w.?, .{ 1, 1, 1 }, .{ 256, 1, 1 }, 0, &p);
        } else try gpu.put(d.normed, f.hid);
        try gpu.mvDev(f.fc_e, d.shy, d.y);
        try gpu.mmDev(f.fc_h, c.hc_count, d.normed, d.streams);
        var streams = d.streams;
        var y = d.y;
        var zero = d.cnt; // zeros between launches: 2 sigmoid(0) = 1, streams += y
        var Hu: u32 = @intCast(H);
        var hc: u32 = @intCast(c.hc_count);
        var p = [_]?*anyopaque{ &streams, &y, &zero, &Hu, &hc };
        try gpu.launch(d.k.inject_raw, grid(H * c.hc_count), .{ 256, 1, 1 }, 0, &p);
    } else {
        st.embed(model.embed, token, st.pos, st.x[0..H]);
        for (0..c.hc_count) |s| @memcpy(st.streams[s * H ..][0..H], st.x[0..H]);
        try gpu.put(d.streams, st.streams);
    }
    if (d.xc) |x| x.beginToken();
    if (st.taps) |tp| try tp.ensureDev(gpu, 1, c.hc_count);
    st.ropeAt(st.pos3(st.pos), st.cos, st.sin);
    const pos = st.pos;
    const ga = if (devstep.gpu_attn) d.attnFor(model, st, 1) else null;
    try attn_dev.require(ga, devstep.gpu_attn); // ZINC_KV_VRAM_ONLY: never the CPU core
    errdefer if (ga) |a| {
        a.stale = true;
    };
    if (ga) |a| try a.begin(st);
    for (model.layers, st.layers) |*layer, *ls| { // n-gram rows: start reading before layer 0
        if (layer.ple) |*p| ple.prefetch(c, p, &ls.ple.?, token);
    }
    var normed = false; // the last addInto did the next pre's norm
    if (d.xw) |w| w.wake();
    const slots = hal.metal and d.xw == null and xgpu.begin(d, model, st.pool, st.routes);
    defer if (hal.metal) if (slots) d.xs.?.end();
    const ahead = if (d.xw == null and !slots) d.ahead.get(d.gpa, model, st, d.xc) else null; // (a Mac's GPU reads them itself)
    const xr = if (ahead == null) try d.xrFor(model, st) else null;
    errdefer if (xr) |r| r.release(gpu); // no kernel left waiting for its go
    for (model.layers, st.layers, 0..) |*layer, *ls, li| {
        metal_prof.layer(if (layer.kind == .linear_attention) .gdn else .attention);
        if (layer.ple) |*p| {
            std.debug.assert(!normed); // (the streams change on the CPU first)
            if (xr) |r| try xroute.drain(d, c, st, r);
            const t0 = Gpu.now();
            const done = if (devstep.ple_gpu) try d.pleStep(c, st, p, &ls.ple.?, token, li) else false;
            if (!done) {
                try gpu.get(st.streams, d.streams);
                try ple.step(c, st, p, &ls.ple.?, token);
                try gpu.put(d.streams, st.streams);
            }
            st.step_prof.ple += Gpu.now() - t0;
            metal_prof.ngrams();
        }
        try d.pre(c, &layer.attn_hc, d.attn_norm[li], true, normed);
        if (st.taps) |tp| try tp.capture(gpu, d.k.mix, li, 1, c.hc_count, d.normed, d.gate, d.streams);
        switch (layer.kind) {
            .linear_attention => try d.gdnLayer(c, &layer.gdn.?, d.gdn[li].?),
            .indexed_attention => {
                // projections on the GPU, one download, the core on the CPU (or the GPU
                // with gpu_attn), o on the GPU
                const a = &layer.attn.?;
                const q_dim = c.num_heads * c.head_dim;
                const kv_dim = c.num_kv_heads * c.head_dim;
                const idn = (c.idx_heads + 1) * c.idx_head_dim;
                try gpu.mvDevMany(&.{ a.q, a.k, a.v, a.idx }, d.xl, d.proj); // q | k | v | idx
                if (ga != null and ga.?.has(li)) { // the core on the GPU too: nothing comes back
                    const g = ga.?;
                    try g.layerWithQuant(li, d.proj, d.aout, !devstep.no_fuse);
                    if (devstep.no_fuse) try gpu.quantX(d.aout, q_dim);
                } else {
                    const hp = d.host_xl[0 .. 2 * q_dim + 2 * kv_dim + idn];
                    if (xr) |r| try xroute.drain(d, c, st, r);
                    try gpu.getWithPinned(hp, d.proj, pinned_xl);
                    const ao = st.attn_out[0..q_dim];
                    const t0 = Gpu.now();
                    const args = .{ c, st, a, &ls.attn.?, li, hp[0 .. 2 * q_dim], hp[2 * q_dim ..][0..kv_dim], hp[2 * q_dim + kv_dim ..][0..kv_dim], hp[2 * q_dim + 2 * kv_dim ..][0..idn], ao };
                    // keys-only: the GPU picks the groups from its copy of the keys
                    if (ga != null and ga.?.keysOn(li)) try @call(.auto, attn.coreBy, args ++ .{ga.?}) else try @call(.auto, attn.core, args);
                    st.step_prof.mixer += Gpu.now() - t0;
                    try gpu.put(d.aout, ao);
                    try gpu.quantX(d.aout, q_dim);
                }
                try gpu.mvDev(a.o, d.aout, d.y);
            },
        }
        normed = try d.addInto(c, false, d.mlp_norm[li]);
        try d.pre(c, &layer.mlp_hc, d.mlp_norm[li], true, normed);
        // router and shared-expert inputs on the GPU; the routed experts on the CPU
        const m = &layer.moe;
        const scale_done = try gpu.mvDevSmallPair(.{ m.router, m.sh_scale }, d.xl, off(d.xl, H));
        if (!scale_done) try gpu.mvDev(m.router, d.xl, off(d.xl, H));
        if (devstep.bench_logits) |b| try d.copyIn(off(b, li * E), off(d.xl, H), E);
        if (hal.metal) if (try d.unified(c, st, li, m, scale_done, ahead, slots)) {
            const next: ?Ptr = if (li + 1 == model.layers.len) d.mixer_norm else if (model.layers[li + 1].ple == null) d.attn_norm[li + 1] else null;
            normed = try d.addInto(c, true, next);
            continue;
        };
        const xs = gpu.xslot(d.xl, H);
        const res = if (d.xc) |x| x.resident(li) and m.bp != null and bpx.cacheable(m.bp.?) and !st.bf16_experts and xs != null else false;
        // a resident layer routes on the GPU too, and nothing comes back (the CPU routes
        // when tracing, counting or thinning the experts, or with ZINC_CPU_ROUTE=1)
        const groute = res and !devstep.cpu_route and st.trace == null and !route_trace.on() and st.route_hist == null and moe.routeBiasEps() == 0 and c.top_k <= 32;
        const cached = !res and d.xc != null and d.xc.?.quota > 0 and m.bp != null and bpx.cacheable(m.bp.?) and !st.bf16_experts and xs != null;
        if (cached and xr != null) {
            try xroute.layer(d, c, st, xr.?, li, m);
            const last = li + 1 == model.layers.len;
            const next: ?Ptr = if (last) d.mixer_norm else if (model.layers[li + 1].ple == null) d.attn_norm[li + 1] else null;
            normed = try d.addInto(c, true, next);
            continue;
        }
        // the shared expert and the experts' input on side streams,
        // overlapping the routing. Their outputs are disjoint and read only after
        // the join, so the step stays bit-identical.
        const forking = gpu.fork_on and res and groute and d.dfr == null and st.taps == null and
            !devstep.serial_shared and scale_done and (m.bp.?.rot == null or d.xc.?.rot != null) and
            !hal.metal and !hal.vulkan() and !hal.hip;
        // routed as soon as the logits are made
        const tw = Gpu.now();
        if (groute) {
            if (!forking) try d.xc.?.route(off(d.xl, H), E, c.top_k, c.norm_topk_prob);
        } else {
            if (xr) |r| try xroute.drain(d, c, st, r);
            if (res) try gpu.getWithPinned(d.host_xl[H..][0..E], off(d.xl, H), pinned_xl) else try gpu.getWithPinned(d.host_xl[0 .. H + E], d.xl, pinned_xl);
        }
        st.step_prof.wait += Gpu.now() - tw;
        // Submit the shared work before CPU routing or expert work. On GPU-routed resident
        // layers overlap independent Wave 1 launches [route | shared gate/up | expert rot]
        // and Wave 2 [shared down | routed gate/up] without inter-launch Vulkan barriers.
        // Keep it in the current graph segment when routing and experts both stay on the GPU.
        const vk_overlap = hal.vulkan() and groute and !devstep.serial_shared;
        if (!devstep.serial_shared and !forking and !vk_overlap) {
            try d.shared(c, m, scale_done);
            if (!groute) try gpu.segEnd();
        }
        const nsel = if (groute) 0 else blk: {
            // cached layer, husk routing: the bias sees the cache map as resident
            if (!res and d.xc != null and d.xc.?.quota > 0 and moe.routeBiasEps() > 0) {
                const xc = d.xc.?;
                const buf = d.resident_buf;
                for (0..c.num_experts) |e| buf[e] = xc.s.slot_of[li * c.num_experts + e] >= 0;
                st.route_resident = buf;
                st.bias_li = li;
            }
            const before = st.bias_swaps;
            const n = moe.routeSel(c, st, li, d.host_xl[H..][0..E]);
            d.bias_swaps += st.bias_swaps - before;
            break :blk n;
        };
        if (d.xc) |x| x.note(li, if (groute) c.top_k else nsel);
        // deferred experts (defer.zig) move past the immediate ones
        const nim = if (d.dfr) |f| f.split(model, st, li, res, st.moe_sel[0..nsel], st.moe_w[0..nsel]) else nsel;
        const sel = st.moe_sel[0..nim];
        const wts = st.moe_w[0..nim];
        // resident layers need no read-ahead (their experts are in VRAM; GPU routing
        // leaves the CPU without their choices)
        if (!res) if (ahead) |a| a.handoff(li, d.host_xl[0..H], null, st.moe_sel[0..nsel]);
        if (res) {
            const xc = d.xc.?;
            if (vk_overlap) {
                gpu.noBarrier();
                try d.sharedIn(c, m, scale_done);
                gpu.noBarrier();
                const rin = try expertIn(xc, m, d.xl);
                try d.sharedOut(c, m);
                xc.setLayer(m.bp.?);
                gpu.noBarrier();
                try xc.runRouted(li, rin[0], rin[1], d.y);
            } else {
                var rin: [2]Ptr = undefined;
                const forked = forking and try forkMoe(d, c, m, xc, scale_done, &rin);
                if (!forked) {
                    if (forking) { // no side stream or event: back to the serial order
                        gpu.fork_on = false;
                        try xc.route(off(d.xl, H), E, c.top_k, c.norm_topk_prob);
                        try d.shared(c, m, scale_done);
                    }
                    rin = try expertIn(xc, m, d.xl);
                    xc.setLayer(m.bp.?);
                }
                if (groute) try xc.runRouted(li, rin[0], rin[1], d.y) else {
                    var es: [xcache.max_hits]u32 = undefined;
                    for (sel, 0..) |e, i| es[i] = @intCast(e);
                    try xc.runLayer(li, es[0..nsel], wts, rin[0], rin[1], d.y);
                }
            }
            // defers nothing itself, but the last layer's deferred sum lands here
            if (d.dfr) |f| try f.land(d, li, m, d.host_xl[0..H], &.{}, &.{});
        } else if (d.xc != null and d.xc.?.quota > 0 and m.bp != null and bpx.cacheable(m.bp.?) and !st.bf16_experts and xs != null) {
            // cached experts run on the GPU while the CPU runs the rest
            const xc = d.xc.?;
            // (the GPU sums every expert in routing order: placement changes no bit)
            var hs: [xcache.max_hits]u32 = undefined;
            var cs: [xcache.max_hits]u32 = undefined;
            var codes: [xcache.max_hits]u32 = undefined;
            var nh: u32 = 0;
            var nc: u32 = 0;
            for (sel, wts, 0..) |e, w, j| {
                if (xc.lookupW(li, e, w)) |slot| {
                    hs[nh] = slot;
                    codes[j] = nh;
                    nh += 1;
                } else {
                    cs[nc] = e;
                    codes[j] = xcache.XCache.miss_bit | nc;
                    nc += 1;
                }
            }
            const xin = try expertIn(xc, m, d.xl);
            xc.setLayer(m.bp.?);
            try xc.runEach(hs[0..nh], xin[0], xin[1]);
            // the hits start now, beside the CPU's experts below (a graph segment runs
            // only when it ends); their table rode in by k_fetch, and sumMixed's puts
            // stay inside the next segment (xc's pinned ring, audit D2)
            try gpu.segEnd();
            const t0 = Gpu.now();
            _ = moe.expertRows(c, st, m, d.host_xl[0..H], cs[0..nc]);
            const rows = st.moe_y[0 .. nc * H];
            st.step_prof.moe += Gpu.now() - t0;
            if (d.dfr) |f| try f.land(d, li, m, d.host_xl[0..H], st.moe_sel[nim..nsel], st.moe_w[nim..nsel]);
            try xc.sumMixed(codes[0..sel.len], wts, rows, d.y);
            for (cs[0..nc]) |e| try xc.missed(li, e, m.bp.?);
        } else {
            const t0 = Gpu.now();
            moe.runExperts(c, st, m, d.host_xl[0..H], sel, wts, d.host_y);
            st.step_prof.moe += Gpu.now() - t0;
            if (d.dfr) |f| try f.land(d, li, m, d.host_xl[0..H], st.moe_sel[nim..nsel], st.moe_w[nim..nsel]);
            try gpu.put(d.y, d.host_y);
        }
        if (ahead) |a| a.release();
        if (devstep.serial_shared) try d.shared(c, m, scale_done);
        // the gated shared expert, the inject and the next norm (not past a PLE layer)
        const last = li + 1 == model.layers.len;
        const next: ?Ptr = if (last) d.mixer_norm else if (model.layers[li + 1].ple == null) d.attn_norm[li + 1] else null;
        if (d.dfr) |f| try f.inject(d, c, li);
        normed = try d.addInto(c, true, next);
    }
    if (xr) |r| try xroute.drain(d, c, st, r);
    try d.pre(c, &model.mixer, d.mixer_norm, false, normed);
    if (st.taps) |tp| try tp.capture(gpu, d.k.mix, model.layers.len, 1, c.hc_count, d.normed, d.gate, d.streams);
    st.pos += 1;
    // the new KV rows come down just before the step's last copy
    if (!want_logits) {
        if (ga) |a| try a.send();
        try gpu.getWithPinned(d.host_xl[0..1], d.xl, pinned_xl); // keep the step synchronous
        if (xr) |r| if (xroute.loop) try r.finish(gpu, d.xc.?);
        try d.streamsOut(st);
        if (ga) |a| try a.land(st, pos);
        try d.fill(st);
        return null;
    }
    if (d.qd) |q| if (qch.enabled()) try q.apply(gpu, d.xl, 1);
    const lrow = if (d.logits_dst != 0) d.logits_dst else d.logits;
    d.logits_dst = 0;
    try gpu.mvDev(model.lm_head, d.xl, lrow);
    if (xr) |r| if (xroute.loop) { // the counts while the lm_head runs
        gpu.waiting = true;
        defer gpu.waiting = false;
        try gpu.segEnd();
        try r.finish(gpu, d.xc.?);
    };
    if (d.xc) |x| if (x.decide() > 0) { // staged while the lm_head runs
        gpu.waiting = true; // (the logits' copy waits on this segment)
        defer gpu.waiting = false;
        try gpu.segEnd();
        const t0 = Gpu.now();
        try x.prepFillsPool(st.pool);
        st.step_prof.fill += Gpu.now() - t0;
    };
    if (ga) |a| try a.send();
    const lg = st.logits[0..model.lm_head.rows]; // (an MTP head's draft vocabulary: fewer)
    if (d.greedy_step) {
        // stepArgmax: k_argmax over the row on the device, the id only down
        // (output is null on that path). st.logits stays stale.
        try @import("../../../speculative_decoding/checking/round_dev.zig").argmax(d, lrow, model.lm_head.rows, 1, d.am_part, d.am_ids);
        if (d.conf_step) {
            const parts = @import("../../../speculative_decoding/checking/round_dev.zig").argmax_split;
            if (d.k_topconf == null) d.k_topconf = try gpu.func("k_topconf");
            var xp = lrow;
            var ip = d.am_ids;
            var op = d.am_conf;
            var Vu: u32 = @intCast(model.lm_head.rows);
            var p = [_]?*anyopaque{ &xp, &ip, &op, &Vu };
            try gpu.launch(d.k_topconf, .{ parts, 1, 1 }, .{ 1024, 1, 1 }, 0, &p);
            const got = d.host_xl[0 .. 1 + parts];
            try gpu.getWithPinned(got, d.am_conf, pinned_xl);
            d.step_id = @bitCast(got[0]);
            var s: f32 = 0;
            for (got[1..]) |v| s += v;
            d.step_conf = if (s > 0 and std.math.isFinite(s)) 1 / s else 0;
        } else {
            var id_bits: [1]f32 = undefined;
            try gpu.get(&id_bits, d.am_ids);
            d.step_id = @as(u32, @bitCast(id_bits[0]));
        }
        try d.streamsOut(st);
        if (ga) |a| try a.land(st, pos);
        try d.fill(st);
        return null;
    }
    try gpu.get(lg, lrow);
    try d.streamsOut(st);
    if (ga) |a| try a.land(st, pos);
    try d.fill(st);
    if (output) |o| {
        for (o.ids, o.logits) |id, *l| l.* = st.logits[id];
        return o.logits;
    }
    return lg;
}
