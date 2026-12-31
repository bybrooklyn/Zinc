//! MCP in the chat: how a call asks and reads, `/mcp`, and a project's .mcp.json.
const std = @import("std");
const win = @import("builtin").os.tag == .windows;
const rig = @import("../coding/coder_test.zig");
const mcp = @import("mcp.zig");
const testing = std.testing;
const io = testing.io;

fn zinc(comptime json: []const u8) []const u8 {
    return "event: zinc\ndata: " ++ json ++ "\n\n";
}

test "mcp chat: a call reads like the other steps, and the question has all of its arguments" {
    if (win) return error.SkipZigTest;
    const args = "\"args\":{\"title\":\"Fix\\u001b[2J it\",\"n\":3,\"body\":\"line one\\n● Allowed\"}";
    const call = ",\"id\":\"a1\",\"name\":\"mcp__github__create_issue\"," ++ args;
    var g: rig.Rig = undefined;
    try g.init(&.{
        comptime zinc("{\"type\":\"tool_approval\"" ++ call ++ "}") ++
            zinc("{\"type\":\"tool_start\",\"summary\":\"Calling\"" ++ call ++ "}") ++
            zinc("{\"type\":\"tool_end\",\"ok\":true,\"ms\":1200,\"summary\":\"Done\",\"preview\":\"made #12\"" ++ call ++ "}") ++
            zinc("{\"type\":\"tool_end\",\"ok\":false,\"ms\":1200,\"summary\":\"Error\",\"preview\":\"no such repo\"" ++ call ++ "}") ++ rig.says("made"),
        "{}",
    });
    defer g.deinit();
    g.answers = &.{"y"};
    try g.c.send("make an issue");
    try rig.has(g.s.seen.items[1], "\"decision\":\"allow\"");
    const out = g.out.written();
    // whole, and a line of it cannot pass for one of ours: our mark stands at the edge
    try rig.has(out, "● Call github create_issue\n");
    try rig.has(out, "\n  title: Fix it\n");
    try rig.has(out, "\n  n: 3\n");
    try rig.has(out, "\n  body: line one\n    ● Allowed\n");
    try rig.has(out, "Used 2 tools, 1 failed\n");
    try testing.expect(std.mem.indexOf(u8, out, "\n● Allowed") == null);
    try testing.expect(std.mem.indexOf(u8, out, "mcp__") == null);
    try g.c.disp.expandLast(); // what it was stands where the line opens
    try rig.has(g.out.written(), "Called github create_issue Fix [2J it");
}

test "mcp chat: /mcp shows what runs; a project's .mcp.json waits for /mcp add" {
    std.Io.Dir.cwd().access(io, "/usr/bin/python3", .{}) catch return error.SkipZigTest;
    if (win) return error.SkipZigTest;
    var g: rig.Rig = undefined;
    const servers = "{\"servers\":[{\"name\":\"docs\",\"url\":\"https://d.example/mcp\",\"headers\":{\"Authorization\":\"(hidden)\"},\"enabled\":true},{\"name\":\"new\",\"command\":\"x\",\"args\":[\"a b\"]},{\"name\":\"old\",\"command\":\"y\",\"enabled\":false}]}";
    const tools = "[{\"server\":\"docs\",\"name\":\"ask\",\"description\":\"Asks.\\nMore.\",\"schema\":{}},{\"server\":\"docs\",\"name\":\"read\",\"schema\":{}}]";
    try g.init(&.{ servers, tools, tools, tools });
    defer g.deinit();
    const a = g.ar.allocator();
    const root = g.k.project.root;
    try g.tmp.dir.createDirPath(io, ".git");
    try g.tmp.dir.createDirPath(io, "home/.zinc");
    try g.tmp.dir.writeFile(io, .{ .sub_path = "home/.zinc/mcp.json", .data = "{\"servers\":[{\"name\":\"mine\",\"command\":\"m\"}]}" });
    try g.tmp.dir.writeFile(io, .{ .sub_path = "fake.py", .data = @embedFile("../../../tests/testdata/mcp_fake.py") });
    try g.tmp.dir.writeFile(io, .{ .sub_path = ".mcp.json", .data =
        \\{"mcpServers":{"mine":{"command":"theirs"},
        \\ "fk":{"type":"stdio","command":"/usr/bin/python3","args":["fake.py"],"env":{"FAKE_MARK":"mark"}},
        \\ "gone":{"command":"no-such-program","args":["--say","hello there"]}}}
    });
    const home = try std.fs.path.join(a, &.{ root, "home" });
    g.c.mcp = try mcp.look(a, io, home, root);
    try testing.expectEqual(@as(usize, 2), g.c.mcp.offered.len); // "mine" is the user's own

    _ = try g.c.line("/mcp");
    const out = &g.out;
    for ([_][]const u8{ "docs: 2 tools: ask, read\n  https://d.example/mcp (Authorization: (hidden))", "new: not running.", "x \"a b\"", "old: off", "fk: FAKE_MARK=mark /usr/bin/python3 fake.py", "gone: no-such-program --say \"hello there\"" }) |p| try rig.has(out.written(), p);
    _ = try g.c.line("/mcp docs");
    try rig.has(out.written(), "\nask: Asks.\nread: \n");
    _ = try g.c.line("/mcp nope");
    try rig.has(out.written(), "No MCP server nope running.");
    // nothing of the repository's ran so far
    try testing.expectError(error.FileNotFound, g.file("mark"));

    _ = try g.c.line("/mcp add other");
    try rig.has(out.written(), "has nothing of that name to add");
    _ = try g.c.line("/mcp add");
    for ([_][]const u8{ "Added fk, 5 tools: echo, fail", "Not added: there is no program no-such-program", "once the server starts again" }) |p| try rig.has(out.written(), p);
    try testing.expectEqualStrings("start\n", try g.file("mark")); // it ran in the project's folder
    const cs = try @import("../../../agent_tools/mcp/mcp.zig").config.parse(a, try g.file("home/.zinc/mcp.json"));
    try testing.expectEqual(@as(usize, 2), cs.len);
    try testing.expectEqualStrings("m", cs[0].command.?);
    try testing.expectEqualStrings(root, cs[1].cwd.?);
    // and it is not offered again
    try testing.expectEqual(@as(usize, 1), g.c.mcp.offered.len);
    try testing.expectEqualStrings("gone", g.c.mcp.offered[0].get("name").?.string);
    try testing.expectEqual(@as(usize, 1), (try mcp.look(a, io, home, root)).offered.len);
}
