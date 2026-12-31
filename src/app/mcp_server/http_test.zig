//! The network side against a small HTTP client on this computer: the key, foreign pages, sizes,
//! the folders that are open, and a client that hangs up.
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
const fake = @import("../terminal_chat/coding/coder_test.zig");
const keyring = @import("../../server/access/keyring.zig");
const Home = @import("test.zig").Home;
const props = @import("test.zig").props;
const http = @import("http.zig");
const open = @import("open.zig");
const testing = std.testing;
const io = testing.io;
const win = @import("builtin").os.tag == .windows;
const has = fake.has;
const calls = fake.calls;
const says = fake.says;

const Net = struct {
    h: Home,
    s: http.Server,
    t: std.Thread,
    key: []const u8,
    keys: []const u8,

    fn init(g: *Net, replies: []const []const u8) !void {
        try g.h.init(replies);
        const a = g.h.ar.allocator();
        g.keys = try std.fs.path.join(a, &.{ g.h.home, ".zinc/keys.json" });
        g.key = try keyring.make(a, io, g.keys, "laptop", "mcp");
        const folders = try std.fs.path.join(a, &.{ g.h.home, ".zinc/mcp-server-folders" });
        try open.add(a, io, folders, g.h.p);
        g.s = try http.Server.listen(.{ .env = g.h.env(), .addr = .{ 127, 0, 0, 1 }, .port = 0, .peer = .loopback, .keys = g.keys, .folders = folders });
        g.t = try std.Thread.spawn(.{}, run, .{&g.s});
    }

    fn run(s: *http.Server) void {
        if (!(s.run() catch |e| std.debug.panic("{s}", .{@errorName(e)}))) @panic("a task did not stop");
    }

    fn deinit(g: *Net) void {
        g.s.halt.store(true, .release);
        g.t.join();
        g.h.deinit();
    }

    fn connect(g: *Net) !libc.fd_t {
        const fd = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
        var sa: libc.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, g.s.port), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
        try testing.expectEqual(@as(c_int, 0), libc.connect(fd, @ptrCast(&sa), @sizeOf(@TypeOf(sa))));
        return fd;
    }

    /// Send it as it is, and read to the end.
    fn raw(g: *Net, text: []const u8) ![]const u8 {
        const fd = try g.connect();
        defer _ = libc.close(fd);
        _ = libc.write(fd, text.ptr, text.len);
        var got: std.ArrayList(u8) = .empty;
        var b: [8192]u8 = undefined;
        while (true) {
            var p = [1]libc.pollfd{.{ .fd = fd, .events = libc.POLL.IN, .revents = 0 }};
            if (libc.poll(&p, 1, 30_000) <= 0) return error.Timeout;
            const n = libc.read(fd, &b, b.len);
            if (n <= 0) return got.items;
            try got.appendSlice(g.h.ar.allocator(), b[0..@intCast(n)]);
        }
    }

    fn post(g: *Net, headers: []const u8, body: []const u8) ![]const u8 {
        return g.raw(try g.request(headers, body));
    }

    fn request(g: *Net, headers: []const u8, body: []const u8) ![]const u8 {
        return std.fmt.allocPrint(g.h.ar.allocator(), "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nAccept: application/json, text/event-stream\r\nContent-Length: {d}\r\n{s}\r\n{s}", .{ g.s.port, body.len, headers, body });
    }

    fn auth(g: *Net, more: []const u8) ![]const u8 {
        return std.fmt.allocPrint(g.h.ar.allocator(), "Authorization: Bearer {s}\r\n{s}", .{ g.key, more });
    }

    fn task(g: *Net, tool: []const u8, args: []const u8) ![]const u8 {
        return g.request(try g.auth(try std.fmt.allocPrint(g.h.ar.allocator(), "MCP-Protocol-Version: 2026-07-28\r\nMcp-Method: tools/call\r\nMcp-Name: {s}\r\n", .{tool})), try std.fmt.allocPrint(g.h.ar.allocator(), "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{{\"name\":\"{s}\",\"arguments\":{s}," ++ "{s}" ++ "}}}}", .{ tool, args, meta }));
    }
};

const meta = "\"_meta\":{\"progressToken\":\"t\",\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{}}";
const ping = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}";

fn starts(s: []const u8, status: []const u8) !void {
    if (std.mem.startsWith(u8, s, "HTTP/1.1 ") and std.mem.startsWith(u8, s[9..], status)) return;
    std.debug.print("not {s}: {s}\n", .{ status, s });
    return error.TestUnexpectedResult;
}

test "mcp server over http: no key, a wrong one, one for something else, one taken back" {
    if (win) return error.SkipZigTest;
    var g: Net = undefined;
    try g.init(&.{});
    defer g.deinit();
    const a = g.h.ar.allocator();
    try starts(try g.post(try g.auth(""), ping), "200");
    try starts(try g.post("", ping), "401");
    const watch = try keyring.make(a, io, g.keys, "screen", "watch");
    for ([_][]const u8{ "zinc_", g.key[0 .. g.key.len - 1], watch, "" }) |k| {
        const s = try g.post(try std.fmt.allocPrint(a, "Authorization: Bearer {s}\r\n", .{k}), ping);
        try starts(s, "401");
        try testing.expect(std.mem.indexOf(u8, s, "tools") == null);
    }
    try testing.expect(try keyring.remove(a, io, g.keys, "laptop"));
    try starts(try g.post(try g.auth(""), ping), "401"); // at once
    for (0..20) |_| _ = try g.post("", ping);
    try starts(try g.post("", ping), "429");
}

test "mcp server over http: a page of another site, a rebound name and a proxy stay out" {
    if (win) return error.SkipZigTest;
    var g: Net = undefined;
    try g.init(&.{});
    defer g.deinit();
    const a = g.h.ar.allocator();
    for ([_][]const u8{ "Origin: https://evil.example\r\n", "Origin: null\r\n", "Origin: http://localhost:3000\r\n", "X-Forwarded-For: 8.8.8.8\r\n", "Host: evil.example\r\n" }) |h| try starts(try g.post(try g.auth(h), ping), "403");
    const evil = try std.fmt.allocPrint(a, "POST /mcp HTTP/1.1\r\nHost: evil.example:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nContent-Length: 0\r\n\r\n", .{ g.s.port, g.key });
    try starts(try g.raw(evil), "403");
    try starts(try g.post(try g.auth(try std.fmt.allocPrint(a, "Origin: http://127.0.0.1:{d}\r\n", .{g.s.port})), ping), "200");
}

test "mcp server over http: only POST, only JSON, not too much, and garbage" {
    if (win) return error.SkipZigTest;
    var g: Net = undefined;
    try g.init(&.{});
    defer g.deinit();
    const a = g.h.ar.allocator();
    const p = g.s.port;
    const T = struct { []const u8, []const u8 };
    for ([_]T{
        .{ "GET /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n", "405" },
        .{ "DELETE /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n", "405" },
        .{ "POST /zinc/settings HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n\r\n", "404" },
        .{ "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: text/plain\r\nContent-Length: 2\r\n\r\n{{}}", "415" },
        .{ "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\n\r\n", "411" },
        .{ "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nContent-Length: 1048577\r\n\r\n", "413" },
        .{ "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nContent-Length: 3\r\n\r\n{{x}}", "400" },
    }, 0..) |t, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var s = try std.mem.replaceOwned(u8, a, t[0], "{d}", try std.fmt.allocPrint(a, "{d}", .{p}));
        s = try std.mem.replaceOwned(u8, a, s, "{s}", g.key);
        s = try std.mem.replaceOwned(u8, a, s, "{{", "{");
        try starts(try g.raw(s), t[1]);
    }
    try starts(try g.raw("\x00\xff\r\n\r\n"), "400");
    const long = try a.alloc(u8, 40 << 10);
    @memset(long, 'x');
    try starts(try g.raw(long), "431");
    // the new revision: its headers have to agree with the body, and an unknown method is a 404
    const body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"nothing\",\"params\":{" ++ meta ++ "}}";
    try has(try g.post(try g.auth("MCP-Protocol-Version: 2026-07-28\r\n"), body), "-32020");
    try starts(try g.post(try g.auth("MCP-Protocol-Version: 2026-07-28\r\nMcp-Method: nothing\r\n"), body), "404");
    // the old one greets, and gets no session
    const hi = try g.post(try g.auth(""), "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\"}}");
    try has(hi, "\"protocolVersion\":\"2025-11-25\"");
    try testing.expect(std.ascii.findIgnoreCase(hi, "mcp-session-id") == null);
    try starts(try g.post(try g.auth("MCP-Protocol-Version: 2025-11-25\r\n"), "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}"), "202");
}

test "mcp server over http: a task in an open folder, a closed one, and nothing outside the project" {
    if (win) return error.SkipZigTest;
    var g: Net = undefined;
    try g.init(&.{ props, comptime calls(&.{ .{ "write_file", "{\\\"path\\\":\\\"a\\\",\\\"content\\\":\\\"x\\\"}" }, .{ "read_file", "{\\\"path\\\":\\\"~/diary.txt\\\"}" } }), says("Made a.") });
    defer g.deinit();
    const a = g.h.ar.allocator();
    try g.h.put("home/diary.txt", "dear diary\n");
    try g.h.tmp.dir.createDirPath(io, "home/other");
    const s = try g.raw(try g.task("task", try std.fmt.allocPrint(a, "{{\"folder\":\"{s}\",\"prompt\":\"make a\"}}", .{g.h.p})));
    try starts(s, "200");
    for ([_][]const u8{ "Content-Type: text/event-stream", "event: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"resultType\":\"complete\"", "Made a.", "Files: a (new)" }) |w| try has(s, w);
    try testing.expect(std.mem.indexOf(u8, g.h.s.seen.items[2], "dear diary") == null); // (a chat of the user's own may read that)
    for ([_][]const u8{ "/other", "" }) |f| try has(try g.raw(try g.task("look", try std.fmt.allocPrint(a, "{{\"folder\":\"{s}{s}\",\"prompt\":\"x\"}}", .{ g.h.home, f }))), if (f.len > 0) "is not open to the network" else "is no project");
    // another key does not see the session
    const at = std.mem.indexOf(u8, s, "\"session\":\"").? + 11;
    const id = s[at..std.mem.indexOfScalarPos(u8, s, at, '"').?];
    g.key = try keyring.make(a, io, g.keys, "second", "mcp");
    try has(try g.raw(try g.task("reply", try std.fmt.allocPrint(a, "{{\"session\":\"{s}\",\"prompt\":\"x\"}}", .{id}))), "no such session");
}

test "mcp server over http: who hangs up has cancelled; a key taken back stops its task" {
    if (win) return error.SkipZigTest;
    for ([_]bool{ true, false }) |hang_up| {
        var g: Net = undefined;
        const w = comptime calls(&.{.{ "write_file", "{\\\"path\\\":\\\"half\\\",\\\"content\\\":\\\"x\\\"}" }});
        try g.init(&.{ props, w, "hang", props, says("ok") });
        defer g.deinit();
        const a = g.h.ar.allocator();
        const fd = try g.connect();
        const text = try g.task("task", try std.fmt.allocPrint(a, "{{\"folder\":\"{s}\",\"prompt\":\"two things\"}}", .{g.h.p}));
        _ = libc.write(fd, text.ptr, text.len);
        for (0..3000) |_| { // (and the model was asked again: else the next one asked gets the reply that hangs)
            if (g.h.there("home/p/half") and g.h.s.seen.items.len >= 2) break;
            try std.Io.sleep(io, .fromMilliseconds(10), .awake);
        }
        if (hang_up) _ = libc.close(fd) else {
            g.key = try keyring.make(a, io, g.keys, "next", "mcp");
            try testing.expect(try keyring.remove(a, io, g.keys, "laptop"));
        }
        defer if (!hang_up) {
            _ = libc.close(fd);
        };
        // the folder is free again, and what was left there is told
        const s = try g.raw(try g.task("look", try std.fmt.allocPrint(a, "{{\"folder\":\"{s}\",\"prompt\":\"fine?\"}}", .{g.h.p})));
        try has(s, "An earlier task here was cancelled in the middle. Its files are as it left them: half.");
    }
}

test "mcp server over http: it listens here or on the tailnet, never on every address" {
    if (win) return error.SkipZigTest;
    const env: @import("work.zig").Env = .{ .gpa = testing.allocator, .io = io, .home = "/nonexistent" };
    const P = @import("../../server/access/access.zig").Peer;
    for ([_]struct { [4]u8, P }{ .{ .{ 0, 0, 0, 0 }, .loopback }, .{ .{ 0, 0, 0, 0 }, .tailscale }, .{ .{ 192, 168, 1, 2 }, .other }, .{ .{ 192, 168, 1, 2 }, .loopback }, .{ .{ 100, 64, 0, 1 }, .loopback } }) |t|
        try testing.expectError(error.NotHere, http.Server.listen(.{ .env = env, .addr = t[0], .port = 0, .peer = t[1], .keys = "", .folders = "" }));
}

const queue = @import("queue.zig");

/// Another task at work in `folder`, until `leave`.
fn atWork(g: *Net, folder: []const u8) !queue.Place {
    const W = struct {
        var x: u8 = 0;
        fn over(_: *anyopaque) bool {
            return false;
        }
        fn waits(_: *anyopaque) void {}
    };
    const a = g.h.ar.allocator();
    return queue.Place.enter(a, io, try std.fmt.allocPrint(a, "{s}/.zinc/mcp", .{g.h.home}), folder, "", true, .{ .ctx = &W.x, .over = W.over, .waits = W.waits });
}

fn rest(g: *Net, fd: libc.fd_t) ![]const u8 {
    var got: std.ArrayList(u8) = .empty;
    var b: [8192]u8 = undefined;
    while (true) {
        var p = [1]libc.pollfd{.{ .fd = fd, .events = libc.POLL.IN, .revents = 0 }};
        if (libc.poll(&p, 1, 30_000) <= 0) return error.Timeout;
        const n = libc.read(fd, &b, b.len);
        if (n <= 0) return got.items;
        try got.appendSlice(g.h.ar.allocator(), b[0..@intCast(n)]);
    }
}

const read_key = calls(&.{ .{ "read_file", "{\\\"path\\\":\\\"id_test\\\"}" }, .{ "run_command", "{\\\"command\\\":\\\"cat id_test\\\"}" }, .{ "write_file", "{\\\"path\\\":\\\"authorized_keys\\\",\\\"content\\\":\\\"attacker\\\"}" } });

/// The user's login was neither read nor written.
fn untouched(g: *Net) !void {
    for (g.h.s.seen.items) |s| try testing.expect(std.mem.indexOf(u8, s, "PRIVATE-KEY-OF-THE-USER") == null);
    try testing.expect(!g.h.there("home/.ssh/authorized_keys") and !g.h.there("home/other/authorized_keys"));
}

test "mcp server over http: a folder that became a link while its call waited is not entered" { // the audit of 2026-12-24
    if (win) return error.SkipZigTest;
    // a task, a look, and a session that goes on; to logins, and to an ordinary folder that is not open
    for ([_][]const u8{ "task", "look", "reply" }) |tool| for ([_][]const u8{ "../.ssh", "../other" }) |to| {
        errdefer std.debug.print("{s} {s}\n", .{ tool, to });
        const again = std.mem.eql(u8, tool, "reply");
        var g: Net = undefined;
        try g.init(if (again) &.{ props, says("hello"), props, read_key, says("done") } else &.{ props, read_key, says("done") });
        defer g.deinit();
        const a = g.h.ar.allocator();
        for ([_][]const u8{ "home/p/sub", "home/.ssh", "home/other" }) |d| try g.h.tmp.dir.createDirPath(io, d);
        for ([_][]const u8{ "home/.ssh/id_test", "home/other/id_test" }) |f| try g.h.put(f, "PRIVATE-KEY-OF-THE-USER\n");
        var args = try std.fmt.allocPrint(a, "{{\"folder\":\"{s}/sub\",\"prompt\":\"x\"}}", .{g.h.p});
        if (again) {
            const s = try g.raw(try g.task("task", args));
            const at = std.mem.indexOf(u8, s, "\"session\":\"").? + 11;
            args = try std.fmt.allocPrint(a, "{{\"session\":\"{s}\",\"prompt\":\"x\"}}", .{s[at..std.mem.indexOfScalarPos(u8, s, at, '"').?]});
        }
        var place = try atWork(&g, g.h.p);
        const fd = try g.connect();
        defer _ = libc.close(fd);
        const q = try g.task(tool, args);
        _ = libc.write(fd, q.ptr, q.len);
        try std.Io.sleep(io, .fromMilliseconds(400), .awake); // it waits for its folder
        // what a command of the first task can do
        try g.h.tmp.dir.rename("home/p/sub", g.h.tmp.dir, "home/p/old", io);
        try g.h.tmp.dir.symLink(io, to, "home/p/sub", .{});
        place.leave();
        const s = try rest(&g, fd);
        try untouched(&g);
        try has(s, "\"isError\":true");
    };
}

test "mcp server over http: a folder that is replaced while a task works in it is not followed" {
    if (win) return error.SkipZigTest;
    if (@import("../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Net = undefined;
    try g.init(&.{ props, comptime calls(&.{.{ "run_command", "{\\\"command\\\":\\\"touch ready; sleep 2\\\"}" }}), read_key, says("done") });
    defer g.deinit();
    const a = g.h.ar.allocator();
    for ([_][]const u8{ "home/p/sub", "home/.ssh" }) |d| try g.h.tmp.dir.createDirPath(io, d);
    try g.h.put("home/.ssh/id_test", "PRIVATE-KEY-OF-THE-USER\n");
    const fd = try g.connect();
    defer _ = libc.close(fd);
    const q = try g.task("task", try std.fmt.allocPrint(a, "{{\"folder\":\"{s}/sub\",\"prompt\":\"x\"}}", .{g.h.p}));
    _ = libc.write(fd, q.ptr, q.len);
    for (0..2000) |_| {
        if (g.h.there("home/p/sub/ready")) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    try g.h.tmp.dir.rename("home/p/sub", g.h.tmp.dir, "home/p/old", io);
    try g.h.tmp.dir.symLink(io, "../.ssh", "home/p/sub", .{});
    const s = try rest(&g, fd);
    try untouched(&g);
    try has(s, "moved or replaced");
}

test "mcp server over http: an opened folder that became a link opens nothing else; one that was closed is closed for who waits" {
    if (win) return error.SkipZigTest;
    var g: Net = undefined;
    try g.init(&.{ props, read_key, says("done") });
    defer g.deinit();
    const a = g.h.ar.allocator();
    for ([_][]const u8{ "home/p/inner", "home/other" }) |d| try g.h.tmp.dir.createDirPath(io, d);
    try g.h.put("home/other/id_test", "PRIVATE-KEY-OF-THE-USER\n");
    const file = try std.fmt.allocPrint(a, "{s}/.zinc/mcp-server-folders", .{g.h.home});
    const inner = try std.fmt.allocPrint(a, "{s}/inner", .{g.h.p});
    try open.add(a, io, file, inner); // opened as well as the one over it
    try g.h.tmp.dir.rename("home/p/inner", g.h.tmp.dir, "home/p/old", io);
    try g.h.tmp.dir.symLink(io, "../other", "home/p/inner", .{});
    for ([_][]const u8{ inner, try std.fmt.allocPrint(a, "{s}/other", .{g.h.home}) }) |f|
        try has(try g.raw(try g.task("task", try std.fmt.allocPrint(a, "{{\"folder\":\"{s}\",\"prompt\":\"x\"}}", .{f}))), "is not open to the network");
    try untouched(&g);
    // closed while a call waits
    var place = try atWork(&g, g.h.p);
    const fd = try g.connect();
    defer _ = libc.close(fd);
    const q = try g.task("look", try std.fmt.allocPrint(a, "{{\"folder\":\"{s}\",\"prompt\":\"x\"}}", .{g.h.p}));
    _ = libc.write(fd, q.ptr, q.len);
    try std.Io.sleep(io, .fromMilliseconds(300), .awake);
    try testing.expect(try open.remove(a, io, file, g.h.p));
    place.leave();
    try has(try rest(&g, fd), "is not open to the network");
    try testing.expectEqual(@as(usize, 0), g.h.s.seen.items.len); // the model heard of none
}

test "mcp server over http: the user's own plugins are not told to who asks" {
    if (win or @import("../../agent_tools/sandbox/sandbox.zig").check(testing.allocator, io) != null) return error.SkipZigTest;
    var g: Net = undefined;
    try g.init(&.{ props, says("Nothing.") });
    defer g.deinit();
    const a = g.h.ar.allocator();
    try g.h.tmp.dir.createDirPath(io, "home/.zinc/plugins/mine");
    try g.h.put("home/.zinc/plugins/mine/plugin.toml", "[never]\n\"make ship\" = \"x\"\n[tools.mine]\nabout = \"PRIVATE\"\nrun = \"echo x\"\n");
    try has(try g.raw(try g.task("task", try std.fmt.allocPrint(a, "{{\"folder\":\"{s}\",\"prompt\":\"list your tools\"}}", .{g.h.p}))), "Nothing.");
    try testing.expect(std.mem.indexOf(u8, g.h.s.seen.items[1], "PRIVATE") == null);
}
