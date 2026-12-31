//! Tests of shell.zig.
const std = @import("std");
const sandbox = @import("../sandbox/sandbox.zig");
const gitbox = @import("../git/gitbox.zig");
const apart = @import("../permissions/apart.zig");
const net_zig = @import("../sandbox/sandbox_net.zig");
const binds_zig = @import("../sandbox/binds.zig");
const shell = @import("shell.zig");
const run = shell.run;
const head_max = shell.head_max;
const tail_max = shell.tail_max;
const Peek = shell.Peek;
const ofTest = shell.ofTest;
const show = shell.show;
const programs = shell.programs;
const Kept = shell.Kept;
const tidy = shell.tidy;

test "shell: what a running command prints can be watched, and one in the background no more" {
    var p: Peek = .{};
    var b: [8]u8 = undefined;
    const one = p.begin();
    p.add(one, "one\n");
    try std.testing.expectEqualStrings("one\n", p.last(&b));
    for (0..3000) |_| p.add(one, "0123456789");
    try std.testing.expectEqualStrings("23456789", p.last(&b));
    p.add(one, &@as([9000]u8, @splat('x')));
    try std.testing.expectEqualStrings("xxxxxxxx", p.last(&b));
    const two = p.begin();
    p.add(one, "late");
    p.add(two, "two");
    try std.testing.expectEqualStrings("two", p.last(&b));
}

test "shell: a test starts no command outside the sandbox that names a home or a path not its own" {
    const root = "/w/.zig-cache/tmp/abc/h/p";
    const T = struct { []const u8, bool };
    for ([_]T{
        .{ "ls -la && echo 1/2 a/b > out.txt", true },
        .{ "cat /w/.zig-cache/tmp/abc/h/x 2>/dev/null", true },
        .{ "/usr/bin/env true; cat a~ HEAD~1", true },
        .{ "ls ~", false },
        .{ "rm -r ~/notes", false },
        .{ "cat \"$HOME/x\"", false },
        .{ "cd ${HOME}; ls", false },
        .{ "X=~/a; ls $X", false },
        .{ "cat /etc/passwd", false },
        .{ "ls /proc/self/fd | wc -l", true },
        .{ "cat /proc/self/environ", false },
        .{ "ls /proc/self/fd/3", false },
        .{ "ls /", false },
        .{ "ls /w/.zig-cache/tmp/abcd", false },
        .{ "ls /w/.zig-cache/tmp/abc/../../../..", false },
        .{ "tar cf /tmp/x.tar .", false },
    }) |t| {
        errdefer std.debug.print("{s}\n", .{t[0]});
        try std.testing.expectEqual(t[1], ofTest(t[0], root));
    }
    // and it is refused where commands start
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    try std.testing.expectError(error.NotFromATest, run(ar.allocator(), std.testing.io, .{ .root = root, .cache = "", .command = "ls ~", .outside = true }));
}

test "shell: a folder the command names can be read, but for the logins in it, and not changed" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    if (sandbox.check(std.testing.allocator, io) != null) return error.SkipZigTest;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const base = try t.dir.realPathFileAlloc(io, ".", a);
    for ([_][]const u8{ "p", "other/in", "cache" }) |d| try t.dir.createDirPath(io, d);
    for ([_][2][]const u8{ .{ "other/a.txt", "AAA" }, .{ "other/in/.env", "SECRET" } }) |f| try t.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    const other = try std.fs.path.join(a, &.{ base, "other" });
    const cmd = try std.fmt.allocPrint(a, "cat {s}/a.txt {s}/in/.env; touch {s}/new && echo CHANGED", .{ other, other, other });
    for ([_][]const []const u8{ &.{other}, &.{} }, 0..) |n, i| {
        const r = try run(a, io, .{ .root = try std.fs.path.join(a, &.{ base, "p" }), .cache = try std.fs.path.join(a, &.{ base, "cache" }), .command = cmd, .named = n });
        try std.testing.expectEqual(i == 0, std.mem.indexOf(u8, r.text, "AAA") != null);
        for ([_][]const u8{ "SECRET", "CHANGED" }) |x| try std.testing.expect(std.mem.indexOf(u8, r.text, x) == null);
    }
}

test "shell: a folder of programs comes without the secrets beside them" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const home = try t.dir.realPathFileAlloc(io, ".", a);
    for ([_][]const u8{ "x/bin", "x/.git", ".fly/bin", ".fly/sessions" }) |d| try t.dir.createDirPath(io, d);
    for ([_][]const u8{ "x/.env", "x/lib.js", ".fly/config.yml" }) |f| try t.dir.writeFile(io, .{ .sub_path = f, .data = "k" });
    var v: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "x", ".fly" }) |p| try show(a, io, &v, try std.fs.path.join(a, &.{ home, p }), home);
    const all = try std.mem.join(a, " ", v.items);
    for ([_]struct { []const u8, []const u8, bool }{ .{ "/dev/null", "x/.env", true }, .{ "--tmpfs", "x/.git", true }, .{ "/dev/null", ".fly/config.yml", true }, .{ "--tmpfs", ".fly/sessions", true }, .{ "/dev/null", "x/lib.js", false }, .{ "--tmpfs", "x/bin", false } }) |x|
        try std.testing.expectEqual(x[2], std.mem.indexOf(u8, all, try std.fmt.allocPrint(a, "{s} {s}/{s}", .{ x[0], home, x[1] })) != null);
}

test {
    _ = apart;
    _ = @import("shell_test.zig");
    _ = @import("on_path.zig");
    _ = @import("../code_lookup/lsp.zig");
    _ = @import("terse.zig");
    _ = @import("../sandbox/seatbelt.zig");
    _ = @import("../sandbox/mac_xcrun.zig");
    _ = @import("../sandbox/mac_roots.zig");
    _ = @import("../sandbox/psec.zig");
    _ = @import("win_run.zig");
    _ = @import("../sandbox/sandbox_try.zig");
    _ = @import("../files/swap_test.zig");
    _ = binds_zig;
    _ = @import("shell_mac_test.zig");
    _ = @import("jobs.zig");
    _ = @import("squeeze.zig");
    _ = gitbox;
    _ = net_zig;
}

test "shell: colours and redrawn lines go, a long output keeps its start and end" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try std.testing.expectEqualStrings("ok 100%\nred\nx", try tidy(a, "ok 1%\rok 100%\n\x1b[1;31mred\x1b[0m\r\nx\x07"));
    var k: Kept = .{};
    for (0..20000) |i| try k.add(a, try std.fmt.allocPrint(a, "line {d}\n", .{i}));
    const t = try k.text(a, "/w", "/tmp/out-1.txt");
    try std.testing.expect(t.len < head_max + tail_max + 200);
    try std.testing.expect(std.mem.startsWith(u8, t, "line 0\nline 1\n") and std.mem.endsWith(u8, t, "\nline 19999\n"));
    try std.testing.expect(std.mem.indexOf(u8, t, " KB left out; all of it is in /tmp/out-1.txt: read_file /tmp/out-1.txt:100-400 ...]\nline ") != null);
    // the whole is saved where `read_file` reaches it, without colours
    var d = std.testing.tmpDir(.{});
    defer d.cleanup();
    const dir = try d.dir.realPathFileAlloc(std.testing.io, ".", a);
    const at = try k.save(a, std.testing.io, dir);
    try std.testing.expect(std.mem.startsWith(u8, at, "/tmp/out-"));
    const saved = try d.dir.readFileAlloc(std.testing.io, at[5..], a, .limited(1 << 20));
    try std.testing.expect(std.mem.startsWith(u8, saved, "line 0\n") and std.mem.endsWith(u8, saved, "\nline 19999\n"));
    try std.testing.expectEqualStrings("", try k.save(a, std.testing.io, null)); // no /tmp: no file
}

test "shell: of HOME only what a program on PATH needs" {
    const T = struct { []const u8, ?[]const u8 };
    for ([_]T{
        .{ "/home/u/.bun/bin", "/home/u/.bun" },         .{ "/home/u/.nvm/v/node/20/bin/", "/home/u/.nvm/v/node/20" },
        .{ "/home/u/.cargo/bin", "/home/u/.cargo/bin" }, .{ "/home/u/.local/bin", "/home/u/.local/bin" },
        .{ "/home/u/bin", "/home/u/bin" },               .{ "/home/u/scripts", "/home/u/scripts" },
        .{ "/home/u", null },                            .{ "/home/u2/x/bin", null },
    }) |t| {
        const p = programs(t[0], "/home/u");
        if (t[1]) |w| try std.testing.expectEqualStrings(w, p.?) else try std.testing.expect(p == null);
    }
}
