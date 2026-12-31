//! How hard a model thinks, set for that model and kept for it (providers.json): the steps it has,
//! from the least to the most, and the one it is at. /think stays what it is, for one chat.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Who = @import("who.zig").Who;
const Convo = @import("../convo.zig").Convo;
const tl = @import("../../../engine/text_generation/thinking/think_level.zig");
const takes = @import("../../other_ai_providers/models/takes.zig");
const Entry = @import("../../other_ai_providers/models/table.zig").Entry;
const model = @import("../../other_ai_providers/models/model.zig");
const Model = model.Model;

/// Whose thinking it is; null: Zinc's own model.
pub const Of = ?struct { e: *const Entry, m: *const Model };

/// From the least to the most, and "auto" before them: nothing is said to the model then. Empty: it
/// cannot be told.
pub fn steps(a: Allocator, x: Of) ![]const tl.Level {
    var out: std.ArrayList(tl.Level) = .empty;
    const o = x orelse return &.{ .auto, .off, .{ .tokens = tl.low }, .{ .tokens = tl.medium }, .{ .tokens = tl.high }, .{ .tokens = tl.xhigh }, .{ .tokens = tl.max } };
    try out.append(a, .auto);
    if (takes.thinks(o.e, o.m, .off) == .off) try out.append(a, .off);
    const before = out.items.len;
    for (std.enums.values(model.Effort)) |y| {
        const l = level(y) orelse continue;
        switch (takes.thinks(o.e, o.m, l)) {
            .effort => |z| if (z == y) try out.append(a, l),
            .budget => if (y != .minimal and y != .max) try out.append(a, l),
            else => {},
        }
    }
    return if (out.items.len > @max(before, 1)) out.items else &.{};
}

fn level(e: model.Effort) ?tl.Level {
    return switch (e) {
        .none => null,
        .minimal => .{ .tokens = 256 },
        .low => .{ .tokens = tl.low },
        .medium => .{ .tokens = tl.medium },
        .high => .{ .tokens = tl.high },
        .xhigh => .{ .tokens = tl.xhigh },
        .max => .{ .tokens = tl.max },
    };
}

/// Which of `s` the model is at when the chat is set to `l`.
pub fn at(x: Of, s: []const tl.Level, l: tl.Level) ?usize {
    for (s, 0..) |y, i| if (if (x) |o| std.meta.eql(takes.thinks(o.e, o.m, y), takes.thinks(o.e, o.m, l)) else std.meta.eql(y, l)) return i;
    return null;
}

pub fn name(buf: []u8, l: tl.Level) []const u8 {
    return switch (l) {
        .tokens => |n| if (n == 256) "minimal" else tl.name(buf, l),
        else => tl.name(buf, l),
    };
}

/// The same on screen: one that can only be switched on and off has a level for "on" (ollama.zig, levels).
pub fn shown(buf: []u8, x: Of, l: tl.Level) []const u8 {
    if (x) |o| if (l == .tokens and std.mem.eql(model.Effort, o.m.efforts, &.{ .none, .medium })) return "on";
    return name(buf, l);
}

/// What `by` thinks at now: as the chat does when it has the chat, else as it would.
pub fn now(w: *const Who, cv: *const Convo, by: []const u8) tl.Level {
    return if (std.mem.eql(u8, answers(w), by)) cv.think else of(w, by, w.general orelse cv.think);
}

/// Its own setting, else the chat's.
fn of(w: *const Who, by: []const u8, chat: tl.Level) tl.Level {
    const s = w.s.d.level(by) orelse return chat;
    return if (std.mem.eql(u8, s, "minimal")) .{ .tokens = 256 } else tl.parse(s) orelse chat;
}

/// One step up (`more`) or down for the model `by`; it stops at the ends. It is kept, and where
/// that model has the chat it holds from the next message on.
pub fn turn(w: *Who, cv: *Convo, by: []const u8, x: Of, more: bool) !void {
    var ar: std.heap.ArenaAllocator = .init(w.ar.child_allocator);
    defer ar.deinit();
    const s = try steps(ar.allocator(), x);
    if (s.len == 0) return;
    const i = at(x, s, now(w, cv, by)) orelse 0;
    const l = s[if (more) @min(i + 1, s.len - 1) else i -| 1];
    var b: [24]u8 = undefined;
    try w.s.think(by, name(&b, l));
    if (std.mem.eql(u8, answers(w), by)) {
        if (w.general == null) w.general = cv.think;
        cv.think = l;
    }
}

/// The name of who has the chat, as settings are kept by it.
fn answers(w: *const Who) []const u8 {
    return if (w.now.load(.acquire)) |c| c.by else @import("who.zig").zinc;
}

/// Another model has the chat: it thinks as it was set to, and one without a setting as the chat
/// did before.
pub fn follow(w: *Who, cv: *Convo) void {
    const by = answers(w);
    if (w.s.d.level(by) != null) {
        if (w.general == null) w.general = cv.think;
        cv.think = of(w, by, cv.think);
    } else if (w.general) |g| {
        cv.think = g;
        w.general = null;
    }
}

const t = std.testing;

test "thinks: the steps a model has, in each kind of telling" {
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const chat: Entry = .{ .id = "o", .name = "O", .url = "http://o/v1" };
    const msgs: Entry = .{ .id = "a", .name = "A", .url = "http://a/v1", .format = .messages };
    for ([_]struct { *const Entry, Model, []const u8 }{
        .{ &msgs, .{ .id = "claude", .efforts = &.{ .low, .medium, .high, .xhigh, .max }, .adaptive = true }, "auto low medium high xhigh max" },
        .{ &msgs, .{ .id = "haiku", .efforts = &.{ .low, .high }, .adaptive = true, .can_off = true }, "auto off low high" },
        .{ &msgs, .{ .id = "older", .budget = true }, "auto off low medium high xhigh" },
        .{ &chat, .{ .id = "glm", .efforts = &.{ .none, .high, .max } }, "auto off high max" },
        .{ &chat, .{ .id = "gem", .efforts = &.{ .minimal, .low, .medium, .high } }, "auto minimal low medium high" },
        .{ &chat, .{ .id = "plain" }, "" },
    }) |x| {
        var out: std.ArrayList(u8) = .empty;
        const o: Of = .{ .e = x[0], .m = &x[1] };
        const s = try steps(a, o);
        for (s, 0..) |l, i| {
            var b: [24]u8 = undefined;
            try out.print(a, "{s}{s}", .{ if (i > 0) " " else "", name(&b, l) });
            try t.expectEqual(i, at(o, s, l).?); // and each is found again
        }
        try t.expectEqualStrings(x[2], out.items);
    }
    var b: [24]u8 = undefined;
    try t.expectEqualStrings("on", shown(&b, .{ .e = &chat, .m = &.{ .id = "x", .efforts = &.{ .none, .medium } } }, .{ .tokens = tl.medium }));
    const own = try steps(a, null);
    try t.expect(at(null, own, .auto).? == 0 and at(null, own, .{ .tokens = tl.high }).? == 4 and at(null, own, .{ .tokens = 3000 }) == null);
}
