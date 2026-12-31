//! A chat on Windows as somebody lives it there: paths as people and models write them, the home
//! folder, PowerShell. (The rest of the chat is tested by the same files on every system.)
const std = @import("std");
const win = @import("builtin").os.tag == .windows;
const Rig = @import("coding/coder_test.zig").Rig;
const Project = @import("../../agent_tools/files/project.zig").Project;
const near = @import("permissions/near.zig");
const testing = std.testing;
const io = testing.io;

const Quiet = struct {
    fn text(_: *anyopaque, _: []const u8) !void {}
    fn never(_: *anyopaque) bool {
        return false;
    }
};

test "windows: read_file opens the project's files and ordinary ones elsewhere, no login and no way round" {
    if (!win) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{});
    defer g.deinit();
    const a = g.ar.allocator();
    const top = try a.dupe(u8, g.k.project.root);
    for ([_][]const u8{ "h/p/src", "h/other", "h/.config", "h/AppData/Roaming/x", "tmp" }) |d| try g.tmp.dir.createDirPath(io, d);
    for ([_][]const u8{ "h/other/a b.txt", "h/.config/x", "h/other/.env", "h/AppData/Roaming/x/y", "tmp/log", "h/p/src/in" }) |f| try g.tmp.dir.writeFile(io, .{ .sub_path = f, .data = "text\n" });
    g.k.project.free();
    g.k.project = try Project.onHeap(testing.allocator, io, try std.fs.path.join(a, &.{ top, "h\\p" }));
    g.k.home = try std.fs.path.join(a, &.{ top, "h" });
    g.k.tmp = try std.fs.path.join(a, &.{ top, "tmp" });
    const slash = try std.mem.replaceOwned(u8, a, top, "\\", "/");
    var x: u8 = 0;
    for ([_]struct { []const u8, bool, bool }{ // the path, whether it opens, whether it is the user's outside the project
        .{ "src\\in", true, false },                                                  .{ "src/in", true, false },
        .{ "..\\other\\a b.txt", true, true },                                        .{ "~/other/a b.txt", true, true },
        .{ "~\\other\\a b.txt", true, true },                                         .{ "$env:TEMP\\log", true, false },
        .{ "/tmp/log", true, false },                                                 .{ try std.mem.concat(a, u8, &.{ slash, "/h/p/src/in" }), true, false },
        .{ try std.mem.concat(a, u8, &.{ top, "\\h\\other\\a b.txt" }), true, true }, .{ "~\\.config\\x", false, false },
        .{ "..\\other\\.env", false, false },                                         .{ "~/AppData/Roaming/x/y", false, false },
        .{ "..\\other\\a b.txt::$DATA", false, false },                               .{ "src\\in::$DATA", false, false },
        .{ "\\\\box\\share\\x", false, false },                                       .{ "\\\\?\\C:\\x", false, false },
        .{ "NUL", false, false },                                                     .{ "~", false, false },
    }) |t| {
        g.k.private = false;
        const args = try std.json.Stringify.valueAlloc(a, .{ .path = t[0] }, .{});
        const r = try g.k.call(a, .{ .id = "1", .name = "read_file", .args = args }, .{ .ctx = &x, .thinking = Quiet.text, .text = Quiet.text, .stop = Quiet.never });
        errdefer std.debug.print("{s}: {s}\n", .{ t[0], r.text });
        try testing.expectEqual(t[1], std.mem.indexOf(u8, r.text, "text\n") != null);
        if (t[1]) try testing.expectEqual(t[2], g.k.private);
    }
}

test "windows: where a chat stands" {
    if (!win) return error.SkipZigTest;
    var t = testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const u8{ "h/one/.git", "h/two/.git", "h/two/src" }) |d| try t.dir.createDirPath(io, d);
    const h = try t.dir.realPathFileAlloc(io, "h", a);
    const home = try near.look(a, io, h, h);
    try testing.expect(home.ground and home.below.len == 2);
    try testing.expectEqualStrings("your home folder", home.what);
    const two = try std.fs.path.join(a, &.{ h, "two" });
    try testing.expect(!(try near.look(a, io, two, h)).ground);
    try testing.expectEqualStrings(two, (try near.projectOf(a, io, try std.fs.path.join(a, &.{ two, "src" }), h, h)).?);
    try testing.expectEqualStrings("a folder of the system", (try near.look(a, io, "C:\\windows\\system32", h)).what);
    try testing.expect((try near.look(a, io, "C:\\", h)).ground);
}

test "windows: a command that only reads runs at once, and the others say why they ask" {
    if (!win) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{});
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.mode = .auto;
    var x: u8 = 0;
    for ([_]struct { []const u8, bool, ?[]const u8 }{
        .{ "git status", false, null },                               .{ "git status", true, "asks before each command" },
        .{ "Get-Content src\\a.c | sls x", false, null },             .{ "npm test", false, "asks before each command" },
        .{ "Remove-Item -Recurse build", false, "It deletes files" }, .{ "reg add HKCU\\X", true, "how this computer is set up" },
    }) |t| {
        const q = try g.k.weigh(a, t[0], t[1], t[0], .{ .ctx = &x, .thinking = Quiet.text, .text = Quiet.text, .stop = Quiet.never }, null);
        errdefer std.debug.print("{s}\n", .{t[0]});
        try testing.expectEqual(t[2] == null, q == null);
        if (t[2]) |w| try testing.expect(std.mem.indexOf(u8, q.?.why, w) != null);
    }
    g.k.mode = .manual;
    try testing.expect(try g.k.weigh(a, "git status", false, "", .{ .ctx = &x, .thinking = Quiet.text, .text = Quiet.text, .stop = Quiet.never }, null) != null);
}
