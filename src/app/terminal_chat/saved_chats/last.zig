//! The conversation each folder had last, for `zn chat -c`: ~/.zinc/last.json, {"/path": "c1…"},
//! the newest at the end.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Pen = @import("../../../operating_systems/pen.zig").Pen;
const win = @import("builtin").os.tag == .windows;
const max = 500; // folders

fn load(a: Allocator, io: std.Io, file: []const u8) Allocator.Error!Value {
    const none: Value = .{ .object = .empty };
    const s = std.Io.Dir.cwd().readFileAlloc(io, file, a, .limited(1 << 20)) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else none;
    const v = std.json.parseFromSliceLeaky(Value, a, s, .{}) catch return none;
    return if (v == .object) v else none;
}

pub fn of(a: Allocator, io: std.Io, file: []const u8, folder: []const u8) !?[]const u8 {
    const v = (try load(a, io, file)).object.get(folder) orelse return null;
    return if (v == .string) v.string else null;
}

/// The folders by the conversation they had last, for chats that do not say theirs themselves
/// (from before 24 December 2026).
pub const Folders = struct {
    all: Value,

    pub fn read(a: Allocator, io: std.Io, file: []const u8) !Folders {
        return .{ .all = try load(a, io, file) };
    }

    pub fn of(f: *const Folders, id: []const u8) []const u8 {
        for (f.all.object.keys(), f.all.object.values()) |k, v| if (v == .string and std.mem.eql(u8, v.string, id)) return k;
        return "";
    }
};

/// `note`, by the thread that writes (operating_systems/pen.zig).
pub fn keep(a: Allocator, io: std.Io, pen: ?*Pen, file: []const u8, folder: []const u8, id: []const u8) !void {
    const p = pen orelse return note(a, io, file, folder, id);
    p.give(noted, file, try std.mem.concat(a, u8, &.{ id, "\n", folder }));
}

fn noted(gpa: Allocator, io: std.Io, file: []const u8, s: []const u8) !void {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const at = std.mem.indexOfScalar(u8, s, '\n').?;
    note(ar.allocator(), io, file, s[at + 1 ..], s[0..at]) catch {};
}

pub fn note(a: Allocator, io: std.Io, file: []const u8, folder: []const u8, id: []const u8) !void {
    var all = try load(a, io, file);
    _ = all.object.orderedRemove(folder);
    while (all.object.count() >= max) all.object.orderedRemoveAt(0);
    try all.object.put(a, folder, .{ .string = id });
    const tmp = try std.fmt.allocPrint(a, "{s}.{d}", .{ file, std.Io.Clock.real.now(io).nanoseconds });
    {
        const f = try std.Io.Dir.cwd().createFile(io, tmp, .{ .exclusive = true, .permissions = if (win) .default_file else .fromMode(0o600) });
        defer f.close(io);
        errdefer std.Io.Dir.cwd().deleteFile(io, tmp) catch {};
        try f.writeStreamingAll(io, try std.json.Stringify.valueAlloc(a, all, .{}));
    }
    try std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), file, io);
}

test "last: a folder's newest conversation, and no more folders than fit" {
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const file = try std.fs.path.join(a, &.{ try t.dir.realPathFileAlloc(io, ".", a), "last.json" });
    try std.testing.expect(try of(a, io, file, "/p") == null);
    try note(a, io, file, "/p", "c1");
    try note(a, io, file, "/q", "c2");
    try note(a, io, file, "/p", "c3");
    try std.testing.expectEqualStrings("c3", (try of(a, io, file, "/p")).?);
    try std.testing.expectEqualStrings("c2", (try of(a, io, file, "/q")).?);
    try std.testing.expect(try of(a, io, file, "/") == null);
}
