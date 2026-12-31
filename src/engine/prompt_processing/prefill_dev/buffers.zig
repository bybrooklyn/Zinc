//! A chunk's memory on the card: found, lent, given back.
const hal = @import("../../hardware/hal.zig");
pub const State = @import("../../models/qwen4/state.zig").State;
pub const attn = @import("../../attention/sparse/attn.zig");
pub const PfAttn = @import("../../attention/sparse/pf_attn.zig").PfAttn;
const prefill_dev = @import("../prefill_dev.zig");
pub const Dev = prefill_dev.Dev;
pub const Ptr = prefill_dev.Ptr;

/// Device buffers for chunks of up to `cap` tokens.
pub const Bufs = struct {
    cap: usize = 0,
    streams: Ptr = 0,
    normed: Ptr = 0,
    rank: Ptr = 0,
    gate: Ptr = 0,
    x: Ptr = 0,
    y: Ptr = 0,
    inj: Ptr = 0,
    raw: Ptr = 0,
    z: Ptr = 0,
    ga: Ptr = 0,
    gb: Ptr = 0,
    o: Ptr = 0,
    pq: Ptr = 0,
    pk: Ptr = 0,
    pv: Ptr = 0,
    pi: Ptr = 0,
    logits: Ptr = 0,
    sg: Ptr = 0,
    su: Ptr = 0,
    scale: Ptr = 0,
    shy: Ptr = 0,
    qkv: Ptr = 0,
    rsel: Ptr = 0, // [n][top_k] experts and weights (k_route_n)
    rw: Ptr = 0,

    pub fn all(b: *Bufs) [24]*Ptr {
        return .{ &b.streams, &b.normed, &b.rank, &b.gate, &b.x, &b.y, &b.inj, &b.raw, &b.z, &b.ga, &b.gb, &b.o, &b.pq, &b.pk, &b.pv, &b.pi, &b.logits, &b.sg, &b.su, &b.scale, &b.shy, &b.qkv, &b.rsel, &b.rw };
    }

    /// [buffer, host]: buffers kept in another's VRAM, their uses never overlapping (normed,
    /// rank and gate live inside pre; raw from GDN projections to the core, qkv inside it,
    /// z in GDN only, pq/pk/pv/pi in prefill attention only; logits/sg/su/shy stay separate
    /// because batch_pp overlaps one half's MoE with the other half's trunk).
    const aliases = [_][2]usize{
        .{ 1, 7 }, // normed -> raw
        .{ 3, 21 }, // gate -> qkv
        .{ 12, 7 }, // pq -> raw
        .{ 13, 21 }, // pk -> qkv
        .{ 15, 8 }, // pi -> z
        .{ 2, 14 }, // rank -> pv
    };

    fn aliased(i: usize) bool {
        for (aliases) |a| if (a[0] == i) return true;
        return false;
    }

    pub fn free(b: *Bufs, d: *Dev) void {
        for (b.all(), 0..) |p, i| {
            if (p.* != 0 and !aliased(i)) d.gpu.freeDev(p.*);
            p.* = 0;
        }
        b.cap = 0;
        d.pf_kept = null;
    }

    pub fn ensure(b: *Bufs, d: *Dev, c: anytype, n: usize) !void {
        if (n <= b.cap) return;
        // alloc-before-free: a refused grow keeps the old set (contents are scratch).
        var np: [24]Ptr = @splat(0);
        for (b.all(), allocSizes(c), 0..) |_, sz, i| {
            if (aliased(i)) continue;
            np[i] = d.gpu.allocFor(.prefill, n * sz) catch |e| {
                hal.noteGrowFail("prefill_dev.ensure", n * sz * 4, e);
                for (np) |q| if (q != 0) d.gpu.freeDev(q);
                return e;
            };
        }
        b.free(d);
        const ps = b.all();
        for (ps, np) |p, q| p.* = q;
        for (aliases) |a| ps[a[0]].* = ps[a[1]].*;
        b.cap = n;
    }

    /// VRAM ensure(n) has yet to take: a whole new set past `cap` (made before the old goes).
    pub fn growBytes(b: *const Bufs, c: anytype, n: usize) u64 {
        if (n <= b.cap) return 0;
        var need: u64 = 0;
        for (allocSizes(c)) |sz| need += 4 * sz * n;
        return need;
    }

    /// Floats a token each buffer takes (0: aliased; hosts sized for their guests).
    pub fn allocSizes(c: anytype) [24]usize {
        var s = sizes(c);
        for (aliases) |a| {
            s[a[1]] = @max(s[a[1]], s[a[0]]);
            s[a[0]] = 0;
        }
        return s;
    }

    /// Floats a token in each buffer.
    pub fn sizes(c: anytype) [24]usize {
        const H = c.hidden_size;
        const H4 = H * c.hc_count;
        const vd = c.num_v_heads * c.v_head_dim;
        const q_dim = c.num_heads * c.head_dim;
        const kv_dim = c.num_kv_heads * c.head_dim;
        const cd = 2 * c.num_k_heads * c.k_head_dim + vd;
        return .{ H4, H4, c.hc_lowrank, H4, H, H, c.hc_count, cd, vd, c.num_v_heads, c.num_v_heads, @max(vd, q_dim), 2 * q_dim, kv_dim, kv_dim, (c.idx_heads + 1) * c.idx_head_dim, c.num_experts, c.shared_inter, c.shared_inter, 1, H, cd, c.top_k, c.top_k };
    }
};

/// VRAM fit(d, b, c, n) has yet to take: past what is held, a whole new set of the buffers,
/// the F16 copy (its scales a sixteenth) and the GDN scratch (each made before the old goes).
pub fn fitBytes(d: *const Dev, b: *const Bufs, c: anytype, n: usize) u64 {
    const bq = 2 * n * c.hidden_size * c.hc_count;
    const scr = Dev.scratchLen(c.num_v_heads, n);
    return b.growBytes(c, n) + (if (bq > d.gpu.bcap) bq + bq / 16 else 0) + (if (scr > d.scr_cap) 4 * scr else 0);
}

/// The buffers for chunks of n, the GEMMs' input copy (F16 of the widest input) and the GDN
/// core's scratch; on a refusal the buffers go back.
pub fn fit(d: *Dev, b: *Bufs, c: anytype, n: usize) !void {
    if (hal.ctxDead()) return error.NoVramForPrefill; // a dead context: the host path
    errdefer b.free(d);
    try b.ensure(d, c, n);
    try d.gpu.ensureBq(2 * n * c.hidden_size * c.hc_count);
    try d.gdnScratch(c.num_v_heads, n);
}

/// Groups (on the CPU: ZINC_PF_GSEL=0, or tracing) and GPU attention of a chunk prepared
/// (queries on the GPU, qprep); staged (pinned), in two parts: the second half's groups
/// are picked while the GPU attends the first.
pub fn attnParts(c: anytype, st: *State, x: *PfAttn, as: *attn.AttnState, li: usize, p0: usize, n: usize, iq: []const f32, sel: []u32, out: Ptr, staged: bool) !void {
    const kb = c.idx_budget / c.idx_group;
    const h = if (staged and n >= 128 and !prefill_dev.split_off) n / 2 else n;
    try x.kvUp(li, as, p0, n); // all of it first: K/V from pageable RAM may wait on the stream
    var at: usize = 0;
    while (at < n) {
        const cnt = if (at == 0) h else n - h;
        try attn.chunkSelPart(c, st, as, li, p0, n, iq, sel, at, cnt);
        try x.attend(li, p0 + at, cnt, &.{}, &.{}, sel[at * kb ..], out, at);
        at += cnt;
    }
}

/// Whether n_tok tokens are worth lending the lm_head: from lend_min; fewer too (a prompt's short last
/// slice), when the slice before left a copy on the host and only the way back up is to pay.
pub fn mayLend(gpu: *const @import("../../hardware/gpu.zig").Gpu, n_tok: usize) bool {
    return n_tok >= prefill_dev.lend_min or gpu.lent_copy != null;
}

/// Tokens the kept streamer's buffers are for (0: none kept): a shorter chunk uses them as they are.
pub fn streamCap(d: *const Dev) usize {
    return if (d.xpf) |x| x.cap else 0;
}

/// A prompt shorter than keep_mirror_below keeps st's sound mirror on the card (its K/V rows copy
/// from there into the prefill's attention, and decode then sends only the new rows).
pub fn keepsMirror(a: *const @import("../../attention/sparse/attn_dev.zig").AttnDev, st: *const State, n: usize) bool {
    return n < prefill_dev.keep_mirror_below and @import("../../attention/sparse/attn_dev.zig").AttnDev.soundFor(a, st);
}

/// The sound mirror of st a short prompt keeps: Dev's, else the one serve kept between requests (idle).
pub fn keptMirror(d: *Dev, st: *const State, n: usize) ?*@import("../../attention/sparse/attn_dev.zig").AttnDev {
    if (d.ad) |a| if (keepsMirror(a, st, n)) return a;
    const a = @import("../../attention/sparse/attn_dev.zig").idle orelse return null;
    return if (keepsMirror(a, st, n)) a else null;
}

/// A retired conversation's long-context mirror grant back to the planner.
pub fn releaseLong(st: *const State) void {
    const d = st.trunk orelse return;
    const a = d.ad orelse return;
    if (a.st == st) a.releaseLong();
}

/// Free the selection's device keys kept for st's next slice.
pub fn dropSel(st: *const State) void {
    const d = st.trunk orelse return;
    const x = d.pfs orelse return;
    if (x.owner != @as(*const anyopaque, st)) return;
    x.deinit();
    d.pfs = null;
}

/// Free the lm_head's host copy kept for the prompt's next slice (a prompt cut short).
pub fn dropLent(st: *const State) void {
    if (st.trunk) |d| d.gpu.dropLentCopy();
}

/// A chunk's buffers, the GEMMs' input copy and the GDN scratch back to decode.
pub fn giveBack(d: *Dev) void {
    d.gpu.dropSlots(); // (int8 slots may point into them)
    d.pf.free(d);
    d.gpu.dropBq();
    d.dropScratch();
}

/// giveBack where a prompt's next slice may never come, or another request wants the room.
pub fn endBufs(st: *const State) void {
    const d = st.trunk orelse return;
    if (d.pf_kept != null) giveBack(d);
}

/// Free attention's device K/V kept for st's next slice (a prompt cut short).
pub fn dropKept(st: *const State) void {
    const d = st.trunk orelse return;
    const x = d.pfa orelse return;
    if (x.owner != @as(*const anyopaque, st)) return;
    x.deinit();
    d.pfa = null;
}
