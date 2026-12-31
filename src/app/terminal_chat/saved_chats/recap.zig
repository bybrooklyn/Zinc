//! What a resumed answer did, for the model: the store keeps each step, the request gets one line
//! of it (convo.Msg.brief). So a task goes on without looking everything up again.
const std = @import("std");
const cs = @import("../../../server/chat_history/conv_store.zig");
const text = @import("../screen/text.zig");
const Allocator = std.mem.Allocator;

const max = 12_000; // bytes, the newest steps first
/// A file is read again in a moment. A page or what an MCP server said may cost a search, be
/// gone, or have done something: the start of it stays, of the newest ones.
const page_max = 6_000;
const pages_max = 14_000;

/// `content` and the list; null: the answer had no steps.
pub fn of(a: Allocator, content: []const u8, tools: std.json.Value, root: []const u8) !?[]const u8 {
    if (tools != .array or tools.array.items.len == 0) return null;
    const all = tools.array.items;
    var lines: std.ArrayList([]const u8) = .empty;
    var size: usize = 0;
    var pages: usize = pages_max;
    var i = all.len;
    while (i > 0) {
        const l = try line(a, all[i - 1], root, &pages) orelse {
            i -= 1;
            continue;
        };
        if (size + l.len > max and !fromServer(all[i - 1])) break;
        if (!fromServer(all[i - 1])) size += l.len;
        try lines.append(a, l);
        i -= 1;
    }
    std.mem.reverse([]const u8, lines.items);
    return try std.fmt.allocPrint(a, "{s}{s}[My steps in this answer{s}. Their output is not here any more: read or run again only what I need.\n{s}]", .{
        content,                              if (content.len > 0) "\n\n" else "",
        if (i > 0) ", the last ones" else "", try std.mem.concat(a, u8, lines.items),
    });
}

/// A step of a tool that Zinc's server ran: the web's, or an MCP server's.
fn fromServer(x: std.json.Value) bool {
    if (x != .object) return false;
    const n = cs.str(x.object, "name") orelse return false;
    return std.mem.eql(u8, n, "web_search") or std.mem.eql(u8, n, "fetch_url") or std.mem.startsWith(u8, n, "mcp__");
}

fn line(a: Allocator, x: std.json.Value, root: []const u8, pages: *usize) !?[]const u8 {
    if (x != .object) return null;
    const o = x.object;
    const name = cs.str(o, "name") orelse return null;
    const args: std.json.ObjectMap = if (o.get("args")) |v| if (v == .object) v.object else .empty else .empty;
    const got = std.mem.trim(u8, cs.str(o, "preview") orelse cs.str(o, "summary") orelse "", " \n");
    if (std.mem.eql(u8, name, "run_command")) {
        const end = got[if (std.mem.lastIndexOfScalar(u8, got, '\n')) |n| n + 1 else 0..];
        return try std.fmt.allocPrint(a, "- ran {s}{s}{s}\n", .{ try short(a, strip(cs.str(args, "command") orelse "", root), 160), if (end.len > 0 and end[0] == '[') " " else "", if (end.len > 0 and end[0] == '[') try short(a, end, 60) else "" });
    }
    if (std.mem.eql(u8, name, "read_file")) if (args.get("paths")) |v| if (v == .array) {
        var b: std.ArrayList(u8) = .empty;
        for (v.array.items) |p| if (p == .string) try b.print(a, "{s}{s}", .{ if (b.items.len > 0) ", " else "- read ", own(p.string, root) });
        if (b.items.len > 0) return try std.fmt.allocPrint(a, "{s}\n", .{try short(a, b.items, 400)});
    };
    if (std.mem.eql(u8, name, "read_file")) return try std.fmt.allocPrint(a, "- read {s}\n", .{own(cs.str(args, "path") orelse "", root)});
    if (std.mem.eql(u8, name, "ask_user")) return try std.fmt.allocPrint(a, "- asked: {s}\n", .{try short(a, got, 600)});
    if (std.mem.eql(u8, name, "skill")) return try std.fmt.allocPrint(a, "- loaded the skill {s} (load it again to go on by it)\n", .{cs.str(args, "name") orelse ""});
    if (fromServer(x)) {
        const args_ = try short(a, try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = args }, .{}), 200);
        const n = @min(got.len, page_max, pages.*);
        if (n < 200 and n < got.len) return try std.fmt.allocPrint(a, "- {s} {s}\n", .{ name, args_ });
        pages.* -= n;
        return try std.fmt.allocPrint(a, "- {s} {s} gave:\n{s}{s}\n", .{ name, args_, text.completePrefix(got[0..n]), if (n < got.len) "\n(its start; the rest is not here)" else "" });
    }
    return try std.fmt.allocPrint(a, "- {s}: {s}\n", .{ name, try short(a, got, 160) });
}

/// The path from the project's folder.
fn own(p: []const u8, root: []const u8) []const u8 {
    return if (root.len > 0 and std.mem.startsWith(u8, p, root) and p.len > root.len and p[root.len] == '/') p[root.len + 1 ..] else p;
}

/// A command without its "cd to the project".
fn strip(c: []const u8, root: []const u8) []const u8 {
    if (root.len == 0 or !std.mem.startsWith(u8, c, "cd ") or !std.mem.startsWith(u8, c[3..], root)) return c;
    const rest = c[3 + root.len ..];
    return if (std.mem.startsWith(u8, rest, " && ")) rest[4..] else c;
}

/// One row of at most `n` bytes.
fn short(a: Allocator, s: []const u8, n: usize) ![]const u8 {
    const b = try a.dupe(u8, text.completePrefix(s[0..@min(s.len, n)]));
    for (b) |*c| if (c.* == '\n' or c.* == '\t') {
        c.* = ' ';
    };
    return if (s.len > n) std.mem.concat(a, u8, &.{ b, "..." }) else b;
}

test "recap: a line a step, the newest kept" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\[{"name":"read_file","args":{"path":"/w/p/a.zig"},"preview":"a.zig, 900 lines:\n..."},
        \\ {"name":"run_command","args":{"command":"cd /w/p && zig build test\necho"},"preview":"bad\n[exit 1]"},
        \\ {"name":"edit_file","args":{"path":"a.zig"},"summary":"Changed a.zig at line 9.","preview":"Changed a.zig at line 9."}]
    , .{});
    try std.testing.expectEqualStrings(
        \\Looking.
        \\
        \\[My steps in this answer. Their output is not here any more: read or run again only what I need.
        \\- read a.zig
        \\- ran zig build test echo [exit 1]
        \\- edit_file: Changed a.zig at line 9.
        \\]
    , (try of(a, "Looking.", v, "/w/p")).?);
    try std.testing.expect(try of(a, "x", .{ .array = .init(a) }, "/w/p") == null);
}
