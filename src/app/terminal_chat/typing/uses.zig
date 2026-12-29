//! How often the user ran each command, for the order of the menu (menu.zig): a number beside a
//! name in ~/.zinc/commands.json, and nothing else. It stays on this computer.
const std = @import("std");
const private = @import("../../../operating_systems/private.zig");
const Pen = @import("../../../operating_systems/pen.zig").Pen;
const Allocator = std.mem.Allocator;

pub const Uses = struct {
    ar: std.heap.ArenaAllocator,
    all: std.StringHashMapUnmanaged(u32) = .empty,
    path: []const u8 = "", // "": it is kept nowhere
    pen: ?*Pen = null, // it writes: nobody who types waits for the drive

    pub fn init(gpa: Allocator, io: std.Io, path: []const u8, pen: ?*Pen) Uses {
        var u: Uses = .{ .ar = .init(gpa), .pen = pen };
        const a = u.ar.allocator();
        u.path = a.dupe(u8, path) catch return u;
        u.all = read(a, io, path) catch .empty;
        return u;
    }

    pub fn deinit(u: *Uses) void {
        u.ar.deinit();
    }

    pub fn of(u: *const Uses, name: []const u8) u32 {
        return u.all.get(name) orelse 0;
    }

    /// `name` was run once more.
    pub fn add(u: *Uses, name: []const u8) void {
        const a = u.ar.allocator();
        const own = a.dupe(u8, name) catch return;
        const g = u.all.getOrPutValue(a, own, 0) catch return;
        g.value_ptr.* +|= 1;
        if (u.path.len > 0) if (u.pen) |p| p.give(more, u.path, name);
    }

    /// One more in the file, as it is by now: another chat may have counted, too.
    fn more(gpa: Allocator, io: std.Io, path: []const u8, name: []const u8) !void {
        var ar: std.heap.ArenaAllocator = .init(gpa);
        defer ar.deinit();
        const a = ar.allocator();
        var all = read(a, io, path) catch return; // (a count is no reason for a word to the user)
        const g = try all.getOrPutValue(a, name, 0);
        g.value_ptr.* +|= 1;
        var o: std.json.ObjectMap = .empty;
        var it = all.iterator();
        while (it.next()) |e| try o.put(a, e.key_ptr.*, .{ .integer = e.value_ptr.* });
        private.replace(io, path, try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = o }, .{ .whitespace = .indent_1 })) catch {};
    }

    fn read(a: Allocator, io: std.Io, path: []const u8) !std.StringHashMapUnmanaged(u32) {
        var all: std.StringHashMapUnmanaged(u32) = .empty;
        const s = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20)) catch |e| return if (e == error.FileNotFound) all else e;
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, s, .{}) catch return all;
        if (v == .object) for (v.object.keys(), v.object.values()) |k, n| if (n == .integer) try all.put(a, k, std.math.lossyCast(u32, n.integer));
        return all;
    }
};

test "uses: what was run is counted, also by two chats at once, and is there the next time" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(a);
    defer ar.deinit();
    const path = try std.fs.path.join(ar.allocator(), &.{ try t.dir.realPathFileAlloc(io, ".", ar.allocator()), "commands.json" });
    var pen: Pen = .{ .gpa = a, .io = io };
    var one: Uses = .init(a, io, path, &pen);
    defer one.deinit();
    var two: Uses = .init(a, io, path, &pen);
    defer two.deinit();
    for ([_][]const u8{ "/model", "/diff", "/model" }) |n| one.add(n);
    two.add("/model");
    try std.testing.expect(one.of("/model") == 2 and one.of("/undo") == 0);
    pen.end();
    var next: Uses = .init(a, io, path, null);
    defer next.deinit();
    try std.testing.expect(next.of("/model") == 3 and next.of("/diff") == 1);
    try t.dir.writeFile(io, .{ .sub_path = "commands.json", .data = "no json" });
    var bad: Uses = .init(a, io, path, null);
    defer bad.deinit();
    try std.testing.expectEqual(@as(u32, 0), bad.of("/model"));
}
