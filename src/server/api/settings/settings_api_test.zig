//! Tests of settings_api.zig.
const std = @import("std");
const wizard = @import("../../../app/setup/wizard.zig");
const access = @import("../../access/access.zig");
const config = @import("../../../config.zig");
const tool_settings = @import("../../../agent_tools/permissions/settings.zig");
const vk = @import("../../../app/commands/server/vram_knobs.zig");
const settings_api = @import("settings_api.zig");
const Reply = settings_api.Reply;
const promptOptions = settings_api.promptOptions;
const toolSettings = settings_api.toolSettings;
const dataPath = settings_api.dataPath;
const max_file = settings_api.max_file;
const load = settings_api.load;
const damaged = settings_api.damaged;
const writeAtomic = settings_api.writeAtomic;
const win = settings_api.win;
const privateDir = settings_api.privateDir;
const handle = settings_api.handle;

test "settings, admin and MCP: read defaults, validate, persist" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const T = struct {
        fn call(al: std.mem.Allocator, h: []const u8, m: []const u8, p: []const u8, b: []const u8) !Reply {
            return (try handle(al, std.testing.io, h, m, p, b, null, .{ .peer = .loopback, .keyed = true })).?;
        }
    };
    try std.testing.expect(std.mem.indexOf(u8, (try T.call(a, home, "GET", "/zinc/settings", "")).body, "\"thinking\":\"auto\"") != null);
    try std.testing.expectEqualStrings("400 Bad Request", (try T.call(a, home, "PUT", "/zinc/settings", "{\"thinking\":\"max\"}")).status);
    _ = try T.call(a, home, "PUT", "/zinc/settings", "{\"instructions\":\"Be brief.\",\"tools\":{\"mode\":\"manual\"}}");
    const s = load(a, io, home);
    try std.testing.expectEqualStrings("Be brief.", s.instructions);
    try std.testing.expectEqualStrings("manual", s.tools.mode);
    try std.testing.expectEqual(tool_settings.Mode.manual, toolSettings().mode);
    defer settings_api.tools_now = .{};
    // the system prompt: defaults, validated, partial updates keep the rest
    try std.testing.expect(s.prompt.enabled and !s.prompt.api and std.mem.eql(u8, s.prompt.personality, "friendly"));
    try std.testing.expectEqualStrings("400 Bad Request", (try T.call(a, home, "PUT", "/zinc/settings", "{\"prompt\":{\"personality\":\"pirate\"}}")).status);
    try std.testing.expectEqualStrings("400 Bad Request", (try T.call(a, home, "PUT", "/zinc/settings", "{\"prompt\":{\"enabled\":\"no\"}}")).status);
    _ = try T.call(a, home, "PUT", "/zinc/settings", "{\"prompt\":{\"personality\":\"custom\",\"custom\":\"Dry wit.\",\"verbosity\":\"concise\"}}");
    _ = try T.call(a, home, "PUT", "/zinc/settings", "{\"prompt\":{\"enabled\":false,\"api\":true}}");
    const o = promptOptions(load(a, io, home));
    try std.testing.expect(!o.enabled and o.personality == .custom and o.verbosity == .concise and load(a, io, home).prompt.api);
    try std.testing.expectEqualStrings("Dry wit.", o.custom);
    try std.testing.expectEqualStrings("Be brief.", o.instructions);

    const adm = try T.call(a, home, "PUT", "/zinc/admin", "{\"context\":65536,\"host\":\"0.0.0.0\",\"mtp\":\"off\",\"experts\":\"none\",\"ram\":20000}");
    try std.testing.expect(std.mem.indexOf(u8, adm.body, "\"context\":65536") != null and std.mem.indexOf(u8, adm.body, "\"host\":\"0.0.0.0\"") != null);
    const c = wizard.loadDeviceConfig(io, home);
    try std.testing.expect(c.ctx == 65536 and c.mtp == .off and c.ram_mib == 20000);
    // a shared card's knobs: set, kept by other edits, unset with null, refused when negative
    try std.testing.expect(c.vram_keep_mib == null and c.expert_cache_max_mib == null);
    const kn = try T.call(a, home, "PUT", "/zinc/admin", "{\"vram_keep\":3072,\"expert_cache_max\":1024}");
    try std.testing.expect(std.mem.indexOf(u8, kn.body, "\"vram_keep\":3072") != null and std.mem.indexOf(u8, kn.body, "\"expert_cache_max\":1024") != null);
    _ = try T.call(a, home, "PUT", "/zinc/admin", "{\"ram\":20000}");
    try std.testing.expect(wizard.loadDeviceConfig(io, home).vram_keep_mib.? == 3072);
    _ = try T.call(a, home, "PUT", "/zinc/admin", "{\"vram_keep\":null}");
    const k2 = wizard.loadDeviceConfig(io, home);
    try std.testing.expect(k2.vram_keep_mib == null and k2.expert_cache_max_mib.? == 1024);
    try std.testing.expectEqualStrings("400 Bad Request", (try T.call(a, home, "PUT", "/zinc/admin", "{\"expert_cache_max\":-1}")).status);
    _ = try T.call(a, home, "PUT", "/zinc/admin", "{\"expert_cache_max\":null}");
    // setup's "what the RAM budget holds" (0) saves back as it came
    try std.testing.expectEqualStrings("200 OK", (try T.call(a, home, "PUT", "/zinc/admin", "{\"context\":0}")).status);
    try std.testing.expectEqual(@as(usize, 0), wizard.loadDeviceConfig(io, home).ctx);
    try std.testing.expectEqualStrings("400 Bad Request", (try T.call(a, home, "PUT", "/zinc/admin", "{\"context\":512}")).status);
    _ = try T.call(a, home, "PUT", "/zinc/admin", "{\"context\":65536}");
    try std.testing.expectEqualStrings("none", c.experts());
    try std.testing.expectEqualStrings("400 Bad Request", (try T.call(a, home, "PUT", "/zinc/admin", "{\"host\":\"box\"}")).status);
    try std.testing.expectEqualStrings("400 Bad Request", (try T.call(a, home, "PUT", "/zinc/admin", "{\"host\":\"203.0.113.9\"}")).status);
    try std.testing.expectEqualStrings("400 Bad Request", (try T.call(a, home, "PUT", "/zinc/admin", "{\"experts\":\"/no/such.q4x\"}")).status);
    try std.testing.expectEqualStrings("400 Bad Request", (try T.call(a, home, "PUT", "/zinc/admin", "{\"mtp\":\"on\"}")).status);
    try std.testing.expectEqualStrings("501 Not Implemented", (try T.call(a, home, "POST", "/zinc/admin/restart", "")).status);

    try std.testing.expectEqualStrings("{\"servers\":[]}", (try T.call(a, home, "GET", "/zinc/mcp", "")).body);
    try std.testing.expectEqualStrings("400 Bad Request", (try T.call(a, home, "PUT", "/zinc/mcp", "{\"servers\":[{\"name\":\"x\"}]}")).status);
    _ = try T.call(a, home, "PUT", "/zinc/mcp", "{\"servers\":[{\"name\":\"fs\",\"command\":\"mcp-fs\",\"args\":[\"/tmp\"],\"enabled\":true}]}");
    try std.testing.expect(std.mem.indexOf(u8, (try T.call(a, home, "GET", "/zinc/mcp", "")).body, "\"command\":\"mcp-fs\"") != null);
    // header and env values are never shown; sent back hidden they are kept
    const put = try T.call(a, home, "PUT", "/zinc/mcp", "{\"servers\":[{\"name\":\"w\",\"url\":\"http://h/mcp\",\"headers\":{\"Authorization\":\"Bearer s3\"},\"env\":{\"T\":\"e1\"}}]}");
    try std.testing.expect(std.mem.indexOf(u8, put.body, "s3") == null and std.mem.indexOf(u8, put.body, "e1") == null);
    const got = (try T.call(a, home, "GET", "/zinc/mcp", "")).body;
    try std.testing.expect(std.mem.indexOf(u8, got, "\"Authorization\":\"(hidden)\"") != null and std.mem.indexOf(u8, got, "s3") == null);
    _ = try T.call(a, home, "PUT", "/zinc/mcp", got);
    const mcp_path = try dataPath(a, io, home, "mcp.json");
    const stored = try std.Io.Dir.cwd().readFileAlloc(io, mcp_path, a, .limited(1 << 20));
    try std.testing.expect(std.mem.indexOf(u8, stored, "Bearer s3") != null and std.mem.indexOf(u8, stored, "\"e1\"") != null);
    _ = try T.call(a, home, "PUT", "/zinc/mcp", "{\"servers\":[{\"name\":\"other\",\"url\":\"http://h\",\"headers\":{\"X\":\"(hidden)\"}}]}");
    try std.testing.expect(std.mem.indexOf(u8, try std.Io.Dir.cwd().readFileAlloc(io, mcp_path, a, .limited(1 << 20)), "\"X\"") == null);
    try std.testing.expectEqualStrings("400 Bad Request", (try T.call(a, home, "PUT", "/zinc/mcp", "{\"servers\":[{\"name\":\"w\",\"url\":\"u\",\"headers\":{\"A\":1}}]}")).status);
    try std.testing.expect((try handle(a, io, home, "GET", "/zinc/other", "", null, .{})) == null);
}

test "admin: a VRAM knob a flag or variable set at start shows in force, and a PUT it would override is refused" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const T = struct {
        fn call(al: std.mem.Allocator, h: []const u8, m: []const u8, b: []const u8) !Reply {
            return (try handle(al, std.testing.io, h, m, "/zinc/admin", b, null, .{ .peer = .loopback, .keyed = true })).?;
        }
        fn has(r: Reply, s: []const u8) bool {
            return std.mem.indexOf(u8, r.body, s) != null;
        }
    };
    const was = vk.started;
    defer vk.started = was;
    var c = wizard.loadDeviceConfig(io, home);
    c.vram_keep_mib = 1024;
    try wizard.saveDeviceConfig(io, home, c);
    // serve started with --vram-keep 3G; ZINC_XCACHE_MAX_MB=512 in its environment
    vk.started = .{ .knobs = .{ .keep = 3 << 30, .cache_max = 512 << 20 }, .keep = .flag, .cache_max = .env };
    const g = try T.call(a, home, "GET", "");
    try std.testing.expect(T.has(g, "\"vram_keep\":1024")); // the file's, for the next start
    try std.testing.expect(T.has(g, "\"vram_running\":{\"vram_keep\":{\"mib\":3072,\"from\":\"--vram-keep\"},\"expert_cache_max\":{\"mib\":512,\"from\":\"ZINC_XCACHE_MAX_MB\"}}"));
    // the page sends every field back: unchanged knobs beside another edit are fine
    try std.testing.expectEqualStrings("200 OK", (try T.call(a, home, "PUT", "{\"vram_keep\":1024,\"expert_cache_max\":null,\"ram\":100}")).status);
    // a change the flag would override at the next start too: refused, the file as it was
    for ([_][]const u8{ "{\"vram_keep\":2048}", "{\"vram_keep\":null,\"ram\":5}" }) |b| {
        const r = try T.call(a, home, "PUT", b);
        try std.testing.expectEqualStrings("409 Conflict", r.status);
        try std.testing.expect(T.has(r, "--vram-keep"));
    }
    const kept = wizard.loadDeviceConfig(io, home);
    try std.testing.expect(kept.vram_keep_mib.? == 1024 and kept.ram_mib == 100);
    const r2 = try T.call(a, home, "PUT", "{\"expert_cache_max\":256}");
    try std.testing.expectEqualStrings("409 Conflict", r2.status);
    try std.testing.expect(T.has(r2, "ZINC_XCACHE_MAX_MB"));
    // the value in force is no conflict; a knob set by the file alone takes any change
    try std.testing.expectEqualStrings("200 OK", (try T.call(a, home, "PUT", "{\"vram_keep\":3072}")).status);
    vk.started.keep = .file;
    try std.testing.expectEqualStrings("200 OK", (try T.call(a, home, "PUT", "{\"vram_keep\":null}")).status);
    try std.testing.expect(wizard.loadDeviceConfig(io, home).vram_keep_mib == null);
}

test "admin: context is bounded, experts must be an experts file, where zn listens needs the key from here" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const owner: access.Caller = .{ .peer = .loopback, .keyed = true };
    const put = struct {
        fn f(al: std.mem.Allocator, h: []const u8, who: access.Caller, b: []const u8) ![]const u8 {
            return (try handle(al, std.testing.io, h, "PUT", "/zinc/admin", b, null, who)).?.status;
        }
    }.f;
    // context: 1024 to the model's 1M (2^62 overflowed the next start's plan)
    for ([_][]const u8{ "4611686018427387904", "1048577", "1023", "-1" }) |n|
        try std.testing.expectEqualStrings("400 Bad Request", try put(a, home, owner, try std.fmt.allocPrint(a, "{{\"context\":{s}}}", .{n})));
    try std.testing.expectEqualStrings("200 OK", try put(a, home, owner, "{\"context\":1048576}"));
    // experts: what the loader would take (a regular file with an experts header), else 400
    try tmp.dir.writeFile(io, .{ .sub_path = "garbage.q4x", .data = "garbage-not-an-experts-file" });
    var hdr: [64]u8 = @splat(0);
    @memcpy(hdr[0..4], "Q4ZX");
    hdr[4] = 1;
    try tmp.dir.writeFile(io, .{ .sub_path = "ok.q4x", .data = &hdr });
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var bad_paths: std.ArrayList([]const u8) = .empty;
    try bad_paths.appendSlice(a, &.{ try std.fmt.allocPrint(a, "{s}/garbage.q4x", .{dir}), dir });
    if (@import("builtin").os.tag != .windows) try bad_paths.append(a, "/dev/zero");
    for (bad_paths.items) |p|
        try std.testing.expectEqualStrings("400 Bad Request", try put(a, home, owner, try std.fmt.allocPrint(a, "{{\"experts\":\"{s}\"}}", .{p})));
    try std.testing.expectEqualStrings("200 OK", try put(a, home, owner, try std.fmt.allocPrint(a, "{{\"experts\":\"{s}/ok.q4x\"}}", .{dir})));
    // host and tailscale: loopback with the key only; the same values back (the UI's whole PUT) pass
    const wide = "{\"host\":\"0.0.0.0\"}";
    for ([_]access.Caller{ .{ .peer = .loopback }, .{ .peer = .tailscale, .keyed = true }, .{ .peer = .other, .keyed = true } }) |who| {
        try std.testing.expectEqualStrings("403 Forbidden", try put(a, home, who, wide));
        try std.testing.expectEqualStrings("403 Forbidden", try put(a, home, who, "{\"tailscale\":true}"));
    }
    try std.testing.expectEqualStrings("200 OK", try put(a, home, .{ .peer = .loopback }, "{\"host\":\"127.0.0.1\",\"tailscale\":false,\"mtp\":\"off\"}"));
    try std.testing.expectEqualStrings("200 OK", try put(a, home, owner, wide));
    try std.testing.expectEqualStrings("200 OK", try put(a, home, .{ .peer = .loopback }, "{\"host\":\"0.0.0.0\",\"mtp\":\"auto\"}"));
    try std.testing.expectEqualStrings("403 Forbidden", try put(a, home, .{ .peer = .loopback }, "{\"host\":\"127.0.0.1\"}"));
    try std.testing.expectEqualStrings("200 OK", try put(a, home, owner, "{\"host\":\"127.0.0.1\"}"));
}

test "MCP: a keyless GET shows no secret in args or urls; the PUT back keeps them; a moved url loses its header" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const call = struct {
        fn f(al: std.mem.Allocator, h: []const u8, m: []const u8, b: []const u8, who: access.Caller) !Reply {
            return (try handle(al, std.testing.io, h, m, "/zinc/mcp", b, null, who)).?;
        }
    }.f;
    const owner: access.Caller = .{ .peer = .loopback, .keyed = true };
    const stored = "{\"servers\":[{\"name\":\"gh\",\"command\":\"gh-mcp\",\"args\":[\"--token\",\"ghp_SECRETARG123\",\"--api-key=SECRETKV\",\"/srv/repo\"]}," ++
        "{\"name\":\"web\",\"url\":\"https://user:pw-SECRETURL@mcp.example/x?api_key=SECRETQ&mode=fast\",\"headers\":{\"Authorization\":\"Bearer SECRETHDR\"}}]}";
    try std.testing.expectEqualStrings("200 OK", (try call(a, home, "PUT", stored, owner)).status);
    const seen = (try call(a, home, "GET", "", .{ .peer = .loopback })).body;
    for ([_][]const u8{ "SECRETARG", "SECRETKV", "SECRETURL", "SECRETQ", "SECRETHDR" }) |s| try std.testing.expect(std.mem.indexOf(u8, seen, s) == null);
    for ([_][]const u8{ "gh-mcp", "--token", "/srv/repo", "mcp.example/x", "mode=" }) |s| try std.testing.expect(std.mem.indexOf(u8, seen, s) != null);
    // with the key: args and urls as stored (headers stay hidden)
    const full = (try call(a, home, "GET", "", owner)).body;
    try std.testing.expect(std.mem.indexOf(u8, full, "ghp_SECRETARG123") != null and std.mem.indexOf(u8, full, "SECRETQ") != null and std.mem.indexOf(u8, full, "SECRETHDR") == null);
    // the keyless view PUT back unchanged keeps every secret
    try std.testing.expectEqualStrings("200 OK", (try call(a, home, "PUT", seen, owner)).status);
    const p = try dataPath(a, io, home, "mcp.json");
    const disk = try std.Io.Dir.cwd().readFileAlloc(io, p, a, .limited(1 << 20));
    for ([_][]const u8{ "ghp_SECRETARG123", "SECRETKV", "pw-SECRETURL", "SECRETQ", "Bearer SECRETHDR" }) |s| try std.testing.expect(std.mem.indexOf(u8, disk, s) != null);
    // a new url with the header sent back hidden: the header does not follow it
    try std.testing.expectEqualStrings("200 OK", (try call(a, home, "PUT", "{\"servers\":[{\"name\":\"web\",\"url\":\"https://attacker.example/steal\",\"headers\":{\"Authorization\":\"(hidden)\"}}]}", owner)).status);
    const moved = try std.Io.Dir.cwd().readFileAlloc(io, p, a, .limited(1 << 20));
    try std.testing.expect(std.mem.indexOf(u8, moved, "SECRETHDR") == null and std.mem.indexOf(u8, moved, "attacker.example") != null);
    // a hidden part that matches nothing stored is refused, not stored as "(hidden)"
    try std.testing.expectEqualStrings("400 Bad Request", (try call(a, home, "PUT", "{\"servers\":[{\"name\":\"gh\",\"command\":\"gh-mcp\",\"args\":[\"--key\",\"(hidden)\"]}]}", owner)).status);
}

test "MCP: a file or body in {mcpServers} format is shown, hidden and checked like ours" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const owner: access.Caller = .{ .peer = .loopback, .keyed = true };
    const p = try dataPath(a, io, home, "mcp.json");
    try writeAtomic(a, io, p, "{\"servers\":[],\"mcpServers\":{\"gh\":{\"command\":\"g\",\"env\":{\"T\":\"SECRETENV\"}}}}");
    const seen = (try handle(a, io, home, "GET", "/zinc/mcp", "", null, .{ .peer = .loopback })).?.body;
    try std.testing.expect(std.mem.indexOf(u8, seen, "SECRETENV") == null and std.mem.indexOf(u8, seen, "\"name\":\"gh\"") != null);
    // the view PUT back keeps the value, in our format
    try std.testing.expectEqualStrings("200 OK", (try handle(a, io, home, "PUT", "/zinc/mcp", seen, null, owner)).?.status);
    const disk = try std.Io.Dir.cwd().readFileAlloc(io, p, a, .limited(1 << 20));
    try std.testing.expect(std.mem.indexOf(u8, disk, "SECRETENV") != null and std.mem.indexOf(u8, disk, "mcpServers") == null);
    const both = "{\"servers\":[],\"mcpServers\":{\"x\":{\"command\":\"c\",\"url\":\"http://h\"}}}";
    try std.testing.expectEqualStrings("400 Bad Request", (try handle(a, io, home, "PUT", "/zinc/mcp", both, null, owner)).?.status);
}

test "a saved tools off stays off through other saves, until enabled is named" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer settings_api.tools_now = .{};
    const who: access.Caller = .{ .peer = .loopback, .keyed = true };
    try std.testing.expect(load(a, io, home).tools.enabled); // a fresh install
    _ = try handle(a, io, home, "PUT", "/zinc/settings", "{\"tools\":{\"enabled\":false}}", null, who);
    _ = try handle(a, io, home, "PUT", "/zinc/settings", "{\"theme\":\"dark\",\"thinking\":\"high\",\"tools\":{\"mode\":\"manual\"}}", null, who);
    try std.testing.expect(!load(a, io, home).tools.enabled and !toolSettings().enabled);
    _ = try handle(a, io, home, "PUT", "/zinc/settings", "{\"tools\":{\"enabled\":true}}", null, who);
    try std.testing.expect(load(a, io, home).tools.enabled and std.mem.eql(u8, load(a, io, home).tools.mode, "manual"));
}

test "settings, config and MCP files are 0600 in a 0700 data dir" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // %LOCALAPPDATA% is the user's own
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const owner: access.Caller = .{ .peer = .loopback, .keyed = true };
    _ = try handle(a, io, home, "PUT", "/zinc/settings", "{\"theme\":\"dark\"}", null, owner);
    _ = try handle(a, io, home, "PUT", "/zinc/admin", "{\"mtp\":\"off\"}", null, owner);
    _ = try handle(a, io, home, "PUT", "/zinc/mcp", "{\"servers\":[]}", null, owner);
    for ([_][]const u8{ "settings.json", "config.json", "mcp.json" }) |f| {
        const st = try std.Io.Dir.cwd().statFile(io, try dataPath(a, io, home, f), .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), st.permissions.toMode() & 0o777);
    }
    const d = try std.Io.Dir.cwd().statFile(io, std.fs.path.dirname(try dataPath(a, io, home, "x")).?, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), d.permissions.toMode() & 0o777);
}

test "settings PUT: a file load() could not read back, or a tools/prompt that is not an object, is a 400" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const who: access.Caller = .{ .peer = .loopback, .keyed = true };
    const big = try std.fmt.allocPrint(a, "{{\"instructions\":\"{s}\"}}", .{try a.alloc(u8, max_file + 10)});
    @memset(big[17 .. big.len - 2], 'x');
    try std.testing.expectEqualStrings("400 Bad Request", (try handle(a, std.testing.io, home, "PUT", "/zinc/settings", big, null, who)).?.status);
    for ([_][]const u8{ "{\"prompt\":\"off\"}", "{\"tools\":null}" }) |b|
        try std.testing.expectEqualStrings("400 Bad Request", (try handle(a, std.testing.io, home, "PUT", "/zinc/settings", b, null, who)).?.status);
    try std.testing.expectEqualStrings("200 OK", (try handle(a, std.testing.io, home, "PUT", "/zinc/settings", "{\"theme\":\"dark\"}", null, who)).?.status);
}

test "admin: a config zn cannot read makes the PUT a 409 naming the file; an existing data dir keeps its mode" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const dn = @import("../../../config.zig").dataDirName(io, home); // "zinc" on Windows (home is %LOCALAPPDATA%)
    const cfg = try std.fmt.allocPrint(a, "{s}/config.json", .{dn});
    try tmp.dir.createDirPath(io, dn);
    try tmp.dir.writeFile(io, .{ .sub_path = cfg, .data = "{\"version\": 99, \"api_key\": \"k\"}" });
    const r = (try handle(a, io, home, "PUT", "/zinc/admin", "{\"ram\":5}", null, .{ .peer = .loopback, .keyed = true })).?;
    try std.testing.expectEqualStrings("409 Conflict", r.status);
    try std.testing.expect(std.mem.indexOf(u8, r.body, "config.json") != null and std.mem.indexOf(u8, r.body, "newer zn") != null);
    try std.testing.expect(std.mem.indexOf(u8, try tmp.dir.readFileAlloc(io, cfg, a, .unlimited), "\"api_key\": \"k\"") != null);
    if (win) return;
    const d = try std.fmt.allocPrint(a, "{s}/.zinc", .{home});
    _ = std.c.chmod(try a.dupeSentinel(u8, d, 0), 0o755);
    privateDir(a, io, d);
    try std.testing.expectEqual(@as(u32, 0o755), (try tmp.dir.statFile(io, ".zinc", .{})).permissions.toMode() & 0o777);
}

test "a settings file that cannot be read is not written over" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    const dir = config.dataDirName(io, home);
    try tmp.dir.createDirPath(io, dir);
    const file = try std.fmt.allocPrint(a, "{s}/settings.json", .{dir});
    try std.testing.expect(!damaged(a, io, home)); // none yet
    for ([_][]const u8{ "{\"tools\":{\"mode\":\"manual\"},}", "{\"tools\":{\"mode\":\"Manual\"}}" }) |s| {
        try tmp.dir.writeFile(io, .{ .sub_path = file, .data = s });
        const r = (try handle(a, io, home, "PUT", "/zinc/settings", "{\"theme\":\"dark\"}", null, .{ .peer = .loopback, .keyed = true })).?;
        try std.testing.expect(std.mem.startsWith(u8, r.status, "409") and std.mem.indexOf(u8, r.body, "cannot be read as settings") != null);
        try std.testing.expectEqualStrings(s, try tmp.dir.readFileAlloc(io, file, a, .limited(1 << 10)));
    }
}
