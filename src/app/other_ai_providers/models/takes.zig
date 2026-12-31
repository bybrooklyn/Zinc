//! What of the user's settings a provider's model gets. /think and the like say it when one is
//! set, also that nothing is sent. The formats write the
//! requests (as_*.zig); the tests hold this to what they send.
const std = @import("std");
const Entry = @import("table.zig").Entry;
const model = @import("model.zig");
const Level = @import("../../../engine/text_generation/thinking/think_level.zig").Level;

pub const Thinks = union(enum) {
    itself, // it decides
    off,
    effort: model.Effort,
    budget: usize, // tokens
    nothing, // it cannot be told
};

pub fn thinks(e: *const Entry, m: *const model.Model, l: Level) Thinks {
    if (l == .auto) return .itself;
    if (e.format == .messages) {
        if (l == .off and (m.can_off or (m.budget and !m.adaptive))) return .off;
        if (!m.adaptive) return if (m.budget) .{ .budget = @max(1024, l.tokens) } else .nothing;
    }
    if (m.effort(l)) |x| return if (x == .none) .off else .{ .effort = x };
    return if (l == .off and m.can_off and e.format == .chat and e.think == .openrouter) .off else .nothing;
}

/// The longest answer that the model can write; 0: not known, and it is not told a number.
pub fn longest(e: *const Entry, m: *const model.Model) usize {
    if (e.format != .messages) return m.out;
    return if (m.out > 0) @min(m.out, 128_000) else 32_000; // (this format has to be told one)
}

pub const Set = enum { temperature, top_p, top_k, presence, frequency, repetition, seed, max };

pub fn takes(e: *const Entry, m: *const model.Model, s: Set) bool {
    return switch (e.format) {
        .chat => s != .top_k and s != .repetition,
        .responses => !e.plan and (s == .max or (m.efforts.len == 0 and (s == .temperature or s == .top_p))),
        .messages => s == .max,
    };
}

const t = std.testing;
const Value = std.json.Value;

fn sent(a: std.mem.Allocator, x: *const @import("../formats/want.zig").Want) !std.json.ObjectMap {
    var out: std.Io.Writer.Allocating = .init(a);
    switch (x.entry.format) {
        .chat => try @import("../formats/as_chat.zig").send(a, &out.writer, x),
        .responses => try @import("../formats/as_responses.zig").send(a, &out.writer, x),
        .messages => try @import("../formats/as_messages.zig").send(a, &out.writer, x),
    }
    return (try std.json.parseFromSliceLeaky(Value, a, out.written(), .{})).object;
}

fn text(o: std.json.ObjectMap, k: []const u8) []const u8 {
    const v = o.get(k) orelse return "";
    return if (v == .string) v.string else "";
}

test "what is said of a setting is what the request holds, in each format" {
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var c: @import("../../terminal_chat/convo.zig").Convo = .init(a);
    try c.add(.{ .role = .user, .content = "hello" });
    const talk = try @import("../formats/prep.zig").talk(a, &c, .{ .by = "p/m" });
    const models = [_]model.Model{
        .{ .id = "plain" },
        .{ .id = "levels", .efforts = &.{ .low, .high, .max } },
        .{ .id = "none", .efforts = &.{ .none, .low, .high } },
        .{ .id = "switch", .can_off = true },
        .{ .id = "claude", .efforts = &.{ .low, .medium, .high, .max }, .adaptive = true, .can_off = true },
        .{ .id = "always", .efforts = &.{ .low, .high }, .adaptive = true },
        .{ .id = "older", .budget = true },
    };
    const entries = [_]Entry{
        .{ .id = "a", .name = "A", .url = "http://a/v1" },
        .{ .id = "b", .name = "B", .url = "http://b/v1", .think = .openrouter },
        .{ .id = "c", .name = "C", .url = "http://c/v1", .format = .messages },
        .{ .id = "d", .name = "D", .url = "http://d/v1", .format = .responses },
        .{ .id = "e", .name = "E", .url = "http://e/v1", .format = .responses, .plan = true },
    };
    for (&entries) |*e| for (&models) |*m| {
        errdefer std.debug.print("{t}, {s}\n", .{ e.format, m.id });
        for ([_]Level{ .auto, .off, .{ .tokens = 512 }, .{ .tokens = 32768 } }) |l| {
            const o = try sent(a, &.{ .model = m, .entry = e, .talk = talk, .level = l });
            const th: std.json.ObjectMap = if (o.get("thinking")) |v| v.object else .empty;
            const re: std.json.ObjectMap = if (o.get("reasoning")) |v| v.object else .empty;
            var how = text(o, "reasoning_effort");
            if (how.len == 0) how = text(re, "effort");
            if (o.get("output_config")) |v| how = text(v.object, "effort");
            const off = std.mem.eql(u8, how, "none") or std.mem.eql(u8, text(th, "type"), "disabled") or re.get("enabled") != null;
            errdefer std.debug.print("level {any}: effort \"{s}\", off {any}\n", .{ l, how, off });
            switch (thinks(e, m, l)) {
                .itself => try t.expect(l == .auto),
                .off => try t.expect(off or (m.budget and th.count() == 0)),
                .effort => |x| try t.expectEqualStrings(@tagName(x), how),
                .budget => |n| try t.expectEqual(@as(i64, @intCast(@min(n, 16_000))), th.get("budget_tokens").?.integer),
                .nothing => try t.expect(how.len == 0 and !off and th.get("budget_tokens") == null),
            }
        }
        const o = try sent(a, &.{ .model = m, .entry = e, .talk = talk, .max = 99, .whole = true, .seed = 3, .params = .{ .temperature = 0.5, .top_p = 0.5, .top_k = 5, .presence_penalty = 0.5, .frequency_penalty = 0.5, .repetition_penalty = 1.5, .given = 0xff } });
        for (std.enums.values(Set)) |s| {
            errdefer std.debug.print("{t}\n", .{s});
            const has = switch (s) {
                .temperature, .top_p, .top_k, .seed => o.get(@tagName(s)) != null,
                .presence => o.get("presence_penalty") != null,
                .frequency => o.get("frequency_penalty") != null,
                .repetition => o.get("repetition_penalty") != null,
                .max => if (o.get("max_output_tokens") orelse o.get("max_tokens")) |v| v.integer == 99 else false,
            };
            try t.expectEqual(takes(e, m, s), has);
        }
    };
}
