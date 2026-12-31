//! No em or en dashes in a reply ("zinc_no_dash", zn chat): the tokens that hold one cannot be
//! picked. Off inside a tool call and a code block, where the text has to be exact. The model
//! goes on from the full stop or comma it takes instead, so the sentence stays whole. Kept from
//! its token, it spells the dash in single bytes (E2, 80, 94): the second one is barred too.
const std = @import("std");
const Tokenizer = @import("../../tokenizer/bpe.zig").Tokenizer;

/// Sorted: the tokens with a dash in them, and those that end in its first two bytes.
var ids: []const u32 = &.{};
/// Sorted: tokens that end in a dash's first byte, and those that go on from it.
var firsts: []const u32 = &.{};
var seconds: []const u32 = &.{};
/// Tokens with ``` in them.
var fences: []const u32 = &.{};
var open: u32 = none;
var close: u32 = none;
var thought: u32 = none; // </think>
const none = std.math.maxInt(u32);

/// Once, for the model's tokenizer. `a` keeps the lists.
pub fn init(a: std.mem.Allocator, tok: *const Tokenizer) !void {
    var d: std.ArrayList(u32) = .empty;
    var f: std.ArrayList(u32) = .empty;
    var e: std.ArrayList(u32) = .empty;
    var g: std.ArrayList(u32) = .empty;
    var t: std.ArrayList(u8) = .empty;
    defer t.deinit(a);
    for (0..tok.id_to_bytes.len) |i| {
        t.clearRetainingCapacity(); // decoded: the vocabulary spells a dash "\u{e2}\u{122}\u{136}"
        try tok.appendDecodedToken(a, &t, @intCast(i));
        const b = t.items;
        if (std.mem.indexOf(u8, b, "\u{2014}") != null or std.mem.indexOf(u8, b, "\u{2013}") != null or std.mem.endsWith(u8, b, "\xe2\x80")) try d.append(a, @intCast(i));
        if (std.mem.indexOf(u8, b, "```") != null) try f.append(a, @intCast(i));
        if (std.mem.endsWith(u8, b, "\xe2")) try e.append(a, @intCast(i));
        if (std.mem.eql(u8, b, "\x80") or std.mem.startsWith(u8, b, "\x80\x93") or std.mem.startsWith(u8, b, "\x80\x94")) try g.append(a, @intCast(i));
    }
    ids = d.items;
    fences = f.items;
    firsts = e.items;
    seconds = g.items;
    open = tok.special_to_id.get("<tool_call>") orelse none;
    close = tok.special_to_id.get("</tool_call>") orelse none;
    thought = tok.special_to_id.get("</think>") orelse none;
}

/// Where a reply is: it follows the tokens as they come.
pub const State = struct {
    call: bool = false,
    code: bool = false,
    half: bool = false, // the last token ended in E2

    pub fn add(s: *State, id: u32) void {
        s.half = has(firsts, id);
        if (id == thought) s.code = false; // a block left open in the thinking ends with it
        if (id == open) s.call = true else if (id == close) s.call = false else if (!s.call and has(fences, id)) s.code = !s.code;
    }

    /// What cannot come next.
    pub fn banned(s: State) []const u32 {
        return if (s.call or s.code) &.{} else if (s.half) seconds else ids;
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

test "a dash is not spelled in bytes either" {
    defer {
        firsts = &.{};
        seconds = &.{};
        set(&.{}, &.{}, none, none);
    }
    set(&.{3}, &.{}, 20, 21);
    firsts = &.{ 5, 6 };
    seconds = &.{8};
    var s: State = .{};
    s.add(6);
    try std.testing.expectEqualSlices(u32, &.{8}, s.banned());
    s.add(9); // another character that begins so
    try std.testing.expectEqualSlices(u32, &.{3}, s.banned());
    s.add(20);
    s.add(6); // in a call it may stand
    try std.testing.expectEqual(@as(usize, 0), s.banned().len);
}

test "a code block that the thinking left open does not let dashes into the answer" {
    defer {
        thought = none;
        set(&.{}, &.{}, none, none);
    }
    set(&.{3}, &.{9}, 20, 21);
    thought = 30;
    var s: State = .{};
    s.add(9);
    try std.testing.expectEqual(@as(usize, 0), s.banned().len);
    s.add(30);
    try std.testing.expectEqual(@as(usize, 1), s.banned().len);
}

test "the lists from a vocabulary as the model's file has it" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    defer {
        firsts = &.{};
        seconds = &.{};
        thought = none;
        set(&.{}, &.{}, none, none);
    }
    const tok = try Tokenizer.loadHuggingFaceJson(ar.allocator(),
        \\{"model":{"type":"BPE","vocab":{"\u0120":11,"a":0,"\u00e2\u0122\u0136":1,"\u0120\u00e2\u0122\u0136":2,"\u0120\u00e2":3,"\u0122":4,"```":5,"\u0136":6,"-":7},"merges":[]},
        \\ "added_tokens":[{"id":8,"content":"<tool_call>"},{"id":9,"content":"</tool_call>"},{"id":10,"content":"</think>"}]}
    );
    try init(ar.allocator(), &tok);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2 }, ids);
    try std.testing.expectEqualSlices(u32, &.{3}, firsts);
    try std.testing.expectEqualSlices(u32, &.{4}, seconds);
    try std.testing.expectEqualSlices(u32, &.{5}, fences);
    try std.testing.expect(open == 8 and close == 9 and thought == 10);
}
