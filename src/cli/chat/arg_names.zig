//! A call whose argument has a name that other programs use (file_path for path) is read as meant,
//! so it is not a call wasted. Only Zinc's own tools, and only where the right name is absent. It is
//! done before anything looks at the call: hooks and questions see what will run.
const std = @import("std");
const Allocator = std.mem.Allocator;

const Other = struct { []const u8, []const u8 }; // what was said, what is meant
const paths = [_]Other{ .{ "file_path", "path" }, .{ "filepath", "path" }, .{ "filename", "path" }, .{ "file", "path" } };
const texts = [_]Other{ .{ "old_string", "old" }, .{ "old_str", "old" }, .{ "new_string", "new" }, .{ "new_str", "new" } };

fn of(tool: []const u8) []const Other {
    const Tool = enum { read_file, edit_file, write_file, run_command };
    return switch (std.meta.stringToEnum(Tool, tool) orelse return &.{}) {
        .read_file => &paths,
        .edit_file => &(paths ++ texts),
        .write_file => &(paths ++ [_]Other{.{ "contents", "content" }}),
        .run_command => &.{.{ "cmd", "command" }},
    };
}

fn rename(a: Allocator, o: *std.json.ObjectMap, names: []const Other) !bool {
    var did = false;
    for (names) |n| {
        if (o.contains(n[1]) or (std.mem.eql(u8, n[1], "path") and o.contains("paths"))) continue;
        const v = o.get(n[0]) orelse continue;
        try o.put(a, n[1], v);
        _ = o.orderedRemove(n[0]);
        did = true;
    }
    return did;
}

/// `args` as they should have been written; the same slice when nothing is to change.
pub fn right(a: Allocator, tool: []const u8, args: []const u8) ![]const u8 {
    const names = of(tool);
    if (names.len == 0) return args;
    var v = std.json.parseFromSliceLeaky(std.json.Value, a, args, .{}) catch return args;
    if (v != .object) return args;
    var did = try rename(a, &v.object, names);
    if (std.mem.eql(u8, tool, "edit_file")) if (v.object.getPtr("edits")) |l| if (l.* == .array) for (l.array.items) |*x| {
        if (x.* == .object) did = try rename(a, &x.object, &texts) or did;
    };
    return if (did) try std.json.Stringify.valueAlloc(a, v, .{}) else args;
}

test "arg names: other programs' names are read as ours, ours stay, other tools are left alone" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try t.expectEqualStrings("{\"path\":\"a\"}", try right(a, "read_file", "{\"file_path\":\"a\"}"));
    try t.expectEqualStrings("{\"command\":\"ls\"}", try right(a, "run_command", "{\"cmd\":\"ls\"}"));
    try t.expectEqualStrings("{\"path\":\"a\",\"edits\":[{\"old\":\"x\",\"new\":\"y\"}]}", try right(a, "edit_file", "{\"path\":\"a\",\"edits\":[{\"old_string\":\"x\",\"new_string\":\"y\"}]}"));
    for ([_][2][]const u8{ .{ "read_file", "{\"path\":\"a\",\"file\":\"b\"}" }, .{ "read_file", "{\"paths\":[\"a\"],\"file\":\"b\"}" }, .{ "mcp_thing", "{\"file\":\"a\"}" }, .{ "read_file", "not json" } }) |c| try t.expectEqualStrings(c[1], try right(a, c[0], c[1]));
}
