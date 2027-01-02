//! Commands that the model runs: how they are asked about, waited for and told.
pub const std = @import("std");
const coder_test = @import("coder_test.zig");
pub const testing = coder_test.testing;
pub const io = coder_test.io;
const calls = coder_test.calls;
const says = coder_test.says;
const Rig = coder_test.Rig;
const has = coder_test.has;
const coder = coder_test.coder;
const convo = coder_test.convo;
const win = coder_test.win;
const libc = @import("../../../operating_systems/pc.zig").c;

test "coder: a command runs in the project after a yes; its result has the exit code" {
    if (@import("../../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    const cmd = "{\\\"command\\\":\\\"echo hi > made; echo out; exit 4\\\"}";
    try g.init(&.{ comptime calls(&.{ .{ "run_command", cmd }, .{ "run_command", cmd } }), says("ok") });
    defer g.deinit();
    g.k.cache = try std.fmt.allocPrint(g.ar.allocator(), "{s}/cache", .{g.k.project.root});
    g.answers = &.{ "n", "y" };
    try g.c.send("go");
    try testing.expectEqualStrings("hi\n", try g.file("made"));
    try has(g.s.seen.items[1], "The user said no to this command.");
    try has(g.s.seen.items[1], "out\\n[exit 4]");
    try has(g.out.written(), "echo hi > made; echo out; exit 4"); // all of it, before the question
}

test "coder: under /yolo a command that needs approval outside the sandbox runs, unasked" {
    if (@import("../../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{ comptime calls(&.{.{ "run_command", "{\\\"command\\\":\\\"echo hi > ../yolo-out.txt\\\",\\\"outside\\\":true}" }}), says("ok") });
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.undo_dir});
    g.c.typed = true;
    try testing.expect(try g.c.line("/yolo")); // Manual, and the auto check, would ask; nobody answers here
    try g.c.send("go");
    const out = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ g.k.project.root, "../yolo-out.txt" }), a, .limited(64));
    try testing.expectEqualStrings("hi\n", out);
    try std.Io.Dir.cwd().deleteFile(io, try std.fs.path.join(a, &.{ g.k.project.root, "../yolo-out.txt" }));
}

test "coder: a command that deletes a file of the user's is told so, with a copy; its own file is its own" {
    if (@import("../../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    const one = "{\\\"command\\\":\\\"echo x > own.txt; mv moved.txt there.txt; rm mine.txt\\\"}";
    const two = "{\\\"command\\\":\\\"rm own.txt; cat /tmp/deleted/mine.txt\\\"}";
    try g.init(&.{ comptime calls(&.{.{ "run_command", one }}), comptime calls(&.{.{ "run_command", two }}), says("ok") });
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.mode = .auto;
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.undo_dir});
    g.k.tmp = try std.fmt.allocPrint(a, "{s}/tmp", .{g.undo_dir});
    try g.tmp.dir.writeFile(io, .{ .sub_path = "mine.txt", .data = "the user's\n" });
    try g.tmp.dir.writeFile(io, .{ .sub_path = "moved.txt", .data = "goes elsewhere\n" });
    try g.c.send("go");
    try has(g.s.seen.items[1], "[This deleted files that were here before you: mine.txt. Unless the user asked");
    const last = g.s.seen.items[2];
    try has(last, "the user's\\n[exit 0]");
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, last, "This deleted files"));
}

test "coder: write_file and edit_file work in the chat's own /tmp, unasked, and commands see it" {
    if (@import("../../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{
        comptime calls(&.{ .{ "write_file", "{\\\"path\\\":\\\"/tmp/t/x.sh\\\",\\\"content\\\":\\\"echo one\\\"}" }, .{ "write_file", "{\\\"path\\\":\\\"/tmp/t/x.sh\\\",\\\"content\\\":\\\"echo two\\\"}" } }),
        comptime calls(&.{ .{ "edit_file", "{\\\"path\\\":\\\"/tmp/t/x.sh\\\",\\\"old\\\":\\\"two\\\",\\\"new\\\":\\\"three\\\"}" }, .{ "write_file", "{\\\"path\\\":\\\"/tmp/../etc/x\\\",\\\"content\\\":\\\"x\\\"}" }, .{ "run_command", "{\\\"command\\\":\\\"bash /tmp/t/x.sh\\\"}" } }),
        says("ok"),
    });
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.undo_dir});
    g.k.tmp = try std.fmt.allocPrint(a, "{s}/tmp", .{g.undo_dir});
    g.answers = &.{"y"}; // Manual: for the command alone
    try g.c.send("go");
    try testing.expectEqual(@as(usize, 0), g.answers.len);
    try has(g.s.seen.items[1], "Created /tmp/t/x.sh, 1 line.");
    try has(g.s.seen.items[1], "Wrote /tmp/t/x.sh, 1 line.");
    const last = g.s.seen.items[2];
    try has(last, "Changed /tmp/t/x.sh at line 1.");
    try has(last, "outside the project, or not allowed");
    try has(last, "three\\n[exit 0]");
}

test "coder: what a command took away for good is named, to the model and to the user" {
    if (@import("../../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    @import("../../../agent_tools/undo/undo_copies.zig").no_clones = true;
    defer @import("../../../agent_tools/undo/undo_copies.zig").no_clones = false;
    var g: Rig = undefined;
    const one = "{\\\"command\\\":\\\"eval 'rm video.mp4 small.txt; : > film.mp4'\\\"}";
    try g.init(&.{ comptime calls(&.{.{ "run_command", one }}), says("ok") });
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.mode = .auto;
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.undo_dir});
    g.k.tmp = try std.fmt.allocPrint(a, "{s}/tmp", .{g.undo_dir});
    for ([_]struct { []const u8, u64 }{ .{ "video.mp4", 17 << 20 }, .{ "film.mp4", 17 << 20 }, .{ "small.txt", 5 } }) |x| {
        const f = try g.tmp.dir.createFile(io, x[0], .{});
        defer f.close(io);
        try f.setLength(io, x[1]);
    }
    try g.c.send("go");
    const got = g.s.seen.items[1];
    errdefer std.debug.print("{s}\n", .{got[got.len -| 1500..]});
    try has(got, "deleted files that were here before you: small.txt, video.mp4.");
    try has(got, "copies of small.txt are in /tmp/deleted. Either way");
    try has(got, "Nothing has a copy of video.mp4, not even /undo: gone for good.");
    try has(got, "This changed film.mp4, and nothing has a copy of what was in there before");
    try testing.expect(std.mem.indexOf(u8, got, "git restore") == null); // there is no repository
    try has(g.out.written(), "Gone for good, /undo has no copy: video.mp4, film.mp4");
}

test "coder: a command meant for the background gives the turn back, and its end comes with a later result" {
    if (@import("../../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    const one = "{\\\"command\\\":\\\"echo first; sleep 3; echo late; exit 5\\\",\\\"background\\\":true}";
    try g.init(&.{ comptime calls(&.{.{ "run_command", one }}), comptime calls(&.{.{ "background", "{\\\"job\\\":1}" }}), comptime calls(&.{.{ "background", "{\\\"job\\\":2}" }}), says("ok") });
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.mode = .auto;
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.undo_dir});
    g.k.tmp = try std.fmt.allocPrint(a, "{s}/tmp", .{g.undo_dir});
    var jobs: @import("../../../agent_tools/shell/jobs.zig").Jobs = .{ .gpa = testing.allocator, .io = io };
    g.k.jobs = &jobs;
    try g.c.send("go");
    try has(g.s.seen.items[1], "It runs in the background as job 1.");
    try has(g.s.seen.items[2], "first\\nlate\\n[exit 5 after ");
    try has(g.s.seen.items[3], "there is no job 2");
}

test "coder: a job of the chat before /clear is nothing to the new chat's model; /undo brings back both" {
    if (@import("../../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    const one = "{\\\"command\\\":\\\"(seq 1 50; sleep 3) | tail -2\\\",\\\"background\\\":true}";
    try g.init(&.{ comptime calls(&.{.{ "run_command", one }}), says("it runs"), comptime calls(&.{.{ "read_file", "{\\\"path\\\":\\\"a.txt\\\"}" }}), says("read") });
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.mode = .auto;
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.undo_dir});
    g.k.tmp = try std.fmt.allocPrint(a, "{s}/tmp", .{g.undo_dir});
    var jobs: @import("../../../agent_tools/shell/jobs.zig").Jobs = .{ .gpa = testing.allocator, .io = io };
    g.k.jobs = &jobs;
    try g.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    try g.c.send("count");
    try testing.expect(try g.c.line("/clear"));
    while (jobs.running() > 0) std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    try testing.expect(jobs.news() == null and jobs.stray().?.id == 1); // (the user hears of it: loop.zig)
    try g.c.send("read a.txt");
    try testing.expect(std.mem.indexOf(u8, g.s.seen.items[3], "Job 1") == null);
    try testing.expect(try g.c.line("/undo") and try g.c.line("/undo"));
    const news = try g.k.news(a);
    try has(news, "[Job 1 ended, exit 0 after ");
    // its pipe shows two lines: where all of them are is said as when it went to the background
    const at = std.mem.indexOf(u8, news, "read_file /tmp/").? + "read_file ".len;
    const name = news[at .. at + std.mem.indexOf(u8, news[at..], ". ").?];
    try has(g.c.convo.msgs.items[2].content, name);
    const all = try std.Io.Dir.cwd().readFileAlloc(io, try std.mem.concat(a, u8, &.{ g.k.tmp.?, name["/tmp".len..] }), a, .limited(1 << 20));
    try testing.expect(std.mem.startsWith(u8, all, "1\n2\n"));
}

test "coder: a command is waited for two minutes at most, however long the model would wait" {
    if (@import("../../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{ comptime calls(&.{.{ "run_command", "{\\\"command\\\":\\\"echo begun; sleep 30\\\",\\\"timeout\\\":900}" }}), says("ok") });
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.mode = .auto;
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.undo_dir});
    g.k.tmp = try std.fmt.allocPrint(a, "{s}/tmp", .{g.undo_dir});
    var jobs: @import("../../../agent_tools/shell/jobs.zig").Jobs = .{ .gpa = testing.allocator, .io = io };
    g.k.jobs = &jobs;
    try testing.expectEqual(@as(usize, 120), g.k.waits_s);
    g.k.waits_s = 1;
    try g.c.send("go");
    try has(g.s.seen.items[1], "It is still running and goes on in the background as job 1.");
}

test "coder: a loop in the background is named short, never sleep, and its command only on expand" {
    if (@import("../../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    const one = "{\\\"command\\\":\\\"for i in 1 2 3; do sleep 3; echo tick; done\\\",\\\"background\\\":true}";
    try g.init(&.{ comptime calls(&.{.{ "run_command", one }}), says("ok") });
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.mode = .auto;
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.undo_dir});
    g.k.tmp = try std.fmt.allocPrint(a, "{s}/tmp", .{g.undo_dir});
    var jobs: @import("../../../agent_tools/shell/jobs.zig").Jobs = .{ .gpa = testing.allocator, .io = io };
    g.k.jobs = &jobs;
    try g.c.send("go");
    const j = jobs.get(1).?;
    try testing.expectEqualStrings("tick", j.name); // the same name in the row, the waiting line and the step
    try testing.expect(std.mem.indexOf(u8, j.o.command, "for i in 1 2 3") != null); // kept for the view that opens it
    try has(g.out.written(), "Started 1 job");
    try testing.expect(std.mem.indexOf(u8, g.out.written(), "for i in") == null);
    try g.c.disp.expandLast();
    try has(g.out.written(), "for i in 1 2 3; do sleep 3; echo tick; done");
}

test "coder: waiting for a job is bounded as a command is, however long the model asks" {
    var g: Rig = undefined; // (on the whole machine: no sandbox to wait for)
    try g.init(&.{ comptime calls(&.{ .{ "run_command", "{\\\"command\\\":\\\"sleep 30\\\",\\\"background\\\":true}" }, .{ "background", "{\\\"job\\\":1,\\\"timeout\\\":900}" } }), says("ok") });
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.whole = true;
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.undo_dir});
    g.k.tmp = try std.fmt.allocPrint(a, "{s}/tmp", .{g.undo_dir});
    var jobs: @import("../../../agent_tools/shell/jobs.zig").Jobs = .{ .gpa = testing.allocator, .io = io };
    g.k.jobs = &jobs;
    g.k.waits_s = 1;
    const t0 = std.Io.Clock.awake.now(io).nanoseconds;
    try g.c.send("go");
    try testing.expect(std.Io.Clock.awake.now(io).nanoseconds - t0 < 20 * std.time.ns_per_s);
    try has(g.s.seen.items[1], "Job 1 has been running,");
    try testing.expect(std.mem.indexOf(u8, g.out.written(), "Waiting for job") == null and std.mem.indexOf(u8, g.out.written(), "Job 1 is still running") == null);
    try testing.expectEqualStrings("Waiting 30 s", jobs.get(1).?.name);
}

test "coder: on the whole machine a command is waited for as long as in a project, then goes to the background" {
    var g: Rig = undefined;
    try g.init(&.{ comptime calls(&.{.{ "run_command", "{\\\"command\\\":\\\"sleep 30\\\",\\\"timeout\\\":900}" }}), says("ok") });
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.whole = true;
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.undo_dir});
    g.k.tmp = try std.fmt.allocPrint(a, "{s}/tmp", .{g.undo_dir});
    var jobs: @import("../../../agent_tools/shell/jobs.zig").Jobs = .{ .gpa = testing.allocator, .io = io };
    g.k.jobs = &jobs;
    g.k.waits_s = 1;
    const t0 = std.Io.Clock.awake.now(io).nanoseconds;
    try g.c.send("go");
    try testing.expect(std.Io.Clock.awake.now(io).nanoseconds - t0 < 20 * std.time.ns_per_s);
    try has(g.s.seen.items[1], "It is still running and goes on in the background as job 1.");
    try testing.expectEqualStrings("Waiting 30 s", jobs.get(1).?.name);
}

test "coder: how a command ended: nothing printed is said, a search without a hit is no failure, a test that failed is" {
    if (@import("../../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    const T = struct { []const u8, []const u8, []const u8, []const u8 }; // the command, its end, its room to think after a change, how it stands
    const all = [_]T{
        .{ "true", "\"[exit 0, and it printed nothing]\"", "1024", "Ran 1 command\n" },
        .{ "echo ===; grep x made", "===\\n[exit 1]", "1024", "Ran 1 command\n" },
        .{ "grep x made", "\"[exit 1: no match]\"", "1024", "Ran 1 command\n" },
        .{ "(echo a; echo b; exit 2) | tail -1", "[It failed, so all of it is here and not only the last 1 lines.]\\na\\nb\\n[exit 2]", "4096", "Ran 1 command, read 1 file, 1 failed\n" },
    };
    try g.init(&.{
        comptime calls(&.{.{ "write_file", "{\\\"path\\\":\\\"made\\\",\\\"content\\\":\\\"y\\\"}" }}),
        comptime calls(&.{.{ "run_command", "{\\\"command\\\":\\\"" ++ all[0][0] ++ "\\\"}" }}),
        comptime calls(&.{.{ "run_command", "{\\\"command\\\":\\\"" ++ all[1][0] ++ "\\\"}" }}),
        comptime calls(&.{.{ "run_command", "{\\\"command\\\":\\\"" ++ all[2][0] ++ "\\\"}" }}),
        // the one that failed is not the last of its reply
        comptime calls(&.{ .{ "run_command", "{\\\"command\\\":\\\"" ++ all[3][0] ++ "\\\"}" }, .{ "read_file", "{\\\"path\\\":\\\"made\\\"}" } }),
        says("ok"),
    });
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.mode = .auto;
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.undo_dir});
    g.k.tmp = try std.fmt.allocPrint(a, "{s}/tmp", .{g.undo_dir});
    g.c.convo.think = .auto;
    try g.c.send("go");
    for (all, 2..) |t, i| {
        errdefer std.debug.print("{s}\n", .{t[0]});
        try has(g.s.seen.items[i], t[1]);
        try has(g.s.seen.items[i], try std.fmt.allocPrint(a, "\"thinking_budget\": {s}", .{t[2]}));
        try has(g.out.written(), t[3]);
    }
}

test "coder: outside the sandbox a command has the user's own environment, and is asked for each time" {
    if (@import("../../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    const cmd = "{\\\"command\\\":\\\"echo at=$PATH; echo $TERM; sleep 60 & exit 3\\\",\\\"outside\\\":true}";
    const in = "{\\\"command\\\":\\\"echo in=$HOME\\\"}";
    try g.init(&.{ comptime calls(&.{ .{ "run_command", in }, .{ "run_command", cmd }, .{ "run_command", cmd } }), says("ok"), comptime calls(&.{.{ "run_command", cmd }}), says("no") });
    defer g.deinit();
    g.k.cache = try std.fmt.allocPrint(g.ar.allocator(), "{s}/cache", .{g.k.project.root});
    g.answers = &.{ "always", "y", "n" };
    const t0 = std.Io.Clock.awake.now(io).nanoseconds;
    try g.c.send("go");
    try testing.expectEqual(@as(usize, 0), g.answers.len); // "always" was for the sandbox
    const path = std.mem.span(std.c.getenv("PATH").?); // (HOME is not the real one there in a test: shell.zig, ofTest)
    try has(g.s.seen.items[1], "in=/zn-home");
    try has(g.s.seen.items[1], try std.fmt.allocPrint(g.ar.allocator(), "at={s}\\ndumb\\n", .{path}));
    try has(g.s.seen.items[1], "[exit 3]");
    try has(g.s.seen.items[1], "The user said no to this command.");
    try has(g.out.written(), "With your logins:\n  echo at=");
    try testing.expect(std.Io.Clock.awake.now(io).nanoseconds - t0 < 20 * std.time.ns_per_s); // not for the sleep
}

test "coder: a sandboxed command that writes to ~ is told that this is not the user's home" {
    if (@import("../../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined; // (in the sandbox, whose home is a folder of this test)
    try g.init(&.{ comptime calls(&.{ .{ "run_command", "{\\\"command\\\":\\\"echo x > ~/made.txt && echo ok\\\"}" }, .{ "run_command", "{\\\"command\\\":\\\"echo y > here.txt\\\"}" } }), says("done") });
    defer g.deinit();
    g.answers = &.{ "y", "y" }; // (in Manual: in auto mode it would run in the user's own home by itself)
    g.k.home = "/nonexistent/home-of-a-test";
    g.k.cache = try std.fmt.allocPrint(g.ar.allocator(), "{s}/cache", .{g.k.project.root});
    try g.c.send("go");
    const last = g.s.seen.items[1];
    try has(last, "That went to a home of its own, not to the user's: ~/made.txt. Run it again with outside.");
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, last, "a home of its own"));
}

test "coder: a command is one line, whatever it said; Ctrl+O has all of it" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    if (@import("../../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{ comptime calls(&.{.{ "run_command", "{\\\"command\\\":\\\"seq 101 140\\\"}" }}), says("ok") });
    defer g.deinit();
    const a = g.ar.allocator();
    g.k.mode = .auto;
    g.k.cache = try std.fs.path.join(a, &.{ g.k.project.root, "cache" });
    try g.c.send("go");
    try has(g.out.written(), "Ran 1 command\n\nok");
    try testing.expect(std.mem.indexOf(u8, g.out.written(), "120") == null);
    try g.c.disp.expandLast();
    try has(g.out.written(), "    120\n");
}

test "coder: a command that was refused says that it did not run" {
    var g: Rig = undefined;
    try g.init(&.{ calls(&.{.{ "run_command", "{\\\"command\\\":\\\"rm a.txt\\\"}" }}), says("I left it.") });
    defer g.deinit();
    g.k.mode = .manual;
    g.k.cache = ""; // (it is never started)
    g.answers = &.{"n"};
    try g.c.send("clean up");
    try has(g.s.seen.items[1], "The user said no to this command");
    try has(g.out.written(), "Run rm a.txt");
    try has(g.out.written(), "1 command not run");
}

test "coder: while a job works in the project, what only reads there runs beside it, not outside" {
    if (@import("../../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    const cat = "{\\\"command\\\":\\\"cat a.txt\\\",\\\"outside\\\":true}";
    try g.init(&.{
        comptime calls(&.{.{ "run_command", cat }}),
        comptime calls(&.{.{ "run_command", "{\\\"command\\\":\\\"sleep 60\\\",\\\"background\\\":true}" }}),
        comptime calls(&.{ .{ "run_command", cat }, .{ "run_command", "{\\\"command\\\":\\\"gh pr list; cat a.txt\\\",\\\"outside\\\":true}" } }),
        says("ok"),
    });
    defer g.deinit();
    const a = g.ar.allocator();
    try g.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "AAA\n" });
    g.k.mode = .auto;
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.undo_dir});
    g.k.tmp = try std.fmt.allocPrint(a, "{s}/tmp", .{g.undo_dir});
    var jobs: @import("../../../agent_tools/shell/jobs.zig").Jobs = .{ .gpa = testing.allocator, .io = io };
    g.k.jobs = &jobs;
    try g.c.send("go");
    const last = g.s.seen.items[3];
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, last, "AAA\\n[exit 0]"));
    try has(last, "A job is still running in the project");
}

test "coder: what a command deletes once it is in the background comes back with /undo, and what others changed meanwhile stays theirs" {
    if (@import("../../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{
        comptime calls(&.{.{ "run_command", "{\\\"command\\\":\\\"sleep 4; rm -rf src\\\",\\\"background\\\":true}" }}),
        comptime calls(&.{ .{ "run_command", "{\\\"command\\\":\\\"echo mine > b.txt\\\"}" }, .{ "background", "{\\\"job\\\":1}" } }),
        says("ok"),
    });
    defer g.deinit();
    const a = g.ar.allocator();
    try g.tmp.dir.createDirPath(io, "src");
    for ([_][]const u8{ "src/a.txt", "b.txt" }) |f| try g.tmp.dir.writeFile(io, .{ .sub_path = f, .data = "work\n" });
    g.k.mode = .auto;
    g.k.user = true;
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.undo_dir});
    g.k.tmp = try std.fmt.allocPrint(a, "{s}/tmp", .{g.undo_dir});
    var jobs: @import("../../../agent_tools/shell/jobs.zig").Jobs = .{ .gpa = testing.allocator, .io = io };
    g.k.jobs = &jobs;
    try g.c.send("go");
    try testing.expectError(error.FileNotFound, g.tmp.dir.access(io, "src/a.txt", .{}));
    var n: usize = 0;
    for (g.k.project.undo.steps.items) |s| for (s.changes) |x| {
        n += @intFromBool(std.mem.eql(u8, x.path, "b.txt"));
    };
    try testing.expectEqual(@as(usize, 1), n);
    _ = try g.k.project.takeBack(a, 0);
    for ([_][]const u8{ "src/a.txt", "b.txt" }) |f| try testing.expectEqualStrings("work\n", try g.file(f));
}

test "hooks chat: the server's own calls are asked about, before and after" {
    if (win) return error.SkipZigTest; // (hooks do not run there)
    const ev = "event: zinc\ndata: {\"type\":";
    const ok = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    var g: Rig = undefined;
    try g.init(&.{ ev ++ "\"tool_hook\",\"id\":\"h1\",\"call\":\"a\",\"name\":\"web_search\",\"args\":{\"query\":\"q\"},\"stage\":\"before\",\"conversation\":\"c\"}\n\n" ++
        ev ++ "\"tool_end\",\"id\":\"a\",\"name\":\"web_search\",\"ok\":false,\"summary\":\"Stopped by a hook\",\"preview\":\"not that\"}\n\n" ++
        ev ++ "\"tool_hook\",\"id\":\"h2\",\"call\":\"b\",\"name\":\"fetch_url\",\"args\":{\"url\":\"https://a.example/\"},\"stage\":\"after\",\"ok\":true,\"text\":\"page\",\"conversation\":\"c\"}\n\n" ++
        comptime says("done"), ok, ok });
    defer g.deinit();
    var h: @import("../extensions/hooks.zig").Hooks = .{ .root = g.k.project.root, .dir = g.undo_dir, .all = &.{
        .{ .event = .PreToolUse, .matcher = "WebSearch", .command = "echo not that >&2; exit 2" },
        .{ .event = .PostToolUse, .matcher = "WebFetch", .command = "echo '{\"hookSpecificOutput\":{\"additionalContext\":\"seen\"}}'" },
    } };
    g.k.hooks = &h;
    const Lines_ = struct {
        all: std.ArrayList(u8) = .empty,
        fn put(_: *anyopaque, _: []const u8) anyerror!void {}
        fn never(_: *anyopaque) bool {
            return false;
        }
        fn step(ctx: *anyopaque, _: []const u8, sum: []const u8, show: []const u8, _: bool, _: i64) anyerror!void {
            const l: *@This() = @ptrCast(@alignCast(ctx));
            try l.all.print(testing.allocator, "{s} | {s}\n", .{ sum, show });
        }
    };
    var l: Lines_ = .{};
    defer l.all.deinit(testing.allocator);
    g.c.to = .{ .ctx = &l, .thinking = Lines_.put, .text = Lines_.put, .stop = Lines_.never, .tool = Lines_.step };
    try g.c.send("go");
    try has(g.s.seen.items[0], "\"zinc_hooks\":[\"before\",\"after\"]");
    try has(g.s.seen.items[1], "\"id\":\"h1\",\"decision\":\"deny\"");
    try has(g.s.seen.items[1], "a hook of the user's stopped it: not that");
    try has(g.s.seen.items[2], "\"id\":\"h2\",\"decision\":\"allow\"");
    try has(g.s.seen.items[2], "[A hook of the user's says: seen]");
    try has(l.all.items, "A hook stopped WebSearch | not that"); // the step's line, as for the terminal's own tools
}

test "hooks chat: before a compaction one says no, or adds what to keep" {
    if (win) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{ says("fine"), says("Done: everything that was asked. Left: nothing at all."), says("unused") });
    defer g.deinit();
    const shorten = @import("../saved_chats/shorten.zig");
    try g.c.send("go");
    g.c.hooks = .{ .root = g.k.project.root, .dir = g.undo_dir, .all = &.{.{ .event = .PreCompact, .matcher = "manual", .command = "echo not now >&2; exit 2" }} };
    try testing.expectError(error.ReplyFailed, shorten.run(&g.c, "", null, true));
    try testing.expectEqual(@as(usize, 1), g.s.seen.items.len); // no summary was asked for
    try has(g.out.written(), "A hook stopped the shortening: not now");
    g.c.hooks.all = &.{.{ .event = .PreCompact, .command = "grep -q '\"trigger\":\"manual\"' && echo keep the names" }};
    try shorten.run(&g.c, "the paths", null, true);
    try has(g.s.seen.items[1], "Above all keep: the paths\\nkeep the names");
}

test "hooks chat: two subagents' hooks run at the same time, and neither touches the other's wait" {
    if (win) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{});
    defer g.deinit();
    // each waits for the other's mark, so they overlap or the test says no
    var h: @import("../extensions/hooks.zig").Hooks = .{ .root = g.k.project.root, .dir = g.undo_dir, .all = &.{.{ .event = .PreToolUse, .command = "touch mark.$$; i=0; while [ $(ls mark.* | wc -l) -lt 2 ]; do i=$((i+1)); [ $i -gt 200 ] && exit 2; sleep 0.05; done; echo '{\"hookSpecificOutput\":{\"permissionDecision\":\"ask\",\"permissionDecisionReason\":\"sure?\"}}'" }} };
    g.k.hooks = &h;
    const One = struct {
        k: *coder.Coder,
        ok: bool = false,
        fn run(o: *@This()) void {
            var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
            defer ar.deinit();
            var x: convo.Call = .{ .id = "1", .name = "web_search", .args = "{\"query\":\"q\"}" };
            const no = o.k.beforeTheirs(ar.allocator(), &x, .{ .ctx = o, .thinking = put, .text = put, .stop = never, .approve = yes }) catch return;
            o.ok = no == null;
        }
        fn put(_: *anyopaque, _: []const u8) anyerror!void {}
        fn never(_: *anyopaque) bool {
            return false;
        }
        fn yes(_: *anyopaque, _: []const u8, _: []const u8, _: []const u8) anyerror![]const u8 {
            io.sleep(.fromMilliseconds(20), .awake) catch {};
            return "allow";
        }
    };
    var two = [_]One{ .{ .k = &g.k }, .{ .k = &g.k } };
    g.k.waited = 7;
    const t = try std.Thread.spawn(.{}, One.run, .{&two[0]});
    two[1].run();
    t.join();
    try testing.expect(two[0].ok and two[1].ok);
    try testing.expectEqual(@as(i96, 7), g.k.waited);
}

test "hooks chat: Esc while a hook runs hangs up and answers nothing" {
    if (win) return error.SkipZigTest;
    var g: Rig = undefined;
    try g.init(&.{"event: zinc\ndata: {\"type\":\"tool_hook\",\"id\":\"h1\",\"call\":\"a\",\"name\":\"web_search\",\"args\":{\"query\":\"q\"},\"stage\":\"before\",\"conversation\":\"c\"}\n\n"});
    defer g.deinit();
    var h: @import("../extensions/hooks.zig").Hooks = .{ .root = g.k.project.root, .dir = g.undo_dir, .all = &.{.{ .event = .PreToolUse, .command = "touch esc; sleep 30" }} };
    g.k.hooks = &h;
    const Esc = struct {
        dir: std.Io.Dir,
        fn put(_: *anyopaque, _: []const u8) anyerror!void {}
        fn stop(ctx: *anyopaque) bool { // pressed once the hook is at work
            const e: *@This() = @ptrCast(@alignCast(ctx));
            e.dir.access(io, "esc", .{}) catch return false;
            return true;
        }
    };
    var e: Esc = .{ .dir = g.tmp.dir };
    var rep = try g.r.reply(&g.c.convo, .{ .ctx = &e, .thinking = Esc.put, .text = Esc.put, .stop = Esc.stop });
    defer rep.deinit(testing.allocator);
    try testing.expect(rep.stats.interrupted);
    try testing.expectEqual(@as(usize, 1), g.s.seen.items.len);
}

test "ZINC_SCREEN: run_command gets screen and keys, and the list is still JSON" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const with = coder.toolsJson(.{ .run = true, .screen = true });
    _ = try std.json.parseFromSliceLeaky(std.json.Value, ar.allocator(), with, .{});
    if (@import("builtin").os.tag == .windows) return;
    for ([_][]const u8{ "\"screen\":{", "\"keys\":{" }) |p| {
        try testing.expect(std.mem.indexOf(u8, with, p) != null);
        try testing.expect(std.mem.indexOf(u8, coder.toolsJson(.{ .run = true }), p) == null);
    }
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

test "coder: with ZINC_SCREEN a command's screen is its result" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    if (@import("../../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    if (libc.getenv("ZINC_SCREEN") != null) return error.SkipZigTest; // the caller's own stays
    _ = setenv("ZINC_SCREEN", "1", 1);
    defer _ = unsetenv("ZINC_SCREEN");
    var g: Rig = undefined;
    const cmd = "{\\\"command\\\":\\\"echo ready; read -r name; echo hello $name\\\",\\\"screen\\\":\\\"40x6\\\",\\\"keys\\\":\\\"Ada enter\\\"}";
    try g.init(&.{ comptime calls(&.{.{ "run_command", cmd }}), says("ok") });
    defer g.deinit();
    g.k.mode = .auto;
    g.k.cache = try std.fmt.allocPrint(g.ar.allocator(), "{s}/cache", .{g.undo_dir});
    try g.c.send("go");
    try has(g.s.seen.items[1], "1|ready\\n 2|Ada\\n 3|hello Ada\\n[exit 0]");
}
