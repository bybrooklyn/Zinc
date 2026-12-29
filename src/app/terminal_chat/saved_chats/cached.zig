//! What a provider still has of this chat in its cache, and what the next message costs once it
//! has not: then the whole chat is read anew, at the full price. The status line says so.
const std = @import("std");
const Conn = @import("../../other_ai_providers/connection/conn.zig").Conn;
const table = @import("../../other_ai_providers/models/table.zig");
const maker = @import("../../other_ai_providers/models/models.zig").maker;

/// A smaller chat is no news.
const least_tokens = 20_000;
const least_dollars = 0.05;

pub const Cached = struct {
    /// The models that have read this chat, and until when each still has it, in ms (0: it has
    /// not read it). One thread writes, the screen's reads.
    by: [4]std.atomic.Value(?*const Conn) = @splat(.init(null)),
    till: [4]std.atomic.Value(i64) = @splat(.init(0)),
    next: usize = 0,
    late: std.atomic.Value(bool) = .init(false), // a chat that was left for long: it is written for an hour
    told: std.atomic.Value(bool) = .init(false), // the price stands in the chat already, until the next reply

    /// Another chat: nobody has read it.
    pub fn clear(x: *Cached) void {
        for (&x.till) |*t| t.store(0, .release);
        x.late.store(false, .release);
        x.told.store(false, .release);
    }

    /// A stored chat goes on after `idle` ms. `c`: it is asked to go on word for word, so perhaps
    /// it has it still (null: nobody has).
    pub fn again(x: *Cached, c: ?*const Conn, at: i64, hour: bool, idle: i64, told: bool) void {
        x.clear();
        if (c) |y| x.filled(y, at, hour);
        x.late.store(idle > 330_000, .release); // (as in Convo.hours)
        x.told.store(told, .release);
    }

    fn find(x: *const Cached, c: *const Conn) ?usize {
        for (&x.by, 0..) |*b, i| if (b.load(.acquire)) |o| if (std.mem.eql(u8, o.by, c.by)) return i;
        return null;
    }

    /// `c` was asked at `at`: a cache lives from there, not from the end of the reply. `hour`: it
    /// was asked to keep it for an hour.
    pub fn filled(x: *Cached, c: *const Conn, at: i64, hour: bool) void {
        x.told.store(false, .release);
        const h = holds(c) orelse return;
        const i = x.find(c) orelse x.next % x.by.len;
        if (x.find(c) == null) x.next += 1;
        x.till[i].store(0, .release);
        x.by[i].store(c, .release);
        x.till[i].store(at + @as(i64, if (hour) 60 else h.min) * std.time.ms_per_min, .release);
    }

    /// "cache gone, the next message costs about $0.75", in `cols` columns; "" while it holds,
    /// for a small chat, and where the provider does not say how long it holds. `tokens`: how
    /// long the chat is.
    pub fn notice(x: *const Cached, buf: []u8, c: *const Conn, tokens: usize, now: i64, cols: usize) []const u8 {
        const h = holds(c) orelse return "";
        if (tokens < least_tokens or x.told.load(.acquire)) return "";
        const till = if (x.find(c)) |i| x.till[i].load(.acquire) else 0;
        if (now < till) return "";
        const d = c.again(tokens, till > 0 or x.late.load(.acquire));
        if (d < least_dollars) return "";
        const perhaps = till > 0 and h.longer;
        if (cols < 64) return std.fmt.bufPrint(buf, "next message {s} ${d:.2}", .{ if (perhaps) "up to" else "about", d }) catch "";
        return std.fmt.bufPrint(buf, "{s}the next message costs {s} ${d:.2}", .{
            if (till == 0) "" else if (perhaps) "cache may be gone, " else "cache gone, ", // (0: it never had this chat)
            if (perhaps) "up to" else "about",
            d,
        }) catch "";
    }
};

/// How long the provider keeps what it has read; one that passes requests on, the maker's.
fn holds(c: *const Conn) ?struct { min: u16, longer: bool } {
    const e = if (c.entry.sign_in == .openrouter) table.find(maker(c.model.id)) orelse return null else table.find(c.entry.id) orelse return null;
    return if (e.holds == 0) null else .{ .min = e.holds, .longer = e.longer };
}

test "cached: after the provider's time the next message costs the whole chat, and it says so" {
    const t = std.testing;
    const min = std.time.ms_per_min;
    var b: [96]u8 = undefined;
    var c: Conn = undefined;
    c.away = null;
    c.by = "anthropic/claude-x";
    c.entry = table.find("anthropic").?.*;
    c.model = .{ .id = "claude-x", .price = .{ .in = 4, .out = 20, .read = 0.2, .write = 5 } };
    var x: Cached = .{};
    x.filled(&c, 1000, false);
    try t.expectEqualStrings("", x.notice(&b, &c, 94_000, 1000 + 5 * min - 1, 99));
    try t.expectEqualStrings("cache gone, the next message costs about $0.75", x.notice(&b, &c, 94_000, 1000 + 5 * min, 99)); // (it is written for an hour after a long pause)
    try t.expectEqualStrings("next message about $0.75", x.notice(&b, &c, 94_000, 1000 + 5 * min, 40));
    x.filled(&c, 1000 + 6 * min, false); // (the next reply has filled it again)
    try t.expectEqualStrings("", x.notice(&b, &c, 94_000, 1000 + 7 * min, 99));
    try t.expectEqualStrings("", x.notice(&b, &c, 19_000, 1000 + 60 * min, 99));
    // another model has not read this chat, and the first one is not forgotten for it
    var o = c;
    o.by = "openai/gpt-x";
    o.entry = table.find("openai").?.*;
    try t.expectEqualStrings("the next message costs about $0.47", x.notice(&b, &o, 94_000, 1000 + 7 * min, 99));
    x.filled(&o, 1000 + 8 * min, false);
    try t.expectEqualStrings("", x.notice(&b, &c, 94_000, 1000 + 9 * min, 99));
    try t.expectEqualStrings("", x.notice(&b, &o, 94_000, 1000 + 37 * min, 99));
    try t.expectEqualStrings("cache may be gone, the next message costs up to $0.47", x.notice(&b, &o, 94_000, 1000 + 38 * min, 99)); // (30 minutes are its least)
    x.filled(&c, 1000, true);
    try t.expectEqualStrings("", x.notice(&b, &c, 94_000, 1000 + 59 * min, 99));
    try t.expect(x.notice(&b, &c, 94_000, 1000 + 60 * min, 99).len > 0);
    x.clear();
    try t.expectEqualStrings("the next message costs about $0.47", x.notice(&b, &c, 94_000, 1000 + 9 * min, 99));
    // taken up again: soon, after long, and where the line in the chat has said the price
    x.again(&c, 1000, false, min, false);
    try t.expectEqualStrings("", x.notice(&b, &c, 94_000, 1000 + 2 * min, 99));
    x.again(null, 1000, false, 60 * min, false);
    try t.expectEqualStrings("the next message costs about $0.75", x.notice(&b, &c, 94_000, 1000 + 60 * min, 99));
    x.again(&c, 1000, false, 60 * min, true);
    try t.expectEqualStrings("", x.notice(&b, &c, 94_000, 1000 + 60 * min, 99));
    x.filled(&c, 1000 + 60 * min, false);
    try t.expect(x.notice(&b, &c, 94_000, 1000 + 66 * min, 99).len > 0);
    x.clear();
    // through OpenRouter it is the maker's; nobody says it: nothing is said
    o.entry = table.find("openrouter").?.*;
    o.by = "openrouter/anthropic/claude-x";
    o.model.id = "anthropic/claude-x";
    try t.expect(x.notice(&b, &o, 94_000, 9 * min, 99).len > 0);
    o.model.id = "deepseek/deepseek-x";
    try t.expectEqualStrings("", x.notice(&b, &o, 94_000, 9 * min, 99));
    // cheap, or paid by the month
    c.model.price = .{ .in = 0.1, .out = 0.5 };
    try t.expectEqualStrings("", x.notice(&b, &c, 94_000, 9 * min, 99));
    c.model.price = null;
    try t.expectEqualStrings("", x.notice(&b, &c, 94_000, 9 * min, 99));
}
