//! The experts of a chunk, computed.
const std = @import("std");
const xpf_wide = @import("../xpf_wide.zig");
const moe = @import("../../../experts/choosing/moe.zig");
const pp = @import("../../pf_prof.zig");
const xpf = @import("../xpf.zig");
const B = xpf.B;
const Ptr = xpf.Ptr;
const Packed = xpf.Packed;
const Piece = xpf.Piece;
const XPf = xpf.XPf;
const mixItem = xpf.mixItem;

/// Queue model layer li's GPU experts (gpuIds) for the n tokens of x (device, [n][H]),
/// routed and grouped in b (moe.group). The slots of the others (cpuIds) are the caller's.
pub fn launch(x: *XPf, li: usize, b: *const moe.Batch, n: usize, xd: Ptr) !void {
    const gpu = x.gpu;
    const ix: usize = @intCast(x.lix[li]);
    const H = x.H;
    const I = x.I;
    const P = n * x.k;
    std.debug.assert(n <= x.cap);
    XPf.launches += 1;
    try x.seek(ix);
    if (x.skip) { // the late pieces now, routed experts only
        for (x.used, 0..) |*u, e| u.* = b.start[e + 1] > b.start[e];
        x.known = .{ x.cur, x.cur + x.ppl };
        try gpu.segEnd();
        if (x.late_ix) |p| x.timeLate(p); // (done by now)
        try B.recordEvent(x.ev_beg[ix], gpu.stream);
        x.from_ix = x.last_ix;
    }
    // tables: work items, order (the GPU's slots by place), inv (slot -> its index
    // there, ~0 on the CPU), wts
    const Pc = x.cap * x.k;
    const work = x.host[0 .. 4 * x.wmax];
    const order = x.host[4 * x.wmax ..][0..Pc];
    const inv = x.host[4 * x.wmax + Pc ..][0..Pc];
    const wts = x.host[4 * x.wmax + 2 * Pc ..][0..Pc];
    const ids = x.ids[ix * x.E ..][0..x.E];
    const pst = x.pst;
    var q: u32 = 0;
    for (ids[0..x.eg], 0..) |e, p| {
        pst[p] = q;
        const run = b.order[b.start[e]..b.start[e + 1]];
        @memcpy(order[q..][0..run.len], run);
        q += @intCast(run.len);
    }
    pst[x.eg] = q;
    @memcpy(wts[0..P], @as([]const u32, @ptrCast(b.wts[0..P])));
    @memset(inv[0..P], 0xffffffff);
    for (order[0..q], 0..) |sl, i| inv[sl] = @intCast(i);
    const li_ = x.li_of(ix);
    const wide = li_ < x.wide.len and x.wide[li_];
    var nw: u32 = 0;
    for (0..x.ppl) |j| {
        x.wstart[j] = nw;
        const e0 = j * x.pe;
        x.places(ix, e0, @min(x.eg, e0 + x.pe) -| e0);
        if (wide) {
            const np = @min(x.eg, e0 + x.pe) -| e0;
            x.wlists[j] = .fill(work[4 * nw ..], Piece{ .x = x, .li = li_, .ids = ids[e0..][0..np], .pst = pst[e0..][0 .. np + 1], .len = np });
            nw += x.wlists[j].len();
        } else for (e0..@min(x.eg, e0 + x.pe)) |p| {
            var t = pst[p];
            while (t < pst[p + 1]) : (t += @intCast(x.tn)) {
                const cnt: u32 = @intCast(@min(x.tn, pst[p + 1] - t));
                work[4 * nw ..][0..4].* = if (x.mix) mixItem(p - e0, x.is4(ix, 0, ids[p]), x.is4(ix, 1, ids[p]), t, cnt, x.ppos[p - e0], x.ppos[x.pe + 1 + p - e0]) else .{ @intCast(p - e0), t, cnt, 0 };
                nw += 1;
            }
        }
    }
    x.wstart[x.ppl] = nw;
    try gpu.put(x.tab, @ptrCast(x.host));
    // x to int8 per 64, rotated with the layer's signs if it has them
    var px = xd;
    var pq = x.xq;
    var ps = x.xs;
    const seeds = x.seeds[ix];
    if (seeds) |sd| {
        var cols: u32 = @intCast(H);
        var seed = sd[0];
        var p = [_]?*anyopaque{ &px, &pq, &ps, &cols, &seed };
        try gpu.launch(x.k_[1], .{ @intCast(n), 1, 1 }, .{ @intCast(@min(1024, H / 2)), 1, 1 }, 0, &p);
    } else {
        var flat: u32 = @intCast(n * H);
        var p = [_]?*anyopaque{ &px, &pq, &ps, &flat };
        try gpu.launch(x.k_[0], .{ @intCast((n * H / 64 + 7) / 8), 1, 1 }, .{ 256, 1, 1 }, 0, &p);
    }
    if (x.skip) { // the late copies after the tables: their upload would queue behind them
        try gpu.segEnd();
        const timed = x.stager == null; // (the stager's thread queues them)
        if (timed) try B.recordEvent(x.ev_l[0], x.copy);
        try x.fillTo(x.known[1]); // (the next layer's early pieces go between its kernels)
        if (timed) try B.recordEvent(x.ev_l[1], x.copy);
        x.late_ix = if (timed) ix else null;
    }
    for (0..x.ppl) |j| {
        const s = x.cur % x.R;
        if (!x.skip_copy) {
            if (x.stager) |st| try st.wait(x.job[s]);
            try gpu.segEnd();
            pp.mark(.xker);
            try B.waitEvent(gpu.stream, x.ev_copied[s]);
            pp.mark(.xwait);
        }
        const w0 = x.wstart[j];
        const nwj = x.wstart[j + 1] - w0;
        if (nwj > 0) {
            const e0 = j * x.pe;
            const p0 = pst[e0];
            const np = pst[@min(x.eg, e0 + x.pe)] - p0;
            var w = x.slot(s);
            var sc = w + x.off(1);
            var wk = x.tab + 16 * w0;
            var ord = x.tab + 16 * x.wmax;
            var kk: u32 = @intCast(x.k);
            var out = if (x.aliasGu()) x.yk + p0 * (4 * H - 8 * I) else x.gu;
            var rows: u32 = @intCast(2 * I);
            var cols: u32 = @intCast(H);
            var scs = [2]u64{ x.per[1], x.per[3] }; // (mix's kernels: from one place's scales to the next)
            var p1 = [_]?*anyopaque{ &w, &sc, &wk, &pq, &ps, &ord, &kk, &out, &rows, &cols, &scs[0] };
            const wio: xpf_wide.Io = .{ .xq = pq, .xs = ps, .out = out, .rows = rows, .cols = cols, .order = ord, .k = kk };
            if (wide) try xpf_wide.launch(gpu, x.k_wide.?, x.wlists[j], 0, .{ .w = w, .sc = sc, .sc_stride = scs[0], .resident = false }, wk, wio) else try gpu.launch(x.k_[2], .{ rows / 64, nwj, 1 }, .{ 256, 1, 1 }, x.xpf_smem, p1[0..if (x.mix) 11 else 10]);
            var g = if (x.aliasGu()) x.yk + p0 * 4 * H else x.gu + p0 * 8 * I;
            var all = x.all;
            var a = x.aq + p0 * I;
            var as = x.as + p0 * I / 16;
            var Iu: u32 = @intCast(I);
            if (seeds) |sd| {
                var seed = sd[1];
                var p2 = [_]?*anyopaque{ &g, &all, &a, &as, &Iu, &seed };
                try gpu.launch(x.k_[4], .{ np, 1, 1 }, .{ @intCast(@min(1024, I / 2)), 1, 1 }, 0, &p2);
            } else {
                var p2 = [_]?*anyopaque{ &g, &all, &a, &as, &Iu };
                try gpu.launch(x.k_[3], .{ @intCast((I / 64 + 7) / 8), np, 1 }, .{ 256, 1, 1 }, 0, &p2);
            }
            var wd = x.slot(s) + x.off(2);
            var sd2 = x.slot(s) + x.off(3);
            var aq = x.aq;
            var asd = x.as;
            var yk = x.yk;
            var rows2: u32 = @intCast(H);
            var cols2: u32 = @intCast(I);
            var p3 = [_]?*anyopaque{ &wd, &sd2, &wk, &aq, &asd, &yk, &rows2, &cols2, &scs[1] };
            const dio: xpf_wide.Io = .{ .xq = aq, .xs = asd, .out = yk, .rows = rows2, .cols = cols2, .order = ord, .k = kk };
            if (wide) try xpf_wide.launch(gpu, x.k_wide.?, x.wlists[j], 1, .{ .w = wd, .sc = sd2, .sc_stride = scs[1], .resident = false }, wk, dio) else try gpu.launch(x.k_[5], .{ rows2 / 64, nwj, 1 }, .{ 256, 1, 1 }, x.xpf_smem, p3[0..if (x.mix) 9 else 8]);
        }
        try gpu.segEnd();
        try B.recordEvent(x.ev_free[s], gpu.stream);
        x.cur += 1;
        try x.fill();
    }
    for (x.last[ix * x.E ..][0..x.E], 0..) |*c, e| c.* = b.start[e + 1] - b.start[e];
    x.pend = ix;
    x.n_last = n;
    pp.mark(.xker);
}

/// Queue all E experts of VRAM-resident layer li (zero PCIe copy, single launch per stage).
pub fn launchRes(x: *XPf, li: usize, b: *const moe.Batch, n: usize, xd: Ptr) !void {
    const gpu = x.gpu;
    const H = x.H;
    const I = x.I;
    const P = n * x.k;
    std.debug.assert(n <= x.cap and x.hasRes(li));
    XPf.launches += 1;
    const Pc = x.cap * x.k;
    const work = x.host[0 .. 4 * x.wmax];
    const order = x.host[4 * x.wmax ..][0..Pc];
    const inv = x.host[4 * x.wmax + Pc ..][0..Pc];
    const wts = x.host[4 * x.wmax + 2 * Pc ..][0..Pc];
    @memcpy(order[0..P], b.order[0..P]);
    @memcpy(wts[0..P], @as([]const u32, @ptrCast(b.wts[0..P])));
    for (order[0..P], 0..) |sl, i| inv[sl] = @intCast(i);
    var nw: u32 = 0;
    const wide: ?xpf_wide.Lists = if (x.wide[li]) .fill(work, Packed{ .at = x.rat.?.*[li], .start = b.start, .H = H, .I = I, .len = x.E }) else null;
    if (wide == null) for (0..x.E) |e| {
        var t = b.start[e];
        const end = b.start[e + 1];
        const at: u32 = if (x.mix) @intCast(e * x.res_stride / 128) else 0; // both halves' tiles a slot apart
        while (t < end) : (t += @intCast(x.tn)) {
            const cnt: u32 = @intCast(@min(x.tn, end - t));
            work[4 * nw ..][0..4].* = if (x.mix) mixItem(e, x.res_four[li * x.E + e] & 1 != 0, x.res_four[li * x.E + e] & 2 != 0, t, cnt, at, at) else .{ @intCast(e), t, cnt, 0 };
            nw += 1;
        }
    };
    try gpu.put(x.tab, @ptrCast(x.host));
    var px = xd;
    var pq = x.xq;
    var ps = x.xs;
    const seeds = x.res_seeds[li];
    if (seeds) |sd| {
        var cols: u32 = @intCast(H);
        var seed = sd[0];
        var p = [_]?*anyopaque{ &px, &pq, &ps, &cols, &seed };
        try gpu.launch(x.k_[1], .{ @intCast(n), 1, 1 }, .{ @intCast(@min(1024, H / 2)), 1, 1 }, 0, &p);
    } else {
        var flat: u32 = @intCast(n * H);
        var p = [_]?*anyopaque{ &px, &pq, &ps, &flat };
        try gpu.launch(x.k_[0], .{ @intCast((n * H / 64 + 7) / 8), 1, 1 }, .{ 256, 1, 1 }, 0, &p);
    }
    if (wide) |lists| {
        const at: xpf_wide.Half = .{ .w = x.res[li], .sc = x.res[li], .sc_stride = 16, .resident = true };
        const ord = x.tab + 16 * x.wmax;
        const Iu: u32 = @intCast(I);
        try xpf_wide.launch(gpu, x.k_wide.?, lists, 0, at, x.tab, .{ .xq = x.xq, .xs = x.xs, .out = x.gu, .rows = 2 * Iu, .cols = @intCast(H), .order = ord, .k = @intCast(x.k) });
        try x.resAct(P, seeds);
        try xpf_wide.launch(gpu, x.k_wide.?, lists, 1, at, x.tab, .{ .xq = x.aq, .xs = x.as, .out = x.yk, .rows = @intCast(H), .cols = Iu, .order = ord, .k = @intCast(x.k) });
    } else if (nw > 0) {
        const base = x.res[li];
        var w = base + x.res_off[0];
        var sc = base + x.res_off[1];
        var wk = x.tab;
        var ord = x.tab + 16 * x.wmax;
        var kk: u32 = @intCast(x.k);
        var out = x.gu;
        var rows: u32 = @intCast(2 * I);
        var cols: u32 = @intCast(H);
        var stride: u64 = x.res_stride;
        var p1 = [_]?*anyopaque{ &w, &sc, &wk, &pq, &ps, &ord, &kk, &out, &rows, &cols, &stride };
        try gpu.launch(if (x.res_gu4[li]) x.k_res_gu4 else x.k_res[0], .{ rows / (if (x.res_gu4[li]) x.res_rows[0] else 64), nw, 1 }, .{ 256, 1, 1 }, x.xpf_smem, &p1);
        try x.resAct(P, seeds);
        var wd = base + x.res_off[2];
        var sd2 = base + x.res_off[3];
        var aq = x.aq;
        var asd = x.as;
        var yk = x.yk;
        var rows2: u32 = @intCast(H);
        var cols2: u32 = @intCast(I);
        var p3 = [_]?*anyopaque{ &wd, &sd2, &wk, &aq, &asd, &yk, &rows2, &cols2, &stride };
        try gpu.launch(x.k_res[1], .{ rows2 / x.res_rows[1], nw, 1 }, .{ 256, 1, 1 }, x.xpf_smem, &p3);
    }
    x.pend = null;
    pp.mark(.xker);
}

/// act over every slot's gate_up of a resident layer, quantized for down.
pub fn resAct(x: *XPf, P: usize, seeds: ?[2]u32) !void {
    var g = x.gu;
    var all = x.all;
    var a = x.aq;
    var as = x.as;
    var Iu: u32 = @intCast(x.I);
    if (seeds) |sd| {
        var seed = sd[1];
        var p = [_]?*anyopaque{ &g, &all, &a, &as, &Iu, &seed };
        try x.gpu.launch(x.k_[4], .{ @intCast(P), 1, 1 }, .{ @intCast(@min(1024, x.I / 2)), 1, 1 }, 0, &p);
    } else {
        var p = [_]?*anyopaque{ &g, &all, &a, &as, &Iu };
        try x.gpu.launch(x.k_[3], .{ @intCast((x.I / 64 + 7) / 8), @intCast(P), 1 }, .{ 256, 1, 1 }, 0, &p);
    }
}

/// Layer p's late copies: how long they copied, and how long they queued behind earlier
/// copies after its routing (tests, bench).
pub fn timeLate(x: *XPf, p: usize) void {
    x.late_ix = null;
    const a = B.elapsedMs(x.ev_l[0], x.ev_l[1]);
    if (a <= 0) return;
    x.late_t[0] += a;
    x.late_t[1] += @max(0, B.elapsedMs(x.ev_beg[p], x.ev_l[0]));
    x.late_t[2] += 1;
}

/// After the caller's CPU share (cpuIds): the next chunk's places for the layer just
/// launched, if its copies are not queued yet (a ring under the rest of the cycle).
pub fn adaptLast(x: *XPf) void {
    const ix = x.pend orelse return;
    x.pend = null;
    if (x.skip) if (x.from_ix) |f| { // the gap before this layer's routing, measured
        const t = B.elapsedMs(x.ev_end[f], x.ev_beg[ix]);
        if (t > 0) x.tr[ix] = t / @as(f32, @floatFromInt(x.n_last));
    };
    if (!(x.adapt or x.skip) or x.R + x.ppl > x.spans.len * x.ppl) return;
    if (x.adapt) x.rerank(ix);
    x.decide(ix, x.n_last);
}

/// y (device, [n][H]) = the weighted sums of the experts launch queued, plus y if acc
/// (the CPU's share, uploaded in between).
pub fn finish(x: *XPf, n: usize, y: Ptr, acc: bool) !void {
    const ix = x.pend;
    x.adaptLast();
    const Pc = x.cap * x.k;
    var yk = x.yk;
    var w = x.tab + 4 * (4 * x.wmax + 2 * Pc);
    var inv = x.tab + 4 * (4 * x.wmax + Pc);
    var py = y;
    var H: u32 = @intCast(x.H);
    var k: u32 = @intCast(x.k);
    var nn: u32 = @intCast(n);
    var a: u32 = @intFromBool(acc);
    var p = [_]?*anyopaque{ &yk, &w, &inv, &py, &H, &k, &nn, &a };
    if (x.k_sum_120) |fs| if (x.yk % 32 == 0 and y % 32 == 0) {
        try x.gpu.launch(fs, .{ @intCast(n), @intCast((x.H + 2047) / 2048), 1 }, .{ 256, 1, 1 }, 0, &p);
    } else try x.gpu.launch(x.k_[6], .{ @intCast((n * x.H + 255) / 256), 1, 1 }, .{ 256, 1, 1 }, 0, &p) else try x.gpu.launch(x.k_[6], .{ @intCast((n * x.H + 255) / 256), 1, 1 }, .{ 256, 1, 1 }, 0, &p);
    if (ix) |i| if (x.skip) { // the next layer's gap starts here
        try x.gpu.segEnd();
        try B.recordEvent(x.ev_end[i], x.gpu.stream);
        x.last_ix = i;
    };
}
