//! The owner's devices, told apart by a fake LocalAPI.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const tailnet = @import("tailnet.zig");
const libc = std.c;

const me = "{\"Self\":{\"UserID\":7,\"DNSName\":\"box.tail1234.ts.net.\"}}";

fn node(comptime fields: []const u8) []const u8 {
    return "{\"Node\":{" ++ fields ++ "},\"UserProfile\":{\"ID\":7,\"LoginName\":\"x\"}}";
}

test "only a node of this computer's own user is the owner's" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(tailnet.judge(a, me, node("\"User\":7")));
    try testing.expect(tailnet.judge(a, me, node("\"User\":7,\"Sharer\":0,\"Tags\":null")));
    for ([_][]const u8{
        node("\"User\":8"), // another user's
        node("\"User\":7,\"Sharer\":9"), // shared in from another tailnet
        node("\"User\":7,\"ShareeNode\":true"),
        node("\"User\":7,\"Tags\":[\"tag:server\"]"), // tagged
        node("\"User\":0"),
        node("\"Name\":\"x\""),
        "{}",
        "null",
        "no json",
        "",
    }) |who| try testing.expect(!tailnet.judge(a, me, who));
    // a computer that is itself tagged, or does not say whose it is, owns nothing
    try testing.expect(!tailnet.judge(a, "{\"Self\":{\"UserID\":7,\"Tags\":[\"tag:s\"]}}", node("\"User\":7")));
    try testing.expect(!tailnet.judge(a, "{\"Self\":{}}", node("\"User\":7")));
}

const Fake = struct {
    fd: libc.fd_t,
    who: []const u8,
    status: []const u8 = "200 OK",
    silent: bool = false,
    asked: std.atomic.Value(u32) = .init(0),

    fn serve(f: *Fake) void {
        while (true) {
            const c = libc.accept(f.fd, null, null);
            if (c < 0) return;
            defer _ = libc.close(c);
            var buf: [1024]u8 = undefined;
            const n = libc.read(c, &buf, buf.len);
            if (n <= 0) continue;
            const req = buf[0..@intCast(n)];
            const whois = std.mem.indexOf(u8, req, "/whois?addr=100.64.0.9:5555 ") != null;
            if (whois) _ = f.asked.fetchAdd(1, .seq_cst);
            if (f.silent) { // until the asker gives up
                _ = libc.read(c, &buf, buf.len);
                continue;
            }
            var out: [2048]u8 = undefined;
            const got = std.fmt.bufPrint(&out, "HTTP/1.0 {s}\r\n\r\n{s}", .{ f.status, if (whois) f.who else me }) catch return;
            _ = libc.write(c, got.ptr, got.len);
        }
    }
};

test "the question over the socket: cached by address, refused when it fails or is late" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&pbuf, ".zig-cache/tmp/{s}/ts.sock", .{tmp.sub_path});
    var sa: libc.sockaddr.un = .{ .path = @splat(0) };
    @memcpy(sa.path[0..path.len], path);
    const fd = libc.socket(libc.AF.UNIX, libc.SOCK.STREAM, 0);
    try testing.expectEqual(0, libc.bind(fd, @ptrCast(&sa), @sizeOf(libc.sockaddr.un)));
    try testing.expectEqual(0, libc.listen(fd, 4));
    var f: Fake = .{ .fd = fd, .who = node("\"User\":7") };
    const th = try std.Thread.spawn(.{}, Fake.serve, .{&f});
    defer {
        _ = libc.shutdown(fd, libc.SHUT.RDWR);
        th.join();
        _ = libc.close(fd);
    }
    const saved = .{ tailnet.sockets, tailnet.limit_ms };
    defer {
        tailnet.sockets = saved[0];
        tailnet.limit_ms = saved[1];
        tailnet.forget();
    }
    tailnet.sockets = &.{path};
    tailnet.forget();
    const addr: [16]u8 = @splat(9);
    const at = "100.64.0.9:5555";
    try testing.expect(tailnet.ownsAddr(addr, at, 1000));
    try testing.expect(tailnet.ownsAddr(addr, at, 1000 + tailnet.keep_ms - 1));
    try testing.expectEqual(1, f.asked.load(.seq_cst));
    f.who = node("\"User\":8"); // not after 30 s
    try testing.expect(!tailnet.ownsAddr(addr, at, 1000 + tailnet.keep_ms + 1));
    try testing.expectEqual(2, f.asked.load(.seq_cst));
    // an error answer is a no, and is not kept
    tailnet.forget();
    f.who = node("\"User\":7");
    f.status = "404 Not Found";
    try testing.expect(!tailnet.ownsAddr(addr, at, 0));
    f.status = "200 OK";
    try testing.expect(tailnet.ownsAddr(addr, at, 0));
    // a slow one too, within the limit
    tailnet.forget();
    f.silent = true;
    tailnet.limit_ms = 100;
    const t0 = tailnet.nowMs();
    try testing.expect(!tailnet.ownsAddr(addr, at, 0));
    try testing.expect(tailnet.nowMs() - t0 < 2000);
    // no daemon at all
    f.silent = false;
    tailnet.sockets = &.{".zig-cache/tmp/none.sock"};
    try testing.expect(!tailnet.ownsAddr(addr, at, 0));
}
