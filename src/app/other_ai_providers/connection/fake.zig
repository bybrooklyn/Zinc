//! A provider for the tests, on 127.0.0.1: canned answers in their order (or by path), and
//! what was asked is kept.
const std = @import("std");
const pc = @import("../../../operating_systems/pc.zig");
const libc = pc.c;

pub const Answer = struct {
    path: []const u8 = "", // only for a request that ends in this; "": for any
    status: []const u8 = "200 OK",
    extra: []const u8 = "", // headers, each with its \r\n
    kind: []const u8 = "text/event-stream",
    body: []const u8 = "",
    pieces: usize = 0, // sent in pieces of so many bytes
    cut: bool = false, // the connection ends without the rest of what was promised
    hang: bool = false, // after the body it stays silent
    stays: bool = false, // it answers every time
    mute: bool = false, // it hangs up without a word
    leaves: bool = false, // it hangs up after it, and had promised to stay
    late: bool = false, // the end of the transfer does not follow the last word
};

pub const Fake = struct {
    a: std.mem.Allocator, // an arena
    answers: []const Answer,
    used: [32]bool = @splat(false),
    seen: std.ArrayList(Seen) = .empty,
    sock: libc.fd_t = -1,
    port: u16 = 0,
    th: ?std.Thread = null,
    quit: std.atomic.Value(bool) = .init(false),
    shut: bool = false, // it hangs up on everybody, as a line that breaks in a TLS handshake does
    came: std.atomic.Value(usize) = .init(0), // connections
    keeps: bool = false, // a connection stays open for the next request

    pub const Seen = struct { head: []const u8, body: []const u8 };

    pub fn start(f: *Fake) !void {
        f.sock = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
        var addr: libc.sockaddr.in = .{ .family = libc.AF.INET, .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
        if (libc.bind(f.sock, @ptrCast(&addr), @sizeOf(libc.sockaddr.in)) != 0) return error.BindFailed;
        if (libc.listen(f.sock, 16) != 0) return error.ListenFailed;
        var len: libc.socklen_t = @sizeOf(libc.sockaddr.in);
        _ = libc.getsockname(f.sock, @ptrCast(&addr), &len);
        f.port = std.mem.bigToNative(u16, addr.port);
        f.th = try std.Thread.spawn(.{}, loop, .{f});
    }

    pub fn stop(f: *Fake) void {
        f.quit.store(true, .release);
        pc.closeListener(f.sock, f.port, f.th);
    }

    pub fn url(f: *const Fake, path: []const u8) []const u8 {
        return std.fmt.allocPrint(f.a, "http://127.0.0.1:{d}{s}", .{ f.port, path }) catch unreachable;
    }

    fn loop(f: *Fake) void {
        while (!f.quit.load(.acquire)) {
            const c = libc.accept(f.sock, null, null);
            if (c < 0) return;
            defer _ = libc.close(c);
            _ = f.came.fetchAdd(1, .acq_rel);
            if (f.shut) continue;
            while ((f.one(c) catch false) and f.keeps and f.waits(c)) {}
        }
    }

    /// Until something comes; false: nothing does any more.
    fn waits(f: *Fake, c: libc.fd_t) bool {
        while (!f.quit.load(.acquire)) {
            var p = [1]libc.pollfd{.{ .fd = c, .events = libc.POLL.IN, .revents = 0 }};
            if (libc.poll(&p, 1, 20) > 0) return true;
        }
        return false;
    }

    /// True: another request may come over it.
    fn one(f: *Fake, c: libc.fd_t) !bool {
        if (f.keeps and !f.waits(c)) return false;
        var got: std.ArrayList(u8) = .empty;
        var b: [16384]u8 = undefined;
        const e = while (true) {
            if (std.mem.indexOf(u8, got.items, "\r\n\r\n")) |e| {
                const at = std.ascii.findIgnoreCase(got.items[0..e], "content-length: ") orelse break e;
                const len = try std.fmt.parseInt(usize, std.mem.sliceTo(got.items[at + 16 .. e + 1], '\r'), 10);
                if (got.items.len >= e + 4 + len) break e;
            }
            const n = libc.read(c, &b, b.len);
            if (n <= 0) return false;
            try got.appendSlice(f.a, b[0..@intCast(n)]);
        };
        const head = got.items[0..e];
        try f.seen.append(f.a, .{ .head = head, .body = got.items[e + 4 ..] });
        var words = std.mem.splitScalar(u8, head, ' ');
        _ = words.next();
        const path = words.next() orelse "";
        for (f.answers, 0..) |*x, i| {
            if ((f.used[i] and !x.stays) or !std.mem.endsWith(u8, std.mem.sliceTo(path, '?'), x.path)) continue;
            f.used[i] = true;
            if (x.mute) return false;
            const h = try std.fmt.allocPrint(f.a, "HTTP/1.1 {s}\r\n{s}Content-Type: {s}\r\nContent-Length: {d}\r\n{s}\r\n", .{ x.status, x.extra, x.kind, x.body.len + @as(usize, if (x.cut or x.hang or x.late) 1000 else 0), if (f.keeps) "" else "Connection: close\r\n" });
            _ = libc.write(c, h.ptr, h.len);
            var k: usize = 0;
            while (k < x.body.len) {
                const n = if (x.pieces == 0) x.body.len else @min(x.pieces, x.body.len - k);
                if (libc.write(c, x.body[k..].ptr, n) < 0) return false;
                k += n;
                if (x.pieces > 0) nap(1);
            }
            while ((x.hang or x.late) and !f.quit.load(.acquire)) {
                var p = [1]libc.pollfd{.{ .fd = c, .events = libc.POLL.IN, .revents = 0 }};
                if (libc.poll(&p, 1, 20) > 0) return false; // the other side gave up
            }
            return !x.cut and !x.leaves;
        }
        const no = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
        _ = libc.write(c, no, no.len);
        return false;
    }
};

pub fn nap(ms: u32) void {
    const ts: libc.timespec = .{ .sec = 0, .nsec = @intCast(@as(u64, ms) * std.time.ns_per_ms) };
    _ = libc.nanosleep(&ts, null);
}

/// What a reply showed, and a stop after so many bytes of it.
pub const Screen = struct {
    a: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,
    think: std.ArrayList(u8) = .empty,
    said: std.ArrayList(u8) = .empty,
    voids: usize = 0, // how often what came was taken back
    who: [64]u8 = undefined, // who was waited for, as the watchdog's thread said it
    who_n: std.atomic.Value(usize) = .init(0),
    wrote: std.atomic.Value(usize) = .init(0), // tokens, as they are told on the way
    stop_at: usize = std.math.maxInt(usize),
    stopped: std.atomic.Value(bool) = .init(false),
    low: usize = 0, // the seconds in the last line that was said

    /// The last number in a line; 0: none.
    fn figure(t: []const u8) usize {
        const e = std.mem.trimEnd(u8, t, " s");
        var i = e.len;
        while (i > 0 and std.ascii.isDigit(e[i - 1])) i -= 1;
        return std.fmt.parseInt(usize, e[i..], 10) catch 0;
    }

    pub fn sink(s: *Screen) @import("../../terminal_chat/turn.zig").Sink {
        return .{ .ctx = s, .thinking = onThink, .text = onText, .stop = onStop, .tool_start = onStart, .again = onAgain, .wrote = onWrote, .waits = onWaits };
    }
    fn onWaits(ctx: *anyopaque, name: []const u8) void {
        @memcpy(of(ctx).who[0..name.len], name);
        of(ctx).who_n.store(name.len, .release);
    }
    fn onWrote(ctx: *anyopaque, n: usize) void {
        of(ctx).wrote.store(n, .release);
    }
    fn of(ctx: *anyopaque) *Screen {
        return @ptrCast(@alignCast(ctx));
    }
    fn onText(ctx: *anyopaque, t: []const u8) anyerror!void {
        const s = of(ctx);
        try s.text.appendSlice(s.a, t);
        if (s.text.items.len >= s.stop_at) s.stopped.store(true, .release);
    }
    fn onThink(ctx: *anyopaque, t: []const u8) anyerror!void {
        const s = of(ctx);
        try s.think.appendSlice(s.a, t);
    }
    fn onStart(ctx: *anyopaque, t: []const u8) anyerror!void {
        const s = of(ctx);
        const same = @import("../../terminal_chat/screen/live.zig").same;
        const last = std.mem.trimEnd(u8, s.said.items, "\n");
        const line = last[if (std.mem.lastIndexOfScalar(u8, last, '\n')) |i| i + 1 else 0..];
        if (line.len > 0 and std.mem.eql(u8, same(line), same(t)) and figure(t) < s.low) { // (it counts down)
            s.low = figure(t);
            return;
        }
        s.low = figure(t);
        try s.said.print(s.a, "{s}\n", .{t});
    }
    fn onAgain(ctx: *anyopaque, _: []const u8) anyerror!void {
        of(ctx).voids += 1;
    }
    fn onStop(ctx: *anyopaque) bool {
        return of(ctx).stopped.load(.acquire);
    }
};
