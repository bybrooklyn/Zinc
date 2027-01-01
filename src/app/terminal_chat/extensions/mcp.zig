//! `/mcp`: the MCP servers and their tools, as the running server has them, and those a
//! project's .mcp.json names. The latter are code from a repository: shown in full, and
//! started or written down only when the user says so.
const std = @import("std");
const cli = @import("../../commands/server/mcp.zig");
const hc = @import("../../commands/server/hclient.zig");
const instructions = @import("instructions.zig");
const oneLine = @import("../../../agent_tools/mcp/mcp.zig").manager.oneLine;
const Chat = @import("../repl.zig").Chat;
const config = @import("../../../config.zig");
const other_pc = @import("../who_answers/other_pc.zig");
const Allocator = std.mem.Allocator;
const Obj = std.json.ObjectMap;

pub const Here = struct {
    file: []const u8 = "", // the user's mcp.json
    root: []const u8 = "", // the project's folder
    offered: []Obj = &.{},
    claude: []Obj = &.{}, // the user's own from ~/.claude.json (claude_mcp.zig)
};

const restart = "It is there once the server starts again: leave the chat, then zn stop and zinc --resume.";

/// The nearest .mcp.json from `root` up to its git root: the servers in it whose names the
/// user has not got.
pub fn look(a: Allocator, io: std.Io, home: []const u8, root: []const u8) !Here {
    const file = try cli.file(a, io, home);
    const mine = try cli.servers(a, io, file);
    var out: std.ArrayList(Obj) = .empty;
    const up = try instructions.chain(a, io, root);
    var i = up.len;
    while (i > 0) : (i -= 1) {
        const f = try std.fs.path.join(a, &.{ up[i - 1], ".mcp.json" });
        const st = std.Io.Dir.cwd().statFile(io, f, .{}) catch continue;
        if (st.kind != .file) continue; // a FIFO would block the open
        const theirs = (cli.servers(a, io, f) catch null) orelse break;
        for (theirs.get("servers").?.array.items) |s| if (s == .object) {
            var o = s.object;
            const name = str(o, "name");
            if (name.len == 0 or (mine != null and has(mine.?, name))) continue;
            // it was written to run from there, and Zinc's server runs elsewhere
            if (o.get("command") != null and o.get("cwd") == null) try o.put(a, "cwd", .{ .string = up[i - 1] });
            try out.append(a, o);
        };
        break;
    }
    const theirs_own = @import("claude_mcp.zig").look(a, io, config.userHome(home), root, mine) catch out.items[0..0];
    return .{ .file = file, .root = root, .offered = out.items, .claude = theirs_own };
}

fn str(o: Obj, k: []const u8) []const u8 {
    const v = o.get(k) orelse return "";
    return if (v == .string) v.string else "";
}

fn has(root: Obj, name: []const u8) bool {
    for (root.get("servers").?.array.items) |s| if (s == .object and std.mem.eql(u8, str(s.object, "name"), name)) return true;
    return false;
}

/// At the start of a chat: what the project offers.
pub fn offer(c: *Chat) !void {
    const l = c.mcp.offered;
    if (l.len == 0) return;
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var s: std.ArrayList(u8) = .empty;
    try s.print(a, "This project names {s}. Zinc starts {s} only after {s}", .{ if (l.len == 1) "an MCP server" else "MCP servers", if (l.len == 1) "it" else "them", if (l.len == 1) "/mcp add." else "/mcp add (all) or /mcp add NAME (one)." });
    for (l) |o| try s.print(a, "\n  {s}: {s}", .{ str(o, "name"), try cli.shown(a, o) });
    try c.note("{s}", .{s.items});
}

/// "/mcp", "/mcp NAME", "/mcp add [NAME]".
pub fn run(c: *Chat, arg: []const u8) !void {
    if (c.eng == .remote) if (c.eng.remote.who) |w| if (other_pc.on(w)) return c.note("MCP servers start with Zinc's server, and that one is on {s}. A chat from here works without them.", .{other_pc.place(w)});
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var it = std.mem.tokenizeAny(u8, arg, " \t");
    const first = it.next() orelse return list(c, a);
    if (std.mem.eql(u8, first, "add")) return add(c, a, it.next() orelse "");
    var any = false;
    for (try running(c, a)) |t| if (std.mem.eql(u8, t.server, first)) {
        any = true;
        try c.note("{s}: {s}", .{ t.name, try oneLine(a, t.description) });
    };
    if (!any) try c.fail("No MCP server {s} running. /mcp lists them.", .{first});
}

const Tool = struct { server: []const u8, name: []const u8, description: []const u8 = "" };

fn get(c: *Chat, a: Allocator, comptime T: type, path: []const u8) ?T {
    if (c.eng != .remote) return null;
    const r = hc.fetch(a, "GET", c.eng.remote.port, path, c.eng.remote.key, "", 5) catch return null;
    return std.json.parseFromSliceLeaky(T, a, r.body, .{ .ignore_unknown_fields = true }) catch null;
}

fn running(c: *Chat, a: Allocator) ![]const Tool {
    return get(c, a, []const Tool, "/zinc/mcp/tools") orelse &.{};
}

fn list(c: *Chat, a: Allocator) !void {
    const got = get(c, a, struct { servers: []const std.json.Value }, "/zinc/mcp") orelse return c.fail("the server does not say which it has; zn mcp list reads them from the file", .{});
    const tools = try running(c, a);
    for (got.servers) |s| if (s == .object) {
        const name = str(s.object, "name");
        var names: std.ArrayList([]const u8) = .empty;
        for (tools) |t| if (std.mem.eql(u8, t.server, name)) try names.append(a, t.name);
        const on = if (s.object.get("enabled")) |e| e == .bool and e.bool else true;
        try c.note("{s}: {s}\n  {s}", .{ name, if (!on) "off" else if (names.items.len == 0) "not running. zn mcp list says why; if it is new, the server has to start again." else try cli.toolLine(a, names.items, 8), try cli.shown(a, s.object) });
    };
    if (c.eng == .remote and c.eng.remote.far() != null) try c.note("They work with Zinc's own model. A provider's model does not get them yet.", .{});
    if (got.servers.len == 0) try c.note("No MCP servers. zn mcp add, in a shell, shows how to add one.", .{});
    try offer(c);
}

fn add(c: *Chat, a: Allocator, name: []const u8) !void {
    var any = false;
    var added = false;
    var left: usize = 0;
    for (c.mcp.offered) |o| {
        c.mcp.offered[left] = o;
        left += 1;
        if (name.len > 0 and !std.mem.eql(u8, str(o, "name"), name)) continue;
        any = true;
        try c.note("Trying {s}: {s}", .{ str(o, "name"), try cli.shown(a, o) });
        const said = try cli.add(a, c.io, c.mcp.file, o);
        if (said.ok) try c.note("{s}", .{said.text}) else try c.fail("{s}", .{said.text});
        added = added or said.ok;
        left -= @intFromBool(said.ok);
    }
    c.mcp.offered.len = left;
    if (!any) return c.fail("the project's .mcp.json has nothing {s}to add; zn mcp add, in a shell, adds a server of your own", .{if (name.len > 0) "of that name " else ""});
    if (added) try c.note(restart, .{});
}

test {
    _ = @import("claude_mcp.zig");
    _ = @import("mcp_test.zig");
}
