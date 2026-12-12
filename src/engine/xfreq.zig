//! Saved expert frequencies (~/.zinc/cache/xfreq-VARIANT.bin): the cache's lfu counts at exit,
//! read at start to fill the slots with what the last session used most, so cold requests hit
//! like warm ones (replay of a 600-token cold trace: 41 -> 61% at 3.1 GB, 39 -> 46% at 1.5 GB;
//! the gain is gone once the cache warms). Serve only (it sets `variant`): gen, kld and the
//! benches start cold, so their numbers do not depend on the last session.
//! ZINC_XCACHE_SEED=0: off; =1: on everywhere.
const std = @import("std");
const hal = @import("../gpu/hal.zig");
const XCache = @import("xcache.zig").XCache;
const bpx = @import("bpx.zig");

const magic = "ZXF1";

/// The weights and experts file's id (serve: conv_setup.variant), so counts stay with them.
pub var variant: ?u64 = null;

fn on() bool {
    if (std.c.getenv("ZINC_XCACHE_SEED")) |v| return v[0] != '0';
    return variant != null;
}

fn path(buf: []u8) ?[]const u8 {
    if (@import("builtin").is_test or !on()) return null;
    const io = std.Io.Threaded.global_single_threaded.io();
    const home = std.mem.span(std.c.getenv("HOME") orelse return null);
    return std.fmt.bufPrint(buf, "{s}/{s}/cache/xfreq-{x}.bin", .{ home, @import("../config.zig").dataDirName(io, home), variant orelse 0 }) catch null;
}

/// The model's cache (load ran for it, in makeCache). Only it saves: an MTP head's cache is
/// one resident layer, and its [1][E] would overwrite the model's counts with a shape they
/// never load. (Not quota > 0: idle release shrinks the model's cache to no slots.)
var model_cache: ?*const XCache = null;

fn keeps(x: *const XCache) bool {
    return x.uses > 0 and x == model_cache;
}

/// Header (magic, u16 layers, u16 experts), then [L][E] f32 counts.
pub fn encode(gpa: std.mem.Allocator, x: *const XCache) ![]u8 {
    const n = x.layers * x.experts;
    const b = try gpa.alloc(u8, 8 + 4 * n);
    @memcpy(b[0..4], magic);
    std.mem.writeInt(u16, b[4..6], @intCast(x.layers), .little);
    std.mem.writeInt(u16, b[6..8], @intCast(x.experts), .little);
    for (0..n) |i| {
        const v = x.s.score(i);
        std.mem.writeInt(u32, b[8 + 4 * i ..][0..4], @bitCast(if (std.math.isFinite(v)) v else 0), .little); // a NaN count must not outlive the session
    }
    return b;
}

/// The counts in b if they fit x's shape.
pub fn decode(b: []const u8, x: *const XCache, out: []f32) bool {
    const n = x.layers * x.experts;
    if (b.len != 8 + 4 * n or !std.mem.eql(u8, b[0..4], magic)) return false;
    if (std.mem.readInt(u16, b[4..6], .little) != x.layers or std.mem.readInt(u16, b[6..8], .little) != x.experts) return false;
    for (0..n) |i| { // every value sane first: a bad file writes none of them
        const v: f32 = @bitCast(std.mem.readInt(u32, b[8 + 4 * i ..][0..4], .little));
        if (!std.math.isFinite(v) or v < 0) return false;
    }
    for (out[0..n], 0..) |*v, i| v.* = @bitCast(std.mem.readInt(u32, b[8 + 4 * i ..][0..4], .little));
    return true;
}

/// At exit (after the last step).
pub fn save(x: *const XCache) void {
    if (!keeps(x)) return;
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const p = path(&buf) orelse return;
    const io = std.Io.Threaded.global_single_threaded.io();
    const b = encode(x.gpa, x) catch return;
    defer x.gpa.free(b);
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = b }) catch {};
}

/// At start, before any step: the counts from the file if there is one, then the warm start
/// armed (it uploads nothing here, so 'ready' waits for none of it). The RAM tier's scores
/// come from the rest (memory audit 12-11: it started empty).
pub fn load(x: *XCache, layers: []const ?bpx.Layer) void {
    model_cache = x;
    var heat = false;
    var pbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (path(&pbuf)) |p| {
        const io = std.Io.Threaded.global_single_threaded.io();
        if (std.Io.Dir.cwd().readFileAlloc(io, p, x.gpa, .limited(64 << 20))) |b| {
            defer x.gpa.free(b);
            if (decode(b, x, x.s.cnt)) {
                @memset(x.s.at, x.s.token);
                heat = true;
            }
        } else |_| {}
    }
    const w = if (on()) arm(x, layers, heat) else null;
    const t = @import("xtier.zig").current orelse return;
    const prior = x.gpa.alloc(f32, x.layers * x.experts) catch return;
    defer x.gpa.free(prior);
    tierSeed(x, if (w) |v| v.order else &.{}, prior);
    t.seed(prior);
}

/// The saved counts of the experts the CPU will run: 0 for one VRAM holds or the warm start
/// will put there (a resident layer's, a slot's, `order`'s first fit into the empty slots).
fn tierSeed(x: *const XCache, order: []const WarmEntry, out: []f32) void {
    for (out, 0..) |*v, i| v.* = if (x.resident(i / x.experts) or x.s.slot_of[i] != -1) 0 else x.s.cnt[i];
    if (order.len == 0) return;
    const room = x.gpa.alloc(u32, x.layers) catch return;
    defer x.gpa.free(room);
    for (room, 0..) |*r, l| {
        r.* = 0;
        for (x.s.base[l]..x.s.base[l + 1]) |sl| r.* += @intFromBool(x.s.owner[sl] == -1);
    }
    for (order) |en| {
        const i = en.li * x.experts + en.e;
        if (room[en.li] == 0 or x.resident(en.li) or x.s.slot_of[i] != -1) continue;
        room[en.li] -= 1;
        out[i] = 0;
    }
}

// The warm start fills the empty slots in the background: hottest first with heat, else
// spread (expert 0 of every layer, then 1...). A chunk picks its slots on the layout as it
// is and stages, uploads, syncs and maps them in one call: no slot index outlives the call,
// so a resize between chunks (xadapt, an idle release, rebalance) meets none, and normal
// fills are never held back. The governor moves it between requests (idleTick), decode
// steps a little at a time (flushFills). It ends when done, after ZINC_WARM_S seconds
// (default 20) of it, or at a failed chunk, with one line.

pub const warm_budget_default_ns: u64 = 20 * std.time.ns_per_s;

/// ZINC_WARM_S seconds of filling, in ns; unparseable keeps the 20 s default, <=0 none.
fn budgetNsFrom(v: ?[*:0]const u8) u64 {
    const s = std.mem.span(v orelse return warm_budget_default_ns);
    const sec = std.fmt.parseFloat(f64, s) catch return warm_budget_default_ns;
    if (!(sec > 0)) return 0;
    return @intFromFloat(sec * @as(f64, @floatFromInt(std.time.ns_per_s)));
}

fn budgetNs() u64 {
    return budgetNsFrom(std.c.getenv("ZINC_WARM_S"));
}

/// A decode step's chunk (3 slots on the 35B); a governor poll's chunks, for up to idle_ms.
pub var step_bytes: usize = 4 << 20;
pub var idle_bytes: usize = 64 << 20;
pub var idle_ms: u64 = 50;
/// The most a gap between two chunks spends of the budget (two polls): a prefill holding
/// the gate, when no chunk can move, does not use it up.
const gap_ns: u64 = 500 * std.time.ns_per_ms;
/// Test hook: the chunk (by count) whose upload fails.
pub var test_fail_chunk: ?usize = null;

pub const WarmEntry = struct { li: u32, e: u32 };
const busy: i32 = -2; // xslots': being filled

/// The fill in flight (serve's model cache), for the governor.
pub var active: ?*Warm = null;

pub const Warm = struct {
    x: *XCache,
    src: []?bpx.Layer, // [L] the layers' experts; null: not filled
    order: []WarmEntry, // every expert of the filled layers, in fill order
    next: usize = 0, // where the next chunk looks from
    gen: u32, // the layout `next` holds for (x.layout_gen)
    cur: []u32, // [L] a chunk's next slot to try
    took: []Took = &.{}, // a chunk's picks (made with buf)
    buf: []u8 = &.{}, // staging, made at the first chunk
    ring: hal.HostRing = .{},
    filled: usize = 0,
    chunks: usize = 0,
    budget_ns: u64,
    t0: u64 = 0, // the first chunk
    last: u64 = 0, // the last chunk
    spent: u64 = 0, // of budget_ns
    heat: bool,

    const Took = struct { sl: u32, i: u32 };
};

pub const Got = enum { more, wait, ended };
const Why = enum { done, budget, failed, memory };

fn nowNs() u64 {
    return @intCast(std.Io.Timestamp.now(std.Io.Threaded.global_single_threaded.io(), .awake).nanoseconds);
}

/// Every expert of the layers not skipped, in fill order: heated ones hottest first (ties in
/// file order), then the rest spread across layers. O(n log n).
fn warmOrder(gpa: std.mem.Allocator, cnt: []const f32, skip: []const bool) ![]WarmEntry {
    const L = skip.len;
    const E = cnt.len / L;
    var n: usize = 0;
    for (skip) |s| n += if (s) 0 else E;
    const out = try gpa.alloc(WarmEntry, n);
    errdefer gpa.free(out);
    const hot = try gpa.alloc(u32, n);
    defer gpa.free(hot);
    var h: usize = 0;
    for (0..L * E) |i| if (!skip[i / E] and cnt[i] > 0) {
        hot[h] = @intCast(i);
        h += 1;
    };
    const By = struct {
        fn hotter(c: []const f32, a: u32, b: u32) bool {
            return c[a] > c[b] or (c[a] == c[b] and a < b);
        }
    };
    std.mem.sort(u32, hot[0..h], cnt, By.hotter);
    for (hot[0..h], out[0..h]) |i, *o| o.* = .{ .li = @intCast(i / E), .e = @intCast(i % E) };
    var k = h;
    for (0..E) |e| for (0..L) |l| if (!skip[l] and !(cnt[l * E + e] > 0)) {
        out[k] = .{ .li = @intCast(l), .e = @intCast(e) };
        k += 1;
    };
    return out;
}

/// Set the fill up and hook it into the cache; uploads nothing. Any failure leaves the cache
/// cold rather than failing the start. A cache with no slots (adaptive) is armed too.
fn arm(x: *XCache, layers: []const ?bpx.Layer, heat: bool) ?*Warm {
    const budget = budgetNs();
    if (budget == 0 or (x.s.total() == 0 and !@import("xcache.zig").keep_empty)) return null;
    const gpa = x.gpa;
    const w = gpa.create(Warm) catch return null;
    w.* = .{ .x = x, .src = &.{}, .order = &.{}, .cur = &.{}, .gen = x.layout_gen, .budget_ns = budget, .heat = heat };
    if (!setup(w, layers)) {
        drop(w);
        return null;
    }
    x.warm_hook = .{ .ctx = w, .f = stepHook };
    x.warm_drop = cancel;
    active = w;
    return w;
}

fn setup(w: *Warm, layers: []const ?bpx.Layer) bool {
    const x = w.x;
    const gpa = x.gpa;
    w.src = gpa.alloc(?bpx.Layer, x.layers) catch return false;
    const skip = gpa.alloc(bool, x.layers) catch return false;
    defer gpa.free(skip);
    for (w.src, skip, 0..) |*s, *k, l| {
        s.* = if (l < layers.len) layers[l] else null;
        if (s.*) |bp| if (!bpx.cacheable(bp)) {
            s.* = null;
        };
        k.* = s.* == null;
    }
    w.order = warmOrder(gpa, x.s.cnt, skip) catch return false;
    w.cur = gpa.alloc(u32, x.layers) catch return false;
    return true;
}

/// Up to cap (expert not held, empty slot) pairs from `next` on into `took`, each marked busy
/// until its chunk lands or fails. After a resize it looks again from the start.
fn pick(w: *Warm, cap: usize) usize {
    const x = w.x;
    const E = x.experts;
    if (w.gen != x.layout_gen) {
        w.gen = x.layout_gen;
        w.next = 0;
    }
    for (w.cur, 0..) |*c, l| c.* = x.s.base[l];
    var m: usize = 0;
    while (m < cap and w.next < w.order.len) : (w.next += 1) {
        const en = w.order[w.next];
        const i = en.li * E + en.e;
        if (x.resident(en.li) or x.s.slot_of[i] != -1 or queued(x, i)) continue; // held, or a fill's
        const c = &w.cur[en.li];
        while (c.* < x.s.base[en.li + 1] and x.s.owner[c.*] != -1) c.* += 1;
        if (c.* == x.s.base[en.li + 1]) continue; // the layer is full
        x.s.owner[c.*] = busy;
        x.s.slot_of[i] = busy;
        w.took[m] = .{ .sl = c.*, .i = @intCast(i) };
        c.* += 1;
        m += 1;
    }
    return m;
}

/// A fill queued this token for expert i (lru2 leaves its slot_of at -1 until it lands).
fn queued(x: *const XCache, i: usize) bool {
    for (x.s.pending[0..x.s.n_pending]) |p| if (p.li * x.experts + p.e == i) return true;
    return false;
}

/// One chunk of at most max_bytes: picked, staged and uploaded slot by slot, synced, then
/// mapped. A failed upload or sync ends the fill with that chunk's slots left empty.
pub fn chunk(w: *Warm, max_bytes: usize) Got {
    const x = w.x;
    const now = nowNs();
    if (w.t0 == 0) {
        w.t0 = now;
        w.last = now;
    }
    w.spent += @min(now -| w.last, gap_ns);
    w.last = now;
    if (w.spent >= w.budget_ns) return end(w, .budget);
    if (x.s.total() == 0) return .wait; // no slots yet: an adaptive cache grows later
    if (w.buf.len == 0 and !staging(w)) return end(w, .memory);
    const E = x.experts;
    const m = pick(w, @min(w.took.len, @max(1, max_bytes / x.slot_bytes)));
    var ok = true;
    for (w.took[0..m], 0..) |t, k| {
        const b = w.buf[k * x.slot_bytes ..][0..x.slot_bytes];
        const bp = w.src[t.i / E].?;
        x.stage(&bp.gu[t.i % E], &bp.dn[t.i % E], b);
        if (test_fail_chunk) |f| if (f == w.chunks) {
            ok = false;
            break;
        };
        hal.Backend.upload(x.pool + x.phys[t.sl] * x.stride, b, x.gpu.stream) catch {
            ok = false;
            break;
        };
    }
    if (m > 0) hal.Backend.syncStream(x.gpu.stream) catch { // (and buf is free again)
        ok = false;
    };
    for (w.took[0..m]) |t| { // mapped only once VRAM holds them
        x.s.owner[t.sl] = if (ok) @intCast(t.i % E) else -1;
        x.s.slot_of[t.i] = if (ok) @intCast(t.sl) else -1;
    }
    if (!ok) return end(w, .failed);
    w.filled += m;
    w.chunks += 1;
    return if (w.next < w.order.len) .more else end(w, .done);
}

/// The staging buffer and picks: one idle chunk's worth (pinned if it can be).
fn staging(w: *Warm) bool {
    const x = w.x;
    const n = @max(1, @min(@max(idle_bytes, step_bytes) / x.slot_bytes, x.layers * x.experts));
    w.took = x.gpa.alloc(Warm.Took, n) catch return false;
    if (hal.Backend.allocHostRing(n * x.slot_bytes)) |r| {
        w.ring = r;
        w.buf = @as([*]u8, @ptrCast(r.host_ptr.?))[0 .. n * x.slot_bytes];
    } else |_| {
        w.buf = x.gpa.alloc(u8, n * x.slot_bytes) catch return false;
    }
    return true;
}

fn stepHook(ctx: *anyopaque) void {
    _ = chunk(@ptrCast(@alignCast(ctx)), step_bytes);
}

/// Serve's governor, each VRAM poll with no request running (its gate held): chunks for up
/// to idle_ms. False once the fill has ended (it stops asking).
pub fn idleTick() bool {
    const w = active orelse return false;
    const t0 = nowNs();
    while (chunk(w, idle_bytes) == .more) {
        if (nowNs() -| t0 >= idle_ms * std.time.ns_per_ms) break;
    }
    return active != null;
}

fn end(w: *Warm, why: Why) Got {
    const ms = @as(f64, @floatFromInt(nowNs() -| w.t0)) / 1e6;
    const src = if (w.heat) "from the last session's counts" else "spread across layers";
    const p = std.debug.print;
    switch (why) {
        .done => p("expert cache: {d} slots seeded ({s}) in {d:.0} ms\n", .{ w.filled, src, ms }),
        .budget => p("expert cache: {d} slots seeded ({s}) in {d:.0} ms, budget spent (ZINC_WARM_S); fills take the rest\n", .{ w.filled, src, ms }),
        .failed => p("expert cache: warm start stopped after {d} slots ({s}): a chunk failed to upload\n", .{ w.filled, src }),
        .memory => p("expert cache: warm start stopped after {d} slots ({s}): out of memory\n", .{ w.filled, src }),
    }
    drop(w);
    return .ended;
}

fn drop(w: *Warm) void {
    const x = w.x;
    const gpa = x.gpa;
    if (x.warm_hook) |h| if (h.ctx == @as(*anyopaque, w)) {
        x.warm_hook = null;
        x.warm_drop = null;
    };
    if (active == w) active = null;
    if (w.ring.host_ptr != null) hal.Backend.freeHostRing(&w.ring) else gpa.free(w.buf);
    gpa.free(w.took);
    gpa.free(w.cur);
    gpa.free(w.order);
    gpa.free(w.src);
    gpa.destroy(w);
}

/// The cache is going away (XCache.deinit, Dev.deinit): drop the fill, silently. Every chunk
/// synced before it returned, so nothing still reads the staging buffer.
pub fn cancel(x: *XCache) void {
    x.warm_drop = null;
    const h = x.warm_hook orelse return;
    drop(@ptrCast(@alignCast(h.ctx)));
}

test {
    _ = @import("xfreq_test.zig");
}

test "counts round-trip; another shape is refused" {
    const t = std.testing;
    var x: XCache = undefined;
    x.layers = 2;
    x.experts = 4;
    x.s = try @import("xslots.zig").Slots.init(t.allocator, 4, &.{ 1, 1 }, .{ .half = 1e9 });
    defer x.s.deinit(t.allocator);
    x.s.beginToken();
    for (0..3) |_| _ = x.s.lookup(1, 2);
    const b = try encode(t.allocator, &x);
    defer t.allocator.free(b);
    var got: [8]f32 = undefined;
    try t.expect(decode(b, &x, &got) and got[6] == 3 and got[0] == 0);
    x.experts = 8;
    try t.expect(!decode(b, &x, &got));
}

test "decode refuses a NaN, an inf and a -1, leaving out untouched; encode of a NaN writes 0" {
    const t = std.testing;
    var x: XCache = undefined;
    x.layers = 2;
    x.experts = 4;
    x.s = try @import("xslots.zig").Slots.init(t.allocator, 4, &.{ 1, 1 }, .{ .half = 1e9 });
    defer x.s.deinit(t.allocator);
    x.s.beginToken();
    for (0..3) |_| _ = x.s.lookup(1, 2);
    const b = try encode(t.allocator, &x);
    defer t.allocator.free(b);
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -1 }) |bad| {
        const bb = try t.allocator.dupe(u8, b);
        defer t.allocator.free(bb);
        std.mem.writeInt(u32, bb[8 + 4 * 6 ..][0..4], @bitCast(bad), .little);
        var got: [8]f32 = @splat(7);
        try t.expect(!decode(bb, &x, &got));
        try t.expectEqualSlices(f32, &.{ 7, 7, 7, 7, 7, 7, 7, 7 }, &got);
    }
    x.s.cnt[6] = std.math.nan(f32);
    x.s.at[6] = x.s.token;
    const nb = try encode(t.allocator, &x);
    defer t.allocator.free(nb);
    var got: [8]f32 = undefined;
    try t.expect(decode(nb, &x, &got) and got[6] == 0);
}

/// A cache's bookkeeping only (no GPU): `quota` slots a layer of `E` experts.
fn fakeCache(x: *XCache, E: usize, quota: []const usize) !void {
    x.* = undefined;
    x.gpa = std.testing.allocator;
    x.layers = quota.len;
    x.experts = E;
    x.res = &.{};
    x.layout_gen = 0;
    x.warm_hook = null;
    x.warm_drop = null;
    x.s = try @import("xslots.zig").Slots.init(x.gpa, E, quota, .{});
}

/// A fill over x by its counts (`skip`: layers not filled), its picks as big as `cap`.
fn fakeWarm(x: *XCache, skip: []const bool, cap: usize) !*Warm {
    const gpa = x.gpa;
    const w = try gpa.create(Warm);
    w.* = .{ .x = x, .src = &.{}, .order = &.{}, .cur = &.{}, .gen = x.layout_gen, .budget_ns = 1, .heat = false };
    w.order = try warmOrder(gpa, x.s.cnt, skip);
    w.cur = try gpa.alloc(u32, x.layers);
    w.took = try gpa.alloc(Warm.Took, cap);
    return w;
}

/// What the picks would land, in order (a layout that does not change); x as it was.
fn fitted(x: *XCache, skip: []const bool, out: []WarmEntry) !usize {
    const w = try fakeWarm(x, skip, out.len);
    defer drop(w);
    const m = pick(w, out.len);
    const E: u32 = @intCast(x.experts);
    for (w.took[0..m], out[0..m]) |t, *o| {
        o.* = .{ .li = t.i / E, .e = t.i % E };
        x.s.owner[t.sl] = -1;
        x.s.slot_of[t.i] = -1;
    }
    return m;
}

test "the tier is seeded with what VRAM holds or the warm start will put there, not again" {
    const t = std.testing;
    var x: XCache = undefined;
    try fakeCache(&x, 4, &.{ 1, 1 });
    defer x.s.deinit(t.allocator);
    var res = [_]hal.DevPtr{ 1, 0 }; // layer 0 resident
    x.res = &res;
    for (x.s.cnt, 0..) |*c, i| c.* = @floatFromInt(i + 1);
    x.s.slot_of[5] = 1; // layer 1, expert 1 has its slot
    x.s.owner[1] = 1;
    var got: [8]f32 = undefined;
    tierSeed(&x, &.{}, &got);
    try t.expectEqualSlices(f32, &.{ 0, 0, 0, 0, 5, 0, 7, 8 }, &got);
    // layer 1's slot is free again: the warm start's first layer-1 entry will take it
    x.s.slot_of[5] = -1;
    x.s.owner[1] = -1;
    const order = [_]WarmEntry{ .{ .li = 0, .e = 0 }, .{ .li = 1, .e = 3 }, .{ .li = 1, .e = 2 } };
    tierSeed(&x, &order, &got);
    try t.expectEqualSlices(f32, &.{ 0, 0, 0, 0, 5, 6, 7, 0 }, &got);
}

test "warm order with heat: hottest first across layers; ties keep file order" {
    const t = std.testing;
    var x: XCache = undefined;
    try fakeCache(&x, 4, &.{ 1, 1 }); // 2 layers x 4 experts, 1 slot a layer
    defer x.s.deinit(t.allocator);
    @memcpy(x.s.cnt, &[_]f32{ 1, 9, 3, 0, 5, 5, 8, 2 });
    const skip = [_]bool{ false, false };
    var got: [2]WarmEntry = undefined;
    try t.expectEqual(@as(usize, 2), try fitted(&x, &skip, &got));
    // layer 0's slot takes its hottest (9), layer 1's takes its hottest (8)
    try t.expect(got[0].li == 0 and got[0].e == 1 and got[1].li == 1 and got[1].e == 2);
    // a full tie fills in layer-then-expert order
    @memset(x.s.cnt, 7);
    try t.expectEqual(@as(usize, 2), try fitted(&x, &skip, &got));
    try t.expect(got[0].li == 0 and got[0].e == 0 and got[1].li == 1 and got[1].e == 0);
}

test "warm order without heat spreads across layers instead of whole layers in order" {
    const t = std.testing;
    var x: XCache = undefined;
    try fakeCache(&x, 4, &.{ 2, 2, 2 }); // no counts
    defer x.s.deinit(t.allocator);
    const skip = [_]bool{ false, false, false };
    var got: [6]WarmEntry = undefined;
    try t.expectEqual(@as(usize, 6), try fitted(&x, &skip, &got));
    // expert 0 of every layer first, then expert 1 of every layer
    const want = [_][2]u32{ .{ 0, 0 }, .{ 1, 0 }, .{ 2, 0 }, .{ 0, 1 }, .{ 1, 1 }, .{ 2, 1 } };
    for (want, got) |w, g| try t.expect(w[0] == g.li and w[1] == g.e);
}

test "warm order fills the whole budget: heat shortfall, a layer not filled skipped" {
    const t = std.testing;
    // layer 0 with 1 of 2 slots' worth of heat, layer 1 skipped (uncacheable), layer 2
    // with no heat: its slots still fill, from the spread pass
    var x: XCache = undefined;
    try fakeCache(&x, 2, &.{ 2, 2, 2 });
    defer x.s.deinit(t.allocator);
    @memcpy(x.s.cnt, &[_]f32{ 4, 0, 0, 9, 0, 0 });
    const skip = [_]bool{ false, true, false };
    var got: [6]WarmEntry = undefined;
    try t.expectEqual(@as(usize, 4), try fitted(&x, &skip, &got));
    try t.expect(got[0].li == 0 and got[0].e == 0); // the heated one first
    for (got[0..4]) |g| try t.expect(g.li != 1);
}

test "warm order fills a real-size budget (40 layers x 256 experts, 64 slots a layer)" {
    // the first version capped the scan at 64 layers / 128 slots and seeded nothing past it
    const t = std.testing;
    var x: XCache = undefined;
    const q: [40]usize = @splat(64);
    try fakeCache(&x, 256, &q);
    defer x.s.deinit(t.allocator);
    x.s.cnt[3] = 5; // one heated expert: it goes first
    const skip: [40]bool = @splat(false);
    const got = try t.allocator.alloc(WarmEntry, 40 * 64);
    defer t.allocator.free(got);
    try t.expectEqual(@as(usize, 40 * 64), try fitted(&x, &skip, got));
    try t.expect(got[0].li == 0 and got[0].e == 3);
}

test "warm picks across a resize: indices on the new layout, held experts and busy slots skipped" {
    const t = std.testing;
    const gpa = t.allocator;
    var x: XCache = undefined;
    try fakeCache(&x, 4, &.{ 3, 3 });
    defer x.s.deinit(gpa);
    const skip = [_]bool{ false, false };
    const w = try fakeWarm(&x, &skip, 2);
    defer drop(w);
    const Land = struct { // as chunk does after its sync
        fn all(ww: *Warm, m: usize) void {
            for (ww.took[0..m]) |p| {
                ww.x.s.owner[p.sl] = @intCast(p.i % 4);
                ww.x.s.slot_of[p.i] = @intCast(p.sl);
            }
        }
    };
    Land.all(w, pick(w, 2)); // (0,0), (1,0)
    // the controller shrinks the cache to 2 a layer
    const from = try x.s.resize(gpa, &.{ 2, 2 });
    gpa.free(from);
    x.layout_gen +%= 1; // setQuotas
    // a normal fill takes layer 1's second slot (expert 3) before the next chunk
    x.s.owner[3] = busy;
    x.s.slot_of[4 + 3] = busy;
    var n = pick(w, 2);
    try t.expectEqual(@as(usize, 1), n); // only layer 0's second slot is empty
    try t.expect(w.took[0].sl == 1 and w.took[0].i == 1); // (0,1): the next of layer 0
    Land.all(w, n);
    // it is dropped (a failed step), then the cache grows to 4 a layer: the new slots
    // fill, from the start of the order
    x.s.owner[3] = -1;
    x.s.slot_of[4 + 3] = -1;
    const from2 = try x.s.resize(gpa, &.{ 4, 4 });
    gpa.free(from2);
    x.layout_gen +%= 1;
    var seen: usize = 0;
    while (true) {
        n = pick(w, 2);
        if (n == 0) break;
        Land.all(w, n);
        seen += n;
    }
    try t.expectEqual(@as(usize, 5), seen); // 8 slots, 3 held
    // every slot and expert agree, inside its layer; nothing busy left
    for (0..2) |l| for (x.s.base[l]..x.s.base[l + 1]) |sl| {
        const o = x.s.owner[sl];
        try t.expect(o >= 0);
        try t.expectEqual(@as(i32, @intCast(sl)), x.s.slot_of[l * 4 + @as(usize, @intCast(o))]);
    };
}

test "warm picks skip an expert a fill has queued this token (lru2: its slot_of still -1)" {
    const t = std.testing;
    var x: XCache = undefined;
    try fakeCache(&x, 4, &.{2});
    defer x.s.deinit(t.allocator);
    x.s.pending[0] = .{ .li = 0, .e = 0, .slot = 0 }; // as lru2's take leaves it
    x.s.n_pending = 1;
    x.s.owner[0] = busy;
    const w = try fakeWarm(&x, &.{false}, 2);
    defer drop(w);
    try t.expectEqual(@as(usize, 1), pick(w, 2)); // (0,0) is the fill's; slot 0 busy
    try t.expect(w.took[0].sl == 1 and w.took[0].i == 1);
}

test "warm budget: default 20 s, ZINC_WARM_S parses, garbage keeps the default, <=0 means no fill" {
    const t = std.testing;
    try t.expectEqual(@as(u64, 20 * std.time.ns_per_s), budgetNsFrom(null));
    try t.expectEqual(@as(u64, 5 * std.time.ns_per_s), budgetNsFrom("5"));
    try t.expectEqual(@as(u64, std.time.ns_per_s / 2), budgetNsFrom("0.5"));
    try t.expectEqual(@as(u64, 20 * std.time.ns_per_s), budgetNsFrom("soon"));
    try t.expectEqual(@as(u64, 0), budgetNsFrom("0"));
    try t.expectEqual(@as(u64, 0), budgetNsFrom("-3"));
}

test "only the model's cache saves (an MTP head's would overwrite its counts); load arms nothing outside serve" {
    defer model_cache = null;
    var head: XCache = undefined;
    var x: XCache = undefined;
    head.uses = 10;
    x.uses = 10;
    x.quota = 0; // shrunk to no slots by an idle release: still the model's
    load(&x, &.{}); // (no variant: gen, kld and the benches start cold)
    try std.testing.expect(keeps(&x) and !keeps(&head));
    try std.testing.expect(active == null);
    x.uses = 0;
    try std.testing.expect(!keeps(&x));
}
