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

/// Why it did not start, as the server said it last: ready to stand behind "Qwen4 did not start".
pub fn why(a: std.mem.Allocator, w: *Who) []const u8 {
    const p = std.fmt.allocPrint(a, "{s}/serve.log", .{w.data}) catch return "";
    return reason(std.Io.Dir.cwd().readFileAlloc(w.io, p, a, .limited(4 << 20)) catch "");
}

/// "Qwen4 35B did not start: ..." with the server's own reason, `said`.
pub fn sentence(a: std.mem.Allocator, name: []const u8, said: []const u8) ![]const u8 {
    const no = "not started, ";
    if (std.mem.startsWith(u8, said, no)) return std.fmt.allocPrint(a, "{s} did not start, {s}", .{ name, said[no.len..] });
    if (said.len > 0) return std.fmt.allocPrint(a, "{s} did not start: {s}", .{ name, said });
    return std.fmt.allocPrint(a, "{s} did not start. zn doctor looks for the reason.", .{name});
}

pub fn reason(log: []const u8) []const u8 {
    var last: []const u8 = "";
    var it = std.mem.tokenizeAny(u8, log, "\r\n");
    while (it.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t");
        if (l.len > 0 and !std.mem.startsWith(u8, l, "zn-serve: starting")) last = l;
    }
    for ([_][]const u8{ "zn serve: ", "zn: ", "error: " }) |x| if (std.mem.startsWith(u8, last, x)) {
        last = last[x.len..];
    };
    return last;
}

test "own_start: the reason is the server's last word, and none when it said nothing" {
    const t = std.testing;
    try t.expectEqualStrings("not started, so that your Mac does not have to swap: 3.7 GB of memory is free", reason("zn-serve: starting /x/zn [serve] [--port] [8080]\nzn: not started, so that your Mac does not have to swap: 3.7 GB of memory is free\n\n"));
    try t.expectEqualStrings("package '/m' is not verified", reason("zn-serve: starting /x/zn\nzn serve: package '/m' is not verified"));
    try t.expectEqualStrings("", reason("zn-serve: starting /x/zn [serve]\n"));
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    try t.expectEqualStrings("Qwen4 did not start, so that your Mac does not have to swap", try sentence(ar.allocator(), "Qwen4", "not started, so that your Mac does not have to swap"));
    try t.expectEqualStrings("Qwen4 did not start: port 8080 is taken", try sentence(ar.allocator(), "Qwen4", "port 8080 is taken"));
}
