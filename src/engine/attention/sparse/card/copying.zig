//! What a chat's memory on the card lacks, sent there.
const std = @import("std");
const hal = @import("../../../hardware/hal.zig");
pub const State = @import("../../../models/qwen4/state.zig").State;
pub const AttnState = @import("../attn.zig").AttnState;
pub const Rows = @import("../../../kv_cache/pages.zig").Rows;
const fit = @import("../attn_fit.zig");
const attn_dev = @import("../attn_dev.zig");
const near = @import("near.zig");
const B = attn_dev.B;
const Ptr = attn_dev.Ptr;
const Layer = attn_dev.Layer;
const keepFree = attn_dev.keepFree;
const AttnDev = attn_dev.AttnDev;
const Prefix = AttnDev.Prefix;
pub const keysOff = AttnDev.keysOff;

pub fn setLong(a: *AttnDev, v: usize) void {
    _ = AttnDev.long_total.fetchAdd(v, .monotonic);
    _ = AttnDev.long_total.fetchSub(a.long_held, .monotonic);
    a.long_held = v;
}

/// Whether layer li has only its index keys mirrored (pick, then the CPU attends).
pub fn keysOn(a: *const AttnDev, li: usize) bool {
    return if (a.layers[li]) |x| x.keys else false;
}

/// Whether layer li's core runs on the mirror.
pub fn has(a: *const AttnDev, li: usize) bool {
    return if (a.layers[li]) |x| x.on else false;
}

/// Whether every attention layer is mirrored.
pub fn full(a: *const AttnDev) bool {
    for (a.layers) |l| if (l) |x| if (!x.on) return false;
    return true;
}

/// The host's K and V rows in the mirror's codec.
pub fn kvRows(a: *const AttnDev, as: *AttnState) [2]*Rows {
    return if (a.i8) .{ &as.k8, &as.v8 } else if (a.nv4) .{ &as.k4, &as.v4 } else .{ &as.k, &as.v };
}

/// Mirror the host's KV, index keys and open group (st.pos tokens).
pub fn build(a: *AttnDev, st: *const State, more: usize) !void {
    const m = a.m;
    const n = st.pos;
    const nv4 = st.kv_codec == .nvfp4;
    const is_i8 = st.kv_codec == .int8;
    for (st.layers, a.layers) |*ls, l| if (l != null) {
        const as = &ls.attn.?;
        const kv = if (is_i8) [2]*Rows{ &as.k8, &as.v8 } else if (nv4) [2]*Rows{ &as.k4, &as.v4 } else [2]*Rows{ &as.k, &as.v };
        if (kv[0].len != n or kv[1].len != n or as.groups.len != n / m.gsz or as.tail_n != n % m.gsz) return error.KvMismatch;
    };
    var sound = a.kept and a.st == st;
    a.kept = false; // until this build is whole
    if (a.st != st) a.not_whole = std.math.maxInt(usize);
    try a.gpu.segEnd(); // allocating and copying sync the stream: no capture open
    const grow = a.needLong(n + more);
    const shrink = n + more <= attn_dev.long_from and a.long_held > 0; // a long grant back
    if (shrink) a.setLong(0);
    const far = n + more > attn_dev.far_from and hal.api == .cuda and !hal.hip and !hal.metal and a.own_cap == null and !a.far_off and near.fits(m, (if (is_i8) m.shapeI8(false) else m.shape(nv4, false)).kvRow());
    if (n + more > a.cap or nv4 != a.nv4 or is_i8 != a.i8 or shrink or grow or far != a.far) {
        a.dropMirror();
        sound = false; // new buffers: every row goes up
        if (grow) a.takeLong();
        a.nv4 = nv4;
        a.i8 = is_i8;
        a.far = far;
        var want: usize = 0;
        for (a.layers) |l| want += @intFromBool(l != null);
        var sh0 = if (is_i8) m.shapeI8(a.f8_cfg) else m.shape(nv4, a.f8_cfg);
        sh0.far = far;
        if (far) sh0.extra = near.layerBytes(m, sh0.kvRow());
        const rm = @max(attn_dev.min_room, if (n > attn_dev.long_from) n / 16 else n / 4); // (a longer prompt drops the mirror anyway)
        // The plan's share, in bytes: a smaller codec holds more tokens in it. Past it every layer still
        // goes on the card where the expert cache can make room: one layer on the CPU costs a token
        // ~9 ms (3070 Ti, 45K tokens), far more than the cache's slots win back.
        const share = @max(attn_dev.plan_grant, a.long_held, std.math.mul(usize, a.own_cap orelse attn_dev.max_cap, want * m.tokBytes()) catch std.math.maxInt(usize));
        const whole = sh0.bytes(want, std.mem.alignForward(usize, n + more + rm, 8 * m.gsz));
        const keep = keepFree();
        const vram = struct {
            fn past(k: u64) usize {
                return if (B.memInfo()) |mi| mi.free -| k else std.math.maxInt(usize);
            }
        };
        var bud = attn_dev.budget orelse @min(share, a.limit);
        if (attn_dev.budget == null and !attn_dev.ram_shared and a.own_cap == null and whole > share and whole <= a.limit and n < a.not_whole) {
            if (attn_dev.grant) |g| g(whole, keep);
            if (vram.past(keep) >= whole) bud = whole else a.not_whole = n; // no use asking again past this length
        } else if (attn_dev.grant) |g| g(@min(bud, whole), keep);
        if (attn_dev.budget == null) bud = @min(bud, vram.past(keep));
        fit.threads = if (st.pool) |pl| pl.threads.len + 1 else 1;
        const p = if (attn_dev.keys_mode and a.keys_ok and !keysOff() and !attn_dev.vram_only) fit.planKeys(sh0, want, n, more, rm, attn_dev.min_room, bud) else fit.plan(sh0, want, n, more, rm, attn_dev.min_room, bud);
        if (p.layers + p.keys == 0) return error.MirrorDoesNotFit;
        if (attn_dev.vram_only and p.layers < want) return error.MirrorDoesNotFit; // whole or not at all
        a.f8 = a.f8_cfg or p.f8;
        const sh = if (is_i8) m.shapeI8(a.f8) else m.shape(nv4, a.f8);
        if (p.layers < want) std.debug.print("gpu attention: {d} of {d} layers fit in VRAM at {d} tokens, {d} more with index keys alone{s}\n", .{ p.layers, want, n, p.keys, if (p.f8) " (FP8)" else "" });
        try a.reserve(p.cap);
        var k = p.layers + p.keys;
        for (a.layers) |*l| if (l.*) |*x| {
            if (k == 0) break;
            k -= 1;
            x.g = try B.allocFor(.mirror, p.cap / m.gsz * sh.keyRow());
            if (k < p.keys) {
                x.keys = true;
                continue;
            }
            if (far) {
                for ([_]*hal.HostRing{ &x.rk, &x.rv }, [_]*Ptr{ &x.k, &x.v }) |h, to| {
                    h.* = B.allocHostRing(p.cap * sh.kvRow()) catch |e| {
                        a.far_off = true; // (the caller drops this mirror; the next build is in VRAM)
                        return e;
                    };
                    to.* = h.dev_ptr;
                }
                try near.make(a, x);
            } else {
                x.k = try B.allocFor(.mirror, p.cap * sh.kvRow());
                x.v = try B.allocFor(.mirror, p.cap * sh.kvRow());
            }
            x.tail = try B.allocFor(.mirror, m.D * 4);
            x.on = true;
        };
        @import("../../../hardware/gpu.zig").noteVram(.mirror);
    }
    try a.gpu.segEnd();
    try near.forget(a);
    a.sent = 0;
    for (st.layers, a.layers) |*ls, *l| if (l.*) |*x| {
        const as = &ls.attn.?;
        const lo = if (sound and x.on) a.keptRows(as, n) else 0;
        if (x.on) try a.upLayer(as, x.*, lo);
        if (x.keys) try a.upKeys(x, &as.groups, if (sound) @min(x.kg, as.groups.kept(a.stamp)) else 0);
        a.sent = @max(a.sent, n - lo);
    };
    try B.syncStream(a.gpu.stream); // the host pages may change once this returns
    a.stamp = attn_dev.stamps.fetchAdd(1, .monotonic) + 1;
    for (st.layers, a.layers) |*ls, l| if (l != null) {
        const as = &ls.attn.?;
        for (a.kvRows(as) ++ [_]*Rows{&as.groups}) |r| r.mark(a.stamp);
    };
    a.st = st;
    a.pos = n;
    a.stale = false;
}

/// The leading tokens whose K, V and index keys the host has not touched since the last build
/// and the mirror holds (decode's own rows count as touched: they go up again).
pub fn keptRows(a: *const AttnDev, as: *AttnState, n: usize) usize {
    const kv = a.kvRows(as);
    return @min(n, a.pos, kv[0].kept(a.stamp), kv[1].kept(a.stamp), as.groups.kept(a.stamp) * a.m.gsz);
}

/// Whether a may stand in for st's host rows in a prompt: it holds st's rows, sound (stale only
/// by hostMoved, so kept) and in st's codec. prefix tells which of its rows still hold.
pub fn soundFor(a: *const AttnDev, st: *const State) bool {
    if (a.off or a.cap == 0 or a.st != st or st.kv_f32 or !(a.kept or !a.stale)) return false;
    return a.nv4 == (st.kv_codec == .nvfp4) and a.i8 == (st.kv_codec == .int8);
}

pub fn prefix(a: *const AttnDev, li: usize, as: *const AttnState, n: usize) Prefix {
    const none: Prefix = .{ .k = 0, .v = 0, .rows = 0 };
    if (li >= a.layers.len) return none;
    const x = a.layers[li] orelse return none;
    if (!x.on) return none;
    const kr = if (a.i8) &as.k8 else if (a.nv4) &as.k4 else &as.k;
    const vr = if (a.i8) &as.v8 else if (a.nv4) &as.v4 else &as.v;
    const sh = if (a.i8) a.m.shapeI8(false) else a.m.shape(a.nv4, false);
    if (kr.row_bytes != sh.kvRow() or vr.row_bytes != kr.row_bytes) return none;
    return .{ .k = x.k, .v = x.v, .rows = @min(n, a.pos, kr.kept(a.stamp), vr.kept(a.stamp)) };
}

/// A layer's host rows from token lo (keys from group lo/gsz) and open group up.
pub fn upLayer(a: *AttnDev, as: *AttnState, x: Layer, lo: usize) !void {
    const s = a.gpu.stream;
    const kv = a.kvRows(as);
    if (a.far) {
        if (lo < kv[0].len) try B.syncStream(s); // (a kernel on its way may still read these rows)
        inRows(x.rk, kv[0], lo);
        inRows(x.rv, kv[1], lo);
    } else {
        try upRows(x.k, kv[0], lo, s);
        try upRows(x.v, kv[1], lo, s);
    }
    if (a.f8) try a.upKeys8(x.g, &as.groups, lo / a.m.gsz) else try upRows(x.g, &as.groups, lo / a.m.gsz, s);
    try B.upload(x.tail, std.mem.sliceAsBytes(as.tail), s);
}

/// Rows lo.. of r to d (row t at t * row_bytes), a copy a page.
pub fn upRows(d: Ptr, r: *const Rows, lo: usize, s: hal.Stream) !void {
    var t = lo;
    while (t < r.len) {
        const end = @min(r.len, (t / r.pageRows() + 1) * r.pageRows());
        const p = r.pages.items[t >> r.shift] + (t & (r.pageRows() - 1)) * r.row_bytes;
        try B.upload(d + t * r.row_bytes, p[0 .. (end - t) * r.row_bytes], s);
        t = end;
    }
}

/// upRows into pinned RAM.
fn inRows(h: hal.HostRing, r: *const Rows, lo: usize) void {
    const d: [*]u8 = @ptrCast(h.host_ptr.?);
    var t = lo;
    while (t < r.len) {
        const end = @min(r.len, (t / r.pageRows() + 1) * r.pageRows());
        const p = r.pages.items[t >> r.shift] + (t & (r.pageRows() - 1)) * r.row_bytes;
        @memcpy(d[t * r.row_bytes ..][0 .. (end - t) * r.row_bytes], p[0 .. (end - t) * r.row_bytes]);
        t = end;
    }
}

/// f32 key rows lo.. of r to FP8 rows at d, through a page of staging (as prep encodes).
pub fn upKeys8(a: *AttnDev, d: Ptr, r: *const Rows, lo: usize) !void {
    const s = a.gpu.stream;
    if (a.kst == 0) a.kst = try B.allocFor(.mirror, r.pageBytes());
    var t = lo;
    while (t < r.len) {
        const end = @min(r.len, (t / r.pageRows() + 1) * r.pageRows());
        const p = r.pages.items[t >> r.shift] + (t & (r.pageRows() - 1)) * r.row_bytes;
        try B.upload(a.kst, p[0 .. (end - t) * r.row_bytes], s);
        var src = a.kst;
        var dst = d + t * (a.m.D + 4);
        var D: u32 = @intCast(a.m.D);
        var ps = [_]?*anyopaque{ &src, &dst, &D };
        try B.launch(a.f[8], .{ @intCast(end - t), 1, 1 }, .{ 128, 1, 1 }, 0, s, &ps);
        t = end;
    }
}

/// Keys-only layer x's device keys from group lo to the host's (f32 or FP8).
pub fn upKeys(a: *AttnDev, x: *Layer, r: *const Rows, lo: usize) !void {
    if (lo < r.len) {
        if (a.f8) try a.upKeys8(x.g, r, lo) else try upRows(x.g, r, lo, a.gpu.stream);
    }
    x.kg = r.len;
}

/// Keys-only layer li's top groups into sel (attn.core's selection at n_tok = meta's):
/// the host's new keys and the token's index queries iq (normed, roped) go up, sel down.
pub fn pick(a: *AttnDev, li: usize, groups: *const Rows, iq: []const f32, sel: []u32) !void {
    const x = &a.layers[li].?;
    attn_dev.picks += 1;
    try a.gpu.segEnd();
    try a.upKeys(x, groups, x.kg);
    try a.gpu.put(a.iqd, iq[0 .. a.m.ih * a.m.D]);
    try a.select(x.g, a.iqd);
    try a.gpu.get(@ptrCast(sel), a.sel);
}

/// Catch up with host rows written or cut since the mirror last matched (a speculative
/// round): only rows from min(pos, st.pos) and the open group go up. A mirror that
/// cannot (stale, another state, no room) is left to ready's rebuild.
pub fn sync(a: *AttnDev, st: *const State) !void {
    if (a.stale or a.off or a.st != st or st.pos + 1 > a.cap or a.nv4 != (st.kv_codec == .nvfp4) or a.i8 != (st.kv_codec == .int8)) {
        a.stale = true;
        return;
    }
    errdefer a.stale = true;
    const m = a.m;
    const from = @min(a.pos, st.pos);
    try a.gpu.segEnd();
    if (st.pos < a.pos) try near.forget(a);
    for (st.layers, a.layers) |*ls, *l| if (l.*) |*x| if (x.on) {
        const as = &ls.attn.?;
        if (a.kvRows(as)[0].len != st.pos or as.groups.len != st.pos / m.gsz) return error.KvMismatch;
        try a.upLayer(as, x.*, from);
    } else if (x.keys) {
        x.kg = @min(x.kg, from / m.gsz); // pick sends the rest
    };
    if (from < st.pos) try B.syncStream(a.gpu.stream); // the host pages may change once this returns
    a.pos = st.pos;
}

/// Bookkeeping-only sync when the mirror already holds the exact kept rows and open tail:
/// validates state, clamps keys-only `kg` to `from / gsz`, and updates `a.pos` without uploading.
pub fn syncMeta(a: *AttnDev, st: *const State) !void {
    if (a.stale or a.off or a.st != st or st.pos + 1 > a.cap or a.nv4 != (st.kv_codec == .nvfp4) or a.i8 != (st.kv_codec == .int8)) {
        a.stale = true;
        return;
    }
    const m = a.m;
    const from = @min(a.pos, st.pos);
    for (a.layers) |*l| if (l.*) |*x| if (!x.on and x.keys) {
        x.kg = @min(x.kg, from / m.gsz);
    };
    a.pos = st.pos;
}
