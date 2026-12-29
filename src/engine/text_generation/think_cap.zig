//! A thinking cap kept inside one reply (think_budget.zig's Budget, for a reply the scheduler
//! runs): at the cap the bridge and </think> take the place of the next sampled tokens and the
//! state goes on as it is. A second request for the answer read all the thinking again (the round
//! under way had fed a token past the cap) and took the restart point at the prompt's end away.
const std = @import("std");
const think_budget = @import("think_budget.zig");
const Budget = think_budget.Budget;

pub const Cap = struct {
    b: Budget, // its thought, cut, asked and answered are the result
    limit: usize,
    put: usize = 0, // tokens of the bridge chosen so far
    open: bool = true, // chosen: still thinking
    saying: bool = true, // handed over: still thinking

    pub fn init(b: Budget) Cap {
        var c: Cap = .{ .b = b, .limit = b.limit };
        c.b.thought = 0;
        c.b.cut = false;
        c.b.asked = false;
        c.b.answered = 0;
        return c;
    }

    /// The reply may take `grant` tokens (known once it is admitted).
    pub fn granted(c: *Cap, grant: usize) void {
        c.limit = think_budget.thinkLimit(&c.b, grant);
    }

    /// The thinking ends here, as at the cap: it only repeats itself.
    pub fn enough(c: *Cap) void {
        c.limit = @min(c.limit, c.b.thought);
    }

    /// The bridge and </think>.
    fn len(c: *const Cap) usize {
        return c.b.bridge.len + 1;
    }

    fn tok(c: *const Cap, i: usize) u32 {
        return if (i < c.b.bridge.len) c.b.bridge[i] else c.b.end;
    }

    /// The next token is the bridge's, whatever the model would say.
    pub fn forcing(c: *const Cap) bool {
        return c.put > 0 and c.put < c.len();
    }

    /// The rest of the bridge into buf, as drafts that hold; how many.
    pub fn rest(c: *const Cap, buf: []u32) usize {
        if (!c.forcing()) return 0;
        const n = @min(buf.len, c.len() - c.put);
        for (buf[0..n], c.put..) |*o, i| o.* = c.tok(i);
        return n;
    }

    /// The token that follows where the model chose `id` (ends: it ends the reply). Null: the cap
    /// is reached and `room` reply tokens leave no place for an answer; the reply is cut here.
    pub fn take(c: *Cap, id: u32, ends: bool, room: usize) ?u32 {
        if (c.forcing()) return c.step();
        if (!c.open or ends) return id;
        if (id == c.b.end) {
            c.open = false;
            return id;
        }
        const now = if (c.b.answer_now) |f| f.load(.acquire) else false;
        if (!now and c.b.thought < c.limit) {
            c.b.thought += 1;
            return id;
        }
        c.b.asked = now;
        if (c.b.thought + c.len() + 1 >= room) return null;
        c.b.cut = true;
        return c.step();
    }

    fn step(c: *Cap) u32 {
        defer c.put += 1;
        if (c.put + 1 == c.len()) c.open = false;
        return c.tok(c.put);
    }

    /// Answer tokens still to hand over.
    pub fn left(c: *const Cap) usize {
        return if (c.saying) std.math.maxInt(usize) else c.b.answer -| c.b.answered;
    }

    /// `id` was handed over; false: it was the answer's last.
    pub fn sent(c: *Cap, id: u32) bool {
        if (!c.saying) {
            c.b.answered += 1;
            return c.b.answered < c.b.answer;
        }
        c.saying = id != c.b.end;
        return c.b.answer > 0 or c.saying;
    }
};

const t = std.testing;

test "think cap: the bridge comes once, in order, and then the model goes on" {
    var c: Cap = .init(.{ .limit = 2, .end = 9, .bridge = &.{ 7, 8 }, .answer = 2 });
    var room: [4]u32 = undefined;
    try t.expectEqual(@as(?u32, 1), c.take(1, false, 100));
    try t.expectEqual(@as(?u32, 2), c.take(2, false, 100));
    try t.expectEqual(@as(usize, 0), c.rest(&room));
    try t.expectEqual(@as(?u32, 7), c.take(3, false, 100)); // the third thought is not said
    try t.expectEqual(@as(usize, 2), c.rest(&room));
    try t.expectEqualSlices(u32, &.{ 8, 9 }, room[0..2]);
    try t.expectEqual(@as(usize, 1), c.rest(room[0..1]));
    try t.expectEqual(@as(?u32, 8), c.take(4, true, 100)); // (an end the model wants does not count here)
    try t.expectEqual(@as(?u32, 9), c.take(4, false, 100));
    try t.expect(!c.forcing() and c.b.cut and !c.b.asked and c.b.thought == 2);
    for ([_]u32{ 5, 9, 6 }) |id| try t.expectEqual(@as(?u32, id), c.take(id, false, 100)); // the answer as it comes
    for ([_]u32{ 1, 2, 7, 8, 9 }) |id| try t.expect(c.sent(id));
    try t.expectEqual(@as(usize, 2), c.left());
    try t.expect(c.sent(5));
    try t.expect(!c.sent(9)); // the second and last
}

test "think cap: a thought that has gone on enough ends before its limit" {
    var c: Cap = .init(.{ .limit = 50, .end = 9, .bridge = &.{7} });
    for ([_]u32{ 1, 2 }) |id| try t.expectEqual(@as(?u32, id), c.take(id, false, 100));
    c.enough();
    for ([_]u32{ 7, 9 }) |id| try t.expectEqual(@as(?u32, id), c.take(3, false, 100));
    try t.expect(c.b.cut and c.b.thought == 2);
    c.enough(); // (nothing to end any more)
    try t.expectEqual(@as(?u32, 3), c.take(3, false, 100));
}

test "think cap: no bridge when the model ends by itself, asks count, no room is a cut" {
    var a: Cap = .init(.{ .limit = 5, .end = 9, .bridge = &.{7} });
    for ([_]u32{ 1, 9, 2, 3, 4, 5, 6, 1 }) |id| try t.expectEqual(@as(?u32, id), a.take(id, false, 100));
    try t.expect(!a.b.cut and a.b.thought == 1);
    var flag: std.atomic.Value(bool) = .init(false);
    var b: Cap = .init(.{ .limit = 50, .end = 9, .bridge = &.{7}, .answer_now = &flag });
    try t.expectEqual(@as(?u32, 1), b.take(1, false, 100));
    flag.store(true, .release);
    try t.expectEqual(@as(?u32, 3), b.take(3, true, 100)); // the reply's own end stays its end
    try t.expectEqual(@as(?u32, 7), b.take(2, false, 100));
    try t.expect(b.b.asked and b.b.cut);
    var c: Cap = .init(.{ .limit = 1, .end = 9, .bridge = &.{7}, .answer = 10 });
    try t.expectEqual(@as(?u32, 1), c.take(1, false, 4));
    try t.expectEqual(@as(?u32, null), c.take(2, false, 4));
    try t.expect(!c.b.cut);
}
