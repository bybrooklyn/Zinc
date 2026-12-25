//! Why Zinc's own server did not start, in its own words.
const std = @import("std");
const Who = @import("who.zig").Who;
const running = @import("../running.zig");
const launch = @import("../launch.zig");

pub const End = enum { up, left, failed };

const Start = struct {
    io: std.Io,
    home: []const u8,
    port: u16,
    end: std.atomic.Value(u8) = .init(0), // 1: it runs, 2: it does not
    why: []const u8 = "", // of that, on memory that stays

    /// On memory of its own: it can go on after the user has turned to something else.
    fn run(s: *Start) void {
        var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer ar.deinit();
        var b: [256]u8 = undefined;
        var none: std.Io.Writer.Discarding = .init(&b); // (its words are for a start without a screen)
        var why: []const u8 = "";
        const ok = launch.ensureServerOpts(s.io, ar.allocator(), s.home, s.port, &.{}, &none.writer, .{ .why = &why }) catch false;
        s.why = std.heap.page_allocator.dupe(u8, why) catch "";
        s.end.store(if (ok) 1 else 2, .release);
    }
};

/// `.failed`: `w.why` is the sentence that says so.
pub fn run(c: *Chat, w: *Who) !End {
    w.why = "";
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
            2 => {
                w.why = try sentence(w.ar.allocator(), w.ownName(), s.why);
                return .failed;
            },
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

/// "Qwen4 35B did not start: ..." with the server's own reason, `said`.
pub fn sentence(a: std.mem.Allocator, name: []const u8, said: []const u8) ![]const u8 {
    const no = "not started, ";
    if (std.mem.startsWith(u8, said, no)) return std.fmt.allocPrint(a, "{s} did not start, {s}", .{ name, said[no.len..] });
    if (said.len > 0) return std.fmt.allocPrint(a, "{s} did not start: {s}", .{ name, said });
    return std.fmt.allocPrint(a, "{s} did not start. zn doctor looks for the reason.", .{name});
}

test "own_start: why it did not start is one sentence" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    try t.expectEqualStrings("Qwen4 did not start, so that your Mac does not have to swap.", try sentence(ar.allocator(), "Qwen4", "not started, so that your Mac does not have to swap"));
    try t.expectEqualStrings("Qwen4 did not start: port 8080 is taken.", try sentence(ar.allocator(), "Qwen4", "port 8080 is taken"));
    try t.expectEqualStrings("Qwen4 did not start. zn doctor looks for the reason.", try sentence(ar.allocator(), "Qwen4", ""));
}
