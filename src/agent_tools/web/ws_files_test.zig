//! The web chat's write_file and edit_file: what they write, and what they never touch.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const tool = @import("../tool.zig");
const files = @import("../files/files.zig");
const ws_files = @import("ws_files.zig");

const Box = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    store: files.Store = undefined,
    env: tool.Env = .{},
    reg: tool.Registry = .{ .gpa = testing.allocator },

    fn init(b: *Box) !void {
        b.arena = .init(testing.allocator);
        b.tmp = testing.tmpDir(.{});
        b.reg = .{ .gpa = testing.allocator };
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = buf[0..try b.tmp.dir.realPath(testing.io, &buf)];
        b.store = .{ .root = try b.arena.allocator().dupe(u8, root), .io = testing.io };
        b.env = .{ .io = testing.io, .store = &b.store };
        try ws_files.addAll(&b.reg);
    }
    fn deinit(b: *Box) void {
        b.reg.deinit();
        b.tmp.cleanup();
        b.arena.deinit();
    }
    fn call(b: *Box, name: []const u8, args: anytype) !tool.Result {
        const a = b.arena.allocator();
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, try std.json.Stringify.valueAlloc(a, args, .{}), .{});
        var c: tool.Ctx = .{ .arena = a, .env = &b.env, .conversation = "c1" };
        const t = b.reg.find(name).?;
        return t.call(t, &c, v.object);
    }
    fn work(b: *Box) !std.Io.Dir {
        return std.Io.Dir.cwd().openDir(testing.io, try b.store.workspace(b.arena.allocator(), "c1"), .{});
    }
    fn holds(b: *Box, rel: []const u8, want: []const u8) !void {
        try testing.expectEqualStrings(want, try b.store.readWorkspace(b.arena.allocator(), "c1", rel, 1 << 20));
    }
};

test "write_file and edit_file: the file, the figures, the diff, the download" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const w = try b.call("write_file", .{ .path = "src/main.rs", .content = "fn main() {\n    one();\n}\n" });
    try testing.expect(w.ok);
    try testing.expectEqualStrings("Created src/main.rs, 3 lines.", w.summary);
    try testing.expectEqual(@as(usize, 3), w.file.?.added);
    try testing.expectEqualStrings("/zinc/files/w/c1/src/main.rs", w.files[0].url);
    const e = try b.call("edit_file", .{ .path = "/work/src/main.rs", .old_string = "one();", .new_string = "two();" });
    try testing.expect(e.ok);
    try testing.expectEqual(@as(usize, 1), e.file.?.added);
    try testing.expectEqual(@as(usize, 1), e.file.?.removed);
    try testing.expect(std.mem.indexOf(u8, e.diff, "-    one();\n+    two();\n") != null);
    try b.holds("src/main.rs", "fn main() {\n    two();\n}\n");
    try testing.expect(!(try b.call("edit_file", .{ .path = "src/main.rs", .old_string = "nothing", .new_string = "x" })).ok);
    try testing.expect(!(try b.call("edit_file", .{ .path = "no.rs", .old_string = "a", .new_string = "b" })).ok);
}

test "write_file and edit_file never leave the workspace" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    for ([_][]const u8{ "../x", "a/../../x", "/etc/passwd", "~/x", "C:\\x", "", ".", "d/", "/work/../x", "\\x" }) |p| {
        try testing.expect(!(try b.call("write_file", .{ .path = p, .content = "x" })).ok);
    }
    if (builtin.os.tag != .linux) return;
    var w = try b.work();
    defer w.close(testing.io);
    try b.tmp.dir.writeFile(testing.io, .{ .sub_path = "secret", .data = "s\n" });
    try w.symLink(testing.io, "../../secret", "out", .{});
    try w.symLink(testing.io, "../..", "up", .{});
    try w.createDirPath(testing.io, "in");
    try w.symLink(testing.io, "in", "alias", .{}); // one that stays inside is not followed either
    for ([_][]const u8{ "out", "up/secret", "up/new", "alias/x" }) |p| {
        try testing.expect(!(try b.call("write_file", .{ .path = p, .content = "x" })).ok);
        try testing.expect(!(try b.call("edit_file", .{ .path = p, .old_string = "s", .new_string = "x" })).ok);
    }
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("s\n", try b.tmp.dir.readFile(testing.io, "secret", &buf));
    try testing.expectError(error.FileNotFound, b.tmp.dir.access(testing.io, "new", .{}));
    // a FIFO and a folder are no files
    try testing.expectEqual(@as(c_int, 0), mkfifoat(w.handle, "pipe", 0o644));
    for ([_][]const u8{ "pipe", "in" }) |p| try testing.expect(!(try b.call("write_file", .{ .path = p, .content = "x" })).ok);
}

extern "c" fn mkfifoat(dir: std.c.fd_t, path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "write_file: a file past the limit is refused" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const big = try b.arena.allocator().alloc(u8, ws_files.max_file + 1);
    @memset(big, 'x');
    try testing.expect(!(try b.call("write_file", .{ .path = "big", .content = big })).ok);
}
