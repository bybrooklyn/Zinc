//! What only some terminals do: its own bar, the hand, its clipboard. A chat in a pty whose other end
//! answers like Ghostty 1.4, and one whose other end does not know any of it.
const std = @import("std");
const rig = @import("coder_test.zig");
const T = @import("../../sys/shutdown_test.zig");
const nowMs = @import("term.zig").nowMs;
const t = std.testing;
const c = std.c;
const win = @import("builtin").os.tag == .windows;

/// A server that answers the chat's messages one after the other. What the chat asks besides (it lets its
/// start be read ahead) takes none of them.
pub const Says = struct {
    fd: c.fd_t,
    port: u16,
    replies: []const []const u8,
    th: std.Thread = undefined,
    typed: std.atomic.Value(usize) = .init(0), // messages read ahead as they were typed

    pub fn start(x: *Says, replies: []const []const u8) !void {
        const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
        var sa: c.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
        var len: c.socklen_t = @sizeOf(@TypeOf(sa));
        try t.expect(c.bind(fd, @ptrCast(&sa), len) == 0 and c.listen(fd, 8) == 0 and c.getsockname(fd, @ptrCast(&sa), &len) == 0);
        x.* = .{ .fd = fd, .port = std.mem.bigToNative(u16, sa.port), .replies = replies };
        x.th = try std.Thread.spawn(.{}, serve, .{x});
    }

    pub fn stop(x: *Says) void {
        @import("../../sys/pc.zig").closeListener(x.fd, x.port, x.th);
    }

    fn serve(x: *Says) void {
        var k: usize = 0;
        while (true) {
            const f = c.accept(x.fd, null, null);
            if (f < 0) return;
            defer _ = c.close(f);
            var b: [64 << 10]u8 = undefined;
            var n: usize = 0;
            const body = while (n < b.len) {
                const got = c.read(f, b[n..].ptr, b.len - n);
                if (got <= 0) break "";
                n += @intCast(got);
                const e = std.mem.indexOf(u8, b[0..n], "\r\n\r\n") orelse continue;
                const at = std.ascii.findIgnoreCase(b[0..e], "content-length: ") orelse break "";
                const want = std.fmt.parseInt(usize, std.mem.sliceTo(b[at + 16 .. e + 1], '\r'), 10) catch break "";
                if (n >= e + 4 + want) break b[e + 4 .. n];
            } else "";
            const head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n";
            const early = std.mem.indexOf(u8, body, "zinc_typed") != null;
            _ = x.typed.fetchAdd(@intFromBool(early), .monotonic);
            const r = if (early or body.len == 0 or k == x.replies.len or std.mem.indexOf(u8, body, "zinc_read_ahead") != null) "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}" else blk: {
                k += 1;
                break :blk x.replies[k - 1];
            };
            if (!std.mem.startsWith(u8, r, "HTTP/")) _ = c.write(f, head, head.len);
            _ = c.write(f, r.ptr, r.len);
        }
    }
};

pub const Far = struct {
    p: T.Pty,
    pid: c.pid_t,
    all: std.ArrayList(u8) = .empty,
    seen: usize = 0, // what `until` found ended here

    pub fn start(g: *rig.Rig, answers: []const u8, comptime env: []const [2][*:0]const u8) !Far {
        const p = T.Pty.open() orelse return error.SkipZigTest;
        var ws: c.winsize = .{ .row = 20, .col = 70, .xpixel = 0, .ypixel = 0 };
        // (as in pty.zig)
        _ = c.ioctl(p.s, @bitCast(@as(c_uint, if (@hasDecl(c.T, "IOCSWINSZ")) c.T.IOCSWINSZ else 0x80087467)), &ws);
        const pid = c.fork();
        if (pid == 0) {
            const pc = @import("../../sys/pc.zig");
            for ([_]c.fd_t{ 0, 1, 2 }) |f| _ = c.dup2(p.s, f);
            for ([_][*:0]const u8{ "TMUX", "STY", "ZELLIJ", "SSH_CONNECTION", "SSH_TTY", "WT_SESSION", "WAYLAND_DISPLAY", "DISPLAY", "NO_COLOR" }) |k| _ = pc.unsetenv(k);
            _ = pc.setenv("TERM", "xterm-256color", 1);
            for (env) |e| _ = pc.setenv(e[0], e[1], 1);
            var b: [4096]u8 = undefined;
            var w = std.Io.File.stdout().writerStreaming(t.io, &b);
            g.c.disp.out = &w.interface;
            g.c.log = &w.interface;
            g.c.awake.ask = noAwake; // (macOS' frameworks do not work in a fork, which this is)
            @import("loop.zig").interactive(&g.c, "/dev/null/history") catch c._exit(3);
            c._exit(0);
        }
        try t.expect(pid > 0);
        var x: Far = .{ .p = p, .pid = pid };
        errdefer x.end();
        try x.until("\x1b[c");
        try x.says("\x1b]11;rgb:1010/1010/1010\x1b\\");
        try x.says(answers);
        try x.says("\x1b[?62;c");
        return x;
    }

    pub fn end(x: *Far) void {
        _ = c.kill(x.pid, .KILL);
        _ = c.waitpid(x.pid, null, 0);
        x.p.close();
        x.all.deinit(t.allocator);
    }

    pub fn says(x: *Far, s: []const u8) !void {
        try t.expectEqual(@as(isize, @intCast(s.len)), c.write(x.p.m, s.ptr, s.len));
    }

    fn read(x: *Far, ms: i32) !bool {
        var fds = [_]c.pollfd{.{ .fd = x.p.m, .events = c.POLL.IN, .revents = 0 }};
        if (c.poll(&fds, 1, ms) <= 0) return false;
        var b: [4096]u8 = undefined;
        const n = c.read(x.p.m, &b, b.len);
        if (n <= 0) return false;
        try x.all.appendSlice(t.allocator, b[0..@intCast(n)]);
        return true;
    }

    /// Reads until `s` comes, behind what was found before.
    pub fn until(x: *Far, s: []const u8) !void {
        const t0 = nowMs();
        while (nowMs() - t0 < 15_000) {
            if (std.mem.indexOfPos(u8, x.all.items, x.seen, s)) |i| {
                x.seen = i + s.len;
                return;
            }
            _ = try x.read(50);
        }
        std.debug.print("{f} did not come, but {f}\n", .{ std.ascii.hexEscape(s, .lower), std.ascii.hexEscape(x.all.items[x.seen..], .lower) });
        return error.TestNotThere;
    }

    fn quiet(x: *Far) !void {
        while (try x.read(300)) {}
        x.seen = x.all.items.len;
    }
};

const like_ghostty = "\x1b[?0u\x1b[?2026;2$y\x1b[?5522;2$y\x1bP>|ghostty 1.4.0\x1b\\";
const waits = "\x1b]9;4;4;100\x1b\\";
const moves = "\x1b]9;4;3;0\x1b\\";
const gone = "\x1b]9;4;0;0\x1b\\";

test "ways: a terminal like Ghostty has the bar, the hand and its clipboard in the chat, and nothing of them after it" {
    if (win) return error.SkipZigTest;
    var sv: Says = undefined;
    try sv.start(&.{ rig.calls(&.{.{ "ask_user", "{\\\"questions\\\":[{\\\"question\\\":\\\"Which?\\\",\\\"options\\\":[{\\\"label\\\":\\\"Left\\\"},{\\\"label\\\":\\\"Right\\\"}]}]}" }}), rig.says("Fine."), "HTTP/1.1 400 Bad Request\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}" });
    defer sv.stop();
    var g: rig.Rig = undefined;
    try g.init(&.{});
    defer g.deinit();
    g.r.port = sv.port;
    var x = try Far.start(&g, like_ghostty, &.{});
    defer x.end();
    try x.until("\x1b[?1003h");
    try x.until("\x1b[?5522h");
    // a turn: something goes on, a question waits, it goes on, it is over
    try x.quiet();
    try x.says("hi\r");
    try x.until(moves);
    try x.until(waits);
    try x.until("Which?");
    try x.quiet();
    try std.Io.sleep(t.io, .fromMilliseconds(700), .awake); // (a quicker answer is taken for typing)
    try x.says("\r");
    try x.until(moves);
    try x.until(gone);
    try x.quiet();
    // an error stays red until a key
    try x.says("again\r");
    try x.until("\x1b]9;4;2;100\x1b\\");
    try x.quiet();
    try x.says("\x15");
    try x.until(gone);
    // the terminal pastes: the words are asked for with the word that came along, and none of them is a command
    try x.says("\x1b]55");
    try std.Io.sleep(t.io, .fromMilliseconds(150), .awake);
    try x.says("22;type=read:status=OK:pw=b25jZQ==\x1b\\\x1b]5522;type=read:status=DATA:mime=Lg==;dGV4dC9wbGFpbiBpbWFnZS9wbmc=\x1b\\\x1b]5522;type=read:status=DONE\x1b\\");
    try x.until("\x1b]5522;type=read:id=z2:pw=b25jZQ==:name=UGFzdGUgZXZlbnQ=;dGV4dC9wbGFpbg==\x1b\\");
    // ("pasted\r/exit\r", over a line that stands still at the worst places)
    for ([_][]const u8{ "\x1b", "]5", "522;type=read:status=OK:id=z2\x1b", "\\\x1b", "]55", "22;type=read:status=DATA:id=z2:mime=dGV4dC9wbGFpbg==;cGFzdGVk", "DS9leGl0DQ==\x1b\\\x1b]5522;type=read:status=DONE:id=z2\x1b", "\\" }) |s| {
        try x.says(s);
        try std.Io.sleep(t.io, .fromMilliseconds(150), .awake);
    }
    const there = x.seen;
    for ([_][]const u8{ "pasted", "/exit" }) |w| { // (the rows come in any order)
        x.seen = there;
        try x.until(w);
    }
    // the hand: over a row of a list, not over an empty one
    try x.says("\x03"); // (the line is empty again)
    try x.quiet();
    try x.says("/mod");
    try x.until("model");
    try x.quiet();
    for (0..20) |y| {
        var b: [32]u8 = undefined;
        try x.says(try std.fmt.bufPrint(&b, "\x1b[<35;6;{d}M", .{y + 1}));
        try std.Io.sleep(t.io, .fromMilliseconds(40), .awake); // (of several at once only the last one counts)
    }
    try x.until("\x1b]22;pointer\x1b\\");
    try x.says("\x1b[<35;6;2M");
    try x.until("\x1b]22;default\x1b\\");
    // told to end, with the bar there
    try x.says("\x15");
    try x.quiet();
    _ = c.kill(x.pid, .TERM);
    const from = x.seen;
    for ([_][]const u8{ gone, "\x1b[?1003l", "\x1b[?5522l", "\x1b[?1049l" }) |s| {
        x.seen = from;
        try x.until(s);
    }
}

test "ways: a terminal that does not say what it is gets none of it, nor one behind tmux; over ssh there is no hand" {
    if (win) return error.SkipZigTest;
    const all = [_][]const u8{ "\x1b]9;4", "\x1b]22;", "\x1b[?1003h", "\x1b[?5522h", "\x1b]5522;" };
    const E = [2][*:0]const u8;
    inline for (.{
        .{ "", &[_]E{}, false },
        .{ "\x1b[?5522;0$y\x1bP>|foot(1.25.0)\x1b\\", &[_]E{}, false },
        .{ like_ghostty, &[_]E{.{ "TMUX", "/tmp/x,1,0" }}, false },
        .{ like_ghostty, &[_]E{.{ "SSH_TTY", "/dev/pts/9" }}, true },
    }) |k| {
        var sv: Says = undefined;
        try sv.start(&.{rig.says("Fine.")});
        defer sv.stop();
        var g: rig.Rig = undefined;
        try g.init(&.{});
        defer g.deinit();
        g.r.port = sv.port;
        var x = try Far.start(&g, k[0], k[1]);
        defer x.end();
        try x.until("\x1b[?1002h");
        try x.quiet();
        try x.says("hi\r");
        try x.until("Fine.");
        if (k[2] or @import("builtin").os.tag != .macos) try x.says("\x16"); // Ctrl+V (a Mac's own clipboard is not for a test)
        try x.quiet();
        for (all, 0..) |s, i| {
            errdefer std.debug.print("{f} to {f}\n", .{ std.ascii.hexEscape(s, .lower), std.ascii.hexEscape(k[0], .lower) });
            try t.expectEqual(k[2] and i != 1 and i != 2, std.mem.indexOf(u8, x.all.items, s) != null);
        }
    }
}

fn noAwake(_: *u32) bool {
    return false;
}
