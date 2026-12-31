//! The chunk's words and engram rows on the card.
const std = @import("std");
const hal = @import("../../hardware/hal.zig");
pub const State = @import("../../models/qwen4/state.zig").State;
pub const prefill = @import("../prefill.zig");
const pf_marks = @import("../pf_marks.zig");
const prefill_dev = @import("../prefill_dev.zig");
const buffers = @import("buffers.zig");
pub const Dev = prefill_dev.Dev;
const Ptr = prefill_dev.Ptr;
pub const Bufs = buffers.Bufs;

/// Whether plePart runs wholly on the device for layer li (its kernels and buffers made).
pub fn pleOnDev(c: anytype, d: *Dev, p: anytype, ps: anytype, li: usize) bool {
    if (hal.metal or p.kernel > 16 or d.k_ple_pf_off or c.ple_embed_dim > c.hidden_size) return false;
    if (d.gpu.find(p.key) == null or d.gpu.find(p.value) == null) return false;
    if (d.k_ple_pf == null) for ([_][:0]const u8{ "k_ple_norms_n", "k_ple_conv_n", "k_ple_ring_n" }) |k| {
        _ = d.gpu.func(k) catch return false;
    };
    _ = d.pleLayer(c, p, ps, li) catch return false;
    return true;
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
    var was: [@import("../../engram/ple.zig").max_hist]u32 = undefined;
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
    const t0 = @import("../../hardware/gpu.zig").Gpu.now();
    defer st.prof.ple += @import("../../hardware/gpu.zig").Gpu.now() - t0;
    @import("../../engram/ple.zig").gatherChunk(c, st, p, ps, chunk, ch.emb[0 .. n * E]);
    // (same_bits: pleExact and pleOnDev said yes, so pledev[li] is there; the position goes up here,
    // not as a parameter: a graph replays only for the same parameters)
    var next0_at: Ptr = undefined;
    if (same_bits) {
        next0_at = Dev.off(d.pledev[li].?.emb, E);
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
    @import("../../engram/ple.zig").coreChunk(c, p, ps, st.pool, ch.streams[0 .. n * H4], ch.pkey[0 .. n * H4], ch.pval[0 .. n * H], n, ch.gate[0 .. n * H4]);
    try mk.pleAfter(li, before, chunk, next0_, .{ .host = ch.gate }, nf, H4);
    if (synced) try d.plePushLayer(st, li);
    try gpu.put(b.streams, ch.streams[0 .. n * H4]);
}

/// Gather compact token embeddings (BF16 raw = 8x smaller upload, F32 = 4x smaller) into b.x
/// and broadcast to all hc streams on the GPU; falls back to embedChunk when disabled or unsupported.
pub fn embedToGpu(d: *Dev, st: *const State, table: @import("../../hardware/cpu/mat.zig").Mat, chunk: []const u32, p0: usize, scratch: []f32, bx: Ptr, bstreams: Ptr, H: usize, hc: usize) !void {
    const gpu = d.gpu;
    const n = chunk.len;
    const gpu_on = !hal.metal and !prefill_dev.embed_gpu_off and !d.k_embed_pf_off and n <= 65535;
    if (gpu_on) {
        if (d.k_embed_pf == null) {
            const k0 = gpu.func("k_embed_bf16_expand") catch null;
            const k1 = gpu.func("k_embed_f32_expand") catch null;
            if (k0 != null and k1 != null) d.k_embed_pf = .{ k0.?, k1.? } else d.k_embed_pf_off = true;
        }
        if (d.k_embed_pf) |ke| {
            const per_task = 16;
            const tasks = (n + per_task - 1) / per_task;
            if (table.enc == .bf16 and st.spans.items.len == 0 and st.weight_probe == null) {
                const raw = std.mem.sliceAsBytes(scratch)[0 .. n * H * 2];
                const Ctx = struct {
                    table: @import("../../hardware/cpu/mat.zig").Mat,
                    chunk: []const u32,
                    raw: []u8,
                    H: usize,
                    fn work(x: *anyopaque, k: usize) void {
                        const j: *@This() = @ptrCast(@alignCast(x));
                        const rb = j.H * 2;
                        for (k * per_task..@min(j.chunk.len, (k + 1) * per_task)) |t| {
                            @memcpy(j.raw[t * rb ..][0..rb], j.table.rowsView(j.chunk[t], 1).data);
                        }
                    }
                };
                var ctx: Ctx = .{ .table = table, .chunk = chunk, .raw = raw, .H = H };
                if (st.pool) |pl| pl.run(tasks, &ctx, Ctx.work) else for (0..tasks) |k| Ctx.work(&ctx, k);
                try gpu.segEnd();
                try hal.Backend.upload(bx, raw, gpu.stream);
                var ps = bx;
                var pd = bstreams;
                var Hu: u32 = @intCast(H);
                var hcu: u32 = @intCast(hc);
                var nu: u32 = @intCast(n);
                var pa = [_]?*anyopaque{ &ps, &pd, &Hu, &hcu, &nu };
                try gpu.launch(ke[0], .{ @intCast((H + 255) / 256), nu, 1 }, .{ 256, 1, 1 }, 0, &pa);
                return;
            }
            const compact = scratch[0 .. n * H];
            const Ctx = struct {
                st: *const State,
                table: @import("../../hardware/cpu/mat.zig").Mat,
                chunk: []const u32,
                p0: usize,
                out: []f32,
                H: usize,
                fn work(x: *anyopaque, k: usize) void {
                    const j: *@This() = @ptrCast(@alignCast(x));
                    for (k * per_task..@min(j.chunk.len, (k + 1) * per_task)) |t| {
                        j.st.embed(j.table, j.chunk[t], j.p0 + t, j.out[t * j.H ..][0..j.H]);
                    }
                }
            };
            var ctx: Ctx = .{ .st = st, .table = table, .chunk = chunk, .p0 = p0, .out = compact, .H = H };
            if (st.pool) |pl| if (st.weight_probe == null) pl.run(tasks, &ctx, Ctx.work) else for (0..tasks) |k| Ctx.work(&ctx, k) else for (0..tasks) |k| Ctx.work(&ctx, k);
            try gpu.put(bx, compact);
            var ps = bx;
            var pd = bstreams;
            var Hu: u32 = @intCast(H);
            var hcu: u32 = @intCast(hc);
            var nu: u32 = @intCast(n);
            var pa = [_]?*anyopaque{ &ps, &pd, &Hu, &hcu, &nu };
            try gpu.launch(ke[1], .{ @intCast((H + 255) / 256), nu, 1 }, .{ 256, 1, 1 }, 0, &pa);
            return;
        }
    }
    embedChunk(st, table, chunk, p0, scratch, H, hc);
    try gpu.put(bstreams, scratch[0 .. n * H * hc]);
}

/// The chunk's embedding rows into each token's hc streams. The table's rows fault in from
/// the disk (4 KB each, scattered), so the pool reads them a few tokens a task.
fn embedChunk(st: *const State, table: @import("../../hardware/cpu/mat.zig").Mat, chunk: []const u32, p0: usize, streams: []f32, H: usize, hc: usize) void {
    const per_task = 16;
    const Ctx = struct {
        st: *const State,
        table: @import("../../hardware/cpu/mat.zig").Mat,
        chunk: []const u32,
        p0: usize,
        streams: []f32,
        H: usize,
        hc: usize,
        fn work(x: *anyopaque, k: usize) void {
            const j: *@This() = @ptrCast(@alignCast(x));
            for (k * per_task..@min(j.chunk.len, (k + 1) * per_task)) |t| {
                const r = j.streams[t * j.H * j.hc ..][0 .. j.H * j.hc];
                j.st.embed(j.table, j.chunk[t], j.p0 + t, r[0..j.H]);
                for (1..j.hc) |s| @memcpy(r[s * j.H ..][0..j.H], r[0..j.H]);
            }
        }
    };
    var ctx: Ctx = .{ .st = st, .table = table, .chunk = chunk, .p0 = p0, .streams = streams, .H = H, .hc = hc };
    const tasks = (chunk.len + per_task - 1) / per_task;
    if (st.pool) |pl| if (st.weight_probe == null) return pl.run(tasks, &ctx, Ctx.work);
    for (0..tasks) |k| Ctx.work(&ctx, k);
}
