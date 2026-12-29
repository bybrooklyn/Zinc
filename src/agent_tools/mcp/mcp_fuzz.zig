//! Fuzz targets for MCP in both directions: what a server answers (its tools, its results, over
//! HTTP as events), and what a client sends to ours.
const std = @import("std");
const builtin = @import("builtin");
const fuzz = @import("../../tests/broken_input/fuzz.zig");
const mcp = @import("mcp.zig");
const rpc = @import("mcp_rpc.zig");
const Http = @import("mcp_http.zig");
const wire = @import("../../app/mcp_server/wire.zig");
const head = @import("../../app/mcp_server/head.zig");
const tools = @import("../../app/mcp_server/tools.zig");
const libc = @import("../../operating_systems/pc.zig").c;

/// A server that answers each request with the same bytes.
pub const Fake = struct {
    fd: libc.fd_t,
    port: u16,
    say: []const u8 = "",
    over: std.atomic.Value(bool) = .init(false),
    th: std.Thread = undefined,

    pub fn start(f: *Fake) !void {
        f.fd = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
        var addr: libc.sockaddr.in = .{ .family = libc.AF.INET, .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
        if (libc.bind(f.fd, @ptrCast(&addr), @sizeOf(libc.sockaddr.in)) != 0) return error.BindFailed;
        _ = libc.listen(f.fd, 16);
        var len: libc.socklen_t = @sizeOf(libc.sockaddr.in);
        _ = libc.getsockname(f.fd, @ptrCast(&addr), &len);
        f.port = std.mem.bigToNative(u16, addr.port);
        f.th = try std.Thread.spawn(.{}, run, .{f});
    }

    pub fn stop(f: *Fake) void {
        f.over.store(true, .release);
        _ = libc.shutdown(f.fd, 2);
        f.th.join();
        _ = libc.close(f.fd);
    }

    fn run(f: *Fake) void {
        while (!f.over.load(.acquire)) {
            const c = libc.accept(f.fd, null, null);
            if (c < 0) return;
            defer _ = libc.close(c);
            var b: [4096]u8 = undefined;
            var n: usize = 0;
            while (std.mem.indexOf(u8, b[0..n], "\r\n\r\n") == null and n < b.len) {
                const k = libc.read(c, b[n..].ptr, b.len - n);
                if (k <= 0) break;
                n += @intCast(k);
            }
            var at: usize = 0;
            while (at < f.say.len) {
                const k = libc.send(c, f.say[at..].ptr, f.say.len - at, libc.MSG.NOSIGNAL);
                if (k <= 0) break;
                at += @intCast(k);
            }
            _ = libc.shutdown(c, 1);
            while (libc.read(c, &b, b.len) > 0) {} // (closed with bytes unread, the answer can be lost)
        }
    }
};

const words = [_][]const u8{
    "HTTP/1.1 200 OK\r\n", "HTTP/1.1 404 x\r\n",   "Content-Type: text/event-stream\r\n", "Content-Type: application/json\r\n", "Content-Length: 5\r\n", "Content-Length: 99999999999\r\n", "Transfer-Encoding: chunked\r\n", "Mcp-Session-Id: s1\r\n", "Mcp-Session-Id: \r\n",                         "\r\n",     "\n\n",
    "data: ",              "data:",                "event: message\n",                    ": x\n",                              "id: 1\n",               "5\r\n",                           "0\r\n\r\n",                      "ffffffffffffffff\r\n",   "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}", "\"id\":1", "\"method\":\"ping\"",
    "\"id\":\"s\"",        "\"nextCursor\":\"a\"", "\"error\":{\"message\":\"m\"}",       "\"error\":7",                        "null",                  "\\ud800",                         "\xff",                           "\x00",
};

fn httpOne(f: *Fake, gpa: std.mem.Allocator, in: []const u8) !void {
    f.say = in;
    var b: [40]u8 = undefined;
    const url = try std.fmt.bufPrint(&b, "http://127.0.0.1:{d}/mcp", .{f.port});
    var h: Http = try .init(gpa, std.testing.io, url, &.{});
    defer {
        if (h.session) |s| gpa.free(s); // (deinit would say good-bye to the server)
        h.session = null;
        h.deinit();
    }
    const r = h.request("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"x\"}", 1, rpc.now(std.testing.io) + 1500) catch return;
    defer gpa.free(r);
    const v = try std.json.parseFromSlice(std.json.Value, gpa, r, .{});
    defer v.deinit();
    if (v.value != .object) return error.Invariant; // (mcp.zig counts on it)
}

test "fuzz: an MCP server's answer over HTTP" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const seeds = [_][]const u8{
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nMcp-Session-Id: s1\r\n\r\nevent: message\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/x\"}\n\ndata: {\"jsonrpc\":\"2.0\",\ndata: \"id\":1,\"result\":{}}\n\n",
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 36\r\n\r\n{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}",
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n24\r\n{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\r\n0\r\n\r\n",
    };
    var f: Fake = .{ .fd = -1, .port = 0 };
    try f.start();
    defer f.stop();
    try fuzz.run("mcp_http", &seeds, .{ .iters = 100, .words = &words }, &f, httpOne);
}

fn resultOne(_: void, gpa: std.mem.Allocator, in: []const u8) !void {
    const act = rpc.handle(gpa, in, 1) catch return;
    if (act == .reply) return gpa.free(act.reply);
    if (act != .ours) return;
    // from here on as mcp.zig goes on with it
    const v = try std.json.parseFromSlice(std.json.Value, gpa, in, .{ .allocate = .alloc_always });
    defer v.deinit();
    const r = v.value.object.get("result") orelse return;
    if (r != .object) return;
    const said = try mcp.summarize(gpa, r.object);
    gpa.free(said);
    const l = r.object.get("tools") orelse return;
    const s = try @import("mcp_slim.zig").slim(gpa, l);
    defer gpa.free(s);
    try fuzz.expectJson(gpa, s);
}

test "fuzz: an MCP server's tools and results" {
    const seeds = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"a\"},{\"type\":\"image\",\"data\":\"QUJD\",\"mimeType\":\"image/png\"},{\"type\":\"resource\",\"resource\":{\"uri\":\"u\",\"text\":\"t\"}},{\"type\":\"resource_link\",\"name\":\"n\",\"uri\":\"u\"}],\"structuredContent\":{\"a\":1},\"isError\":false}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[{\"name\":\"a\",\"description\":\"d\",\"inputSchema\":{\"type\":\"object\",\"title\":\"T\",\"$schema\":\"s\",\"properties\":{\"title\":{\"type\":\"string\",\"title\":\"x\"}},\"additionalProperties\":false}}],\"nextCursor\":\"c\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-1,\"message\":\"m\"}}",
    };
    try fuzz.run("mcp_result", &seeds, .{ .iters = 600, .json = true, .words = &words }, {}, resultOne);
}

fn clientOne(_: void, gpa: std.mem.Allocator, in: []const u8) !void {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const cut = if (std.mem.indexOf(u8, in, "\r\n\r\n")) |i| i else 0;
    const h = head.Head.read(in[0..cut]);
    if (h) |x| {
        for ([_]@import("../../server/access/access.zig").Peer{ .loopback, .tailscale, .other }) |p| if (x.near(p) and p == .other) return error.Invariant;
        _ = x.key();
        _ = x.length();
        _ = x.greeting();
    }
    const body = in[if (cut > 0) cut + 4 else 0..];
    for ([_]bool{ true, false }) |known| switch (try wire.read(a, body, known)) {
        .nothing, .cancel => {},
        .fault => |f| try fuzz.expectJson(a, try wire.fault(a, f)),
        .request => |r| {
            if (h) |x| _ = try x.differs(a, &r);
            if (r.progress) |p| try fuzz.expectJson(a, try wire.note(a, p, 1, "x"));
            if (try wire.direct(a, &r, tools.list)) |s| try fuzz.expectJson(a, s) else _ = try tools.read(a, &r);
        },
    };
}

test "fuzz: a client of our MCP server" {
    const meta = "\"_meta\":{\"progressToken\":7,\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{}}";
    const seeds = [_][]const u8{
        "POST /mcp?x HTTP/1.1\r\nHost: 127.0.0.1:8391\r\nAuthorization: Bearer k\r\nContent-Length: 12\r\nMcp-Method: tools/call\r\nMcp-Name: =?base64?dGFzaw==?=\r\n\r\n{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"method\":\"tools/call\",\"params\":{\"name\":\"task\",\"arguments\":{\"task\":\"t\",\"folder\":\"/p\",\"minutes\":5}," ++ meta ++ "}}",
        "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":3}}",
    };
    try fuzz.run("mcp_client", &seeds, .{ .iters = 1000, .json = true, .words = &words }, {}, clientOne);
}

test "an answer whose head ends in an odd way, or that is not ours, does not end the program" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f: Fake = .{ .fd = -1, .port = 0 };
    try f.start();
    defer f.stop();
    for ([_][]const u8{
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\n\n{\"id\":1}",
        "HTTP/1.1 200 OK\n\n",
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nA: b\r\n0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 29\r\n\r\n{\"jsonrpc\":\"2.0\",\"id\":2,\"r\":1}",
    }) |s| try httpOne(&f, std.testing.allocator, s);
}
