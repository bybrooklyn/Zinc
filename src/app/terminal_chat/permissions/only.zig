//! `zinc -p --allowed-tools a,b`: these tools are offered and no others, and none of them needs a
//! yes, for who wrote the command line gave it. The sandbox and its rules stay as they are.
const std = @import("std");
const coder = @import("../coding/coder.zig");
const js = @import("../../../server/api/formats/json_fast.zig");
const Allocator = std.mem.Allocator;

/// "mcp__git__*" stands for all that begin so.
pub fn has(only: []const []const u8, name: []const u8) bool {
    for (only) |o| {
        if (std.mem.eql(u8, o, name)) return true;
        if (std.mem.endsWith(u8, o, "*") and std.mem.startsWith(u8, name, o[0 .. o.len - 1])) return true;
    }
    return false;
}

/// The tools of a JSON list that may be used; "": none.
pub fn offered(a: Allocator, json: []const u8, only: []const []const u8) ![]const u8 {
    const v = js.view(a, json) catch return json;
    if (v != .array) return json;
    var out: std.json.Array = .init(a);
    for (v.array.items) |x| {
        const f = (if (x == .object) x.object.get("function") else null) orelse continue;
        const n = (if (f == .object) f.object.get("name") else null) orelse continue;
        if (n == .string and has(only, n.string)) try out.append(x);
    }
    return if (out.items.len == 0) "" else std.json.Stringify.valueAlloc(a, std.json.Value{ .array = out }, .{});
}

const servers = [_][]const u8{ "web_search", "fetch_url", "tool_search" }; // coder.keep, and mcp__*

/// The server's own among them, for "zinc_tools_only".
pub fn ofServer(a: Allocator, only: []const []const u8) ![]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (servers) |s| if (has(only, s)) try out.append(a, s);
    for (only) |o| if (std.mem.startsWith(u8, o, "mcp__")) try out.append(a, o);
    if (has(only, "mcp__x")) try out.append(a, "mcp__*");
    return std.json.Stringify.valueAlloc(a, out.items, .{});
}

/// A name that no tool here has, to be told.
pub fn unknown(k: *const coder.Coder, only: []const []const u8) ?[]const u8 {
    for (only) |o| {
        if (std.mem.startsWith(u8, o, "mcp__") or k.plugins.tool(o) != null) continue;
        for (coder.taken) |t| {
            if (has(&.{o}, t)) break;
        } else return o;
    }
    return null;
}

test "--allowed-tools: the named ones are offered, by the project and by the server" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const all = coder.toolsJson(.{ .run = true });
    const some = try offered(a, all, &.{ "read_file", "web_search" });
    try std.testing.expect(std.mem.indexOf(u8, some, "\"read_file\"") != null and std.mem.indexOf(u8, some, "\"run_command\"") == null);
    try std.testing.expectEqualStrings("", try offered(a, all, &.{}));
    try std.testing.expectEqualStrings("[\"web_search\"]", try ofServer(a, &.{ "read_file", "web_search" }));
    try std.testing.expectEqualStrings("[\"mcp__git__*\"]", try ofServer(a, &.{"mcp__git__*"}));
    try std.testing.expectEqualStrings("[]", try ofServer(a, &.{"read_file"}));
    for (servers) |s| try std.testing.expect(std.mem.indexOf(u8, coder.keep, s) != null);
    const k: coder.Coder = .{ .project = undefined };
    try std.testing.expectEqualStrings("grep", unknown(&k, &.{ "read_file", "mcp__x__y", "grep" }).?);
    try std.testing.expect(unknown(&k, &.{ "read_file", "search" }) == null);
}
