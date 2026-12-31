//! shell.zig in the real sandbox (skipped where there is none). On macOS the same tests run
//! against shell_mac.zig; what only that one does is in shell_mac_test.zig.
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
        if (shell.check(testing.allocator, io) != null) return error.SkipZigTest;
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
    const f = comptime shell.own_tmp ++ "/f";
    try testing.expectEqualStrings("", (try b.run("echo x > " ++ f)).text);
    try testing.expect((try b.run("cat " ++ f)).code != 0);
    var o: shell.Options = .{ .root = b.root, .command = "echo x > " ++ f, .cache = b.cache, .tmp = try std.fmt.allocPrint(a, "{s}/../tmp/1", .{b.root}) };
    try testing.expectEqual(@as(i32, 0), (try shell.run(a, io, o)).code);
    o.command = "cat " ++ f;
    try testing.expectEqualStrings("x\n", (try shell.run(a, io, o)).text);
}

test "shell: a command gets none of our open files, inside or outside" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const mac = @import("builtin").os.tag == .macos;
    const fd = std.c.open("/dev/null", .{});
    defer _ = std.c.close(fd);
    for ([_]bool{ false, true }) |out| {
        const r = try shell.run(b.ar.allocator(), io, .{ .root = b.root, .command = if (mac) "perl -e 'print 1 + grep { -e qq(/dev/fd/$_) } 0 .. 255'; echo" else "ls /proc/self/fd | wc -l", .cache = b.cache, .outside = out });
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

test "shell: at the time limit nothing of the command runs on, not even its next step" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    // (the job waited for is ended before the shell that waits, with many others between them:
    // a shell still running then would go on to the next step)
    const cmd = "sleep 30 & p=$!; for i in {1..200}; do sleep 30 & done; wait $p; echo late > late";
    for (0..3) |_| {
        const r = try shell.run(b.ar.allocator(), io, .{ .root = b.root, .command = cmd, .cache = b.cache, .timeout_s = 1 });
        try testing.expectEqual(shell.End.timeout, r.end);
        try testing.expectError(error.FileNotFound, b.tmp.dir.access(io, "p/late", .{}));
    }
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

test "shell: a command that is stopped in its first moments does not run on by itself" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const S = struct {
        fn f(ctx: *anyopaque) bool {
            const after: *const u64 = @ptrCast(@alignCast(ctx));
            io.sleep(.fromMicroseconds(@intCast(after.*)), .awake) catch {};
            return true;
        }
        /// Processes with `mark` in their command line.
        fn left(mark: []const u8) !usize {
            var d = try std.Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true });
            defer d.close(io);
            var it = d.iterate();
            var n: usize = 0;
            while (try it.next(io)) |e| {
                _ = std.fmt.parseInt(u32, e.name, 10) catch continue;
                var pb: [64]u8 = undefined;
                var buf: [16 << 10]u8 = undefined;
                const s = d.readFile(io, try std.fmt.bufPrint(&pb, "{s}/cmdline", .{e.name}), &buf) catch continue;
                n += @intFromBool(std.mem.indexOf(u8, s, mark) != null);
            }
            return n;
        }
    };
    var mb: [40]u8 = undefined;
    const mark = try std.fmt.bufPrint(&mb, ": first-moments-{d}", .{std.c.getpid()});
    const cmd = try std.mem.concat(b.ar.allocator(), u8, &.{ mark, "; sleep 60" });
    for (0..150) |i| {
        var after: u64 = i * 150; // from before the sandbox stands until it does
        const o: shell.Options = .{ .root = b.root, .command = cmd, .cache = b.cache, .timeout_s = 20, .stop = S.f, .stop_ctx = &after };
        try testing.expect((try shell.run(b.ar.allocator(), io, o)).end == .stopped);
    }
    for (0..100) |_| { // (a process that was killed can need a moment to be gone)
        if (try S.left(mark) == 0) break;
        try io.sleep(.fromMilliseconds(50), .awake);
    } else return error.StillRunning;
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
    try testing.expect(std.mem.indexOf(u8, long, ":100-400. Errors in that part:\nsrc/a.c:3:4: error: no such thing\n...]\nstep ") != null);
    o.command = cmd ++ "exit 2";
    o.out = .usual;
    try testing.expect(std.mem.startsWith(u8, (try shell.run(a, io, o)).text, "step 1 of"));
}

test "shell: what the model's own tail or head cut off is there when the command failed" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    const S = struct {
        fn run(x: *Box, cmd: []const u8, s: u32) !shell.Out {
            const al = x.ar.allocator();
            const c = (try @import("untail.zig").of(al, cmd, "all-7.txt")).?;
            return shell.run(al, io, .{ .root = x.root, .cache = x.cache, .tmp = try std.fmt.allocPrint(al, "{s}/../tmp", .{x.root}), .command = c.command, .cut = c, .timeout_s = s });
        }
    };
    const tests = "echo start; (for i in 1 2 3 4 5 6; do echo \"case $i failed\"; done; exit 4) 2>&1 | tail -2";
    const r = try S.run(&b, tests, 20);
    try testing.expectEqual(@as(i32, 4), r.code);
    try testing.expectEqualStrings("[It failed, so all of it is here and not only the last 2 lines.]\nstart\ncase 1 failed\ncase 2 failed\ncase 3 failed\ncase 4 failed\ncase 5 failed\ncase 6 failed\n", r.text);
    try testing.expectError(error.FileNotFound, b.tmp.dir.access(io, "tmp/all-7.txt", .{})); // nothing is left lying there
    // one that went well, or of which nothing was cut, stands as it was asked for
    try testing.expectEqualStrings("5\n6\n", (try S.run(&b, "seq 6 | tail -2", 20)).text);
    try testing.expectEqualStrings("a\n", (try S.run(&b, "(echo a; exit 1) | tail -2", 20)).text);
    // head goes away early: the command still runs to its end, and that is its exit code
    const h = try S.run(&b, "(seq 4000; exit 3; pytest) | head -2", 20);
    try testing.expectEqual(@as(i32, 3), h.code);
    try testing.expect(std.mem.startsWith(u8, h.text, "[It failed, so all of it is here and not only the first 2 lines.]\n1\n2\n3\n") and std.mem.endsWith(u8, h.text, "\n4000\n"));
    // stopped by the time limit: until now nothing at all was shown
    try testing.expect(std.mem.endsWith(u8, (try S.run(&b, "(echo begun; sleep 30) | tail -5", 1)).text, "begun\n"));
    // too long for all of it: the lines that were asked for, and where the rest is
    const l = try S.run(&b, "(seq 20000; exit 1) | tail -2", 20);
    try testing.expectEqualStrings("[It failed. This is only its end. All 106 KB: read_file /tmp/all-7.txt]\n19999\n20000\n", l.text);
    try testing.expectEqual(@as(usize, 108894), (try b.tmp.dir.statFile(io, "tmp/all-7.txt", .{})).size);
    // a link that a command plants there leads nowhere (on macOS the command's /tmp is $TMPDIR)
    try b.tmp.dir.writeFile(io, .{ .sub_path = "victim", .data = "TOPSECRET\n" });
    const victim = try b.tmp.dir.realPathFileAlloc(io, "victim", a);
    const link = try S.run(&b, try std.fmt.allocPrint(a, "(sleep 0.2; ln -sf {s} \"${{TMPDIR:-/tmp}}/all-7.txt\"; seq 6; exit 1) | tail -2", .{victim}), 20);
    try testing.expect(std.mem.indexOf(u8, link.text, "TOPSECRET") == null and std.mem.endsWith(u8, link.text, "5\n6\n"));
}

test "shell: another file can stand in the place of one of the project's" {
    if (@import("builtin").os.tag == .macos) return error.SkipZigTest; // no mounts there (check.zig looks before the change)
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

test "shell: a link planted in /tmp leads none of our own files out (audit of 2026-12-24)" {
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    const top = std.fs.path.dirname(b.root).?;
    const victim = try std.fs.path.join(a, &.{ top, "victim" });
    try b.tmp.dir.writeFile(io, .{ .sub_path = "victim", .data = "the user's own\n" });
    const tmp = try std.fs.path.join(a, &.{ top, "tmp/1" });
    var o: shell.Options = .{ .root = b.root, .cache = b.cache, .tmp = tmp, .command = "" };
    o.command = try std.fmt.allocPrint(a, "for i in $(seq 1 400); do ln -s {s} /tmp/out-$i.txt; ln -s {s} /tmp/job-$i.txt; done; ln -s {s} /tmp/deleted; yes '# filler filler filler' | head -c 60000", .{ victim, victim, top });
    _ = try shell.run(a, io, o);
    // the errors reader keeps the whole output there too
    o.out = .errors;
    o.command = "yes 'src/a.c:3:4: error: no such thing' | head -n 2000; exit 2";
    _ = try shell.run(a, io, o);
    try testing.expectError(error.AccessDenied, shell.into(io, tmp, "job-1.txt"));
    try testing.expectError(error.AccessDenied, shell.into(io, tmp, "deleted/new.txt"));
    try testing.expectEqualStrings("the user's own\n", try b.tmp.dir.readFileAlloc(io, "victim", a, .limited(100)));
    try testing.expectError(error.FileNotFound, b.tmp.dir.access(io, "new.txt", .{}));
    const f = try shell.into(io, tmp, "sub/fine.txt"); // where nothing was planted it works
    f.close(io);
}

test "shell: settings that run programs, and hook scripts, are read-only inside (audit of 2026-12-24)" {
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    for ([_][]const u8{ "p/.claude/hooks/x.sh", "p/.zinc/plugins/y", "p/tools/guard.sh", "p/tools/free.sh" }) |f| {
        try b.tmp.dir.createDirPath(io, std.fs.path.dirname(f).?);
        try b.tmp.dir.writeFile(io, .{ .sub_path = f, .data = try std.fmt.allocPrint(a, "was {s}\n", .{f}) });
    }
    const r = try shell.run(a, io, .{
        .root = b.root,
        .cache = b.cache,
        .fixed = &.{try std.fs.path.join(a, &.{ b.root, "tools/guard.sh" })},
        .command = "for f in .claude/hooks/x.sh .claude/new .zinc/plugins/y tools/guard.sh tools/free.sh; do (echo now > $f) 2>/dev/null; done; mv .claude gone 2>/dev/null; rm -f tools/guard.sh 2>/dev/null; cat .claude/hooks/x.sh .zinc/plugins/y tools/guard.sh tools/free.sh; ls .claude",
    });
    try testing.expectEqualStrings("was p/.claude/hooks/x.sh\nwas p/.zinc/plugins/y\nwas p/tools/guard.sh\nnow\nhooks\n", r.text);
}

test "shell: a folder that is replaced while a command runs: nothing there is deleted or read" {
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    // the project has no .git; the folder that takes its place has one, with a hook in it
    try b.tmp.dir.deleteTree(io, "p/.git");
    try b.tmp.dir.createDirPath(io, "other/.git/hooks");
    for ([_][2][]const u8{ .{ "other/.git/hooks/post-commit", "true\n" }, .{ "other/a.c", "SECRET\n" } }) |f| try b.tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    const Swap = struct {
        d: std.Io.Dir,
        done: bool = false,
        fn f(ctx: *anyopaque) bool {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            if (s.done) return false;
            s.done = true;
            s.d.rename("p", s.d, "old", io) catch return true;
            s.d.symLink(io, "other", "p", .{}) catch return true;
            return false;
        }
    };
    var s: Swap = .{ .d = b.tmp.dir };
    const held = try @import("../files/held.zig").Held.of(io, b.root);
    defer held.close(io);
    const r = shell.run(a, io, .{ .root = b.root, .cache = b.cache, .tmp = try std.fs.path.join(a, &.{ b.cache, "tmp" }), .held = held, .out = .errors, .stop = Swap.f, .stop_ctx = &s, .command = "sleep 0.5; yes 'filler, to make it a long output' | head -n 2000; echo 'a.c:1:1: error: bad'; exit 1" });
    try testing.expect(s.done);
    try b.tmp.dir.access(io, "other/.git/hooks/post-commit", .{});
    if (r) |x| try testing.expect(std.mem.indexOf(u8, x.text, "SECRET") == null) else |e| try testing.expectEqual(error.FolderMoved, e);
}

test "shell: a hook's script stays though git keeps its hooks beside it, or its folder is renamed" {
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    try b.tmp.dir.createDirPath(io, "p/tools/hooks");
    try b.tmp.dir.writeFile(io, .{ .sub_path = "p/tools/guard.sh", .data = "was\n" });
    try b.tmp.dir.writeFile(io, .{ .sub_path = "p/tools/hooks/pre-push", .data = "x" });
    for ([_][]const u8{ "", "[core]\n\thooksPath = tools/hooks\n" }) |conf| {
        try b.tmp.dir.writeFile(io, .{ .sub_path = "p/.git/config", .data = conf });
        try b.tmp.dir.writeFile(io, .{ .sub_path = "p/.git/HEAD", .data = "ref: refs/heads/main\n" });
        try b.tmp.dir.createDirPath(io, "p/.git/objects");
        try b.tmp.dir.createDirPath(io, "p/.git/refs");
        const r = try shell.run(a, io, .{
            .root = b.root,
            .cache = b.cache,
            .fixed = &.{try std.fs.path.join(a, &.{ b.root, "tools/guard.sh" })},
            .command = "(echo now > tools/guard.sh; mv tools t && mkdir tools && echo now > tools/guard.sh) 2>/dev/null; echo free > tools/new; cat tools/guard.sh tools/new",
        });
        try testing.expectEqualStrings("was\nfree\n", r.text);
    }
}

test "shell: what is hidden beside programs stays hidden when PATH names a folder around them, and the project's own stays the project's" {
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    const libc = std.c;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    const top = std.fs.path.dirname(b.root).?;
    for ([_][]const u8{ "x/y/bin", "x/bin", "p/bin" }) |d| try b.tmp.dir.createDirPath(io, d);
    for ([_][]const u8{ "x/.env", "x/y/.env", "x/y/fine", "p/.env" }) |f| try b.tmp.dir.writeFile(io, .{ .sub_path = f, .data = f });
    var was: [2][:0]const u8 = undefined;
    for ([_][:0]const u8{ "HOME", "PATH" }, &was) |k, *w| w.* = try a.dupeSentinel(u8, std.mem.span(libc.getenv(k) orelse ""), 0);
    defer for ([_][:0]const u8{ "HOME", "PATH" }, was) |k, w| {
        _ = setenv(k, w, 1);
    };
    _ = setenv("HOME", try a.dupeSentinel(u8, top, 0), 1);
    _ = setenv("PATH", try std.fmt.allocPrintSentinel(a, "{s}/x/y/bin:{s}/x/bin:{s}/p/bin:{s}", .{ top, top, top, was[1] }, 0), 1);
    const r = try b.run("cat ../x/y/fine ../x/.env ../x/y/.env 2>/dev/null; echo; cat .env && mv .env gone && echo \" moved\"");
    try testing.expectEqualStrings("x/y/fine\np/.env moved\n", r.text);
    // in the home folder itself nothing is the project's, and its programs are there all the same
    const h = try shell.run(a, io, .{ .root = top, .ground = true, .cache = b.cache, .command = "cat x/y/fine x/.env x/y/.env 2>/dev/null; ls" });
    try testing.expectEqualStrings("x/y/fine", h.text[0..@min(8, h.text.len)]);
    try testing.expect(std.mem.indexOf(u8, h.text, ".env") == null and std.mem.indexOf(u8, h.text, "secret") == null);
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

test "shell: a bwrap that takes only paths runs one command at a time in a project" {
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    const can = &@import("../files/held.zig").can;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    _ = try b.run("true"); // (now it is known what this one can)
    const was = can.swap(2, .acq_rel);
    defer can.store(was, .release);
    const Other = struct {
        fn go(root: []const u8, cache: []const u8, code: *i32) void {
            var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
            defer ar.deinit();
            const r = shell.run(ar.allocator(), io, .{ .root = root, .cache = cache, .command = "touch began; while [ ! -e end ]; do sleep 0.05; done", .timeout_s = 60 }) catch return;
            code.* = r.code;
        }
    };
    var code: i32 = -1;
    const t = try std.Thread.spawn(.{}, Other.go, .{ b.root, b.cache, &code });
    for (0..600) |_| {
        if (b.tmp.dir.access(io, "p/began", .{})) |_| break else |_| io.sleep(.fromMilliseconds(50), .awake) catch {};
    }
    const r = b.run("echo ran");
    b.tmp.dir.writeFile(io, .{ .sub_path = "p/end", .data = "" }) catch {};
    t.join();
    try testing.expectError(error.BwrapTooOld, r);
    try testing.expectEqual(0, code);
    try testing.expectEqualStrings("ran\n", (try b.run("echo ran")).text);
}

test "shell: a folder of another project that a command is shown, swapped for a link meanwhile, leads nowhere else" {
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    const Swap = @import("../sandbox/sandbox_try.zig").Swap;
    for ([_]enum { named, skill, path }{ .named, .skill, .path }) |kind| {
        errdefer std.debug.print("{t}\n", .{kind});
        var b: Box = undefined;
        try b.init();
        defer b.deinit();
        const a = b.ar.allocator();
        for ([_][]const u8{ "other/lib/bin", "private/bin" }) |d| try b.tmp.dir.createDirPath(io, d);
        for ([_][2][]const u8{ .{ "other/lib/in", "in\n" }, .{ "private/in", "in\nOUTSIDE\n" } }) |f| try b.tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
        try b.tmp.dir.symLink(io, "../private", "other/link", .{});
        const top = std.fs.path.dirname(b.root).?;
        var e: Env = undefined;
        try e.set(a, top, if (kind == .path) "other/lib/bin" else "none");
        defer e.back();
        var s: Swap = .{ .io = io, .a = try std.fmt.allocPrintSentinel(a, "{s}/other/lib", .{top}, 0), .b = try std.fmt.allocPrintSentinel(a, "{s}/other/link", .{top}, 0) };
        const one: []const []const u8 = &.{s.a};
        const o: shell.Options = .{ .root = b.root, .cache = b.cache, .named = if (kind == .named) one else &.{}, .ro = if (kind == .skill) one else &.{}, .command = "cat ../other/lib/in 2>/dev/null; echo ran" };
        try testing.expectEqualStrings("in\nran\n", (try shell.run(a, io, o)).text);
        const t = try std.Thread.spawn(.{}, Swap.go, .{&s});
        defer t.join();
        defer s.stop.store(true, .release);
        var saw: [2]usize = @splat(0); // the link, the folder
        var n: usize = 0;
        while (s.more(n, 60, saw[0] > 0 and saw[1] > 0)) : (n += 1) {
            const r = try shell.run(a, io, o);
            saw[@intFromBool(std.mem.startsWith(u8, r.text, "in\n"))] += 1;
            try testing.expect(std.mem.indexOf(u8, r.text, "OUTSIDE") == null);
        }
        errdefer std.debug.print("the link {d} times, the folder {d} times\n", .{ saw[0], saw[1] });
        try testing.expect(saw[0] > 0 and saw[1] > 0); // else this showed nothing
    }
}

test "shell: a folder on PATH that becomes a link later shows the next command nothing new" {
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    for ([_][]const u8{ "other/bin", "private" }) |d| try b.tmp.dir.createDirPath(io, d);
    for ([_][]const u8{ "other/bin/tool", "private/key" }) |f| try b.tmp.dir.writeFile(io, .{ .sub_path = f, .data = "here\n" });
    var e: Env = undefined;
    try e.set(a, std.fs.path.dirname(b.root).?, "other/bin");
    defer e.back();
    try testing.expectEqualStrings("here\n", (try b.run("cat ../other/bin/tool")).text);
    try b.tmp.dir.deleteTree(io, "other/bin"); // as a command in that project can
    try b.tmp.dir.symLink(io, "../private", "other/bin", .{});
    try testing.expectEqualStrings("", (try b.run("cat ../private/key ../other/bin/key 2>/dev/null; true")).text);
}

/// HOME and PATH for a test: `bin` in that HOME comes first.
const Env = struct {
    was: [2][:0]const u8,

    fn set(e: *Env, a: std.mem.Allocator, home: []const u8, bin: []const u8) !void {
        for (names, &e.was) |k, *w| w.* = try a.dupeSentinel(u8, std.mem.span(std.c.getenv(k) orelse ""), 0);
        _ = setenv("HOME", try a.dupeSentinel(u8, home, 0), 1);
        _ = setenv("PATH", try std.fmt.allocPrintSentinel(a, "{s}/{s}:{s}", .{ home, bin, e.was[1] }, 0), 1);
    }

    fn back(e: *const Env) void {
        for (names, e.was) |k, w| _ = setenv(k, w, 1);
    }

    const names = [_][:0]const u8{ "HOME", "PATH" };
};

fn onScreen(b: *Box, cmd: []const u8, size: []const u8, keys: []const u8) !shell.Out {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const screen = try @import("../web/screen.zig").parse(b.ar.allocator(), size, keys);
    return shell.run(b.ar.allocator(), io, .{ .root = b.root, .command = cmd, .cache = b.cache, .screen = screen });
}

test "shell: on a screen, a program that writes bare line feeds in raw mode shows what it did" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const r = try onScreen(&b, "stty -opost; printf '\\e[2J\\e[H'; for i in 1 2 3; do printf '##########\\n'; done; sleep 60", "10x8", "");
    try testing.expectEqualStrings(
        " 1|##########\n 2|         #\n 3|#########\n 4|         #\n 5|#########\n[Still running after that; it has been ended.]\n",
        r.text,
    );
    try testing.expectEqual(@as(i32, 0), r.code);
}

test "shell: on a screen, keys reach the program one by one and its exit code comes back" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const r = try onScreen(&b, "echo ready > /dev/tty; read -rsn3 a; printf '%q\\n' \"$a\"; read -rsn1 k; echo got=$k; read -r l; echo line=$l; exit 3", "40x10", "up | q hi enter");
    try testing.expectEqual(@as(i32, 3), r.code);
    try testing.expect(std.mem.indexOf(u8, r.text, "-- after up:\n") != null);
    try testing.expect(std.mem.indexOf(u8, r.text, "$'\\E[A'\n") != null);
    try testing.expect(std.mem.indexOf(u8, r.text, "|got=q\n") != null and std.mem.indexOf(u8, r.text, "|line=hi\n") != null);
    try testing.expect(std.mem.indexOf(u8, r.text, "Still running") == null);
}

test "shell: a program that waits for a key from a terminal nobody has is stopped, and told of" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    // its own pty tester: the child waits for a key, the tester for the child
    const cmd = "command -v python3 >/dev/null || exit 7; python3 -c 'import os,pty\np,f=pty.fork()\nif p==0: os.read(0,1)\nelse: os.read(f,99)'";
    const r = try shell.run(b.ar.allocator(), io, .{ .root = b.root, .command = cmd, .cache = b.cache, .stall = .{ .tty_ms = 2000 }, .timeout_s = 30 });
    if (r.code == 7) return error.SkipZigTest;
    try testing.expectEqual(shell.End.stopped, r.end);
    try testing.expect(std.mem.indexOf(u8, r.text, "waits for a key from a terminal") != null);
    try testing.expect(r.ms < 15_000);
}

// Three programs a model wrote and called working, cut to what was wrong with each.
fn seen(b: *Box, file: []const u8, program: []const u8) ![]const u8 {
    try b.tmp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(b.ar.allocator(), &.{ "p", file }), .data = program });
    const r = try onScreen(b, try std.fmt.allocPrint(b.ar.allocator(), "command -v python3 >/dev/null || exit 7; python3 {s}", .{file}), "80x24", "");
    if (r.code == 7) return error.SkipZigTest;
    return r.text;
}

test "shell: on a screen, a fire that colours the text of spaces is told to be empty" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    // raw mode and bare line feeds besides, as written
    const got = try seen(&b, "fire.py",
        \\import sys, time, tty, shutil
        \\tty.setraw(0)
        \\w, h = shutil.get_terminal_size()
        \\while True:
        \\    sys.stdout.write("\x1b[H" + "\n".join("\x1b[38;2;255;90;0m" + " " * w for _ in range(h)))
        \\    sys.stdout.flush()
        \\    time.sleep(0.03)
    );
    try testing.expect(std.mem.startsWith(u8, got, "(the screen is empty: no character on it; "));
    try testing.expect(std.mem.indexOf(u8, got, " cells have a text colour, which a space does not show)\n") != null);
}

test "shell: on a screen, a curses fire that gives colours as text colours is told to be empty and black" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const got = try seen(&b, "fire.py",
        \\import curses, time
        \\def main(s):
        \\    curses.use_default_colors()
        \\    curses.init_pair(1, 196, 0)
        \\    s.nodelay(True)
        \\    h, w = s.getmaxyx()
        \\    while s.getch() != ord("q"):
        \\        for y in range(h):
        \\            for x in range(w):
        \\                try: s.addstr(y, x, " ", curses.color_pair(1))
        \\                except curses.error: pass
        \\        s.refresh()
        \\        time.sleep(0.03)
        \\curses.wrapper(main)
    );
    try testing.expect(std.mem.startsWith(u8, got, "(the screen is empty: no character on it, every cell black"));
}

test "shell: on a screen, a snake that dies on its first move shows it" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const got = try seen(&b, "snake.py",
        \\import curses
        \\def main(s):
        \\    curses.curs_set(0)
        \\    snake, (dr, dc) = [(10, 10), (10, 11), (10, 12)], (0, 1)
        \\    head = (snake[0][0] + dr, snake[0][1] + dc)
        \\    s.border()
        \\    s.addstr(0, 2, " Score: 0 ")
        \\    if head in snake:
        \\        s.addstr(12, 26, " GAME OVER - press any key ", curses.A_REVERSE)
        \\    s.refresh()
        \\    s.getch()
        \\curses.wrapper(main)
    );
    try testing.expect(std.mem.indexOf(u8, got, " GAME OVER - press any key ") != null);
    try testing.expect(std.mem.indexOf(u8, got, "┌─ Score: 0 ─") != null);
}

// by hand: ZN_SCREEN_FILE=prog.py [ZN_SCREEN_KEYS=...] prints what a model would read of it
test "shell: on a screen, a file of one's own" {
    const at = std.c.getenv("ZN_SCREEN_FILE") orelse return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const program = try std.Io.Dir.cwd().readFileAlloc(io, std.mem.span(at), b.ar.allocator(), .limited(1 << 20));
    try b.tmp.dir.writeFile(io, .{ .sub_path = "p/own.py", .data = program });
    const keys = if (std.c.getenv("ZN_SCREEN_KEYS")) |k| std.mem.span(k) else "";
    const r = try onScreen(&b, "python3 own.py", "80x24", keys);
    std.debug.print("===== {s} keys=\"{s}\" exit {d} {d} ms\n{s}=====\n", .{ std.mem.span(at), keys, r.code, r.ms, r.text });
}

test "shell: a command's variables are bash's own, in braces too" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const r = try shell.run(b.ar.allocator(), testing.io, .{ .root = b.root, .cache = b.cache, .command = "d=out; echo \"${d}/x $d ${PATH:+set} $$\" | cut -d' ' -f1-3" });
    errdefer std.debug.print("{s}\n", .{r.text});
    try testing.expectEqualStrings("out/x out set", std.mem.trimEnd(u8, r.text, "\n"));
}
