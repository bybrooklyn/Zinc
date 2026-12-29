//! Prefill attention on the GPU (matvec.cu k_pf_attend; k_pf_attend_tc on cc 8.0+, F16 on
//! the tensor cores, its K/V kept F16 on the device). Queries are normed and roped here
//! (qprep); the CPU keeps K's norms and rope, the cache rows and the group keys
//! (attn.chunkPrep); the indexer's selection is pf_sel.zig's (its groups read in place);
//! each chunk's new K/V rows go up into a device copy held for the prefill, and the output
//! stays in VRAM for the o projection. ZINC_PF_ATTN=0 keeps attention on the CPU. While
//! more of a prompt follows (State.pf_ahead) the copy is kept for the next call (take).
//! Short of VRAM for every layer's K/V (long contexts), fewer slots hold them: a layer whose
//! slot holds another's sends its rows up again (~2 KB a context token), still far cheaper
//! than the CPU's attention.
const debug_env = @import("debug_env");
const std = @import("std");
const int8kv = @import("../../kv_cache/int8kv.zig");
pub const KvCodec = @import("../../models/qwen4/state.zig").KvCodec;
const hal = @import("../../hardware/hal.zig");
pub const B = hal.Backend;
pub const Gpu = @import("../../hardware/gpu.zig").Gpu;
pub const Config = @import("../../models/qwen4/config.zig").Config;
pub const AttnState = @import("attn.zig").AttnState;
pub const State = @import("../../models/qwen4/state.zig").State;
pub const Rows = @import("../../kv_cache/pages.zig").Rows;
pub const Pool = @import("../../hardware/cpu/pool.zig").Pool;
const AttnDev = @import("attn_dev.zig").AttnDev;
const diag = @import("../../hardware/diag.zig");
pub const mem = @import("../../memory_planner/mem.zig");
const gathering = @import("pf_attn/gathering.zig");
const kv_copy = @import("pf_attn/kv_copy.zig");
const attending = @import("pf_attn/attending.zig");
pub const Ptr = hal.DevPtr;

pub const reserve: u64 = 300 << 20; // VRAM left free

/// What of `free` bytes the K/V here may count on, `beside` them the bytes left or spent otherwise.
/// In shared RAM (attn_dev.unified) this copy too keeps to the mirror's share of the plan.
pub fn shared(free: u64, beside: u64) u64 {
    const ad = @import("attn_dev.zig");
    return if (ad.ram_shared) @min(free, ad.plan_grant + beside) else free;
}

test "shared RAM: the prompt's K/V copy keeps to the mirror's share, on a card it may use what is free" {
    const ad = @import("attn_dev.zig");
    const was = .{ ad.ram_shared, ad.plan_grant, ad.max_cap };
    defer ad.ram_shared, ad.plan_grant, ad.max_cap = was;
    ad.ram_shared = false;
    try std.testing.expectEqual(@as(u64, 8 << 30), shared(8 << 30, reserve));
    ad.unified(400 << 20);
    try std.testing.expectEqual((200 << 20) + reserve, shared(8 << 30, reserve));
    try std.testing.expectEqual(@as(u64, 100 << 20), shared(100 << 20, reserve)); // less is free
}

pub const PfAttn = struct {
    gpa: std.mem.Allocator,
    gpu: *Gpu,
    lix: []i32, // model layer -> attention layer, or -1
    kv: []Ptr, // K then V of each slot, [cap][kv_dim] BF16
    have: []usize, // rows up, each slot
    held: []i32, // the attention layer each slot holds, or -1 (layer ix in slot ix % slots)
    slots: usize,
    cap: usize, // tokens of context
    n_cap: usize, // tokens a chunk
    qd: Ptr = 0, // [n][q_dim] queries, then [n][q_dim] gates
    sd: Ptr = 0, // [n][kb] groups
    f: hal.Func = null,
    ftc: hal.Func = null, // k_pf_attend_tc (cc 8.0+), K/V F16 on the device then
    ftc2: hal.Func = null, // k_pf_attend_tc2: 2-token packed MMA for dense prefix
    ftc4: hal.Func = null, // k_pf_attend_tc4: 4-token packed MMA for dense prefix
    ftc2s: hal.Func = null, // k_pf_attend_tc2_sparse: 2-token packed union MMA for sparse chunks
    ftc4s: hal.Func = null, // k_pf_attend_tc4_sparse: 4-token packed union MMA for sparse chunks
    cvt: hal.Func = null, // k_bf16_f16
    fnv4: hal.Func = null, // k_nv4_to_16: decode NVFP4 rows directly to FP16/BF16 on GPU
    fq: hal.Func = null, // k_pf_qprep
    fkv: hal.Func = null, // k_pf_kvprep
    nv4: bool = false, // device K/V sourced from NVFP4 host rows (as.k4/as.v4)
    i8: bool = false, // ... from int8 ones (as.k8/as.v8), unpacked here to BF16
    fi8: hal.Func = null, // k_i8_to_bf16: a kept mirror's int8 rows (copyPrefix)
    nv4_buf: Ptr = 0, // device staging for raw NVFP4 upload chunks
    nv4_cap: usize = 0,
    kv_stage: Ptr = 0, // compact K+V staging for GPU kvprep -> host AttnState download
    kv_stage_cap: usize = 0,
    kv_ring: hal.HostRing = .{}, // kv_stage copied down whole, for its pages (Vulkan)
    tab: Ptr = 0, // [n][rot] cos | sin, for qprep/kvprep/idxprep
    nrm: Ptr = 0, // norm weights: [q hd | k hd | idx_q D | idx_k D]
    idx_d: u32 = 0,
    rot: u32,
    eps: f32,
    nh: u32,
    nkv: u32,
    hd: u32,
    gsz: u32,
    kb: u32,
    owner: ?*const anyopaque = null, // the State whose rows these are (take)
    mir: ?*const AttnDev = null, // the card's mirror of that State (set per slice by prefill): rows [0, p0) come from it
    stage: hal.HostRing = .{}, // pinned groups: a part's upload never waits
    last: []u8 = &.{}, // each layer's last K and V row up, to check they still stand
    // gather mode (initGather): one K/V of cap rows for every layer, each call sending the
    // union of its groups and its recent rows (BF16; NVFP4 hosts decoded)
    gather: bool = false,
    gk: []u16 = &.{}, // staged K rows, then V rows
    gnv4: []u8 = &.{}, // staged raw NVFP4 K rows, then V rows
    gmap: []u32 = &.{}, // group -> its gathered index
    gsrc: []u32 = &.{}, // gathered row -> source token index
    gsel: []u32 = &.{}, // the groups renumbered

    /// Chunk-layers attended here (tests check the path ran).
    pub var calls: usize = 0;
    /// Those whose K/V rows the card made for the host, too (kvPrep; tests).
    pub var prepped: usize = 0;
    /// Prompts shorter than this attend on the CPU (no device K/V to set up; tests lower it).
    pub var min_tokens: usize = 64;
    /// At most this many K/V slots (tests: layers taking turns).
    pub var max_slots: ?usize = null;
    /// Slots that took another layer's rows (tests check the turns happened).
    pub var refills: usize = 0;

    /// Bytes for `cap` tokens of context in chunks of `n`, every layer's K/V resident.
    pub fn bytes(c: *const Config, n_attn: usize, cap: usize, n: usize) u64 {
        return slotBytes(c, n_attn, n_attn, cap, n);
    }

    /// bytes with `slots` layers' K/V resident (the group keys are pf_sel.zig's).
    pub fn slotBytes(c: *const Config, slots: usize, n_attn: usize, cap: usize, n: usize) u64 {
        _ = n_attn;
        const kvd = c.num_kv_heads * c.head_dim;
        return slots * cap * kvd * 4 + n * (8 * c.num_heads * c.head_dim + 4 * (c.idx_budget / c.idx_group) + 4 * c.rotary_dim) + 4 * (2 * c.head_dim + 2 * c.idx_head_dim);
    }

    /// For contexts up to `cap` tokens in chunks of up to `n`; null when off, the shape is
    /// not the kernel's, or VRAM is short (the CPU attends).
    pub fn init(gpa: std.mem.Allocator, gpu: *Gpu, c: *const Config, cap: usize, n: usize) !?*PfAttn {
        return initLeaving(gpa, gpu, c, cap, n, 0);
    }

    /// init that leaves `leave` bytes free beside its reserve (the expert ring's least), with
    /// as many K/V slots as fit (one at least).
    pub fn initLeaving(gpa: std.mem.Allocator, gpu: *Gpu, c: *const Config, cap: usize, n: usize, leave: u64) !?*PfAttn {
        if (!debug_env.pfAttn()) return null;
        const rep = c.num_heads / @max(1, c.num_kv_heads);
        if (c.head_dim % 32 != 0 or c.head_dim > 256 or rep * 32 > 256 or c.num_heads % c.num_kv_heads != 0) return null;
        var n_attn: usize = 0;
        for (c.layer_kinds) |k| n_attn += @intFromBool(k == .indexed_attention);
        if (n_attn == 0) return null;
        const free = shared(@import("../../memory_planner/placement.zig").avail(gpu), reserve + leave);
        var slots = @min(n_attn, max_slots orelse n_attn);
        while (slots > 0 and slotBytes(c, slots, n_attn, cap, n) + reserve + leave > free) slots -= 1;
        if (slots == 0) {
            diag.set("prefill attention wants {d} MB of VRAM, {d} MB free", .{ slotBytes(c, 1, n_attn, cap, n) >> 20, free >> 20 });
            return null;
        }
        const x = try gpa.create(PfAttn);
        x.* = .{ .gpa = gpa, .gpu = gpu, .lix = &.{}, .kv = &.{}, .have = &.{}, .held = &.{}, .slots = slots, .cap = cap, .n_cap = n, .idx_d = @intCast(c.idx_head_dim), .nh = @intCast(c.num_heads), .nkv = @intCast(c.num_kv_heads), .hd = @intCast(c.head_dim), .gsz = @intCast(c.idx_group), .rot = @intCast(c.rotary_dim), .eps = c.rms_norm_eps, .kb = @intCast(c.idx_budget / c.idx_group) };
        errdefer x.deinit();
        x.lix = try gpa.alloc(i32, c.layer_kinds.len);
        var i: i32 = 0;
        for (c.layer_kinds, x.lix) |k, *l| {
            l.* = if (k == .indexed_attention) i else -1;
            i += @intFromBool(k == .indexed_attention);
        }
        x.kv = try gpa.alloc(Ptr, 2 * slots);
        @memset(x.kv, 0);
        x.have = try gpa.alloc(usize, slots);
        @memset(x.have, 0);
        x.held = try gpa.alloc(i32, slots);
        @memset(x.held, -1);
        x.last = try gpa.alloc(u8, n_attn * 4 * c.num_kv_heads * c.head_dim);
        const rb = cap * c.num_kv_heads * c.head_dim * 2;
        for (x.kv) |*p| p.* = try B.allocFor(.prefill, rb);
        x.qd = try B.allocFor(.prefill, n * 8 * c.num_heads * c.head_dim);
        x.sd = try B.allocFor(.prefill, n * 4 * x.kb);
        x.f = try gpu.func("k_pf_attend");
        if (rep == 8 and c.head_dim == 256 and tcOn()) {
            if (try gpu.func80("k_pf_attend_tc")) |f| {
                x.ftc = f;
                x.ftc2 = (try gpu.func80("k_pf_attend_tc2")) orelse null;
                x.ftc4 = (try gpu.func80("k_pf_attend_tc4")) orelse null;
                x.ftc2s = (try gpu.func80("k_pf_attend_tc2_sparse")) orelse null;
                x.ftc4s = (try gpu.func80("k_pf_attend_tc4_sparse")) orelse null;
                x.cvt = (try gpu.func80("k_bf16_f16")).?;
            } else if (hal.vulkan()) {
                if (gpu.func("k_pf_attend_tc") catch null) |f| {
                    x.ftc = f;
                    x.ftc2 = gpu.func("k_pf_attend_tc2") catch null;
                    x.ftc4 = gpu.func("k_pf_attend_tc4") catch null;
                    x.ftc2s = gpu.func("k_pf_attend_tc2_sparse") catch null;
                    x.ftc4s = gpu.func("k_pf_attend_tc4_sparse") catch null;
                    x.cvt = try gpu.func("k_bf16_f16");
                }
            }
        }
        x.fq = try gpu.func("k_pf_qprep");
        x.fkv = gpu.func("k_pf_kvprep") catch null;
        x.fnv4 = gpu.func("k_nv4_to_16") catch null;
        x.fi8 = gpu.func("k_i8_to_bf16") catch null; // (Vulkan and Metal: none, RAM's rows go up)
        x.tab = try B.allocFor(.prefill, n * 4 * c.rotary_dim);
        x.nrm = try B.allocFor(.prefill, 4 * (2 * c.head_dim + 2 * c.idx_head_dim));
        x.stage = B.allocHostRing(n * 4 * x.kb) catch .{};
        return x;
    }

    /// Tests: no whole-context K/V, so the gather mode runs.
    pub var force_gather = false;
    /// Chunk-layers attended from gathered K/V, and those whose groups did not fit.
    pub var gathered: usize = 0;
    pub var gather_miss: usize = 0;

    /// The most rows a gathered K/V holds.
    pub var max_gather: usize = 1 << 18;
    /// The plan's VRAM for it (placement.gather_bytes; null: no plan, what is free).
    pub var gather_vram: ?u64 = null;

    pub fn deinit(x: *PfAttn) void {
        B.syncStream(x.gpu.stream) catch {};
        mem.ram.getPtr(.gather).resize(x.gk.len * 2, 0);
        mem.ram.getPtr(.gather).resize(x.gnv4.len, 0);
        x.gpa.free(x.gk);
        x.gpa.free(x.gnv4);
        x.gpa.free(x.gmap);
        x.gpa.free(x.gsrc);
        x.gpa.free(x.gsel);
        for (x.kv) |p| B.free(p);
        B.free(x.nv4_buf);
        if (x.kv_ring.host_ptr != null) B.freeHostRing(&x.kv_ring);
        B.free(x.kv_stage);
        B.free(x.qd);
        B.free(x.sd);
        B.free(x.tab);
        B.free(x.nrm);
        if (x.stage.host_ptr != null) B.freeHostRing(&x.stage);
        x.gpa.free(x.lix);
        x.gpa.free(x.kv);
        x.gpa.free(x.have);
        x.gpa.free(x.held);
        x.gpa.free(x.last);
        x.gpa.destroy(x);
    }

    /// Rows copied from a kept mirror (copyPrefix; ttft's profile prints it).
    pub var copied: usize = 0;
    /// Calls kept from (tests check the copy was reused).
    pub var kept: usize = 0;

    /// slot's copy if it is st's and holds what it needs, else a new one (or null, as init).
    /// Rows past p0, or whose last row changed (a rewind), go up again.
    pub fn take(slot: *?*PfAttn, gpa: std.mem.Allocator, gpu: *Gpu, c: *const Config, st: *const anyopaque, layers: anytype, p0: usize, cap: usize, n: usize, leave: u64, one: bool) !?*PfAttn {
        const sstate: *const State = @ptrCast(@alignCast(st));
        const nv4 = sstate.kv_codec == .nvfp4;
        if (sstate.kv_f32 or (sstate.kv_codec == .int8 and c.head_dim % int8kv.blk != 0)) return null;
        if (nv4 and (gpu.func("k_nv4_to_16") catch null) == null) return null;
        const was = max_slots;
        defer max_slots = was;
        if (one) max_slots = 1; // (a kept mirror holds the room: its layers take turns through one slot)
        if (slot.*) |x| {
            if (x.serves(st, sstate.kv_codec, gpu, cap, n)) {
                x.check(layers, p0);
                kept += 1;
                return x;
            }
            x.deinit();
            slot.* = null;
        }
        const x = try initLeaving(gpa, gpu, c, cap, n, leave) orelse return null;
        x.nv4 = nv4;
        x.i8 = sstate.kv_codec == .int8;
        x.owner = st;
        slot.* = x;
        return x;
    }

    /// Free slot's copy if take() would make a new one: its K/V fills the VRAM the prompt's
    /// larger chunks are planned in, and they are allocated first.
    pub fn dropStale(slot: *?*PfAttn, st: *const State, gpu: *const Gpu, cap: usize, n: usize) void {
        const x = slot.* orelse return;
        if (x.serves(st, st.kv_codec, gpu, cap, n)) return;
        x.deinit();
        slot.* = null;
    }

    fn serves(x: *const PfAttn, st: *const anyopaque, codec: KvCodec, gpu: *const Gpu, cap: usize, n: usize) bool {
        return x.owner == st and x.nv4 == (codec == .nvfp4) and x.i8 == (codec == .int8) and x.cap >= cap and x.n_cap >= n and x.gpu == gpu;
    }

    /// VRAM take() has yet to get (every layer's K/V asked for): null when slot's copy
    /// serves (nothing made), else a new one less the old it frees first (0 when the old
    /// was larger: a new one is still made, its slots sized by the reserve).
    pub fn takeBytes(slot: ?*const PfAttn, st: *const anyopaque, gpu: *const Gpu, c: *const Config, n_attn: usize, cap: usize, n: usize) ?u64 {
        const sstate: *const State = @ptrCast(@alignCast(st));
        const new = slotBytes(c, n_attn, n_attn, cap, n);
        const x = slot orelse return new;
        return if (x.serves(st, sstate.kv_codec, gpu, cap, n)) null else new -| slotBytes(c, x.slots, n_attn, x.cap, x.n_cap);
    }

    fn check(x: *PfAttn, layers: anytype, p0: usize) void {
        for (x.lix, 0..) |ix_, li| if (ix_ >= 0) {
            const ix: usize = @intCast(ix_);
            const s = ix % x.slots;
            if (x.held[s] != ix_) continue;
            const h = x.have[s];
            if (h == 0) continue;
            const as = &layers[li].attn.?;
            const rk = if (x.nv4) &as.k4 else if (x.i8) &as.k8 else &as.k;
            const rv = if (x.nv4) &as.v4 else if (x.i8) &as.v8 else &as.v;
            const rb = rk.row_bytes;
            const keep = h <= p0 and h <= rk.len and
                std.mem.eql(u8, rk.row(h - 1), x.last[2 * ix * rb ..][0..rb]) and
                std.mem.eql(u8, rv.row(h - 1), x.last[(2 * ix + 1) * rb ..][0..rb]);
            if (!keep) x.have[s] = 0;
        };
    }

    /// Pinned room for a chunk's groups ([n_cap][kb]), or null.
    pub fn staged(x: *const PfAttn) ?[]u32 {
        const p: [*]u32 = @ptrCast(@alignCast(x.stage.host_ptr orelse return null));
        return p[0 .. x.n_cap * x.kb];
    }

    /// Whether model layer li attends here.
    pub fn has(x: *const PfAttn, li: usize) bool {
        return li < x.lix.len and x.lix[li] >= 0;
    }

    /// out (device, [n][q_dim]) = layer li's attention for the n tokens from p0, from
    /// chunkSelect's q (queries, then gates) and sel; as holds their cache rows already.
    pub fn run(x: *PfAttn, li: usize, as: *const AttnState, p0: usize, n: usize, q: []const f32, sel: []const u32, out: Ptr) !void {
        const qd = x.nh * x.hd;
        try x.kvUp(li, as, p0, n);
        return x.attend(li, p0, n, q[0 .. n * qd], q[n * qd ..][0 .. n * qd], sel, out, 0);
    }

    /// Whether GPU K/V + indexer prep is enabled (ZINC_PF_GPUPREP=0 disables for A/B).
    pub fn gpuPrepOn() bool {
        return debug_env.pfGpuprep();
    }

    pub fn canGpuPrep(x: *const PfAttn) bool {
        return gpuPrepOn() and x.fkv != null and !x.gather and !hal.metal and x.hd <= 256 and x.rot <= x.hd and (!x.nv4 or x.hd % 16 == 0) and
            (!x.i8 or x.hd % int8kv.blk == 0);
    }

    pub fn nrmIdxQ(x: *const PfAttn) Ptr {
        return x.nrm + 4 * (2 * @as(usize, x.hd));
    }

    pub fn nrmIdxK(x: *const PfAttn) Ptr {
        return x.nrm + 4 * (2 * @as(usize, x.hd) + @as(usize, x.idx_d));
    }

    /// Upload the chunk's RoPE cos/sin table once per chunk.
    pub fn setTab(x: *PfAttn, tab: []const f32, n: usize) !void {
        try x.gpu.segEnd();
        try B.upload(x.tab, std.mem.sliceAsBytes(tab[0 .. n * x.rot]), x.gpu.stream);
    }

    /// n rows from `src` into r's pages from row `base` on, a page a task.
    pub const Put = struct {
        r: *Rows,
        base: usize,
        n: usize,
        src: [*]const u8,
        pub fn all(pool: ?*Pool, r: *Rows, base: usize, n: usize, src: [*]const u8) void {
            var p: Put = .{ .r = r, .base = base, .n = n, .src = src };
            const tasks = ((base + n - 1) >> r.shift) - (base >> r.shift) + 1;
            if (pool) |pl| pl.run(tasks, &p, page) else for (0..tasks) |i| page(&p, i);
        }
        fn page(ctx: *anyopaque, i: usize) void {
            const p: *Put = @ptrCast(@alignCast(ctx));
            const pg = (p.base >> p.r.shift) + i;
            const lo = @max(p.base, pg << p.r.shift);
            const hi = @min(p.base + p.n, (pg + 1) << p.r.shift);
            const rb = p.r.row_bytes;
            @memcpy(p.r.rowMut(lo).ptr[0 .. (hi - lo) * rb], p.src[(lo - p.base) * rb ..][0 .. (hi - lo) * rb]);
        }
    };

    // Prompt attention over the rows that were picked only (pf_attn/gathering.zig)
    pub const initGather = gathering.initGather;
    const gatherRows = gathering.gatherRows;
    pub const takeOne = gathering.takeOne;
    pub const gatherBytes = gathering.gatherBytes;
    pub const gatherAttend = gathering.gatherAttend;
    pub const gatherAttendPool = gathering.gatherAttendPool;
    pub const stageRow = gathering.stageRow;

    // The prompt's keys and values, copied to the card in their format (pf_attn/kv_copy.zig)
    pub const copyPrefix = kv_copy.copyPrefix;
    pub const kvUp = kv_copy.kvUp;
    pub const uploadI8Rows = kv_copy.uploadI8Rows;
    pub const ensureNv4Buf = kv_copy.ensureNv4Buf;
    pub const decodeNv4 = kv_copy.decodeNv4;
    pub const uploadNv4Rows = kv_copy.uploadNv4Rows;
    pub const uploadNv4Host = kv_copy.uploadNv4Host;

    // A chunk's keys, values and queries made and attended to on the card (pf_attn/attending.zig)
    pub const ensureRing = attending.ensureRing;
    pub const ensureKvStage = attending.ensureKvStage;
    pub const rowsIn = attending.rowsIn;
    pub const kvPrep = attending.kvPrep;
    pub const kvFetchHost = attending.kvFetchHost;
    pub const kvSend = attending.kvSend;
    pub const kvLand = attending.kvLand;
    pub const qprep = attending.qprep;
    pub const attend = attending.attend;
    pub const attendDev = attending.attendDev;
    pub const launch = attending.launch;
    const tc2sOn = attending.tc2sOn;
    const tcOn = attending.tcOn;
};

/// Rows [from, to) of r to the device table d, a page's run at a time.
pub fn up(gpu: *Gpu, d: Ptr, r: *const Rows, from: usize, to: usize) !void {
    var t = from;
    while (t < to) {
        const end = @min(to, ((t >> r.shift) + 1) << r.shift);
        const first = r.row(t);
        try B.upload(d + t * r.row_bytes, first.ptr[0 .. (end - t) * r.row_bytes], gpu.stream);
        t = end;
    }
}

/// Rows [from, to) of r to the device staging buffer d starting at offset 0.
pub fn upBase(gpu: *Gpu, d: Ptr, r: *const Rows, from: usize, to: usize) !void {
    var t = from;
    while (t < to) {
        const end = @min(to, ((t >> r.shift) + 1) << r.shift);
        const first = r.row(t);
        try B.upload(d + (t - from) * r.row_bytes, first.ptr[0 .. (end - t) * r.row_bytes], gpu.stream);
        t = end;
    }
}
