//! NVIDIA's driver compiles our kernels when it first sees them, about half a minute, and keeps the result.
//! `zn setup` and `zn pull` let it do that in a process of its own while the model is downloaded, so the
//! first start does not wait for it. Where that fails, nothing is said: the first start does it, as ever.
const std = @import("std");
const hal = @import("../gpu/hal.zig");
const pc = @import("../sys/pc.zig");
const users = @import("vram_users.zig");
const gpu = @import("../engine/gpu.zig");
const mix = @import("../engine/gpu_mix.zig");

pub const verb = "__card-ready";
/// Set for what `zn setup` starts (its `zn pull`), so the work is not begun twice.
const begun = "ZINC_CARD_READY";
/// Another program with this much of the card's memory is at work there: leave it alone.
const busy_mib = 1024;

/// Begins it and does not wait. (A cache that is warm already costs the child a tenth of a second.)
pub fn start(io: std.Io, a: std.mem.Allocator) void {
    if (hal.metal or @import("builtin").is_test or pc.c.getenv(begun) != null or !hal.jitKept()) return;
    _ = pc.setenv(begun, "1", 1);
    var env = environ(a) catch return;
    defer env.deinit();
    var eb: [std.fs.max_path_bytes]u8 = undefined;
    const exe = @import("../sys/os.zig").selfExe(&eb) orelse return;
    _ = std.process.spawn(io, .{
        .argv = &.{ exe, verb },
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return;
}

/// Without the mark that ends a child with its parent: a download with nothing left to fetch is over long before.
fn environ(a: std.mem.Allocator) !std.process.Environ.Map {
    const c = @import("../sys/child.zig");
    var m = try c.environ(a);
    _ = m.swapRemove(c.key);
    return m;
}

/// The child: opens the card zn would take and loads all modules once.
pub fn child(gpa: std.mem.Allocator, io: std.Io) u8 {
    _ = @import("../gov/prio.zig").set(.background); // (the driver's threads get it from this one)
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    if (busy(users.topUsers(io, arena.allocator(), 1))) return 0;
    if (!hal.Backend.init(hal.auto_ordinal)) return 0;
    if (hal.vulkan() or hal.hip) return 0;
    const g = gpu.Gpu.init(gpa, hal.auto_ordinal) catch return 0;
    defer g.deinit();
    _ = mix.func(g, "k_xm_mv") catch {};
    _ = mix.prompt(g) catch {};
    return 0;
}

fn busy(top: []const users.User) bool {
    return top.len > 0 and top[0].mib >= busy_mib;
}

test "card ready: the child outlives a download that ends at once" {
    var m = try environ(std.testing.allocator);
    defer m.deinit();
    try std.testing.expect(m.get("PATH") != null and m.get(@import("../sys/child.zig").key) == null);
}

test "card ready: a card at work is left alone, a desktop's share is not work" {
    try std.testing.expect(!busy(&.{}));
    try std.testing.expect(!busy(&.{.{ .pid = 1, .mib = 600, .name = "" }}));
    try std.testing.expect(busy(&.{.{ .pid = 1, .mib = 5000, .name = "" }}));
}
