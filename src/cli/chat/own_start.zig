//! Zinc's own server, started from a chat that a provider's model answers: the user picked
//! Zinc's model, so it comes up beside the chat. Esc does not wait for it.
const std = @import("std");
const Chat = @import("repl.zig").Chat;
const Who = @import("who.zig").Who;
const running = @import("../running.zig");
const launch = @import("../launch.zig");

pub const End = enum { up, left, failed };

const Start = struct {
    io: std.Io,
    home: []const u8,
    port: u16,
    end: std.atomic.Value(u8) = .init(0), // 1: it runs, 2: it does not

    /// On memory of its own: it can go on after the user has turned to something else.
    fn run(s: *Start) void {
        var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer ar.deinit();
        var b: [256]u8 = undefined;
        var none: std.Io.Writer.Discarding = .init(&b); // (its words are for a start without a screen)
        const ok = launch.ensureServer(s.io, ar.allocator(), s.home, s.port, &.{}, &none.writer) catch false;
        s.end.store(if (ok) 1 else 2, .release);
    }
};

pub fn run(c: *Chat, w: *Who) !End {
    const pa = std.heap.page_allocator;
    const home = std.fs.path.dirname(w.data) orelse return .failed;
    const s = try pa.create(Start);
    s.* = .{ .io = w.io, .home = try pa.dupe(u8, home), .port = running.target(w.io, w.ar.allocator(), home).port };
    (std.Thread.spawn(.{}, Start.run, .{s}) catch return .failed).detach();
    const sink = c.sink();
    defer c.disp.stopLive();
    var t: usize = 0;
    while (true) : (t += 1) {
        switch (s.end.load(.acquire)) {
            1 => return .up,
            2 => return .failed,
            else => {},
        }
        if (sink.stop(sink.ctx)) return .left;
        if (t % 10 == 0) if (sink.tool_start) |f| {
            var b: [120]u8 = undefined;
            try f(sink.ctx, std.fmt.bufPrint(&b, "Starting {s}, {d} s", .{ w.ownName(), t / 10 }) catch "Starting");
        };
        std.Io.sleep(w.io, .fromMilliseconds(100), .awake) catch return .left;
    }
}
