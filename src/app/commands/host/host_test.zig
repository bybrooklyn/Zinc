//! `zn host` tests: the folder rules (name, links, inside/outside), the model list
//! and default, the systemd unit text, the folders CLI against a temporary home,
//! and the host server over loopback against a double child (a real remote_srv
//! server with a fake chat). Nothing here calls systemctl, binds anything but
//! loopback, or uses the real HOME.
const std = @import("std");
const folders = @import("folders.zig");
const host_srv = @import("host_srv.zig");
const host_cmd = @import("host.zig");
const access = @import("../../../server/access/access.zig");
const events = @import("../../terminal_chat/events.zig");
const remote_auth = @import("../../terminal_chat/permissions/remote_auth.zig");
const remote_srv = @import("../../terminal_chat/permissions/remote_srv.zig");
const libc = @import("../../../operating_systems/pc.zig").c;
const Allocator = std.mem.Allocator;

fn nowS(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
}

fn monoMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms));
}

fn testSecret() [remote_auth.secret_len]u8 {
    var secret: [remote_auth.secret_len]u8 = @splat(0);
    @memcpy(secret[0..20], "12345678901234567890");
    return secret;
}

fn wrongCode(secret: []const u8, now_s: i64) [6]u8 {
    const near = [_][6]u8{ remote_auth.totp(secret, now_s - 30), remote_auth.totp(secret, now_s), remote_auth.totp(secret, now_s + 30) };
    for ([_][]const u8{ "000000", "111111", "222222", "333333", "444444", "555555" }) |x| {
        var clash = false;
        for (near) |n| if (std.mem.eql(u8, &n, x)) {
            clash = true;
        };
        if (!clash) return x[0..6].*;
    }
    unreachable;
}

test "host folders: a project name is one name, never a path" {
    for ([_][]const u8{ "", ".", "..", "a/b", "/abs", "a\\b", "a\nb", " lead", "trail ", "../x", "x/y/z" }) |bad| {
        try std.testing.expect(!folders.nameOk(bad));
    }
    for ([_][]const u8{ "proj", "my-proj", "a.b", ".hidden", "a b", "ünïcode" }) |good| {
        try std.testing.expect(folders.nameOk(good));
    }
    try std.testing.expect(!folders.nameOk(&@as([256]u8, @splat('x'))));
}

test "host folders: allow, list, forget, damaged file, against a temporary home" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    const aa = ar.allocator();
    const home = try tmp.dir.realPathFileAlloc(io, ".", aa);
    try tmp.dir.createDirPath(io, "work");
    try tmp.dir.createDirPath(io, "other");
    try tmp.dir.writeFile(io, .{ .sub_path = "afile", .data = "x" });

    try std.testing.expect((try folders.load(aa, io, home)).len == 0);
    const work = try tmp.dir.realPathFileAlloc(io, "work", aa);
    try std.testing.expectEqualStrings(work, try folders.add(aa, io, home, work));
    try std.testing.expectEqualStrings(work, try folders.add(aa, io, home, work)); // again: still one
    try std.testing.expectEqual(@as(usize, 1), (try folders.load(aa, io, home)).len);
    try std.testing.expectError(error.NotADirectory, folders.add(aa, io, home, try std.fmt.allocPrint(aa, "{s}/afile", .{home})));
    try std.testing.expectError(error.FileNotFound, folders.add(aa, io, home, try std.fmt.allocPrint(aa, "{s}/no-such-dir", .{home})));
    try std.testing.expectEqual(@as(usize, 1), (try folders.load(aa, io, home)).len); // the failures added nothing

    try std.testing.expect(try folders.remove(aa, io, home, try std.fmt.allocPrint(aa, "{s}/", .{work})));
    try std.testing.expect(!try folders.remove(aa, io, home, work));
    try std.testing.expect((try folders.load(aa, io, home)).len == 0);

    // a forgotten folder that is gone can still be forgotten by name
    const other = try tmp.dir.realPathFileAlloc(io, "other", aa);
    _ = try folders.add(aa, io, home, other);
    try tmp.dir.deleteDir(io, "other");
    try std.testing.expect(try folders.remove(aa, io, home, other));

    const file = try folders.path(aa, io, home);
    try tmp.dir.createDirPath(io, ".zinc");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = "not json" });
    try std.testing.expectError(error.Damaged, folders.load(aa, io, home));
}

test "host folders: open only an approved folder or one directly inside; links out are refused" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    const aa = ar.allocator();
    try tmp.dir.createDirPath(io, "root/proj");
    try tmp.dir.createDirPath(io, "root/sub/inner");
    try tmp.dir.createDirPath(io, "root/real");
    try tmp.dir.createDirPath(io, "outside");
    const base = try tmp.dir.realPathFileAlloc(io, ".", aa);
    const root = try std.fmt.allocPrint(aa, "{s}/root", .{base});
    const outside = try std.fmt.allocPrint(aa, "{s}/outside", .{base});
    try tmp.dir.symLink(io, outside, "root/linkout", .{});
    try tmp.dir.symLink(io, try std.fmt.allocPrint(aa, "{s}/root/real", .{base}), "root/linkin", .{});
    const roots = [_][]const u8{root};

    try std.testing.expectEqualStrings(root, try folders.resolveOpen(aa, io, &roots, root));
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(aa, "{s}/root/proj", .{base}), try folders.resolveOpen(aa, io, &roots, try std.fmt.allocPrint(aa, "{s}/root/proj", .{base})));
    // a link to a folder inside the same root names that folder
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(aa, "{s}/root/real", .{base}), try folders.resolveOpen(aa, io, &roots, try std.fmt.allocPrint(aa, "{s}/root/linkin", .{base})));

    try std.testing.expectError(error.NotAllowed, folders.resolveOpen(aa, io, &roots, try std.fmt.allocPrint(aa, "{s}/root/sub/inner", .{base})));
    try std.testing.expectError(error.NotAllowed, folders.resolveOpen(aa, io, &roots, outside));
    try std.testing.expectError(error.NotAllowed, folders.resolveOpen(aa, io, &roots, try std.fmt.allocPrint(aa, "{s}/root/../outside", .{base})));
    try std.testing.expectError(error.NotAllowed, folders.resolveOpen(aa, io, &roots, try std.fmt.allocPrint(aa, "{s}/root/linkout", .{base})));
    try std.testing.expectError(error.FileNotFound, folders.resolveOpen(aa, io, &roots, try std.fmt.allocPrint(aa, "{s}/root/missing", .{base})));

    // the project list: the root and its direct folders, never links out or grandchildren
    const projs = try folders.projects(aa, io, &roots);
    var found = std.StringHashMap(void).init(aa);
    for (projs) |p| try found.put(p.name, {});
    for ([_][]const u8{ "root", "proj", "real", "sub" }) |want| try std.testing.expect(found.contains(want));
    try std.testing.expect(!found.contains("inner"));
    try std.testing.expect(!found.contains("linkout"));
    try std.testing.expect(!found.contains("outside"));
}

test "host folders: creating a project takes a name inside an approved root, and nothing else" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    const aa = ar.allocator();
    try tmp.dir.createDirPath(io, "root/proj");
    try tmp.dir.createDirPath(io, "root/real");
    try tmp.dir.createDirPath(io, "outside");
    const base = try tmp.dir.realPathFileAlloc(io, ".", aa);
    const root = try std.fmt.allocPrint(aa, "{s}/root", .{base});
    const outside = try std.fmt.allocPrint(aa, "{s}/outside", .{base});
    try tmp.dir.symLink(io, try std.fmt.allocPrint(aa, "{s}/root/real", .{base}), "root/linkin", .{});
    const roots = [_][]const u8{root};

    const made = try folders.create(aa, io, &roots, root, "new1");
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(aa, "{s}/root/new1", .{base}), made);
    try tmp.dir.access(io, "root/new1", .{});
    try std.testing.expectError(error.PathAlreadyExists, folders.create(aa, io, &roots, root, "proj"));
    try std.testing.expectError(error.PathAlreadyExists, folders.create(aa, io, &roots, root, "new1"));
    for ([_][]const u8{ "", ".", "..", "a/b", "/abs", "a\\b", "../evil" }) |bad| {
        try std.testing.expectError(error.BadName, folders.create(aa, io, &roots, root, bad));
    }
    try std.testing.expectError(error.NotAllowed, folders.create(aa, io, &roots, outside, "x"));
    // a root given through a link to a folder inside the root is not the root
    try std.testing.expectError(error.NotAllowed, folders.create(aa, io, &roots, try std.fmt.allocPrint(aa, "{s}/root/linkin", .{base}), "x"));
    // and nothing was made outside
    tmp.dir.access(io, "../evil", .{}) catch |e| try std.testing.expect(e == error.FileNotFound);
    try std.testing.expect((try tmp.dir.statFile(io, "outside", .{})).kind == .directory);
}

test "host models: zinc first, connected models after, the settings' main is the default" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    const aa = ar.allocator();
    const home = try tmp.dir.realPathFileAlloc(io, ".", aa);
    // no providers.json yet: only Zinc's own
    var models = try host_srv.modelsOf(aa, io, home);
    try std.testing.expectEqual(@as(usize, 1), models.opts.len);
    try std.testing.expectEqualStrings("zinc", models.default_id);
    try tmp.dir.createDirPath(io, ".zinc");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".zinc/providers.json",
        .data = "{\"providers\":[{\"id\":\"anthropic\"},{\"id\":\"openrouter\"}]," ++
            "\"used\":[{\"provider\":\"anthropic\",\"model\":{\"id\":\"claude-x\",\"name\":\"Claude X\"}}," ++
            "{\"provider\":\"openrouter\",\"model\":{\"id\":\"a/b-1\",\"name\":\"B One\"}}," ++
            "{\"provider\":\"ghost\",\"model\":{\"id\":\"gone\"}}]," ++
            "\"main\":\"anthropic/claude-x\"}",
    });
    models = try host_srv.modelsOf(aa, io, home);
    try std.testing.expectEqual(@as(usize, 3), models.opts.len); // ghost is not connected
    try std.testing.expectEqualStrings("zinc", models.opts[0].id);
    try std.testing.expectEqualStrings("anthropic/claude-x", models.opts[1].id);
    try std.testing.expectEqualStrings("Claude X", models.opts[1].label);
    try std.testing.expectEqualStrings("openrouter/a/b-1", models.opts[2].id);
    try std.testing.expectEqualStrings("anthropic/claude-x", models.default_id);
    try std.testing.expect(host_srv.modelKnown(aa, io, home, "zinc"));
    try std.testing.expect(host_srv.modelKnown(aa, io, home, "openrouter/a/b-1"));
    try std.testing.expect(!host_srv.modelKnown(aa, io, home, "ghost/gone"));
    try std.testing.expect(!host_srv.modelKnown(aa, io, home, "bogus"));
    // a main that no longer picks falls back to zinc
    try tmp.dir.writeFile(io, .{ .sub_path = ".zinc/providers.json", .data = "{\"providers\":[],\"used\":[],\"main\":\"anthropic/claude-x\"}" });
    models = try host_srv.modelsOf(aa, io, home);
    try std.testing.expectEqualStrings("zinc", models.default_id);
}

test "host service: unit text, and systemd is Linux only (no systemctl is called here)" {
    try std.testing.expect(host_cmd.supported(.linux));
    try std.testing.expect(!host_cmd.supported(.macos));
    try std.testing.expect(!host_cmd.supported(.windows));
    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try host_cmd.unitText(&w, "/home/a b/.local/bin/zn", 8090);
    const t = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, t, "ExecStart=\"/home/a b/.local/bin/zn\" host --port 8090\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, t, "Restart=on-failure\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, t, "WantedBy=default.target\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, t, "[Install]\nWantedBy=default.target\n"));
}

test "host cli: allow, folders, forget and bad commands against a temporary home" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    const aa = ar.allocator();
    const home = try tmp.dir.realPathFileAlloc(io, ".", aa);
    try tmp.dir.createDirPath(io, "work");
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try std.testing.expectEqual(@as(u8, 0), try host_cmd.runWith(io, a, aa, &.{"--help"}, &out.writer, home));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "zn host allow DIR") != null);
    out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 1), try host_cmd.runWith(io, a, aa, &.{"bogus"}, &out.writer, home));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "unknown flag 'bogus'") != null);
    out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 1), try host_cmd.runWith(io, a, aa, &.{"allow"}, &out.writer, home));
    // cwd is the test runner's; use an absolute folder for allow
    const work = try std.fmt.allocPrint(aa, "{s}/work", .{home});
    try std.testing.expectEqual(@as(u8, 0), try host_cmd.runWith(io, a, aa, &.{ "allow", work }, &out.writer, home));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "approved") != null);
    out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 0), try host_cmd.runWith(io, a, aa, &.{"folders"}, &out.writer, home));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), work) != null);
    out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 0), try host_cmd.runWith(io, a, aa, &.{ "forget", work }, &out.writer, home));
    out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 0), try host_cmd.runWith(io, a, aa, &.{"folders"}, &out.writer, home));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "no folders approved") != null);
    out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 1), try host_cmd.runWith(io, a, aa, &.{ "forget", work }, &out.writer, home));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "is not approved") != null);
    out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 1), try host_cmd.runWith(io, a, aa, &.{ "allow", "/no/such/host-dir-xyz" }, &out.writer, home));
}

test "host bind: loopback first, then Tailscale only, never 0.0.0.0" {
    const a = std.testing.allocator;
    const bound = try host_srv.discover(a);
    defer a.free(bound);
    try std.testing.expect(bound.len >= 1);
    try std.testing.expectEqual([4]u8{ 127, 0, 0, 1 }, bound[0]);
    for (bound) |ad| {
        try std.testing.expect(!std.meta.eql(ad, [4]u8{ 0, 0, 0, 0 }));
        try std.testing.expect(ad[0] == 127 or access.classify4(ad) == .tailscale);
    }
}

// ---- the server over loopback, against a double child ----

const Fake = struct {
    mu: std.Io.Mutex = .init,
    text: [512]u8 = undefined,
    text_len: usize = 0,
    pushes: usize = 0,
    stops: usize = 0,

    fn chat(f: *Fake) remote_srv.Chat {
        return .{ .ctx = f, .push = pushFn, .stop = stopFn, .answer = answerFn, .state = stateFn };
    }
    fn cast(ctx: *anyopaque) *Fake {
        return @ptrCast(@alignCast(ctx));
    }
    fn pushFn(ctx: *anyopaque, text: []const u8) anyerror!bool {
        const f = cast(ctx);
        const t = std.mem.trimStart(u8, text, " \t\r\n");
        if (t.len == 0 or t[0] == '/' or t[0] == '!') return false;
        f.mu.lockUncancelable(std.testing.io);
        defer f.mu.unlock(std.testing.io);
        const n = @min(text.len, f.text.len);
        @memcpy(f.text[0..n], text[0..n]);
        f.text_len = n;
        f.pushes += 1;
        return true;
    }
    fn stopFn(ctx: *anyopaque) void {
        const f = cast(ctx);
        f.mu.lockUncancelable(std.testing.io);
        defer f.mu.unlock(std.testing.io);
        f.stops += 1;
    }
    fn answerFn(_: *anyopaque, _: u64, _: []const []const u8) anyerror!bool {
        return false;
    }
    fn stateFn(_: *anyopaque, _: Allocator) anyerror!remote_srv.State {
        return .{ .busy = false };
    }
};

fn put(fd: libc.fd_t, data: []const u8) bool {
    var off: usize = 0;
    while (off < data.len) {
        const n = libc.write(fd, data[off..].ptr, data.len - off);
        if (n > 0) {
            off += @intCast(n);
        } else if (n == 0 or libc.errno(n) != .INTR) return false;
    }
    return true;
}

fn connectFd(port: u16) !libc.fd_t {
    const fd = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
    if (fd < 0) return error.ConnectFailed;
    var sa: libc.sockaddr.in = .{ .family = libc.AF.INET, .port = std.mem.nativeToBig(u16, port), .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    if (libc.connect(fd, @ptrCast(&sa), @sizeOf(libc.sockaddr.in)) != 0) {
        _ = libc.close(fd);
        return error.ConnectFailed;
    }
    return fd;
}

fn exchange(port: u16, req: []const u8) ![]u8 {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const fd = try connectFd(port);
    defer _ = libc.close(fd);
    if (!put(fd, req)) return error.ConnectFailed;
    _ = libc.shutdown(fd, libc.SHUT.WR);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var b: [4096]u8 = undefined;
    const end = monoMs(io) + 5000;
    while (monoMs(io) < end) {
        var p = [_]libc.pollfd{.{ .fd = fd, .events = libc.POLL.IN, .revents = 0 }};
        if (libc.poll(&p, p.len, 200) <= 0) continue;
        const n = libc.read(fd, &b, b.len);
        if (n <= 0) break;
        try out.appendSlice(a, b[0..@intCast(n)]);
    }
    return out.toOwnedSlice(a);
}

fn request(a: Allocator, port: u16, method: []const u8, path: []const u8, headers: []const u8, body: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{s} {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\n{s}Content-Length: {d}\r\n\r\n{s}", .{ method, path, port, headers, body.len, body });
}

fn hasStatus(resp: []const u8, code: []const u8) bool {
    return resp.len >= 9 + code.len and std.mem.startsWith(u8, resp, "HTTP/1.1 ") and std.mem.eql(u8, resp[9..][0..code.len], code);
}

fn cookieOf(resp: []const u8, name: []const u8) ?[64]u8 {
    const i = std.mem.indexOf(u8, resp, name) orelse return null;
    const rest = resp[i + name.len + 1 ..];
    if (rest.len < 64) return null;
    return rest[0..64].*;
}

fn respBody(resp: []const u8) []const u8 {
    const i = std.mem.indexOf(u8, resp, "\r\n\r\n") orelse return resp;
    return resp[i + 4 ..];
}

test "host server: sign-in, state, the folder rules over the API, and proxied chat routes" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    const aa = ar.allocator();
    const home = try tmp.dir.realPathFileAlloc(io, ".", aa);
    try tmp.dir.createDirPath(io, "root/proj");
    try tmp.dir.createDirPath(io, "outside");
    const root = try std.fmt.allocPrint(aa, "{s}/root", .{home});
    const proj = try std.fmt.allocPrint(aa, "{s}/root/proj", .{home});
    const outside = try std.fmt.allocPrint(aa, "{s}/outside", .{home});
    try tmp.dir.symLink(io, outside, "root/linkout", .{});
    _ = try folders.add(aa, io, home, root);

    const secret = testSecret();
    var host_auth: remote_auth.Auth = .{ .secret = secret };
    var child_auth: remote_auth.Auth = .{ .secret = secret };
    var fake: Fake = .{};
    var child_log: events.Log = .{ .gpa = a, .io = io };
    defer child_log.deinit();
    _ = try child_log.add("zinc.note", .{ .line = "child event" });
    const child_srv = try remote_srv.Server.start(.{ .gpa = a, .io = io, .auth = &child_auth, .log = &child_log, .chat = fake.chat(), .addrs = &.{.{ 127, 0, 0, 1 }} });
    defer child_srv.deinit();

    const srv = try host_srv.Server.start(.{
        .gpa = a,
        .io = io,
        .home = home,
        .auth = &host_auth,
        .addrs = &.{.{ 127, 0, 0, 1 }},
        .exe_override = "/nonexistent-zn-host-child",
        .spawn_timeout_ms = 2000,
    });
    defer srv.deinit();
    const port = srv.port;

    const sess_id = "abababababababababababababababab";
    {
        const sess = try a.create(host_srv.Session);
        sess.* = .{
            .id = sess_id[0..32].*,
            .project = try a.dupe(u8, proj),
            .model = try a.dupe(u8, "zinc"),
            .log_path = try a.dupe(u8, ""),
            .port = child_srv.port,
            .secret = child_auth.secret,
        };
        try srv.adopt(sess);
    }

    const now = nowS(io);
    // no sign-in yet
    {
        const rq = try request(a, port, "GET", "/host-api/state", "", "");
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "401"));
    }
    // wrong code, then the right one
    const bad = wrongCode(&secret, now);
    {
        var body: [32]u8 = undefined;
        const rq = try request(a, port, "POST", "/host/login", "", try std.fmt.bufPrint(&body, "{{\"code\":\"{s}\"}}", .{bad[0..]}));
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "401"));
        try std.testing.expect(std.mem.indexOf(u8, resp, "Set-Cookie") == null);
    }
    const code = remote_auth.totp(&secret, now);
    // the same code without a JSON Content-Type is refused before it is read (and stays usable)
    {
        var body: [32]u8 = undefined;
        const b = try std.fmt.bufPrint(&body, "{{\"code\":\"{s}\"}}", .{code[0..]});
        const rq = try std.fmt.allocPrint(a, "POST /host/login HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Length: {d}\r\n\r\n{s}", .{ port, b.len, b });
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "415"));
        try std.testing.expect(std.mem.indexOf(u8, resp, "Set-Cookie") == null);
    }
    var token: [64]u8 = undefined;
    {
        var body: [32]u8 = undefined;
        const rq = try request(a, port, "POST", "/host/login", "", try std.fmt.bufPrint(&body, "{{\"code\":\"{s}\"}}", .{code[0..]}));
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "200"));
        token = cookieOf(resp, host_srv.cookie_name) orelse return error.TestUnexpectedResult;
    }
    var cookie_buf: [128]u8 = undefined;
    var cookie = try std.fmt.bufPrint(&cookie_buf, "Cookie: {s}={s}\r\n", .{ host_srv.cookie_name, token[0..] });

    // the gate: a foreign Host and Origin are refused even signed in
    for ([_][]const u8{
        try std.fmt.allocPrint(a, "GET /host-api/state HTTP/1.1\r\nHost: evil.example\r\n{s}\r\n", .{cookie}),
        try std.fmt.allocPrint(a, "GET /host-api/state HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: https://evil.example\r\n{s}\r\n", .{ port, cookie }),
    }) |rq| {
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "403"));
    }

    // state: folders, projects, models with the default, the running chat
    {
        const rq = try request(a, port, "GET", "/host-api/state", cookie, "");
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "200"));
        for ([_][]const u8{ "\"name\":\"proj\"", "\"defaultModel\":\"zinc\"", "\"id\":\"zinc\"", sess_id }) |want|
            try std.testing.expect(std.mem.indexOf(u8, resp, want) != null);
    }
    // the folder rules over the API
    const open_cases = [_]struct { path: []const u8, model: []const u8, want: []const u8 }{
        .{ .path = outside, .model = "zinc", .want = "403" },
        .{ .path = try std.fmt.allocPrint(aa, "{s}/root/linkout", .{home}), .model = "zinc", .want = "403" },
        .{ .path = try std.fmt.allocPrint(aa, "{s}/root/../outside", .{home}), .model = "zinc", .want = "403" },
        .{ .path = proj, .model = "bogus/x", .want = "400" },
        .{ .path = try std.fmt.allocPrint(aa, "{s}/root/missing", .{home}), .model = "zinc", .want = "404" },
        .{ .path = proj, .model = "zinc", .want = "502" }, // allowed, but the child exe is bogus
    };
    for (open_cases) |c| {
        var body_buf: [700]u8 = undefined;
        const body = try std.fmt.bufPrint(&body_buf, "{{\"path\":\"{s}\",\"model\":\"{s}\"}}", .{ c.path, c.model });
        const rq = try request(a, port, "POST", "/host-api/open", cookie, body);
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, c.want));
    }
    // the log of the failed start above is the owner's alone (0600, however the data folder stands)
    {
        var d = try tmp.dir.openDir(io, ".zinc/host", .{ .iterate = true });
        defer d.close(io);
        var it = d.iterate();
        const entry = (try it.next(io)).?;
        const st = try d.statFile(io, entry.name, .{});
        try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(st.permissions.toMode())) & 0o777);
    }
    // new project: a bad name is refused; a good one is made (git init too, where git
    // is), then the bogus child makes it a 502 either way
    {
        var body_buf: [700]u8 = undefined;
        const body = try std.fmt.bufPrint(&body_buf, "{{\"root\":\"{s}\",\"name\":\"../evil\",\"model\":\"zinc\"}}", .{root});
        const rq = try request(a, port, "POST", "/host-api/new", cookie, body);
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "400"));
    }
    // an unknown model is refused before the folder is made: nothing is left behind
    {
        var body_buf: [700]u8 = undefined;
        const body = try std.fmt.bufPrint(&body_buf, "{{\"root\":\"{s}\",\"name\":\"badmodel1\",\"model\":\"bogus/x\"}}", .{root});
        const rq = try request(a, port, "POST", "/host-api/new", cookie, body);
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "400"));
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "root/badmodel1", .{}));
    }
    {
        var body_buf: [700]u8 = undefined;
        const body = try std.fmt.bufPrint(&body_buf, "{{\"root\":\"{s}\",\"name\":\"made1\",\"model\":\"zinc\"}}", .{root});
        const rq = try request(a, port, "POST", "/host-api/new", cookie, body);
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "502"));
        try tmp.dir.access(io, "root/made1", .{});
    }

    // proxied to the child: its sign-in is the host's doing, invisibly to the page
    const state_path = try std.fmt.allocPrint(aa, "/s/{s}/remote/state", .{sess_id});
    {
        const rq = try request(a, port, "GET", state_path, cookie, "");
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "200"));
        try std.testing.expect(std.mem.indexOf(u8, respBody(resp), "\"busy\":false") != null);
        try std.testing.expect(std.mem.indexOf(u8, respBody(resp), "zinc-remote=") == null);
    }
    {
        const rq = try request(a, port, "GET", "/s/cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd/remote/state", cookie, "");
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "404"));
    }
    const msg_path = try std.fmt.allocPrint(aa, "/s/{s}/remote/message", .{sess_id});
    {
        const rq = try request(a, port, "POST", msg_path, cookie, "{\"text\":\"hello chat\"}");
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "202"));
        try std.testing.expectEqual(@as(usize, 1), fake.pushes);
        try std.testing.expectEqualStrings("hello chat", fake.text[0..fake.text_len]);
    }
    {
        const rq = try request(a, port, "POST", msg_path, cookie, "{\"text\":\"/quit\"}");
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "400"));
        try std.testing.expectEqual(@as(usize, 1), fake.pushes);
    }
    // speech to text passes through too: status answers, an empty recording is refused by the child
    {
        const tr_path = try std.fmt.allocPrint(aa, "/s/{s}/remote/transcribe", .{sess_id});
        defer aa.free(tr_path);
        const rq = try request(a, port, "GET", tr_path, cookie, "");
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "200"));
        try std.testing.expect(std.mem.indexOf(u8, respBody(resp), "\"available\":") != null);
        const rq2 = try request(a, port, "POST", tr_path, cookie, "");
        defer a.free(rq2);
        const resp2 = try exchange(port, rq2);
        defer a.free(resp2);
        try std.testing.expect(hasStatus(resp2, "400"));
    }
    // the child's event stream passes through
    {
        const ev_path = try std.fmt.allocPrint(aa, "/s/{s}/remote/events?after=0", .{sess_id});
        const fd = try connectFd(port);
        defer _ = libc.close(fd);
        var rq_buf: [512]u8 = undefined;
        const rq = try std.fmt.bufPrint(&rq_buf, "GET {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n{s}\r\n", .{ ev_path, port, cookie });
        try std.testing.expect(put(fd, rq));
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(a);
        var b: [2048]u8 = undefined;
        const end = monoMs(io) + 5000;
        while (std.mem.indexOf(u8, got.items, "child event") == null and monoMs(io) < end) {
            var p = [_]libc.pollfd{.{ .fd = fd, .events = libc.POLL.IN, .revents = 0 }};
            if (libc.poll(&p, p.len, 200) <= 0) continue;
            const n = libc.read(fd, &b, b.len);
            if (n <= 0) break;
            try got.appendSlice(a, b[0..@intCast(n)]);
        }
        try std.testing.expect(std.mem.indexOf(u8, got.items, "child event") != null);
        // signing out ends the stream too: the next event is not passed on, and the stream ends
        {
            const rq2 = try request(a, port, "POST", "/host/logout", cookie, "");
            defer a.free(rq2);
            const resp2 = try exchange(port, rq2);
            defer a.free(resp2);
            try std.testing.expect(hasStatus(resp2, "200"));
        }
        _ = try child_log.add("zinc.note", .{ .line = "after logout event" });
        var saw_end = false;
        const end2 = monoMs(io) + 5000;
        while (!saw_end and monoMs(io) < end2) {
            var p = [_]libc.pollfd{.{ .fd = fd, .events = libc.POLL.IN, .revents = 0 }};
            if (libc.poll(&p, p.len, 200) <= 0) continue;
            const n = libc.read(fd, &b, b.len);
            if (n <= 0) {
                saw_end = true;
                break;
            }
            try got.appendSlice(a, b[0..@intCast(n)]);
        }
        try std.testing.expect(saw_end);
        try std.testing.expect(std.mem.indexOf(u8, got.items, "after logout event") == null);
        // sign in again for the rest of this test, with the next step's code
        const code2 = remote_auth.totp(&secret, nowS(io) + 30);
        {
            var body2: [32]u8 = undefined;
            const rq3 = try request(a, port, "POST", "/host/login", "", try std.fmt.bufPrint(&body2, "{{\"code\":\"{s}\"}}", .{code2[0..]}));
            defer a.free(rq3);
            const resp3 = try exchange(port, rq3);
            defer a.free(resp3);
            try std.testing.expect(hasStatus(resp3, "200"));
            const token2 = cookieOf(resp3, host_srv.cookie_name) orelse return error.TestUnexpectedResult;
            cookie = try std.fmt.bufPrint(&cookie_buf, "Cookie: {s}={s}\r\n", .{ host_srv.cookie_name, token2[0..] });
        }
    }
    // close ends the chat; a second close and later use are 404
    {
        var body_buf: [128]u8 = undefined;
        const body = try std.fmt.bufPrint(&body_buf, "{{\"id\":\"{s}\"}}", .{sess_id});
        const rq = try request(a, port, "POST", "/host-api/close", cookie, body);
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "200"));
    }
    {
        const rq = try request(a, port, "GET", state_path, cookie, "");
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "404"));
    }
    // logout takes the host token back
    {
        const rq = try request(a, port, "POST", "/host/logout", cookie, "");
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "200"));
    }
    {
        const rq = try request(a, port, "GET", "/host-api/state", cookie, "");
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "401"));
    }
}

test "host server: chats are capped, and closing one frees its place" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    const aa = ar.allocator();
    const home = try tmp.dir.realPathFileAlloc(io, ".", aa);
    try tmp.dir.createDirPath(io, "root/proj");
    const root = try std.fmt.allocPrint(aa, "{s}/root", .{home});
    const proj = try std.fmt.allocPrint(aa, "{s}/root/proj", .{home});
    _ = try folders.add(aa, io, home, root);
    const secret = testSecret();
    var host_auth: remote_auth.Auth = .{ .secret = secret };
    const srv = try host_srv.Server.start(.{
        .gpa = a,
        .io = io,
        .home = home,
        .auth = &host_auth,
        .addrs = &.{.{ 127, 0, 0, 1 }},
        .exe_override = "/nonexistent-zn-host-child",
        .spawn_timeout_ms = 2000,
    });
    defer srv.deinit();
    const port = srv.port;
    // a full house of chats, adopted as spawnSession would
    var first_id: [32]u8 = @splat(0);
    for (0..16) |i| {
        const sess = try a.create(host_srv.Session);
        sess.* = .{
            .project = try a.dupe(u8, proj),
            .model = try a.dupe(u8, "zinc"),
            .log_path = try a.dupe(u8, ""),
        };
        var idbuf: [32]u8 = @splat('0'); // the id as hex, last digit counting up
        const d: u8 = @intCast(i);
        idbuf[31] = if (d < 10) '0' + d else 'a' + (d - 10);
        sess.id = idbuf;
        if (i == 0) first_id = sess.id;
        try srv.adopt(sess);
    }
    const code = remote_auth.totp(&secret, nowS(io));
    var token: [64]u8 = undefined;
    {
        var body: [32]u8 = undefined;
        const rq = try request(a, port, "POST", "/host/login", "", try std.fmt.bufPrint(&body, "{{\"code\":\"{s}\"}}", .{code[0..]}));
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "200"));
        token = cookieOf(resp, host_srv.cookie_name) orelse return error.TestUnexpectedResult;
    }
    var cookie_buf: [128]u8 = undefined;
    const cookie = try std.fmt.bufPrint(&cookie_buf, "Cookie: {s}={s}\r\n", .{ host_srv.cookie_name, token[0..] });
    const O = struct {
        fn go(aa2: Allocator, port2: u16, cookie2: []const u8, proj2: []const u8, want: []const u8) !void {
            var body_buf: [700]u8 = undefined;
            const body = try std.fmt.bufPrint(&body_buf, "{{\"path\":\"{s}\",\"model\":\"zinc\"}}", .{proj2});
            const rq = try request(aa2, port2, "POST", "/host-api/open", cookie2, body);
            defer aa2.free(rq);
            const resp = try exchange(port2, rq);
            defer aa2.free(resp);
            try std.testing.expect(hasStatus(resp, want));
        }
    };
    try O.go(a, port, cookie, proj, "503"); // full: refused before any child is started
    {
        var body_buf: [128]u8 = undefined;
        const body = try std.fmt.bufPrint(&body_buf, "{{\"id\":\"{s}\"}}", .{first_id[0..]});
        const rq = try request(a, port, "POST", "/host-api/close", cookie, body);
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "200"));
    }
    try O.go(a, port, cookie, proj, "502"); // a place freed: the bogus child is reached again
}

test "host server: closing a chat deletes its log file" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    const aa = ar.allocator();
    const home = try tmp.dir.realPathFileAlloc(io, ".", aa);
    const secret = testSecret();
    var host_auth: remote_auth.Auth = .{ .secret = secret };
    const srv = try host_srv.Server.start(.{
        .gpa = a,
        .io = io,
        .home = home,
        .auth = &host_auth,
        .addrs = &.{.{ 127, 0, 0, 1 }},
        .exe_override = "/nonexistent-zn-host-child",
        .spawn_timeout_ms = 2000,
    });
    defer srv.deinit();
    const port = srv.port;
    const sess_id = "0123456789abcdef0123456789abcdef";
    const log_rel = ".zinc/host/0123456789abcdef0123456789abcdef.log";
    try tmp.dir.createDirPath(io, ".zinc/host");
    try tmp.dir.writeFile(io, .{ .sub_path = log_rel, .data = "log" });
    {
        var log_buf: [512]u8 = undefined;
        const log_abs = try std.fmt.bufPrint(&log_buf, "{s}/{s}", .{ home, log_rel });
        const sess = try a.create(host_srv.Session);
        sess.* = .{
            .id = sess_id[0..32].*,
            .project = try a.dupe(u8, "proj"),
            .model = try a.dupe(u8, "zinc"),
            .log_path = try a.dupe(u8, log_abs),
        };
        try srv.adopt(sess);
    }
    const code = remote_auth.totp(&secret, nowS(io));
    var token: [64]u8 = undefined;
    {
        var body: [32]u8 = undefined;
        const rq = try request(a, port, "POST", "/host/login", "", try std.fmt.bufPrint(&body, "{{\"code\":\"{s}\"}}", .{code[0..]}));
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "200"));
        token = cookieOf(resp, host_srv.cookie_name) orelse return error.TestUnexpectedResult;
    }
    var cookie_buf: [128]u8 = undefined;
    const cookie = try std.fmt.bufPrint(&cookie_buf, "Cookie: {s}={s}\r\n", .{ host_srv.cookie_name, token[0..] });
    try tmp.dir.access(io, log_rel, .{});
    {
        var body_buf: [128]u8 = undefined;
        const body = try std.fmt.bufPrint(&body_buf, "{{\"id\":\"{s}\"}}", .{sess_id});
        const rq = try request(a, port, "POST", "/host-api/close", cookie, body);
        defer a.free(rq);
        const resp = try exchange(port, rq);
        defer a.free(resp);
        try std.testing.expect(hasStatus(resp, "200"));
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, log_rel, .{}));
}
