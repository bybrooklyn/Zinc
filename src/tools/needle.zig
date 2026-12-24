//! Text search for a fixed string: look for its rarest byte with wide compares, check the rest
//! there. `fold`: ASCII letters match in either case.
const std = @import("std");

/// Most common first: the byte that is last in this list is the best to look for.
const common = " etaoinsrlcdu_(),.;=mphfgyb\"'{}[]:-/*vwk0123456789xqzjETAOINSRLCDUMPHFGYBVWKXQZJ";

fn rarity(c: u8) usize {
    return std.mem.indexOfScalar(u8, common, c) orelse 200;
}

pub const Needle = struct {
    bytes: []const u8, // lower case when `fold`
    fold: bool,
    at: usize, // the index of the byte looked for

    /// `bytes` stays with the caller. Not empty.
    pub fn init(a: std.mem.Allocator, bytes: []const u8, fold: bool) !Needle {
        const own = try a.dupe(u8, bytes);
        if (fold) for (own) |*c| {
            c.* = std.ascii.toLower(c.*);
        };
        var at: usize = 0;
        for (own, 0..) |c, i| if (rarity(c) > rarity(own[at])) {
            at = i;
        };
        return .{ .bytes = own, .fold = fold, .at = at };
    }

    pub fn has(n: Needle, at: []const u8) bool {
        if (at.len < n.bytes.len) return false;
        if (!n.fold) return std.mem.eql(u8, at[0..n.bytes.len], n.bytes);
        for (n.bytes, at[0..n.bytes.len]) |x, y| if (x != std.ascii.toLower(y)) return false;
        return true;
    }

    /// The first place from `from` on where the text stands.
    pub fn find(n: Needle, hay: []const u8, from: usize) ?usize {
        const k = n.bytes[n.at];
        const upper = if (n.fold and std.ascii.isAlphabetic(k)) std.ascii.toUpper(k) else k;
        var i = from + n.at;
        while (i < hay.len) {
            i = scan(hay, i, k, upper) orelse return null;
            const s = i - n.at;
            if (s + n.bytes.len > hay.len) return null;
            if (n.has(hay[s..])) return s;
            i += 1;
        }
        return null;
    }
};

const L = 32;

/// The first index from `from` where the byte is `a` or `b`.
fn scan(hay: []const u8, from: usize, a: u8, b: u8) ?usize {
    var i = from;
    if (a == b) return std.mem.indexOfScalarPos(u8, hay, i, a);
    const va: @Vector(L, u8) = @splat(a);
    const vb: @Vector(L, u8) = @splat(b);
    while (i + L <= hay.len) : (i += L) {
        const v: @Vector(L, u8) = hay[i..][0..L].*;
        if (@reduce(.Or, (v == va) | (v == vb))) break;
    }
    while (i < hay.len) : (i += 1) if (hay[i] == a or hay[i] == b) return i;
    return null;
}

test "needle: finds the first place, in either case when folding" {
    const a = std.testing.allocator;
    const n = try Needle.init(a, "Hello", false);
    defer a.free(n.bytes);
    const h = try std.mem.concat(a, u8, &.{ &@as([100]u8, @splat('x')), "hello Hello HELLO" });
    defer a.free(h);
    try std.testing.expectEqual(@as(?usize, 106), n.find(h, 0));
    try std.testing.expectEqual(@as(?usize, null), n.find(h, 107));
    const f = try Needle.init(a, "HeLLo", true);
    defer a.free(f.bytes);
    try std.testing.expectEqual(@as(?usize, 100), f.find(h, 0));
    try std.testing.expectEqual(@as(?usize, 106), f.find(h, 101));
    try std.testing.expectEqual(@as(?usize, 112), f.find(h, 107));
    try std.testing.expectEqual(@as(?usize, null), f.find(h, 113));
    try std.testing.expectEqual(@as(?usize, null), f.find("hell", 0));
}
