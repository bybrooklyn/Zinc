//! How long a model's tokens are. A provider tells their number when a reply is whole; until then,
//! and for one that was stopped, it is reckoned from the bytes that are there, at the length that this
//! model's replies have shown so far. Several replies may end at once: one that is lost is no harm.
const std = @import("std");

pub const Ratio = struct {
    v: std.atomic.Value(u64),

    const Sum = packed struct(u64) { bytes: u32, tokens: u32 };

    /// Claude: 12,960 bytes were 4,786 tokens (Opus 5.6: prose, code and calls). The others begin at
    /// a guess between code and prose.
    pub fn of(model: []const u8) Ratio {
        const claude = std.ascii.findIgnoreCase(model, "claude") != null;
        return .{ .v = .init(@bitCast(Sum{ .bytes = if (claude) 1080 else 1400, .tokens = 400 })) };
    }

    pub fn tokens(r: *const Ratio, bytes: usize) usize {
        const s: Sum = @bitCast(r.v.load(.monotonic));
        return (bytes * s.tokens + s.bytes / 2) / s.bytes;
    }

    /// A whole reply: `n` tokens without its thinking, and `calls` calls among the bytes.
    pub fn learn(r: *Ratio, bytes: usize, calls: usize, n: usize) void {
        if (bytes < 200 or bytes / (calls + 1) < 100) return; // (a short call is mostly names and brackets)
        if (n == 0 or bytes > 12 * n or n > 2 * bytes or bytes > 1 << 24) return; // not what it seems to be
        var s: Sum = @bitCast(r.v.load(.monotonic));
        s = .{ .bytes = s.bytes + @as(u32, @intCast(bytes)), .tokens = s.tokens + @as(u32, @intCast(n)) };
        while (s.tokens > 20_000) s = .{ .bytes = s.bytes / 2, .tokens = s.tokens / 2 }; // what is new weighs more
        r.v.store(@bitCast(s), .monotonic);
    }
};

/// Before the model is known.
pub const any: Ratio = .of("");

test "ratio: from a start for the model to what its replies show" {
    var r: Ratio = .of("claude-opus-5-6");
    try std.testing.expectEqual(@as(usize, 510), r.tokens(1376));
    try std.testing.expect(any.tokens(1376) == 393 and any.tokens(0) == 0);
    for (0..40) |_| r.learn(4_000, 0, 2_000);
    const now = r.tokens(1000);
    try std.testing.expectApproxEqAbs(@as(f64, 500), @as(f64, @floatFromInt(now)), 4);
    r.learn(100, 0, 90); // too short to tell
    r.learn(900, 9, 700); // small calls
    r.learn(4_000, 0, 90_000); // there was more than what came
    try std.testing.expectEqual(now, r.tokens(1000));
}
