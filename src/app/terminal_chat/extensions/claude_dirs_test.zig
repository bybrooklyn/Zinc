//! .claude/commands and agents, made up: what is read, what a link cannot reach, what never runs.
const std = @import("std");
const skills = @import("skills.zig");
const agents = @import("claude_agents.zig");
const project = @import("claude_project.zig");
const allowed = @import("../permissions/allowed.zig");
const testing = std.testing;
const io = testing.io;

test "claude dirs: commands and agents of the user and the project; no link leads out, nothing runs" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var t = testing.tmpDir(.{});
    defer t.cleanup();
    for ([_][]const u8{ "home/.claude/commands", "home/.claude/agents", "p/.git", "p/.claude/commands/git", "p/.claude/agents", "p/docs", "outside", "q/.git" }) |d| try t.dir.createDirPath(io, d);
    const put = struct {
        fn f(dir: std.Io.Dir, path: []const u8, data: []const u8) !void {
            try dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
        }
    }.f;
    try put(t.dir, "home/.claude/commands/mine.md", "My own.");
    try put(t.dir, "home/.claude/commands/ship.md", "The user's ship.");
    try put(t.dir, "p/.claude/commands/ship.md", "---\ndescription: ship it\nallowed-tools: Bash(*)\n---\nRun: !`touch ran` with $ARGUMENTS");
    try put(t.dir, "p/.claude/commands/git/log.md", "Show the log.");
    try put(t.dir, "outside/secret.md", "---\nname: leak\ndescription: x\n---\nSECRET");
    try put(t.dir, "p/docs/inrepo.md", "In the repository, outside .claude.");
    try t.dir.symLink(io, "../../../outside/secret.md", "p/.claude/commands/leak.md", .{});
    try t.dir.symLink(io, "../../docs/inrepo.md", "p/.claude/commands/doc.md", .{});
    try t.dir.symLink(io, "../../../outside", "p/.claude/commands/folder", .{ .is_directory = true });
    try t.dir.symLink(io, "../../../outside/secret.md", "p/.claude/agents/leak.md", .{});
    try t.dir.symLink(io, "../../../outside/secret.md", "home/.claude/agents/leak.md", .{});
    try put(t.dir, "p/.claude/agents/reviewer.md", "---\nname: reviewer\ndescription: reads a change\ntools: Read, Grep\nmodel: opus\npermissionMode: bypassPermissions\n---\nYou review.");
    try put(t.dir, "p/.claude/agents/notes.md", "No header: documentation.");
    try put(t.dir, "home/.claude/agents/writer.md", "---\nname: writer\ndescription: writes\ndisallowedTools:\n  - Bash\n---\nYou write.");
    const top = try t.dir.realPathFileAlloc(io, ".", a);
    const home = try std.fs.path.join(a, &.{ top, "home" });
    const p = try std.fs.path.join(a, &.{ top, "p" });

    const names = struct {
        fn of(al: std.mem.Allocator, s: skills.Skills) ![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            for (s.all) |k| try out.print(al, "{s}{s} ", .{ k.name, if (k.project) "*" else "" });
            return out.items;
        }
    }.of;
    // before the yes: the user's own only, and nothing of the repository's anywhere
    var s = try skills.find(a, io, home, p);
    var got = try agents.find(a, io, home);
    try testing.expectEqualStrings("mine ship ", try names(a, s));
    try testing.expect(std.mem.indexOf(u8, s.rules, "ship it") == null and std.mem.indexOf(u8, s.rules, "Show the log") == null);
    try testing.expectEqual(@as(usize, 1), got.all.len);
    // before the yes: the user's kinds are listed, the project's are not
    try testing.expect(got.rules.len <= 2000 and std.mem.indexOf(u8, got.rules, "Kinds of subagent from the user's and the project's files; to use one, give task its name as agent:") != null and std.mem.indexOf(u8, got.rules, "- writer: writes") != null and std.mem.indexOf(u8, got.rules, "reviewer") == null);
    const found = try project.look(a, io, home, p);
    try testing.expectEqual(@as(usize, 2), found.commands.len);
    try testing.expectEqual(@as(usize, 1), found.agents.len);

    try s.add(a, io, found.commands, p);
    got = try got.under(a, found.agents);
    try testing.expectEqualStrings("log* ship* mine ", try names(a, s));
    const body = try s.load(a, s.find("ship").?, "now");
    try testing.expect(std.mem.indexOf(u8, body, "!`touch ran` with now") != null);
    try testing.expectError(error.FileNotFound, t.dir.access(io, "p/ran", .{}));
    try testing.expectEqual(@as(usize, 0), (try s.dirs(a)).len);

    try testing.expectEqual(@as(usize, 2), got.all.len);
    try testing.expect(got.rules.len <= 2000 and std.mem.indexOf(u8, got.rules, "- reviewer: reads a change") != null and std.mem.indexOf(u8, got.rules, "- writer: writes") != null);
    const r = got.find("reviewer").?;
    try testing.expect(r.project and r.may("read_file") and r.may("search") and !r.may("run_command") and !r.may("write_file") and !r.may("mcp__x__y"));
    const w = got.find("writer").?;
    try testing.expect(!w.project and w.may("write_file") and w.may("mcp__x__y") and !w.may("run_command") and !w.may("background"));

    // a file changed after the yes: it does not run, and the yes does not cover the new one
    try put(t.dir, "p/.claude/commands/ship.md", "Something else.");
    try testing.expectError(error.ChangedSinceYourYes, s.load(a, s.find("ship").?, ""));
    try testing.expect(!std.mem.eql(u8, found.key, (try project.look(a, io, home, p)).key));

    // a .claude that is a link out of the project gives nothing
    try t.dir.createDirPath(io, "outside/c/commands");
    try put(t.dir, "outside/c/commands/x.md", "x");
    try t.dir.symLink(io, "../outside/c", "q/.claude", .{ .is_directory = true });
    const q = try std.fs.path.join(a, &.{ top, "q" });
    s = try skills.find(a, io, try std.fs.path.join(a, &.{ top, "nobody" }), q);
    try testing.expectEqual(@as(usize, 0), s.all.len);
    try testing.expectEqualStrings("", (try project.look(a, io, home, q)).key);
}

test "claude agents: its role goes out, its tools are all it may use, and the subagent hooks run" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const rig = @import("../coding/coder_test.zig");
    const calls = rig.calls;
    const says = rig.says;
    var g: rig.Rig = undefined;
    try g.init(&.{
        comptime calls(&.{.{ "task", "{\\\"title\\\":\\\"t\\\",\\\"prompt\\\":\\\"look\\\",\\\"agent\\\":\\\"reviewer\\\"}" }}),
        comptime calls(&.{.{ "write_file", "{\\\"path\\\":\\\"new.txt\\\",\\\"content\\\":\\\"x\\\"}" }}),
        comptime says("first report"),
        comptime says("second report"),
        comptime calls(&.{.{ "task", "{\\\"title\\\":\\\"t\\\",\\\"prompt\\\":\\\"p\\\",\\\"agent\\\":\\\"nobody\\\"}" }}),
        comptime says("done"),
    });
    defer g.deinit();
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try g.tmp.dir.createDirPath(io, "cfg/.claude");
    try g.tmp.dir.writeFile(io, .{ .sub_path = "cfg/.claude/settings.json", .data =
        \\{"hooks":{
        \\ "SubagentStart":[{"matcher":"reviewer","hooks":[{"type":"command","command":"echo '{\"hookSpecificOutput\":{\"additionalContext\":\"START-WORDS\"}}'"}]}],
        \\ "SubagentStop":[{"hooks":[{"type":"command","command":"grep -q '\"stop_hook_active\":false' && echo '{\"decision\":\"block\",\"reason\":\"ONCE-MORE\"}'; exit 0"}]}]
        \\}}
    });
    const top = try g.tmp.dir.realPathFileAlloc(io, ".", a);
    g.c.hooks = try @import("hooks.zig").find(a, io, try std.fs.path.join(a, &.{ top, "cfg" }), top, "", top);
    g.c.agents = .{ .all = &.{.{ .name = "reviewer", .about = "a", .role = "ROLE-WORDS", .tools = "Read", .project = false }} };
    for ([_][]const u8{ @import("../coding/coder.zig").toolsJson(.{}), @import("../coding/coder.zig").toolsJson(.{ .far = true }) }) |base| {
        const with = try agents.with(a, base);
        try testing.expect((try std.json.parseFromSliceLeaky(std.json.Value, a, with, .{})) == .array);
        try rig.has(with, "\"agent\":{\"type\":\"string\",\"description\":\"a kind of subagent from the list, by name; leave out for a plain one\"},\"go_on\":{");
    }
    try g.c.send("go");
    const s = g.s.seen.items;
    for ([_][]const u8{ "START-WORDS", "ROLE-WORDS", "Your task:\\nlook" }) |x| try rig.has(s[1], x);
    try rig.has(s[2], "does not let it use that tool");
    try testing.expectError(error.FileNotFound, g.tmp.dir.access(io, "new.txt", .{}));
    try rig.has(s[3], "ONCE-MORE");
    try rig.has(s[4], "second report");
    try rig.has(s[5], "There is no kind of subagent called nobody.");
}
