//! A reply of Claude's on its way back to Anthropic, block for block as it came. What its own tools
//! did is refused there when a half of it is missing: a search that never ran, since the user said
//! something first, or a result whose question is gone.
const std = @import("std");
const got = @import("got.zig");
const Item = @import("prep.zig").Item;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const has = std.mem.indexOf;

/// Behind the blocks stands where Anthropic's code ran, if it did: a call that waits goes on there.
pub const Proof = struct {
    blocks: []const u8,
    place: []const u8 = "",

    pub fn of(s: []const u8) Proof {
        const i = std.mem.indexOfScalar(u8, s, '\n') orelse return .{ .blocks = s }; // (JSON of one line)
        return .{ .blocks = s[0..i], .place = s[i + 1 ..] };
    }
};

/// The place for this request; "": any.
pub fn place(items: []const Item) []const u8 {
    if (items.len == 0) return "";
    const i = if (items[items.len - 1] == .results and items.len > 1) items.len - 2 else items.len - 1;
    return if (items[i] == .model) Proof.of(items[i].model.proof).place else "";
}

/// The blocks of `items[at]`, which has a proof. "": there is nothing in it that can go back.
pub fn blocks(a: Allocator, items: []const Item, at: usize) ![]const u8 {
    const s = Proof.of(items[at].model.proof).blocks;
    if (has(u8, s, "\"srvtoolu_") == null) return s;
    const v = std.json.parseFromSliceLeaky(Value, a, s, .{}) catch return s;
    if (v != .array) return s;
    const l = v.array.items;
    var out: std.json.Array = .init(a);
    var gone: std.ArrayList([]const u8) = .empty; // calls that are left out
    for (l) |b| if (b == .object) {
        const o = b.object;
        const id = got.str(o, "id");
        const to = got.str(o, "tool_use_id");
        const from = if (got.obj(o, "caller")) |c| got.str(c, "tool_id") else "";
        const call = std.mem.eql(u8, got.str(o, "type"), "server_tool_use");
        const stays = if (call) !in(gone.items, from) and (answered(l, id) or waits(items, at, id)) else if (to.len > 0) !in(gone.items, to) and (called(l, to) or before(items, at, to)) else true;
        if (stays) try out.append(b) else try gone.append(a, if (call) id else to);
    };
    if (gone.items.len == 0) return s;
    return if (out.items.len == 0) "" else std.json.Stringify.valueAlloc(a, Value{ .array = out }, .{});
}

fn in(l: []const []const u8, id: []const u8) bool {
    if (id.len > 0) for (l) |x| if (std.mem.eql(u8, x, id)) return true;
    return false;
}

fn answered(l: []const Value, id: []const u8) bool {
    for (l) |b| if (b == .object and std.mem.eql(u8, got.str(b.object, "tool_use_id"), id)) return true;
    return false;
}

fn called(l: []const Value, id: []const u8) bool {
    for (l) |b| if (b == .object and std.mem.eql(u8, got.str(b.object, "id"), id)) return true;
    return false;
}

/// A call without a result: Anthropic runs it now, when only the results of Zinc's tools come
/// after it, or the next reply begins with what it gave.
fn waits(items: []const Item, at: usize, id: []const u8) bool {
    const rest = items[at + 1 ..];
    if (rest.len == 0) return true;
    if (rest[0] != .results) return false;
    return rest.len == 1 or (rest[1] == .model and names(rest[1].model.proof, "tool_use_id", id));
}

/// A result of a call in the reply before, where that one goes back with it.
fn before(items: []const Item, at: usize, id: []const u8) bool {
    return at >= 2 and items[at - 1] == .results and items[at - 2] == .model and names(items[at - 2].model.proof, "id", id);
}

fn names(proof: []const u8, comptime key: []const u8, id: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, proof, i, "\"" ++ key ++ "\":\"")) |x| {
        i = x + key.len + 4;
        if (std.mem.startsWith(u8, proof[i..], id) and i + id.len < proof.len and proof[i + id.len] == '"') return true;
    }
    return false;
}

test "a search that waits goes back only while it can still run, and a result only with its call" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const eql = std.testing.expectEqualStrings;
    const call = "{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"run_command\",\"input\":{}}";
    const search = "{\"type\":\"server_tool_use\",\"id\":\"srvtoolu_1\",\"name\":\"web_search\",\"input\":{\"query\":\"q\"}}";
    const inner = "{\"type\":\"server_tool_use\",\"id\":\"srvtoolu_2\",\"name\":\"web_search\",\"input\":{},\"caller\":{\"type\":\"code_execution_20260120\",\"tool_id\":\"srvtoolu_1\"}}";
    const found = "{\"type\":\"web_search_tool_result\",\"tool_use_id\":\"srvtoolu_1\",\"content\":[]}";
    const word = "{\"type\":\"text\",\"text\":\"so\"}";
    const both: Item = .{ .model = .{ .text = "", .proof = "[" ++ call ++ "," ++ search ++ "]\ncontainer_7" } };
    const then: Item = .{ .model = .{ .text = "so", .proof = "[" ++ found ++ "," ++ word ++ "]" } };
    const results: Item = .{ .results = &.{.{ .id = "t1", .text = "ok" }} };
    const said: Item = .{ .user = .{ .text = "be quick" } };
    const kept = "[" ++ call ++ "," ++ search ++ "]";
    try eql(kept, try blocks(a, &.{ said, both, results }, 1));
    try eql("container_7", place(&.{ said, both, results }));
    try eql("", place(&.{ said, both, results, said }));
    try eql(kept, try blocks(a, &.{ said, both, results, then, said }, 1));
    try eql("[" ++ found ++ "," ++ word ++ "]", try blocks(a, &.{ said, both, results, then, said }, 3));
    // the user said something while Zinc's tool ran, or stopped there
    try eql("[" ++ call ++ "]", try blocks(a, &.{ said, both, results, said }, 1));
    try eql("[" ++ call ++ "]", try blocks(a, &.{ said, both, results, .{ .model = .{ .text = "x" } }, said }, 1));
    // the reply with the question goes without its blocks (conn.zig, `bare`)
    try eql("[" ++ word ++ "]", try blocks(a, &.{ .{ .model = .{ .text = "" } }, results, then }, 2));
    try eql("[" ++ word ++ "]", try blocks(a, &.{ .{ .model = .{ .text = "", .proof = "[" ++ word ++ "," ++ search ++ "," ++ inner ++ "]" } }, said }, 0));
}
