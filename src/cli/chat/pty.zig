//! The bottom rows over a pty: what it writes, a terminal reads. How it looks is checked with
//! pictures of a real chat (docs/29).
const std = @import("std");
const Pty = @import("../../sys/shutdown_test.zig").Pty;
const Dock = @import("dock.zig").Dock;
const term = @import("term.zig");
const Row = @import("menu.zig").Row;

test "chat pty: they keep their place; the text above has the rest, and gets all back" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // Windows: no pty
    const p = Pty.open() orelse return error.SkipZigTest;
    defer p.close();
    var ws: std.c.winsize = .{ .row = 20, .col = 60, .xpixel = 0, .ypixel = 0 };
    // std's darwin table has no IOCSWINSZ: _IOW('t', 103, struct winsize), from sys/ttycom.h
    const set = if (@hasDecl(std.c.T, "IOCSWINSZ")) std.c.T.IOCSWINSZ else 0x80087467;
    _ = std.c.ioctl(p.s, @bitCast(@as(c_uint, set)), &ws);
    var sink: std.Io.Writer.Discarding = .init(&.{});
    var raw = try term.Raw.enter(p.s, &sink.writer);
    defer raw.leave(); // always restore, even on an early failure

    const Master = struct {
        fn read(m: std.c.fd_t, buf: []u8) []const u8 {
            var n: usize = 0;
            var fds = [_]std.c.pollfd{.{ .fd = m, .events = std.c.POLL.IN, .revents = 0 }};
            while (n < buf.len and std.c.poll(&fds, 1, 100) > 0) {
                const got = std.c.read(m, buf[n..].ptr, buf.len - n);
                if (got <= 0) break;
                n += @intCast(got);
            }
            return buf[0..n];
        }
        fn has(s: []const u8, all: []const []const u8) !void {
            for (all) |x| if (std.mem.indexOf(u8, s, x) == null) {
                std.debug.print("no {f} in {f}\n", .{ std.ascii.hexEscape(x, .lower), std.ascii.hexEscape(s, .lower) });
                return error.TestUnexpectedResult;
            };
        }
    };
    var buf: [8192]u8 = undefined;
    var d: Dock = .{ .gpa = std.testing.allocator, .io = std.testing.io, .fd = p.s };
    d.start();
    try Master.has(Master.read(p.m, &buf), &.{"\x1b[1;16r"}); // 20 rows, 4 of them down here
    const T = struct {
        fn draw(x: *Dock, line: []const u8, menu: []const Row) void {
            x.lock();
            defer x.unlock();
            x.draw(.{ .line = line, .cur = line.len, .now = "Reading", .left = "~/a", .right = "model", .menu = menu });
        }
    };
    T.draw(&d, "hi", &.{});
    // the working row and the empty one under it make six: the text moves up two
    try Master.has(Master.read(p.m, &buf), &.{ "\x1b8\x1bD\x1bD\x1b[2A\x1b7\x1b[1;14r", "Reading", "────────────", "›", " hi", "~/a", "model", "\x1b[18;5H" });
    try d.w.writeAll("Hello \x1b[1mworld\n");
    try d.w.flush();
    try Master.has(Master.read(p.m, &buf), &.{"\x1b8Hello \x1b[1mworld\r\n\x1b7\x1b[18;5H"});
    T.draw(&d, "one\ntwo", &.{ .{ .name = "/a", .on = true }, .{ .name = "/b" } });
    try Master.has(Master.read(p.m, &buf), &.{ "\x1b[2A\x1b7\x1b[1;12r", "two", "/a" });
    T.draw(&d, "", &.{}); // fewer rows: the text stays where it is
    const less = Master.read(p.m, &buf);
    try Master.has(less, &.{ "\x1b[13;1H\x1b[0m\x1b[K\x1b[14;1H\x1b[0m\x1b[K\x1b[1;14r", "\x1b[18;3H" });
    try std.testing.expect(std.mem.indexOf(u8, less, "\x1b7") == null);
    T.draw(&d, "x", &.{}); // one row changed: one is written
    try std.testing.expect(std.mem.indexOf(u8, Master.read(p.m, &buf), "─") == null);
    T.draw(&d, "x", &.{}); // the same again: nothing
    try std.testing.expectEqual(@as(usize, 0), Master.read(p.m, &buf).len);
    ws.col = 30; // each of the box's rows is two now
    _ = std.c.ioctl(p.s, @bitCast(@as(c_uint, set)), &ws);
    d.lock();
    try std.testing.expect(d.resize() and !d.resize());
    d.unlock();
    try Master.has(Master.read(p.m, &buf), &.{"\x1b[6A\r\x1b[J"});
    d.stop();
    try Master.has(Master.read(p.m, &buf), &.{"\x1b7\x1b[r\x1b8\r\x1b[J"});
}
