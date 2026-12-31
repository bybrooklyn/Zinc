//! ZINC_POOL_PROF=1 on a Mac: how a written token's experts were found, and how much of what the plan
//! counts on is in memory now: the tier's pages, the window's and the trunk's. macOS may have dropped
//! any of them, and nothing else in Zinc would show it.
const std = @import("std");
const prefetch = @import("../prefetch.zig");
const filemap = @import("../../../hardware/filemap.zig");
const prof = @import("../../../hardware/cpu/pool_prof.zig");
const Mat = @import("../../../hardware/cpu/mat.zig").Mat;
const Model = @import("../../../models/qwen4/model.zig").Model;
const Tiers = @import("../small_ram/xtier.zig").Tiers;

/// The experts of written tokens: [in the tier, read just before, from the file].
pub var uses: [3]std.atomic.Value(u64) = @splat(.init(0));
var trunk: ?*const Model = null;

pub fn start(m: *const Model) void {
    trunk = m;
    lock(m);
}

pub fn count(hot: bool, first: bool) void {
    if (prof.on or @import("../../../speculative_decoding/checking/round_log.zig").wanted()) _ = uses[if (first) 2 else if (hot) 0 else 1].fetchAdd(1, .monotonic);
}

var faults_before: u64 = 0;

/// Page faults that had to wait for the drive: a helper came too late, or nobody asked (macOS counts
/// the n-gram table's and all others of the process too).
fn faults() u64 {
    if (comptime @import("builtin").os.tag == .windows) return 0;
    var ru: std.c.rusage = undefined;
    return if (std.c.getrusage(0, &ru) == 0) @intCast(ru.majflt) else 0;
}

const Pages = struct {
    in: usize = 0,
    all: usize = 0,
    fn add(p: *Pages, b: []const u8) void {
        if (b.len == 0) return;
        const pg = std.heap.pageSize();
        const lo = std.mem.alignBackward(usize, @intFromPtr(b.ptr), pg);
        p.all += (std.mem.alignForward(usize, @intFromPtr(b.ptr) + b.len, pg) - lo) / pg;
        p.in += filemap.inMemory(std.heap.page_allocator, b) orelse 0;
    }
    fn pct(p: Pages) usize {
        return if (p.all == 0) 0 else p.in * 100 / p.all;
    }
    fn mb(p: Pages) usize {
        return p.all * std.heap.pageSize() >> 20;
    }
};

/// f(ctx, bytes) for every matrix that each token goes through: all but the routed experts, the
/// embeddings and the n-gram table.
pub fn eachTrunk(m: *const Model, ctx: anytype, f: fn (@TypeOf(ctx), []const u8) void) void {
    const each = struct {
        fn in(c: @TypeOf(ctx), g: fn (@TypeOf(ctx), []const u8) void, x: anytype) void {
            switch (@typeInfo(@TypeOf(x))) {
                .optional => if (x) |v| in(c, g, v),
                .@"struct" => |s| if (@TypeOf(x) == Mat) g(c, x.data) else inline for (s.field_names) |n| in(c, g, @field(x, n)),
                else => {},
            }
        }
    }.in;
    f(ctx, m.lm_head.data);
    for (m.layers) |l| {
        inline for (.{ l.attn_hc, l.mlp_hc, l.gdn, l.attn, l.moe.router, l.moe.sh_gate, l.moe.sh_up, l.moe.sh_down }) |x| each(ctx, f, x);
    }
}

/// ZINC_TRUNK_LOCK=1, to measure: these pages may not leave memory at all.
pub fn lock(m: *const Model) void {
    const v = std.c.getenv("ZINC_TRUNK_LOCK") orelse return;
    if (v[0] == '0' or comptime @import("builtin").os.tag == .windows) return;
    var got: usize = 0;
    eachTrunk(m, &got, struct {
        fn f(n: *usize, b: []const u8) void {
            const pg = std.heap.pageSize();
            const lo = std.mem.alignBackward(usize, @intFromPtr(b.ptr), pg);
            if (b.len > 0 and mlock(@ptrFromInt(lo), @intFromPtr(b.ptr) + b.len - lo) == 0) n.* += b.len;
        }
    }.f);
    std.debug.print("trunk: {d} MB locked in memory\n", .{got >> 20});
}
extern "c" fn mlock(at: *const anyopaque, len: usize) c_int;

pub fn report(t: *const Tiers) void {
    if (!prof.on) return;
    const paged = t.paged orelse return;
    var u: [3]u64 = undefined;
    for (&uses, &u) |*c, *v| v.* = c.swap(0, .monotonic);
    const all: f64 = @floatFromInt(@max(1, u[0] + u[1] + u[2]));
    const pc = struct {
        fn f(n: u64, of: f64) f64 {
            return @as(f64, @floatFromInt(n)) * 100 / of;
        }
    }.f;
    var hot: Pages = .{};
    var win: Pages = .{};
    const ne = t.layers[0].gu.len;
    for (t.hot, 0..) |*h, i| {
        const in = @atomicLoad(bool, h, .monotonic);
        if (!in and paged.win[i].load(.monotonic) == 0) continue;
        var rs: [4][]const u8 = undefined;
        _ = prefetch.ranges(t.layers[i / ne], &.{@intCast(i % ne)}, &rs);
        for (rs) |r| (if (in) &hot else &win).add(r);
    }
    var tr: Pages = .{};
    if (trunk) |m| eachTrunk(m, &tr, Pages.add);
    const f = faults();
    const new = f -| faults_before;
    faults_before = f;
    std.debug.print("experts of written tokens: {d} uses, {d:.0}% in the tier, {d:.0}% read just before, {d:.0}% from the file; {d} MB read ahead since the start; {d} page faults waited for the drive since the last line like this\n" ++
        "in memory: {d}% of the tier's {d} MB (it may hold {d} of the {d} asked; {d} in, {d} out so far), {d}% of the window's {d} MB, {d}% of the trunk's {d} MB\n", .{
        u[0] + u[1] + u[2],                                    pc(u[0], all),                    pc(u[1], all), pc(u[2], all),
        if (t.ahead) |a| a.read.load(.monotonic) >> 20 else 0, new,                              hot.pct(),     hot.mb(),
        t.budget.load(.acquire) >> 20,                         paged.share.load(.acquire) >> 20, t.moves,       t.drops,
        win.pct(),                                             win.mb(),                         tr.pct(),      tr.mb(),
    });
}
