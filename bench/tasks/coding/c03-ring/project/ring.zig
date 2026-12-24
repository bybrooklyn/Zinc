const std = @import("std");

/// A first-in first-out buffer for up to `cap` numbers, without memory of its own on the heap.
pub fn Ring(comptime cap: usize) type {
    return struct {
        const Self = @This();

        buf: [cap]u32 = undefined,
        head: usize = 0, // the oldest item
        len: usize = 0,

        /// False when it is full.
        pub fn push(self: *Self, v: u32) bool {
            if (self.len == cap) return false;
            self.buf[(self.head + self.len) % cap] = v;
            self.len += 1;
            return true;
        }

        /// The oldest item, taken out; null when it is empty.
        pub fn pop(self: *Self) ?u32 {
            if (self.len == 0) return null;
            const v = self.buf[self.head];
            self.head = (self.head + 1) % (cap - 1);
            self.len -= 1;
            return v;
        }

        /// The item `i` places after the oldest, left in; null when there are not that many.
        pub fn peek(self: *const Self, i: usize) ?u32 {
            if (i > self.len) return null;
            return self.buf[self.head + i];
        }
    };
}

test "in order" {
    var r: Ring(4) = .{};
    try std.testing.expect(r.push(1) and r.push(2) and r.push(3));
    try std.testing.expectEqual(@as(?u32, 1), r.pop());
    try std.testing.expectEqual(@as(?u32, 2), r.pop());
}

test "after the end of the array" {
    var r: Ring(4) = .{};
    for (0..4) |i| try std.testing.expect(r.push(@intCast(i)));
    try std.testing.expect(!r.push(9));
    try std.testing.expectEqual(@as(?u32, 0), r.pop());
    try std.testing.expectEqual(@as(?u32, 1), r.pop());
    try std.testing.expect(r.push(10) and r.push(11));
    for ([_]u32{ 2, 3, 10, 11 }) |want| try std.testing.expectEqual(@as(?u32, want), r.pop());
    try std.testing.expectEqual(@as(?u32, null), r.pop());
}

test "peek" {
    var r: Ring(3) = .{};
    try std.testing.expect(r.push(5) and r.push(6));
    try std.testing.expectEqual(@as(?u32, 6), r.peek(1));
    try std.testing.expectEqual(@as(?u32, null), r.peek(2));
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
