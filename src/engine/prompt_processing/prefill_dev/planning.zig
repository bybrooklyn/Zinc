//! How large a chunk is, and what of the experts streams.
const debug_env = @import("debug_env");
const std = @import("std");
const hal = @import("../../hardware/hal.zig");
pub const Model = @import("../../models/qwen4/model.zig").Model;
pub const State = @import("../../models/qwen4/state.zig").State;
pub const xpf = @import("../experts/xpf.zig");
const exact = @import("../../text_generation/many_chats/exact.zig");
pub const xc = @import("../experts/xpf_cost.zig");
pub const PfAttn = @import("../../attention/sparse/pf_attn.zig").PfAttn;
pub const PfSel = @import("../../attention/sparse/pf_sel.zig").PfSel;
const ttft = @import("../ttft.zig");
const prefill_dev = @import("../prefill_dev.zig");
const buffers = @import("buffers.zig");
pub const Dev = prefill_dev.Dev;
pub const Bufs = buffers.Bufs;
pub const mayLend = buffers.mayLend;
pub const streamCap = buffers.streamCap;
const gpuRoutes = prefill_dev.gpuRoutes;
const Rates = prefill_dev.Rates;
const pass_ms = prefill_dev.pass_ms;
const Room = prefill_dev.Room;
const choose = prefill_dev.choose;

/// Whether a resident layer's picks and new K/V come down while the GPU goes on
/// (ZINC_PF_AHEAD=0: it waits for each, as before).
pub fn rowsAhead(k: usize) bool {
    return hal.vulkan() and debug_env.pfAhead() and gpuRoutes(k);
}

/// A prompt's chunks: tokens each, whether the routed experts may stream to the GPU, and
/// whether the lm_head's VRAM is lent to the streamer meanwhile.
pub const Plan = struct { per: usize, stream: bool = true, lend: bool = false };

/// Modelled ms of a layer of a chunk of n (xpf_cost.zig at the streamer's rates, its CPU's
/// calibrated by the shares it ran): the experts streamed at the GPU share it would pick, or
/// all on the CPU; routing uniform (the plan comes before any chunk's).
fn layerMs(xs: ?*const xpf.XPf, c: anytype, n: usize, stream: bool) f64 {
    return layerMsAt(Rates.of(xs), c, n, stream);
}

fn layerMsAt(r: Rates, c: anytype, n: usize, stream: bool) f64 {
    const E = c.num_experts;
    if (E > 1024 or n == 0) return 0;
    const k = r.k;
    const s = xc.Shape.of(E, c.top_k, c.hidden_size, c.moe_inter, expertBytes(c));
    var u: [1024]f32 = undefined;
    var id: [1024]u16 = undefined;
    @memset(u[0..E], 1 / @as(f32, @floatFromInt(E)));
    for (id[0..E], 0..) |*v, e| v.* = @intCast(e);
    if (!stream) return xc.layerMs(k, s, u[0..E], n, 0, 0, 0);
    const pe = @max(1, @min(E, if (xpf.Opts.fromEnv()) |o| o.piece else 32));
    const held = r.held; // a cache at the plan's streamer: its held experts off the copy term
    const eg = xc.pick(k, s, u[0..E], id[0..E], n, pe, .id, held);
    return xc.layerMs(k, s, u[0..E], n, eg, xc.runsOf(id[0..E], eg, pe), xc.heldShare(held, eg));
}

/// Modelled ms of a prompt of n_tok in chunks of per, every layer.
pub fn promptMs(xs: ?*const xpf.XPf, c: anytype, n_tok: usize, per: usize, layers: usize, stream: bool) f64 {
    return promptMsAt(Rates.of(xs), c, n_tok, per, layers, stream);
}

pub fn promptMsAt(r: Rates, c: anytype, n_tok: usize, per: usize, layers: usize, stream: bool) f64 {
    var ms = @as(f64, @floatFromInt(n_tok / per)) * layerMsAt(r, c, per, stream);
    if (n_tok % per > 0) ms += layerMsAt(r, c, n_tok % per, stream);
    ms += pass_ms * @as(f64, @floatFromInt((n_tok -| 1) / per));
    return ms * @as(f64, @floatFromInt(layers));
}

/// Whether a chunk of n streams its experts at less modelled time than the CPU takes them.
pub fn streamPays(xs: ?*const xpf.XPf, c: anytype, n: usize) bool {
    if (exact.on()) return true;
    return layerMs(xs, c, n, true) < layerMs(xs, c, n, false);
}

/// Whether a chunk of n takes the experts the VRAM cache holds from there. Those copies run on
/// the kernels' stream: a full chunk's kernels hide the copy from RAM, and it only loses by them.
pub fn nearPays(x: *const xpf.XPf, c: anytype, n: usize) bool {
    const k = x.rates();
    const copy = @as(f64, @floatFromInt(c.num_experts * expertBytes(c))) / (k.copy_gbs * 1e3);
    return copy > 0.5 * (k.trunk_us + k.gpu_us) * @as(f64, @floatFromInt(n)); // (us a layer)
}

/// Bytes of a routed expert in the streamed formats (BP3 gate_up, Q4 down, their scales).
pub fn expertBytes(c: anytype) usize {
    if (prefill_dev.plan_xb) |b| if (b[0] == c.hidden_size and b[1] == c.moe_inter) return b[2];
    const H = c.hidden_size;
    const I = c.moe_inter;
    return 2 * I / 8 * (H / 128) * 384 + 2 * I * (H / 128) * 2 + H / 8 * (I / 128) * 512 + H * (I / 128) * 2;
}

/// The chunk plan: ZINC_PREFILL_CHUNK pins the tokens a chunk; else the caller's, raised
/// (768 to 4096) when VRAM holds the bigger buffers beside attention's K/V (one slot: layers
/// take turns) and the streamer's least (a layer of ring and its work buffers). Each way to
/// run the prompt (experts streamed or on the CPU, the lm_head lent to the ring or not) gets
/// its largest chunk; the least modelled time wins.
/// `head`: bytes the lm_head would lend (0: none).
pub fn resCount(m: *const Model, d: *const Dev) usize {
    if (hal.metal) return 0;
    const xc_ = d.xc orelse return 0;
    const c = &m.cfg;
    var n: usize = 0;
    for (m.layers, 0..) |*l, li| {
        if (xc_.resident(li) and xpf.resEligible(l.moe.bp, c.num_experts, c.hidden_size, c.moe_inter)) n += 1;
    }
    return n;
}

pub fn chunkPlan(m: *const Model, st: *const State, d: *Dev, n_tok: usize, per: usize, head: usize) Plan {
    prefill_dev.plan_xb = modelExpertBytes(m);
    const can_lend = head > 0 and mayLend(d.gpu, n_tok);
    const pinned: ?usize = if (std.c.getenv("ZINC_PREFILL_CHUNK")) |v| @max(1, std.fmt.parseInt(usize, std.mem.span(v), 10) catch per) else prefill_dev.pin orelse if (exact.on()) exact.chunk else null;
    const hooks = st.calib != null or st.collect != null or st.weight_probe != null or st.bf16_experts;
    const opts = xpf.Opts.fromEnv();
    const can_stream = !d.xpf_off and !hooks and opts != null;
    // a Mac: the caller's chunk, the experts on the CPU (no streaming kernels; nothing to stream to)
    if (hal.metal) return .{ .per = pinned orelse per, .stream = false };
    // (every layer resident: no ring to lend the lm_head's VRAM to; measured on Vulkan only)
    if (pinned) |pc| return .{ .per = pc, .lend = can_stream and can_lend and n_tok > pc and !(hal.vulkan() and resCount(m, d) == m.layers.len) };
    if (per < 256 or n_tok <= per or hooks) return .{ .per = per };
    const c = &m.cfg;
    const H = c.hidden_size;
    var buf: usize = 0;
    for (Bufs.allocSizes(c)) |sz| buf += 4 * sz;
    // the GEMMs' F16 inputs and the GDN core's scratch, a token
    const tok = buf + 2 * H * c.hc_count + 4 * c.num_v_heads * (2 * 128 + 1);
    var n_attn: usize = 0;
    for (c.layer_kinds) |k| n_attn += @intFromBool(k == .indexed_attention);
    const held = if (d.pfa) |x| PfAttn.slotBytes(c, x.slots, n_attn, x.cap, x.n_cap) else 0;
    const held_sel = if (d.pfs) |x| PfSel.bytes(c, n_attn, x.cap, x.n_cap) else 0;
    // (with decode's expert cache: what it gives back on a refusal, hal.oom_hook)
    const cache = if (hal.oom_hook != null) if (@import("../../experts/vram_cache/xadapt.zig").active) |a| a.x.heldBytes() else 0 else 0;
    const held_scr = d.gpu.bcap + d.gpu.bcap / 16 + 4 * d.scr_cap;
    const free = @import("../../memory_planner/placement.zig").avail(d.gpu) + d.pf.cap * buf + held_scr + held + held_sel + cache;
    const total = st.pos + n_tok + st.pf_ahead;
    const r: Room = .{
        .free = free,
        .tok = tok,
        .n_tok = n_tok,
        .per = per,
        .cap = total,
        .n_attn = n_attn,
        .layers = m.layers.len,
        .n_res = resCount(m, d),
        .head = if (can_lend) head else 0,
        .stream_from = if (can_stream) opts.?.min_tokens else null,
        .spare = xpf.spare(),
        .copy_kept = d.gpu.lent_copy != null,
        .kept = .{
            .buf = d.pf.cap,
            .stream = streamCap(d),
            .kv_n = if (d.pfa) |x| if (PfAttn.takeBytes(x, st, d.gpu, c, n_attn, total, 1) == null) x.n_cap else 0 else 0,
            .kv = held,
            .sel_n = if (d.pfs) |x| if (PfSel.takeBytes(x, st, d.gpu, c, n_attn, total, 1) == null) x.n_cap else 0 else 0,
            .sel = held_sel,
        },
    };
    const best = choose(Rates.of(d.xpf), c, r);
    if (ttft.on()) std.debug.print("  plan: {d} MB = free {d} + chunk buffers {d} + scratch {d} + k/v {d} + keys {d} + expert cache {d}; chunks of {d}{s}{s}, cpu x{d:.2}\n", .{ free >> 20, @import("../../memory_planner/placement.zig").avail(d.gpu) >> 20, d.pf.cap * buf >> 20, held_scr >> 20, held >> 20, held_sel >> 20, cache >> 20, best.per, if (best.stream) ", streamed" else "", if (best.lend) ", lm_head lent" else "", if (d.xpf) |x| x.cpu_k else 1 });
    return best;
}

fn modelExpertBytes(m: *const Model) ?[3]usize {
    const c = &m.cfg;
    var layers: [256]?@import("../../experts/loading/bpx.zig").Layer = undefined;
    if (m.layers.len > layers.len) return null;
    for (m.layers, layers[0..m.layers.len]) |*l, *o| o.* = l.moe.bp;
    const b = xpf.expertBytesOf(layers[0..m.layers.len], c.num_experts, c.hidden_size, c.moe_inter) orelse return null;
    return .{ c.hidden_size, c.moe_inter, b };
}

/// VRAM the expert streamer asks the driver for, at chunks of n with `lent` bytes lent
/// (xpf.acquire's carving: ring and work buffers there if they fit, else the ring alone):
/// a layer of ring, its work buffers, and the 300 MB it leaves free.
pub fn streamDriverBytes(c: anytype, n: usize, lent: usize) u64 {
    return streamDriverBytesRes(c, n, lent, true, true);
}

pub fn streamDriverBytesRes(c: anytype, n: usize, lent: usize, with_ring: bool, with_reserve: bool) u64 {
    const H = c.hidden_size;
    const I = c.moe_inter;
    const ring = if (with_ring) c.num_experts * expertBytes(c) else 0;
    const gu_b: usize = if (2 * I <= H) 0 else 8 * I;
    const act = n * (H + H / 16 + c.top_k * (gu_b + I + I / 16 + 4 * H + 16));
    const res: u64 = if (with_reserve) (300 << 20) else 0;
    // (acquire takes a ring of half a layer in the lent VRAM, beside the work buffers or alone)
    if ((if (with_ring) ring / 2 else 0) + act + 8 * 256 <= lent) return 0;
    if (with_ring and ring / 2 <= lent) return act + res;
    return ring + act + res;
}
