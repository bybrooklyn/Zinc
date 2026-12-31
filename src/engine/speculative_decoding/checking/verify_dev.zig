//! Speculative verify on the GPU-resident trunk: a round's k+1 tokens go through the
//! batched device step (round_dev.zig), giving every position's logits and final streams.
//! A cut back needs no replay: the round's GDN pass never wrote the state (gdn_tree.zig),
//! keep runs the kept tokens into it from their saved projections (ZINC_GDN_SNAP=1: the
//! state comes back from a VRAM copy first); the host KV is truncated, the open index group
//! taken as it was after the last kept token and the PLE ring put back. The attention
//! mirror then catches up (AttnDev.sync).
const std = @import("std");
const hal = @import("../../hardware/hal.zig");
const Model = @import("../../models/qwen4/model.zig").Model;
const State = @import("../../models/qwen4/state.zig").State;
const devstep = @import("../../text_generation/one_step/devstep.zig");
const Dev = devstep.Dev;
const prefill = @import("../../prompt_processing/prefill.zig");
const round_dev = @import("round_dev.zig");
const round_x = @import("round_x.zig");
const xround = @import("../../experts/choosing/xround.zig");
const ple = @import("../../engram/ple.zig");
const gdn_round = @import("../../attention/linear/gdn_round.zig");
const gdn_tree = @import("../../attention/linear/gdn_tree.zig");
const Ptr = hal.DevPtr;
const off = Dev.off;

/// Rows of logits at a time in a long round (head).
pub const head_rows = 16;
/// A long round's buffers hold this many rows, then four times as many, and so on.
const long_rows = 64;
/// VRAM left free when they are made.
const margin: u64 = 256 << 20;
/// Short rounds in a row after which the long set is freed.
const long_idle = 64;

/// A GDN layer's round projections, and its state and conv history at the round's start
/// (ZINC_GDN_SNAP) or the pass's scratch state (gdn_tree.scratchFloats); 0 until needed.
/// x (long rounds): the layer's input rows, its projections shared by all layers and made
/// again by keep.
pub const GdnSave = struct { s: Ptr = 0, hist: Ptr = 0, raw: Ptr, z: Ptr, a: Ptr, b: Ptr, x: Ptr = 0 };
pub const AttnSave = struct { tails: []f32 }; // [cap][D] the open group's sum after each token
pub const PleSave = struct { hist: []u32, ring: []f32, next: usize = 0, nodes: []f32 }; // nodes [cap][hc H]: the ring slot each wrote

pub const Verify = struct {
    arena: std.heap.ArenaAllocator,
    cap: usize,
    gdn: []?GdnSave,
    attn: []?AttnSave,
    ple: []?PleSave,
    logits: Ptr = 0, // [cap][V]
    ids: Ptr = 0, // [cap] each row's argmax (Dev.greedy_rounds)
    top_k: u32 = 0, // the last run's Dev.top_k
    top: Ptr = 0, // [cap][top_k][2] each row's best logits and their ids
    top_part: Ptr = 0, // their first stage
    host_top: []f32 = &.{},
    am_part: Ptr = 0, // [cap][argmax_split][2] its first stage
    host_ids: []u32 = &.{},
    proj: Ptr = 0, // [cap][2 q | k | v | idx] attention projections
    ch: prefill.Chunk = undefined, // host rows: x, experts, PLE, the CPU attention core
    hproj: []f32 = &.{}, // [cap][pw] the projections, for the CPU core
    owned: std.ArrayList(Ptr) = .empty,
    pinned: [3]hal.HostRing = .{ .{}, .{}, .{} }, // ch.streams, ch.xs, ch.mb.logits: pinned (handoff when a slot is free)
    prof: round_dev.Prof = .{},
    rx: round_x.Scratch = undefined, // the routed experts' device rows
    p0: usize = 0,
    n: usize = 0,
    // the round's paths: a chain, or a tree's branches (round_dev.run)
    n_segs: usize = 1,
    seg_off: [2]usize = .{ 0, 0 },
    seg_len: [2]usize = .{ 0, 0 },
    landed: bool = false, // the CPU attention core put the rows in the host state already
    tree: ?u64 = null, // the round ran without copies (gdn_tree): its tree word
    slen: usize = 0, // floats of a GDN layer's state and conv history
    hlen: usize = 0,
    ple_dev: bool = false, // this round's PLE rows are in the device rings (pleLand)
    keep_tab: Ptr = 0, // keepLayers' table of the GDN layers, then its counters
    keep_sent: [][8]Ptr = &.{}, // what the table holds
    scratch: bool = false, // the pass needs scratch state (gdn_tree.scratchFloats)
    long: bool = false, // the set of runLong: logits by head, GdnSave.x
    head_lo: usize = 0, // the row logits starts at

    fn init(d: *Dev, m: *const Model, st: *const State, cap: usize, long: bool) !*Verify {
        const c = &m.cfg;
        const vd = c.num_v_heads * c.v_head_dim;
        const cd = 2 * c.num_k_heads * c.k_head_dim + vd;
        const nv = c.num_v_heads;
        const v = try d.gpa.create(Verify);
        v.* = .{ .arena = .init(d.gpa), .cap = cap, .gdn = &.{}, .attn = &.{}, .ple = &.{}, .slen = nv * c.k_head_dim * c.v_head_dim, .hlen = (c.conv_kernel - 1) * cd, .scratch = gdn_tree.scratchFloats(c) > 0, .long = long };
        errdefer v.deinit(d);
        const a = v.arena.allocator();
        const L = st.layers.len;
        v.gdn = try a.alloc(?GdnSave, L);
        v.attn = try a.alloc(?AttnSave, L);
        v.ple = try a.alloc(?PleSave, L);
        try d.gpu.segEnd(); // allocations sync the stream
        var one: ?Ptr = null; // a long set's projections
        for (st.layers, v.gdn, v.attn, v.ple) |*ls, *g, *at, *p| {
            g.* = null;
            at.* = null;
            p.* = null;
            if (ls.gdn != null) {
                const raw = one orelse try v.alloc(d, cap * (cd + vd + 2 * nv));
                if (long) one = raw;
                const z = off(raw, cap * cd);
                const ga = off(z, cap * vd);
                g.* = .{ .raw = raw, .z = z, .a = ga, .b = off(ga, cap * nv), .x = if (long) try v.alloc(d, cap * c.hidden_size) else 0 };
            }
            if (ls.attn) |as| at.* = .{ .tails = try a.alloc(f32, cap * as.tail.len) };
            if (ls.ple) |ps| p.* = .{ .hist = try a.alloc(u32, ps.hist.len), .ring = try a.alloc(f32, ps.ring.len), .nodes = try a.alloc(f32, cap * st.streams.len) };
        }
        const lrows = if (long) head_rows else cap;
        v.logits = try v.alloc(d, lrows * c.vocab_size);
        v.ids = try v.alloc(d, lrows);
        v.am_part = try v.alloc(d, lrows * round_dev.argmax_split * 2);
        v.host_ids = try a.alloc(u32, cap);
        v.top = try v.alloc(d, lrows * round_dev.top_most * 2);
        v.top_part = try v.alloc(d, lrows * round_dev.argmax_split * round_dev.top_most * 2);
        v.host_top = try a.alloc(f32, cap * round_dev.top_most * 2);
        const pw = 2 * c.num_heads * c.head_dim + 2 * c.num_kv_heads * c.head_dim + (c.idx_heads + 1) * c.idx_head_dim;
        v.proj = try v.alloc(d, cap * pw);
        v.hproj = try a.alloc(f32, cap * pw);
        v.ch = try prefill.Chunk.init(a, m, cap);
        // the buffers the round downloads into (streams, router x + logits) page-locked:
        // a get then waits on a flag (or skips the pre-sync) instead of two stream syncs
        // through pageable staging, every layer of every round. Values are the same bits.
        const H4 = c.hidden_size * c.hc_count;
        const pin = struct {
            fn f(aa: std.mem.Allocator, ring: *hal.HostRing, n: usize) ![]f32 {
                if (hal.Backend.allocHostRing(n * 4)) |r| {
                    ring.* = r;
                    const p: [*]f32 = @ptrCast(@alignCast(r.host_ptr.?));
                    return p[0..n];
                } else |_| return aa.alloc(f32, n); // the arena's, freed with it
            }
        }.f;
        v.ch.streams = try pin(a, &v.pinned[0], cap * H4);
        v.ch.xs = try pin(a, &v.pinned[1], cap * c.hidden_size);
        v.ch.mb.logits = try pin(a, &v.pinned[2], cap * c.num_experts);
        // xs and logits map (their gets fit handoff.max_n at any round size); streams
        // stays unmapped: n*H4 passes max_n for n >= 2 at real widths, so a slot there
        // would never engage, and slots are scarce (copy path still skips the pre-sync)
        if (!long) {
            d.gpu.hand.map(v.pinned[1]);
            d.gpu.hand.map(v.pinned[2]);
        }
        v.rx = try round_x.Scratch.make(v, d, a, c.hidden_size, cap);
        return v;
    }

    pub fn alloc(v: *Verify, d: *Dev, n: usize) !Ptr {
        try v.owned.ensureUnusedCapacity(d.gpa, 1);
        const p = try d.gpu.allocFor(.scratch, n);
        v.owned.appendAssumeCapacity(p);
        return p;
    }

    pub fn deinit(v: *Verify, d: *Dev) void {
        for (&v.pinned) |*r| {
            d.gpu.hand.unmap(r.*);
            if (r.host_ptr != null) hal.Backend.freeHostRing(r);
        }
        for (v.owned.items) |p| d.gpu.freeDev(p);
        v.owned.deinit(d.gpa);
        v.arena.deinit();
        d.gpa.destroy(v);
    }

    /// The most tokens a round can verify: a rejected token's PLE ring slot must not
    /// have overwritten a kept one's.
    pub fn maxTokens(st: *const State) usize {
        if (hal.metal and !@import("builtin").is_test and !metal_rounds) return 1;
        var n: usize = std.math.maxInt(usize);
        for (st.layers) |*ls| if (ls.ple) |ps| {
            n = @min(n, ps.ring.len / st.streams.len);
        };
        return @max(n, 1);
    }

    /// Each GDN layer's state-sized buffer (and the history's, for copies), made once.
    pub fn stateBufs(v: *Verify, d: *Dev, hist: bool) !void {
        var none = true;
        for (v.gdn) |g| if (g) |x| {
            none = none and x.s != 0 and (!hist or x.hist != 0);
        };
        if (none) return;
        try d.gpu.segEnd(); // allocations sync the stream
        for (v.gdn) |*g| if (g.*) |*x| {
            if (x.s == 0) x.s = try v.alloc(d, v.slen);
            if (hist and x.hist == 0) x.hist = try v.alloc(d, v.hlen);
        };
    }

    /// Before the round: the host's PLE state copied, the GDN state copied in VRAM unless
    /// the round runs without copies (tree: its word; the general kernel's scratch made).
    pub fn save(v: *Verify, d: *Dev, st: *const State, tree: ?u64) !void {
        // a GPU PLE step may hold this state's rings in VRAM: the copies below read the host
        try d.plePull(@constCast(st));
        v.p0 = st.pos;
        v.ple_dev = false;
        v.tree = tree;
        if (tree == null) try v.stateBufs(d, true) else if (v.scratch) try v.stateBufs(d, false);
        for (st.layers, v.gdn, v.ple, d.gdn) |*ls, g, *p, gd| {
            if (g) |x| if (tree == null) {
                try d.gpu.copy(x.s, gd.?.s, ls.gdn.?.s.len);
                try d.gpu.copy(x.hist, gd.?.hist, ls.gdn.?.hist.len);
                if (st.decode_profile) |profile| profile.device_save_bytes += (ls.gdn.?.s.len + ls.gdn.?.hist.len) * @sizeOf(f32);
            };
            if (p.*) |*x| {
                @memcpy(x.hist, ls.ple.?.hist);
                @memcpy(x.ring, ls.ple.?.ring);
                x.next = ls.ple.?.next;
                if (st.decode_profile) |profile| profile.device_save_bytes += std.mem.sliceAsBytes(x.hist).len + std.mem.sliceAsBytes(x.ring).len;
            }
        }
    }

    /// What save took put back: the state before a round that failed (its GDN state only when
    /// it was copied: a tree pass leaves it alone).
    fn restore(v: *Verify, d: *Dev, st: *State) !void {
        for (st.layers, v.gdn, v.ple, 0..) |*ls, g, p, li| {
            if (g != null and v.tree == null) try v.restartGdn(d, ls, li);
            if (p) |x| {
                const ps = &ls.ple.?;
                @memcpy(ps.hist, x.hist);
                @memcpy(ps.ring, x.ring);
                ps.next = x.next;
            }
        }
        st.pos = v.p0;
    }

    /// What layer li's PLE part needs only the tokens for: every branch's rows, keys and values.
    pub fn pleRows(v: *Verify, c: anytype, st: *State, p: anytype, li: usize, tokens: []const u32) void {
        const x = v.ple[li].?;
        const ps = &st.layers[li].ple.?;
        const E = c.ple_embed_dim;
        if (p.ahead) |a| if (a.p == p) a.wait(); // (or the gather reads what the helpers are reading)
        for (v.seg_off[0..v.n_segs], v.seg_len[0..v.n_segs]) |o, len| {
            @memcpy(ps.hist, x.hist);
            const emb = v.ch.emb[o * E ..][0 .. len * E];
            ple.gatherChunk(c, st, p, ps, tokens[o..][0..len], emb);
            st.matmats(&.{ p.key, p.value }, len, emb, &.{ v.ch.pkey[o * st.streams.len ..][0 .. len * st.streams.len], v.ch.pval[o * c.hidden_size ..][0 .. len * c.hidden_size] });
        }
    }

    /// The rest of it, once the round's streams are in ch: each branch from the round's starting PLE state
    /// (the ring slot each node writes is kept for keep).
    pub fn plePaths(v: *Verify, c: anytype, st: *State, p: anytype, li: usize) void {
        const x = v.ple[li].?;
        const ps = &st.layers[li].ple.?;
        const H4 = st.streams.len;
        for (v.seg_off[0..v.n_segs], v.seg_len[0..v.n_segs], 0..) |o, len, si| {
            if (si > 0) {
                @memcpy(ps.ring, x.ring);
                ps.next = x.next;
            }
            ple.coreChunk(c, p, ps, st.pool, v.ch.streams[o * H4 ..][0 .. len * H4], v.ch.pkey[o * H4 ..][0 .. len * H4], v.ch.pval[o * c.hidden_size ..][0 .. len * c.hidden_size], len, x.nodes[o * H4 ..][0 .. len * H4]);
        }
    }

    /// The PLE part of a one-path round on the device (prefill_dev.plePart); false when it cannot
    /// run there. The host's ring stays the round's start until pleLand has the new rows, so
    /// a round that fails part way leaves the host state as it was.
    pub fn plePathDev(v: *Verify, c: anytype, st: *State, d: *Dev, b: anytype, p: anytype, li: usize, tokens: []const u32) !bool {
        const ps = &st.layers[li].ple.?;
        const prefill_dev = @import("../../prompt_processing/prefill_dev.zig");
        // (its rows come back from the ring: no more than that holds)
        if (tokens.len > ps.ring.len / st.streams.len or !prefill_dev.pleOnDev(c, d, p, ps, li)) return false;
        // under CUDA with the processor step's bits, so a text does not follow from how many
        // drafts a round checks
        const exact = !hal.vulkan();
        if (exact and !prefill_dev.pleExact(c, d)) return false;
        var none: @import("../../prompt_processing/pf_marks.zig").Chunk = .{ .gpa = d.gpa };
        try prefill_dev.plePart(c, st, d, b, p, ps, li, &v.ch, tokens, &none, exact);
        d.pleInvalidate(st);
        ps.next = v.ple[li].?.next;
        v.ple_dev = true;
        return true;
    }

    /// The rings a device PLE step wrote this round, once the round's launches are done:
    /// each node's row into nodes, where plePaths leaves it for keep.
    pub fn pleLand(v: *Verify, d: *Dev, st: *State, n: usize) !void {
        if (!v.ple_dev) return;
        v.ple_dev = false;
        const H4 = st.streams.len;
        for (st.layers, v.ple, d.pledev) |*ls, p, pd| if (p) |x| {
            const ps = &ls.ple.?;
            try d.gpu.get(ps.ring, pd.?.ring);
            const frames = ps.ring.len / H4;
            for (0..n) |j| @memcpy(x.nodes[j * H4 ..][0..H4], ps.ring[(x.next + j) % frames * H4 ..][0..H4]);
            ps.next = (x.next + n) % frames;
        };
    }

    /// Layer li's GDN state back to the round's start (the next branch, or a cut back).
    pub fn restartGdn(v: *Verify, d: *Dev, ls: anytype, li: usize) !void {
        const x = v.gdn[li].?;
        const gd = d.gdn[li].?;
        try d.gpu.copy(gd.s, x.s, ls.gdn.?.s.len);
        try d.gpu.copy(gd.hist, x.hist, ls.gdn.?.hist.len);
    }

    /// Branch si through layer li's GDN recurrence; head outputs into o, scratch qkv (both
    /// [cap][...], at the branch's rows).
    pub fn gdnPath(v: *Verify, d: *Dev, c: anytype, ls: anytype, li: usize, si: usize, o: Ptr, qkv: Ptr) !void {
        try v.gdnRows(d, c, ls, li, si, v.seg_len[si], o, qkv);
    }

    /// Every row through layer li's GDN from its state, which stays (a round's tree pass).
    pub fn gdnTree(v: *Verify, d: *Dev, c: anytype, li: usize, o: Ptr, qkv: Ptr) !void {
        const x = v.gdn[li].?;
        try gdn_tree.run(d, c, li, v.n, v.tree.?, x.raw, x.z, x.a, x.b, o, qkv, x.s);
    }

    fn gdnKeep(v: *Verify, d: *Dev, c: anytype, ls: anytype, li: usize, si: usize, n: usize, o: Ptr, qkv: Ptr) !void {
        const x = v.gdn[li].?;
        const nv = c.num_v_heads;
        const vd = nv * c.v_head_dim;
        const cd = 2 * c.num_k_heads * c.k_head_dim + vd;
        const r = v.seg_off[si];
        d.step_rows = hal.vulkan() and v.tree == null;
        defer d.step_rows = false;
        try d.gdnKeep(c, li, &ls.gdn.?, n, off(x.raw, r * cd), off(x.z, r * vd), off(x.a, r * nv), off(x.b, r * nv), off(o, r * vd), off(qkv, r * cd));
    }

    /// The first n rows of path 0 into every GDN layer's state, in one launch with gdnKeep's bits (CUDA; the
    /// model's shape); false: layer by layer.
    fn keepLayers(v: *Verify, d: *Dev, c: anytype, n: usize) !bool {
        if (hal.metal or v.tree == null or v.long or !devstep.gdnRowsShape(c)) return false;
        var tab: [64][8]Ptr = undefined;
        var L: usize = 0;
        for (v.gdn, d.gdn) |g, gd| if (g) |x| {
            if (L == tab.len) return false;
            tab[L] = .{ gd.?.s, x.raw, gd.?.conv, gd.?.hist, x.a, x.b, gd.?.a_exp, gd.?.dt_bias };
            L += 1;
        };
        if (L == 0) return false;
        const floats = L * @sizeOf([8]Ptr) / 4;
        if (v.keep_tab == 0) {
            if (d.k_keep_layers == null) d.k_keep_layers = try d.gpu.func("k_gdn_keep_layers");
            const a = v.arena.allocator();
            const zero = try a.alloc(f32, L * c.num_k_heads);
            @memset(zero, 0);
            const sent = try a.alloc([8]Ptr, L);
            @memset(sent, @splat(0));
            const p = try v.alloc(d, floats + zero.len);
            try d.gpu.put(off(p, floats), zero);
            v.keep_sent = sent;
            v.keep_tab = p;
        }
        if (!std.mem.eql(u8, std.mem.sliceAsBytes(v.keep_sent), std.mem.sliceAsBytes(tab[0..L]))) { // (another chat's states)
            @memcpy(v.keep_sent, tab[0..L]);
            try d.gpu.put(v.keep_tab, @ptrCast(v.keep_sent));
        }
        var t = v.keep_tab;
        var cnt = off(v.keep_tab, floats);
        var K: u32 = @intCast(c.conv_kernel);
        var rep: u32 = @intCast(c.num_v_heads / c.num_k_heads);
        var nn: u32 = @intCast(n);
        var p = [_]?*anyopaque{ &t, &cnt, &K, &rep, &nn };
        try d.gpu.launch(d.k_keep_layers.?, .{ @intCast(c.num_v_heads), @intCast(L), 1 }, .{ devstep.gdn_rows_threads, 1, 1 }, 0, &p);
        return true;
    }

    fn gdnRows(v: *Verify, d: *Dev, c: anytype, ls: anytype, li: usize, si: usize, n: usize, o: Ptr, qkv: Ptr) !void {
        const x = v.gdn[li].?;
        const nv = c.num_v_heads;
        const vd = nv * c.v_head_dim;
        const cd = 2 * c.num_k_heads * c.k_head_dim + vd;
        const r = v.seg_off[si];
        d.step_rows = hal.vulkan() and v.tree == null;
        defer d.step_rows = false;
        try d.gdnRun(c, li, &ls.gdn.?, n, off(x.raw, r * cd), off(x.z, r * vd), off(x.a, r * nv), off(x.b, r * nv), off(o, r * vd), off(qkv, r * cd));
    }

    /// Layer li's open-group sum after the round's token t, kept for a cut back.
    pub fn keepTail(v: *Verify, li: usize, t: usize, tail: []const f32) void {
        @memcpy(v.attn[li].?.tails[t * tail.len ..][0..tail.len], tail);
    }
};

/// Rounds of several tokens on a Mac's GPU: only where they are measured (tests/speed/graphics_card/dev_round_bench.zig) or asked for
/// (metal_drafts.zig) until they are known to pay.
pub var metal_rounds: bool = false;

/// The made (or grown) buffers for rounds of n tokens.
fn ensure(d: *Dev, m: *const Model, st: *const State, n: usize) !*Verify {
    var prof: round_dev.Prof = .{};
    if (d.vf) |v| if (v.cap < n) {
        prof = v.prof;
        // log-only (no alloc-before-free): the new set is built whole, so its
        // buffers' pointers are captured in graphs that alloc-before-free into
        // a live set would break; a failed grow is dropped and retried next round.
        d.vf = Verify.init(d, m, st, n, false) catch |e| {
            hal.noteGrowFail("verify_dev.ensure", n * m.cfg.vocab_size * 4, e);
            return e;
        };
        d.vf.?.prof = prof;
        v.deinit(d);
        const nv2 = d.vf.?;
        if (gdn_round.old() or nv2.scratch) try nv2.stateBufs(d, gdn_round.old());
        return nv2;
    };
    if (d.vf == null) {
        d.vf = Verify.init(d, m, st, n, false) catch |e| {
            hal.noteGrowFail("verify_dev.ensure", n * m.cfg.vocab_size * 4, e);
            return e;
        };
        d.vf.?.prof = prof;
    }
    const v = d.vf.?;
    // the state copies (ZINC_GDN_SNAP) or the pass's scratch, before ready says yes
    if (gdn_round.old() or v.scratch) try v.stateBufs(d, gdn_round.old());
    return v;
}

/// Whether rounds of n tokens can run (their buffers made); false on running out of VRAM.
pub fn ready(m: *const Model, st: *const State, d: *Dev, n: usize) bool {
    return readyTree(m, st, d, n, n);
}

/// ready for n nodes whose longest path has `longest`.
pub fn readyTree(m: *const Model, st: *const State, d: *Dev, n: usize, longest: usize) bool {
    if (longest > Verify.maxTokens(st)) return false;
    _ = ensure(d, m, st, n) catch return false;
    return true;
}

/// Feed `tokens` (the pending sample, then the drafts) at st.pos with the GDN state in
/// VRAM: logits gets each position's full row ([n][V]), streams (if set) its final streams.
pub fn run(m: *const Model, st: *State, d: *Dev, tokens: []const u32, segs: []const usize, logits: []f32, streams: ?[]f32) !void {
    for (segs) |l| if (l > Verify.maxTokens(st)) return error.TooManyDrafts;
    for (tokens) |t| if (t >= m.cfg.vocab_size) return error.TokenOutOfRange;
    const v = try ensure(d, m, st, tokens.len);
    d.long_round = false;
    if (d.vfw != null) {
        d.long_idle += 1;
        if (d.long_idle >= long_idle) dropLong(d);
    }
    if (hal.metal) hal.Backend.atWork(true); // (the GPU keeps its clock)
    defer if (hal.metal) hal.Backend.atWork(false);
    v.n = tokens.len;
    // Vulkan's tree kernels sum a head in another order than a step's: a chain goes the old way
    const flat = gdn_round.old() or (hal.vulkan() and segs.len == 1);
    try v.save(d, st, if (flat) null else gdn_tree.word(segs) catch null);
    // Time the whole round at the caller. Its host helpers overlap device work.
    const profile = st.decode_profile;
    st.decode_profile = null;
    defer st.decode_profile = profile;
    round_dev.run(d, m, st, tokens, segs, v, logits, streams) catch |e| {
        if (!xround.again(e)) return e;
        // the host state as it was (save), and the round again with the CPU's routing
        std.debug.print("zn: a round's GPU routing gave up ({s}); the round runs again on the CPU's\n", .{@errorName(e)});
        d.xrr.?.reruns += 1;
        try v.restore(d, st);
        const on = xround.on;
        xround.on = false;
        defer xround.on = on;
        try round_dev.run(d, m, st, tokens, segs, v, logits, streams);
    };
    if (profile) |p| for (st.layers) |*ls| {
        if (ls.attn) |*a| p.device_save_bytes += tokens.len * std.mem.sliceAsBytes(a.tail).len;
    };
}

/// The last round's buffers.
fn cur(d: *const Dev) *Verify {
    return if (d.long_round) d.vfw.? else d.vf.?;
}

/// How many of `want` rows runLong can take now, its buffers made: all of them, fewer when
/// VRAM is short, or none.
pub fn longRows(m: *const Model, st: *State, d: *Dev, want: usize) usize {
    const a = d.ad orelse return 0;
    if (gdn_round.old() or d.dfr != null or hal.metal or !a.full()) return 0;
    if (d.vfw) |v| if (want <= v.cap) return want;
    var cap: usize = long_rows;
    while (cap < want) cap *= 4;
    cap = @min(cap, d.long_most);
    while (cap >= long_rows / 2) : (cap /= 2) {
        if (d.vfw) |v| if (cap <= v.cap) return @min(want, v.cap);
        growLong(m, st, d, a, cap) catch {
            dropLong(d);
            d.long_most = cap / 2;
            continue;
        };
        return @min(want, cap);
    }
    return 0;
}

fn growLong(m: *const Model, st: *State, d: *Dev, a: *@import("../../attention/sparse/attn_dev.zig").AttnDev, cap: usize) !void {
    const c = &m.cfg;
    const most = d.long_most;
    try d.gpu.segEnd(); // (no capture may be open)
    dropLong(d);
    d.long_most = most;
    // the expert cache gives the room back once, not at each refusal
    const need = longBytes(m, d, a, cap);
    const free = d.gpu.freeVram();
    if (need + margin > free) {
        if (hal.oom_hook) |h| _ = h(@intCast(need + margin - free));
        if (d.gpu.freeVram() < need + margin / 2) return error.GpuOom;
    }
    try d.pf.ensure(d, c, cap);
    try a.roundBufs(cap);
    if (st.taps) |tp| try tp.ensureRound(d.gpu, cap);
    try d.gpu.ensureBq(cap * c.hidden_size * c.hc_count);
    d.vfw = try Verify.init(d, m, st, cap, true);
    if (d.vfw.?.scratch) try d.vfw.?.stateBufs(d, false);
}

/// VRAM growLong(cap) takes, about.
fn longBytes(m: *const Model, d: *const Dev, a: *const @import("../../attention/sparse/attn_dev.zig").AttnDev, cap: usize) u64 {
    const c = &m.cfg;
    const mh = @import("../../experts/vram_cache/xcache.zig").max_hits;
    var row: u64 = 2 * c.num_k_heads * c.k_head_dim + 2 * c.num_v_heads * c.v_head_dim + 2 * mh * c.hidden_size + 2 * c.hidden_size * c.hc_count;
    for (m.layers) |l| row += if (l.gdn != null) c.hidden_size else 0;
    return 4 * (cap * row + head_rows * c.vocab_size) + d.pf.growBytes(c, cap) + a.roundBytes(cap);
}

/// Free the long set (a prompt wants the room, or nothing was copied for a while).
pub fn dropLong(d: *Dev) void {
    d.long_round = false;
    d.long_idle = 0;
    d.long_most = std.math.maxInt(usize);
    const v = d.vfw orelse return;
    d.gpu.segEnd() catch {};
    v.deinit(d);
    d.vfw = null;
}

/// run for one chain of any length longRows gave. Its logits stay as the final mix: head
/// makes them, before keep.
pub fn runLong(m: *const Model, st: *State, d: *Dev, tokens: []const u32) !void {
    for (tokens) |t| if (t >= m.cfg.vocab_size) return error.TokenOutOfRange;
    const v = d.vfw orelse return error.RoundTooLong;
    if (tokens.len > v.cap or tokens.len < 2) return error.RoundTooLong;
    d.long_round = true;
    d.long_idle = 0;
    v.n = tokens.len;
    v.head_lo = 0;
    try v.save(d, st, if (hal.vulkan()) null else try gdn_tree.word(&.{tokens.len}));
    const profile = st.decode_profile;
    st.decode_profile = null;
    defer st.decode_profile = profile;
    try round_dev.run(d, m, st, tokens, &.{tokens.len}, v, &.{}, null);
}

/// The long round's rows lo .. lo + n (at most head_rows): their logits into out
/// ([n][V]), or, out empty, their argmaxes (ids). rowTo reads the last ones asked for.
pub fn head(m: *const Model, d: *Dev, lo: usize, n: usize, out: []f32) !void {
    const v = d.vfw.?;
    const V = m.cfg.vocab_size;
    std.debug.assert(d.long_round and n >= 1 and n <= head_rows and lo + n <= v.n);
    // (never one row alone: that takes the step's matvec and its int8 x)
    const from = if (n == 1) @max(lo, 1) - 1 else lo;
    const k = @max(n, 2);
    const graphs = d.gpu.graphs_on;
    d.gpu.graphs_on = false;
    defer d.gpu.graphs_on = graphs;
    v.head_lo = from;
    try d.gpu.mmDev(m.lm_head, k, off(d.pf.x, from * m.cfg.hidden_size), v.logits);
    if (out.len > 0) return d.gpu.get(out[0 .. n * V], off(v.logits, (lo - from) * V));
    try round_dev.argmax(d, v.logits, V, k, v.am_part, v.ids);
    try d.gpu.get(@ptrCast(v.host_ids[from..][0..k]), v.ids);
}

/// The long round's first n final streams ([n][H4]), for a drafter that reads them; before keep.
pub fn streamsTo(d: *Dev, n: usize, out: []f32) !void {
    std.debug.assert(d.long_round and n <= d.vfw.?.n);
    try d.gpu.get(out, d.pf.streams);
}

/// A long round's rows for a walk that takes them in order: head_rows at a time (fewer if
/// buf holds fewer), and none past the last one asked for's block.
pub const Rows = struct {
    m: *const Model,
    d: *Dev,
    n: usize,
    buf: []f32, // [rows][V]; empty: argmaxes only
    lo: usize = 0,
    hi: usize = 0,

    /// Row i is here: before id or row of it.
    pub fn fetch(r: *Rows, i: usize) !void {
        if (i < r.hi) return;
        const most = if (r.buf.len > 0) @min(head_rows, r.buf.len / r.m.cfg.vocab_size) else head_rows;
        r.lo = i;
        r.hi = @min(r.n, i + most);
        try head(r.m, r.d, r.lo, r.hi - r.lo, if (r.buf.len > 0) r.buf else &.{});
    }

    pub fn id(r: *const Rows, i: usize) u32 {
        return cur(r.d).host_ids[i];
    }

    pub fn row(r: *const Rows, i: usize) []f32 {
        const V = r.m.cfg.vocab_size;
        return r.buf[(i - r.lo) * V ..][0..V];
    }
};

/// After a greedy run (Dev.greedy_rounds): each position's argmax, as sampler.argmax.
pub fn ids(d: *const Dev) []const u32 {
    const v = cur(d);
    return v.host_ids[0..v.n];
}

/// After a run with Dev.top_k: position i's best logits and their ids ([K][2], round_dev.top).
pub fn best(d: *const Dev, i: usize) []const f32 {
    const v = cur(d);
    std.debug.assert(v.top_k > 0 and i < v.n);
    return v.host_top[i * v.top_k * 2 ..][0 .. v.top_k * 2];
}

/// After a greedy run: position i's full row (the rows stay in VRAM).
pub fn rowTo(d: *Dev, i: usize, out: []f32) !void {
    const v = cur(d);
    try d.gpu.get(out, v.logits + (i - v.head_lo) * out.len * 4);
}

/// After run: keep the first n nodes of path si (n >= 1), as if only they had been fed;
/// tokens are that path's. Always called: the host state takes the kept rows here.
pub fn keep(m: *const Model, st: *State, d: *Dev, si: usize, tokens: []const u32, n: usize) !void {
    if (hal.metal) hal.Backend.atWork(true);
    defer if (hal.metal) hal.Backend.atWork(false);
    const v = cur(d);
    std.debug.assert(si < v.n_segs and n >= 1 and n <= v.seg_len[si]);
    const c = &m.cfg;
    const P = v.p0 + n;
    const gsz = c.idx_group;
    const b = &d.pf;
    const o = v.seg_off[si];
    // the kept rows into the GDN state, untouched by a tree pass; after copies (ZINC_GDN_SNAP)
    // it is the last path's end: back to the start and rerun unless that is what is kept
    const rerun = v.tree != null or si + 1 != v.n_segs or n != v.seg_len[si];
    d.gdn_regs = v.tree != null;
    defer d.gdn_regs = false;
    const bank = if (v.long) null else round_dev.cutBank(si, n); // its own graphs, for each cut
    d.gpu.stepBeginAt(bank orelse 0);
    const graphs = d.gpu.graphs_on;
    if (bank == null) d.gpu.graphs_on = false;
    defer d.gpu.graphs_on = graphs;
    errdefer d.gpu.segAbort();
    d.gdn_on_dev = true;
    defer d.gdn_on_dev = false;
    const kept = si == 0 and try v.keepLayers(d, c, n);
    for (st.layers, v.gdn, v.attn, v.ple, 0..) |*ls, g, at, p, li| {
        if (g != null and rerun and !kept) {
            if (v.tree == null) {
                try v.restartGdn(d, ls, li);
                if (st.decode_profile) |profile| profile.device_restore_bytes += (ls.gdn.?.s.len + ls.gdn.?.hist.len) * @sizeOf(f32);
            }
            if (v.long) { // the kept rows again, as steps make them (two at least: see gpu.piece; Metal: all, its kernel goes by their number)
                const l = &m.layers[li].gdn.?;
                d.gpu.step_bits = true;
                defer d.gpu.step_bits = false;
                try d.gpu.mmDevEach(&.{ l.qkv, l.z, l.a, l.b }, if (hal.metal) v.n else @max(n, 2), g.?.x, &.{ g.?.raw, g.?.z, g.?.a, g.?.b });
            }
            try v.gdnKeep(d, c, ls, li, si, n, b.o, b.qkv);
        }
        if (at) |x| if (v.landed) {
            const as = &ls.attn.?;
            as.truncate(P);
            as.groups.truncate(P / gsz);
            @memcpy(as.tail, x.tails[(n - 1) * as.tail.len ..][0..as.tail.len]);
            as.tail_n = P % gsz;
            as.tail_pos3 = st.pos3(P - as.tail_n);
        };
        if (p) |x| {
            const ps = &ls.ple.?;
            @memcpy(ps.hist, x.hist);
            for (tokens[0..n]) |t| ple.push(ps.hist, t);
            @memcpy(ps.ring, x.ring);
            const H4 = st.streams.len;
            const frames = ps.ring.len / H4;
            for (0..n) |j| @memcpy(ps.ring[(x.next + j) % frames * H4 ..][0..H4], x.nodes[(o + j) * H4 ..][0..H4]);
            ps.next = (x.next + n) % frames;
        }
    }
    try d.gpu.segEnd();
    // the kept rows into the host state; the mirror follows (rows the last path did not
    // write for this one go up again, the open group always)
    if (!v.landed) if (d.ad) |a| {
        for (0..n) |j| try a.landNode(st, o + j, v.p0 + j);
        a.pos = if (si + 1 == v.n_segs) P else v.p0;
    };
    st.pos = P;
    if (d.xc) |x| x.s.wrote += n;
    // a fully kept last segment already has the exact rows and open tail in the mirror;
    // still run syncMeta so keys-only layers clamp kg when an earlier branch ran longer
    if (!v.landed) if (d.ad) |a| {
        if (si + 1 == v.n_segs and n == v.seg_len[si]) try a.syncMeta(st) else try a.sync(st);
    };
    v.n = n;
}
