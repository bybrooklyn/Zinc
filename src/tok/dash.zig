//! No em or en dashes in a reply ("zinc_no_dash", zn chat): the tokens that hold one cannot be
//! picked. Off inside a tool call and a code block, where the text has to be exact. The model
//! goes on from the full stop or comma it takes instead, so the sentence stays whole.
const std = @import("std");
const Tokenizer = @import("bpe.zig").Tokenizer;

/// Sorted: the tokens with a dash in them, and those that end in its first two bytes.
var ids: []const u32 = &.{};
/// Tokens with ``` in them.
var fences: []const u32 = &.{};
var open: u32 = none;
var close: u32 = none;
const none = std.math.maxInt(u32);

/// Once, for the model's tokenizer. `a` keeps the lists.
pub fn init(a: std.mem.Allocator, tok: *const Tokenizer) !void {
    var d: std.ArrayList(u32) = .empty;
    var f: std.ArrayList(u32) = .empty;
    for (tok.id_to_bytes, 0..) |b, i| {
        if (std.mem.indexOf(u8, b, "\u{2014}") != null or std.mem.indexOf(u8, b, "\u{2013}") != null or std.mem.endsWith(u8, b, "\xe2\x80")) try d.append(a, @intCast(i));
        if (std.mem.indexOf(u8, b, "```") != null) try f.append(a, @intCast(i));
    }
    ids = d.items;
    fences = f.items;
    open = tok.special_to_id.get("<tool_call>") orelse none;
    close = tok.special_to_id.get("</tool_call>") orelse none;
}

/// Where a reply is: it follows the tokens as they come.
pub const State = struct {
    call: bool = false,
    code: bool = false,

    pub fn add(s: *State, id: u32) void {
        if (id == open) s.call = true else if (id == close) s.call = false else if (!s.call and has(fences, id)) s.code = !s.code;
    }

    /// What cannot come next.
    pub fn banned(s: State) []const u32 {
        return if (s.call or s.code) &.{} else ids;
    }
};

pub fn has(list: []const u32, id: u32) bool {
    return std.sort.binarySearch(u32, list, id, struct {
        fn order(k: u32, v: u32) std.math.Order {
            return std.math.order(k, v);
        }
    }.order) != null;
}

/// For tests: lists of their own.
pub fn set(d: []const u32, f: []const u32, o: u32, c: u32) void {
    ids = d;
    fences = f;
    open = o;
    close = c;
}

test "no dashes in prose; in a call and in a code block they may be written" {
    defer set(&.{}, &.{}, none, none);
    set(&.{ 3, 7 }, &.{9}, 20, 21);
    var s: State = .{};
    for ([_]struct { u32, usize }{ .{ 1, 2 }, .{ 20, 0 }, .{ 9, 0 }, .{ 21, 2 }, .{ 9, 0 }, .{ 5, 0 }, .{ 9, 2 } }) |t| {
        s.add(t[0]);
        try std.testing.expectEqual(t[1], s.banned().len);
    }
}
