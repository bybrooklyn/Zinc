//! NVIDIA's driver compiles our kernels when it first sees them, about half a minute, and keeps the result.
//! `zn setup` and `zn pull` let it do that in a process of its own while the model is downloaded, so the
//! first start does not wait for it. Where that fails, nothing is said: the first start does it, as ever.
const std = @import("std");
const hal = @import("../../engine/hardware/hal.zig");
const config = @import("../../config.zig");
const users = @import("../commands/server/vram_users.zig");
const gpu = @import("../../engine/hardware/gpu.zig");
const mix = @import("../../engine/hardware/nvidia/gpu_mix.zig");

pub const verb = "__card-ready";
/// Another program with this much of the card's memory is at work there: leave it alone.
const busy_mib = 1024;
/// A driver that hangs would keep the child, and its lock, for ever.
const longest_s = 600;
const wait_s = 60;
const lock_name = "card-ready.lock";

/// Begins it and does not wait. (A cache that is warm already costs the child a tenth of a second.)
pub fn start(io: std.Io, a: std.mem.Allocator) void {
    if (hal.metal or @import("builtin").is_test or !hal.jitKept()) return;
    var env = environ(a) catch return;
    defer env.deinit();
    var eb: [std.fs.max_path_bytes]u8 = undefined;
    const exe = @import("../../operating_systems/os.zig").selfExe(&eb) orelse return;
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
    const c = @import("../../operating_systems/child.zig");
    var m = try c.environ(a);
    _ = m.swapRemove(c.key);
    return m;
}

/// The child: opens the card zn would take and loads all modules once.
pub fn child(gpa: std.mem.Allocator, io: std.Io) u8 {
    (std.Thread.spawn(.{}, giveUp, .{io}) catch return 0).detach();
    _ = @import("../../engine/hardware/cpu/prio.zig").set(.background); // (the driver's threads get it from this one)
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const held = alone(io, arena.allocator(), config.homeDir()) orelse return 0;
    defer held.close(io);
    if (busy(users.topUsers(io, arena.allocator(), 1))) return 0;
    if (!hal.Backend.init(hal.auto_ordinal)) return 0;
    if (hal.vulkan() or hal.hip) return 0;
    if (hal.Backend.memInfo()) |m| if (m.free < busy_mib << 20) return 0; // (Windows does not say who has it)
    const g = gpu.Gpu.init(gpa, hal.auto_ordinal) catch return 0;
    defer g.deinit();
    _ = mix.func(g, "k_xm_mv") catch {};
    _ = mix.prompt(g) catch {};
    return 0;
}

/// For a start while the child is still at it: waits for it rather than compile the same a second time.
/// Not for ever: the child is idle work, and on a busy machine it may hardly get on.
pub fn wait(io: std.Io, a: std.mem.Allocator) void {
    if (hal.metal or @import("builtin").is_test or !atWork(io, a, config.homeDir())) return;
    @import("../../engine/memory_planner/loading.zig").kernels.store(true, .release);
    std.debug.print(hal.jit_msg, .{});
    for (0..wait_s * 10) |_| {
        std.Io.sleep(io, .fromMilliseconds(100), .awake) catch return;
        if (!atWork(io, a, config.homeDir())) return;
    }
}

/// Whether a child has the lock now. (The system lets go of it however the child ends.)
fn atWork(io: std.Io, a: std.mem.Allocator, home: []const u8) bool {
    const at = std.fs.path.join(a, &.{ home, config.dataDirName(io, home), lock_name }) catch return false;
    defer a.free(at);
    const f = std.Io.Dir.cwd().openFile(io, at, .{ .lock = .shared, .lock_nonblocking = true }) catch |e| return e == error.WouldBlock;
    f.close(io);
    return false;
}

fn giveUp(io: std.Io) void {
    std.Io.sleep(io, .fromSeconds(longest_s), .awake) catch return;
    std.c._exit(0);
}

/// One at a time: `zn setup` starts `zn pull`, and there may be two of either. Null: another one is at it,
/// or there is no home to write to, where the driver could not keep its work either.
fn alone(io: std.Io, a: std.mem.Allocator, home: []const u8) ?std.Io.File {
    var d = std.Io.Dir.cwd().openDir(io, home, .{}) catch return null;
    defer d.close(io);
    const data = config.dataDirName(io, home);
    d.createDirPath(io, data) catch return null;
    const at = std.fs.path.join(a, &.{ data, lock_name }) catch return null;
    defer a.free(at);
    return d.createFile(io, at, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true }) catch null;
}

fn busy(top: []const users.User) bool {
    return top.len > 0 and top[0].mib >= busy_mib;
}

test "card ready: the child outlives a download that ends at once" {
    var m = try environ(std.testing.allocator);
    defer m.deinit();
    try std.testing.expect(m.get("PATH") != null and m.get(@import("../../operating_systems/child.zig").key) == null);
}

test "card ready: a card at work is left alone, a desktop's share is not work" {
    try std.testing.expect(!busy(&.{}));
    try std.testing.expect(!busy(&.{.{ .pid = 1, .mib = 600, .name = "" }}));
    try std.testing.expect(busy(&.{.{ .pid = 1, .mib = 5000, .name = "" }}));
}

test "card ready: one at a time, and not without a home" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const home = try t.dir.realPathFileAlloc(io, ".", a);
    defer a.free(home);
    try std.testing.expect(!atWork(io, a, home));
    const one = alone(io, a, home) orelse return error.TestUnexpectedResult;
    try std.testing.expect(alone(io, a, home) == null);
    try std.testing.expect(atWork(io, a, home));
    one.close(io);
    try std.testing.expect(!atWork(io, a, home));
    (alone(io, a, home) orelse return error.TestUnexpectedResult).close(io);
    const none = try std.fs.path.join(a, &.{ home, "none" });
    defer a.free(none);
    try std.testing.expect(alone(io, a, none) == null and !atWork(io, a, none));
    try std.testing.expectError(error.FileNotFound, t.dir.access(io, "none", .{}));
}
