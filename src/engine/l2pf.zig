//! L2 weight prefetch for decode (ZINC_L2PF=1; off by default). Ada has no programmatic
//! dependent launch, so weights the next kernels read are pulled into L2 while the GPU runs
//! other work. k_l2pf only issues prefetch.global.L2; it reads and writes no buffer, so
//! every result stays bit-identical.
//!   ZINC_L2PF_TAIL (default on with ZINC_L2PF): in the MLP fork (devstep.forkMoe), side
//!     stream 1 prefetches layer li+1's hyper-connection and mixer weights beside the
//!     routing and shared expert. ZINC_L2PF_TAIL_MB caps it per layer (default 16).
//!   ZINC_L2PF_GAP (default on with ZINC_L2PF): after a step's last download, while the CPU
//!     samples and the GPU idles, layer 0's weights go to L2. ZINC_L2PF_GAP_MB caps it
//!     (default 32).
//!   ZINC_L2PF_LAST=1: prefetch.global.L2::evict_last instead of the plain prefetch.
//!   ZINC_L2PF_LOG=1: print each model's per-layer prefetch bytes once.
const std = @import("std");
const libc = @import("../sys/pc.zig").c;
const hal = @import("../gpu/hal.zig");
const Gpu = @import("gpu.zig").Gpu;
const Model = @import("model.zig").Model;
const Mat = @import("mat.zig").Mat;

pub var on = false;
pub var tail = false;
pub var gap = false;
pub var last = false;
pub var log = false;
pub var tail_bytes: u64 = 16 << 20;
pub var gap_bytes: u64 = 32 << 20;
var read = false;
var failed = false;
var f_pf: hal.Func = null;
/// Bytes asked for since start (all prefetches), for a log line.
pub var total_tail: u64 = 0;
pub var total_gap: u64 = 0;

fn envOn(name: [*:0]const u8, def: bool) bool {
    const v = libc.getenv(name) orelse return def;
    return !std.mem.eql(u8, std.mem.span(v), "0");
}

fn envMb(name: [*:0]const u8, def: u64) u64 {
    const v = libc.getenv(name) orelse return def;
    return (std.fmt.parseInt(u64, std.mem.span(v), 10) catch return def) << 20;
}

pub fn init() void {
    if (read) return;
    read = true;
    on = envOn("ZINC_L2PF", false);
    if (!on) return;
    tail = envOn("ZINC_L2PF_TAIL", true);
    gap = envOn("ZINC_L2PF_GAP", true);
    last = envOn("ZINC_L2PF_LAST", false);
    log = envOn("ZINC_L2PF_LOG", false);
    tail_bytes = envMb("ZINC_L2PF_TAIL_MB", 16);
    gap_bytes = envMb("ZINC_L2PF_GAP_MB", 32);
}

const Range = struct { ptr: u64, bytes: u64 };
const max_r = 16;
/// One layer's resident non-expert weights in read order: the attention hyper-connection and
/// the mixer (n_head of them), then the MLP hyper-connection, router and shared expert.
const LayerRanges = struct {
    r: [max_r]Range = undefined,
    n: u8 = 0,
    n_head: u8 = 0,

    fn add(self: *LayerRanges, gpu: *const Gpu, m: Mat) void {
        const d = gpu.devRange(m) orelse return;
        if (self.n < max_r) {
            self.r[self.n] = .{ .ptr = d.ptr, .bytes = d.bytes };
            self.n += 1;
        }
    }
    fn total(self: *const LayerRanges) u64 {
        var t: u64 = 0;
        for (self.r[0..self.n]) |x| t += x.bytes;
        return t;
    }
};

const Plan = struct { model: *const Model, nreg: usize, layers: []LayerRanges };
const max_plans = 4;
var plans: [max_plans]?Plan = @splat(null);
var next_plan: usize = 0;

fn build(gpu: *Gpu, model: *const Model) ?*const Plan {
    const nreg = gpu.regions.items.len;
    for (&plans) |*p| if (p.*) |*q| if (q.model == model and q.nreg == nreg) return q;
    const ls = std.heap.page_allocator.alloc(LayerRanges, model.layers.len) catch return null;
    for (model.layers, ls) |*layer, *lr| {
        lr.* = .{};
        lr.add(gpu, layer.attn_hc.down);
        lr.add(gpu, layer.attn_hc.up);
        if (layer.attn_hc.inject) |m| lr.add(gpu, m);
        if (layer.gdn) |g| for ([_]Mat{ g.qkv, g.z, g.a, g.b, g.out }) |m| lr.add(gpu, m);
        if (layer.attn) |a| for ([_]Mat{ a.q, a.k, a.v, a.idx, a.o }) |m| lr.add(gpu, m);
        lr.n_head = lr.n;
        lr.add(gpu, layer.mlp_hc.down);
        lr.add(gpu, layer.mlp_hc.up);
        if (layer.mlp_hc.inject) |m| lr.add(gpu, m);
        const mo = &layer.moe;
        for ([_]Mat{ mo.router, mo.sh_gate, mo.sh_up, mo.sh_down, mo.sh_scale }) |m| lr.add(gpu, m);
    }
    const slot = next_plan % max_plans;
    next_plan += 1;
    if (plans[slot]) |old| std.heap.page_allocator.free(old.layers);
    plans[slot] = .{ .model = model, .nreg = nreg, .layers = ls };
    if (log) {
        var t: u64 = 0;
        for (ls) |*lr| t += lr.total();
        std.debug.print("zn: l2pf plan {d} layers, {d} KiB of non-expert weights; layer 0: head {d} KiB, all {d} KiB; layer 1: all {d} KiB\n", .{
            ls.len,                                   t >> 10,
            headBytes(&ls[0]) >> 10,                  ls[0].total() >> 10,
            if (ls.len > 1) ls[1].total() >> 10 else 0,
        });
    }
    return &plans[slot].?;
}

fn headBytes(lr: *const LayerRanges) u64 {
    var t: u64 = 0;
    for (lr.r[0..lr.n_head]) |x| t += x.bytes;
    return t;
}

const line_block = 256 * 8 * 128; // bytes one block of k_l2pf covers

/// Launch k_l2pf over `lr`'s ranges, at most `budget` bytes. in_graph: through gpu.launch
/// (captured into the open segment, on gpu.cur); else straight on the base stream.
fn issue(gpu: *Gpu, lr: *const LayerRanges, budget: u64, in_graph: bool) !u64 {
    if (f_pf == null) f_pf = try gpu.func("k_l2pf");
    var left = budget;
    var done: u64 = 0;
    for (lr.r[0..lr.n]) |x| {
        if (left == 0) break;
        const n = @min(x.bytes, left);
        var ptr: u64 = x.ptr;
        var bytes: u64 = n;
        var mode: u32 = @intFromBool(last);
        var p = [_]?*anyopaque{ &ptr, &bytes, &mode };
        const grid: [3]u32 = .{ @intCast((n + line_block - 1) / line_block), 1, 1 };
        if (in_graph) try gpu.launch(f_pf, grid, .{ 256, 1, 1 }, 0, &p) else try hal.Backend.launch(f_pf, grid, .{ 256, 1, 1 }, 0, gpu.stream, &p);
        left -= n;
        done += n;
    }
    return done;
}

/// In the MLP fork of layer li (on side stream 1): prefetch layer li+1's head weights, then
/// as much of its MLP side as the cap allows.
pub fn tailNext(gpu: *Gpu, model: *const Model, li: usize) void {
    if (!tail or failed or li + 1 >= model.layers.len) return;
    const pl = build(gpu, model) orelse return;
    total_tail += issue(gpu, &pl.layers[li + 1], tail_bytes, true) catch {
        failed = true;
        return;
    };
}

/// After a step's last download: layer 0's weights to L2 while the CPU samples.
pub fn gapFirst(gpu: *Gpu, model: *const Model) void {
    if (!gap or failed or model.layers.len == 0) return;
    const pl = build(gpu, model) orelse return;
    total_gap += issue(gpu, &pl.layers[0], gap_bytes, false) catch {
        failed = true;
        return;
    };
}
