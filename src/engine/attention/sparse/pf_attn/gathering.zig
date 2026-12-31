//! Prompt attention over the rows that were picked only.
const debug_env = @import("debug_env");
const std = @import("std");
const int8kv = @import("../../../kv_cache/int8kv.zig");
pub const KvCodec = @import("../../../models/qwen4/state.zig").KvCodec;
pub const Gpu = @import("../../../hardware/gpu.zig").Gpu;
pub const Config = @import("../../../models/qwen4/config.zig").Config;
pub const AttnState = @import("../attn.zig").AttnState;
pub const State = @import("../../../models/qwen4/state.zig").State;
pub const mem = @import("../../../memory_planner/mem.zig");
const pf_attn = @import("../pf_attn.zig");
const B = pf_attn.B;
const Ptr = pf_attn.Ptr;
const reserve = pf_attn.reserve;
const shared = pf_attn.shared;
const PfAttn = pf_attn.PfAttn;
const bytes = PfAttn.bytes;
const init = PfAttn.init;
const take = PfAttn.take;

/// Gather mode for contexts whose K/V does not fit (or NVFP4 hosts): up to `rows`
/// gathered rows a call (VRAM permitting), chunks of up to n.
pub fn initGather(gpa: std.mem.Allocator, gpu: *Gpu, c: *const Config, rows: usize, n: usize) !?*PfAttn {
    const w = gatherRows(gpu, c, rows, n);
    const kb = c.idx_budget / c.idx_group;
    if (w < @min(rows, kb * c.idx_group + n + c.idx_group)) return null; // (a call needs at most rows)
    // one "layer" holds the gathered K/V; every attention layer maps to it
    var one = c.*;
    var kinds: [1]@import("../../../models/qwen4/config.zig").LayerKind = .{.indexed_attention};
    one.layer_kinds = &kinds;
    const x = try init(gpa, gpu, &one, w, n) orelse return null;
    errdefer x.deinit();
    x.gpa.free(x.lix);
    x.lix = &.{};
    x.lix = try gpa.alloc(i32, c.layer_kinds.len);
    for (c.layer_kinds, x.lix) |k, *l| l.* = if (k == .indexed_attention) 0 else -1;
    x.gather = true;
    return x;
}

/// Rows a gathered K/V would hold now, of a context of `rows` (0: off).
pub fn gatherRows(gpu: *Gpu, c: *const Config, rows: usize, n: usize) usize {
    if (!(debug_env.pfGather() orelse true)) return 0;
    const kvd = c.num_kv_heads * c.head_dim;
    const fixed = bytes(c, 0, 0, n);
    // not reserved: the adaptive planner frees cache VRAM for it first
    if (PfAttn.gather_vram == null) if (@import("../../../prompt_processing/experts/xpf.zig").planner) |p| {
        const want = @min(rows, PfAttn.max_gather) * 4 * kvd + fixed + reserve;
        if (@import("../../../memory_planner/placement.zig").avail(gpu) < want) _ = p(want, want);
    };
    const free = shared(@import("../../../memory_planner/placement.zig").avail(gpu), reserve + fixed) -| reserve -| fixed;
    const room = if (PfAttn.gather_vram) |g| @min(free, g) else free;
    return @min(rows, room / (4 * kvd), PfAttn.max_gather);
}

/// take(), refused beside the ring's least, with one slot where a gathered K/V would
/// hold every row anyway: the same VRAM, and nothing gathered (12-21: the CPU's gather
/// took ~4.5 s of a 29K-token prompt). Null: gather.
pub fn takeOne(slot: *?*PfAttn, gpa: std.mem.Allocator, gpu: *Gpu, c: *const Config, st: *const State, cap: usize, n: usize) !?*PfAttn {
    if (gatherRows(gpu, c, cap, n) < cap) return null;
    const was = PfAttn.max_slots;
    defer PfAttn.max_slots = was;
    PfAttn.max_slots = 1;
    return take(slot, gpa, gpu, c, st, st.layers, st.pos, cap, n, 0, true);
}

/// VRAM (and pageable RAM staging) of the largest gathered K/V.
pub fn gatherBytes(c: *const Config) u64 {
    return PfAttn.max_gather * 4 * c.num_kv_heads * c.head_dim;
}

/// Layer li's attention for n tokens from p0 from the union of their groups (sel, host)
/// and the chunk's recent rows, gathered from as; q holds the queries then the gates.
/// false: the union does not fit (the caller attends).
pub fn gatherAttend(x: *PfAttn, as: *const AttnState, codec: KvCodec, p0: usize, n: usize, q: []const f32, sel: []const u32, out: Ptr) !bool {
    return x.gatherAttendPool(null, as, codec, p0, n, q, sel, out);
}

pub fn gatherAttendPool(x: *PfAttn, pool: ?*@import("../../../hardware/cpu/pool.zig").Pool, as: *const AttnState, codec: KvCodec, p0: usize, n: usize, q: []const f32, sel: []const u32, out: Ptr) !bool {
    const gsz: usize = x.gsz;
    const kb: usize = x.kb;
    const g0 = p0 / gsz; // groups before the chunk's recent rows
    const tail0 = g0 * gsz;
    const none = std.math.maxInt(u32);
    if (x.gmap.len < g0) x.gmap = try x.gpa.realloc(x.gmap, g0);
    const map = x.gmap[0..g0];
    @memset(map, none);
    for (0..n) |t| for (sel[t * kb ..][0..@min((p0 + t + 1) / gsz, kb)]) |g| {
        if (g < g0) map[g] = 0;
    };
    var u: usize = 0;
    for (map) |*m| if (m.* != none) {
        m.* = @intCast(u);
        u += 1;
    };
    const rows = u * gsz + p0 + n - tail0;
    if (rows > x.cap) {
        PfAttn.gather_miss += 1;
        return false;
    }
    PfAttn.gathered += 1;
    const kvd: usize = x.nkv * x.hd;
    const gpu = x.gpu;
    if (codec == .nvfp4 and x.fnv4 != null) {
        const rb = as.k4.row_bytes;
        if (x.gnv4.len < 2 * rows * rb) {
            const was = x.gnv4.len;
            x.gnv4 = try x.gpa.realloc(x.gnv4, 2 * rows * rb);
            mem.ram.getPtr(.gather).resize(was, x.gnv4.len);
        }
        const sk4 = x.gnv4[0 .. rows * rb];
        const sv4 = x.gnv4[rows * rb ..][0 .. rows * rb];
        var r: usize = 0;
        for (map, 0..) |m, g| if (m != none) {
            for (0..gsz) |i| {
                @memcpy(sk4[(r + i) * rb ..][0..rb], as.k4.row(g * gsz + i));
                @memcpy(sv4[(r + i) * rb ..][0..rb], as.v4.row(g * gsz + i));
            }
            r += gsz;
        };
        for (tail0..p0 + n) |t| {
            @memcpy(sk4[r * rb ..][0..rb], as.k4.row(t));
            @memcpy(sv4[r * rb ..][0..rb], as.v4.row(t));
            r += 1;
        }
        try gpu.segEnd();
        try x.uploadNv4Host(x.kv[0], sk4, rows, rb);
        try x.uploadNv4Host(x.kv[1], sv4, rows, rb);
    } else {
        if (x.gk.len < 2 * rows * kvd) {
            const was = x.gk.len * 2; // the ledger's `gather` (mem.zig)
            x.gk = try x.gpa.realloc(x.gk, 2 * rows * kvd);
            mem.ram.getPtr(.gather).resize(was, x.gk.len * 2);
        }
        const sk = x.gk[0 .. rows * kvd];
        const sv = x.gk[rows * kvd ..][0 .. rows * kvd];
        if (pool != null and rows >= 64) {
            if (x.gsrc.len < rows) x.gsrc = try x.gpa.realloc(x.gsrc, rows);
            const src = x.gsrc[0..rows];
            var r: usize = 0;
            for (map, 0..) |m, g| if (m != none) {
                for (0..gsz) |i| src[r + i] = @intCast(g * gsz + i);
                r += gsz;
            };
            for (tail0..p0 + n) |t| {
                src[r] = @intCast(t);
                r += 1;
            }
            const tasks = @min(rows, 4 * (pool.?.threads.len + 1));
            const Job = struct {
                x: *const PfAttn,
                as: *const AttnState,
                codec: KvCodec,
                src: []const u32,
                sk: []u16,
                sv: []u16,
                rows: usize,
                tasks: usize,
                kvd: usize,
                fn work(ptr: *anyopaque, ti: usize) void {
                    const j: *@This() = @ptrCast(@alignCast(ptr));
                    const r0 = ti * j.rows / j.tasks;
                    const r1 = (ti + 1) * j.rows / j.tasks;
                    for (r0..r1) |ri| j.x.stageRow(j.as, j.codec, j.src[ri], j.sk[ri * j.kvd ..][0..j.kvd], j.sv[ri * j.kvd ..][0..j.kvd]);
                }
            };
            var job: Job = .{ .x = x, .as = as, .codec = codec, .src = src, .sk = sk, .sv = sv, .rows = rows, .tasks = tasks, .kvd = kvd };
            pool.?.run(tasks, &job, Job.work);
        } else {
            var r: usize = 0;
            for (map, 0..) |m, g| if (m != none) {
                for (0..gsz) |i| x.stageRow(as, codec, g * gsz + i, sk[(r + i) * kvd ..][0..kvd], sv[(r + i) * kvd ..][0..kvd]);
                r += gsz;
            };
            for (tail0..p0 + n) |t| {
                x.stageRow(as, codec, t, sk[r * kvd ..][0..kvd], sv[r * kvd ..][0..kvd]);
                r += 1;
            }
        }
        try gpu.segEnd();
        try B.upload(x.kv[0], std.mem.sliceAsBytes(sk), gpu.stream);
        try B.upload(x.kv[1], std.mem.sliceAsBytes(sv), gpu.stream);
        if (x.cvt != null) for (x.kv[0..2]) |d| { // F16 for the TC attend, as kvUp
            var pd = d;
            var cnt: u64 = rows * kvd;
            var pa = [_]?*anyopaque{ &pd, &cnt };
            try gpu.launch(x.cvt, .{ @intCast((cnt + 255) / 256), 1, 1 }, .{ 256, 1, 1 }, 0, &pa);
        };
    }
    if (x.gsel.len < n * kb) x.gsel = try x.gpa.realloc(x.gsel, n * kb);
    for (0..n) |t| for (sel[t * kb ..][0..@min((p0 + t + 1) / gsz, kb)], x.gsel[t * kb ..][0..@min((p0 + t + 1) / gsz, kb)]) |g, *d| {
        d.* = if (g < g0) map[g] else @intCast(u + g - g0);
    };
    const qd = x.nh * x.hd;
    const toff: u32 = @truncate(u * gsz -% tail0);
    try B.upload(x.qd, std.mem.sliceAsBytes(q[0 .. 2 * n * qd]), gpu.stream); // queries, then gates
    try B.upload(x.sd, std.mem.sliceAsBytes(x.gsel[0 .. n * kb]), gpu.stream);
    PfAttn.calls += 1;
    try x.launch(0, p0, n, x.qd, x.qd + 4 * n * qd, x.sd, out, 0, toff);
    return true; // (pageable uploads return once staged: gk may change now)
}

/// Token t's K and V rows in BF16, unpacked from the codec they are kept in.
pub fn stageRow(x: *const PfAttn, as: *const AttnState, codec: KvCodec, t: usize, k: []u16, v: []u16) void {
    if (codec == .int8) {
        const rb8 = int8kv.rowBytes(x.hd);
        for ([_][]const u8{ as.k8.row(t), as.v8.row(t) }, [_][]u16{ k, v }) |src, dst|
            for (0..x.nkv) |h| int8kv.toBf16Row(src[h * rb8 ..][0..rb8], dst[h * x.hd ..][0..x.hd]);
        return;
    }
    if (codec == .bf16) {
        @memcpy(std.mem.sliceAsBytes(k), as.k.row(t));
        @memcpy(std.mem.sliceAsBytes(v), as.v.row(t));
        return;
    }
    const hd: usize = x.hd;
    const rb = @import("../../../kv_cache/nvfp4.zig").rowBytes(hd);
    var f: [256]f32 = undefined;
    for ([_][]const u8{ as.k4.row(t), as.v4.row(t) }, [_][]u16{ k, v }) |src, dst| {
        for (0..x.nkv) |h| {
            @import("../../../kv_cache/nvfp4.zig").decodeRow(src[h * rb ..][0..rb], f[0..hd]);
            for (dst[h * hd ..][0..hd], f[0..hd]) |*d, y| d.* = @import("../../../../model_files/packages/safetensors.zig").f32ToBf16(y);
        }
    }
}
