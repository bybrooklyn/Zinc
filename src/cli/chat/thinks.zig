//! How hard a model thinks, set for that model and kept for it (providers.json): the steps it has,
//! from the least to the most, and the one it is at. /think stays what it is, for one chat.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Who = @import("who.zig").Who;
const Convo = @import("convo.zig").Convo;
const tl = @import("../../tok/think_level.zig");
const takes = @import("../providers/takes.zig");
const Entry = @import("../providers/table.zig").Entry;
const model = @import("../providers/model.zig");
const Model = model.Model;

/// "auto" first (nothing is said to it, and it thinks as it is made to), then off where it can be,
/// then what it has. Empty: it cannot be told.
pub fn steps(a: Allocator, e: *const Entry, m: *const Model) ![]const tl.Level {
    var out: std.ArrayList(tl.Level) = .empty;
    try out.append(a, .auto);
    if (takes.thinks(e, m, .off) == .off) try out.append(a, .off);
    for (std.enums.values(model.Effort)) |x| {
        const l = level(x) orelse continue;
        switch (takes.thinks(e, m, l)) {
            .effort => |y| if (y == x) try out.append(a, l),
            .budget => if (x != .minimal and x != .max) try out.append(a, l),
            else => {},
        }
    }
    return if (out.items.len > 1) out.items else &.{};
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
pub fn at(e: *const Entry, m: *const Model, s: []const tl.Level, l: tl.Level) ?usize {
    const now = takes.thinks(e, m, l);
    for (s, 0..) |x, i| if (std.meta.eql(takes.thinks(e, m, x), now)) return i;
    return null;
}

pub fn name(buf: []u8, l: tl.Level) []const u8 {
    return switch (l) {
        .tokens => |n| if (n == 256) "minimal" else tl.name(buf, l),
        else => tl.name(buf, l),
    };
}

/// What `by` thinks at: its own setting, else the chat's.
pub fn of(w: *const Who, by: []const u8, chat: tl.Level) tl.Level {
    const s = w.s.d.level(by) orelse return chat;
    return if (std.mem.eql(u8, s, "minimal")) .{ .tokens = 256 } else tl.parse(s) orelse chat;
}

/// One step up (`more`) or down for the model `by`; it stops at the ends. It is kept, and where
/// that model has the chat it holds from the next message on.
pub fn turn(w: *Who, cv: *Convo, by: []const u8, e: *const Entry, m: *const Model, more: bool) !void {
    var ar: std.heap.ArenaAllocator = .init(w.ar.child_allocator);
    defer ar.deinit();
    const s = try steps(ar.allocator(), e, m);
    if (s.len == 0) return;
    const active = if (w.now.load(.acquire)) |c| std.mem.eql(u8, c.by, by) else false;
    const chat = if (active or w.general == null) cv.think else w.general.?;
    const i = at(e, m, s, if (active) cv.think else of(w, by, chat)) orelse 0;
    const l = s[if (more) @min(i + 1, s.len - 1) else i -| 1];
    var b: [24]u8 = undefined;
    try w.s.think(by, name(&b, l));
    if (active) {
        if (w.general == null) w.general = cv.think;
        cv.think = l;
    }
}

/// Another model has the chat: it thinks as it was set to, and one without a setting as the chat
/// did before.
pub fn follow(w: *Who, cv: *Convo) void {
    const by = if (w.now.load(.acquire)) |c| c.by else "";
    if (by.len > 0 and w.s.d.level(by) != null) {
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
        const s = try steps(a, x[0], &x[1]);
        for (s, 0..) |l, i| {
            var b: [24]u8 = undefined;
            try out.print(a, "{s}{s}", .{ if (i > 0) " " else "", name(&b, l) });
            try t.expectEqual(i, at(x[0], &x[1], s, l).?); // and each is found again
        }
        try t.expectEqualStrings(x[2], out.items);
    }
}
