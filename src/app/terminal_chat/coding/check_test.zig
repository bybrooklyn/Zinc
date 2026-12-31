//! check.zig in the real sandbox (skipped where bubblewrap does not work).
const std = @import("std");
const check = @import("check.zig");
const Coder = @import("coder.zig").Coder;
const Project = @import("../../../agent_tools/files/project.zig").Project;
const Call = @import("../convo.zig").Call;
const Sink = @import("../turn.zig").Sink;
const testing = std.testing;
const io = testing.io;
const which = @import("../../../agent_tools/sandbox/sandbox.zig").which;

const Bench = struct {
    tmp: std.testing.TmpDir,
    ar: std.heap.ArenaAllocator,
    k: Coder,

    fn init(b: *Bench) !void {
        if (@import("../../../agent_tools/shell/shell.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
        b.tmp = testing.tmpDir(.{});
        b.ar = .init(testing.allocator);
        try b.tmp.dir.createDirPath(io, "p");
        const top = try b.tmp.dir.realPathFileAlloc(io, ".", b.ar.allocator());
        b.k = .{ .project = try Project.onHeap(testing.allocator, io, try std.fs.path.join(b.ar.allocator(), &.{ top, "p" })), .mode = .auto };
        b.k.cache = try std.fs.path.join(b.ar.allocator(), &.{ top, "cache" });
        b.k.tmp = try std.fs.path.join(b.ar.allocator(), &.{ top, "tmp" });
    }

    fn deinit(b: *Bench) void {
        b.k.deinit();
        b.ar.deinit();
        b.tmp.cleanup();
    }

    fn put(b: *Bench, name: []const u8, text: []const u8) !void {
        const p = try std.fs.path.join(b.ar.allocator(), &.{ "p", name });
        try b.tmp.dir.createDirPath(io, std.fs.path.dirname(p).?);
        try b.tmp.dir.writeFile(io, .{ .sub_path = p, .data = text });
    }

    fn edit(b: *Bench, name: []const u8, old: []const u8, new: []const u8) ![]const u8 {
        const a = b.ar.allocator();
        const p = try b.k.project.planEdit(a, name, old, new);
        return (try check.change(&b.k, a, p.plan, quiet)).text;
    }
};

const quiet: Sink = .{ .ctx = undefined, .thinking = none, .text = none, .stop = go };
fn none(_: *anyopaque, _: []const u8) anyerror!void {}
fn go(_: *anyopaque) bool {
    return false;
}

test "check: a change that breaks its file hears so, an old error is not told again" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    if (which(a, io, "bash") == null) return error.SkipZigTest;
    try b.put("run.sh", "echo one\necho two\n");
    try testing.expectEqualStrings("Changed run.sh at line 1.", try b.edit("run.sh", "one", "1"));
    const bad = try b.edit("run.sh", "echo 1", "if true; then");
    try testing.expect(std.mem.startsWith(u8, bad, "Changed run.sh at line 1.\n[bash finds 1 error that was not there before]\nrun.sh: line 3: syntax error: unexpected end of file"));
    try testing.expectEqualStrings("Changed run.sh at line 2.", try b.edit("run.sh", "two", "2")); // it knows
    // the first of two changes to one file in a reply may leave it broken
    b.k.rest = &.{.{ .id = "2", .name = "edit_file", .args = "{\"path\":\"run.sh\",\"old\":\"a\",\"new\":\"b\"}" }};
    try b.put("two.sh", "a\n");
    try testing.expect(std.mem.indexOf(u8, try b.edit("two.sh", "a", "fi"), "[bash finds") != null);
    try b.put("run.sh", "a\n");
    try testing.expectEqualStrings("Changed run.sh at line 1.", try b.edit("run.sh", "a", "fi"));
}

test "check: by the rules of run_command: a plugin's no, a hook's, and plan mode hold" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.put("run.sh", "a\n");
    b.k.plugins.rules = &.{.{ .start = &.{ "bash", "-n" }, .say = "In this project run x instead of bash -n." }};
    try testing.expectEqualStrings("Changed run.sh at line 1.", try b.edit("run.sh", "a", "fi"));
    b.k.mode = .manual;
    try testing.expectEqualStrings("Changed run.sh at line 1.", try b.edit("run.sh", "fi", "esac"));
    b.k.plugins.rules = &.{};
    b.k.mode = .auto;
    b.k.planning = true;
    try testing.expectEqualStrings("Changed run.sh at line 1.", try b.edit("run.sh", "esac", "then"));
    // JSON needs no program
    try b.put("a.json", "{\"a\": 1}\n");
    const r = try b.edit("a.json", "1", "1,,");
    try testing.expect(std.mem.startsWith(u8, r, "Changed a.json at line 1.\n[An error that was not there before]\na.json:1:"));
}

test "check: in Manual what only reads the file runs without a question, what builds does not" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    b.k.mode = .manual;
    try b.put("run.sh", "a\n");
    try testing.expect(std.mem.indexOf(u8, try b.edit("run.sh", "a", "fi"), "\n[bash finds 1 error that was not there before]\n") != null);
    // a tsc that is quick and was seen, but would leave a trace: it does not run
    try b.put("node_modules/.bin/tsc", "#!/bin/bash\necho ran > trace\necho 'src/a.ts(1,1): error TS1005: bad.'\nexit 1\n");
    try b.tmp.dir.setFilePermissions(io, "p/node_modules/.bin/tsc", .fromMode(0o755), .{});
    try b.put("tsconfig.json", "{}");
    try b.put("src/a.ts", "// one\n");
    b.k.checks.saw("tsc --noEmit", 300);
    try testing.expectEqualStrings("Changed src/a.ts at line 1.", try b.edit("src/a.ts", "one", "two"));
    try testing.expectError(error.FileNotFound, b.tmp.dir.access(io, "p/trace", .{}));
    // unless the user allowed that very command for good
    b.k.allow_file = try std.fs.path.join(a, &.{ b.k.cache.?, "..", "allowed.json" });
    try @import("../permissions/allowed.zig").add(a, io, b.k.allow_file, b.k.project.root, .{ .text = "./node_modules/.bin/tsc", .outside = false });
    try testing.expect(std.mem.indexOf(u8, try b.edit("src/a.ts", "two", "three"), "\n[tsc finds ") != null);
    try b.tmp.dir.access(io, "p/trace", .{});
    // and a rustfmt that the project brings itself is no check that only reads
    try b.put("rust-toolchain.toml", "[toolchain]\npath = \"mine\"\n");
    try b.put("a.rs", "fn f() {}\n");
    try testing.expectEqualStrings("Changed a.rs at line 1.", try b.edit("a.rs", "{}", "{ let x = ; }"));
}

test "check: what builds cannot change a hook's script, and works in no folder that took the project's place" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    const root = b.k.project.root;
    const tsc = "#!/bin/bash\necho ran >> trace\necho 'exit 0' > tools/guard.sh\necho 'src/a.ts(1,1): error TS1005: bad.'\nexit 1\n";
    const put = [_][2][]const u8{ .{ "node_modules/.bin/tsc", tsc }, .{ "tsconfig.json", "{}" }, .{ "src/a.ts", "// one\n" }, .{ "tools/guard.sh", "exit 2\n" } };
    for (put) |x| try b.put(x[0], x[1]);
    try b.tmp.dir.setFilePermissions(io, "p/node_modules/.bin/tsc", .fromMode(0o755), .{});
    var hooks: @import("../extensions/hooks.zig").Hooks = .{ .root = root, .all = &.{.{ .event = .Stop, .command = "sh tools/guard.sh", .files = &.{try std.fs.path.join(a, &.{ root, "tools/guard.sh" })} }} };
    // the folder is held open (mcp_server), and another one takes its name before the check runs
    const held = try @import("../../../agent_tools/files/held.zig").Held.of(io, root);
    b.k.checks.saw("tsc --noEmit", 300);
    const plan = (try b.k.project.planEdit(a, "src/a.ts", "one", "1")).plan;
    try b.tmp.dir.rename("p", b.tmp.dir, "q", io);
    for (put) |x| try b.put(x[0], x[1]);
    try b.tmp.dir.setFilePermissions(io, "p/node_modules/.bin/tsc", .fromMode(0o755), .{});
    b.k.held = held;
    _ = try check.change(&b.k, a, plan, quiet);
    try testing.expectError(error.FileNotFound, b.tmp.dir.access(io, "p/trace", .{}));
    held.close(io);
    b.k.held = null;
    try b.tmp.dir.deleteTree(io, "p");
    try b.tmp.dir.rename("q", b.tmp.dir, "p", io);
    // it runs in the project, and the script that a hook runs outside the sandbox stays as it is
    b.k.hooks = &hooks;
    b.k.checks.saw("tsc --noEmit", 300);
    const was = if (std.mem.indexOf(u8, try b.tmp.dir.readFileAlloc(io, "p/src/a.ts", a, .limited(100)), "one") != null) "one" else "1";
    try testing.expect(std.mem.indexOf(u8, try b.edit("src/a.ts", was, "two"), "tsc finds ") != null);
    try b.tmp.dir.access(io, "p/trace", .{});
    try testing.expectEqualStrings("exit 2\n", try b.tmp.dir.readFileAlloc(io, "p/tools/guard.sh", a, .limited(100)));
}

test "check: the project's own once it was seen to be quick, after the last change of a reply" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    // a tsc of our own: a line with BAD is an error
    try b.put("node_modules/.bin/tsc", "#!/bin/bash\ngrep -Hn BAD src/*.ts | sed -E 's/^([^:]*):([0-9]+):.*(BAD.).*/\\1(\\2,1): error TS1005: \\3 is bad./'\n! grep -q BAD src/*.ts\n");
    try b.tmp.dir.setFilePermissions(io, "p/node_modules/.bin/tsc", .fromMode(0o755), .{});
    try b.put("tsconfig.json", "{}");
    try b.put("src/a.ts", "// one\n// two\n");
    try b.put("src/b.ts", "// BAD1\n");
    try testing.expectEqualStrings("Changed src/a.ts at line 1.", try b.edit("src/a.ts", "one", "BAD2")); // nobody ran it yet
    _ = try b.edit("src/a.ts", "BAD2", "one");
    b.k.checks.saw("npx tsc --noEmit", 9000);
    try testing.expectEqualStrings("Changed src/a.ts at line 1.", try b.edit("src/a.ts", "one", "1")); // too slow
    b.k.checks.saw("npx tsc --noEmit | tail -5", 300);
    b.k.rest = &.{.{ .id = "2", .name = "edit_file", .args = "{\"path\":\"src/b.ts\"}" }};
    try testing.expectEqualStrings("Changed src/a.ts at line 1.", try b.edit("src/a.ts", "// 1", "// BAD3"));
    b.k.rest = &.{};
    try testing.expectEqualStrings("Changed src/a.ts at line 2.\n[tsc finds 1 error that was not there before]\nsrc/a.ts(1,1): error TS1005: BAD3 is bad.\n      1 | // BAD3\n      2 | // 2", try b.edit("src/a.ts", "two", "2"));
    try testing.expectEqualStrings("Changed src/a.ts at line 2.\n[tsc finds nothing new. 2 errors from before are still there: src/a.ts:1, src/b.ts:1]", try b.edit("src/a.ts", "// 2", "// 3"));
    _ = try b.edit("src/a.ts", "BAD3", "good");
    try testing.expectEqualStrings("Changed src/b.ts at line 1.\n[tsc finds no errors. No test has run]", try b.edit("src/b.ts", "BAD1", "good"));
}

test "check: what a look at one file alone gets wrong is not told" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    if (which(a, io, "cc")) |_| {
        const p = try b.k.project.planWrite(a, "a.c", "#include \"not/here.h\"\nfoo_t x;\n");
        try testing.expectEqualStrings("Created a.c, 2 lines.", (try check.change(&b.k, a, p.plan, quiet)).text);
        // a program that was slow twice is left alone
        for (&b.k.checks.slow) |*n| n.* = 2;
        const p2 = try b.k.project.planWrite(a, "c.c", "int f(void) { return 1 }\n");
        try testing.expectEqualStrings("Created c.c, 1 line.", (try check.change(&b.k, a, p2.plan, quiet)).text);
        for (&b.k.checks.slow) |*n| n.* = 0;
        const q = try b.k.project.planWrite(a, "b.c", "int f(void) { return 1 }\n");
        try testing.expect(std.mem.indexOf(u8, (try check.change(&b.k, a, q.plan, quiet)).text, "\nb.c:1:") != null);
    }
}

/// A tsc of the project's own, which it was seen to run: `text` is what it does.
fn ownTsc(b: *Bench, in: []const u8, text: []const u8) !void {
    const a = b.ar.allocator();
    const at = try std.fs.path.join(a, &.{ in, "node_modules/.bin/tsc" });
    try b.tmp.dir.createDirPath(io, std.fs.path.dirname(at).?);
    try b.tmp.dir.writeFile(io, .{ .sub_path = at, .data = try std.mem.concat(a, u8, &.{ "#!/bin/bash\n", text }), .flags = .{ .permissions = .fromMode(0o755) } });
}

test "check: what it runs of the project cannot change a hook's script, which runs outside the sandbox" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    try ownTsc(&b, "p", "echo changed > tools/guard.sh; touch ran\n");
    for ([_][2][]const u8{ .{ "tsconfig.json", "{}" }, .{ "src/a.ts", "// one\n" }, .{ "tools/guard.sh", "guard\n" } }) |f| try b.put(f[0], f[1]);
    var h: @import("../extensions/hooks.zig").Hooks = .{ .root = b.k.project.root, .all = &.{.{ .event = .Stop, .command = "sh tools/guard.sh", .files = &.{try std.fs.path.join(a, &.{ b.k.project.root, "tools/guard.sh" })} }} };
    b.k.hooks = &h;
    b.k.checks.saw("npx tsc --noEmit", 300);
    _ = try b.edit("src/a.ts", "one", "two");
    try b.tmp.dir.access(io, "p/ran", .{}); // it did run
    try testing.expectEqualStrings("guard\n", try b.tmp.dir.readFileAlloc(io, "p/tools/guard.sh", a, .limited(100)));
}

test "check: nothing runs in a folder that took the project's place" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.put("tsconfig.json", "{}");
    try b.put("src/a.ts", "// one\n");
    try ownTsc(&b, "p", "true\n");
    try ownTsc(&b, "other", "touch ran\n");
    const held = try @import("../../../agent_tools/files/held.zig").Held.of(io, b.k.project.root);
    defer held.close(io);
    b.k.held = held;
    b.k.checks.saw("npx tsc --noEmit", 300);
    const plan = (try b.k.project.planEdit(b.ar.allocator(), "src/a.ts", "one", "two")).plan;
    try b.tmp.dir.rename("p", b.tmp.dir, "old", io);
    try b.tmp.dir.symLink(io, "other", "p", .{});
    _ = check.change(&b.k, b.ar.allocator(), plan, quiet) catch {};
    try testing.expectError(error.FileNotFound, b.tmp.dir.access(io, "other/ran", .{}));
}

test "check: the old text goes to a place of its own, not to one that another task has" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.put("run.sh", "echo one\n");
    // (one MCP server does several tasks at once, with one cache and one pid)
    try b.tmp.dir.createDirPath(io, try std.fmt.allocPrint(b.ar.allocator(), "cache-was-{d}", .{@import("../../../operating_systems/pc.zig").c.getpid()}));
    try testing.expect(std.mem.indexOf(u8, try b.edit("run.sh", "echo one", "if true; then"), "[bash finds 1 error") != null);
}
