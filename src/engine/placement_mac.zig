//! What Zinc may take of a Mac's memory (docs/32). CPU and GPU share one pool and macOS swaps
//! other programs out before it refuses anyone, so the plan leaves `keep` to them whatever is
//! asked, and everything the model file holds stays a clean page of that file: macOS drops such
//! a page, it never swaps it. Only the shares in `dirty` can end up in swap.
const std = @import("std");
const placement = @import("placement.zig");
const rb = @import("ram_budget.zig");
const Sizes = placement.Sizes;
const GiB = 1 << 30;
const MiB = 1 << 20;

/// For macOS and the user's programs, at every size.
pub const keep: u64 = 5 * GiB;
/// Of what is free now, this much stays free: the experts' share gives way first.
pub const reserve: u64 = 3 * GiB / 2;
/// Experts read for one use and given back soon after (xpaged.zig). As large as this it catches what
/// comes again within a few words (recorded chats, 4 GiB in all: 37 for 46 reads a token at first).
pub const window: u64 = 1 * GiB;
const gpu_scratch: u64 = 256 * MiB;
/// ram_budget's shares on a Mac: the trunk and the runtime (stacks, tokenizer, prompt buffers).
pub const params: rb.Params = .{ .fixed = rb.mac_fixed };

pub const Mac = struct {
    ram: u64, // hw.memsize
    working_set: u64, // MTLDevice.recommendedMaxWorkingSetSize (0: no Metal)
};

/// The most Zinc takes of `total` bytes; a wish (--ram N) above it is lowered to it.
pub fn limit(total: u64, wish: ?u64) u64 {
    return @min(wish orelse std.math.maxInt(u64), total -| keep);
}

pub const Start = union(enum) {
    ok: u64, // the budget
    small: struct { total: u64, need: u64 }, // no closed program would help
    busy: struct { free: u64, need: u64 }, // other programs hold the memory now
};

/// Whether a model may start: `free` is what macOS can hand out without swapping.
pub fn start(total: u64, free: u64, wish: ?u64) Start {
    const n = limit(total, wish);
    const need = rb.minimum(placement.qwen4, params);
    if (total -| keep < need) return .{ .small = .{ .total = total, .need = need } };
    if (free < need + reserve) return .{ .busy = .{ .free = free, .need = need + reserve } };
    return .{ .ok = n }; // (a wish below the minimum: ram_budget refuses it with its own words)
}

/// The experts' share right now. `free` counts the pages of the model file that are in memory
/// (macOS can take them), so what the trunk needs and the reserve come off it. Half of it under
/// the kernel's memory warning (level 2), none at its critical level (4).
pub fn tierNow(share: u64, free: u64, trunk: u64, pressure: c_int) u64 {
    const b = @min(share, free -| trunk -| reserve -| window / 2); // (its other half is in the reserve)
    return switch (pressure) {
        2 => b / 2,
        4 => 0,
        else => b,
    };
}

/// tierNow for memory of our own: `held` of it is not in `free`. A chunk goes only when more than one
/// is missing, or it would come and go with every page another program takes.
pub fn ownNow(share: u64, held: u64, chunk: u64, free: u64, trunk: u64, pressure: c_int) u64 {
    const b = tierNow(share, free +| held, trunk, pressure);
    return if (pressure < 2 and b < held and held - b < chunk) held else b;
}

pub const Plan = struct {
    keep: u64,
    trunk: u64, // pages of the file
    runtime: u64,
    b: rb.Budget,
    fits: bool, // the budget holds the smallest runnable shares
    working_set: u64,

    /// Pages of the model file: dropped under pressure, never swapped.
    pub fn clean(p: Plan) u64 {
        return p.trunk + p.b.experts;
    }
    /// What macOS could only swap.
    pub fn dirty(p: Plan) u64 {
        return p.runtime + p.b.ple + p.b.kv + p.b.sessions;
    }
    /// What the GPU wires while it works, without experts: the trunk's buffers, the K/V, scratch.
    pub fn wired(p: Plan) u64 {
        return p.trunk + p.b.kv + gpu_scratch;
    }
    /// Bytes of experts the GPU may read where the file is mapped. Metal wires the whole of a buffer it
    /// reads from, so a layer there is all in memory, its cold experts too, and macOS cannot take it
    /// back: only where the plan holds every expert anyway. Below that they run on the CPU.
    pub fn gpuExperts(p: Plan) u64 {
        return if (p.b.experts < p.b.experts_file) 0 else @min(p.b.experts_file, p.working_set -| p.wired());
    }
};

pub fn plan(z: Sizes, m: Mac, ctx: usize, wish: ?u64) Plan {
    const n = limit(m.ram, wish);
    const least = rb.minimum(z, params);
    const b = rb.split(z, @max(n, least), ctx, params) catch unreachable; // (at least the minimum)
    return .{ .keep = keep, .trunk = rb.mac_trunk, .runtime = params.fixed - rb.mac_trunk, .b = b, .fits = n >= least, .working_set = m.working_set };
}

fn gib(b: u64) f64 {
    return @as(f64, @floatFromInt(b)) / GiB;
}

/// `zn plan` on a Mac.
pub fn format(p: Plan, m: Mac, out: *std.Io.Writer) !void {
    if (!p.fits) return refuse(.{ .small = .{ .total = m.ram, .need = p.b.total } }, "", out);
    try out.print("zn: plan for a Mac with {d:.0} GB: Zinc takes at most {d:.1}, macOS and your programs keep {d:.1}\n", .{ gib(m.ram), gib(p.b.total), gib(m.ram - p.b.total) });
    try out.print("  from the model file, dropped when memory is short (never swapped): {d:.1} GB\n", .{gib(p.clean())});
    try out.print("    trunk {d:.2}, experts {d:.2} of {d:.2} ({d} of 256 a layer; the rest is read from the SSD when needed)\n", .{ gib(p.trunk), gib(p.b.experts), gib(p.b.experts_file), p.b.hot_per_layer });
    try out.print("  Zinc's own: {d:.1} GB\n", .{gib(p.dirty())});
    try out.print("    this chat {d:.2}, other chats {d:.2}, n-gram rows {d:.2}, the program {d:.2}\n", .{ gib(p.b.kv), gib(p.b.sessions), gib(p.b.ple), gib(p.runtime) });
    if (m.working_set > 0) try out.print("  the GPU (off, experimental) would hold {d:.1} GB of it, Metal allows {d:.1}\n", .{ gib(p.wired() + p.gpuExperts()), gib(m.working_set) });
}

/// One plain sentence on why the model does not start. `big`: the largest programs, or "".
pub fn refuse(s: Start, big: []const u8, out: *std.Io.Writer) !void {
    switch (s) {
        .ok => {},
        .small => |x| try out.print("zn: Qwen4 does not fit on this Mac: it has {d:.0} GB of memory, the model needs {d:.1} and macOS and your programs keep {d:.0}. Zinc works here with a provider's model: zinc, then /providers\n", .{ gib(x.total), gib(x.need), gib(keep) }),
        .busy => |x| try out.print("zn: not started, so that your Mac does not have to swap: {d:.1} GB of memory is free and Qwen4 needs {d:.1}. Close some programs and try again{s}{s}{s}\n", .{ gib(x.free), gib(x.need), if (big.len > 0) " (the biggest: " else "", big, if (big.len > 0) ")" else "" }),
    }
}

const t = std.testing;

test "8, 16, 24 and 48 GB: macOS and the programs keep 5 GB, and what is asked above that is lowered" {
    for ([_]u64{ 16, 24, 48 }) |g| {
        const p = plan(placement.qwen4, .{ .ram = g * GiB, .working_set = 0 }, 1 << 20, null);
        try t.expect(p.fits);
        try t.expect(p.clean() + p.dirty() <= g * GiB - keep);
        try t.expectEqual(g * GiB - keep, limit(g * GiB, null));
        try t.expectEqual(g * GiB - keep, limit(g * GiB, (g - 1) * GiB));
        try t.expectEqual(@as(u64, 6 * GiB), limit(g * GiB, 6 * GiB)); // a smaller wish holds
        try t.expectEqual(Start{ .ok = g * GiB - keep }, start(g * GiB, (g - 5) * GiB, null));
    }
    try t.expect(start(8 * GiB, 8 * GiB, null) == .small);
    try t.expect(start(8 * GiB, 8 * GiB, 8 * GiB) == .small);
    try t.expect(!plan(placement.qwen4, .{ .ram = 8 * GiB, .working_set = 0 }, 1 << 20, null).fits);
}

test "16 GB: half of the experts stay, and little of it could be swapped" {
    const p = plan(placement.qwen4, .{ .ram = 16 * GiB, .working_set = 0 }, 1 << 20, null);
    try t.expectApproxEqAbs(@as(f64, 6.42), gib(p.b.experts), 0.02);
    try t.expect(p.b.hot_per_layer >= 120 and p.b.hot_per_layer < 130);
    try t.expect(p.dirty() < 9 * GiB / 4 and p.clean() > 8 * GiB);
    try t.expect(p.wired() < 4 * GiB); // under any Metal working set of 16 GB
    // 24 GB and up: all of them
    for ([_]u64{ 24, 48 }) |g| try t.expectEqual(placement.qwen4.experts_file, plan(placement.qwen4, .{ .ram = g * GiB, .working_set = 0 }, 1 << 20, null).b.experts);
}

test "experts read where the file is mapped: none on a 16 GB Mac, all on a 48 GB one, what Metal allows between" {
    const at = struct {
        fn f(ram: u64, ws: u64) u64 {
            return plan(placement.qwen4, .{ .ram = ram * GiB, .working_set = ws * GiB }, 1 << 20, null).gpuExperts();
        }
    }.f;
    try t.expectEqual(@as(u64, 0), at(16, 12));
    try t.expectEqual(@as(u64, 0), at(48, 0)); // no Metal
    try t.expect(at(24, 16) > 12 * GiB and at(24, 16) < placement.qwen4.experts_file);
    try t.expectEqual(placement.qwen4.experts_file, at(48, 36));
}

test "a Mac whose memory others hold: no start, in one plain sentence" {
    try t.expect(start(16 * GiB, 9 * GiB, null) == .ok);
    const s = start(16 * GiB, 4 * GiB, null);
    try t.expect(s == .busy);
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try refuse(s, "Firefox 3.1 GB", &w);
    try t.expectEqualStrings("zn: not started, so that your Mac does not have to swap: 4.0 GB of memory is free and Qwen4 needs 5.4. Close some programs and try again (the biggest: Firefox 3.1 GB)\n", w.buffered());
    w = .fixed(&buf);
    try refuse(start(8 * GiB, 6 * GiB, null), "", &w);
    try t.expectEqualStrings("zn: Qwen4 does not fit on this Mac: it has 8 GB of memory, the model needs 3.9 and macOS and your programs keep 5. Zinc works here with a provider's model: zinc, then /providers\n", w.buffered());
}

test "slots of our own count as free for themselves, and do not come and go over a little" {
    const trunk = rb.mac_trunk;
    const share = 6 * GiB;
    const chunk = GiB / 4;
    const at = 8 * GiB - trunk - reserve - window / 2;
    try t.expectEqual(at, ownNow(share, 0, chunk, 8 * GiB, trunk, 1));
    try t.expectEqual(at, ownNow(share, 3 * GiB, chunk, 5 * GiB, trunk, 1)); // taken: the same
    try t.expectEqual(@as(u64, 3 * GiB), ownNow(share, 3 * GiB, chunk, 8 * GiB - 3 * GiB - (at - 3 * GiB) - chunk / 2, trunk, 1));
    try t.expect(ownNow(share, 3 * GiB, chunk, 4 * GiB, trunk, 1) < 3 * GiB - chunk);
    try t.expectEqual(@as(u64, 0), ownNow(share, 3 * GiB, chunk, 5 * GiB, trunk, 4));
}

test "the experts' share follows what other programs leave" {
    const trunk = rb.mac_trunk;
    const share = plan(placement.qwen4, .{ .ram = 16 * GiB, .working_set = 0 }, 1 << 20, null).b.experts;
    try t.expectEqual(share, tierNow(share, 12 * GiB, trunk, 1));
    const some = tierNow(share, 8 * GiB, trunk, 1);
    try t.expect(some > 3 * GiB and some < share); // others took 4 GB more: the tier gives them up
    try t.expectEqual(8 * GiB - trunk - reserve - window / 2, some);
    try t.expectEqual(some / 2, tierNow(share, 8 * GiB, trunk, 2));
    try t.expectEqual(@as(u64, 0), tierNow(share, 8 * GiB, trunk, 4));
    try t.expectEqual(@as(u64, 0), tierNow(share, 2 * GiB, trunk, 1)); // no underflow
    try t.expectEqual(share, tierNow(share, 40 * GiB, trunk, 0)); // a level that could not be read
}

test "zn plan on a Mac: the shares, or why not" {
    var buf: [1500]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const m: Mac = .{ .ram = 16 * GiB, .working_set = 118 * GiB / 10 };
    try format(plan(placement.qwen4, m, 1 << 20, null), m, &w);
    try t.expect(std.mem.indexOf(u8, w.buffered(), "a Mac with 16 GB: Zinc takes at most 11.0, macOS and your programs keep 5.0\n") != null);
    try t.expect(std.mem.indexOf(u8, w.buffered(), "experts 6.4") != null);
    w = .fixed(&buf);
    const s: Mac = .{ .ram = 8 * GiB, .working_set = 0 };
    try format(plan(placement.qwen4, s, 1 << 20, null), s, &w);
    try t.expect(std.mem.startsWith(u8, w.buffered(), "zn: Qwen4 does not fit on this Mac: it has 8 GB"));
}
