//! Files written by a thread of its own, in the order in which it was asked for. A write can wait for
//! the drive, 8 s beside a large copy on btrfs (2026-12-24), and a chat must not stand still for it.
//! Whoever reads such a file calls `rest` first.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// What to do with the file of that name.
pub const Do = *const fn (gpa: Allocator, io: std.Io, name: []const u8, bytes: []const u8) anyerror!void;

pub const Pen = struct {
    gpa: Allocator,
    io: std.Io,
    mu: std.Io.Mutex = .init, // never held while it writes
    cond: std.Io.Condition = .init,
    todo: std.ArrayList(Job) = .empty,
    at: usize = 0, // of `todo`: done until here
    over: bool = false,
    out: bool = false, // its thread is at its end
    wrong: ?anyerror = null,
    th: ?std.Thread = null,

    const Job = struct { do: Do, name: []u8, bytes: []u8, last: bool };

    pub fn give(p: *Pen, do: Do, name: []const u8, bytes: []const u8) void {
        p.add(do, name, bytes, false) catch p.here(do, name, bytes);
    }

    /// Only when nothing comes after it (to bring it all to the drive).
    pub fn giveLast(p: *Pen, do: Do, name: []const u8) void {
        p.add(do, name, "", true) catch {};
    }

    fn add(p: *Pen, do: Do, name: []const u8, bytes: []const u8, last: bool) !void {
        const n = try p.gpa.dupe(u8, name);
        errdefer p.gpa.free(n);
        const b = try p.gpa.dupe(u8, bytes);
        errdefer p.gpa.free(b);
        p.mu.lockUncancelable(p.io);
        defer p.mu.unlock(p.io);
        if (p.th == null) p.th = try std.Thread.spawn(.{}, run, .{p});
        try p.todo.append(p.gpa, .{ .do = do, .name = n, .bytes = b, .last = last });
        p.cond.broadcast(p.io);
    }

    /// Without memory or a thread: on this one.
    fn here(p: *Pen, do: Do, name: []const u8, bytes: []const u8) void {
        p.rest();
        do(p.gpa, p.io, name, bytes) catch |e| {
            p.mu.lockUncancelable(p.io);
            defer p.mu.unlock(p.io);
            p.wrong = p.wrong orelse e;
        };
    }

    fn run(p: *Pen) void {
        p.mu.lockUncancelable(p.io);
        defer p.mu.unlock(p.io);
        defer p.out = true;
        while (true) {
            while (p.at == p.todo.items.len and !p.over) p.cond.waitUncancelable(p.io, &p.mu);
            if (p.at == p.todo.items.len) return;
            const j = p.todo.items[p.at];
            const skip = j.last and (p.over or p.at + 1 < p.todo.items.len);
            p.mu.unlock(p.io);
            var bad: ?anyerror = null;
            if (!skip) j.do(p.gpa, p.io, j.name, j.bytes) catch |e| {
                bad = e;
            };
            p.gpa.free(j.name);
            p.gpa.free(j.bytes);
            p.mu.lockUncancelable(p.io);
            if (!j.last) p.wrong = p.wrong orelse bad;
            p.at += 1;
            if (p.at == p.todo.items.len) {
                p.todo.clearRetainingCapacity();
                p.at = 0;
            }
            p.cond.broadcast(p.io);
        }
    }

    /// Until all that it was given is written. (It may still be on its way to the drive.)
    pub fn rest(p: *Pen) void {
        p.mu.lockUncancelable(p.io);
        defer p.mu.unlock(p.io);
        while (p.busy()) p.cond.waitUncancelable(p.io, &p.mu);
    }

    fn busy(p: *const Pen) bool {
        for (p.todo.items[p.at..]) |j| if (!j.last) return true;
        return false;
    }

    /// `rest`, for so many ms at most. True: all of it is written.
    pub fn within(p: *Pen, ms: usize) bool {
        var t: usize = 0;
        while (true) : (t += 5) {
            p.mu.lockUncancelable(p.io);
            const b = p.busy();
            p.mu.unlock(p.io);
            if (!b or t >= ms) return !b;
            std.Io.sleep(p.io, .fromMilliseconds(5), .awake) catch return false;
        }
    }

    /// Something went wrong that nobody has asked for yet (`fault`).
    pub fn failed(p: *Pen) bool {
        p.mu.lockUncancelable(p.io);
        defer p.mu.unlock(p.io);
        return p.wrong != null;
    }

    /// What went wrong since it was last asked.
    pub fn fault(p: *Pen) ?anyerror {
        p.mu.lockUncancelable(p.io);
        defer p.mu.unlock(p.io);
        defer p.wrong = null;
        return p.wrong;
    }

    /// Nothing comes any more. True: `end` has nothing to wait for, seen for so many ms at most (what is
    /// on its way to the drive cannot be left: the program would stand there until it is done).
    pub fn ends(p: *Pen, ms: usize) bool {
        var t: usize = 0;
        while (true) : (t += 5) {
            p.mu.lockUncancelable(p.io);
            p.over = true;
            p.cond.broadcast(p.io);
            const done = p.out or p.th == null;
            p.mu.unlock(p.io);
            if (done or t >= ms) return done;
            std.Io.sleep(p.io, .fromMilliseconds(5), .awake) catch return false;
        }
    }

    /// All of it is written when this is over.
    pub fn end(p: *Pen) void {
        p.mu.lockUncancelable(p.io);
        p.over = true;
        p.cond.broadcast(p.io);
        p.mu.unlock(p.io);
        if (p.th) |t| t.join();
        p.th = null;
        p.over = false;
        p.out = false;
        p.todo.deinit(p.gpa);
        p.todo = .empty;
    }
};

const Slow = struct {
    var go: std.atomic.Value(bool) = .init(false);
    var log: [16]u8 = undefined;
    var n: usize = 0;
    var synced: usize = 0;
    fn write(_: Allocator, io: std.Io, _: []const u8, bytes: []const u8) anyerror!void {
        while (!go.load(.acquire)) std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
        if (bytes.len == 0) return error.NoSpaceLeft;
        @memcpy(log[n..][0..bytes.len], bytes);
        n += bytes.len;
    }
    fn sync(_: Allocator, _: std.Io, _: []const u8, _: []const u8) anyerror!void {
        synced += 1;
    }
};

test "pen: nobody waits for a slow drive, all is written in order, and what went wrong is said once" {
    var p: Pen = .{ .gpa = std.testing.allocator, .io = std.testing.io };
    for ([_][]const u8{ "one ", "two ", "" }) |s| {
        p.give(Slow.write, "x", s);
        p.giveLast(Slow.sync, "x");
    }
    try std.testing.expectEqual(@as(usize, 0), Slow.n);
    try std.testing.expect(!p.within(20) and !p.failed());
    Slow.go.store(true, .release);
    p.rest();
    try std.testing.expectEqualStrings("one two ", Slow.log[0..Slow.n]);
    try std.testing.expect(p.within(0) and p.failed());
    try std.testing.expectEqual(error.NoSpaceLeft, p.fault().?);
    try std.testing.expect(p.fault() == null);
    p.give(Slow.write, "x", "three");
    p.end();
    try std.testing.expectEqualStrings("one two three", Slow.log[0..Slow.n]);
    try std.testing.expect(Slow.synced <= 1); // (only the last one, once nothing comes after it)
}

test "pen: the end is waited for only as long as somebody wants to, and then said" {
    Slow.go.store(false, .release);
    Slow.n = 0;
    var p: Pen = .{ .gpa = std.testing.allocator, .io = std.testing.io };
    try std.testing.expect(p.ends(0)); // nothing was ever given
    p.end();
    p.give(Slow.write, "x", "a");
    try std.testing.expect(!p.ends(20));
    Slow.go.store(true, .release);
    try std.testing.expect(p.ends(20_000));
    p.end();
    try std.testing.expectEqualStrings("a", Slow.log[0..Slow.n]);
}
