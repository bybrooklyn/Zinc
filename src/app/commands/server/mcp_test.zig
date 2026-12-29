//! `zn mcp` against the fake servers of src/agent_tools, in a home of its own.
const std = @import("std");
const win = @import("builtin").os.tag == .windows;
const cli = @import("mcp.zig");
const mcp = @import("../../../agent_tools/mcp/mcp.zig");
const FakeHttp = @import("../../../agent_tools/mcp/mcp_fake_http.zig");
const testing = std.testing;
const io = testing.io;
const python = "/usr/bin/python3";

const Home = struct {
    tmp: std.testing.TmpDir,
    ar: std.heap.ArenaAllocator,
    path: []const u8 = "",
    script: []const u8 = "",

    fn init(h: *Home) !void {
        h.tmp = testing.tmpDir(.{});
        h.ar = .init(testing.allocator);
        const a = h.ar.allocator();
        h.path = try h.tmp.dir.realPathFileAlloc(io, ".", a);
        try h.tmp.dir.writeFile(io, .{ .sub_path = "fake.py", .data = @embedFile("../../../tests/testdata/mcp_fake.py") });
        h.script = try std.fs.path.join(a, &.{ h.path, "fake.py" });
    }

    fn deinit(h: *Home) void {
        h.ar.deinit();
        h.tmp.cleanup();
    }

    /// The exit code and what was printed.
    fn zn(h: *Home, args: []const []const u8) !struct { u8, []const u8 } {
        var out: std.Io.Writer.Allocating = .init(h.ar.allocator());
        const code = try cli.runIn(io, h.ar.allocator(), args, &out.writer, h.path);
        return .{ code, out.written() };
    }

    fn file(h: *Home) ![]const u8 {
        return h.tmp.dir.readFileAlloc(io, ".zinc/mcp.json", h.ar.allocator(), .limited(1 << 20));
    }

    fn says(h: *Home, code: u8, args: []const []const u8, parts: []const []const u8) !void {
        const got = try h.zn(args);
        errdefer std.debug.print("got {d}: {s}\n", .{ got[0], got[1] });
        try testing.expectEqual(code, got[0]);
        for (parts) |p| if (std.mem.indexOf(u8, got[1], p) == null) {
            std.debug.print("no \"{s}\"\n", .{p});
            return error.TestUnexpectedResult;
        };
        try testing.expect(std.mem.indexOf(u8, got[1], "SECRET") == null);
    }
};

test "zn mcp: add tries the server and writes it down; list, remove" {
    std.Io.Dir.cwd().access(io, python, .{}) catch return error.SkipZigTest;
    var h: Home = undefined;
    try h.init();
    defer h.deinit();
    try h.says(0, &.{"list"}, &.{ "No MCP servers yet.", "zn mcp add files npx" });
    try h.says(0, &.{"add"}, &.{"zn mcp add deepwiki https://"});
    try h.says(0, &.{ "add", "fk", "--env", "TOKEN=SECRET1", python, h.script }, &.{ "Trying TOKEN=... /usr/bin/python3 ", "Added fk, 5 tools: echo, fail, sleep, crash, pic" });
    const cs = try mcp.config.parse(h.ar.allocator(), try h.file());
    try testing.expectEqual(@as(usize, 1), cs.len);
    try testing.expectEqualStrings("SECRET1", cs[0].env[0].value);
    try testing.expectEqualStrings(h.script, cs[0].args[0]);
    if (!win) try testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast((try h.tmp.dir.statFile(io, ".zinc/mcp.json", .{})).permissions.toMode() & 0o777)));
    try h.says(1, &.{ "add", "fk", python, h.script }, &.{"There is a server fk already."});
    try h.says(0, &.{"list"}, &.{ "fk: 5 tools: echo", "\n  TOKEN=... /usr/bin/python3 " });
    try h.says(1, &.{ "remove", "nope" }, &.{"There is no server nope."});
    try h.says(0, &.{ "remove", "fk" }, &.{"Removed fk."});
    try testing.expectEqual(@as(usize, 0), (try mcp.config.parse(h.ar.allocator(), try h.file())).len);
}

test "zn mcp: what goes wrong is said in words, and nothing is written" {
    if (win) return error.SkipZigTest;
    var h: Home = undefined;
    try h.init();
    defer h.deinit();
    try h.says(1, &.{ "add", "x", "no-such-program-here" }, &.{"Not added: there is no program no-such-program-here on this machine"});
    try h.says(1, &.{ "add", "x", "/bin/sh", "-c", "echo first >&2; echo it needs a TOKEN >&2; exit 2" }, &.{"Not added: it ended before it answered. It said:\n  first\n  it needs a TOKEN"});
    try h.says(1, &.{ "add", "x", "http://127.0.0.1:9/mcp" }, &.{"nothing listens at http://127.0.0.1:9/mcp"});
    try h.says(1, &.{ "add", "a__b", "x" }, &.{"cannot be a server's name"});
    try testing.expectError(error.FileNotFound, h.file());
    for ([_][]const []const u8{
        &.{ "add", "x" },                               &.{ "add", "x", "--env" },         &.{ "add", "x", "--env", "K", "c" },
        &.{ "add", "--bogus", "x", "c" },               &.{ "add", "x", "http://h", "y" }, &.{ "add", "x", "http://h", "--env", "A=1" },
        &.{ "add", "x", "--header", "A=1", "command" }, &.{"remove"},                      &.{"what"},
        &.{},
    }) |args| try h.says(1, args, &.{"usage: zn mcp list"});
    // a file with a mistake in it is not written over
    try h.tmp.dir.createDirPath(io, ".zinc");
    try h.tmp.dir.writeFile(io, .{ .sub_path = ".zinc/mcp.json", .data = "{\"servers\":[" });
    try h.says(1, &.{ "add", "x", "/bin/true" }, &.{"is not valid JSON"});
    try h.says(1, &.{ "remove", "x" }, &.{"is not valid JSON"});
    try h.says(1, &.{"list"}, &.{"is not valid JSON"});
    try testing.expectEqualStrings("{\"servers\":[", try h.file());
}

test "zn mcp: an address, claude's way to write it, and a file in others' format" {
    if (win) return error.SkipZigTest; // the fake server is POSIX sockets
    var h: Home = undefined;
    try h.init();
    defer h.deinit();
    try h.tmp.dir.createDirPath(io, ".zinc");
    try h.tmp.dir.writeFile(io, .{ .sub_path = ".zinc/mcp.json", .data = "{\"mcpServers\":{\"old\":{\"type\":\"stdio\",\"command\":\"/bin/false\",\"disabled\":true}}}" });
    var f: FakeHttp = .{ .fd = undefined, .port = undefined };
    try f.start();
    defer f.stop();
    const url = try std.fmt.allocPrint(h.ar.allocator(), "http://127.0.0.1:{d}/mcp", .{f.port});
    try h.says(0, &.{ "add", "--transport", "http", "web", url, "--header", "Authorization: Bearer SECRET2" }, &.{ "(Authorization: ...)", "Added web, 2 tools: one, two" });
    const cs = try mcp.config.parse(h.ar.allocator(), try h.file());
    try testing.expectEqual(@as(usize, 2), cs.len); // the one in the other format is kept
    try testing.expectEqualStrings("old", cs[0].name);
    try testing.expect(!cs[0].enabled and cs[1].enabled);
    try testing.expectEqualStrings("Bearer SECRET2", cs[1].headers[0].value);
    try h.says(0, &.{"list"}, &.{ "old: off\n  /bin/false\n", "web: 2 tools: one, two\n" });
}
