//! macOS's memory figures, on a Mac only (mac_mem.c): sane, and moved by a file's pages as the plan
//! counts on (engine/memory_planner/placement_mac.zig).
const std = @import("std");
const t = std.testing;
const os = @import("../os.zig");
const vmem = @import("../vmem.zig");

test "macOS memory: what is free is less than there is; a file read in stays free, and is no memory of ours" {
    if (!os.darwin) return error.SkipZigTest;
    const m = os.macMem() orelse return error.NoFigures;
    try t.expect(m.total >= 8 << 30 and m.avail > 0 and m.avail < m.total);
    try t.expect(m.pressure == 1 or m.pressure == 2 or m.pressure == 4);
    const size = 256 << 20;
    const pg = std.heap.pageSize();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [160]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&pb, ".zig-cache/tmp/{s}/big", .{tmp.sub_path}, 0);
    const fd = std.c.open(path, .{ .ACCMODE = .RDWR, .CREAT = true }, @as(std.c.mode_t, 0o600));
    try t.expect(fd >= 0);
    defer _ = std.c.close(fd);
    const chunk = try t.allocator.alloc(u8, 1 << 20);
    defer t.allocator.free(chunk);
    @memset(chunk, 5);
    for (0..size >> 20) |_| try t.expectEqual(@as(isize, 1 << 20), std.c.write(fd, chunk.ptr, chunk.len));
    _ = std.c.fsync(fd);
    const clean0 = os.macClean();
    const map = try vmem.mmap(null, size, .{ .READ = true }, .{ .TYPE = vmem.file_map }, fd, 0);
    defer vmem.munmap(map);
    var sum: usize = 0;
    var i: usize = 0;
    while (i < size) : (i += pg) sum += @as(*const volatile u8, &map[i]).*;
    try t.expectEqual(5 * (size / pg), sum);
    try t.expect(os.macClean() >= clean0 + size / 4 * 3); // file pages, not our own memory
    // (other programs move this figure too: a quarter of a GB of slack)
    try t.expect((os.macMem() orelse return error.NoFigures).avail + size >= m.avail);
}
