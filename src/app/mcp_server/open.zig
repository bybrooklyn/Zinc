//! The folders the user opened to the network, one path a line: none until they say so.
const std = @import("std");
const private = @import("../../operating_systems/private.zig");
const Allocator = std.mem.Allocator;

pub fn list(a: Allocator, io: std.Io, file: []const u8) ![]const []const u8 {
    const s = std.Io.Dir.cwd().readFileAlloc(io, file, a, .limited(1 << 20)) catch |e| return if (e == error.FileNotFound) &.{} else e;
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, s, "\r\n");
    while (it.next()) |l| if (std.fs.path.isAbsolute(l)) try out.append(a, l);
    return out.items;
}

fn save(a: Allocator, io: std.Io, file: []const u8, l: []const []const u8) !void {
    if (std.fs.path.dirname(file)) |d| try private.dirPath(io, d);
    try private.replace(io, file, try std.mem.concat(a, u8, &.{ try std.mem.join(a, "\n", l), "\n" }));
}

/// `folder`: its real path.
pub fn add(a: Allocator, io: std.Io, file: []const u8, folder: []const u8) !void {
    const old = try list(a, io, file);
    for (old) |x| if (std.mem.eql(u8, x, folder)) return;
    try save(a, io, file, try std.mem.concat(a, []const u8, &.{ old, &.{folder} }));
}

/// False: it was not open.
pub fn remove(a: Allocator, io: std.Io, file: []const u8, folder: []const u8) !bool {
    var left: std.ArrayList([]const u8) = .empty;
    const old = try list(a, io, file);
    for (old) |x| if (!std.mem.eql(u8, x, folder)) try left.append(a, x);
    if (left.items.len == old.len) return false;
    try save(a, io, file, left.items);
    return true;
}

test "mcp server: folders are open to the network only once named" {
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const file = try std.fs.path.join(a, &.{ try t.dir.realPathFileAlloc(io, ".", a), "folders" });
    try std.testing.expectEqual(@as(usize, 0), (try list(a, io, file)).len);
    for ([_][]const u8{ "/p/a", "/p/b", "/p/a" }) |p| try add(a, io, file, p);
    try std.testing.expectEqual(@as(usize, 2), (try list(a, io, file)).len);
    try std.testing.expect(try remove(a, io, file, "/p/a") and !try remove(a, io, file, "/p/a"));
    try std.testing.expectEqualStrings("/p/b", (try list(a, io, file))[0]);
}
