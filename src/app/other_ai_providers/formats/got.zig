//! A provider's reply as it comes in, whatever the format: text and thinking go on to the
//! screen at once, calls are put together from their pieces, and at the end stands what it
//! used and how it ended.
const std = @import("std");
const turn = @import("../../terminal_chat/turn.zig");
const Ratio = @import("../models/ratio.zig").Ratio;
const Usage = @import("../models/model.zig").Usage;
const Allocator = std.mem.Allocator;
const deep = @import("../../../server/api/formats/json_deep.zig");
const fault_zig = @import("../connection/fault.zig");
const Fault = fault_zig.Fault;

pub const Part = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    args: std.ArrayList(u8) = .empty,
    extra: ?std.json.Value = null, // what else stood at the call and has to go back with it

    /// The file, when its name is written already.
    fn file(p: *const Part) []const u8 {
        const s = p.args.items[0..@min(p.args.items.len, 600)];
        const k = std.mem.indexOf(u8, s, "\"path\"") orelse return "";
        const q = std.mem.indexOfScalarPos(u8, s, k + 6, '"') orelse return "";
        const e = std.mem.indexOfScalarPos(u8, s, q + 1, '"') orelse return "";
        return s[q + 1 .. e];
    }
};

/// `pause`: the provider's own tools took long. It goes on when the reply so far is sent back.
pub const End = enum { none, stop, length, full, pause };

pub const Got = struct {
    a: Allocator, // for the whole reply
    ev: Allocator, // for one event: what is to stay is copied into `a`
    sink: turn.Sink,
    text: std.ArrayList(u8) = .empty,
    think: std.ArrayList(u8) = .empty,
    parts: std.ArrayList(Part) = .empty,
    /// what goes back to the provider with this reply, as JSON; its format knows how
    proof: std.Io.Writer.Allocating,
    use: Usage = .{},
    search: @import("searches.zig").Searches = .{}, // with a tool of the provider's own
    had: usize = 0, // of a reply that goes on after a pause: `size` when it did
    thought: usize = 0, // tokens of its thinking, where the provider tells them on the way
    ratio: *const Ratio = &@import("../models/ratio.zig").any, // how long its tokens are
    raw: bool = false, // `think` is all of its thinking, not titles or a summary of it
    end: End = .none,
    done: bool = false, // the stream came to its proper end
    fault: ?Fault = null,
    no: std.ArrayList(u8) = .empty, // "I cannot help with that", sent apart from the answer
    in_tag: enum { unknown, inside, no } = .unknown, // "<think>" in the text (local servers)
    tag: std.ArrayList(u8) = .empty,

    pub fn init(a: Allocator, sink: turn.Sink) Got {
        return .{ .a = a, .ev = a, .sink = sink, .proof = .init(a) };
    }

    /// Something reached the user: the request cannot be made again behind their back.
    pub fn begun(g: *const Got) bool {
        return g.size() > g.had;
    }

    pub fn size(g: *const Got) usize {
        return g.text.items.len + g.think.items.len + g.parts.items.len + g.tag.items.len + g.search.list.items.len;
    }

    /// Tokens it has written so far, about. A reply that breaks off has no other count.
    pub fn wrote(g: *const Got) usize {
        var n = g.text.items.len + g.search.written + if (g.raw and g.thought == 0) g.think.items.len else 0;
        for (g.parts.items) |*p| n += p.args.items.len;
        return g.thought + g.ratio.tokens(n);
    }

    /// A whole reply shows how long this model's tokens are.
    pub fn teach(g: *const Got, ratio: *Ratio) void {
        // (it thought, and nobody says how much of it that was)
        if (g.search.written > 0 or (g.use.thought == null and g.thought + g.think.items.len > 0)) return;
        var n = g.text.items.len;
        for (g.parts.items) |*p| n += p.args.items.len;
        ratio.learn(n, g.parts.items.len, g.use.out -| (g.use.thought orelse 0));
    }

    pub fn count(g: *const Got) void {
        if (g.sink.wrote) |f| f(g.sink.ctx, g.wrote());
    }

    /// It has begun to think, and may show nothing of it for a while.
    pub fn thinks(g: *Got) !void {
        try g.sink.thinking(g.sink.ctx, "");
    }

    pub fn ponder(g: *Got, s: []const u8) !void {
        if (s.len == 0) return;
        try g.think.appendSlice(g.a, s);
        try g.sink.thinking(g.sink.ctx, s);
        g.count();
    }

    pub fn say(g: *Got, s: []const u8) anyerror!void {
        if (s.len == 0) return;
        switch (g.in_tag) {
            .no => return g.put(if (g.text.items.len == 0 and g.think.items.len > 0) std.mem.trimStart(u8, s, "\r\n") else s),
            .unknown => {
                try g.tag.appendSlice(g.a, s);
                const t = std.mem.trimStart(u8, g.tag.items, " \r\n");
                const open = "<think>";
                if (t.len < open.len and std.mem.startsWith(u8, open, t)) return; // it may become one
                const all = try g.a.dupe(u8, if (std.mem.startsWith(u8, t, open)) t[open.len..] else g.tag.items);
                g.in_tag = if (std.mem.startsWith(u8, t, open)) .inside else .no;
                g.tag.clearRetainingCapacity();
                return g.say(all);
            },
            .inside => {
                try g.tag.appendSlice(g.a, s);
                const close = "</think>";
                if (std.mem.indexOf(u8, g.tag.items, close)) |i| {
                    const all = try g.a.dupe(u8, g.tag.items);
                    g.tag.clearRetainingCapacity();
                    g.in_tag = .no;
                    try g.ponder(all[0..i]);
                    return g.say(all[i + close.len ..]);
                }
                // its end may be cut in two
                var keep: usize = @min(close.len - 1, g.tag.items.len);
                while (keep > 0 and !std.mem.startsWith(u8, close, g.tag.items[g.tag.items.len - keep ..])) keep -= 1;
                const n = g.tag.items.len - keep;
                const now = try g.a.dupe(u8, g.tag.items[0..n]);
                g.tag.replaceRangeAssumeCapacity(0, n, &.{});
                return g.ponder(now);
            },
        }
    }

    fn put(g: *Got, s: []const u8) !void {
        if (s.len == 0) return;
        try g.text.appendSlice(g.a, s);
        try g.sink.text(g.sink.ctx, s);
        g.count();
    }

    /// What was held back for a tag, at the end.
    pub fn flush(g: *Got) !void {
        if (g.no.items.len > 0 and g.fault == null) { // the model's own words, and no safety system's: an answer
            const words = try g.a.dupe(u8, g.no.items);
            g.no.clearRetainingCapacity();
            try g.say(words);
        }
        const rest = try g.a.dupe(u8, g.tag.items);
        g.tag.clearRetainingCapacity();
        if (rest.len == 0) return;
        if (g.in_tag == .inside) try g.ponder(rest) else try g.put(rest);
    }

    /// The part `i`, made when it is new.
    pub fn part(g: *Got, i: usize) !*Part {
        if (i > 255) return error.BrokenOff;
        while (g.parts.items.len <= i) try g.parts.append(g.a, .{});
        return &g.parts.items[i];
    }

    pub fn write(g: *Got, p: *Part, s: []const u8) !void {
        try p.args.appendSlice(g.a, s);
        if (g.sink.writing) |f| f(g.sink.ctx, p.name, p.file(), std.mem.count(u8, p.args.items, "\\n") + 1, g.ratio.tokens(p.args.items.len));
        g.count();
    }

    /// An error that stands inside of the reply.
    pub fn wrong(g: *Got, data: []const u8) !void {
        g.fault = try fault_zig.of(g.a, 0, try g.a.dupe(u8, data), .{});
    }

    /// It ended with `word`, which is no good end.
    pub fn broke(g: *Got, kind: fault_zig.Kind, word: []const u8, why: []const u8, words: []const u8) !void {
        if (g.fault != null) return;
        const w = try g.a.dupe(u8, word);
        const plain = std.mem.eql(u8, word, "content_filter") or std.mem.eql(u8, word, "refusal");
        g.fault = .{ .kind = kind, .word = w, .why = if (why.len > 0 or plain or kind != .refused) try g.a.dupe(u8, why) else w, .say = try g.a.dupe(u8, if (words.len > 0) words else g.no.items) };
    }
};

// ---- reading JSON ----

pub const Value = std.json.Value;
pub const Obj = std.json.ObjectMap;

pub fn parse(a: Allocator, s: []const u8) ?Obj {
    if (deep.tooDeep(s)) return null;
    const v = std.json.parseFromSliceLeaky(Value, a, s, .{ .allocate = .alloc_always }) catch return null;
    return if (v == .object) v.object else null;
}
/// The same for one event: its text is still there while it is looked at.
pub fn event(a: Allocator, s: []const u8) ?Obj {
    if (deep.tooDeep(s)) return null;
    const v = @import("../../../server/api/formats/json_fast.zig").parse(a, s) catch return null;
    return if (v == .object) v.object else null;
}
/// A copy that stays.
pub fn own(a: Allocator, v: Value) !Value {
    return std.json.parseFromSliceLeaky(Value, a, try std.json.Stringify.valueAlloc(a, v, .{}), .{});
}
pub fn str(o: Obj, k: []const u8) []const u8 {
    const v = o.get(k) orelse return "";
    return if (v == .string) v.string else "";
}
pub fn obj(o: Obj, k: []const u8) ?Obj {
    const v = o.get(k) orelse return null;
    return if (v == .object) v.object else null;
}
pub fn list(o: Obj, k: []const u8) []const Value {
    const v = o.get(k) orelse return &.{};
    return if (v == .array) v.array.items else &.{};
}
/// A count or a size; one past 1e15 is none, so that no sum of some goes past its type.
pub fn int(o: Obj, k: []const u8) ?usize {
    const v = o.get(k) orelse return null;
    return switch (v) {
        .integer => |i| if (i >= 0 and i < 1_000_000_000_000_000) @intCast(i) else null,
        .float => |f| if (f >= 0 and f < 1e15) @intFromFloat(f) else null,
        else => null,
    };
}
pub fn num(o: Obj, k: []const u8) ?f64 {
    const v = o.get(k) orelse return null;
    const x = switch (v) {
        .integer => |i| @as(f64, @floatFromInt(i)),
        .float => |f| f,
        .string, .number_string => |s| std.fmt.parseFloat(f64, s) catch return null,
        else => return null,
    };
    return if (std.math.isFinite(x)) x else null; // ("nan" is a number to parseFloat, and no price)
}
/// `usage.opencode.allowance`: dollars of OpenCode Go's monthly plan limit that this reply used.
pub fn allowance(u: Obj) ?f64 {
    const o = obj(u, "opencode") orelse return null;
    return num(o, "allowance");
}

pub const quiet = struct {
    fn no(_: *anyopaque) bool {
        return false;
    }
    fn put(_: *anyopaque, _: []const u8) anyerror!void {}
    var x: u8 = 0;
    /// A sink that shows nothing and never stops.
    pub const sink: turn.Sink = .{ .ctx = &x, .thinking = put, .text = put, .stop = no, .again = turn.unseen };
};

test "got: thinking in tags is thinking, in pieces of any size" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][3][]const u8{
        .{ "<think>\nhm < 3 </think>\n\nYes.", "\nhm < 3 ", "Yes." },
        .{ "Plain <think> in it", "", "Plain <think> in it" },
        .{ "<thin", "", "<thin" },
        .{ "<think>never ends </thi", "never ends </thi", "" },
    }) |x| for ([_]usize{ 1, 2, 5, 99 }) |k| {
        var g: Got = .init(a, quiet.sink);
        var i: usize = 0;
        while (i < x[0].len) : (i += k) try g.say(x[0][i..@min(x[0].len, i + k)]);
        try g.flush();
        try std.testing.expectEqualStrings(x[1], g.think.items);
        try std.testing.expectEqualStrings(x[2], g.text.items);
    };
}

test "got: a price that is no number is none" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const o = parse(ar.allocator(), "{\"a\":\"nan\",\"b\":\"inf\",\"c\":\"0.5\",\"d\":2}").?;
    try std.testing.expect(num(o, "a") == null and num(o, "b") == null and num(o, "c").? == 0.5 and num(o, "d").? == 2);
}
