//! The bottom rows over a pty: what it writes, a terminal reads. How it looks is checked with
//! pictures of a real chat (docs/29).
const std = @import("std");
const Pty = @import("../../../operating_systems/shutdown_test.zig").Pty;
const Dock = @import("dock.zig").Dock;
const term = @import("term.zig");
const Row = @import("../typing/menu.zig").Row;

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
    /// The other end read all the time, into a pipe the test reads when it likes: macOS keeps only
    /// 1 KB of a pty, and a write longer than that waits for its reader.
    const Relay = struct {
        fds: [2]std.c.fd_t = undefined,
        done: std.atomic.Value(bool) = .init(false),
        thread: std.Thread = undefined,
        fn start(r: *Relay, m: std.c.fd_t) !void {
            if (std.c.pipe(&r.fds) != 0) return error.Unexpected;
            r.thread = try std.Thread.spawn(.{}, run, .{ r, m });
        }
        fn run(r: *Relay, m: std.c.fd_t) void {
            var buf: [1024]u8 = undefined;
            var fds = [_]std.c.pollfd{.{ .fd = m, .events = std.c.POLL.IN, .revents = 0 }};
            while (!r.done.load(.acquire)) {
                if (std.c.poll(&fds, 1, 10) <= 0) continue;
                const n = std.c.read(m, &buf, buf.len);
                if (n <= 0 or std.c.write(r.fds[1], &buf, @intCast(n)) != n) return;
            }
        }
        fn stop(r: *Relay) void {
            r.done.store(true, .release);
            r.thread.join();
            for (r.fds) |f| _ = std.c.close(f);
        }
    };
    fn has(s: []const u8, all: []const []const u8) !void {
        for (all) |x| if (std.mem.indexOf(u8, s, x) == null) {
            std.debug.print("no {f} in {f}\n", .{ std.ascii.hexEscape(x, .lower), std.ascii.hexEscape(s, .lower) });
            return error.TestUnexpectedResult;
        };
    }
};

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

    var relay: Master.Relay = .{};
    try relay.start(p.m);
    defer relay.stop();
    const from = relay.fds[0]; // what the terminal was sent

    var buf: [8192]u8 = undefined;
    var d: Dock = .{ .gpa = std.testing.allocator, .io = std.testing.io, .fd = p.s };
    d.start();
    try Master.has(Master.read(from, &buf), &.{"\x1b[1;16r"}); // 20 rows, 4 of them down here
    const T = struct {
        fn draw(x: *Dock, line: []const u8, menu: []const Row) void {
            x.lock();
            defer x.unlock();
            x.draw(.{ .line = line, .cur = line.len, .now = "Reading", .left = "~/a", .right = "model", .menu = menu });
        }
    };
    T.draw(&d, "hi", &.{});
    // the working row and the empty one under it make six: the text moves up two
    try Master.has(Master.read(from, &buf), &.{ "\x1b8\x1bD\x1bD\x1b[2A\x1b7\x1b[1;14r", "Reading", "────────────", "›", " hi", "~/a", "model", "\x1b[18;5H" });
    try d.w.writeAll("Hello \x1b[1mworld\n");
    try d.w.flush();
    try Master.has(Master.read(from, &buf), &.{"\x1b8Hello \x1b[1mworld\r\n\x1b7\x1b[18;5H"});
    T.draw(&d, "one\ntwo", &.{ .{ .name = "/a", .on = true }, .{ .name = "/b" } });
    try Master.has(Master.read(from, &buf), &.{ "\x1b[4A\x1b7\x1b[1;10r", "two", "/a" });
    T.draw(&d, "", &.{}); // fewer rows: the text stays where it is
    const less = Master.read(from, &buf);
    try Master.has(less, &.{ "\x1b[11;1H\x1b[0m\x1b[K\x1b[12;1H\x1b[0m\x1b[K\x1b[13;1H\x1b[0m\x1b[K\x1b[14;1H\x1b[0m\x1b[K\x1b[1;14r", "\x1b[18;3H" });
    try std.testing.expect(std.mem.indexOf(u8, less, "\x1b7") == null);
    T.draw(&d, "x", &.{}); // a letter costs its place and itself
    try std.testing.expectEqualStrings("\x1b[18;3H\x1b[mx", Master.read(from, &buf));
    T.draw(&d, "x", &.{}); // the same again: nothing
    try std.testing.expectEqual(@as(usize, 0), Master.read(from, &buf).len);
    T.draw(&d, "a\x1b]52;c;QQ==\x07\x1b[2Jb", &.{}); // (an old message from a file: its sequences stay out)
    const odd = Master.read(from, &buf);
    try std.testing.expect(std.mem.indexOf(u8, odd, "ab") != null and std.mem.indexOf(u8, odd, "\x1b]") == null and std.mem.indexOf(u8, odd, "\x1b[2J") == null);
    T.draw(&d, "x", &.{});
    _ = Master.read(from, &buf);
    d.lock();
    d.clear(); // Ctrl+L: what is on screen goes up into the scrollback first
    d.unlock();
    const gone = Master.read(from, &buf);
    try std.testing.expect(std.mem.count(u8, gone, "\n") == 14 and std.mem.indexOf(u8, gone, "\n\x1b[2J") != null);
    d.lock();
    d.clear(); // nothing new: no rows of blanks
    d.unlock();
    try std.testing.expect(std.mem.indexOf(u8, Master.read(from, &buf), "\n") == null);
    T.draw(&d, "x", &.{});
    _ = Master.read(from, &buf);
    d.rows = 9; // a low window: a menu leaves the line in sight, and shows the chosen one
    var menu: [9]Row = undefined;
    for (&menu, 0..) |*m, i| m.* = .{ .name = ([_][]const u8{ "/m0", "/m1", "/m2", "/m3", "/m4", "/m5", "/m6", "/m7", "/m8" })[i], .on = i == 5 };
    T.draw(&d, "/lin", &menu);
    const low = Master.read(from, &buf);
    try Master.has(low, &.{ "/lin", "/m3", "/m5" });
    try std.testing.expect(std.mem.indexOf(u8, low, "/m2") == null and std.mem.indexOf(u8, low, "/m6") == null);
    d.rows = 20;
    T.draw(&d, "x", &.{});
    _ = Master.read(from, &buf);
    ws.col = 30; // each of the box's rows is two now
    _ = std.c.ioctl(p.s, @bitCast(@as(c_uint, set)), &ws);
    d.lock();
    try std.testing.expect(d.resize() and !d.resize());
    d.unlock();
    try Master.has(Master.read(from, &buf), &.{"\x1b[6A\r\x1b[J"});
    // text that waits as the window changes is written once the old rows are gone
    T.draw(&d, "x", &.{});
    _ = Master.read(from, &buf);
    const long: [5000]u8 = @splat('w'); // more than its buffer holds: taken in, and not drawn yet
    try d.w.writeAll(&long);
    ws.col = 40;
    _ = std.c.ioctl(p.s, @bitCast(@as(c_uint, set)), &ws);
    d.lock();
    try std.testing.expect(d.resize());
    d.unlock();
    const late = Master.read(from, &buf);
    try std.testing.expect(std.mem.indexOf(u8, late, "\x1b[J").? < std.mem.indexOf(u8, late, "ww").? and !d.fresh and !d.ended);
    d.stop();
    try Master.has(Master.read(from, &buf), &.{"\x1b7\x1b[r\x1b8\r\x1b[J"});
}

test "chat pty: far away and in the terminal's own history, a terminal that stops reading loses no line" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // Windows: no pty
    const p = Pty.open() orelse return error.SkipZigTest;
    defer p.close();
    var ws: std.c.winsize = .{ .row = 20, .col = 60, .xpixel = 0, .ypixel = 0 };
    _ = std.c.ioctl(p.s, @bitCast(@as(c_uint, if (@hasDecl(std.c.T, "IOCSWINSZ")) std.c.T.IOCSWINSZ else 0x80087467)), &ws);
    var sink: std.Io.Writer.Discarding = .init(&.{});
    var raw = try term.Raw.enter(p.s, &sink.writer);
    defer raw.leave();
    const Reader = struct {
        got: std.ArrayList(u8) = .empty,
        done: std.atomic.Value(bool) = .init(false),
        fn run(r: *@This(), m: std.c.fd_t) void {
            var buf: [4096]u8 = undefined;
            while (true) {
                const some = Master.read(m, &buf);
                r.got.appendSlice(std.testing.allocator, some) catch return;
                if (some.len == 0 and r.done.load(.acquire)) return;
            }
        }
    };
    var r: Reader = .{};
    defer r.got.deinit(std.testing.allocator);
    var d: Dock = .{ .gpa = std.testing.allocator, .io = std.testing.io, .fd = p.s, .far = true };
    var buf: [4096]u8 = undefined;
    d.start();
    _ = Master.read(p.m, &buf);
    for (0..3000) |i| try d.w.print("row {d:0>4} of a long answer that nobody fetches for a while\n", .{i});
    try d.w.flush();
    d.lock();
    d.drawn_at = 0;
    d.show(.{ .left = "~/a" }); // nothing is read: it gives up on this one
    const stuck = d.stuck;
    d.unlock();
    const th = try std.Thread.spawn(.{}, Reader.run, .{ &r, p.m });
    var n: usize = 0;
    while (n < 100 and (d.stuck or d.late.items.len > 0)) : (n += 1) {
        _ = term.takes(d.fd, 100);
        d.lock();
        d.show(.{ .left = "~/a" });
        d.unlock();
    }
    d.stop();
    r.done.store(true, .release);
    th.join();
    try std.testing.expect(stuck);
    var rows: usize = 0;
    var at: usize = 0;
    var name: [16]u8 = undefined;
    for (0..3000) |i| {
        const x = try std.fmt.bufPrint(&name, "row {d:0>4}", .{i});
        if (std.mem.indexOfPos(u8, r.got.items, at, x)) |k| {
            at = k;
            rows += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 3000), rows); // each one, in order
}

test "chat pty: far away the words wait for the picture, a typed letter does not, and the wheel is one picture" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // Windows: no pty
    const p = Pty.open() orelse return error.SkipZigTest;
    defer p.close();
    var ws: std.c.winsize = .{ .row = 20, .col = 60, .xpixel = 0, .ypixel = 0 };
    _ = std.c.ioctl(p.s, @bitCast(@as(c_uint, if (@hasDecl(std.c.T, "IOCSWINSZ")) std.c.T.IOCSWINSZ else 0x80087467)), &ws);
    var sink: std.Io.Writer.Discarding = .init(&.{});
    var raw = try term.Raw.enter(p.s, &sink.writer);
    defer raw.leave();
    var buf: [16384]u8 = undefined;
    var d: Dock = .{ .gpa = std.testing.allocator, .io = std.testing.io, .fd = p.s, .far = true, .scr = .{ .gpa = std.testing.allocator } };
    d.start();
    const T = struct {
        fn show(x: *Dock, line: []const u8) void {
            x.lock();
            defer x.unlock();
            x.show(.{ .line = line, .cur = line.len, .left = "~/a" });
        }
        fn reads(m: std.c.fd_t, b: []u8, n: *usize) void {
            n.* = Master.read(m, b).len;
        }
        /// What comes of it when the other end reads meanwhile (macOS keeps only 1 KB between them).
        fn shown(x: *Dock, line: []const u8, m: std.c.fd_t, b: []u8) ![]const u8 {
            var n: usize = 0;
            const th = try std.Thread.spawn(.{}, reads, .{ m, b, &n });
            show(x, line);
            th.join();
            return b[0..n];
        }
    };
    T.show(&d, "");
    _ = Master.read(p.m, &buf);
    for (0..50) |i| {
        try d.w.print("row {d}\n", .{i});
        try d.w.flush();
    }
    try std.testing.expectEqual(@as(usize, 0), Master.read(p.m, &buf).len); // the chat's thread writes nothing
    try std.testing.expectEqual(@as(?i32, 0), d.due());
    T.show(&d, ""); // (the text takes the free rows)
    const all = Master.read(p.m, &buf);
    try Master.has(all, &.{"row 49"});
    try std.testing.expect(std.mem.indexOf(u8, all, "row 12") == null); // what scrolled past was never sent
    for (50..55) |i| try d.w.print("row {d}\n", .{i});
    try d.w.flush();
    d.drawn_at = 0;
    T.show(&d, "h");
    const one = Master.read(p.m, &buf);
    errdefer for (one) |c| std.debug.print("{c}", .{if (c == 0x1b) '^' else c});
    try std.testing.expect(std.mem.startsWith(u8, one, "\x1b[18;3H\x1b[mh\x1b[?2026h")); // the letter first
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, one, "\x1b[?2026h"));
    try Master.has(one, &.{ "row 54", "\x1b[18;4H\x1b[?2026l" });
    try std.testing.expect(d.due() == null);
    d.lock();
    for (0..10) |_| d.scroll(-1);
    d.unlock();
    d.drawn_at = term.nowMs() + 10_000; // just now there was a picture
    try std.testing.expect(d.due().? > 0);
    T.show(&d, "hi");
    try std.testing.expectEqualStrings("\x1b[18;4H\x1b[mi", Master.read(p.m, &buf));
    d.drawn_at = 0;
    T.show(&d, "hi");
    const up = Master.read(p.m, &buf);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, up, "\x1b[10T"));
    T.show(&d, "hi");
    try std.testing.expectEqual(@as(usize, 0), Master.read(p.m, &buf).len);
    d.far = false; // near: a long text is one picture, when it is flushed
    d.lock();
    d.scroll(99);
    d.unlock();
    T.show(&d, "hi");
    try std.testing.expect(std.mem.indexOf(u8, Master.read(p.m, &buf), "row 49") != null); // at once
    const long = "a line of a long text that goes on and on\n";
    for (0..2000) |_| try d.w.writeAll(long);
    try std.testing.expectEqual(@as(usize, 0), Master.read(p.m, &buf).len);
    try d.w.flush();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, Master.read(p.m, &buf), "\x1b[?2026h"));
    // a line that is dead: what is drawn is dropped after a moment, and the end does not hang
    d.far = true;
    const own = term.reopen(p.s).?;
    d.own_fd = own;
    d.fd = own;
    var n: usize = 0;
    while (!d.stuck and n < 400) : (n += 1) {
        for (0..40) |i| try d.w.print("{d} {d} filling the line with words that nobody fetches at the other end\n", .{ n, i });
        try d.w.flush();
        d.drawn_at = 0;
        T.show(&d, if (n % 2 == 0) "a" else "b");
    }
    try std.testing.expect(d.stuck);
    T.show(&d, "hi"); // (at once)
    try std.testing.expectEqual(@as(?i32, 500), d.due()); // looked at now and then,
    while (Master.read(p.m, &buf).len > 0) {}
    try std.testing.expectEqual(@as(?i32, 0), d.due()); // and drawn when it takes something, also when nothing else goes on
    const anew = try T.shown(&d, "hi", p.m, &buf);
    try std.testing.expect(!d.stuck);
    try Master.has(anew, &.{ "hi", "filling" }); // all of it anew
    d.sync = false; // a terminal that shows each byte as it comes: at least the cursor stands still
    d.lock();
    d.clear();
    d.unlock();
    const still = try T.shown(&d, "hi", p.m, &buf);
    try std.testing.expect(std.mem.startsWith(u8, still, "\x1b[?25l") and std.mem.endsWith(u8, still, "\x1b[?25h") and std.mem.indexOf(u8, still, "\x1b[2J") == null);
    d.stop();
}

test "chat pty: a long text that waits while the box is held comes whole, and each piece of it costs only itself" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // Windows: no pty
    const a = std.testing.allocator;
    var d: Dock = .{ .gpa = a, .io = std.testing.io, .fd = -1 };
    d.start();
    defer d.free();
    d.hold(true);
    const t0 = term.nowMs();
    for (0..400_000) |i| { // 3 MB, a word at a time; a character and a colour come in two pieces
        try d.w.writeAll(if (i % 1000 == 7) "\x1b[1" else if (i % 1000 == 8) "mbold" else if (i % 1000 == 9) "\xe6\x97" else if (i % 1000 == 10) "\xa5 day" else "eight... ");
        try d.w.flush();
        if (term.nowMs() - t0 > 60_000) return error.TooSlow;
    }
    try d.w.writeAll("\nend\n");
    try d.w.flush();
    d.lock();
    defer d.unlock();
    try std.testing.expect(d.fresh and d.seen == d.pend.items.len and d.pend.items.len > 3_000_000);
    try std.testing.expect(std.unicode.utf8ValidateSlice(d.pend.items) and std.mem.endsWith(u8, d.pend.items, "eight... \nend\n"));
}
