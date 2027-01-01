//! Tests of launch.zig.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const http = @import("../../../server/api/http.zig");
const os_mod = @import("../../../operating_systems/os.zig");
const launch = @import("launch.zig");
const flock = launch.flock;
const zinc_model = launch.zinc_model;
const pi_model = launch.pi_model;
const Agent = launch.Agent;
const agentEnv = launch.agentEnv;
const piModelArgs = launch.piModelArgs;
const serveSpawnArgv = launch.serveSpawnArgv;
const serveSpawn = launch.serveSpawn;
const ServerDecision = launch.ServerDecision;
const decideStart = launch.decideStart;
const logTail = launch.logTail;
const win = launch.win;
const spawnDetached = launch.spawnDetached;
const ChildEnd = launch.ChildEnd;
const pollChild = launch.pollChild;
const scopeBusFailure = launch.scopeBusFailure;
const startLock = launch.startLock;
const lockOrServer = launch.lockOrServer;
const startUnlock = launch.startUnlock;
const lastWord = launch.lastWord;
const endWhy = launch.endWhy;
const splitServeArgs = launch.splitServeArgs;
const specFor = launch.specFor;
const persistPiConfig = launch.persistPiConfig;
const ctxOfProps = launch.ctxOfProps;
const opencodeConfigCtx = launch.opencodeConfigCtx;
const appendMcpOff = launch.appendMcpOff;
const bareKey = launch.bareKey;
const hasInlineMcp = launch.hasInlineMcp;
const mcpServers = launch.mcpServers;
const runAgentAlive = launch.runAgentAlive;

test "why a start failed is how it ended plus the server's last word, with its numbers" {
    const t = std.testing;
    try t.expectEqualStrings("not started, so that your Mac does not have to swap: 3.7 GB of memory is free", lastWord("zn-serve: starting /x/zn [serve] [--port] [8080]\nzn: not started, so that your Mac does not have to swap: 3.7 GB of memory is free\n\n"));
    try t.expectEqualStrings("package '/m' is not verified", lastWord("zn-serve: starting /x/zn\nzn serve: package '/m' is not verified\n  zn doctor   check\n"));
    try t.expectEqualStrings("", lastWord("zn-serve: starting /x/zn [serve]\n"));
    try t.expectEqualStrings("only this line", lastWord("zn-serve: starting /x/zn\n  only this line\n")); // (indented only)
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try t.expectEqualStrings("killed by SIGKILL while it loaded (most likely because memory ran out); last line of its log: copying weights to GPU", endWhy(a, .{ .signaled = 9 }, "zn: copying weights to GPU\n"));
    try t.expectEqualStrings("killed by SIGKILL while it loaded (most likely because memory ran out); its log has no line past the starting line", endWhy(a, .{ .signaled = 9 }, "zn-serve: starting /x/zn\n"));
    try t.expectEqualStrings("exited 1; last line of its log: no model", endWhy(a, .{ .exited = 1 }, "zn: no model\n"));
    try t.expectEqualStrings("exited 7; last line of its log: --ram 2.0 GB is below the 4.1 GB the engine needs", endWhy(a, .{ .exited = 7 }, "zn serve: --ram 2.0 GB is below the 4.1 GB the engine needs\n"));
    try t.expectEqualStrings("exited 0 without listening; its log has no line past the starting line", endWhy(a, .{ .exited = 0 }, ""));
    try t.expectEqualStrings("exited 127 (exec failed); last line of its log: zn-serve: execvp /x/zn failed: No such file or directory", endWhy(a, .{ .exited = 127 }, "zn-serve: execvp /x/zn failed: No such file or directory\n"));
    try t.expectEqualStrings("killed by SIGSEGV (11); last line of its log: boom", endWhy(a, .{ .signaled = 11 }, "zn: boom\n"));
    try t.expectEqualStrings("killed by SIGTERM (15); last line of its log: boom", endWhy(a, .{ .signaled = 15 }, "boom\n"));
}

test "launch helpers: non-claude env, logTail, and a second --serve-args stays serve args" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Agent{ .codex, .pi, .hermes, .opencode }) |agent| {
        const env = try agentEnv(a, agent, 9123, null);
        try t.expectEqual(@as(usize, 2), env.len);
        try t.expectEqualStrings("OPENAI_BASE_URL", env[0][0]);
        try t.expectEqualStrings("http://127.0.0.1:9123/v1", env[0][1]);
        try t.expectEqualStrings("OPENAI_API_KEY", env[1][0]);
        try t.expectEqualStrings("zinc", env[1][1]);
    }
    const sp = splitServeArgs(&.{ "x", "--serve-args", "--serve-args", "y" });
    try t.expectEqualStrings("x", sp.rest[0]);
    try t.expectEqual(@as(usize, 1), sp.rest.len);
    try t.expectEqualStrings("--serve-args", sp.serve[0]);
    // logTail: missing file is empty, a short file is whole, a long one resumes at a line start
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    try t.expectEqualStrings("", logTail(io, a, try std.fmt.allocPrint(a, "{s}/missing.log", .{root}), 10));
    const path = try std.fmt.allocPrint(a, "{s}/serve.log", .{root});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "aaaa\nbbbb\ncccc\ndddd\n" });
    try t.expectEqualStrings("aaaa\nbbbb\ncccc\ndddd\n", logTail(io, a, path, 100));
    try t.expectEqualStrings("aaaa\nbbbb\ncccc\ndddd\n", logTail(io, a, path, 20));
    try t.expectEqualStrings("dddd\n", logTail(io, a, path, 10));
    try t.expectEqualStrings("cccc\ndddd\n", logTail(io, a, path, 11));
}

test "pi config: malformed or non-object JSON refuses and is left untouched; a scalar providers is replaced" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try tmp.dir.createDirPath(io, ".pi/agent");
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try tmp.dir.writeFile(io, .{ .sub_path = ".pi/agent/models.json", .data = "not json" });
    try std.testing.expectError(error.PiConfigNotJson, persistPiConfig(io, home, 9000, null, &w));
    try std.testing.expectEqualStrings("not json", try tmp.dir.readFileAlloc(io, ".pi/agent/models.json", a, .limited(1 << 16)));
    try tmp.dir.writeFile(io, .{ .sub_path = ".pi/agent/models.json", .data = "[1,2]" });
    try std.testing.expectError(error.PiConfigNotJson, persistPiConfig(io, home, 9000, null, &w));
    try std.testing.expectEqualStrings("[1,2]", try tmp.dir.readFileAlloc(io, ".pi/agent/models.json", a, .limited(1 << 16)));
    try tmp.dir.writeFile(io, .{ .sub_path = ".pi/agent/models.json", .data = "{\"providers\":5,\"other\":1}" });
    try persistPiConfig(io, home, 9001, null, &w);
    const got = try tmp.dir.readFileAlloc(io, ".pi/agent/models.json", a, .limited(1 << 16));
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, got, .{});
    try std.testing.expect(v.object.get("other") != null);
    try std.testing.expectEqualStrings("http://127.0.0.1:9001/v1", v.object.get("providers").?.object.get("zinc").?.object.get("baseUrl").?.string);
}

test "start lock excludes a second holder until released" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    try std.Io.Dir.cwd().createDirPath(io, try std.fmt.allocPrint(a, "{s}/.zinc", .{root}));
    const fd1 = startLock(io, a, root);
    try std.testing.expect(fd1 >= 0);
    // a non-blocking flock on a second fd must fail while fd1 holds it
    const raw = try std.fmt.allocPrint(a, "{s}/.zinc/serve-start.lock", .{root});
    defer a.free(raw);
    const path = try a.dupeSentinel(u8, raw, 0);
    defer a.free(path);
    const fd2 = std.c.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true }, @as(std.c.mode_t, 0o644));
    try std.testing.expect(fd2 >= 0);
    defer _ = std.c.close(fd2);
    try std.testing.expect(flock(fd2, 2 | 4) != 0); // LOCK_EX|LOCK_NB
    startUnlock(fd1);
    try std.testing.expect(flock(fd2, 2 | 4) == 0);
    _ = flock(fd2, 8);
}

test "who comes while another start has the lock goes on as soon as a server answers: a start that was stopped leaves the lock to its server" {
    if (win) return error.SkipZigTest;
    const t = std.testing;
    const io = t.io;
    const Health = struct {
        fn run(fd: libc.fd_t) void {
            while (true) {
                const c = libc.accept(fd, null, null);
                if (c < 0) return;
                defer _ = libc.close(c);
                var b: [1024]u8 = undefined;
                _ = libc.read(c, &b, b.len);
                const s = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 17\r\nConnection: close\r\n\r\n{\"engine\":\"zinc\"}";
                _ = libc.write(c, s, s.len);
            }
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, ".zinc");
    const fd = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
    var sa: libc.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    try t.expect(libc.bind(fd, @ptrCast(&sa), @sizeOf(@TypeOf(sa))) == 0 and libc.listen(fd, 8) == 0);
    var len: libc.socklen_t = @sizeOf(@TypeOf(sa));
    try t.expect(libc.getsockname(fd, @ptrCast(&sa), &len) == 0);
    const port = std.mem.bigToNative(u16, sa.port);
    const th = try std.Thread.spawn(.{}, Health.run, .{fd});
    defer @import("../../../operating_systems/pc.zig").closeListener(fd, port, th);
    const held = startLock(io, a, root);
    try t.expect(held >= 0);
    try t.expect(try lockOrServer(io, a, root, port, .{ .poll_ms = 5 }) == null);
    startUnlock(held);
    const mine = (try lockOrServer(io, a, root, port, .{ .poll_ms = 5 })).?;
    try t.expect(mine >= 0);
    startUnlock(mine);
}

test "zn pi --persist keeps the user's other providers" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try tmp.dir.createDirPath(io, ".pi/agent");
    try tmp.dir.writeFile(io, .{ .sub_path = ".pi/agent/models.json", .data = "{\"providers\":{\"mine\":{\"baseUrl\":\"x\"}},\"other\":1}" });
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try persistPiConfig(io, home, 9000, 65536, &w);
    const got = try tmp.dir.readFileAlloc(io, ".pi/agent/models.json", a, .limited(1 << 16));
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, got, .{});
    const prov = v.object.get("providers").?.object;
    try std.testing.expect(prov.get("mine") != null and v.object.get("other") != null);
    try std.testing.expectEqualStrings("http://127.0.0.1:9000/v1", prov.get("zinc").?.object.get("baseUrl").?.string);
    // Pi makes room at the server's size, not at the 128,000 it takes for a model without one
    try std.testing.expectEqual(@as(i64, 65536), prov.get("zinc").?.object.get("models").?.array.items[0].object.get("contextWindow").?.integer);
}

test "LaunchSpec returns exact OpenAI/Anthropic endpoints per agent" {
    try std.testing.expectEqualStrings("claude", specFor(.claude).binary);
    try std.testing.expect(std.mem.indexOf(u8, specFor(.claude).env_hint, "ANTHROPIC_BASE_URL") != null);
    try std.testing.expect(std.mem.indexOf(u8, specFor(.codex).env_hint, "OPENAI_BASE_URL") != null);
    try std.testing.expect(std.mem.indexOf(u8, specFor(.pi).env_hint, "OPENAI_BASE_URL") != null);
    try std.testing.expect(std.mem.indexOf(u8, specFor(.hermes).env_hint, "OPENAI_BASE_URL") != null);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const names = try mcpServers(arena.allocator(), "[mcp_servers.rea]\nurl = 1\n[mcp_servers.blender]\n[mcp_servers.blender.env]\nX = 1\n[other]\n");
    try std.testing.expectEqual(@as(usize, 2), names.len);
    try std.testing.expectEqualStrings("blender", names[1]);
}

test "codex mcp names: quoted headers, dotted keys, entries under [mcp_servers]" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const toml = "mcp_servers.top.url = 1\n[mcp_servers.\"my srv\"]\n[ mcp_servers . 'lit' .env]\n[mcp_servers]\nbare = { url = 1, args = [\n  \"aa\",\n  \"bb\" ] }\nq.\"x y\" = 2\n[other]\nmcp_servers.no = 1\n";
    const names = try mcpServers(a, toml);
    const want = [_][]const u8{ "top", "my srv", "lit", "bare", "q" };
    try std.testing.expectEqual(want.len, names.len);
    for (want, names) |w, n| try std.testing.expectEqualStrings(w, n);
    try std.testing.expect(hasInlineMcp("mcp_servers = { a = { url = 1 } }\n"));
    try std.testing.expect(!hasInlineMcp(toml));
    try std.testing.expect(!bareKey("my srv") and !bareKey("a.b") and bareKey("a-b_1"));
}

test "opencode config: the server's n_ctx from a /props reply, 1M when unknown, odd MCP names escaped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const n = ctxOfProps(a, "{\"total_slots\":1,\"default_generation_settings\":{\"n_ctx\":65536,\"params\":{}}}");
    try std.testing.expectEqual(@as(?usize, 65536), n);
    try std.testing.expectEqual(@as(?usize, null), ctxOfProps(a, "{\"x\":1}"));
    try std.testing.expectEqual(@as(?usize, null), ctxOfProps(a, "not json"));
    const lim = struct {
        fn of(al: std.mem.Allocator, cfg: []const u8) !std.json.ObjectMap {
            const v = try std.json.parseFromSliceLeaky(std.json.Value, al, cfg, .{});
            const m = v.object.get("provider").?.object.get("zinc").?.object.get("models").?.object.get(http.model_id).?;
            return m.object.get("limit").?.object;
        }
    };
    const small = try lim.of(a, try opencodeConfigCtx(std.testing.io, a, 8080, n));
    try std.testing.expectEqual(@as(i64, 65536), small.get("context").?.integer);
    const none = try lim.of(a, try opencodeConfigCtx(std.testing.io, a, 8080, null));
    try std.testing.expectEqual(@as(i64, 1048576), none.get("context").?.integer);
    var o: std.ArrayList(u8) = .empty;
    try o.appendSlice(a, "{\"a\":1");
    try appendMcpOff(a, &o, "{\"mcp\":{\"we\\\"ird\\\\\":{},\"ok\":{}}}");
    try o.append(a, '}');
    const mcp = (try std.json.parseFromSliceLeaky(std.json.Value, a, o.items, .{})).object.get("mcp").?.object;
    try std.testing.expect(mcp.get("we\"ird\\") != null and mcp.get("ok") != null);
    const tiny = try lim.of(a, try opencodeConfigCtx(std.testing.io, a, 8080, 4096));
    try std.testing.expectEqual(@as(i64, 4096), tiny.get("output").?.integer);
}

test "the opencode config is valid JSON with a zinc provider as the model" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try opencodeConfigCtx(std.testing.io, a, 8080, null);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, cfg, .{});
    try std.testing.expectEqualStrings("zinc/" ++ http.model_id, v.object.get("model").?.string);
    try std.testing.expect(v.object.get("provider").?.object.get("zinc") != null);
}

test "spawnDetached: child stderr lands in a readable log from byte one; bad exe says why" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // Windows: no /bin/sh
    if (os_mod.darwin) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    // a good child: its marker must be in the log, file mode readable
    const log1 = try std.fmt.allocPrint(a, "{s}/ok.log", .{root});
    const pid1 = try spawnDetached(io, a, &.{ "/bin/sh", "-c", "echo marker-out; echo marker-err >&2; exit 3" }, log1, null);
    var end1: ?ChildEnd = null;
    for (0..200) |_| {
        if (pollChild(pid1)) |e| {
            end1 = e;
            break;
        }
        std.Io.sleep(io, .fromMilliseconds(25), .awake) catch {};
    }
    switch (end1 orelse return error.ChildStillRunning) {
        .exited => |c| try std.testing.expectEqual(@as(u8, 3), c),
        else => return error.TestUnexpectedResult,
    }
    const got1 = try std.Io.Dir.cwd().readFileAlloc(io, log1, a, .limited(1 << 16));
    try std.testing.expect(std.mem.indexOf(u8, got1, "marker-err") != null);
    try std.testing.expect(std.mem.indexOf(u8, got1, "starting /bin/sh") != null);
    // readability is proven by the read above (the old 000 log failed here)
    try std.testing.expect(got1.len > 0);
    // a missing exe: 127, and the log names the exec failure (was: silent)
    const log2 = try std.fmt.allocPrint(a, "{s}/bad.log", .{root});
    const pid2 = try spawnDetached(io, a, &.{"/nonexistent/zn-serve"}, log2, null);
    var end2: ?ChildEnd = null;
    for (0..200) |_| {
        if (pollChild(pid2)) |e| {
            end2 = e;
            break;
        }
        std.Io.sleep(io, .fromMilliseconds(25), .awake) catch {};
    }
    switch (end2 orelse return error.ChildStillRunning) {
        .exited => |c| try std.testing.expectEqual(@as(u8, 127), c),
        else => return error.TestUnexpectedResult,
    }
    const got2 = try std.Io.Dir.cwd().readFileAlloc(io, log2, a, .limited(1 << 16));
    try std.testing.expect(std.mem.indexOf(u8, got2, "execvp /nonexistent/zn-serve failed") != null);
    try std.testing.expect(scopeBusFailure("Failed to connect to user scope bus via local transport: $DBUS_SESSION_BUS_ADDRESS and $XDG_RUNTIME_DIR not defined (consider using"));
    try std.testing.expect(!scopeBusFailure("zn serve: no tokenizer.json"));
}

test "spawnDetached: a log path that cannot be opened fails in the parent, before any child starts" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "logdir"); // a directory where the log file should be
    const bad = try std.fmt.allocPrint(a, "{s}/logdir", .{root});
    try std.testing.expectError(error.LogOpenFailed, spawnDetached(io, a, &.{ "/bin/sh", "-c", "true" }, bad, null));
    // and a log in a folder that is not there fails the same way, not as a child's silent 127
    const missing = try std.fmt.allocPrint(a, "{s}/no/such/serve.log", .{root});
    try std.testing.expectError(error.LogOpenFailed, spawnDetached(io, a, &.{"/bin/sh"}, missing, null));
}

test "pi gets --model zinc/<model> unless the user gave one; claude env is complete" {
    const t = std.testing;
    try t.expectEqualStrings(pi_model, piModelArgs(&.{})[1]);
    try t.expectEqual(@as(usize, 0), piModelArgs(&.{ "--model", "x/y" }).len);
    try t.expectEqual(@as(usize, 0), piModelArgs(&.{"--model=x/y"}).len);
    try t.expectEqual(@as(usize, 0), piModelArgs(&.{ "--provider", "zinc", "--model", "m" }).len);
    try t.expectEqual(@as(usize, 2), piModelArgs(&.{ "--", "--model" }).len);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try agentEnv(a, .claude, 8080, null);
    const want = [_][]const u8{ "ANTHROPIC_BASE_URL", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_MODEL", "ANTHROPIC_SMALL_FAST_MODEL", "ANTHROPIC_DEFAULT_HAIKU_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL", "ANTHROPIC_DEFAULT_OPUS_MODEL", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC" };
    try t.expectEqual(want.len, env.len);
    for (want, env) |w, kv| try t.expectEqualStrings(w, kv[0]);
    try t.expectEqualStrings("http://127.0.0.1:8080", env[0][1]);
    for (env[2..7]) |kv| try t.expectEqualStrings(zinc_model, kv[1]);
    try t.expectEqualStrings("1", env[7][1]);
    // the running server's context: its own size, at most 200K
    for ([_][2]usize{ .{ 40000, 40000 }, .{ 1 << 20, 200_000 } }) |c| {
        const e = try agentEnv(a, .claude, 8080, c[0]);
        try t.expectEqual(want.len + 1, e.len);
        try t.expectEqualStrings("CLAUDE_CODE_MAX_CONTEXT_TOKENS", e[8][0]);
        try t.expectEqual(c[1], try std.fmt.parseInt(usize, e[8][1], 10));
    }
}

test "start-if-dead decision, serve spawn argv and --serve-args split" {
    const t = std.testing;
    try t.expectEqual(ServerDecision.alive, decideStart(true));
    try t.expectEqual(ServerDecision.start, decideStart(false));
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plain = try serveSpawnArgv(a, "/x/zn", 9000, &.{ "--ctx", "32768" }, false);
    try t.expectEqualStrings("serve", plain[1]);
    try t.expectEqualStrings("9000", plain[3]);
    try t.expectEqualStrings("--ctx", plain[4]);
    const scoped = try serveSpawnArgv(a, "/x/zn", 9000, &.{}, true);
    try t.expectEqualStrings("systemd-run", scoped[0]);
    try t.expect(std.mem.indexOf(u8, try std.mem.join(a, " ", scoped), "MemoryMax=22G") != null);
    try t.expect(std.mem.indexOf(u8, try std.mem.join(a, " ", scoped), "MemorySwapMax=0") != null);
    const sp = splitServeArgs(&.{ "-p", "hi", "--serve-args", "--ctx", "9" });
    try t.expectEqual(@as(usize, 2), sp.rest.len);
    try t.expectEqual(@as(usize, 2), sp.serve.len);
    try t.expectEqual(@as(usize, 0), splitServeArgs(&.{"-p"}).serve.len);
    // dry-run with a mocked dead server: says it would start it, names the model
    var buf: [8192]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const rc = try runAgentAlive(t.io, a, .pi, 18080, false, &.{"--dry-run"}, &w, false);
    try t.expectEqual(@as(u8, 0), rc);
    const out = w.buffered();
    try t.expect(std.mem.indexOf(u8, out, "would start the server") != null);
    try t.expect(std.mem.indexOf(u8, out, "--model zinc/" ++ zinc_model) != null);
    try t.expect(std.mem.indexOf(u8, out, "serve.log") != null);
    var buf2: [8192]u8 = undefined;
    var w2 = std.Io.Writer.fixed(&buf2);
    _ = try runAgentAlive(t.io, a, .claude, 18080, false, &.{"--dry-run"}, &w2, true);
    try t.expect(std.mem.indexOf(u8, w2.buffered(), "would not start it") != null);
    try t.expect(std.mem.indexOf(u8, w2.buffered(), "ANTHROPIC_DEFAULT_OPUS_MODEL=qwen4-35b-a3b") != null);
}

test "a home with only .q4z keeps it: the spawned server logs there" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(io, ".q4z");
    const home = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const sp = try serveSpawn(io, a, home, 1, &.{});
    const want = if (win) "zinc/serve.log" else ".q4z/serve.log";
    try std.testing.expect(std.mem.endsWith(u8, sp.log_path, want));
}
