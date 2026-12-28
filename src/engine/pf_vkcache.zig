//! Vulkan's expert cache is one fixed buffer: it cannot give VRAM back for a prompt (CUDA
//! unmaps slabs), and a plan that counts on it sizes chunks against memory that is not there.
//! Then a chunk's buffers push attention's K/V off the card, and the CPU attends (measured: 23
//! to 29 s a 4,096-token piece against 0.3 to 0.5 s).
//! ZINC_VK_PF_PLAN=1: the plan counts that buffer as taken, so it picks the largest chunk with
//! everything on the card.
//! ZINC_VK_PF_LEND=1: that, and lends the buffer's front to the streamer (ring
//! and work buffers, xpf.lent). Slots there answer held() with nothing meanwhile and are filled
//! again, same experts and counts, before the prefill returns. Off: not tried on a card.
const std = @import("std");
const libc = @import("../sys/pc.zig").c;
const hal = @import("../gpu/hal.zig");
const Model = @import("model.zig").Model;
const Dev = @import("devstep.zig").Dev;
const XCache = @import("xcache.zig").XCache;
const ttft = @import("ttft.zig");

/// Tests: force the switches.
pub var override: ?bool = null;
pub var plan_override: ?bool = null;
/// Prefills that borrowed the cache, and slots filled again (tests).
pub var lends: usize = 0;
pub var refilled: usize = 0;

pub fn on() bool {
    return override orelse set("ZINC_VK_PF_LEND");
}

fn set(name: [*:0]const u8) bool {
    return if (libc.getenv(name)) |v| !std.mem.eql(u8, std.mem.span(v), "0") else false;
}

/// Whether a prefill's plan leaves the fixed cache buffer out of the free VRAM (either switch).
pub fn honest(d: *const Dev) bool {
    if (!hal.vulkan() or hal.metal or !(plan_override orelse set("ZINC_VK_PF_PLAN") or on())) return false;
    return !@import("xadapt.zig").shrink_fixed and if (d.xc) |x| x.region.fixed else false;
}

/// The cache whose front a prefill may borrow. Not with ZINC_VK_SHRINK: it makes the buffer anew.
pub fn cache(d: *const Dev) ?*XCache {
    if (!hal.vulkan() or hal.metal or !on() or @import("xadapt.zig").shrink_fixed) return null;
    const x = d.xc orelse return null;
    if (!x.region.fixed or x.two != null or x.region.bytes() == 0 or x.s.n_pending != 0) return null;
    return x;
}

/// Lend the first `want` bytes (whole slots) as xpf.lent takes them; null: nothing lent.
pub fn take(x: *XCache, want: usize) !?struct { dev: hal.DevPtr, bytes: usize } {
    const stride = x.poolStride();
    const n = @min(x.region.bytes() / stride, std.math.divCeil(usize, want, stride) catch unreachable);
    if (n == 0) return null;
    try x.finishFills(); // (none lands in a slot once it is lent)
    try x.gpu.segEnd();
    if (x.fstream != null) try hal.Backend.syncStream(x.fstream);
    try hal.Backend.syncStream(x.gpu.stream);
    x.away = n * stride;
    lends += 1;
    return .{ .dev = x.pool, .bytes = x.away };
}

/// The lent slots filled again. The borrower's streams are synced (XPf.release). A slot that
/// cannot be filled is emptied: nothing reads what the ring left there.
pub fn give(x: *XCache, m: *const Model) void {
    if (x.away == 0) return;
    const t0 = ttft.now();
    const stride = x.poolStride();
    var n: usize = 0;
    for (0..x.s.total()) |sl| {
        if (x.slotAddr(sl) - x.pool >= x.away or x.s.owner[sl] < 0) continue;
        const e: usize = @intCast(x.s.owner[sl]);
        const li = for (0..x.layers) |l| {
            if (sl >= x.s.base[l] and sl < x.s.base[l + 1]) break l;
        } else continue;
        x.fillSlot(li, e, sl, m.layers[li].moe.bp.?) catch {
            x.s.evict(sl);
            continue;
        };
        n += 1;
    }
    if (ttft.on()) std.debug.print("prefill: expert cache back, {d} slots of {d} MB filled again in {d} ms\n", .{ n, (n * stride) >> 20, (ttft.now() - t0) / 1_000_000 });
    refilled += n;
    x.away = 0;
}
