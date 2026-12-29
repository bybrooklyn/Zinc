//! MCP client tests: a fake stdio server (src/tests/testdata/mcp_fake.py) and a fake HTTP one.
const std = @import("std");
const mcp = @import("mcp.zig");
const FakeHttp = @import("mcp_fake_http.zig");
const Http = @import("mcp_http.zig");
const rpc = @import("mcp_rpc.zig");
const t = std.testing;
const a = t.allocator;

const Fake = struct {
    tmp: t.TmpDir,
    script: []const u8,
    mark: []const u8,
    buf: [std.fs.max_path_bytes]u8 = undefined,

    fn init(f: *Fake) !void {
        std.Io.Dir.cwd().access(t.io, "/usr/bin/python3", .{}) catch return error.SkipZigTest;
        f.tmp = t.tmpDir(.{});
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = "fake.py", .data = @embedFile("../../tests/testdata/mcp_fake.py") });
        const root = f.buf[0..try f.tmp.dir.realPath(t.io, &f.buf)];
        f.script = try std.fmt.allocPrint(a, "{s}/fake.py", .{root});
        f.mark = try std.fmt.allocPrint(a, "{s}/mark", .{root});
    }

    fn deinit(f: *Fake) void {
        a.free(f.script);
        a.free(f.mark);
        f.tmp.cleanup();
    }

    fn cfg(f: *Fake, name: []const u8, env: []const mcp.KV) mcp.Config {
        return .{ .name = name, .command = "/usr/bin/python3", .args = (&f.script)[0..1], .env = env };
    }

    fn starts(f: *Fake) !usize {
        const s = std.Io.Dir.cwd().readFileAlloc(t.io, f.mark, a, .limited(4096)) catch return 0;
        defer a.free(s);
        return std.mem.count(u8, s, "start");
    }
};

fn expectCall(c: *mcp.Client, name: []const u8, args: []const u8, text: []const u8, is_error: bool) !void {
    const r = try c.call(name, args);
    defer r.deinit(a);
    try t.expectEqualStrings(text, r.text);
    try t.expectEqual(is_error, r.is_error);
}

test "mcp stdio: initialize, paginated list, calls, errors, content summaries" {
    var f: Fake = undefined;
    try f.init();
    defer f.deinit();
    const c = try mcp.Client.start(a, t.io, f.cfg("fake", &.{}));
    defer c.stop();
    try t.expectEqualStrings("2025-06-18", c.version);
    const tools = try c.listTools();
    defer mcp.freeTools(a, tools);
    try t.expectEqual(@as(usize, 5), tools.len);
    try t.expectEqualStrings("echo", tools[0].name);
    try t.expectEqualStrings("Echoes", tools[0].description);
    try t.expect(std.mem.indexOf(u8, tools[0].schema_json, "\"properties\"") != null);
    try t.expectEqualStrings("pic", tools[4].name);
    // a notification and a server ping arrive before the answer; the ping gets answered
    try expectCall(c, "echo", "{\"text\":\"hi \\\"there\\\"\"}", "echo: hi \"there\" (pinged)", false);
    try expectCall(c, "fail", "", "it failed", true);
    try expectCall(c, "nope", "{}", "error: unknown tool: nope", true);
    try expectCall(c, "pic", "{}", "a picture\n[image: image/png, 6 bytes]\ninline\n[resource: file:///b.bin]\n[link: c file:///c]", false);
    try t.expectError(error.BadArguments, c.call("echo", "{not json"));
}

test "mcp stdio: protocol version negotiation" {
    var f: Fake = undefined;
    try f.init();
    defer f.deinit();
    const old = try mcp.Client.start(a, t.io, f.cfg("fake", &.{.{ .name = "FAKE_VERSION", .value = "2024-11-05" }}));
    defer old.stop();
    try t.expectEqualStrings("2024-11-05", old.version);
    try t.expectError(error.UnsupportedProtocolVersion, mcp.Client.start(a, t.io, f.cfg("fake", &.{.{ .name = "FAKE_VERSION", .value = "1999-01-01" }})));
}

test "mcp stdio: a timeout, then the late reply is skipped and calls go on" {
    var f: Fake = undefined;
    try f.init();
    defer f.deinit();
    var cfg = f.cfg("fake", &.{});
    cfg.timeout_ms = 300;
    const c = try mcp.Client.start(a, t.io, cfg);
    defer c.stop();
    try t.expectError(error.Timeout, c.call("sleep", "{\"s\":1}"));
    c.cfg.timeout_ms = 10_000;
    try expectCall(c, "echo", "{\"text\":\"after\"}", "echo: after (pinged)", false);
}

test "mcp stdio: a crash fails the call; writing to the dead pipe is an error, not SIGPIPE" {
    var f: Fake = undefined;
    try f.init();
    defer f.deinit();
    const c = try mcp.Client.start(a, t.io, f.cfg("fake", &.{}));
    defer c.stop();
    try t.expectError(error.ServerDied, c.call("crash", "{}"));
    try t.expect(c.dead());
    c.t.stdio.dead = false; // force a real write to the closed pipe
    try t.expectError(error.ServerDied, c.call("echo", "{}"));
}

test "mcp manager: namespacing, lazy restart after a crash, bad and disabled servers" {
    var f: Fake = undefined;
    try f.init();
    defer f.deinit();
    const env = [_]mcp.KV{.{ .name = "FAKE_MARK", .value = f.mark }};
    var off = f.cfg("off", &env);
    off.enabled = false;
    const cfgs = [_]mcp.Config{
        f.cfg("fake", &env),
        off,
        f.cfg("bad__name", &env),
        .{ .name = "missing", .command = "/nonexistent/server" },
    };
    var m = try mcp.Manager.init(a, t.io, &cfgs);
    defer m.deinit();
    try t.expectEqual(@as(usize, 0), try f.starts()); // lazy: nothing started yet
    try t.expectEqual(@as(?anyerror, error.BadServerName), m.status("bad__name"));
    const tools = try m.listTools(); // manager-owned: do not free
    try t.expectEqual(@as(usize, 1), try f.starts()); // "off" never started
    try t.expect(m.status("missing") != null);
    try t.expect(m.status("fake") == null);
    try t.expectEqual(@as(usize, 5), tools.len);
    try t.expectEqualStrings("mcp__fake__echo", tools[0].name);

    const r = try m.call("mcp__fake__echo", "{\"text\":\"x\"}");
    r.deinit(a);
    try t.expectError(error.ServerDied, m.call("mcp__fake__crash", "{}"));
    try t.expectEqual(@as(usize, 1), try f.starts()); // not replayed
    const r2 = try m.call("mcp__fake__echo", "{\"text\":\"back\"}");
    defer r2.deinit(a);
    try t.expectEqualStrings("echo: back (pinged)", r2.text);
    try t.expectEqual(@as(usize, 2), try f.starts());
    try t.expectError(error.UnknownTool, m.call("mcp__off__echo", "{}"));
    try t.expectError(error.UnknownTool, m.call("web_search", "{}"));
}

test "mcp manager: a server that failed to start is listed once it comes up (#189)" {
    var f: Fake = undefined;
    try f.init();
    defer f.deinit();
    const env = [_]mcp.KV{.{ .name = "FAKE_MARK", .value = f.mark }};
    var m = try mcp.Manager.init(a, t.io, &.{ .{ .name = "late", .command = "/nonexistent/server" }, .{ .name = "bad__name", .command = "/x" } });
    defer m.deinit();
    try t.expectEqual(@as(usize, 0), (try m.listTools()).len);
    try t.expect(m.partial);
    try t.expectEqual(@as(usize, 0), (try m.listTools()).len); // inside the retry floor: cached
    try t.expectEqual(@as(usize, 0), m.retired.items.len);
    m.entries[0].cfg = f.cfg("late", &env); // the server is there now
    m.scanned_at = 0;
    m.entries[0].failed_at = 0;
    const tools = try m.listTools();
    try t.expectEqual(@as(usize, 5), tools.len);
    try t.expect(!m.partial); // nothing left to wait for: cached from here
    try t.expectEqual(@as(usize, 1), m.retired.items.len);
    try t.expectEqual(tools.ptr, (try m.listTools()).ptr);
}

test "mcp http: session, SSE with pagination, server ping, expiry re-init, timeout, DELETE" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // Windows: fake server uses POSIX sockets
    var srv: FakeHttp = .{ .fd = -1, .port = 0 };
    try srv.start();
    defer srv.stop();
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/mcp", .{srv.port});
    defer a.free(url);
    const c = try mcp.Client.start(a, t.io, .{ .name = "web", .url = url, .timeout_ms = 10_000 });
    var stopped = false;
    defer if (!stopped) c.stop();
    try t.expectEqualStrings("2025-03-26", c.version);
    try t.expectEqualStrings("s1", c.t.http.session.?);
    const tools = try c.listTools();
    defer mcp.freeTools(a, tools);
    try t.expectEqual(@as(usize, 2), tools.len);
    try t.expectEqualStrings("one", tools[0].name);
    try t.expectEqualStrings("first", tools[0].description);
    try t.expectEqualStrings("two", tools[1].name);
    try t.expect(srv.ponged);
    try expectCall(c, "hello", "{}", "http hello", false);
    srv.expire = true;
    try expectCall(c, "again", "{}", "http again", false);
    try t.expectEqualStrings("s2", c.t.http.session.?);
    // only the call that is meant to time out gets a short deadline; the others must not, or a
    // loaded machine times out a call that was merely slow to be scheduled
    c.cfg.timeout_ms = 500;
    try t.expectError(error.Timeout, c.call("sleep", "{}"));
    try t.expectEqual(@as(u32, 0), srv.bad);
    c.cfg.timeout_ms = 10_000;
    c.stop();
    stopped = true;
    try t.expect(srv.deleted);
}

test "mcp http: a server that takes the connection and never answers the TLS hello times out (tools1 #8)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const libc = @import("../../operating_systems/pc.zig").c;
    // listening, never accepting: the kernel completes the handshake, nothing ever answers
    const fd = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
    defer _ = libc.close(fd);
    var addr: libc.sockaddr.in = .{ .family = libc.AF.INET, .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    try t.expectEqual(@as(c_int, 0), libc.bind(fd, @ptrCast(&addr), @sizeOf(libc.sockaddr.in)));
    _ = libc.listen(fd, 4);
    var len: libc.socklen_t = @sizeOf(libc.sockaddr.in);
    _ = libc.getsockname(fd, @ptrCast(&addr), &len);
    const url = try std.fmt.allocPrint(a, "https://127.0.0.1:{d}/mcp", .{std.mem.bigToNative(u16, addr.port)});
    defer a.free(url);
    var h = try Http.init(a, t.io, url, &.{});
    defer h.client.deinit();
    const t0 = std.Io.Clock.awake.now(t.io).nanoseconds;
    try t.expectError(error.Timeout, h.request("{}", 1, rpc.now(t.io) + 400));
    try t.expect(std.Io.Clock.awake.now(t.io).nanoseconds - t0 < 5 * std.time.ns_per_s);
}

test "mcp manager: a second server of the same name is refused; tool_search leaves nothing behind (tools1 #27 #9)" {
    const cfgs = [_]mcp.Config{ .{ .name = "fs", .command = "a" }, .{ .name = "fs", .command = "b" } };
    var m = try mcp.Manager.init(a, t.io, &cfgs);
    defer m.deinit();
    try t.expectEqual(@as(?anyerror, null), m.entries[0].err);
    try t.expectEqual(@as(?anyerror, error.DuplicateServerName), m.entries[1].err);
    // a preset catalog: search runs bm25 over it; the test allocator reports any leak at exit
    const defs = try a.alloc(mcp.ToolDef, 2);
    defs[0] = .{ .name = try a.dupe(u8, "mcp__fs__read"), .description = try a.dupe(u8, "read a file"), .schema_json = try a.dupe(u8, "{}") };
    defs[1] = .{ .name = try a.dupe(u8, "mcp__fs__write"), .description = try a.dupe(u8, "write a file"), .schema_json = try a.dupe(u8, "{}") };
    m.catalog = defs;
    const hits = try m.search("read file", 4);
    defer a.free(hits);
    try t.expect(hits.len >= 1 and std.mem.eql(u8, hits[0].name, "mcp__fs__read"));
}

test "mcp stdio: a server that ignores SIGTERM is killed after the grace, not waited for forever (tools2 #6)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const Stdio = @import("mcp_stdio.zig");
    var s = try Stdio.spawn(a, t.io, "/bin/sh", &.{ "-c", "trap '' TERM; while :; do sleep 1; done" }, &.{}, null);
    const t0 = std.Io.Clock.awake.now(t.io).nanoseconds;
    s.deinit();
    try t.expect(std.Io.Clock.awake.now(t.io).nanoseconds - t0 < 10 * std.time.ns_per_s);
}

test "mcp env: childEnv drops ZINC_API_KEY but keeps the rest and the server's own env" {
    const Stdio = @import("mcp_stdio.zig");
    const pc = @import("../../operating_systems/pc.zig");
    const win = @import("builtin").os.tag == .windows;
    const Env = struct {
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
        fn unset(name: [*:0]const u8) void {
            _ = if (win) pc.setenv(name, "", 1) else unsetenv(name);
        }
    };
    const key = if (win) "Zinc_Api_Key" else "ZINC_API_KEY"; // Windows: names ignore case
    _ = pc.setenv(key, "secret", 1);
    _ = pc.setenv("ZINC_TEST_KEEP", "k", 1);
    defer Env.unset(key);
    defer Env.unset("ZINC_TEST_KEEP");
    var m = try Stdio.childEnv(a, &.{});
    defer m.deinit();
    try t.expect(m.get("ZINC_API_KEY") == null);
    try t.expectEqualStrings("k", m.get("ZINC_TEST_KEEP").?);
    try t.expect(m.get("PATH") != null); // Windows: an empty map would leave the server without one
    var m2 = try Stdio.childEnv(a, &.{.{ .name = "ZINC_API_KEY", .value = "mine" }});
    defer m2.deinit();
    try t.expectEqualStrings("mine", m2.get("ZINC_API_KEY").?);
}

test "mcp send: timeout after part of a message marks the client dead" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fds: [2]c_int = undefined;
    if (std.c.pipe(&fds) != 0) return error.SkipZigTest;
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    const Stdio = @import("mcp_stdio.zig");
    var s: Stdio = .{ .a = a, .io = t.io, .child = undefined };
    s.child.stdin = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    const big = try a.alloc(u8, 1 << 20); // more than a pipe holds
    defer a.free(big);
    @memset(big, 'x');
    try t.expectError(error.Timeout, s.send(big, rpc.now(s.io) + 50));
    try t.expect(s.dead);
    s.dead = false;
    // a full pipe before the first byte stays non-fatal
    try t.expectError(error.Timeout, s.send("y", rpc.now(s.io) - 1));
    try t.expect(!s.dead);
}

test "mcp stdio: a server that dies at start has its stderr shown, secrets blanked (#148)" {
    std.Io.Dir.cwd().access(t.io, "/bin/sh", .{}) catch return error.SkipZigTest;
    const env = [_]mcp.KV{.{ .name = "MY_API_KEY", .value = "hunter2hunter2" }};
    const cfg: mcp.Config = .{ .name = "bad", .command = "/bin/sh", .args = &.{ "-c", "echo 'boom: cannot bind' >&2; echo \"key=$MY_API_KEY\" >&2; exit 3" }, .env = &env };
    var why: mcp.Why = .{};
    try t.expectError(error.ServerDied, mcp.Client.startWhy(a, t.io, cfg, &why));
    try t.expect(std.mem.indexOf(u8, why.text(), "boom: cannot bind") != null);
    try t.expect(std.mem.indexOf(u8, why.text(), "hunter2hunter2") == null);
    try t.expect(std.mem.indexOf(u8, why.text(), "key=[redacted]") != null);
    // through the manager: a call reports it
    var m = try mcp.Manager.init(a, t.io, &.{cfg});
    defer m.deinit();
    const r = try m.call("mcp__bad__x", "{}");
    defer r.deinit(a);
    try t.expect(r.is_error and std.mem.indexOf(u8, r.text, "boom: cannot bind") != null);
}

test "mcp stdio: a chatty server's stderr never blocks it (#148)" {
    std.Io.Dir.cwd().access(t.io, "/usr/bin/python3", .{}) catch return error.SkipZigTest;
    var f: Fake = undefined;
    try f.init();
    defer f.deinit();
    // 400 KiB to stderr, far past the 64 KiB pipe, then the normal fake server
    const wrap = try std.fmt.allocPrint(a, "import sys\nsys.stderr.write('e' * 400000)\nsys.stderr.flush()\nexec(open('{s}').read())", .{f.script});
    defer a.free(wrap);
    const c = try mcp.Client.start(a, t.io, .{ .name = "chat", .command = "/usr/bin/python3", .args = &.{ "-c", wrap } });
    c.stop();
}
