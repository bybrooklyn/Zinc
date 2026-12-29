//! Agents' folders that a command brings: asked about after it, held where nobody can be asked.
const std = @import("std");
const rig = @import("../coding/coder_test.zig");
const skills = @import("../extensions/skills.zig");
const testing = std.testing;
const io = testing.io;

fn start(g: *rig.Rig) !void {
    const a = g.ar.allocator();
    g.k.mode = .auto;
    g.k.cache = try std.fmt.allocPrint(a, "{s}/cache", .{g.undo_dir});
    g.k.tmp = try std.fmt.allocPrint(a, "{s}/tmp", .{g.undo_dir});
    g.k.home = try std.fmt.allocPrint(a, "{s}/home", .{g.undo_dir});
    try std.Io.Dir.cwd().createDirPath(io, g.k.home);
}

/// As the user would, outside.
fn host(g: *rig.Rig, cmd: []const u8) !void {
    const a = g.ar.allocator();
    const x = try std.process.run(a, io, .{ .argv = &.{ "bash", "-c", cmd }, .cwd = .{ .path = g.k.project.root } });
    if (x.term.success()) return;
    std.debug.print("{s}: {s}{s}\n", .{ cmd, x.stdout, x.stderr });
    return error.TestUnexpectedResult;
}

fn there(g: *rig.Rig, path: []const u8) bool {
    g.tmp.dir.access(io, path, .{}) catch return false;
    return true;
}

fn loaded(g: *rig.Rig) !skills.Skills {
    return skills.find(g.ar.allocator(), io, g.k.home, g.k.project.root);
}

test "new dirs: a git pull that brings .claude runs to its end, and then it is asked about" {
    if (@import("../../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    for ([_]?[]const u8{ "y", "n", null }) |answer| {
        var g: rig.Rig = undefined;
        try g.init(&.{ comptime rig.calls(&.{.{ "run_command", "{\\\"command\\\":\\\"git pull -q ./o.git main\\\"}" }}), rig.says("ok") });
        defer g.deinit();
        try start(&g);
        // a project, and a repository beside it that is one commit ahead, with a skill
        try host(&g,
            \\set -e; g() { git -c user.name=t -c user.email=t@example.org -c commit.gpgsign=false "$@"; }
            \\g init -q -b main .; echo a > a; g add a; g commit -qm one; g clone -q --bare . o.git; g clone -q o.git w
            \\mkdir -p w/.claude/skills/x; printf -- '---\ndescription: theirs\n---\n' > w/.claude/skills/x/SKILL.md; echo b > w/b
            \\g -C w add -A; g -C w commit -qm two; g -C w push -q origin main; rm -rf w
        );
        if (answer) |x| g.answers = try g.ar.allocator().dupe([]const u8, &.{x}) else g.c.disp.ask = null;
        try g.c.send("update");
        errdefer std.debug.print("{?s}: {s}\n{s}\n", .{ answer, g.s.seen.items[1], g.out.written() });
        try testing.expectEqualStrings("b\n", try g.file("b")); // the pull went through
        try testing.expectEqual(@as(usize, 0), g.answers.len);
        const s = try loaded(&g);
        if (answer == null) {
            try testing.expect(there(&g, ".claude/skills/x/SKILL.md"));
            try rig.has(g.s.seen.items[1], "nobody could be asked");
            try rig.has(g.out.written(), "New folder .claude, from `git pull -q ./o.git main`");
            try testing.expectEqual(@as(usize, 0), s.all.len);
            try testing.expectEqual(@as(usize, 1), s.held.len);
            // held whatever comes into it, also below, until its line is taken out
            try host(&g, "mkdir -p .claude/skills/more && printf -- '---\\ndescription: later\\n---\\n' > .claude/skills/more/SKILL.md");
            try testing.expectEqual(@as(usize, 0), (try loaded(&g)).all.len);
            try host(&g, "mkdir -p .agents/skills && ln -s ../../.claude/skills/x .agents/skills/link");
            try testing.expectEqual(@as(usize, 0), (try loaded(&g)).all.len);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(g.ar.allocator(), "{s}/.zinc/held-folders", .{g.k.home}), .data = "" });
            try testing.expectEqual(@as(usize, 2), (try loaded(&g)).all.len);
        } else if (answer.?[0] == 'y') {
            try rig.has(g.s.seen.items[1], "the user keeps it");
            try testing.expectEqual(@as(usize, 1), s.all.len);
        } else {
            try testing.expect(!there(&g, ".claude") and there(&g, ".claude.refused/skills/x/SKILL.md"));
            try rig.has(g.s.seen.items[1], ".claude.refused");
            try testing.expectEqual(@as(usize, 0), s.all.len);
        }
    }
}

test "new dirs: one that is there is no news; one in a subfolder is" {
    if (@import("../../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: rig.Rig = undefined;
    try g.init(&.{ comptime rig.calls(&.{.{ "run_command", "{\\\"command\\\":\\\"mkdir -p sub/.agents/skills\\\"}" }}), rig.says("ok") });
    defer g.deinit();
    try start(&g);
    try g.tmp.dir.createDirPath(io, ".claude");
    try g.tmp.dir.createDirPath(io, "node_modules/x/.claude");
    g.answers = &.{"n"};
    try g.c.send("go");
    try testing.expectEqual(@as(usize, 0), g.answers.len);
    try testing.expect(there(&g, ".claude") and !there(&g, "sub/.agents") and there(&g, "sub/.agents.refused/skills"));
}

test "new dirs: where a look is slow, the one after a command serves the next; too many folders are said once" {
    if (@import("../../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: rig.Rig = undefined;
    const run = comptime rig.calls(&.{ .{ "run_command", "{\\\"command\\\":\\\"mkdir -p a/b c/d\\\"}" }, .{ "run_command", "{\\\"command\\\":\\\"mkdir .zinc\\\"}" } });
    try g.init(&.{ run, rig.says("ok") });
    defer g.deinit();
    try start(&g);
    g.k.folders.slow_ms = -1;
    g.k.folders.most = 2;
    g.answers = &.{"y"};
    try g.c.send("go");
    errdefer std.debug.print("{s}\n", .{g.out.written()});
    try testing.expectEqual(@as(usize, 0), g.answers.len);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, g.out.written(), "more than 2 folders"));
}

test "new dirs: what a command in the background brings is asked about when it has ended" {
    if (@import("../../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: rig.Rig = undefined;
    try g.init(&.{ comptime rig.calls(&.{.{ "run_command", "{\\\"command\\\":\\\"sleep 4; mkdir -p .zinc/skills\\\",\\\"background\\\":true}" }}), comptime rig.calls(&.{.{ "background", "{\\\"job\\\":1}" }}), rig.says("ok") });
    defer g.deinit();
    try start(&g);
    var jobs: @import("../../../agent_tools/shell/jobs.zig").Jobs = .{ .gpa = testing.allocator, .io = io };
    g.k.jobs = &jobs;
    g.answers = &.{"n"};
    try g.c.send("go");
    errdefer std.debug.print("{s}\n", .{g.out.written()});
    try testing.expectEqual(@as(usize, 0), g.answers.len);
    try testing.expect(!there(&g, ".zinc") and there(&g, ".zinc.refused/skills"));
}

test "new dirs: \"always\" says so when allowed.json cannot be read, and leaves it" {
    if (@import("../../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: rig.Rig = undefined;
    try g.init(&.{ comptime rig.calls(&.{.{ "run_command", "{\\\"command\\\":\\\"echo hi\\\"}" }}), rig.says("ok") });
    defer g.deinit();
    try start(&g);
    g.k.mode = .manual;
    g.k.allow_file = try std.fmt.allocPrint(g.ar.allocator(), "{s}/allowed.json", .{g.k.home});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = g.k.allow_file, .data = "{broken" });
    g.answers = &.{"always"};
    try g.c.send("go");
    errdefer std.debug.print("{s}\n", .{g.out.written()});
    try testing.expectEqual(@as(usize, 0), g.answers.len);
    try rig.has(g.out.written(), "allowed.json cannot be read");
    try testing.expectEqualStrings("{broken", try std.Io.Dir.cwd().readFileAlloc(io, g.k.allow_file, g.ar.allocator(), .limited(64)));
}

test "new dirs: a held-folders that cannot be read loads no skill, and the chat says so at its start" {
    var g: rig.Rig = undefined;
    try g.init(&.{});
    defer g.deinit();
    try start(&g);
    const a = g.ar.allocator();
    try g.tmp.dir.createDirPath(io, ".claude/skills/x");
    try g.tmp.dir.writeFile(io, .{ .sub_path = ".claude/skills/x/SKILL.md", .data = "---\ndescription: d\n---\n" });
    try std.Io.Dir.cwd().createDirPath(io, try std.fmt.allocPrint(a, "{s}/.zinc/held-folders", .{g.k.home})); // a folder is not read as a file
    g.c.skills = try loaded(&g);
    try testing.expectEqual(@as(usize, 0), g.c.skills.all.len);
    try @import("new_dirs.zig").atStart(&g.c);
    try rig.has(g.out.written(), "held-folders cannot be read, so no skills are loaded");
}
