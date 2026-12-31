//! Prefill with the trunk resident on the GPU, the batched counterpart of devstep.zig: a
//! chunk's streams stay in VRAM through every layer; hyper-connections, GDN (batched
//! projections, then the recurrence token by token) and the shared expert run there. Each
//! layer crosses PCIe for its routed experts (x and router logits down, the sum up). The PLE
//! layer and attention's norms, cache rows and group keys run on the CPU around their own
//! copies; the indexer's selection and attention on the GPU when its K/V fit (pf_attn.zig).
const debug_env = @import("debug_env");
const std = @import("std");
const pf_cut = @import("pf_cut.zig");
const libc = @import("../../operating_systems/pc.zig").c;
const hal = @import("../hardware/hal.zig");
pub const Model = @import("../models/qwen4/model.zig").Model;
pub const State = @import("../models/qwen4/state.zig").State;
pub const Hyper = @import("../models/qwen4/hyper.zig").Hyper;
pub const devstep = @import("../text_generation/one_step/devstep.zig");
pub const Dev = devstep.Dev;
pub const prefill = @import("prefill.zig");
const hyper = @import("../models/qwen4/hyper.zig");
const attn = @import("../attention/sparse/attn.zig");
pub const moe = @import("../experts/choosing/moe.zig");
pub const xpf = @import("experts/xpf.zig");
const exact = @import("../text_generation/many_chats/exact.zig");
pub const xc = @import("experts/xpf_cost.zig");
pub const PfAttn = @import("../attention/sparse/pf_attn.zig").PfAttn;
pub const PfSel = @import("../attention/sparse/pf_sel.zig").PfSel;
const ttft = @import("ttft.zig");
const pp = @import("pf_prof.zig");
const xcache = @import("../experts/vram_cache/xcache.zig");
const bpx = @import("../experts/loading/bpx.zig");
const pf_marks = @import("pf_marks.zig");
const adding = @import("prefill_dev/adding.zig");
const embedding = @import("prefill_dev/embedding.zig");
const planning = @import("prefill_dev/planning.zig");
const routing = @import("prefill_dev/routing.zig");
const streaming = @import("prefill_dev/streaming.zig");
const buffers = @import("prefill_dev/buffers.zig");
pub const Bufs = buffers.Bufs;
pub const PendingInj = adding.PendingInj;
pub const preAdd = adding.preAdd;
pub const finishPending = adding.finishPending;
pub const inject = adding.inject;
pub const pleOnDev = embedding.pleOnDev;
const embedToGpu = embedding.embedToGpu;
const fitBytes = buffers.fitBytes;
const fit = buffers.fit;
const attnParts = buffers.attnParts;
pub const mayLend = buffers.mayLend;
pub const streamCap = buffers.streamCap;
const GatherBy = routing.GatherBy;
const keepsMirror = buffers.keepsMirror;
const keptMirror = buffers.keptMirror;
pub const releaseLong = buffers.releaseLong;
pub const dropSel = buffers.dropSel;
pub const dropLent = buffers.dropLent;
const giveBack = buffers.giveBack;
pub const endBufs = buffers.endBufs;
pub const dropKept = buffers.dropKept;
const Owed = routing.Owed;
const rowsAhead = planning.rowsAhead;
const routeN = routing.routeN;
const routedOnGpuRes = routing.routedOnGpuRes;
const routedOnGpu = routing.routedOnGpu;
pub const Plan = planning.Plan;
const promptMs = planning.promptMs;
const promptMsAt = planning.promptMsAt;
const streamPays = planning.streamPays;
const nearPays = planning.nearPays;
const expertBytes = planning.expertBytes;
pub const resCount = planning.resCount;
const chunkPlan = planning.chunkPlan;
const streamDriverBytes = planning.streamDriverBytes;
const streamDriverBytesRes = planning.streamDriverBytesRes;
const streamer = streaming.streamer;
pub const Ptr = hal.DevPtr;
pub const off = Dev.off;
pub const grid = Dev.grid;

/// hyper.pre for n tokens: x gets the mixed inputs, inj the inject weights if wanted.
pub fn pre(d: *Dev, b: *Bufs, c: anytype, h: *const Hyper, norm: Ptr, n: usize, with_inject: bool) !void {
    return preAdd(d, b, c, h, norm, n, with_inject, null);
}

/// Tokens a slice of a chunk's hyper-connections (0: the chunk whole); ZINC_HC_SLICE. The
/// experts want a big chunk, these steps a small one: the norms, the gate and the int8 copy
/// are used up inside a slice, so every slice writes the same few MB again and they stay in
/// the GPU's cache. The tokens do not meet here.
pub var hc_slice: usize = 0;

/// Tests: hc_slice for the runs that follow (null: the switch, else none).
pub var hc_slice_pin: ?usize = null;

/// Feed `tokens` into st through the GPU-resident trunk (same result as prefill.run). The
/// chunk's last row comes down, and a sink's rows (Sink.tail of them).
pub fn run(m: *const Model, st: *State, d: *Dev, tokens: []const u32, per_in: usize, sink: ?prefill.Sink) !void {
    const rt = @import("../experts/choosing/route_trace.zig");
    const was = rt.prefill;
    rt.prefill = true;
    defer rt.prefill = was;
    if (hal.metal) hal.Backend.atWork(true);
    defer if (hal.metal) hal.Backend.atWork(false);
    const slice_was = hc_slice;
    hc_slice = if (st.taps != null) 0 else hc_slice_pin orelse debug_env.hcSlice() / 64 * 64; // (taps read the chunk's norms and gate)
    defer hc_slice = slice_was;
    const c = &m.cfg;
    const H = c.hidden_size;
    const H4 = H * c.hc_count;
    const E = c.num_experts;
    const gpu = d.gpu;
    const t_setup = ttft.now();
    var laps = ttft.Laps.begin();
    split_off = !debug_env.pfSplit();
    route_off = !debug_env.pfRoute();
    embed_gpu_off = !debug_env.pfEmbedGpu();
    const prof0 = Prof.take(st, gpu);
    defer Prof.take(st, gpu).since(prof0);
    try gpu.segEnd();
    const graphs = gpu.graphs_on;
    gpu.graphs_on = false; // chunk sizes vary
    defer gpu.graphs_on = graphs;
    gpu.bf_tc = true; // a bf16 trunk's GEMMs on the tensor cores
    defer gpu.bf_tc = false;
    // decode's attention mirror is rebuilt from the host after every prefill (push marks it
    // stale): a long prompt takes its VRAM meanwhile (~300 MB at 11K tokens)
    if (tokens.len >= 1024) if (d.ad) |a| if (!keepsMirror(a, st, tokens.len)) a.dropMirror();
    if (tokens.len >= 512) @import("../speculative_decoding/checking/verify_dev.zig").dropLong(d);
    if (tokens.len >= keep_mirror_below) _ = @import("../attention/sparse/attn_dev.zig").dropIdle();
    // (from the start: the prompt's first buffers would take the mirror already)
    @import("../attention/sparse/attn_dev.zig").lent = keptMirror(d, st, tokens.len) != null;
    defer @import("../attention/sparse/attn_dev.zig").lent = false;
    // unmap empty or barely-populated decode cache slabs during prefill so chunkPlan gets 4K chunks without lending lm_head
    var xc_slabs: usize = 0;
    if (tokens.len >= 512 and @import("../experts/vram_cache/xadapt.zig").active == null) if (d.xc) |xc_| {
        try xc_.finishFills();
        const empty = xc_.s.fills == 0;
        const sparse = tokens.len >= 2048 and xc_.s.fills <= 32;
        const tight = tokens.len >= 2048 and @import("../memory_planner/placement.zig").avail(gpu) < (2400 << 20);
        if (!xc_.region.fixed and xc_.region.mapped > 0 and xc_.s.n_pending == 0 and (empty or sparse or tight)) {
            const prev = xc_.region.mapped;
            hal.Backend.syncStream(gpu.stream) catch {};
            if (xc_.fstream != null) hal.Backend.syncStream(xc_.fstream) catch {};
            if (xc_.region.resize(0)) |_| {
                if (!empty) {
                    for (0..xc_.s.total()) |sl| xc_.s.evict(sl);
                }
                xc_slabs = prev;
            } else |_| {}
        }
    };
    const b = &d.pf;
    defer if (xc_slabs > 0) {
        const xc_ = d.xc.?;
        xc_.region.resize(xc_slabs) catch {
            gpu.dropSlots();
            b.free(d);
            gpu.dropBq();
            d.dropScratch();
            xc_.region.resize(xc_slabs) catch {};
        };
        if (xc_.region.mapped < xc_slabs) {
            const cap_slots = xc_.region.bytes() / xc_.stride;
            var nres_c: usize = 0;
            for (xc_.res) |p| nres_c += @intFromBool(p != 0);
            const non_res = xc_.layers -| nres_c;
            const q = if (non_res > 0) cap_slots / non_res else 0;
            xc_.setQuota(nres_c, q) catch {};
        }
    };
    if (tokens.len >= 1024) if (d.xpf) |x| x.recheckCopy(); // before the plan reads its rates
    const plan = chunkPlan(m, st, d, tokens.len, @max(1, per_in), gpu.lendable(m.lm_head));
    var per = plan.per;
    laps.mark("plan");
    // the PLE rows on their way while the chunks' VRAM is made ready (~160 ms)
    var warm: @import("../engram/ple_warm.zig").Warm = undefined;
    const warming = warm.begin(m, st, tokens, per);
    defer if (warming) warm.stop();
    // the lm_head's VRAM to the expert ring for the prompt (its bytes wait on the host; back
    // before the logits, at the same address): a longer chunk fits beside the trunk
    const t_lend = ttft.now();
    var lent: ?@import("../hardware/gpu.zig").Gpu.Lent = if (plan.lend) gpu.lend(m.lm_head) catch null else null;
    const lend_ns = ttft.now() - t_lend;
    if (lent) |l| xpf.lent = .{ .dev = l.dev, .bytes = l.host.len };
    defer if (lent) |l| { // (an error: the streamer released first, below)
        xpf.lent = null;
        gpu.restore(l, false) catch restoreFailed(gpu, m);
    };
    defer if (st.pf_ahead == 0) gpu.dropLentCopy();
    errdefer gpu.dropLentCopy();
    @import("../experts/vram_cache/xadapt.zig").claimStep();
    laps.mark("lend");
    // the last slice's K/V and keys, if this one's longer chunks cannot use them: the plan
    // counted their VRAM as free (12-19: held until take() below, they had 4096-token chunks
    // refused, or the selection, and with it attention, on the CPU for the slice)
    if (tokens.len + st.pf_ahead >= PfAttn.min_tokens) {
        const total = st.pos + tokens.len + st.pf_ahead;
        PfAttn.dropStale(&d.pfa, st, gpu, total, @min(tokens.len, per));
        PfSel.dropStale(&d.pfs, st, gpu, total, @min(tokens.len, per));
    }
    // the chunk's VRAM before any chunk runs (so none fails halfway, its state half-advanced),
    // halved while short (another process, the desktop); none at all: the caller's host path.
    // Plan first: mirrors and the expert cache give back what the chunk has yet to take
    // before it allocates (the oom_hook shrinks once here, not on a mid-chunk refusal); what
    // is held (buffers, a mirror, a kept slice's K/V) is not asked for again (D5).
    {
        const need = fitBytes(d, b, c, @min(tokens.len, per));
        const free = @import("../memory_planner/placement.zig").avail(gpu);
        if (need > free) {
            if (hal.oom_hook) |h| _ = h(@intCast(need - free)); // (the kept mirror goes first)
            if (d.ad) |a| a.dropMirror();
        }
    }
    laps.mark("room");
    if (d.pf_kept != null and b.cap < @min(tokens.len, per)) giveBack(d); // (else both sets at once)
    while (true) {
        if (fit(d, b, c, @min(tokens.len, per))) |_| break else |e| {
            if (e != error.GpuOom) return e;
            if (per <= 64) return error.NoVramForPrefill; // (nothing ran: the host path may)
            std.debug.print("zn: prefill: no VRAM for {d}-token chunks ({d} MB free); trying {d}\n", .{ per, gpu.freeVram() >> 20, pf_cut.less(per) });
            per = pf_cut.less(per);
        }
    }
    laps.mark("buffers");
    var arena = std.heap.ArenaAllocator.init(st.allocator);
    defer arena.deinit();
    @import("../hardware/gpu.zig").noteVram(.prefill);
    var ch = try prefill.Chunk.init(arena.allocator(), m, @min(tokens.len, per));
    ch.mb.prefill = true; // xtier: a real prefill chunk, off the decode decay clock
    // raised chunks' buffers go back to decode afterwards (int8 slots may point into them),
    // the GEMMs' F16 copy and the GDN scratch too (~50 KB a token: ~200 MB at 4096).
    // More of the prompt to come (pf_ahead): kept for the next slice, whose setup they were most
    // of (12-22: 120-170 ms of ~160 for 4,096 tokens, every slice); endBufs gives them back
    const raised = b.cap > per_in and (per > per_in or d.pf_kept != null);
    d.pf_kept = if (raised and st.pf_ahead > 0 and per > per_in) st else null;
    errdefer if (raised) giveBack(d);
    defer if (d.pf_kept != null) gpu.dropSlots() else if (raised) giveBack(d);
    var xrx: @import("experts/pf_xcache.zig").Scratch = .{}; // short chunks' cached experts (B4)
    defer xrx.deinit(d, arena.allocator());
    const row = prefill.row;
    const q_dim = c.num_heads * c.head_dim;
    const kv_dim = c.num_kv_heads * c.head_dim;
    const idn = (c.idx_heads + 1) * c.idx_head_dim;

    const own = st.streams;
    defer st.streams = own;
    // the GDN state goes up once and comes back once (was 4 MB a layer a chunk); on an error
    // too, so a disconnect between chunks keeps a consistent state to resume from.
    // pull any decode-resident PLE rings before d.push invalidates d.ple_state; during prefill
    // PLE rings stay resident in VRAM across chunks and are pulled once on exit/error.
    laps.mark("host");
    try d.plePull(st);
    try d.push(st);
    laps.mark("state");
    pp.begin(gpu.stream);
    defer pp.report(tokens.len);
    d.gdn_on_dev = true;
    defer d.gdn_on_dev = false;
    errdefer d.pull(st) catch {};
    errdefer d.plePull(st) catch {};
    // attention first: it takes more off the CPU than the streamed experts
    const ahead = st.pf_ahead;
    const total = st.pos + tokens.len + ahead;
    // at long context decode's mirror (rebuilt after the prompt anyway) gives up its VRAM
    if (total > long_from) {
        if (d.ad) |x| if (!keepsMirror(x, st, tokens.len)) x.dropMirror();
        if (tokens.len >= 1024 and keptMirror(d, st, tokens.len) == null) _ = @import("../attention/sparse/attn_dev.zig").dropIdle();
    }
    // (leaving the expert ring its least: fewer K/V slots, not CPU experts)
    const n_res = resCount(m, d);
    // (16 MB: the driver rounds each buffer up)
    const leave = if (xpf.Opts.fromEnv()) |o| (if (plan.stream and @min(tokens.len, per) >= o.min_tokens and !d.xpf_off) streamDriverBytesRes(c, @max(@min(tokens.len, per), streamCap(d)), if (lent) |l| l.host.len else 0, n_res < m.layers.len, false) + xpf.spare() - (300 << 20) + (16 << 20) else 0) else 0;
    // decode's expert cache (serve) gives back what attention's K/V (with the reserve it sizes
    // its slots by), the selection's keys and the ring have yet to take: not a kept copy (D5)
    if (hal.oom_hook) |h| if (tokens.len >= 1024) {
        var n_attn: usize = 0;
        for (c.layer_kinds) |k| n_attn += @intFromBool(k == .indexed_attention);
        const n = @min(tokens.len, per);
        const sel = if (st.kv_f32 or st.trace != null) null else PfSel.takeBytes(d.pfs, st, gpu, c, n_attn, total, n);
        const kv = if (PfAttn.force_gather or st.kv_f32) null else PfAttn.takeBytes(d.pfa, st, gpu, c, n_attn, total, n);
        // (the reserve whenever either makes a new copy, even one smaller than the old)
        const want = (kv orelse 0) + (sel orelse 0) + leave + (if (kv != null or sel != null) @as(u64, 300 << 20) else 0);
        const free = @import("../memory_planner/placement.zig").avail(gpu);
        if (want > free) _ = h(want - free);
    };
    laps.mark("ask");
    // the selection first: index keys are 1/16 of K/V's bytes and take the most CPU time
    const pfs = if (st.kv_f32 or st.trace != null or tokens.len + ahead < PfAttn.min_tokens) null else PfSel.take(&d.pfs, st.allocator, gpu, c, st, total, @min(tokens.len, per)) catch null;
    defer if (ahead == 0 or pfs == null) dropSel(st);
    errdefer dropSel(st);
    const no_pfa = PfAttn.force_gather or st.kv_f32 or tokens.len + ahead < PfAttn.min_tokens;
    // a short prompt on a sound mirror: its rows copy from the card (the copy takes one K/V slot)
    const mir = keptMirror(d, st, tokens.len);
    const pfa = if (no_pfa) null else (PfAttn.take(&d.pfa, st.allocator, gpu, c, st, st.layers, st.pos, total, @min(tokens.len, per), leave, mir != null) catch null) orelse
        if (pfs != null) PfAttn.takeOne(&d.pfa, st.allocator, gpu, c, st, total, @min(tokens.len, per)) catch null else null;
    if (pfa) |x| x.mir = mir;
    if (ttft.on()) std.debug.print("prefill: mirror kept {d}, rows copied from the card so far {d}\n", .{ @intFromBool(mir != null), PfAttn.copied });
    // kept for the prompt's next slice, else its VRAM back to decode
    defer if (ahead == 0 or pfa == null) dropKept(st);
    errdefer dropKept(st);
    defer if (pfa) |x| {
        x.mir = null; // (the mirror may be gone by the next slice)
    };
    // the context's K/V does not fit (or is NVFP4): each layer gathers what its groups need
    // (gathered K/V reads coded rows: an f32 KV takes the CPU's attend)
    const gather_ok = !st.kv_f32;
    const pfg = if (pfa == null and pfs != null and gather_ok) PfAttn.initGather(st.allocator, gpu, c, total, @min(tokens.len, per)) catch null else null;
    defer if (pfg) |x| x.deinit();
    laps.mark("kv");
    const kb = c.idx_budget / @max(1, c.idx_group);
    const stage = if (pfa) |x| x.staged() else null; // pinned: attention in two parts (attnParts)
    const psel = stage orelse try arena.allocator().alloc(u32, @min(tokens.len, per) * kb);
    const tab = try arena.allocator().alloc(f32, @min(tokens.len, per) * c.rotary_dim); // qprep's rope
    var xp = if (plan.stream) streamer(m, st, d, @min(tokens.len, per)) else null;
    // the ring refused for VRAM once attention took its share (sized by an estimate): the
    // lm_head lends its VRAM and the ring asks again, rather than the prompt's experts on the
    // CPU (12-18: 85 MB short at 16K tokens in zn serve, ~550 tok/s against ~3,600). Asked of
    // a kept streamer too, on every slice: it gave its ring back after the last one
    const n0 = @min(tokens.len, per);
    const refused = if (xp) |x| n0 >= x.min_tokens and streamPays(x, c, n0) and !try x.takeRing() else xpf.XPf.short;
    if (refused and plan.stream and lent == null and mayLend(gpu, tokens.len)) {
        if (gpu.lend(m.lm_head) catch null) |l| {
            lent = l; // (restored below before the logits, the ring released first)
            xpf.lent = .{ .dev = l.dev, .bytes = l.host.len };
            if (xp == null) xp = streamer(m, st, d, n0); // (a kept one asks at its first chunk)
            lends_after_refusal += 1;
        }
    }
    defer if (xp) |x| x.release(); // its VRAM back to decode
    laps.mark("ring");
    var xw: @import("experts/pf_warm.zig").Warm = .{}; // CPU-path experts read ahead at route
    defer xw.stop();
    var done: usize = 0;
    laps.mark("warm");
    laps.print("setup");
    ttft.add(.setup, t_setup);
    ttft.note(0, 0, (tokens.len + per - 1) / per, if (xp != null and tokens.len >= xp.?.min_tokens) "GPU trunk, streamed experts" else "GPU trunk, CPU experts");
    if (ttft.on()) std.debug.print("prefill: {d} tokens in chunks of {d} (asked {d}), VRAM free {d} MB, attention {s}, experts {s}, streamer {d} slots{s}, lm_head lent {d} MB ({d} ms down)\n", .{ tokens.len, per, per_in, gpu.freeVram() >> 20, if (pfa != null) "GPU" else if (pfg != null) "GPU (gather)" else "CPU", if (plan.stream) "streamed" else "on the CPU (planned)", if (xp) |x| x.R else 0, if (xp) |x| (if (x.carve) " in the lm_head's VRAM" else "") else "", if (lent) |l| l.host.len >> 20 else 0, lend_ns / 1_000_000 });
    while (done < tokens.len) {
        if (warming) warm.advance(done);
        const t_chunk = ttft.now();
        defer ttft.add(.chunks, t_chunk);
        const chunk = tokens[done..][0..pf_cut.next(tokens.len - done, per)];
        const n = chunk.len;
        const p0 = st.pos;
        var mk = pf_marks.Chunk.begin(st.allocator, st, p0, n, p0 + tokens.len - done);
        defer mk.deinit();
        try embedToGpu(d, st, m.embed, chunk, p0, ch.streams, b.x, b.streams, H, c.hc_count);
        if (st.taps) |tp| try tp.ensureDev(gpu, n);
        pp.mark(.embed);
        const gpu_prep = pfa != null and pfs != null and attn.batched(n) and !st.kv_f32 and pfa.?.canGpuPrep() and pfs.?.canGpuPrep(c.rotary_dim);
        if (gpu_prep) {
            const r2 = c.rotary_dim / 2;
            for (0..n) |t| st.ropeAt(st.pos3(p0 + t), tab[t * 2 * r2 ..][0..r2], tab[t * 2 * r2 + r2 ..][0..r2]);
            try pfa.?.setTab(tab, n);
        }
        if (xp) |x| x.near = nearPays(x, c, n);
        // (a short tail whose copy would cost more than the CPU's experts: on the CPU; resident layers still run on GPU)
        const want_stream = if (xp) |x| x.spans.len > 0 and n >= x.min_tokens and streamPays(x, c, n) else false;
        const want_res = if (xp) |x| x.n_res > 0 and n >= x.min_tokens else false;
        const on_gpu = if (xp) |x| (want_stream or want_res) and try x.beginMode(n, want_stream) else false;
        if (ttft.on()) std.debug.print("  chunk at {d}: {d} tokens, experts on the GPU {d} of {d} ({d} layers resident)\n", .{ done, n, if (on_gpu and want_stream and xp.?.ring != 0) xp.?.eg else 0, E, if (on_gpu) xp.?.n_res else 0 });
        var pending_inj: ?PendingInj = null;
        // an attention layer's new rows, on their way to the host: stored once its experts run
        var owed: ?Owed = null;
        for (m.layers, st.layers, 0..) |*layer, *ls, li| {
            if (layer.ple) |*p| {
                if (pending_inj) |pj| {
                    try finishPending(d, b, c, n, pj);
                    pending_inj = null;
                    pp.mark(.hyper);
                }
                try plePart(c, st, d, b, p, &ls.ple.?, li, &ch, chunk, &mk, false);
                pp.mark(.ple);
            }
            try preAdd(d, b, c, &layer.attn_hc, d.attn_norm[li], n, true, pending_inj);
            pending_inj = null;
            if (st.taps) |tp| try tp.capture(gpu, d.k.mix, li, n, c.hc_count, b.normed, b.gate);
            pp.mark(.hyper);
            switch (layer.kind) {
                .linear_attention => {
                    const g = &layer.gdn.?;
                    try gpu.mmDevEach(&.{ g.qkv, g.z, g.a, g.b }, n, b.x, &.{ b.raw, b.z, b.ga, b.gb });
                    pp.mark(.gdn_mm);
                    const t0 = @import("../hardware/gpu.zig").Gpu.now();
                    try mk.gdnRun(d, c, li, &ls.gdn.?, n, b.raw, b.z, b.ga, b.gb, b.o, b.qkv);
                    st.prof.gdn += @import("../hardware/gpu.zig").Gpu.now() - t0;
                    pp.mark(.gdn);
                    try gpu.mmDev(g.out, n, b.o, b.y);
                    pp.mark(.gdn_mm);
                },
                .indexed_attention => {
                    const a = &layer.attn.?;
                    try gpu.mmDevEach(&.{ a.q, a.k, a.v, a.idx }, n, b.x, &.{ b.pq, b.pk, b.pv, b.pi });
                    pp.mark(.attn_mm);
                    const on_dev = pfa != null and pfa.?.has(li) and attn.batched(n);
                    const gsel = pfs != null and attn.batched(n);
                    const t0 = @import("../hardware/gpu.zig").Gpu.now();
                    if (on_dev and gsel and gpu_prep and try pfa.?.kvPrep(li, &ls.attn.?, p0, n, b.pk, b.pv, a.k_norm1p)) {
                        try pfa.?.qprep(b.pq, a.q_norm1p, &.{}, n);
                        const ginfo = try pfs.?.prepAndSelectDev(li, &ls.attn.?, p0, n, b.pi, pfa.?.tab, pfa.?.nrmIdxQ(), pfa.?.nrmIdxK(), a.idx_q1p, a.idx_k1p, pfa.?.rot, pfa.?.eps, st, ch.iq[0 .. n * idn]);
                        try pfa.?.attendDev(li, p0, n, pfs.?.rows(0), b.o, 0);
                        st.prof.attn += @import("../hardware/gpu.zig").Gpu.now() - t0;
                        pp.mark(.attn);
                        try gpu.mmDev(a.o, n, b.o, b.y);
                        pp.mark(.attn_mm);
                        const kv_rb = switch (st.kv_codec) {
                            .nvfp4 => ls.attn.?.k4.row_bytes,
                            .int8 => ls.attn.?.k8.row_bytes,
                            else => ls.attn.?.k.row_bytes,
                        };
                        const later = on_gpu and xp.?.hasRes(li) and rowsAhead(c.top_k);
                        if (if (later) try pfa.?.kvSend(n, kv_rb, pfs.?.sendBytes(n, ginfo)) else null) |to| {
                            try pfs.?.groupsSend(li, n, b.pi, ginfo, to.dev);
                            owed = .{ .info = ginfo, .from = to.host };
                        } else {
                            try pfa.?.kvFetchHost(li, &ls.attn.?, st.allocator, st.pool, p0, n);
                            try pfs.?.fetchGroupsHost(li, &ls.attn.?, st.allocator, p0, n, b.pi, st, ginfo, ch.iq[0 .. n * idn]);
                        }
                        st.pos = p0 + n - 1;
                        st.ropeAt(st.pos3(st.pos), st.cos, st.sin);
                    } else {
                        if (!on_dev) try gpu.get(ch.qg[0 .. n * 2 * q_dim], b.pq); // (else they stay: qprep)
                        try gpu.get(ch.kk[0 .. n * kv_dim], b.pk);
                        try gpu.get(ch.vv[0 .. n * kv_dim], b.pv);
                        try gpu.get(ch.iq[0 .. n * idn], b.pi);
                        if (on_dev) {
                            try attn.chunkPrep(c, st, a, &ls.attn.?, p0, n, ch.qg, ch.kk[0 .. n * kv_dim], ch.vv[0 .. n * kv_dim], ch.iq[0 .. n * idn], ch.o[0..0], tab);
                            ttft.addInner(.attn_prep, @import("../hardware/gpu.zig").Gpu.now() - t0);
                            pp.mark(.attn_cpu);
                            try pfa.?.qprep(b.pq, a.q_norm1p, tab, n);
                            if (gsel) { // groups and attention all on the GPU
                                try pfa.?.kvUp(li, &ls.attn.?, p0, n);
                                try pfs.?.select(li, &ls.attn.?.groups, p0, n, ch.iq[0 .. n * idn], 0, n);
                                try pfa.?.attendDev(li, p0, n, pfs.?.rows(0), b.o, 0);
                            } else try attnParts(c, st, pfa.?, &ls.attn.?, li, p0, n, ch.iq[0 .. n * idn], psel, b.o, stage != null);
                        } else if (gsel) { // the GPU's groups; gathered K/V on the GPU, else the CPU
                            var gb: GatherBy = .{ .s = pfs.?, .x = pfg, .out = b.o, .codec = st.kv_codec, .pool = st.pool };
                            if (!try attn.chunkBy(c, st, a, &ls.attn.?, li, p0, n, ch.qg[0 .. n * 2 * q_dim], ch.kk[0 .. n * kv_dim], ch.vv[0 .. n * kv_dim], ch.iq[0 .. n * idn], ch.o[0 .. n * q_dim], &gb))
                                try gpu.put(b.o, ch.o[0 .. n * q_dim]);
                        } else {
                            try attn.chunk(c, st, a, &ls.attn.?, li, p0, n, ch.qg[0 .. n * 2 * q_dim], ch.kk[0 .. n * kv_dim], ch.vv[0 .. n * kv_dim], ch.iq[0 .. n * idn], ch.o[0 .. n * q_dim]);
                            try gpu.put(b.o, ch.o[0 .. n * q_dim]);
                        }
                        st.prof.attn += @import("../hardware/gpu.zig").Gpu.now() - t0;
                        pp.mark(.attn);
                        try gpu.mmDev(a.o, n, b.o, b.y);
                        pp.mark(.attn_mm);
                    }
                },
            }
            try preAdd(d, b, c, &layer.mlp_hc, d.mlp_norm[li], n, true, .{ .y = b.y });
            pp.mark(.hyper);
            const mo = &layer.moe;
            // resident layers: the picks first, and the shared expert while the host sorts them
            var ahead_rt = false;
            if (on_gpu and xp.?.hasRes(li) and rowsAhead(c.top_k)) {
                try gpu.mmDevEach(&.{mo.router}, n, b.x, &.{b.logits});
                try routeN(c, gpu, b, n);
                ahead_rt = try xp.?.routeAhead(n, b.rsel, b.rw);
                gpu.sameRows();
                try gpu.mmDevEach(&.{ mo.sh_gate, mo.sh_up, mo.sh_scale }, n, b.x, &.{ b.sg, b.su, b.scale });
            } else try gpu.mmDevEach(&.{ mo.router, mo.sh_gate, mo.sh_up, mo.sh_scale }, n, b.x, &.{ b.logits, b.sg, b.su, b.scale });
            var sg = b.sg;
            var su = b.su;
            var S: u32 = @intCast(c.shared_inter * n);
            var ps = [_]?*anyopaque{ &sg, &su, &S };
            try gpu.launch(d.k.silu_mul, grid(S), .{ 256, 1, 1 }, 0, &ps);
            try gpu.mmDev(mo.sh_down, n, b.sg, b.shy);
            pp.mark(.moe_mm);
            if (on_gpu and xp.?.hasRes(li)) {
                try routedOnGpuRes(c, st, xp.?, &ch, b, li, n, ahead_rt);
                if (owed) |o| { // (the picks came down behind these rows)
                    try gpu.segEnd();
                    if (ahead_rt) try hal.Backend.recordEvent(xp.?.ev_go, gpu.stream) else try hal.Backend.syncStream(gpu.stream);
                    try pfa.?.kvLand(li, &ls.attn.?, st.allocator, st.pool, p0, n, true);
                    try pfs.?.groupsLand(li, &ls.attn.?, st.allocator, p0, n, st, o.info, o.from);
                    owed = null;
                }
            } else if (on_gpu and want_stream and xp.?.ring != 0 and xp.?.has(li)) {
                try routedOnGpu(c, st, mo, xp.?, &ch, b, li, n);
            } else if (n <= 255 and @import("experts/pf_xcache.zig").usable(d, c, st, mo, li) and xrx.ok(d, arena.allocator(), H, @min(255, tokens.len, per))) {
                // short chunk: the VRAM cache's hits beside the CPU's misses (B4), same bits
                try gpu.get(ch.xs[0 .. n * H], b.x);
                try gpu.get(ch.mb.logits[0 .. n * E], b.logits);
                if (!st.bf16_experts) if (mo.bp) |bp| if (st.pool) |pl| @import("experts/pf_xcache.zig").warm(&xw, pl.io, d.xc.?, li, bp, ch.mb.logits[0 .. n * E], n, c.top_k); // not what VRAM serves
                const tm = @import("../hardware/gpu.zig").Gpu.now();
                _ = try @import("experts/pf_xcache.zig").run(d, c, st, mo, li, n, &ch, b, &xrx.rx.?);
                st.prof.moe += @import("../hardware/gpu.zig").Gpu.now() - tm;
                pp.mark(.xcpu);
            } else {
                try gpu.get(ch.xs[0 .. n * H], b.x);
                try gpu.get(ch.mb.logits[0 .. n * E], b.logits);
                if (!st.bf16_experts) if (mo.bp) |bp| if (st.pool) |pl| xw.layer(pl.io, li, bp, ch.mb.logits[0 .. n * E], n, c.top_k);
                const tm = @import("../hardware/gpu.zig").Gpu.now();
                moe.batchRouted(c, st, mo, li, &ch.mb, n, ch.xs[0 .. n * H], ch.ys[0 .. n * H]);
                st.prof.moe += @import("../hardware/gpu.zig").Gpu.now() - tm;
                try gpu.put(b.y, ch.ys[0 .. n * H]);
                pp.mark(.xcpu);
            }
            if (li + 1 < m.layers.len and m.layers[li + 1].ple == null) {
                pending_inj = .{ .y = b.y, .shy = b.shy, .scale = b.scale };
            } else {
                try finishPending(d, b, c, n, .{ .y = b.y, .shy = b.shy, .scale = b.scale });
                pp.mark(.hyper);
            }
        }
        if (pending_inj) |pj| {
            try finishPending(d, b, c, n, pj);
            pp.mark(.hyper);
        }
        if (st.taps) |tp| {
            try tp.fetch(gpu, n);
            if (tp.slot(m.layers.len) != null) { // the final mix, of the last token alone
                try gpu.get(own[0..H4], b.streams + (n - 1) * H4 * 4);
                st.streams = own;
                hyper.pre(c, st, &m.mixer, st.x[0..H], null);
                tp.put(m.layers.len, n - 1, st.x[0..H]);
            }
        }
        if (sink) |s| {
            const skip = if (s.tail > 0) n -| s.tail else 0; // (32 KB a row, 134 MB a chunk)
            try gpu.get(ch.streams[skip * H4 .. n * H4], b.streams + skip * H4 * 4);
            pp.mark(.out);
            pp.fold();
            s.put(chunk, ch.streams[0 .. n * H4]);
            @memcpy(own, row(ch.streams, n - 1, H4));
        } else {
            try gpu.get(own[0..H4], b.streams + (n - 1) * H4 * 4);
            pp.mark(.out);
            pp.fold();
        }
        st.streams = own;
        if (done + n >= tokens.len or st.chunk_hook != null) if (hal.metal) { // (where a step makes it: the same bits)
            var last = b.*;
            last.streams += (n - 1) * H4 * 4;
            try pre(d, &last, c, &m.mixer, d.mixer_norm, 1, false);
            try gpu.get(st.x[0..H], b.x);
        } else hyper.pre(c, st, &m.mixer, st.x[0..H], null);
        st.pos = p0 + n;
        done += n;
        mk.finish(st, p0, c.idx_group);
        if (st.chunk_hook) |h| { // (other streams may step meanwhile: mm_bf16's sums for them)
            try d.plePull(st);
            gpu.bf_tc = false;
            defer gpu.bf_tc = true;
            try h.f(h.ctx);
        }
        @import("../hardware/gpu.zig").noteVram(.prefill);
    }
    const t_fin = ttft.now();
    defer ttft.add(.finish, t_fin);
    if (lent) |l| { // the streamer's writes done first (release syncs its streams)
        if (xp) |x| x.release();
        lent = null;
        xpf.lent = null;
        const t0 = ttft.now();
        gpu.restore(l, ahead > 0) catch |e| { // (its region dropped: no garbage read as the lm_head)
            restoreFailed(gpu, m);
            return e;
        };
        if (ttft.on()) std.debug.print("prefill: lm_head back in VRAM in {d} ms\n", .{(ttft.now() - t0) / 1_000_000});
    }
    try d.plePull(st);
    try d.pull(st);
    @import("../hardware/gpu.zig").noteVram(.finish);
}

/// The lm_head's bytes did not go back up: its region goes (the device step then fails as
/// not resident, loudly, rather than reading what the ring left there).
fn restoreFailed(gpu: anytype, m: *const Model) void {
    gpu.failed = true;
    @import("../hardware/hal.zig").noteRetired(error.GpuTransferFailed); // the lm_head could not go back up
    gpu.drop(m.lm_head);
    std.debug.print("zn: prefill: the lm_head could not go back to VRAM\n", .{});
}

/// The kernels of a drafted round's PLE step with the processor's bits (CUDA), looked up once.
pub fn pleExact(c: anytype, d: *Dev) bool {
    if (c.hidden_size > 2048) return false; // (k_ple_norms_x's shared memory)
    if (d.k_ple_x == null) {
        var k: [3]hal.Func = undefined;
        for (&k, [_][:0]const u8{ "k_ple_norms_x", "k_ple_conv_x", "k_ple_ring_x" }) |*f, name| f.* = d.gpu.func(name) catch return false;
        d.k_ple_x = k;
    }
    return true;
}

/// n rows' PLE step on the device from key and value: streams and pd.ring take what n calls of
/// ple.zig's core would give them, bit for bit. next0 is the VRAM word with the ring position
/// before the rows; cin ([n][hc*H]) takes the rows' conv inputs.
pub fn pleRows(gpu: anytype, k: [3]hal.Func, pd: anytype, next0: Ptr, streams: Ptr, key: Ptr, value: Ptr, cin: Ptr, H: usize, hc: usize, eps: f32, K: usize, dil: usize, n: usize) !void {
    var p_st = streams;
    var p_key = key;
    var p_val = value;
    var p_k1p = pd.key1p;
    var p_q1p = pd.query1p;
    var p_c1p = pd.conv1p;
    var p_cin = cin;
    var Hu: u32 = @intCast(H);
    var hcu: u32 = @intCast(hc);
    var e = eps;
    var pn = [_]?*anyopaque{ &p_st, &p_key, &p_val, &p_k1p, &p_q1p, &p_c1p, &p_cin, &Hu, &hcu, &e };
    try gpu.launch(k[0], .{ @intCast(n), hcu, 1 }, .{ 256, 1, 1 }, 0, &pn);

    const H4 = H * hc;
    var p_cw = pd.convw;
    var p_ring = pd.ring;
    var p_next = next0;
    var frames: u32 = @intCast(pd.frames);
    var H4u: u32 = @intCast(H4);
    var Ku: u32 = @intCast(K);
    var du: u32 = @intCast(dil);
    var nu: u32 = @intCast(n);
    var pc = [_]?*anyopaque{ &p_st, &p_key, &p_cin, &p_cw, &p_ring, &p_next, &frames, &H4u, &Ku, &du, &nu };
    try gpu.launch(k[1], .{ @intCast((H4 + 255) / 256), @intCast((n + 7) / 8), 1 }, .{ 256, 1, 1 }, 0, &pc);

    var pr = [_]?*anyopaque{ &p_cin, &p_ring, &p_next, &frames, &H4u, &nu };
    try gpu.launch(k[2], .{ @intCast((H4 + 255) / 256), @intCast(@min(n, pd.frames)), 1 }, .{ 256, 1, 1 }, 0, &pr);
}

/// prefill.plePart on the GPU: streams stay in VRAM (no 434 MB/chunk PCIe roundtrip);
/// only the gathered embeddings and the tiny conv ring cross PCIe. Falls back to CPU if needed.
pub fn plePart(c: anytype, st: *State, d: *Dev, b: *Bufs, p: anytype, ps: anytype, li: usize, ch: *prefill.Chunk, chunk: []const u32, mk: *pf_marks.Chunk, same_bits: bool) !void {
    const H = c.hidden_size;
    const H4 = H * c.hc_count;
    const E = c.ple_embed_dim;
    const n = chunk.len;
    const gpu = d.gpu;
    // the ring and the token history at the chunk's restart points
    var was: [@import("../engram/ple.zig").max_hist]u32 = undefined;
    @memcpy(was[0..ps.hist.len], ps.hist);
    const before = was[0..ps.hist.len];
    const next0_ = ps.next;
    const nf = ps.ring.len / H4;
    if (E > H or gpu.find(p.key) == null or gpu.find(p.value) == null) {
        const synced = try d.plePullLayer(st, li);
        try gpu.get(ch.streams[0 .. n * H4], b.streams);
        try mk.pleBefore(li, .{ .host = ps.ring }, nf);
        prefill.plePart(c, st, p, ps, ch, chunk);
        try mk.pleAfter(li, before, chunk, next0_, .{ .host = ch.gate }, nf, H4);
        if (synced) try d.plePushLayer(st, li);
        try gpu.put(b.streams, ch.streams[0 .. n * H4]);
        return;
    }
    const t0 = @import("../hardware/gpu.zig").Gpu.now();
    defer st.prof.ple += @import("../hardware/gpu.zig").Gpu.now() - t0;
    @import("../engram/ple.zig").gatherChunk(c, st, p, ps, chunk, ch.emb[0 .. n * E]);
    // (same_bits: pleExact and pleOnDev said yes, so pledev[li] is there; the position goes up here,
    // not as a parameter: a graph replays only for the same parameters)
    var next0_at: Ptr = undefined;
    if (same_bits) {
        next0_at = off(d.pledev[li].?.emb, E);
        d.ple_next0[0] = @bitCast(@as(u32, @intCast(ps.next)));
        try gpu.put(next0_at, &d.ple_next0);
    }
    try gpu.put(b.x, ch.emb[0 .. n * E]);
    // (same_bits: key and value as the host step's matmats, too)
    if (same_bits) try gpu.mmDevAsHost(&.{ p.key, p.value }, n, b.x, &.{ b.normed, b.y }) else try gpu.mmDevEach(&.{ p.key, p.value }, n, b.x, &.{ b.normed, b.y });
    if (!hal.metal and p.kernel <= 16 and !d.k_ple_pf_off) {
        const fresh = d.pledev[li] == null;
        if (d.pleLayer(c, p, ps, li)) |pd| {
            if (d.k_ple_pf == null) {
                const k0 = gpu.func("k_ple_norms_n") catch null;
                const k1 = gpu.func("k_ple_conv_n") catch null;
                const k2 = gpu.func("k_ple_ring_n") catch null;
                if (k0 != null and k1 != null and k2 != null) d.k_ple_pf = .{ k0.?, k1.?, k2.? } else d.k_ple_pf_off = true;
            }
            if (d.k_ple_pf) |kp| {
                try d.pleClaim(st, pd, ps, fresh);
                try mk.pleBefore(li, .{ .dev = .{ .gpu = gpu, .p = pd.ring } }, nf);
                if (same_bits) {
                    try pleRows(gpu, d.k_ple_x.?, pd, next0_at, b.streams, b.normed, b.y, b.gate, H, c.hc_count, c.rms_norm_eps, p.kernel, p.dilation, n);
                    ps.next = (ps.next + n) % pd.frames;
                    try mk.pleAfter(li, before, chunk, next0_, .{ .dev = .{ .gpu = gpu, .p = b.gate } }, nf, H4);
                    return;
                }
                var p_st = b.streams;
                var p_key = b.normed;
                var p_val = b.y;
                var p_k1p = pd.key1p;
                var p_q1p = pd.query1p;
                var p_c1p = pd.conv1p;
                var p_cin = b.gate; // aliased to qkv (H4 floats/tok), free before GDN/attn
                var Hu: u32 = @intCast(H);
                var hcu: u32 = @intCast(c.hc_count);
                var eps: f32 = c.rms_norm_eps;
                var pn = [_]?*anyopaque{ &p_st, &p_key, &p_val, &p_k1p, &p_q1p, &p_c1p, &p_cin, &Hu, &hcu, &eps };
                try gpu.launch(kp[0], .{ @intCast(n), hcu, 1 }, .{ 256, 1, 1 }, 0, &pn);

                var p_cw = pd.convw;
                var p_ring = pd.ring;
                var next0: u32 = @intCast(ps.next);
                var frames: u32 = @intCast(pd.frames);
                var H4u: u32 = @intCast(H4);
                var Ku: u32 = @intCast(p.kernel);
                var dil: u32 = @intCast(p.dilation);
                var nu: u32 = @intCast(n);
                var pc = [_]?*anyopaque{ &p_st, &p_key, &p_cin, &p_cw, &p_ring, &next0, &frames, &H4u, &Ku, &dil, &nu };
                try gpu.launch(kp[1], .{ @intCast((H4 + 255) / 256), @intCast((n + 7) / 8), 1 }, .{ 256, 1, 1 }, 0, &pc);

                const keep: u32 = @intCast(@min(n, pd.frames));
                var pr = [_]?*anyopaque{ &p_cin, &p_ring, &next0, &frames, &H4u, &nu };
                try gpu.launch(kp[2], .{ @intCast((H4 + 255) / 256), keep, 1 }, .{ 256, 1, 1 }, 0, &pr);

                ps.next = (ps.next + n) % pd.frames;
                try mk.pleAfter(li, before, chunk, next0_, .{ .dev = .{ .gpu = gpu, .p = b.gate } }, nf, H4);
                return;
            }
        } else |_| {}
    }
    const synced = try d.plePullLayer(st, li);
    try gpu.get(ch.streams[0 .. n * H4], b.streams);
    try gpu.get(ch.pkey[0 .. n * H4], b.normed);
    try gpu.get(ch.pval[0 .. n * H], b.y);
    try mk.pleBefore(li, .{ .host = ps.ring }, nf);
    @import("../engram/ple.zig").coreChunk(c, p, ps, st.pool, ch.streams[0 .. n * H4], ch.pkey[0 .. n * H4], ch.pval[0 .. n * H], n, ch.gate[0 .. n * H4]);
    try mk.pleAfter(li, before, chunk, next0_, .{ .host = ch.gate }, nf, H4);
    if (synced) try d.plePushLayer(st, li);
    try gpu.put(b.streams, ch.streams[0 .. n * H4]);
}

/// Tests: tokens a chunk, as ZINC_PREFILL_CHUNK.
pub var pin: ?usize = null;
/// Prompts shorter than this keep the lm_head where it is (tests lower it).
pub var lend_min: usize = 1024;
/// Prompts whose ring was refused and then fit in the lent lm_head (tests read it).
pub var lends_after_refusal: usize = 0;

/// ZINC_PF_SPLIT=0: attention's groups and GPU work in one part (A/B).
pub var split_off = false;
/// ZINC_PF_ROUTE=0: streamed experts' routing on the CPU from the logits (A/B).
var route_off = false;
/// ZINC_INJ_RMS4=1 opt-in: k_inject_rms_q4 (and its sm_120 twin) sum in a different
/// order than the loop path, so both stay off until the env asks for them. preAdd reads
/// injRms4Enabled() directly: round/batch calls never set inj_rms4_off, and its stale
/// false default let them run the fast kernels whatever the env said.
pub fn injRms4Enabled() bool {
    const v = libc.getenv("ZINC_INJ_RMS4") orelse return false;
    return !std.mem.eql(u8, std.mem.span(v), "0");
}
/// ZINC_PF_EMBED_GPU=0: disable compact GPU embed expand (A/B).
pub var embed_gpu_off = false;

/// Context past which a prefill frees decode's mirror first.
pub var long_from: usize = 16384;
/// A prompt shorter than this leaves serve's kept mirror (attn_dev.idle) in VRAM: a follow-up then sends
/// only its own rows. Longer ones want the room for their chunks (past long_from from 1024 tokens on).
pub var keep_mirror_below: usize = 4096;

/// Prefill's inner timers at a point, for ZINC_TTFT_PROF's breakdown.
const Prof = struct {
    busy: u64,
    moe: u64,
    attn: u64,
    gdn: u64,
    ple: u64,
    hyper: u64,
    fn take(st: *const State, gpu: anytype) Prof {
        const p = st.prof;
        return .{ .busy = gpu.busy_ns, .moe = p.moe, .attn = p.attn, .gdn = p.gdn, .ple = p.ple, .hyper = p.hyper };
    }
    fn since(now_: Prof, then: Prof) void {
        ttft.addInner(.gpu_wait, now_.busy - then.busy);
        ttft.addInner(.experts, now_.moe - then.moe);
        ttft.addInner(.attn, now_.attn - then.attn);
        ttft.addInner(.gdn, now_.gdn - then.gdn);
        ttft.addInner(.ple, now_.ple - then.ple);
        ttft.addInner(.hyper, now_.hyper - then.hyper);
    }
};

/// b.y = layer li's routed experts for the chunk: routed on the CPU, experts [0, eg)
/// streamed to the GPU, the rest on the CPU meanwhile.
/// Whether k_route_n picks the experts (ad_route holds 32 a token; ZINC_PF_ROUTE=0: no).
pub fn gpuRoutes(k: usize) bool {
    return !route_off and k <= 32;
}

/// The streamer's rates, and how many of a layer's experts the cache holds.
pub const Rates = struct {
    k: xc.Cost,
    held: f32 = 0,

    pub fn of(xs: ?*const xpf.XPf) Rates {
        return if (xs) |x| .{ .k = x.rates(), .held = x.heldMean() } else .{ .k = xc.Cost.fromEnv() };
    }
};

/// What a prompt's every pass after the first costs a layer beside layerMs: the same 4,096 tokens took 500 to
/// 600 ms longer as 3,072 + 1,024 (40 layers, 3070 Ti), of which layerMs knows 30 to 110.
pub const pass_ms: f64 = 10;

/// The model's streamed expert bytes when its formats are not BP3/Q4 (xpf.Opts.q46), set by
/// chunkPlan for its shape (hidden, inter, bytes); null: BP3/Q4.
pub var plan_xb: ?[3]usize = null;

/// Modelled ms of lending the lm_head (down and back up, pageable, ~10 GB/s each way).
const lend_ms_per_gb: f64 = 200;

/// What a plan is chosen from (chunkPlan reads it off the card and the state).
pub const Room = struct {
    free: u64, // with what prefill holds and the cache gives back
    tok: usize, // bytes of buffers a token of the chunk
    n_tok: usize,
    per: usize, // the caller's chunk
    cap: usize, // tokens of the conversation once the prompt is read
    n_attn: usize,
    layers: usize,
    n_res: usize = 0,
    head: usize = 0, // bytes the lm_head can lend
    stream_from: ?usize = 256, // null: no streaming
    spare: u64 = 300 << 20, // what the ring's grant leaves free (xpf.spare)
    copy_kept: bool = false, // the lm_head's bytes are on the host from the slice before
    kept: Kept = .{},

    /// Held from the slice before, for chunks up to so many tokens: a shorter one uses it at its full size.
    const Kept = struct { buf: usize = 0, stream: usize = 0, kv_n: usize = 0, kv: u64 = 0, sel_n: usize = 0, sel: u64 = 0 };
};

pub fn choose(k: Rates, c: anytype, r: Room) Plan {
    const need_ring = r.n_res < r.layers;
    // (none fits: the caller's chunk, the streamer and attention asking for themselves)
    var best: Plan = .{ .per = r.per, .stream = r.stream_from != null };
    var best_ms = std.math.inf(f64);
    const cands = [_]usize{ 4096, 3072, 2048, 1536, 1024, 768 };
    for ([_]bool{ true, false }) |stream| {
        if (stream and r.stream_from == null) continue;
        for ([_]bool{ false, true }) |lend| {
            if (lend and !(stream and r.head > 0 and need_ring)) continue;
            const lent: usize = if (lend) r.head else 0;
            for (0..cands.len + 1) |i| {
                const cand = if (i < cands.len) cands[i] else r.per; // (the caller's last)
                if (i < cands.len and cand <= r.per) continue;
                // attention at its least (a slot of K/V: layers take turns sending theirs up)
                const kv = if (cand <= r.kept.kv_n) r.kept.kv else PfAttn.slotBytes(c, 1, r.n_attn, r.cap, cand);
                const sel = if (cand <= r.kept.sel_n) r.kept.sel else PfSel.bytes(c, r.n_attn, r.cap, cand);
                const xp = if (stream and cand >= r.stream_from.?) streamDriverBytesRes(c, @max(cand, r.kept.stream), lent, need_ring, false) else 0;
                // (attention leaves 300 MB free, the driver's ring its planner's keep; 50 MB of slack)
                if (@max(cand, r.kept.buf) * r.tok + xp + kv + sel + (if (xp > 0) r.spare else 300 << 20) + (50 << 20) > r.free) continue;
                const n = @min(cand, r.n_tok);
                const eff_layers = if (stream) r.layers - r.n_res else r.layers;
                var ms = promptMsAt(k, c, r.n_tok, n, eff_layers, stream);
                if (lend) ms += lend_ms_per_gb * @as(f64, if (r.copy_kept) 0.5 else 1) * @as(f64, @floatFromInt(r.head)) / 1e9;
                if (ms < best_ms) {
                    best_ms = ms;
                    best = .{ .per = n, .stream = stream, .lend = lend };
                }
                break; // (the largest that fits)
            }
        }
    }
    return best;
}

test "chunk buffers that run out of memory partway are all freed" {
    const testing = std.testing;
    const Gpu = @import("../hardware/gpu.zig").Gpu;
    const gpu = Gpu.init(testing.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var d: Dev = undefined;
    d.gpu = gpu;
    const c = .{ .hidden_size = 64, .hc_count = 2, .num_v_heads = 2, .v_head_dim = 8, .num_heads = 2, .head_dim = 8, .num_kv_heads = 1, .num_k_heads = 1, .k_head_dim = 8, .hc_lowrank = 4, .idx_heads = 1, .idx_head_dim = 8, .num_experts = 4, .shared_inter = 16, .top_k = 2 };
    var b: Bufs = .{};
    // allocF32 takes a host buffer from gpu.gpa: the sixth buffer fails
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 5 });
    gpu.gpa = failing.allocator();
    const r = b.ensure(&d, c, 3);
    gpu.gpa = testing.allocator;
    try testing.expectError(error.OutOfMemory, r);
    for (b.all()) |p| try testing.expectEqual(@as(Ptr, 0), p.*);
    // a host OOM is not a VRAM grow failure: it must not be logged as one
    // (the 192-byte 'fragmentation?' line in test-gpu runs)
    try testing.expectEqual(@as(u64, 0), @import("../hardware/hal.zig").growFails("prefill_dev.ensure").n);
    try b.ensure(&d, c, 3);
    try testing.expectEqual(@as(usize, 3), b.cap);
    b.free(&d);
}

test "the plan's yardstick at the real shape: streaming pays at any chunk; a lent lm_head holds the ring" {
    const testing = std.testing;
    const c = .{ .hidden_size = 2048, .moe_inter = 512, .top_k = 8, .num_experts = 256 };
    // (xpf_cost: the CPU reads each expert's weights, ~40 us, however few tokens it has)
    for ([_]usize{ 64, 512, 4096 }) |n| try testing.expect(streamPays(null, c, n));
    // 11K tokens: 4 chunks of 3072 streamed beat 11 of 1024, and the CPU's experts at 4096
    try testing.expect(promptMs(null, c, 11089, 3072, 40, true) < promptMs(null, c, 11089, 1024, 40, true));
    try testing.expect(promptMs(null, c, 11089, 1024, 40, true) < promptMs(null, c, 11089, 4096, 40, false));
    // the bf16 lm_head (1017 MB) holds a layer's ring and its buffers at 2048; with gu aliased
    // into yk, int8's 500 MB holds both at 2048, and at 4096 a ring of half a layer beside them
    try testing.expectEqual(@as(u64, 0), streamDriverBytes(c, 2048, 1017 << 20));
    try testing.expectEqual(@as(u64, 0), streamDriverBytes(c, 2048, 500 << 20));
    const ring = 256 * expertBytes(c);
    try testing.expectEqual(@as(u64, 0), streamDriverBytes(c, 4096, 500 << 20));
    try testing.expectEqual(streamDriverBytes(c, 4096, 0) - ring, streamDriverBytes(c, 4096, 300 << 20));
}

test "chunkPlan/leave keep exactly one 300MB reserve (PR75 e7c391ee double-count fix)" {
    const testing = std.testing;
    const c = .{ .hidden_size = 2048, .moe_inter = 512, .top_k = 8, .num_experts = 256 };
    // the no-reserve form must be exactly the with-reserve form minus 300MB (or 0 when lent covers it)
    const with_res = streamDriverBytesRes(c, 2048, 0, true, true);
    const no_res = streamDriverBytesRes(c, 2048, 0, true, false);
    try testing.expectEqual(with_res -| (300 << 20), no_res);
    const with_res2 = streamDriverBytesRes(c, 2048, 500 << 20, true, true);
    const no_res2 = streamDriverBytesRes(c, 2048, 500 << 20, true, false);
    try testing.expectEqual(with_res2 -| (300 << 20), no_res2);
}
