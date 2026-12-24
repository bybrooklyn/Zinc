//! shell.zig in the real sandbox (skipped where bubblewrap does not work).
const std = @import("std");
const shell = @import("shell.zig");
const testing = std.testing;
const io = testing.io;

pub const Box = struct {
    tmp: std.testing.TmpDir,
    ar: std.heap.ArenaAllocator,
    root: []const u8,
    cache: []const u8,

    pub fn init(b: *Box) !void {
        if (@import("sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
        b.tmp = testing.tmpDir(.{});
        b.ar = .init(testing.allocator);
        try b.tmp.dir.createDirPath(io, "p/.git/hooks");
        try b.tmp.dir.writeFile(io, .{ .sub_path = "p/.git/config", .data = "c" });
        try b.tmp.dir.writeFile(io, .{ .sub_path = "secret", .data = "s" });
        const top = try b.tmp.dir.realPathFileAlloc(io, ".", b.ar.allocator());
        b.root = try std.fs.path.join(b.ar.allocator(), &.{ top, "p" });
        b.cache = try std.fs.path.join(b.ar.allocator(), &.{ top, "cache" });
    }

    pub fn deinit(b: *Box) void {
        b.ar.deinit();
        b.tmp.cleanup();
    }

    pub fn run(b: *Box, cmd: []const u8) !shell.Out {
        return shell.run(b.ar.allocator(), io, .{ .root = b.root, .command = cmd, .cache = b.cache });
    }
};

test "shell: runs in the folder, both streams in order, the exit code comes back" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const r = try b.run("echo one; echo two >&2; pwd; echo x > made.txt; exit 3");
    try testing.expectEqualStrings(try std.fmt.allocPrint(b.ar.allocator(), "one\ntwo\n{s}\n", .{b.root}), r.text);
    try testing.expectEqual(@as(i32, 3), r.code);
    try b.tmp.dir.access(io, "p/made.txt", .{});
    // HOME is kept between runs, and it is not the user's
    try testing.expectEqualStrings("", (try b.run("echo kept > ~/f")).text);
    try testing.expectEqualStrings("kept\n", (try b.run("cat ~/f")).text);
}

test "shell: with `tmp`, /tmp is kept between runs; without, each has its own" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    try testing.expectEqualStrings("", (try b.run("echo x > /tmp/f")).text);
    try testing.expect((try b.run("cat /tmp/f")).code != 0);
    var o: shell.Options = .{ .root = b.root, .command = "echo x > /tmp/f", .cache = b.cache, .tmp = try std.fmt.allocPrint(a, "{s}/../tmp/1", .{b.root}) };
    try testing.expectEqual(@as(i32, 0), (try shell.run(a, io, o)).code);
    o.command = "cat /tmp/f";
    try testing.expectEqualStrings("x\n", (try shell.run(a, io, o)).text);
}

test "shell: a command gets none of our open files, inside or outside" {
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const fd = std.c.open("/dev/null", .{});
    defer _ = std.c.close(fd);
    for ([_]bool{ false, true }) |out| {
        const r = try shell.run(b.ar.allocator(), io, .{ .root = b.root, .command = "ls /proc/self/fd | wc -l", .cache = b.cache, .outside = out });
        try testing.expectEqualStrings("4\n", r.text); // 0 to 2, and the folder ls reads
    }
}

test "shell: a pipe does not hide a failure, and head is none" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    for ([_]struct { []const u8, u32 }{ .{ "(echo no; exit 1) | tail -5", 1 }, .{ "yes | head -1", 0 }, .{ "echo a | cat", 0 }, .{ "false; true", 0 } }) |x| {
        const r = try b.run(x[0]);
        try testing.expectEqual(x[1], @as(u32, @intCast(r.code)));
    }
}

test "shell: no way to .git, out of the folder, or onto the network" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    for ([_][]const u8{
        "echo x > .git/hooks/pre-commit",
        "echo x > .git/config",
        "mv .git .g",
        "rm -rf .git/config",
        "ln .git/config c && echo x > c", // a hard link across the read-only mount
        "ln -s .git g && echo x > g/config",
        "cat ../secret",
        "echo x > ../new",
        "ls /home/*/.ssh /root",
        "exec 3<>/dev/tcp/1.1.1.1/53",
        "umount .git; mount -o remount,rw .git && echo x > .git/config",
        "unshare -Urm true",
    }) |cmd| {
        const r = try b.run(cmd);
        if (r.code == 0) {
            std.debug.print("went through: {s}\n", .{cmd});
            return error.TestUnexpectedResult;
        }
    }
    try testing.expectEqualStrings("c", try b.tmp.dir.readFileAlloc(io, "p/.git/config", b.ar.allocator(), .limited(10)));
    try testing.expectError(error.FileNotFound, b.tmp.dir.access(io, "p/.git/hooks/pre-commit", .{}));
}

test "shell: time runs out, a stop ends it, and nothing stays behind" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    var o: shell.Options = .{ .root = b.root, .command = "(sleep 1.5; echo late > late) & echo a; sleep 30", .cache = b.cache, .timeout_s = 1 };
    const r = try shell.run(b.ar.allocator(), io, o);
    try testing.expect(r.end == .timeout and r.ms < 5000);
    try testing.expectEqualStrings("a\n", r.text);
    const S = struct {
        fn f(ctx: *anyopaque) bool {
            const n: *usize = @ptrCast(@alignCast(ctx));
            n.* += 1;
            return n.* > 3;
        }
    };
    var n: usize = 0;
    o.stop = S.f;
    o.stop_ctx = &n;
    o.timeout_s = 20;
    try testing.expect((try shell.run(b.ar.allocator(), io, o)).end == .stopped);
    // a server left in the background ends with its command, which does not wait for it
    const bg = try b.run("sleep 60 > /dev/null 2>&1 & echo up");
    try testing.expect(bg.ms < 5000 and bg.code == 0);
    try testing.expectEqualStrings("up\n\n" ++ shell.left_behind ++ "\n", bg.text);
    try testing.expectEqualStrings("up\n", (try b.run("true & wait; echo up")).text);
    try io.sleep(.fromMilliseconds(1600), .awake);
    try testing.expectError(error.FileNotFound, b.tmp.dir.access(io, "p/late", .{}));
}

test "shell: a failed command's long output is shortened to its errors, and all of it is saved" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    const cmd = "for i in $(seq 200); do echo \"step $i of the build went well\"; done; echo 'src/a.c:3:4: error: no such thing' >&2; for i in $(seq 200); do echo \"cleaning up $i\"; done; ";
    const tmp = try std.fmt.allocPrint(a, "{s}/../tmp", .{b.root});
    var o: shell.Options = .{ .root = b.root, .cache = b.cache, .tmp = tmp, .out = .errors, .command = cmd ++ "exit 2" };
    const r = try shell.run(a, io, o);
    try testing.expect(r.code == 2 and r.text.len < 1000);
    try testing.expect(std.mem.startsWith(u8, r.text, "[Shortened to what failed: 1 error. All 401 lines: read_file /tmp/out-"));
    try testing.expect(std.mem.indexOf(u8, r.text, "lines ...]\nsrc/a.c:3:4: error: no such thing\n[...") != null);
    try testing.expect(std.mem.endsWith(u8, r.text, "\ncleaning up 200\n"));
    const from = std.mem.indexOf(u8, r.text, "/tmp/out-").? + 5;
    const kept = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ tmp, std.mem.sliceTo(r.text[from..], ']') }), a, .limited(1 << 20));
    try testing.expect(std.mem.startsWith(u8, kept, "step 1 of") and std.mem.count(u8, kept, "\n") == 401);
    // one that went well keeps all of its text, but when its last lines say that it did not
    for ([_]struct { []const u8, bool }{ .{ "true", false }, .{ "false; echo rc=$?", true } }) |x| {
        o.command = try std.mem.concat(a, u8, &.{ cmd, x[0] });
        const s = try shell.run(a, io, o);
        try testing.expectEqual(x[1], std.mem.startsWith(u8, s.text, "[Shortened"));
    }
    // when it is too long for all of it, the errors between its start and end are told
    o.command = "for i in $(seq 3000); do echo \"step $i of the build went well\"; [ $i = 1500 ] && echo 'src/a.c:3:4: error: no such thing'; done; true";
    const long = (try shell.run(a, io, o)).text;
    try testing.expect(std.mem.startsWith(u8, long, "step 1 of") and std.mem.endsWith(u8, long, "step 3000 of the build went well\n"));
    try testing.expect(std.mem.indexOf(u8, long, "with offset. Errors in that part:\nsrc/a.c:3:4: error: no such thing\n...]\nstep ") != null);
    o.command = cmd ++ "exit 2";
    o.out = .usual;
    try testing.expect(std.mem.startsWith(u8, (try shell.run(a, io, o)).text, "step 1 of"));
}

test "shell: another file can stand in the place of one of the project's" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    try b.tmp.dir.writeFile(io, .{ .sub_path = "p/a.txt", .data = "new\n" });
    try b.tmp.dir.writeFile(io, .{ .sub_path = "was", .data = "old\n" });
    const a = b.ar.allocator();
    const r = try shell.run(a, io, .{ .root = b.root, .cache = b.cache, .command = "cat a.txt", .look = true, .over = .{ try std.fmt.allocPrint(a, "{s}/../was", .{b.root}), try std.fmt.allocPrint(a, "{s}/a.txt", .{b.root}) } });
    try testing.expectEqualStrings("old\n", r.text);
    try testing.expectEqualStrings("new\n", (try b.run("cat a.txt")).text);
}
