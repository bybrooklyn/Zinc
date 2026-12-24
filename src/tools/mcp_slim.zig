//! An MCP tool's schema as the model gets it: without what only a validator reads. Servers that
//! build schemas from zod or pydantic add `$schema`, a `title` to each field, and
//! `additionalProperties:false` to each object. Types, descriptions, enums, defaults and
//! `required` stay. Deterministic, so the prompt's start is the same all the chat.
const std = @import("std");

pub fn slim(a: std.mem.Allocator, schema: std.json.Value) ![]u8 {
    var v = schema;
    strip(&v);
    return std.fmt.allocPrint(a, "{f}", .{std.json.fmt(v, .{})});
}

fn strip(v: *std.json.Value) void {
    switch (v.*) {
        .object => |*o| {
            for ([_][]const u8{ "$schema", "title", "examples", "additionalProperties" }) |k| if (o.get(k)) |x| {
                // a field of that name has an object as its value; an annotation has not
                if (x != .object and (!std.mem.eql(u8, k, "additionalProperties") or (x == .bool and !x.bool))) _ = o.orderedRemove(k);
            };
            for (o.values()) |*x| strip(x);
        },
        .array => |*l| for (l.items) |*x| strip(x),
        else => {},
    }
}

test "slim: validator-only keys go, fields of the same names and all else stay" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    // as zod's converter writes the filesystem server's read_text_file
    const in =
        \\{"type":"object","properties":{"path":{"type":"string","title":"Path"},"tail":{"type":"number","description":"If provided, returns only the last N lines of the file"},"head":{"type":"number","description":"If provided, returns only the first N lines of the file"},"title":{"type":"string","description":"a field called title"},"opts":{"type":"object","properties":{"mode":{"enum":["a","b"],"default":"a"}},"additionalProperties":false},"free":{"type":"object","additionalProperties":{"type":"string"}}},"required":["path"],"additionalProperties":false,"$schema":"http://json-schema.org/draft-07/schema#"}
    ;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, in, .{});
    const out = try slim(a, parsed);
    try std.testing.expectEqualStrings(
        \\{"type":"object","properties":{"path":{"type":"string"},"tail":{"type":"number","description":"If provided, returns only the last N lines of the file"},"head":{"type":"number","description":"If provided, returns only the first N lines of the file"},"title":{"type":"string","description":"a field called title"},"opts":{"type":"object","properties":{"mode":{"enum":["a","b"],"default":"a"}}},"free":{"type":"object","additionalProperties":{"type":"string"}}},"required":["path"]}
    , out);
    try std.testing.expect(out.len * 100 < in.len * 90);
}
