//! The experts tier where CPU and GPU share one memory (a Mac): the hot experts are not copied,
//! they are the pages of the model file that stay in memory. A copy would be memory macOS can only
//! swap; a clean file page it just drops. Every other expert's pages are given back soon after
//! their use, or reading them would push other programs into swap. Same addresses, same bytes, so
//! outputs do not change. ZINC_XTIER=paged: the same on Linux, for tests against its own tier.
const std = @import("std");
const filemap = @import("../../../hardware/filemap.zig");
const prefetch = @import("../prefetch.zig");
const pm = @import("../../../memory_planner/placement_mac.zig");
const hal = @import("../../../hardware/hal.zig");
const os = @import("../../../../operating_systems/os.zig");
const Tiers = @import("../small_ram/xtier.zig").Tiers;

pub const Paged = struct {
    /// Experts outside the tier whose pages may be in memory: 2 used since the hand passed, 1
    /// passed once, 0 none (a clock; written by the step threads and the driver).
    win: []std.atomic.Value(u8),
    unread: []std.atomic.Value(bool), // in the tier, and nothing has read it yet
    cold: std.atomic.Value(u64) = .init(0), // their bytes
    cap: u64 = pm.window,
    share: std.atomic.Value(u64), // the tier's budget as asked; `room` may allow less of it now
    hand: usize = 0, // the driver's
    /// What of `share` fits now (tests; null: all of it).
    room: ?*const fn (share: u64, window: u64) u64 = null,
    give: *const fn ([]const u8) void = filemap.giveBack,
    /// ZINC_XLOCK, to measure: the tier's pages are locked in memory, so macOS cannot take them.
    lock: bool = false,

    /// Make `t` (new, nothing in it yet) a tier of file pages.
    pub fn attach(t: *Tiers, gpa: std.mem.Allocator, share: u64) !void {
        const p = try gpa.create(Paged);
        errdefer gpa.destroy(p);
        const win = try gpa.alloc(std.atomic.Value(u8), t.hot.len);
        @memset(win, .init(0));
        errdefer gpa.free(win);
        const unread = try gpa.alloc(std.atomic.Value(bool), t.hot.len);
        @memset(unread, .init(false));
        p.* = .{ .win = win, .unread = unread, .share = .init(share) };
        if (windowAsked()) |n| p.cap = n;
        // whole ranges: a copy leaves the pages at their ends to the file, here they count too
        t.total = 0;
        const ne = t.layers[0].gu.len;
        for (t.expert_bytes, 0..) |*b, i| {
            var rs: [4][]const u8 = undefined;
            _ = prefetch.ranges(t.layers[i / ne], &.{@intCast(i % ne)}, &rs);
            b.* = 0;
            for (rs) |r| b.* += r.len;
            t.total += b.*;
        }
        t.paged = p;
    }

    pub fn destroy(p: *Paged, gpa: std.mem.Allocator) void {
        gpa.free(p.win);
        gpa.free(p.unread);
        gpa.destroy(p);
    }

    /// To measure: another size for the window, ZINC_DEV_WINDOW in MiB.
    fn windowAsked() ?u64 {
        const v = std.c.getenv("ZINC_DEV_WINDOW") orelse return null;
        const mib: u64 = @min(4096, std.fmt.parseInt(u64, std.mem.span(v), 10) catch return null);
        return mib << 20;
    }

    /// A larger window for rounds on the GPU (any thread): they use more experts that are not in the tier, and what
    /// the window has lost by the next use comes from the drive.
    pub fn widen(p: *Paged, to: u64) void {
        if (windowAsked() == null) @atomicStore(u64, &p.cap, @max(p.cap, to), .monotonic);
    }

    /// The tier's budget is `share` from here on; what of it fits now.
    pub fn ask(p: *Paged, share: u64) u64 {
        p.share.store(share, .release);
        return p.fits(share);
    }

    fn fits(p: *const Paged, share: u64) u64 {
        return if (p.room) |f| f(share, @atomicLoad(u64, &p.cap, .monotonic)) else share;
    }

    /// Expert i, not in the tier, is about to be read (the step threads). Whether its pages are
    /// probably not in memory: asking the kernel for pages that are costs as much as reading some.
    pub fn touch(p: *Paged, i: usize, bytes: u64) bool {
        if (p.win[i].swap(2, .monotonic) != 0) return false;
        _ = p.cold.fetchAdd(bytes, .monotonic);
        return true;
    }

    /// The same for one in the tier: true the first time after it came in without a use before it
    /// (last session's hot ones).
    pub fn first(p: *Paged, i: usize) bool {
        return p.unread[i].load(.monotonic) and p.unread[i].swap(false, .monotonic);
    }

    pub fn over(p: *const Paged) bool {
        return p.cold.load(.monotonic) > p.cap;
    }

    /// Expert i leaves the window (into the tier, or given back); false: it was not in it.
    fn leave(p: *Paged, i: usize, bytes: u64) bool {
        if (p.win[i].swap(0, .monotonic) == 0) return false;
        _ = p.cold.fetchSub(bytes, .monotonic);
        return true;
    }
};

fn giveExpert(t: *const Tiers, p: *const Paged, i: usize) void {
    const ne = t.layers[0].gu.len;
    var rs: [4][]const u8 = undefined;
    _ = prefetch.ranges(t.layers[i / ne], &.{@intCast(i % ne)}, &rs);
    if (p.lock) for (rs) |r| pin(r, false);
    for (rs) |r| p.give(r);
}

fn pinExpert(t: *const Tiers, i: usize) void {
    const ne = t.layers[0].gu.len;
    var rs: [4][]const u8 = undefined;
    _ = prefetch.ranges(t.layers[i / ne], &.{@intCast(i % ne)}, &rs);
    for (rs) |r| pin(r, true);
}

fn pin(r: []const u8, on: bool) void {
    if (comptime os.windows) return;
    const lo = std.mem.alignBackward(usize, @intFromPtr(r.ptr), std.heap.pageSize());
    const n = @intFromPtr(r.ptr) + r.len - lo;
    _ = if (on) mlock(@ptrFromInt(lo), n) else munlock(@ptrFromInt(lo), n);
}
extern "c" fn mlock(at: *const anyopaque, len: usize) c_int;
extern "c" fn munlock(at: *const anyopaque, len: usize) c_int;

/// Into the tier or out of it (Tiers.apply; t.mu held). In reads nothing: the pages are there from
/// the use that counted it, or come with the next one.
pub fn apply(t: *Tiers, p: *Paged, i: usize, hot: bool) bool {
    const n = t.expert_bytes[i];
    @atomicStore(bool, &t.hot[i], hot, .monotonic);
    if (hot) {
        p.unread[i].store(!p.leave(i, n), .monotonic);
        _ = t.resident.fetchAdd(n, .acq_rel);
        @atomicStore(u64, &t.moves, t.moves + 1, .monotonic);
        if (p.lock) pinExpert(t, i);
    } else {
        _ = t.resident.fetchSub(n, .acq_rel);
        giveExpert(t, p, i);
        @atomicStore(u64, &t.drops, t.drops + 1, .monotonic);
    }
    return true;
}

/// All or none (Tiers.whole; t.mu held).
pub fn whole(t: *Tiers, p: *Paged, hot: bool) void {
    for (t.hot, 0..) |*h, i| {
        @atomicStore(bool, h, hot, .monotonic);
        p.unread[i].store(!p.leave(i, t.expert_bytes[i]) and hot, .monotonic);
    }
    t.resident.store(if (hot) t.total else 0, .release);
    if (!hot) p.give(t.span);
    if (hot) @atomicStore(u64, &t.moves, t.moves + 1, .monotonic) else @atomicStore(u64, &t.drops, t.drops + 1, .monotonic);
}

/// Give the window's pages back, the longest unused first, until it holds at most `to` bytes.
pub fn sweep(t: *const Tiers, p: *Paged, to: u64) void {
    const n = p.win.len;
    var left = 2 * n; // two turns: the first may only take marks off
    while (left > 0 and p.cold.load(.monotonic) > to) : (left -= 1) {
        const i = p.hand;
        p.hand = (i + 1) % n;
        const v = p.win[i].load(.monotonic);
        if (v == 0) continue;
        if (@atomicLoad(bool, &t.hot[i], .monotonic)) { // a use that raced with its move into the tier
            _ = p.leave(i, t.expert_bytes[i]);
        } else if (v == 2) {
            _ = p.win[i].cmpxchgStrong(2, 1, .monotonic, .monotonic);
        } else {
            _ = p.leave(i, t.expert_bytes[i]);
            giveExpert(t, p, i); // (a use at this moment reads the file again)
        }
    }
}

/// The driver, every period and whenever the window is over its size: the budget follows what is
/// free, what is hot joins the tier, the rest of the window goes back.
pub fn tick(t: *Tiers, p: *Paged, period: bool) void {
    const share = p.share.load(.acquire);
    const now = p.fits(share);
    if (share > 0) t.budget.store(now, .release);
    // a full tier takes nobody in between periods: only the window needs its sweep
    if (period or t.resident.load(.acquire) + p.cap < now) t.rebalance(1 << 60); // (nothing is copied)
    if (p.over()) {
        const t0 = @import("../../../speculative_decoding/checking/round_log.zig").clock();
        sweep(t, p, p.cap / 4 * 3);
        @import("../../../speculative_decoding/checking/round_log.zig").event(.sweep, t0);
    }
}

/// Bytes of the file that the GPU has wired (xgpu.zig): macOS counts them neither as free nor as file pages.
pub var wired: std.atomic.Value(u64) = .init(0);
/// Of them the trunk's. (Counted or not by whether macOS happened to have it wired, the tier was 2 GB apart.)
pub var wired_trunk: std.atomic.Value(u64) = .init(0);

/// Bytes of another file whose pages should stay too (a drafting head's): the experts' share makes room.
pub var beside: std.atomic.Value(u64) = .init(0);

/// A large prompt piece's buffers while it is read (pf_piece.zig): off what is free, not off the share.
pub var scratch: std.atomic.Value(u64) = .init(0);

/// To measure (tests/speed/graphics_card/dev_climb_bench.zig): this many bytes for the experts while macOS says memory is fine. 0: off.
pub var lab_room: std.atomic.Value(u64) = .init(0);

/// pm.tierNow with this Mac's numbers.
pub fn macRoom(share: u64, window: u64) u64 {
    const more = beside.load(.monotonic);
    const m = os.macMem() orelse return share -| more;
    if (@import("xroom.zig").lab()) |l| return if (m.pressure >= 4) 0 else @max(l.tier(), share -| more);
    if (m.pressure == 1) {
        const v = lab_room.load(.monotonic);
        if (v > 0) return v;
    }
    return pm.tierNow(share -| more, m.avail +| wired.load(.monotonic), @import("../../../memory_planner/ram_budget.zig").mac_trunk + more + scratch.load(.monotonic), window, m.pressure);
}

test {
    _ = @import("xpaged_test.zig");
    _ = @import("../../../speculative_decoding/drafters/draft_host_test.zig");
    _ = @import("../../../speculative_decoding/checking/round_log.zig");
    _ = @import("../../../speculative_decoding/checking/host_depth.zig");
}
