//! A provider's reply as it comes in, whatever the format: text and thinking go on to the
//! screen at once, calls are put together from their pieces, and at the end stands what it
//! used and how it ended.
const std = @import("std");
const turn = @import("../chat/turn.zig");
const Usage = @import("model.zig").Usage;
const Allocator = std.mem.Allocator;
const deep = @import("../../sys/json_deep.zig");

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

pub const End = enum { none, stop, length, refused, full };

/// What a provider says went wrong. `kind` is its own word for it.
pub const Fault = struct { status: u16 = 0, kind: []const u8 = "", say: []const u8 = "" };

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
    end: End = .none,
    done: bool = false, // the stream came to its proper end
    fault: ?Fault = null,
    in_tag: enum { unknown, inside, no } = .unknown, // "<think>" in the text (local servers)
    tag: std.ArrayList(u8) = .empty,

    pub fn init(a: Allocator, sink: turn.Sink) Got {
        return .{ .a = a, .ev = a, .sink = sink, .proof = .init(a) };
    }

    /// Something reached the user: the request cannot be made again behind their back.
    pub fn begun(g: *const Got) bool {
        return g.text.items.len + g.think.items.len + g.parts.items.len + g.tag.items.len > 0;
    }

    /// It has begun to think, and may show nothing of it for a while.
    pub fn thinks(g: *Got) !void {
        try g.sink.thinking(g.sink.ctx, "");
    }

    pub fn ponder(g: *Got, s: []const u8) !void {
        if (s.len == 0) return;
        try g.think.appendSlice(g.a, s);
        try g.sink.thinking(g.sink.ctx, s);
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
    }

    /// What was held back for a tag, at the end.
    pub fn flush(g: *Got) !void {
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
        if (g.sink.writing) |f| f(g.sink.ctx, p.name, p.file(), std.mem.count(u8, p.args.items, "\\n") + 1, p.args.items.len / 4);
    }

    pub fn wrong(g: *Got, status: u16, data: []const u8) !void {
        g.fault = faultOf(g.a, status, try g.a.dupe(u8, data));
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
    const v = @import("../../sys/json_fast.zig").parse(a, s) catch return null;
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
pub fn int(o: Obj, k: []const u8) ?usize {
    const v = o.get(k) orelse return null;
    return switch (v) {
        .integer => |i| if (i >= 0) @intCast(i) else null,
        .float => |f| if (f >= 0 and f < 1e15) @intFromFloat(f) else null,
        else => null,
    };
}
pub fn num(o: Obj, k: []const u8) ?f64 {
    const v = o.get(k) orelse return null;
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .string, .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

/// An error's body, in any of the forms they come in.
pub fn faultOf(a: Allocator, status: u16, body: []const u8) Fault {
    var f: Fault = .{ .status = status };
    if (deep.tooDeep(body)) return f;
    const root = std.json.parseFromSliceLeaky(Value, a, body, .{}) catch return f;
    const o = switch (root) {
        .object => |o| o,
        .array => |l| if (l.items.len > 0 and l.items[0] == .object) l.items[0].object else return f, // Google
        else => return f,
    };
    if (obj(o, "error")) |e| {
        f.say = str(e, "message");
        for ([_][]const u8{ "code", "type", "status" }) |k| if (f.kind.len == 0) {
            f.kind = str(e, k);
        };
        // OpenRouter: what the provider behind it said
        if (obj(e, "metadata")) |m| {
            const raw = str(m, "raw");
            if (raw.len > 0) {
                const in = faultOf(a, status, raw);
                f.say = if (in.say.len > 0) in.say else raw;
            }
            if (f.kind.len == 0) f.kind = str(m, "error_type");
        }
    } else {
        for ([_][]const u8{ "error", "message", "detail", "msg" }) |k| if (f.say.len == 0) {
            f.say = str(o, k);
        };
        f.kind = str(o, "code");
    }
    return f;
}

pub const quiet = struct {
    fn no(_: *anyopaque) bool {
        return false;
    }
    fn put(_: *anyopaque, _: []const u8) anyerror!void {}
    var x: u8 = 0;
    /// A sink that shows nothing and never stops.
    pub const sink: turn.Sink = .{ .ctx = &x, .thinking = put, .text = put, .stop = no };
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

test "got: errors in the forms they come in" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][3][]const u8{
        .{ "{\"error\":{\"message\":\"No auth\",\"code\":401}}", "No auth", "" },
        .{ "{\"error\":{\"message\":\"Used up\",\"type\":\"x\",\"code\":\"insufficient_quota\"}}", "Used up", "insufficient_quota" },
        .{ "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}", "Overloaded", "overloaded_error" },
        .{ "{\"detail\":\"not here\"}", "not here", "" },
        .{ "[{\"error\":{\"code\":400,\"message\":\"API key not valid\",\"status\":\"INVALID_ARGUMENT\"}}]", "API key not valid", "INVALID_ARGUMENT" },
        .{ "{\"error\":{\"message\":\"Provider returned error\",\"code\":429,\"metadata\":{\"raw\":\"{\\\"error\\\":{\\\"message\\\":\\\"slow down\\\"}}\"}}}", "slow down", "" },
        .{ "<html>", "", "" },
    }) |x| {
        const f = faultOf(a, 400, x[0]);
        try std.testing.expectEqualStrings(x[1], f.say);
        try std.testing.expectEqualStrings(x[2], f.kind);
    }
}
