//! A run with a time limit (`-p --timeout`) ends with an answer. Where the model waits it hears how
//! much is left; in the last part no tool starts, a reply that still thinks is broken off, and the
//! rest is for the answer. (24 December 2026: a run waited for its own benchmark again and again,
//! each time for half of what was left, and its work, right and checked, ended without a word.)
const std = @import("std");
const Allocator = std.mem.Allocator;
const Coder = @import("coding/coder.zig").Coder;
const second = std.time.ns_per_s;

pub const Time = struct {
    end_ns: ?i64 = null, // on the awake clock; null: no limit
    last_ns: i64 = 0, // the last part, for the answer alone
    asks: bool = false, // a reply is being read
    last: bool = false, // the answer was asked for: from here on only the end stops it

    /// The last part is a minute, or a tenth of a short run.
    pub fn of(end_ns: ?i64, timeout_s: f64) Time {
        return .{ .end_ns = end_ns, .last_ns = @intFromFloat(@min(60, @max(0, timeout_s) / 10) * second) };
    }

    fn now(io: std.Io) i64 {
        return @intCast(std.Io.Clock.awake.now(io).nanoseconds);
    }

    pub fn closing(t: *const Time, io: std.Io) bool {
        return now(io) >= (t.end_ns orelse return false) - t.last_ns;
    }

    /// For a tool that may take `asked` seconds: half of what is left for tools, so that the model
    /// can still do something about it, but no slices that get smaller and smaller.
    pub fn limit(t: *const Time, io: std.Io, asked: u32) u32 {
        const end = t.end_ns orelse return asked;
        const all = @divTrunc(end - t.last_ns - now(io), second);
        return @intCast(std.math.clamp(@max(@divTrunc(all, 2), @min(all, @divTrunc(t.last_ns, 2 * second))), 1, asked));
    }

    fn left(t: *const Time, io: std.Io) i64 {
        return @max(0, @divTrunc(t.end_ns.? - now(io), second));
    }

    /// Behind a wait's result; "": there is no limit.
    pub fn say(t: *const Time, a: Allocator, io: std.Io) ![]const u8 {
        if (t.end_ns == null) return "";
        return std.fmt.allocPrint(a, " This run has a time limit: {d} s are left, the last {d} of them for your answer.", .{ t.left(io), @divTrunc(t.last_ns, second) });
    }

    /// Instead of a tool, or behind the last one's result.
    pub fn late(t: *const Time, a: Allocator, io: std.Io) ![]const u8 {
        return std.fmt.allocPrint(a, "This run ends in {d} s, so no tool starts any more. Answer now: what you did, what was checked, and what is not done or not checked.", .{t.left(io)});
    }
};

/// When the model left no answer all the same.
pub fn noAnswer(a: Allocator, k: *const Coder, timeout_s: f64) ![]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (try k.parts(a)) |p| for (p.p.undo.steps.items) |s| for (s.changes) |x| {
        const n = try std.mem.concat(a, u8, &.{ p.name, x.path });
        for (names.items) |y| {
            if (std.mem.eql(u8, y, n)) break;
        } else try names.append(a, n);
    };
    const first = try std.fmt.allocPrint(a, "No answer: the time limit of {d:.0} s ended this run first. ", .{timeout_s});
    if (names.items.len == 0) return std.mem.concat(a, u8, &.{ first, "No file was changed with the file tools." });
    return std.mem.concat(a, u8, &.{ first, "Changed until then: ", try std.mem.join(a, ", ", names.items), ". Whether that is complete or checked is not known." });
}

test "time: tools get half of what is left, never the last part, and no ever smaller slices" {
    const t = std.testing;
    const io = t.io;
    const n = Time.now(io);
    const none: Time = .{};
    try t.expect(!none.closing(io) and none.limit(io, 600) == 600);
    try t.expectEqual(@as(i64, 60 * second), Time.of(n, 600).last_ns);
    try t.expectEqual(@as(i64, 2 * second), Time.of(n, 20).last_ns);
    const in = struct {
        fn f(from: i64, s: i64) Time {
            return .of(from + s * second + second / 2, 600);
        }
    }.f;
    try t.expectEqual(@as(u32, 170), in(n, 400).limit(io, 600));
    try t.expectEqual(@as(u32, 50), in(n, 400).limit(io, 50));
    try t.expectEqual(@as(u32, 30), in(n, 100).limit(io, 600)); // (not 20, 10, 5)
    try t.expectEqual(@as(u32, 12), in(n, 72).limit(io, 600));
    try t.expect(!in(n, 72).closing(io) and in(n, 59).closing(io));
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    try t.expectEqualStrings("", try none.say(ar.allocator(), io));
    try t.expectEqualStrings(" This run has a time limit: 100 s are left, the last 60 of them for your answer.", try in(n, 100).say(ar.allocator(), io));
}
