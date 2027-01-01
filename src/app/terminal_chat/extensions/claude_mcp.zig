//! The user's own MCP servers in Claude Code's ~/.claude.json: the user's everywhere and this
//! project's local ones. Off until a yes in /config that shows what each runs or calls; then they
//! stand in Zinc's mcp.json like any other. Values of env and headers are never shown.
const std = @import("std");
const cli = @import("../../commands/server/mcp.zig");
const Chat = @import("../repl.zig").Chat;
const Allocator = std.mem.Allocator;
const Obj = std.json.ObjectMap;
const Value = std.json.Value;

fn obj(v: ?Value) ?Obj {
    return if (v) |x| (if (x == .object) x.object else null) else null;
}

fn str(o: Obj, k: []const u8) []const u8 {
    const v = o.get(k) orelse return "";
    return if (v == .string) v.string else "";
}

fn has(l: []const Value, name: []const u8) bool {
    for (l) |x| {
        if (x == .string and std.mem.eql(u8, x.string, name)) return true;
        if (x == .object and std.mem.eql(u8, str(x.object, "name"), name)) return true;
    }
    return false;
}

/// Those that are not in `mine` (Zinc's mcp.json) by name. This project's go before the user's.
pub fn look(a: Allocator, io: std.Io, home: []const u8, root: []const u8, mine: ?Obj) ![]Obj {
    const path = try std.fs.path.join(a, &.{ home, ".claude.json" });
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return &.{};
    if (st.kind != .file) return &.{};
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(16 << 20)) catch return &.{};
    const top = obj(std.json.parseFromSliceLeaky(Value, a, raw, .{}) catch return &.{}) orelse return &.{};
    const project = if (obj(top.get("projects"))) |p| obj(p.get(root)) else null;
    const off: []const Value = if (project) |p| if (p.get("disabledMcpServers")) |v| (if (v == .array) v.array.items else &.{}) else &.{} else &.{};
    const had: []const Value = if (mine) |m| if (m.get("servers")) |v| (if (v == .array) v.array.items else &.{}) else &.{} else &.{};
    var out: std.ArrayList(Obj) = .empty;
    var seen: std.ArrayList(Value) = .empty;
    for ([_]?Obj{ project, top }, 0..) |at, i| {
        const map = obj((at orelse continue).get("mcpServers")) orelse continue;
        next: for (map.keys(), map.values()) |name, v| {
            const s = obj(v) orelse continue;
            if (name.len == 0 or has(seen.items, name) or has(had, name) or has(off, name)) continue;
            if (std.mem.eql(u8, str(s, "type"), "sdk")) continue :next;
            try seen.append(a, .{ .string = name });
            var o: Obj = .empty;
            try o.put(a, "name", .{ .string = name });
            for (s.keys(), s.values()) |k, x| if (!std.mem.eql(u8, k, "type") and !std.mem.eql(u8, k, "name")) try o.put(a, k, x);
            // a local one was written to run from the project, and Zinc's server runs elsewhere
            if (i == 0 and o.get("command") != null and o.get("cwd") == null) try o.put(a, "cwd", .{ .string = root });
            try out.append(a, o);
        }
    }
    return out.items;
}

/// Whether the word after `flag`, or in it, may be a secret.
fn telling(flag: []const u8) bool {
    if (std.mem.eql(u8, flag, "-H")) return true;
    if (!std.mem.startsWith(u8, flag, "-")) return false;
    for ([_][]const u8{ "key", "token", "secret", "password", "passwd", "auth", "header", "credential" }) |w| if (std.ascii.findIgnoreCase(flag, w) != null) return true;
    return false;
}

/// A word of a command line without what looks like a secret: after `=`, in an address.
fn clean(a: Allocator, w: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, w, "://")) |i| {
        var rest = w[i + 3 ..];
        const host_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
        const who = if (std.mem.lastIndexOfScalar(u8, rest[0..host_end], '@')) |at| at + 1 else 0;
        const query = std.mem.indexOfAny(u8, rest, "?#");
        rest = rest[who .. query orelse rest.len];
        return std.mem.concat(a, u8, &.{ w[0 .. i + 3], if (who > 0) "...@" else "", rest, if (query != null) "?..." else "" });
    }
    if (std.mem.indexOfScalar(u8, w, '=')) |i| if (telling(w[0..i]) or (i > 0 and w[0] != '-' and telling(try std.mem.concat(a, u8, &.{ "-", w[0..i] })))) return std.mem.concat(a, u8, &.{ w[0 .. i + 1], "..." });
    return w;
}

/// What it runs or calls, and the names of what it is given; no value of env or headers.
pub fn shown(a: Allocator, o: Obj) ![]const u8 {
    var s: std.ArrayList(u8) = .empty;
    const url = str(o, "url");
    if (url.len > 0) try s.appendSlice(a, try clean(a, url)) else try s.appendSlice(a, str(o, "command"));
    if (o.get("args")) |l| if (l == .array) {
        var hide = false;
        for (l.array.items) |x| if (x == .string) {
            try s.print(a, " {s}", .{if (hide) "..." else try clean(a, x.string)});
            hide = !hide and telling(x.string) and std.mem.indexOfScalar(u8, x.string, '=') == null;
        };
    };
    for ([_]struct { []const u8, []const u8 }{ .{ "env", "env" }, .{ "headers", "headers" } }) |k| if (obj(o.get(k[0]))) |m| if (m.count() > 0) {
        try s.print(a, " (with {s}: ", .{k[1]});
        for (m.keys(), 0..) |n, i| try s.print(a, "{s}{s}", .{ if (i > 0) ", " else "", n });
        try s.append(a, ')');
    };
    // one line, and nothing that drives the terminal
    return std.fmt.allocPrint(a, "{f}", .{@import("../screen/text.zig").safe(s.items)});
}

/// The yes of /config: each is tried, and written into Zinc's mcp.json when it works.
pub fn addAll(c: *Chat) !void {
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var added = false;
    var left: usize = 0;
    for (c.mcp.claude) |o| {
        const name = str(o, "name");
        const said = try cli.add(a, c.io, c.mcp.file, o);
        // (only the first line: what follows is what the server itself wrote, which may hold anything)
        const line = said.text[0 .. std.mem.indexOfScalar(u8, said.text, '\n') orelse said.text.len];
        if (said.ok) try c.note("{s}: {s}", .{ name, line }) else {
            try c.fail("{s}: {s}", .{ name, line });
            c.mcp.claude[left] = o;
            left += 1;
        }
        added = added or said.ok;
    }
    c.mcp.claude.len = left;
    if (added) try c.note("It is there once the server starts again: leave the chat, then zn stop and zinc --resume. zn mcp remove NAME takes one out.", .{});
}

test "claude mcp: the user's and this project's local ones, without any value shown" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const home = try t.dir.realPathFileAlloc(io, ".", a);
    try t.dir.writeFile(io, .{ .sub_path = ".claude.json", .data =
        \\{"mcpServers":{"web":{"type":"http","url":"https://u:pw@h.example/mcp?key=SEKRET1","headers":{"Authorization":"Bearer SEKRET2"}},
        \\  "same":{"command":"user-one"},"mine":{"command":"x"},"off":{"command":"y"},"lib":{"type":"sdk","name":"lib"}},
        \\ "projects":{"/p":{"disabledMcpServers":["off"],"mcpServers":{"same":{"command":"local-one",
        \\   "args":["--api-key","SEKRET3","--token=SEKRET4","PASSWORD=SEKRET5","-H","Authorization: SEKRET6","plain"],"env":{"T":"SEKRET7"}}}},
        \\  "/other":{"mcpServers":{"not":{"command":"z"}}}}}
    });
    const mine = (try std.json.parseFromSliceLeaky(Value, a, "{\"servers\":[{\"name\":\"mine\"}]}", .{})).object;
    const l = try look(a, io, home, "/p", mine);
    try std.testing.expectEqual(@as(usize, 2), l.len);
    try std.testing.expectEqualStrings("same", str(l[0], "name"));
    try std.testing.expectEqualStrings("/p", str(l[0], "cwd"));
    try std.testing.expectEqualStrings("local-one --api-key ... --token=... PASSWORD=... -H ... plain (with env: T)", try shown(a, l[0]));
    try std.testing.expectEqualStrings("https://...@h.example/mcp?... (with headers: Authorization)", try shown(a, l[1]));
    try std.testing.expectEqual(@as(usize, 0), (try look(a, io, "/nonexistent", "/p", null)).len);
}
