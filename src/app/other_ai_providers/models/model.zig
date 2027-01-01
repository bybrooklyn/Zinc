//! What is known of a provider's model: its sizes, whether it sees, takes a video or hears,
//! how it can be told to think, and what it costs.
const std = @import("std");
const Level = @import("../../../engine/text_generation/thinking/think_level.zig").Level;

pub const Effort = enum { none, minimal, low, medium, high, xhigh, max };

/// Dollars for a million tokens.
pub const Price = struct { in: f64 = 0, out: f64 = 0, read: f64 = 0, write: f64 = 0 };

pub const Usage = struct {
    fresh: usize = 0, // tokens read anew
    read: usize = 0, // and from its cache
    write: usize = 0, // and written into it
    hour: usize = 0, // so many of those for an hour, the others for five minutes
    out: usize = 0,
    thought: ?usize = null, // so many of those were thinking, when the provider says it
    cost: ?f64 = null, // dollars, when the provider says so itself
    allowance: ?f64 = null, // dollars of a plan's limit, where the provider says so itself (OpenCode Go)
    again: usize = 0, // of `read`: only since its own search ran inside of the reply, and it read all of it once more
    searches: usize = 0, // of its own, each paid for by itself

    /// How long the chat was that it read.
    pub fn once(u: Usage) usize {
        return u.all() - @min(u.again, u.all());
    }

    pub fn all(u: Usage) usize {
        return u.fresh + u.read + u.write;
    }
};

pub const Model = struct {
    id: []const u8,
    name: []const u8 = "",
    ctx: usize = 0, // 0: not known
    out: usize = 0,
    eyes: bool = false,
    video: bool = false, // as a video, not as frames: only where its list says so
    audio: bool = false, // it can hear: only where its list says so
    efforts: []const Effort = &.{}, // empty: it is not told how much to think
    can_off: bool = false, // its thinking can be turned off
    adaptive: bool = false, // Claude that decides itself how much to think
    budget: bool = false, // older Claude: a number of tokens to think
    search: ?bool = null, // Anthropic searches the web for it; null: its list does not say
    sorts: ?bool = null, // and its code can search (own_search.zig)
    price: ?Price = null,
    over: ?struct { at: usize, price: Price } = null, // a longer request costs this instead
    family: []const u8 = "", // "claude-opus": what its maker goes on with under new numbers
    made: u32 = 0, // the day it came out, 20261224; 0: not known
    rank: u32 = 0, // 1: the one that is used most, where the provider says so
    most: usize = 0, // the longest context it can have, where its server may give it less (Ollama)
    speaks: ?@import("table.zig").Format = null, // where its provider says so for each model (table.Entry.mixed)
    host: []const u8 = "", // who runs it, when the server only passes it on: "ollama.com" (ollama.zig)

    pub fn label(m: *const Model) []const u8 {
        return if (m.name.len > 0) m.name else m.id;
    }

    /// (What is kept for an hour costs twice the price of reading: Anthropic says so for all of its
    /// models, and models.dev has no number for it.)
    pub fn cost(m: *const Model, u: Usage) f64 {
        if (u.cost) |c| return c;
        const s = @as(f64, @floatFromInt(@min(u.searches, 1000))) * @import("../formats/own_search.zig").dollars;
        const p = if (m.over != null and u.once() > m.over.?.at) m.over.?.price else m.price orelse return s;
        const n = struct {
            fn f(x: usize) f64 {
                return @floatFromInt(x);
            }
        }.f;
        return s + (n(u.fresh) * p.in + n(u.read) * (if (p.read > 0) p.read else p.in) + n(u.write - @min(u.hour, u.write)) * (if (p.write > 0) p.write else p.in) + n(@min(u.hour, u.write)) * 2 * p.in + n(u.out) * p.out) / 1e6;
    }

    /// What it costs to read `tokens` of a chat anew, once its cache is gone; `hour`: to be kept that long.
    pub fn anew(m: *const Model, tokens: usize, hour: bool) f64 {
        return m.cost(.{ .write = tokens, .hour = if (hour) tokens else 0 });
    }

    fn has(m: *const Model, e: Effort) bool {
        return std.mem.indexOfScalar(Effort, m.efforts, e) != null;
    }

    /// The effort for a level of /think; null: nothing is said, and it thinks as its maker
    /// thinks best.
    pub fn effort(m: *const Model, l: Level) ?Effort {
        if (m.efforts.len == 0) return null;
        const want: Effort = switch (l) {
            .auto => return null,
            .off => if (m.has(.none)) return .none else .minimal,
            .tokens => |n| if (n <= 256) .minimal else if (n <= 512) .low else if (n <= 2048) .medium else if (n <= 8192) .high else if (n <= 32768) .xhigh else .max,
        };
        // the nearest it has: the next one up, else the highest under it
        var best: ?Effort = null;
        for (m.efforts) |e| {
            if (e == .none) continue;
            const b = best orelse {
                best = e;
                continue;
            };
            const up = @backingInt(e) >= @backingInt(want);
            const bup = @backingInt(b) >= @backingInt(want);
            if ((up and (!bup or @backingInt(e) < @backingInt(b))) or (!up and !bup and @backingInt(e) > @backingInt(b))) best = e;
        }
        return best;
    }
};

test "a model's effort for a level of /think" {
    const m: Model = .{ .id = "x", .efforts = &.{ .low, .high, .max } };
    try std.testing.expectEqual(@as(?Effort, null), m.effort(.auto));
    try std.testing.expectEqual(@as(?Effort, .low), m.effort(.off));
    try std.testing.expectEqual(@as(?Effort, .low), m.effort(.{ .tokens = 512 }));
    try std.testing.expectEqual(@as(?Effort, .high), m.effort(.{ .tokens = 2048 }));
    try std.testing.expectEqual(@as(?Effort, .max), m.effort(.{ .tokens = 32768 }));
    try std.testing.expectEqual(@as(?Effort, .none), (Model{ .id = "x", .efforts = &.{ .high, .none } }).effort(.off));
    try std.testing.expectEqual(@as(?Effort, null), (Model{ .id = "x" }).effort(.off));
}

test "what a reply costs" {
    const m: Model = .{ .id = "x", .price = .{ .in = 4, .out = 20, .read = 0.2, .write = 5 }, .over = .{ .at = 200_000, .price = .{ .in = 8, .out = 30 } } };
    try std.testing.expectApproxEqAbs(@as(f64, 0.0202), m.cost(.{ .fresh = 1000, .read = 50_000, .write = 1000, .out = 60 }), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.005 + 0.024), m.cost(.{ .write = 4000, .hour = 3000 }), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.8), m.anew(100_000, true), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), m.anew(100_000, false), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 2.4), m.cost(.{ .fresh = 300_000 }), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), m.cost(.{ .fresh = 300_000, .cost = 0.5 }), 1e-9);
    try std.testing.expectEqual(@as(f64, 0), (Model{ .id = "x" }).cost(.{ .fresh = 9 }));
}
