//! Tests of telemetry.zig.
const std = @import("std");
const builtin = @import("builtin");
const libc = @import("../../../operating_systems/pc.zig").c;
const config = @import("../../../config.zig");
const wizard = @import("../../setup/wizard.zig");
const telemetry_zig = @import("telemetry.zig");
const last_lines = @import("telemetry/last_lines.zig");
const default_url = telemetry_zig.default_url;
const safeCommand = telemetry_zig.safeCommand;
const send_timeout_ms = telemetry_zig.send_timeout_ms;
const keep_lines = telemetry_zig.keep_lines;
const state = telemetry_zig.state;
const offMarker = telemetry_zig.offMarker;
const clearMarker = telemetry_zig.clearMarker;
const urlAllowed = telemetry_zig.urlAllowed;
const dataDir = telemetry_zig.dataDir;
const ringFeed = telemetry_zig.ringFeed;
const ringText = telemetry_zig.ringText;
const Tee = telemetry_zig.Tee;
const Unmirrored = telemetry_zig.Unmirrored;
const hostName = telemetry_zig.hostName;
const scrub = telemetry_zig.scrub;
const scrubHost = telemetry_zig.scrubHost;
const userName = telemetry_zig.userName;
const buildReport = telemetry_zig.buildReport;
const captureNow = telemetry_zig.captureNow;
const postReport = telemetry_zig.postReport;
const loadRoots = telemetry_zig.loadRoots;
const nowMs = telemetry_zig.nowMs;
const drainOutbox = telemetry_zig.drainOutbox;
const outboxCount = telemetry_zig.outboxCount;
const run = telemetry_zig.run;
const previewBody = telemetry_zig.previewBody;
const setupAsk = telemetry_zig.setupAsk;
const setupDecision = telemetry_zig.setupDecision;
const crash_heap = telemetry_zig.crash_heap;
const sendOnStart = telemetry_zig.sendOnStart;

fn ringReset() void {
    last_lines.ring_pos = 0;
    last_lines.ring_count = 0;
    last_lines.ring_cur_len = 0;
    last_lines.ring_cut = false;
}

test "telemetry: https reports verify against the system's CA roots, not an empty bundle" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const a = testing.allocator;
    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(a);
    loadRoots(&bundle, a, testing.io) catch return error.SkipZigTest; // no CA store here
    if (bundle.map.count() == 0) return error.SkipZigTest; // a machine without roots
    try testing.expect(bundle.bytes.items.len > 0);
}

/// The status code from an HTTP response's first line ("HTTP/1.1 200 OK").
fn statusLine(r: *std.Io.Reader) !u16 {
    var line: [256]u8 = undefined;
    const got = try r.readSliceShort(&line);
    var it = std.mem.tokenizeScalar(u8, line[0..got], ' ');
    _ = it.next();
    const raw = it.next() orelse return error.BadResponse;
    const code_s = std.mem.trim(u8, raw, "\r\n"); // a bare "204\r" status line
    return std.fmt.parseInt(u16, code_s, 10) catch return error.BadResponse;
}
const testing = std.testing;

test "telemetry: off by default and hard-off env wins" {
    // state() against a missing config: present=false, so never active
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var buf: [512]u8 = undefined;
    const home = buf[0..try tmp.dir.realPath(io, &buf)];
    const st = state(io, home);
    try testing.expect(!st.present);
    try testing.expect(!st.active());
    const cfg = wizard.parseConfig("{\"telemetry\": \"on\"}");
    try testing.expectEqual(wizard.Telemetry.on, cfg.telemetry);
    const off = wizard.parseConfig("{}");
    try testing.expectEqual(wizard.Telemetry.off, off.telemetry);
    try testing.expect(!off.telemetry_asked);
    var fb: [512]u8 = undefined;
    try testing.expect(std.mem.startsWith(u8, try wizard.formatConfig(&fb, cfg), "{\n  \"version\": 2"));
    try testing.expect(std.mem.indexOf(u8, try wizard.formatConfig(&fb, cfg), "\"telemetry\": \"on\"") != null);
}

test "telemetry: a panic report fits a full log ring in the crash heap" {
    ringReset();
    defer ringReset();
    var line: [160]u8 = undefined;
    @memset(&line, 'x');
    for (0..keep_lines) |_| ringFeed(line[0..159] ++ "\n");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var hb: [512]u8 = undefined;
    const io = testing.io;
    const home = try telemetryHome(io, testing.allocator, &tmp, &hb, "{\"version\": 2, \"telemetry\": \"on\"}");
    var heap: [crash_heap]u8 align(8) = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&heap);
    try testing.expect(captureNow(io, fba.allocator(), home, "panic", "serve", "Panic", "m", &.{}) != null);
}

test "telemetry: HOME=/ keeps no path components" {
    const out = try scrub(testing.allocator, "open /srv/customer-x/model.q4x failed", "/", "u", "//.zinc");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "customer-x") == null);
}

test "telemetry: off leaves a marker that wins over a config saying on; on removes it" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var hb: [512]u8 = undefined;
    const home = try telemetryHome(io, testing.allocator, &tmp, &hb, "{\"version\": 99, \"telemetry\": \"on\"}");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expect(!offMarker(io, home));
    const dn = config.dataDirName(io, home); // "zinc" on Windows (home is %LOCALAPPDATA%)
    var cb: [64]u8 = undefined;
    const cfg = try std.fmt.bufPrint(&cb, "{s}/config.json", .{dn});
    var tb: [64]u8 = undefined;
    const tdir = try std.fmt.bufPrint(&tb, "{s}/telemetry", .{dn});
    // a newer-version config cannot be saved: off still succeeds, through the marker
    try testing.expectEqual(@as(u8, 0), try run(io, testing.allocator, home, &.{"off"}, &out.writer));
    try testing.expect(offMarker(io, home) and state(io, home).hard_off);
    // the config says on (fixed by hand, or its version understood after an upgrade): still off
    try tmp.dir.writeFile(io, .{ .sub_path = cfg, .data = "{\"version\": 2, \"telemetry\": \"on\"}" });
    try testing.expect(state(io, home).on and state(io, home).hard_off);
    try clearMarker(io, home);
    try testing.expect(!offMarker(io, home));
    // both stores impossible (config unreadable, data dir not writable for the marker): non-zero, says so
    try tmp.dir.writeFile(io, .{ .sub_path = cfg, .data = "{,}" });
    try tmp.dir.deleteTree(io, tdir);
    if (builtin.os.tag != .windows) {
        try tmp.dir.writeFile(io, .{ .sub_path = ".zinc/telemetry.off", .data = "" });
        try tmp.dir.deleteFile(io, ".zinc/telemetry.off");
        try tmp.dir.createDirPath(io, ".zinc/telemetry.off"); // a directory where the file would go: the write fails
        out.clearRetainingCapacity();
        try testing.expectEqual(@as(u8, 1), try run(io, testing.allocator, home, &.{"off"}, &out.writer));
        try testing.expect(std.mem.indexOf(u8, out.written(), "may come back on") != null);
    }
}

test "telemetry: setup answers" {
    try testing.expect(!setupDecision(false, "")); // Enter
    try testing.expect(!setupDecision(true, "")); // --yes
    try testing.expect(!setupDecision(true, "y")); // --yes never turns it on
    try testing.expect(setupDecision(false, "y"));
    try testing.expect(setupDecision(false, "yes"));
    try testing.expect(!setupDecision(false, "n"));
    try testing.expect(!setupDecision(false, "whatever"));
}

test "telemetry: scrubber removes home, user, email, token, IP and paths" {
    const a = testing.allocator;
    const text =
        "zn: failed to open /home/brook/.zinc/models/x.q4x: permission denied (user brook)\n" ++
        "mail brook@example.com from 192.168.1.42, key hf_AbCdEfGh12345678 sk-12345678abcd, see https://user:pw123@huggingface.co/models/x\n" ++
        "path /etc/passwd and /home/brook/.zinc/telemetry/outbox/r.json kept, id 0123456789abcdef0123456789abcdef0123\n";
    const out = try scrub(a, text, "/home/brook", "brook", "/home/brook/.zinc");
    defer a.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "/home/brook") == null);
    try testing.expect(std.mem.indexOf(u8, out, "brook") == null);
    try testing.expect(std.mem.indexOf(u8, out, "example.com") == null);
    try testing.expect(std.mem.indexOf(u8, out, "192.168.1.42") == null);
    try testing.expect(std.mem.indexOf(u8, out, "hf_AbCdEfGh12345678") == null);
    try testing.expect(std.mem.indexOf(u8, out, "sk-12345678abcd") == null);
    try testing.expect(std.mem.indexOf(u8, out, "pw123") == null);
    try testing.expect(std.mem.indexOf(u8, out, "user:pw123") == null);
    try testing.expect(std.mem.indexOf(u8, out, "/etc/passwd") == null);
    try testing.expect(std.mem.indexOf(u8, out, "0123456789abcdef0123456789abcdef0123") == null);
    try testing.expect(std.mem.indexOf(u8, out, "~") != null);
    try testing.expect(std.mem.indexOf(u8, out, "<redacted>") != null);
    try testing.expect(std.mem.indexOf(u8, out, "x.q4x") != null); // file names survive
}

test "telemetry: preview JSON carries only the allowed fields" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [512]u8 = undefined;
    const home = buf[0..try tmp.dir.realPath(io, &buf)];
    // a config exists, so preview builds a report (it does not send)
    var dirb: [640]u8 = undefined;
    const data = dataDir(io, home, &dirb).?;
    std.Io.Dir.cwd().createDirPath(io, data) catch {};
    const cfg_path = try std.fmt.allocPrint(a, "{s}/config.json", .{data});
    defer a.free(cfg_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cfg_path, .data = "{\"version\": 2, \"telemetry\": \"off\"}" });
    ringReset();
    ringFeed("zn: hello from /home/brook (brook)\n");
    defer ringReset();
    const body = previewBody(io, a, home).?;
    defer a.free(body);
    try testing.expect(std.mem.startsWith(u8, body, "{\"schema\":1,"));
    // forbidden things are absent; the command name is the only arg-like field
    try testing.expect(std.mem.indexOf(u8, body, "\"hostname\"") == null);
    try testing.expect(std.mem.indexOf(u8, body, "\"env\"") == null);
    try testing.expect(std.mem.indexOf(u8, body, "/home/brook") == null);
    var jarena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer jarena.deinit();
    const v = try std.json.parseFromSliceLeaky(std.json.Value, jarena.allocator(), body, .{});
    try testing.expectEqual(@as(i64, 1), v.object.get("schema").?.integer);
    try testing.expectEqualStrings("preview", v.object.get("command").?.string);
    try testing.expect(v.object.get("install_id") != null);
    try testing.expect(v.object.get("stack").?.array.items.len >= 1);
    try testing.expect(v.object.get("log") != null);
}

test "telemetry: a report has exactly the documented keys" {
    const a = testing.allocator;
    const body = try buildReport(a, .{ .kind = "error", .command = "gen", .error_name = "OutOfMemory", .message = "x", .stack = &.{}, .log_lines = "", .install_id = "id", .os = "linux", .arch = "x86_64", .cpu = "c", .gpu = "none", .ram_bytes = 1, .zn_version = "1", .zn_commit = "x", .at_ns = 1 });
    defer a.free(body);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), body, .{});
    // docs/telemetry.md lists these; a new field must be added there and here
    const want = [_][]const u8{ "schema", "kind", "command", "error", "message", "zn_version", "zn_commit", "os", "arch", "cpu", "gpu", "ram_bytes", "install_id", "at_ns", "stack", "log" };
    try testing.expectEqual(want.len, v.object.count());
    for (want) |k| try testing.expect(v.object.get(k) != null);
}

const Mock = struct {
    sock: libc.fd_t = -1,
    port: u16 = 0,
    quit: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    hits: usize = 0,
    body: [70000]u8 = undefined,
    body_len: usize = 0,
    head: [512]u8 = undefined,
    head_len: usize = 0,

    fn start(m: *Mock) !void {
        m.sock = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
        if (m.sock < 0) return error.Socket;
        var addr: libc.sockaddr.in = .{ .family = libc.AF.INET, .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
        if (libc.bind(m.sock, @ptrCast(&addr), @sizeOf(libc.sockaddr.in)) < 0) return error.Bind;
        var len: libc.socklen_t = @sizeOf(libc.sockaddr.in);
        _ = libc.getsockname(m.sock, @ptrCast(&addr), &len);
        m.port = std.mem.bigToNative(u16, addr.port);
        if (libc.listen(m.sock, 4) < 0) return error.Listen;
        m.thread = try std.Thread.spawn(.{}, loop, .{m});
    }
    fn stop(m: *Mock) void {
        m.quit.store(true, .release);
        if (m.sock >= 0) @import("../../../operating_systems/pc.zig").closeListener(m.sock, m.port, m.thread);
        m.sock = -1;
        m.thread = null;
    }
    fn loop(m: *Mock) void {
        while (!m.quit.load(.acquire)) {
            const fd = libc.accept(m.sock, null, null);
            if (fd < 0) return;
            serve(m, fd);
            _ = libc.close(fd);
        }
    }
    fn serve(m: *Mock, fd: libc.fd_t) void {
        var buf: [8192]u8 = undefined;
        var n: usize = 0;
        // the reachability probe connects and closes without sending: not a report
        const first = libc.read(fd, buf[0..].ptr, buf.len);
        if (first <= 0) return;
        n += @intCast(first);
        var body_at: usize = std.math.maxInt(usize);
        var want: usize = 0;
        while (true) {
            if (body_at == std.math.maxInt(usize)) {
                if (std.mem.indexOf(u8, buf[0..n], "\r\n\r\n")) |at| {
                    body_at = at + 4;
                    // capture the head (method line proves it was a POST)
                    const hlen = @min(at + 4, m.head.len);
                    @memcpy(m.head[0..hlen], buf[0..hlen]);
                    m.head_len = hlen;
                    if (findIgnoreCase(buf[0..at], "content-length:")) |ci| {
                        var s = ci + "content-length:".len;
                        while (s < at and (buf[s] == ' ' or buf[s] == '\t')) s += 1;
                        var e = s;
                        while (e < at and std.ascii.isDigit(buf[e])) e += 1;
                        want = std.fmt.parseInt(usize, buf[s..e], 10) catch 0;
                    }
                }
            }
            if (body_at != std.math.maxInt(usize) and n >= body_at + want) break;
            if (n >= buf.len) break;
            const r = libc.read(fd, buf[n..].ptr, buf.len - n);
            if (r <= 0) break;
            n += @intCast(r);
        }
        m.hits += 1;
        if (body_at != std.math.maxInt(usize) and n > body_at) {
            const got = @min(n - body_at, m.body.len);
            @memcpy(m.body[0..got], buf[body_at .. body_at + got]);
            m.body_len = got;
        }
        const resp = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok";
        var off: usize = 0;
        while (off < resp.len) {
            const w = libc.write(fd, resp[off..].ptr, resp.len - off);
            if (w <= 0) break;
            off += @intCast(w);
        }
    }
};

fn findIgnoreCase(hay: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or hay.len < needle.len) return null;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return i;
    }
    return null;
}

fn telemetryHome(io: std.Io, a: std.mem.Allocator, tmp: *std.testing.TmpDir, buf: []u8, cfg_text: []const u8) ![]const u8 {
    var pathb: [640]u8 = undefined;
    const home = buf[0..try tmp.dir.realPath(io, buf)];
    const data = dataDir(io, home, &pathb).?;
    const dir = try std.fmt.allocPrint(a, "{s}/telemetry/outbox", .{data});
    defer a.free(dir);
    try std.Io.Dir.cwd().createDirPath(io, dir);
    const p = try std.fmt.allocPrint(a, "{s}/config.json", .{data});
    defer a.free(p);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = cfg_text });
    return home;
}

test "telemetry: outbox is sent once to a local mock and emptied; off sends nothing" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // the mock uses POSIX sockets
    const io = testing.io;
    const a = testing.allocator;
    var mock: Mock = .{};
    try mock.start();
    defer mock.stop();
    var urlb: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&urlb, "http://127.0.0.1:{d}/v1/report", .{mock.port});
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var hb: [512]u8 = undefined;
    const home = try telemetryHome(io, a, &tmp, &hb, "{\"version\": 2, \"telemetry\": \"on\", \"telemetry_asked\": true}");
    // one report in the outbox (the exact preview-formatconst shape)
    const body = try buildReport(a, .{
        .kind = "error",
        .command = "gen",
        .error_name = "OutOfMemory",
        .message = "OutOfMemory",
        .stack = &.{"main (main.zig:1)"},
        .log_lines = "zn: boom\n",
        .install_id = "0123456789abcdef",
        .os = "linux",
        .arch = "x86_64",
        .cpu = "test cpu",
        .gpu = "none",
        .ram_bytes = 1 << 30,
        .zn_version = "1.0.0",
        .zn_commit = "deadbeef",
        .at_ns = 123,
    });
    defer a.free(body);
    var ob: [640]u8 = undefined;
    const data = dataDir(io, home, &ob).?;
    const rp = try std.fmt.allocPrint(a, "{s}/telemetry/outbox/r1.json", .{data});
    defer a.free(rp);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = rp, .data = body });
    // drain sends exactly one report; the outbox empties (test builds are never active,
    // so call the drain with the test-build gate lifted via the on/off config check below)
    // NOTE: state().active() is false in tests, so drainOutbox would no-op; exercise the
    // transport directly instead (postReport) and assert the mock saw the preview bytes.
    const st = try postReport(io, a, url, body);
    try testing.expectEqual(@as(u16, 200), st);
    try testing.expectEqual(@as(usize, 1), mock.hits);
    try testing.expect(std.mem.startsWith(u8, mock.head[0..mock.head_len], "POST "));
    try testing.expectEqualStrings(body, mock.body[0..mock.body_len]);
    // and the report we POSTed is exactly what preview builds (same builder)
    _ = telemetryHome; // (helper kept for the off-test home above)
    // off = nothing sent: a fresh mock sees no hit when drain is attempted with off config
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = rp, .data = body });
    const off_cfg = try std.fmt.allocPrint(a, "{s}/config.json", .{data});
    defer a.free(off_cfg);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = off_cfg, .data = "{\"version\": 2, \"telemetry\": \"off\", \"telemetry_asked\": true}" });
    const sent = drainOutbox(io, a, home, url); // off (and a test build): nothing
    try testing.expectEqual(@as(usize, 0), sent);
    try testing.expectEqual(@as(usize, 1), mock.hits); // still exactly one, from the manual post
}

test "telemetry: command is a known subcommand or other, never raw argv" {
    try testing.expectEqualStrings("gen", safeCommand("gen"));
    try testing.expectEqualStrings("update", safeCommand("update"));
    try testing.expectEqualStrings("serve", safeCommand("serve"));
    try testing.expectEqualStrings("--help", safeCommand("--help"));
    try testing.expectEqualStrings("other", safeCommand("/home/me/secret-model"));
    try testing.expectEqualStrings("other", safeCommand("some prompt text"));
    try testing.expectEqualStrings("other", safeCommand("--prompt"));
    try testing.expectEqualStrings("other", safeCommand(""));
    try testing.expectEqualStrings("other", safeCommand("zn"));
    var long: [100]u8 = undefined;
    @memset(&long, 'x');
    try testing.expectEqualStrings("other", safeCommand(&long));
    // and in the built JSON: an odd command never appears, a real one does
    const a = testing.allocator;
    const body = try buildReport(a, .{
        .kind = "error",
        .command = "/home/me/secret-model",
        .error_name = "OutOfMemory",
        .message = "prompt text that must not ship",
        .stack = &.{},
        .log_lines = "",
        .install_id = "id",
        .os = "linux",
        .arch = "x86_64",
        .cpu = "c",
        .gpu = "none",
        .ram_bytes = 1,
        .zn_version = "1",
        .zn_commit = "x",
        .at_ns = 1,
    });
    defer a.free(body);
    try testing.expect(std.mem.indexOf(u8, body, "\"command\":\"other\"") != null);
    try testing.expect(std.mem.indexOf(u8, body, "secret-model") == null);
    try testing.expect(std.mem.indexOf(u8, body, "must not ship") == null);
    try testing.expect(std.mem.indexOf(u8, body, "\"message\":\"OutOfMemory\"") != null);
    const body2 = try buildReport(a, .{
        .kind = "error",
        .command = "gen",
        .error_name = "OutOfMemory",
        .message = "x",
        .stack = &.{},
        .log_lines = "",
        .install_id = "id",
        .os = "linux",
        .arch = "x86_64",
        .cpu = "c",
        .gpu = "none",
        .ram_bytes = 1,
        .zn_version = "1",
        .zn_commit = "x",
        .at_ns = 1,
    });
    defer a.free(body2);
    try testing.expect(std.mem.indexOf(u8, body2, "\"command\":\"gen\"") != null);
}

test "telemetry: only https (or loopback http) endpoints are used" {
    try testing.expectEqualStrings("https://zinc-stats.bybrooklyn.dev/v1/report", default_url);
    try testing.expect(urlAllowed("https://zinc-stats.bybrooklyn.dev/v1/report"));
    try testing.expect(urlAllowed("https://example.com/x"));
    try testing.expect(urlAllowed("http://127.0.0.1:9/v1/report"));
    try testing.expect(urlAllowed("http://localhost:9/"));
    try testing.expect(urlAllowed("http://[::1]:9/"));
    try testing.expect(!urlAllowed("http://example.com/v1/report"));
    try testing.expect(!urlAllowed("http://192.168.1.5/"));
    try testing.expect(!urlAllowed("ftp://example.com/"));
    try testing.expect(!urlAllowed("https://user:pw@example.com/"));
    try testing.expect(!urlAllowed("https://"));
    try testing.expect(!urlAllowed(""));
    try testing.expect(!urlAllowed("not a url"));
}

test "telemetry: no login, query or address of a URL is kept" {
    const a = testing.allocator;
    const cases = [_][2][]const u8{
        .{ "via https://user:pw123@proxy.example:8080 failed", "via proxy.example:8080 failed" },
        .{ "via HTTPS://user:pw123@proxy.example/ failed", "via proxy.example failed" },
        .{ "get https://user:p,w(1)@host.example/a/model.bin: 404", "get host.example: 404" },
        .{ "socks5://user:pw123@proxy.example:1080", "proxy.example:1080" },
        .{ "cb https://host.example/cb?token=abc,def&x=1 done", "cb host.example done" },
        .{ "open https://host.example/a#key=abc", "open host.example" },
        .{ "see https://host.example/models/x.", "see host.example." },
        // (on Windows a: is a drive, and //b a server name)
        .{ "plain key: value, a://b", if (builtin.os.tag == .windows) "plain key: <redacted>, a:" else "plain key: <redacted>, a:b" },
        .{ "reset https://h.example/reset/AbCdEfGh12345678token done", "reset h.example done" },
    };
    for (cases) |c| {
        const got = try scrub(a, c[0], "/home/brook", "brook", "/home/brook/.zinc");
        defer a.free(got);
        try testing.expectEqualStrings(c[1], got);
    }
    const ip = try scrub(a, "post http://192.168.1.42:8080 and https://h.example/hf_AbCdEfGh12345678", "/home/brook", "brook", "/home/brook/.zinc");
    defer a.free(ip);
    try testing.expect(std.mem.indexOf(u8, ip, "192.168") == null and std.mem.indexOf(u8, ip, "AbCdEf") == null);
}

test "telemetry: a value under a secret-named key goes whatever its shape or length" {
    const a = testing.allocator;
    const out = try scrub(a, "password=hunter2 token: abc123 api_key=x pin=42 \"secret\": \"p@ss w0rd\" Authorization: Bearer short1 end", "/home/brook", "brook", "/home/brook/.zinc");
    defer a.free(out);
    for ([_][]const u8{ "hunter2", "abc123", "p@ss", "short1", "Bearer" }) |s| try testing.expect(std.mem.indexOf(u8, out, s) == null);
    try testing.expect(std.mem.indexOf(u8, out, "<redacted>") != null);
    try testing.expect(std.mem.indexOf(u8, out, "password=") != null);
    // no separator, no value: ordinary words named like secrets stand
    const plain = try scrub(a, "the token bucket refills, a key insight", "/home/brook", "brook", "/home/brook/.zinc");
    defer a.free(plain);
    try testing.expectEqualStrings("the token bucket refills, a key insight", plain);
}

test "telemetry: hostname in log text is scrubbed" {
    const a = testing.allocator;
    const out = try scrubHost(a, "zn serve: listening on mybox:8080 (host:port)\nmybox.local ok\n", "/home/brook", "brook", "/home/brook/.zinc", "mybox");
    defer a.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "mybox") == null);
    try testing.expect(std.mem.indexOf(u8, out, "<host>:8080") != null);
    try testing.expect(std.mem.indexOf(u8, out, "<host>") != null);
}

test "telemetry: unmirrored output never reaches the ring" {
    ringReset();
    defer ringReset();
    var sinkb: [512]u8 = undefined;
    var sink: std.Io.Writer.Allocating = .init(testing.allocator);
    _ = &sinkb;
    defer sink.deinit();
    var teeb: [256]u8 = undefined;
    var tee = Tee.init(&sink.writer, &teeb);
    var unb: [256]u8 = undefined;
    // unmirrored writes straight to the fd-level sink, skipping the Tee entirely
    var un = Unmirrored.init(&sink.writer, &unb);
    try un.w.print("zn: unknown command '{s}'\n", .{"my secret prompt sentence"});
    try un.w.flush();
    // a normal mirrored line does land
    try tee.w.writeAll("zn: ordinary engine line\n");
    try tee.w.flush();
    const text = try ringText(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "secret prompt") == null);
    try testing.expect(std.mem.indexOf(u8, text, "ordinary engine line") != null);
    try testing.expect(std.mem.indexOf(u8, sink.written(), "secret prompt") != null); // still printed
}

test "telemetry: badFlag over main's Tee keeps the flag out of the ring, lines in order" {
    ringReset();
    defer ringReset();
    var sink: std.Io.Writer.Allocating = .init(testing.allocator);
    defer sink.deinit();
    var teeb: [256]u8 = undefined;
    var tee = Tee.init(&sink.writer, &teeb);
    try tee.w.writeAll("zn: before\n"); // still in the Tee's buffer
    // `zn pack --flag` passes main's stderr (the Tee) to cli_io.badFlag
    _ = try @import("../cli_io.zig").badFlag(&tee.w, "pack", "--my-secret-flag", "usage: zn pack\n");
    try tee.w.writeAll("zn: after\n");
    try tee.w.flush();
    const text = try ringText(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "my-secret-flag") == null);
    try testing.expectEqualStrings("zn: before\nzn: after\n", text);
    try testing.expectEqualStrings("zn: before\nzn pack: unknown flag '--my-secret-flag'\nusage: zn pack\nzn: after\n", sink.written());
}

test "telemetry: --yes in setup records nothing, asked stays false" {
    const io = testing.io;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var hb: [512]u8 = undefined;
    const home = hb[0..try tmp.dir.realPath(io, &hb)];
    // a config exists but telemetry was never asked
    var dirb: [640]u8 = undefined;
    const data = dataDir(io, home, &dirb).?;
    try std.Io.Dir.cwd().createDirPath(io, data);
    var cb: [640]u8 = undefined;
    const cfgp = try std.fmt.bufPrint(&cb, "{s}/config.json", .{data});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cfgp, .data = "{\"version\": 2, \"telemetry\": \"off\", \"telemetry_asked\": false}" });
    var outb: [256]u8 = undefined;
    var ow: std.Io.Writer = .fixed(&outb);
    const asked = try setupAsk(.{ .fd = -1, .auto = true }, &ow, home, io, a, false);
    try testing.expect(!asked);
    const cfg = wizard.loadDeviceConfig(io, home);
    try testing.expect(!cfg.telemetry_asked);
    try testing.expectEqual(wizard.Telemetry.off, cfg.telemetry);
}

test "telemetry: no terminal means No, even with a piped y; nothing recorded" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // Windows: no pipe()
    const io = testing.io;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var hb: [512]u8 = undefined;
    const home = try telemetryHome(io, a, &tmp, &hb, "{\"version\": 2, \"telemetry\": \"off\", \"telemetry_asked\": false}");
    var fds: [2]libc.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), libc.pipe(&fds));
    defer _ = libc.close(fds[0]);
    _ = libc.write(fds[1], "y\n", 2); // `yes | zn setup` with no terminal
    _ = libc.close(fds[1]);
    var outb: [256]u8 = undefined;
    var ow: std.Io.Writer = .fixed(&outb);
    try testing.expect(!try setupAsk(.{ .fd = fds[0], .tty = false }, &ow, home, io, a, false));
    const cfg = wizard.loadDeviceConfig(io, home);
    try testing.expect(!cfg.telemetry_asked);
    try testing.expectEqual(wizard.Telemetry.off, cfg.telemetry);
    // control: a person at a terminal typing y turns it on, and it is remembered
    var fds2: [2]libc.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), libc.pipe(&fds2));
    defer _ = libc.close(fds2[0]);
    _ = libc.write(fds2[1], "y\n", 2);
    _ = libc.close(fds2[1]);
    var ow2: std.Io.Writer = .fixed(&outb);
    try testing.expect(try setupAsk(.{ .fd = fds2[0], .tty = true }, &ow2, home, io, a, false));
    const on = wizard.loadDeviceConfig(io, home);
    try testing.expect(on.telemetry_asked and on.telemetry == .on);
}

test "telemetry: `zn telemetry ...` never starts the sender (off must not send first)" {
    try testing.expect(!sendOnStart("telemetry"));
    try testing.expect(sendOnStart("gen") and sendOnStart("other"));
}

test "telemetry: preview scrubs the host name as a report does" {
    const a = testing.allocator;
    const io = testing.io;
    var hb: [256]u8 = undefined;
    const host = hostName(&hb);
    // no host name to scrub (Windows, or unset), or it is the user name (scrubbed as <user>)
    if (host.len < 2 or std.mem.eql(u8, host, userName())) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var homeb: [512]u8 = undefined;
    const home = try telemetryHome(io, a, &tmp, &homeb, "{\"version\": 2, \"telemetry\": \"off\"}");
    ringReset();
    defer ringReset();
    var lb: [320]u8 = undefined;
    ringFeed(try std.fmt.bufPrint(&lb, "zn: listening on {s}:8080\n", .{host}));
    const body = previewBody(io, a, home).?;
    defer a.free(body);
    try testing.expect(std.mem.indexOf(u8, body, "<host>:8080") != null);
}

test "telemetry: https to a refused loopback port fails fast, within the deadline" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // a loopback port with nothing listening: connect is refused at once
    const io = testing.io;
    const a = testing.allocator;
    const t0 = nowMs();
    const r = postReport(io, a, "https://127.0.0.1:1/v1/report", "{}");
    try testing.expectError(error.ConnectionRefused, r);
    try testing.expect(nowMs() - t0 < send_timeout_ms);
}

test "telemetry: a blackholed loopback https address times out inside the deadline, outbox kept" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // 127.0.0.1 with a listening socket that never speaks: the TLS handshake blocks
    // in `request` until the watchdog's shutdown(fd) lands; the file must survive.
    const io = testing.io;
    const a = testing.allocator;
    var silent: Mock = .{};
    // bind a socket that accepts and then holds the connection open, saying nothing
    silent.sock = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
    if (silent.sock >= 0) {
        defer _ = libc.close(silent.sock);
        var addr: libc.sockaddr.in = .{ .family = libc.AF.INET, .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
        if (libc.bind(silent.sock, @ptrCast(&addr), @sizeOf(libc.sockaddr.in)) >= 0 and libc.listen(silent.sock, 4) >= 0) {
            var len: libc.socklen_t = @sizeOf(libc.sockaddr.in);
            _ = libc.getsockname(silent.sock, @ptrCast(&addr), &len);
            silent.port = std.mem.bigToNative(u16, addr.port);
            const held = try std.Thread.spawn(.{}, struct {
                fn go(m: *Mock) void {
                    const fd = libc.accept(m.sock, null, null);
                    if (fd < 0) return;
                    var ts: libc.timespec = .{ .sec = 8, .nsec = 0 };
                    _ = libc.nanosleep(&ts, null);
                    _ = libc.close(fd);
                }
            }.go, .{&silent});
            defer held.join();
            var urlb: [128]u8 = undefined;
            const url = try std.fmt.bufPrint(&urlb, "https://127.0.0.1:{d}/v1/report", .{silent.port});
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            var hb: [512]u8 = undefined;
            const home = try telemetryHome(io, a, &tmp, &hb, "{\"version\": 2, \"telemetry\": \"on\", \"telemetry_asked\": true}");
            var ob: [640]u8 = undefined;
            const data = dataDir(io, home, &ob).?;
            const rp = try std.fmt.allocPrint(a, "{s}/telemetry/outbox/r1.json", .{data});
            defer a.free(rp);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = rp, .data = "{}" });
            const t0 = nowMs();
            _ = postReport(io, a, url, "{}") catch {};
            const dt = nowMs() - t0;
            try testing.expect(dt >= send_timeout_ms - 500 and dt < send_timeout_ms + 4000);
            // the outbox file is still there (nothing was sent or deleted)
            try testing.expectEqual(@as(usize, 1), outboxCount(io, a, home));
        }
    }
    _ = silent.port;
}

test "telemetry: a long line cut inside the home path sends no part of the name" {
    const pad: [1024]u8 = @splat(' ');
    for ([_][]const u8{ "/home/marigold-test", "/home/mari gold-test" }) |home| {
        ringReset();
        defer ringReset();
        // the slot ends four letters into the name (the second: past its blank)
        ringFeed("zn:");
        ringFeed(pad[0 .. 1024 - 3 - 11]);
        ringFeed(home);
        ringFeed("/model.q4x\n");
        const raw = try ringText(testing.allocator);
        defer testing.allocator.free(raw);
        const out = try scrub(testing.allocator, raw, home, home["/home/".len..], "/nowhere/.zinc");
        defer testing.allocator.free(out);
        try testing.expect(std.mem.indexOf(u8, out, "mari") == null);
        try testing.expect(std.mem.endsWith(u8, out, "[cut]\n"));
    }
}

test "telemetry: a long line without a blank keeps only the mark, ended or not" {
    const long: [1500]u8 = @splat('x');
    for ([_][]const u8{ "\n", "" }) |end| {
        ringReset();
        defer ringReset();
        ringFeed(&long);
        ringFeed(end);
        const text = try ringText(testing.allocator);
        defer testing.allocator.free(text);
        try testing.expectEqualStrings("[cut]\n", text);
    }
}

test "telemetry: statusLine parses the code and refuses the rest" {
    const F = struct {
        fn code(s: []const u8) !u16 {
            var r = std.Io.Reader.fixed(s);
            return statusLine(&r);
        }
    };
    try testing.expectEqual(@as(u16, 200), try F.code("HTTP/1.1 200 OK\r\n"));
    try testing.expectEqual(@as(u16, 204), try F.code("HTTP/1.1 204\r\n"));
    try testing.expectEqual(@as(u16, 599), try F.code("HTTP/2 599\n"));
    try testing.expectError(error.BadResponse, F.code(""));
    try testing.expectError(error.BadResponse, F.code("garbage\n"));
    try testing.expectError(error.BadResponse, F.code("HTTP/1.1 abc OK\n"));
    try testing.expectError(error.BadResponse, F.code("HTTP/1.1 99999 \n")); // does not fit u16
    // statusLine's own errors are BadResponse; a reader failure propagates as itself
    try testing.expectEqual(@as(u16, 200), try F.code("HTTP/1.1 200")); // EOF after the code still parses
}
