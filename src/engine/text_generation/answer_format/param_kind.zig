//! What JSON a tool's schema lets one parameter be. The model writes every value as bare text, so
//! this decides whether `5` is the text "5" or the number (server/api/formats/tool_call.zig, grammar_schema.zig).
//! Python's MCP servers write an optional number as anyOf [integer, null], without a `type`.
const std = @import("std");
const Value = std.json.Value;

pub const Kinds = struct {
    string: bool = false,
    list: bool = false,
    object: bool = false,
    null_: bool = false,
    plain: bool = false, // a number or a boolean

    fn any(k: Kinds) bool {
        return k.string or k.list or k.object or k.null_ or k.plain;
    }

    /// The value is text as it stands, whatever it looks like. (Nothing declared: text, too.)
    pub fn text(k: Kinds) bool {
        return k.string or !k.any();
    }

    /// Whether `v`, which is JSON, is meant as JSON: always where no text may stand; beside text a
    /// list, an object or null that may stand there, but never a number ("75001" is a postcode).
    pub fn json(k: Kinds, v: []const u8) bool {
        if (!k.text()) return true;
        if (v.len == 0) return false;
        return (k.list and v[0] == '[') or (k.object and v[0] == '{') or (k.null_ and std.mem.eql(u8, v, "null"));
    }

    fn named(k: *Kinds, t: []const u8) void {
        const map = std.StaticStringMap(std.meta.FieldEnum(Kinds)).initComptime(.{ .{ "string", .string }, .{ "array", .list }, .{ "object", .object }, .{ "null", .null_ } });
        switch (map.get(t) orelse .plain) {
            inline else => |f| @field(k, @tagName(f)) = true,
        }
    }

    fn valued(k: *Kinds, v: Value) void {
        k.named(switch (v) {
            .string => "string",
            .array => "array",
            .object => "object",
            .null => "null",
            else => "number",
        });
    }
};

/// `prop`: the parameter's schema; `root`: the tool's, for $ref.
pub fn of(root: ?Value, prop: Value) Kinds {
    var k: Kinds = .{};
    var looked: usize = 1000; // schemas: those that name themselves in a choice would be gone through for ever
    add(&k, root orelse .null, prop, 8, &looked);
    return k;
}

fn add(k: *Kinds, root: Value, v: Value, left: u8, looked: *usize) void {
    if (v != .object or left == 0 or looked.* == 0) return;
    looked.* -= 1;
    const o = v.object;
    if (o.get("$ref")) |r| if (r == .string) if (target(root, r.string)) |t| return add(k, root, t, left - 1, looked);
    if (o.get("type")) |t| switch (t) {
        .string => |s| return k.named(s),
        .array => |l| {
            for (l.items) |x| if (x == .string) k.named(x.string);
            return;
        },
        else => {},
    };
    if (o.get("const")) |c| return k.valued(c);
    if (o.get("enum")) |e| if (e == .array) {
        for (e.array.items) |x| k.valued(x);
        return;
    };
    for ([_][]const u8{ "anyOf", "oneOf", "allOf" }) |key| if (o.get(key)) |alts| if (alts == .array) for (alts.array.items) |x| add(k, root, x, left - 1, looked);
    if (o.get("properties") != null) k.object = true;
    if (o.get("items") != null) k.list = true;
}

/// `#/$defs/Name` or `#/definitions/Name`.
fn target(root: Value, ref: []const u8) ?Value {
    if (root != .object) return null;
    for ([_][]const u8{ "$defs", "definitions" }) |d| {
        if (ref.len < d.len + 3 or !std.mem.startsWith(u8, ref, "#/") or !std.mem.startsWith(u8, ref[2..], d) or ref[2 + d.len] != '/') continue;
        const defs = root.object.get(d) orelse return null;
        return if (defs == .object) defs.object.get(ref[3 + d.len ..]) else null;
    }
    return null;
}

test "what a parameter may be, with and without a type" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const root = try std.json.parseFromSliceLeaky(Value, ar.allocator(),
        \\{"properties":{
        \\ "opt":{"anyOf":[{"type":"integer"},{"type":"null"}]}, "tags":{"anyOf":[{"items":{}},{"type":"string"}]},
        \\ "level":{"enum":[1,2]}, "mode":{"enum":["1","2"]}, "ref":{"$ref":"#/$defs/On"}, "loop":{"$ref":"#/$defs/Me"},
        \\ "zip":{"type":["string","null"]}, "lost":{"$ref":"#/x"}, "free":{}, "c":{"const":3}},
        \\ "$defs":{"On":{"type":"boolean"},"Me":{"$ref":"#/$defs/Me"}}}
    , .{});
    const T = struct { []const u8, []const u8, bool, bool };
    for ([_]T{ // the parameter, a value, is it text, is that value JSON
        .{ "opt", "5", false, true },    .{ "opt", "null", false, true }, .{ "tags", "[\"a\"]", true, true },
        .{ "tags", "5", true, false },   .{ "level", "2", false, true },  .{ "mode", "2", true, false },
        .{ "ref", "true", false, true }, .{ "loop", "5", true, false },   .{ "zip", "75001", true, false },
        .{ "zip", "null", true, true },  .{ "lost", "5", true, false },   .{ "free", "5", true, false },
        .{ "c", "3", false, true },
    }) |t| {
        const k = of(root, root.object.get("properties").?.object.get(t[0]).?);
        errdefer std.debug.print("{s} = {s}\n", .{ t[0], t[1] });
        try std.testing.expectEqual(t[2], k.text());
        try std.testing.expectEqual(t[3], k.json(t[1]));
    }
}

test "a schema that names itself in many choices is looked at for a while only" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(a, "{\"properties\":{\"x\":{\"$ref\":\"#/$defs/A\"}},\"$defs\":{\"A\":{\"anyOf\":[{\"type\":\"integer\"}");
    for (0..150) |_| try s.appendSlice(a, ",{\"$ref\":\"#/$defs/A\"}");
    try s.appendSlice(a, "]}}}");
    const root = try std.json.parseFromSliceLeaky(Value, a, s.items, .{});
    const io = std.testing.io;
    const t0 = std.Io.Clock.awake.now(io).nanoseconds;
    try std.testing.expect(of(root, root.object.get("properties").?.object.get("x").?).json("5"));
    try std.testing.expect(std.Io.Clock.awake.now(io).nanoseconds - t0 < std.time.ns_per_s);
}
