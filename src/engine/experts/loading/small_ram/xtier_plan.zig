//! How much of the experts stays in RAM when all of it does not fit (placement.zig), and
//! `zn plan`'s table for 16/24/32 GB machines.
const std = @import("std");
const placement = @import("../../../memory_planner/placement.zig");
const rb = @import("../../../memory_planner/ram_budget.zig");

const GiB = 1 << 30;
const MiB = 1 << 20;
/// Kept free beside a partial copy: the governor ladder's target (engine/memory_planner/ladder.zig), or it
/// would sit at tight/critical and shrink the caches forever.
pub const margin: u64 = placement.ram_margin;
/// Room left for the PLE row cache and its hot rows.
pub const ple_room: u64 = 512 * MiB;
/// Below this a partial copy is not worth the moves.
pub const min_tier: u64 = 512 * MiB;
/// Bytes of the hottest experts to keep in `free` bytes of RAM beside one conversation.
pub fn tierBytes(file: u64, free: u64, one_conv: u64) u64 {
    const room = free -| margin -| one_conv -| ple_room;
    const b = @min(room, file);
    return if (b < min_tier) 0 else b;
}

fn pct(part: u64, whole: u64) f64 {
    return 100 * @as(f64, @floatFromInt(part)) / @as(f64, @floatFromInt(@max(whole, 1)));
}

/// (no speed: it hangs on the disk, the card and the chat, and modelled figures were far off
/// both ways, docs/42)
pub fn formatTier(tier: u64, file: u64, out: *std.Io.Writer) !void {
    try out.print(" ({d:.0}% hottest resident {d:.2} GiB, the rest from the SSD)", .{ pct(tier, file), @as(f64, @floatFromInt(tier)) / GiB });
}

/// The experts' share of a machine with `total` bytes of RAM, ~3 GiB of it taken by the OS and
/// desktop: under auto_lite_ram what the automatic budget gives them (trunk on the GPU or not).
pub fn inRam(total: u64, gpu: bool) u64 {
    const z = placement.qwen4;
    if (rb.autoLite(total)) |n| return if (rb.split(z, n, placement.working, .{ .trunk_on_gpu = gpu })) |b| b.experts else |_| 0;
    const p = placement.plan(z, null, total -| 3 * GiB, .{});
    return if (p.experts_ram) z.experts_file else p.experts_tier;
}

/// Machines by total RAM; `vram`: what the card's cache holds beside it (`zn plan`'s plan).
pub fn table(vram: u64, gpu: bool, out: *std.Io.Writer) !void {
    const z = placement.qwen4.experts_file;
    try out.writeAll("where the experts go on a machine with this card and\n");
    for ([_]u64{ 16, 24, 32 }) |total| {
        const ram = inRam(total * GiB, gpu);
        try out.print("  {d} GB of RAM: ", .{total});
        if (ram >= z) {
            try out.print("all {d:.2} GiB in RAM\n", .{@as(f64, @floatFromInt(z)) / GiB});
        } else if (ram > 0) {
            // (up to: what the card holds may sit in RAM too, until the tier lets it go)
            try out.print("the busiest {d:.0}% in RAM ({d:.2} GiB), up to {d:.0}% more on the card, the rest read from the SSD\n", .{ pct(ram, z), @as(f64, @floatFromInt(ram)) / GiB, pct(@min(vram, z - ram), z) });
        } else try out.writeAll("read from the file as needed (page cache only)\n");
    }
}

test "tier margin is at least the governor ladder's target" {
    try std.testing.expect(margin >= @import("../../../memory_planner/ladder.zig").Config.target_default);
    try std.testing.expectEqual(@as(u64, 0), tierBytes(GiB, margin, 0));
}

test "tiers: 16 GB keeps part, 24 and 32 GB all" {
    const t = std.testing;
    const z = placement.qwen4.experts_file;
    const p16 = placement.plan(placement.qwen4, null, 13 * GiB, .{});
    try t.expect(!p16.experts_ram and p16.experts_tier > 4 * GiB and p16.experts_tier < z);
    try t.expect(placement.plan(placement.qwen4, null, 29 * GiB, .{}).experts_ram);
    try t.expectEqual(@as(u64, 0), tierBytes(z, 3 * GiB, 1 * GiB));
    if (@import("builtin").os.tag.isDarwin()) return; // one pool there: placement_mac.zig
    // the budget such a machine gets by itself, not the plan without one
    try t.expectEqual((try rb.split(placement.qwen4, rb.autoLite(16 * GiB).?, placement.working, .{ .trunk_on_gpu = true })).experts, inRam(16 * GiB, true));
    try t.expectEqual(inRam(16 * GiB, false), inRam(16 * GiB, true)); // the rings and runtime take the trunk's room
    try t.expectEqual(z, inRam(24 * GiB, true));
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try table(2 * GiB, true, &w);
    try t.expect(std.mem.indexOf(u8, w.buffered(), "16 GB of RAM: the busiest 61% in RAM (7.88 GiB), up to 15% more on the card, the rest read from the SSD\n") != null);
    try t.expect(std.mem.indexOf(u8, w.buffered(), "32 GB of RAM: all 12.97 GiB in RAM\n") != null);
}
