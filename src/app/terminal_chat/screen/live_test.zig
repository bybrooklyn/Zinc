//! The speed in the status line, with pieces that a real server sent and when it sent them
//! (testdata/live_wire.txt: `r` thinking, `c` text, `w` a call that is being written; ms; what came).
const std = @import("std");
const t = std.testing;
const io = t.io;
const libc = @import("../../../operating_systems/pc.zig").c;
const rig = @import("../coding/coder_test.zig");
const Who = @import("../who_answers/who.zig").Who;
const loop = @import("../loop.zig");
const info = @import("../who_answers/remote_info.zig");
const History = @import("../typing/history.zig").History;

var times: [512]i64 = undefined;
var told: std.atomic.Value(usize) = .init(0);

fn clock() i64 {
    return times[@min(told.fetchAdd(1, .acq_rel), times.len - 1)];
}

const head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n";

/// The server: it holds after each stretch until the status line was looked at.
const Server = struct {
    fd: libc.fd_t,
    parts: [3][]const u8, // thinking; the call's writing; the second reply's text
    ends: [2][]const u8, // the first reply's, the second's
    looked: std.atomic.Value(usize) = .init(0),

    fn take(s: *Server) libc.fd_t {
        var buf: [65536]u8 = undefined;
        var n: usize = 0;
        const c = libc.accept(s.fd, null, null);
        if (c < 0) return c;
        while (n < buf.len) {
            const got = libc.read(c, buf[n..].ptr, buf.len - n);
            if (got <= 0) break;
            n += @intCast(got);
            const e = std.mem.indexOf(u8, buf[0..n], "\r\n\r\n") orelse continue;
            const at = std.ascii.findIgnoreCase(buf[0..e], "content-length: ") orelse break;
            const len = std.fmt.parseInt(usize, std.mem.sliceTo(buf[at + 16 .. e + 1], '\r'), 10) catch break;
            if (n >= e + 4 + len) break;
        }
        return c;
    }
    fn send(c: libc.fd_t, b: []const u8) void {
        var at: usize = 0;
        while (at < b.len) {
            const n = libc.write(c, b[at..].ptr, b.len - at);
            if (n <= 0) return;
            at += @intCast(n);
        }
    }
    fn hold(s: *Server, k: usize) void {
        while (s.looked.load(.acquire) < k) std.Io.sleep(io, .fromMilliseconds(1), .awake) catch return;
    }
    fn serve(s: *Server) void {
        var c = s.take();
        if (c < 0) return;
        send(c, head);
        send(c, s.parts[0]);
        s.hold(1);
        send(c, s.parts[1]);
        s.hold(2);
        send(c, s.ends[0]);
        _ = libc.close(c);
        c = s.take();
        if (c < 0) return;
        send(c, head);
        send(c, s.parts[2]);
        s.hold(3);
        send(c, s.ends[1]);
        _ = libc.close(c);
    }
};

/// The status line as the composer draws it, once `n` pieces have come.
fn drawn(b: *loop.Composer, n: usize, out: []u8) ![]const u8 {
    var left: usize = 5000;
    while (told.load(.acquire) < n) : (left -= 1) {
        if (left == 0) return error.Stuck;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    const d = &b.c.disp;
    d.lock.lockUncancelable(io); // the last piece is counted
    d.lock.unlock(io);
    var sb: info.Bar = .{};
    sb.fill(b.c, d, b.dock.cols);
    b.draw(&sb);
    for (0..b.dock.was.n) |i| {
        const row = b.dock.was.get(i);
        if (std.mem.indexOf(u8, row, "Qwen4") != null) {
            const k = @min(row.len, out.len);
            @memcpy(out[0..k], row[0..k]);
            return out[0..k];
        }
    }
    return error.NoStatusLine;
}

fn speedIn(row: []const u8) !usize {
    const at = std.mem.indexOf(u8, row, " tok/s") orelse {
        std.debug.print("no speed in: {s}\n", .{row});
        return error.NoSpeed;
    };
    var i = at;
    while (i > 0 and std.ascii.isDigit(row[i - 1])) i -= 1;
    return std.fmt.parseInt(usize, row[i..at], 10);
}

fn turn(c: *@import("../repl.zig").Chat) void {
    c.send("read a.txt and say what is in it") catch |e| std.debug.print("send: {t}\n", .{e});
}

test "live speed: in the chat as it is started, the status line has it while the model thinks, writes a call and answers" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var parts: [3]std.ArrayList(u8) = .{ .empty, .empty, .empty };
    var pieces: [3]usize = .{ 0, 0, 0 };
    var n: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, @embedFile("../testdata/live_wire.txt"), '\n');
    while (lines.next()) |l| {
        const k: usize = switch (l[0]) {
            'r' => 0,
            'w' => 1,
            else => 2,
        };
        const sp = std.mem.indexOfScalarPos(u8, l, 2, ' ').?;
        times[n] = @as(i64, @intCast(k)) * 10_000 + try std.fmt.parseInt(i64, l[2..sp], 10);
        const what = l[sp + 1 ..];
        if (k == 1) try parts[k].print(a, "event: zinc\ndata: {{\"type\":\"writing\",\"name\":\"write_file\",\"what\":\"\",\"lines\":0,\"tokens\":{s}}}\n\n", .{what}) else try parts[k].print(a, "data: {{\"choices\":[{{\"index\":0,\"delta\":{{\"{s}\":{s}}},\"finish_reason\":null}}]}}\n\n", .{ if (k == 0) "reasoning_content" else "content", what });
        pieces[k] += 1;
        n += 1;
    }
    told.store(0, .release);

    var g: rig.Rig = undefined;
    try g.init(&.{}); // its own server answers nothing and is over
    defer g.deinit();
    try g.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    // as `zn chat` starts it: who answers stands beside Zinc's own server (chat.zig, `link`)
    var w: Who = undefined;
    try w.init(t.allocator, io, try g.tmp.dir.realPathFileAlloc(io, ".", a));
    defer w.deinit();
    w.near = false;
    w.home.name = "Qwen4-35B-A3B";
    g.r.who = &w;
    g.r.n_ctx = 65536;
    g.c.disp.clock = &clock;
    var s: Server = .{
        .fd = g.s.fd,
        .parts = .{ parts[0].items, parts[1].items, parts[2].items },
        .ends = .{
            // 40 tok/s, so the figure from a reply's end cannot be taken for a live one
            "data: {\"choices\":[],\"timings\":{\"prompt_n\":900,\"cache_n\":5000,\"predicted_n\":400,\"predicted_ms\":10000}}\n\n" ++
                comptime rig.calls(&.{.{ "read_file", "{\\\"path\\\":\\\"a.txt\\\"}" }}),
            "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n",
        },
    };
    const server = try std.Thread.spawn(.{}, Server.serve, .{&s});
    var hist = History.init(t.allocator, 4);
    defer hist.deinit();
    var b: loop.Composer = .{ .c = &g.c, .busy = true, .dock = .{ .gpa = t.allocator, .io = io, .fd = -1, .cols = 90, .rows = 30, .scr = .{ .gpa = t.allocator } }, .ed = .init(t.allocator, &hist), .menu = .{ .gpa = t.allocator, .io = io }, .waiting = .{ .gpa = t.allocator } };
    defer b.deinit();
    defer b.dock.free();
    const chat = try std.Thread.spawn(.{}, turn, .{&g.c});
    var joined = false;
    defer {
        s.looked.store(3, .release);
        if (!joined) chat.join();
        @import("../../../operating_systems/pc.zig").closeListener(s.fd, g.s.port, server);
        g.s.fd = -1; // (it is closed)
    }

    var rows: [3][600]u8 = undefined;
    // thinking, then the call's arguments, then the next reply's text
    for ([_][2]usize{ .{ 60, 95 }, .{ 80, 115 }, .{ 65, 100 } }, 0..) |want, k| {
        var upto: usize = 0;
        for (pieces[0 .. k + 1]) |p| upto += p;
        const got = try speedIn(try drawn(&b, upto, &rows[k]));
        if (got < want[0] or got > want[1]) {
            std.debug.print("stretch {d}: {d} tok/s\n", .{ k, got });
            return error.TestUnexpectedResult;
        }
        s.looked.store(k + 1, .release);
    }
    chat.join();
    joined = true;
}
