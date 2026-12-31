//! A graphics chip that uses the PC's own RAM (a Radeon 780M, 890M, 8060S; through Vulkan). What it
//! takes is gone for everyone, so its memory and the RAM are one budget here, not two: experts the
//! GPU holds have no copy in RAM, and what it calls free is never more than the RAM has free.
//! (A Mac's way is placement_mac.zig.)
const std = @import("std");
const hal = @import("../hardware/hal.zig");
const vk = @import("../hardware/vulkan/vk_facts.zig");
const placement = @import("placement.zig");
const Plan = placement.Plan;
const Sizes = placement.Sizes;
const Want = placement.Want;
const MiB: u64 = 1 << 20;
const GiB: u64 = 1 << 30;

/// RAM that stays free whatever the GPU asks for while it runs (a plan leaves more: placement.ram_margin).
const reserve: u64 = 3 * GiB / 2;

pub const Chip = struct {
    /// Memory the GPU has beside the RAM the system counts: what the BIOS keeps for it.
    carved: u64,
};

/// The chip this run uses; null: none, or a card with memory of its own.
pub var chip: ?Chip = null;

/// Before the experts are attached: whether the GPU zn will take (`ordinal`; -1: its own pick) shares
/// the RAM. Opens no device.
pub fn look(on: bool, ordinal: c_int) void {
    chip = null;
    hal.ram_left = null;
    if (hal.metal or !on or hal.Backend.deviceCount() <= 0 or !hal.vulkan()) return;
    const f = vk.of(hal.vulkanOrdinal(ordinal) orelse return) orelse return;
    if (!f.sharesRam()) return;
    chip = .{ .carved = carvedOut(&f) };
    hal.ram_left = left;
}

/// The BIOS's share for the chip. On Windows it is the heaps of its own (windowsCarve); on Linux those
/// are made up of the RAM too (Mesa shows two thirds of all it may use), and the kernel's file tells.
fn carvedOut(f: *const vk.Facts) u64 {
    const os = @import("builtin").os.tag;
    if (os == .windows) return windowsCarve(f, @import("../../operating_systems/windows/win_mem.zig").hidden());
    if (os != .linux) return 0;
    const io = std.Io.Threaded.global_single_threaded.io();
    var dir = std.Io.Dir.cwd().openDir(io, "/sys/class/drm", .{ .iterate = true }) catch return 0;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (!std.mem.startsWith(u8, e.name, "card") or std.mem.indexOfScalar(u8, e.name, '-') != null) continue;
        if (number(io, dir, e.name, "device", 16) != f.device) continue;
        return number(io, dir, e.name, "mem_info_vram_total", 10) orelse 0;
    }
    return 0;
}

/// The chip's own heaps, but no more than the RAM Windows does not see: a driver that called
/// shared RAM its own would have it counted twice, as the chip's and as the system's.
fn windowsCarve(f: *const vk.Facts, hidden: ?u64) u64 {
    var n: u64 = 0;
    for (0..f.n_heaps) |i| if (f.local[i] != 0) {
        n += f.size[i];
    };
    return @min(n, hidden orelse n);
}

fn number(io: std.Io, dir: std.Io.Dir, card: []const u8, name: []const u8, base: u8) ?u64 {
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    var b: [64]u8 = undefined;
    const s = std.mem.trim(u8, dir.readFile(io, std.fmt.bufPrint(&pb, "{s}/device/{s}", .{ card, name }) catch return null, &b) catch return null, " \n");
    return std.fmt.parseInt(u64, if (base == 16 and std.mem.startsWith(u8, s, "0x")) s[2..] else s, base) catch null;
}

/// hal.ram_left: what the GPU may still take, whatever its heaps say. `used`: what this process holds there.
fn left(used: u64) u64 {
    const c = chip orelse return std.math.maxInt(u64);
    const avail = @import("../kv_cache/kv_room.zig").procAvail() orelse return std.math.maxInt(u64);
    return freeOf(c.carved, used, avail);
}

fn freeOf(carved: u64, used: u64, avail: u64) u64 {
    return (carved -| used) + (avail -| reserve);
}

/// The plan for a chip whose driver has `gpu_free` for it, with `ram` available to programs.
pub fn plan(z: Sizes, c: Chip, gpu_free: u64, ram: u64, w: Want) Plan {
    // the system's margin and one conversation stay in RAM first
    const talk = @min(w.ctx, placement.working) * z.conv_tok + z.conv_fixed;
    const gpu = @min(gpu_free, c.carved + (ram -| placement.ram_margin -| talk));
    var o = w;
    if (o.experts_ram == null) o.experts_ram = false; // (read from the file into the GPU's buffers; no third place)
    var p = placement.plan(z, gpu, null, o);
    const takes = p.trunk_bytes + placement.headroom + p.attn_bytes + p.gather_bytes + p.mtp_bytes + p.dflash_bytes + p.xres_bytes + p.xcache_mb * MiB;
    p = placement.plan(z, gpu, ram -| (takes -| c.carved), o);
    // while it runs the cache does not grow into RAM that only happens to be free now
    if (p.xcache_max == null) p.xcache_max = p.xres_bytes + p.xcache_mb * MiB;
    return p;
}

const q = placement.qwen4;

/// Experts the chip holds.
fn onGpu(p: Plan) usize {
    return p.xres_layers * q.experts + p.xcache_total;
}

/// The share of the experts (percent) a PC with `total` GB of RAM holds on such a chip: about 3 GiB
/// taken by the system, half of the RAM open to the GPU (Linux's default), or all of it.
fn share(total: u64, all: bool) usize {
    const ram = total * GiB -| 3 * GiB;
    const p = plan(q, .{ .carved = GiB / 2 }, if (all) total * GiB else total * GiB / 2, ram, .{});
    return if (p.trunk_fits) onGpu(p) * 100 / (q.layers * q.experts) else 0;
}

/// zn plan: PCs by their RAM, as xtier_plan.table for a card with memory of its own.
pub fn table(out: *std.Io.Writer) !void {
    try out.writeAll("how many of the experts such a chip holds, where it may use half of the RAM (Linux's default) or more, on a PC with\n");
    for ([_]u64{ 16, 24, 32, 64 }) |n| {
        const half = share(n, false);
        const all = share(n, true);
        try out.print("  {d} GB of RAM: {d}%", .{ n, half });
        if (all > half) try out.print(", with more of the RAM open to it {d}%", .{all});
        try out.writeAll(if (half < 100 and all < 100) "; the rest is read from the file\n" else "\n");
    }
}

const t = std.testing;

test "a chip with room for the whole model holds every expert, and nothing of it twice" {
    const w: Want = .{ .ctx = 1 << 20, .sessions = 3 };
    // 128 GB, half of it open to the GPU (62 + 0.5 GiB), 110 free
    for ([_][3]u64{ .{ 62 * GiB, 110 * GiB, GiB / 2 }, .{ 106 * GiB, 28 * GiB, 96 * GiB }, .{ 20 * GiB, 26 * GiB, GiB / 2 } }) |x| {
        const p = plan(q, .{ .carved = x[2] }, x[0], x[1], w);
        try t.expectEqual(q.layers, p.xres_layers);
        try t.expect(p.trunk_fits and !p.experts_ram and p.xcache_mb == 0 and p.experts_tier == 0);
        const gpu = p.trunk_bytes + placement.headroom + p.attn_bytes + p.xres_bytes;
        // GPU, chats and the system's margin fit into what there is
        try t.expect(gpu + p.session_bytes + p.ple_bytes + placement.ram_margin <= x[1] + x[2]);
    }
}

test "as two budgets the same PC would promise its RAM twice" {
    // 32 GB with a 780M: 15.6 GiB open to the GPU, 24 free
    const w: Want = .{ .ctx = 1 << 20, .sessions = 3 };
    const two = placement.plan(q, 156 * GiB / 10, 24 * GiB, w);
    const twice = two.trunk_bytes + two.attn_bytes + two.xres_bytes + two.xcache_mb * MiB + two.experts_bytes;
    try t.expect(two.experts_ram and twice > 27 * GiB);
    const p = plan(q, .{ .carved = GiB / 2 }, 156 * GiB / 10, 24 * GiB, w);
    try t.expect(!p.experts_ram);
    try t.expect(onGpu(p) > q.layers * q.experts * 9 / 10); // nearly all of them
    const takes = p.trunk_bytes + placement.headroom + p.attn_bytes + p.xres_bytes + p.xcache_mb * MiB + p.session_bytes;
    try t.expect(takes + placement.ram_margin <= 24 * GiB + GiB / 2);
}

test "a PC short of RAM: the chip takes less than its driver offers" {
    const w: Want = .{ .ctx = 32768, .sessions = 1 };
    const p = plan(q, .{ .carved = GiB / 2 }, 156 * GiB / 10, 10 * GiB, w);
    try t.expect(p.trunk_fits);
    const takes = p.trunk_bytes + placement.headroom + p.attn_bytes + p.xres_bytes + p.xcache_mb * MiB;
    try t.expect(takes <= 7 * GiB and onGpu(p) < q.layers * q.experts / 2);
    // and it stays there while it runs
    try t.expectEqual(p.xres_bytes + p.xcache_mb * MiB, p.xcache_max.?);
    // 4 GiB free: no room for the trunk on the chip either
    try t.expect(!plan(q, .{ .carved = GiB / 2 }, 156 * GiB / 10, 4 * GiB, w).trunk_fits);
}

test "what the chip may still take: the BIOS's part first, then what the RAM has free, less a reserve" {
    try t.expectEqual(GiB / 2 + 8 * GiB - reserve, freeOf(GiB / 2, 0, 8 * GiB));
    try t.expectEqual(8 * GiB - reserve, freeOf(GiB / 2, 3 * GiB, 8 * GiB)); // (what it took is not in `avail` any more)
    try t.expectEqual(@as(u64, 0), freeOf(0, 3 * GiB, GiB)); // programs took the rest: nothing, no wrap
    try t.expectEqual(90 * GiB, freeOf(96 * GiB, 6 * GiB, GiB));
}

test "Windows: the chip's own memory is what the BIOS took, never RAM the system counts too" {
    // 128 GB with 96 set aside: the driver's local heaps are exactly that
    try t.expectEqual(96 * GiB, windowsCarve(&vk.seen.strix96(), 96 * GiB + GiB / 8));
    // a made-up 32 GB PC whose driver calls half the RAM local beside the BIOS's 512 MB
    var f = vk.seen.strix96();
    f.size = @splat(0);
    f.size[0], f.size[2] = .{ 16 * GiB, GiB / 2 };
    try t.expectEqual(GiB, windowsCarve(&f, GiB)); // (512 MB and what the hardware holds back)
    try t.expectEqual(16 * GiB + GiB / 2, windowsCarve(&f, null)); // not known: as the driver says
    // so such a chip is not promised the same RAM twice
    const w: Want = .{ .ctx = 32768, .sessions = 1 };
    const p = plan(q, .{ .carved = windowsCarve(&f, GiB) }, 16 * GiB + GiB / 2, 20 * GiB, w);
    const takes = p.trunk_bytes + placement.headroom + p.attn_bytes + p.xres_bytes + p.xcache_mb * MiB;
    try t.expect(takes + placement.ram_margin <= 20 * GiB + GiB);
}

test "zn plan's table: more RAM never holds less, 64 GB holds all" {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try table(&w);
    var last: usize = 0;
    for ([_]u64{ 16, 24, 32, 64, 128 }) |n| {
        try t.expect(share(n, false) >= last and share(n, true) >= share(n, false));
        last = share(n, false);
    }
    try t.expect(share(64, false) == 100 and share(32, false) < 100);
    try t.expect(std.mem.indexOf(u8, w.buffered(), "64 GB of RAM: 100%\n") != null);
}

test "what is asked for by name still holds" {
    const w: Want = .{ .ctx = 32768, .experts_ram = true, .xcache_max = 2 * GiB };
    const p = plan(q, .{ .carved = 0 }, 60 * GiB, 100 * GiB, w);
    try t.expect(p.experts_ram and p.xcache_max.? == 2 * GiB and p.xres_bytes + p.xcache_mb * MiB <= 2 * GiB);
}

test "made-up driver: a chip is found before a card is opened, and its free memory follows the RAM's" {
    if (hal.metal or @import("builtin").os.tag != .linux) return error.SkipZigTest;
    if (@import("../../tests/testkit.zig").gpuAllowed()) return error.SkipZigTest;
    const V = @import("../hardware/vulkan/vulkan.zig").Backend;
    _ = hal.Backend.deviceCount(); // (the first call chooses the backend: before this test sets it)
    const was = .{ hal.api, hal.prefer };
    defer hal.api, hal.prefer = was;
    defer V.fake(null, .none, 0);
    defer look(false, -1);
    hal.api = .vulkan;
    V.fake(&.{ vk.seen.r610m(), vk.seen.rx6950() }, .none, 0);
    look(true, -1);
    try t.expect(chip == null); // the card is taken
    look(true, 1);
    try t.expect(chip != null and hal.ram_left != null);
    look(false, 1);
    try t.expect(chip == null and hal.ram_left == null);
}
