//! PATH for a command outside the sandbox. A command that only reads gets it without the folders in
//! projects: it needs nothing from there, and nobody was asked. So does any other when a program that
//! the rules know by name (`git push`) would come from there: what was asked about, or judged, is
//! the user's git and not one that lies in the project. A venv's python is still found.
const std = @import("std");
const on_path = @import("../../../agent_tools/shell/on_path.zig");
const rules = @import("rules.zig");
const Places = @import("places.zig").Places;

/// Null: as it is.
pub fn of(a: std.mem.Allocator, at: *const Places, cmd: []const u8, reads: bool) !?[]const u8 {
    const clean = try on_path.clean(a) orelse return null;
    if (reads) return clean;
    // (what these start themselves: gh asks git, and git ssh)
    for ([_][]const u8{ "git", "ssh", "sh", "bash", "env", "cat", "less", "sed", "grep" }) |n| if (on_path.planted(n)) return clean;
    for (try rules.commands(a, at, cmd)) |w| {
        const n = rules.name(w[0]);
        if (rules.known(n) and on_path.planted(n)) return clean;
    }
    return null;
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, over: c_int) c_int;

test "own_path: a git that lies in the project is not the one a command outside gets" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try t.dir.createDirPath(io, "p/venv/bin");
    const top = try t.dir.realPathFileAlloc(io, ".", a);
    const root = try std.fs.path.join(a, &.{ top, "p" });
    const was = try a.dupeSentinel(u8, std.mem.span(std.c.getenv("PATH") orelse "/usr/bin:/bin"), 0);
    defer _ = setenv("PATH", was, 1);
    _ = setenv("PATH", try std.fmt.allocPrintSentinel(a, "{s}/venv/bin:/usr/bin:/bin", .{root}, 0), 1);
    on_path.guard(root);
    const at: Places = .{ .io = io, .root = root, .home = top };
    const exe: std.Io.Dir.CreateFileOptions = .{ .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o755) };
    try t.dir.writeFile(io, .{ .sub_path = "p/venv/bin/python3", .data = "x", .flags = exe });
    const own = "/usr/bin:/bin";
    try std.testing.expectEqualStrings(own, (try of(a, &at, "ls", true)).?);
    for ([_][]const u8{ "python3 x.py", "git push" }) |c| try std.testing.expect(try of(a, &at, c, false) == null);
    try t.dir.writeFile(io, .{ .sub_path = "p/venv/bin/scp", .data = "x", .flags = exe });
    try std.testing.expect(try of(a, &at, "git push", false) == null);
    try std.testing.expectEqualStrings(own, (try of(a, &at, "true && timeout 5 scp a b:", false)).?);
    try t.dir.writeFile(io, .{ .sub_path = "p/venv/bin/git", .data = "x", .flags = exe });
    try std.testing.expectEqualStrings(own, (try of(a, &at, "gh pr create", false)).?);
    try std.testing.expect(std.mem.indexOf(u8, on_path.sure(a, "git"), top) == null);
    // and that is what it runs with
    const r = try @import("../../../agent_tools/shell/shell.zig").run(a, io, .{ .root = root, .cache = "", .outside = true, .path = own, .command = "echo \"$PATH ${CDPATH-none} ${PWD##*/}\"" });
    try std.testing.expectEqualStrings(own ++ " none p\n", r.text);
}
