//! Connections that stay, one that went without a word, and one that is made ahead.
const std = @import("std");
const t = std.testing;
const io = t.io;
const fake = @import("fake.zig");
const wire = @import("wire.zig");
const pool = @import("pool.zig");

const Two = struct {
    ar: std.heap.ArenaAllocator,
    f: fake.Fake,
    w: wire.Wire,

    fn init(s: *Two, answers: []const fake.Answer) !void {
        s.* = .{ .ar = .init(t.allocator), .f = undefined, .w = .init(t.allocator, io) };
        s.f = .{ .a = s.ar.allocator(), .answers = answers, .keeps = true };
        try s.f.start();
    }
    fn deinit(s: *Two) void {
        s.w.deinit();
        s.f.stop();
        s.ar.deinit();
    }
    fn ask(s: *Two) !u16 {
        return (try s.w.fetch(s.ar.allocator(), .{ .url = s.f.url("/v1/x"), .body = "{}", .far = true })).status;
    }
    fn came(s: *Two) usize {
        return s.f.came.load(.acquire);
    }
    /// Takes the first event for the whole answer, as the end of a stream is.
    const Short = struct {
        got: usize = 0,
        pub fn head(_: *Short, _: wire.Head) !void {}
        pub fn data(x: *Short, b: []const u8) !bool {
            x.got += b.len;
            return true;
        }
    };
    fn short(s: *Two) !void {
        var x: Short = .{};
        try s.w.go(s.ar.allocator(), .{ .url = s.f.url("/v1/x"), .body = "{}" }, &x);
        try t.expect(x.got > 0);
    }
};
const ok: fake.Answer = .{ .body = "data: 1\n\n", .stays = true };

test "wire: the steps of a task go over one connection, and an answer that ends early is read to its end for that" {
    var s: Two = undefined;
    try s.init(&.{ok});
    defer s.deinit();
    for (0..3) |_| try t.expectEqual(@as(u16, 200), try s.ask());
    for (0..3) |_| try s.short();
    try t.expect(s.came() == 1 and s.f.seen.items.len == 6 and s.w.pool.made.load(.acquire) == 1);
}

test "wire: a kept connection that nobody answers on any more is replaced at once, and nobody hears of it" {
    var s: Two = undefined;
    try s.init(&.{ .{ .body = "a" }, .{ .mute = true }, .{ .body = "b", .leaves = true }, .{ .body = "c" }, .{ .mute = true }, .{ .mute = true } });
    defer s.deinit();
    for ([_]usize{ 1, 2, 3 }) |n| { // (the second is hung up on when it was asked, the third had been before)
        try t.expectEqual(@as(u16, 200), try s.ask());
        try t.expectEqual(n, s.came());
        if (n == 2) fake.nap(50);
    }
    try t.expectError(error.BrokenOff, s.ask()); // (a new one that is hung up on is a failure)
    try t.expectEqual(@as(usize, 4), s.came());
}

test "wire: what is too old, outlived a sleep or was not read to its end is not used again" {
    var s: Two = undefined;
    try s.init(&.{ .{ .body = "data: 1\n\n", .late = true, .stays = true, .path = "/slow" }, ok });
    defer s.deinit();
    _ = try s.ask();
    const was = pool.used_ms;
    pool.used_ms = 20;
    fake.nap(40);
    _ = try s.ask();
    pool.used_ms = was;
    try t.expectEqual(@as(usize, 2), s.came());
    // a minute more than it has slept so far: a computer that did sleep has a figure of its own
    const Sleep = struct {
        var real: *const fn (std.Io) i64 = undefined;
        fn f(x: std.Io) i64 {
            return real(x) + 60_000;
        }
    };
    Sleep.real = wire.slept;
    wire.slept = Sleep.f;
    defer wire.slept = Sleep.real;
    _ = try s.ask();
    try t.expectEqual(@as(usize, 3), s.came());
    // the last word came, the end of the transfer does not: a moment is waited for it, once
    for ([_]i64{ 2000, 40 }, 4..) |most, n| {
        s.w.pool.forget(&s.w.http, null);
        var x: Two.Short = .{};
        const t0 = wire.ms(io);
        try s.w.go(s.ar.allocator(), .{ .url = s.f.url("/slow"), .body = "{}" }, &x);
        try t.expect(wire.ms(io) - t0 < most and s.came() == n);
    }
}

test "wire: a connection stands ready for who writes, one at a time, and the first request takes it" {
    var s: Two = undefined;
    try s.init(&.{ok});
    defer s.deinit();
    const K = struct {
        var n: std.atomic.Value(usize) = .init(0);
        fn f(_: *anyopaque) void {
            _ = n.fetchAdd(1, .acq_rel);
        }
    };
    const was = pool.new_ms;
    defer pool.new_ms = was;
    pool.new_ms = 100;
    for (0..60) |_| { // (it is not kept for long until its first request: another one follows)
        s.w.ahead.stir(&s.w, s.f.url("/v1"), 3000, .{ .ctx = &s, .f = K.f });
        fake.nap(10);
    }
    const n = s.w.pool.made.load(.acquire);
    try t.expect(n >= 2 and n <= 6 and K.n.load(.acquire) == 1);
    pool.new_ms = was;
    while (!s.w.pool.has(&s.w.http, (try pool.Place.of(try std.Uri.parse(s.f.url("/")), &struct {
        var b: [std.Io.net.HostName.max_len]u8 = undefined;
    }.b)).key)) fake.nap(5);
    const m = s.w.pool.made.load(.acquire);
    for (0..3) |_| _ = try s.ask();
    try t.expect(s.w.pool.made.load(.acquire) <= m + 1); // (one can have been on its way)
}
