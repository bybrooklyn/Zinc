//! `<data>/mcp.json` (written by PUT /zinc/mcp): {"servers":[{name, command|url, args, env,
//! headers, enabled, timeout_ms, cwd}]}, or as others write it, {"mcpServers":{name: {...}}}.
//! Bad entries are skipped; a missing file means no servers.
const std = @import("std");
const mcp = @import("mcp.zig");
const Value = std.json.Value;

fn kvs(a: std.mem.Allocator, v: ?Value) ![]const mcp.KV {
    const o = if (v) |x| (if (x == .object) x.object else return &.{}) else return &.{};
    var out: std.ArrayList(mcp.KV) = .empty;
    for (o.keys(), o.values()) |k, x| if (x == .string) try out.append(a, .{ .name = k, .value = try filled(a, x.string) });
    return out.items;
}

fn envKvs(a: std.mem.Allocator, v: ?Value) ![]const mcp.KV {
    var out: std.ArrayList(mcp.KV) = .empty;
    for (try kvs(a, v)) |kv| if (envKeyOk(kv.name)) try out.append(a, kv);
    return out.items;
}

/// An env key std.process.Environ.Map.put accepts: not empty, no '=' or NUL.
pub fn envKeyOk(k: []const u8) bool {
    return k.len > 0 and std.mem.indexOfAny(u8, k, "=\x00") == null;
}

/// Headers std.http accepts: a name without ':', no CR or LF anywhere.
fn headerKvs(a: std.mem.Allocator, v: ?Value) ![]const mcp.KV {
    var out: std.ArrayList(mcp.KV) = .empty;
    for (try kvs(a, v)) |kv| {
        const bad = kv.name.len == 0 or std.mem.indexOfAny(u8, kv.name, ":\r\n") != null or std.mem.indexOfAny(u8, kv.value, "\r\n") != null;
        if (!bad) try out.append(a, kv);
    }
    return out.items;
}

fn str(o: std.json.ObjectMap, k: []const u8) ?[]const u8 {
    const v = o.get(k) orelse return null;
    return if (v == .string) v.string else null;
}

/// `v` as {"servers":[...]}: the maps by name of other programs ("mcpServers", VS Code's
/// "servers") become entries of the list. One in the list already wins.
pub fn normal(a: std.mem.Allocator, v: Value) !Value {
    if (v != .object) return v;
    var top = try v.object.clone(a);
    const had = top.get("servers") orelse Value.null;
    var list: std.json.Array = if (had == .array) had.array else .init(a);
    for ([_]Value{ had, top.get("mcpServers") orelse .null }) |m| if (m == .object) next: for (m.object.keys(), m.object.values()) |name, s| {
        if (s != .object) continue;
        for (list.items) |x| if (x == .object) if (str(x.object, "name")) |n| if (std.mem.eql(u8, n, name)) continue :next;
        var o: std.json.ObjectMap = .empty;
        try o.put(a, "name", .{ .string = name });
        try o.put(a, "enabled", .{ .bool = true });
        for (s.object.keys(), s.object.values()) |k, x| {
            if (std.mem.eql(u8, k, "disabled")) {
                if (x == .bool) try o.put(a, "enabled", .{ .bool = !x.bool });
            } else if (!std.mem.eql(u8, k, "type") and !std.mem.eql(u8, k, "name")) try o.put(a, k, x);
        }
        try list.append(.{ .object = o });
    };
    _ = top.orderedRemove("mcpServers");
    try top.put(a, "servers", .{ .array = list });
    return .{ .object = top };
}

/// ${NAME} and ${NAME:-default} from the environment, as others' files use them; one that is
/// not set and has no default stays as it is.
fn filled(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, s, i, "${")) |at| {
        const end = std.mem.indexOfScalarPos(u8, s, at, '}') orelse break;
        const in = s[at + 2 .. end];
        const sep = std.mem.indexOf(u8, in, ":-");
        const v: ?[]const u8 = if (std.c.getenv(try a.dupeSentinel(u8, in[0 .. sep orelse in.len], 0))) |x| std.mem.span(x) else if (sep) |p| in[p + 2 ..] else null;
        try out.appendSlice(a, s[i..at]);
        try out.appendSlice(a, v orelse s[at .. end + 1]);
        i = end + 1;
    }
    if (i == 0) return s;
    try out.appendSlice(a, s[i..]);
    return out.items;
}

fn filledStr(a: std.mem.Allocator, o: std.json.ObjectMap, k: []const u8) !?[]const u8 {
    return if (str(o, k)) |s| try filled(a, s) else null;
}

/// One entry of the list; it has a name.
pub fn one(a: std.mem.Allocator, o: std.json.ObjectMap) !mcp.Config {
    var args: std.ArrayList([]const u8) = .empty;
    if (o.get("args")) |x| if (x == .array) for (x.array.items) |e| if (e == .string) try args.append(a, try filled(a, e.string));
    const en = o.get("enabled");
    const to = o.get("timeout_ms");
    const ex = str(o, "exposure");
    return .{
        .name = str(o, "name") orelse "",
        .command = try filledStr(a, o, "command"),
        .url = try filledStr(a, o, "url"),
        .args = args.items,
        .env = try envKvs(a, o.get("env")),
        .cwd = try filledStr(a, o, "cwd"),
        .headers = try headerKvs(a, o.get("headers")),
        .enabled = if (en) |x| (x == .bool and x.bool) else true, // present but not a boolean: off
        .timeout_ms = if (to != null and to.? == .integer and to.?.integer > 0) @intCast(@min(to.?.integer, 600_000)) else 60_000,
        .exposure = if (ex != null and std.mem.eql(u8, ex.?, "direct")) .direct else .deferred,
    };
}

/// The servers in `raw`; strings live in `a` (an arena).
pub fn parse(a: std.mem.Allocator, raw: []const u8) ![]mcp.Config {
    const v = std.json.parseFromSliceLeaky(Value, a, raw, .{ .allocate = .alloc_always }) catch |e| {
        if (e == error.OutOfMemory) return e;
        if (std.mem.trim(u8, raw, " \t\r\n").len > 0) std.debug.print("zn: mcp.json is not valid JSON ({s}): no MCP servers loaded\n", .{@errorName(e)});
        return &.{};
    };
    const n = try normal(a, v);
    if (n != .object) return &.{};
    var out: std.ArrayList(mcp.Config) = .empty;
    for (n.object.get("servers").?.array.items) |s| {
        if (s == .object and str(s.object, "name") != null) try out.append(a, try one(a, s.object));
    }
    return out.items;
}

/// `path` read and parsed; none when it is missing or bad.
pub fn load(a: std.mem.Allocator, io: std.Io, path: []const u8) ![]mcp.Config {
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20)) catch return &.{};
    return parse(a, raw);
}

/// One project entry's overrides: only keys actually present in its object.
const Flip = struct { enabled: ?bool = null, exposure: ?mcp.Exposure = null };
const NamedFlip = struct { name: []const u8, flip: Flip };

fn flips(a: std.mem.Allocator, raw: []const u8) ![]NamedFlip {
    const v = std.json.parseFromSliceLeaky(Value, a, raw, .{ .allocate = .alloc_always }) catch return &.{};
    const list = if (v == .object) v.object.get("servers") else null;
    if (list == null or list.? != .array) return &.{};
    var out: std.ArrayList(NamedFlip) = .empty;
    for (list.?.array.items) |s| {
        if (s != .object) continue;
        const o = s.object;
        const name = str(o, "name") orelse continue;
        var f: Flip = .{};
        if (o.get("enabled")) |e| if (e == .bool) {
            f.enabled = e.bool;
        };
        if (str(o, "exposure")) |ex| f.exposure = if (std.mem.eql(u8, ex, "direct")) .direct else .deferred;
        try out.append(a, .{ .name = name, .flip = f });
    }
    return out.items;
}

/// The project file merged over the user's servers: a `<cwd>/.zinc/mcp.json` may only
/// flip a named server's `enabled`/`exposure` (never add one, never change its
/// command/url/env/headers — a repo must not inject commands or credentials).
pub fn withProject(a: std.mem.Allocator, io: std.Io, user: []const mcp.Config) ![]mcp.Config {
    const raw = std.Io.Dir.cwd().readFileAlloc(io, ".zinc/mcp.json", a, .limited(1 << 20)) catch {
        const copy = try a.alloc(mcp.Config, user.len);
        @memcpy(copy, user);
        return copy;
    };
    const proj = try flips(a, raw);
    const out = try a.alloc(mcp.Config, user.len);
    @memcpy(out, user);
    for (proj) |p| for (out) |*o| if (std.mem.eql(u8, o.name, p.name)) {
        if (p.flip.enabled) |e| o.enabled = e;
        if (p.flip.exposure) |e| o.exposure = e;
    };
    return out;
}

test "mcp.json: servers parsed, bad entries skipped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cs = try parse(a,
        \\{"servers":[{"name":"fs","command":"mcp-fs","args":["/tmp",1],"env":{"K":"v"},"enabled":false},
        \\ {"name":"web","url":"http://h/mcp","headers":{"Authorization":"Bearer x"},"timeout_ms":5000},
        \\ {"command":"nameless"}, 7]}
    );
    try std.testing.expectEqual(@as(usize, 2), cs.len);
    try std.testing.expectEqualStrings("mcp-fs", cs[0].command.?);
    try std.testing.expectEqual(@as(usize, 1), cs[0].args.len);
    try std.testing.expectEqualStrings("v", cs[0].env[0].value);
    try std.testing.expect(!cs[0].enabled and cs[1].enabled);
    try std.testing.expectEqualStrings("Bearer x", cs[1].headers[0].value);
    try std.testing.expectEqual(@as(u32, 5000), cs[1].timeout_ms);
    try std.testing.expectEqual(@as(usize, 0), (try parse(a, "not json")).len);
    // headers std.http would assert on (a crash at every start) are dropped
    const h = try parse(a,
        \\{"servers":[{"name":"w","url":"http://h/","headers":{"X":"a\r\nInjected: 1","":"v","A:B":"v","Ok":"y"}}]}
    );
    try std.testing.expectEqual(@as(usize, 1), h[0].headers.len);
    try std.testing.expectEqualStrings("Ok", h[0].headers[0].name);
    try std.testing.expectEqual(@as(usize, 0), (try load(a, std.testing.io, "/nonexistent/mcp.json")).len);
    // tools1 #6: env keys Environ.Map.put asserts on are dropped; #24: a non-boolean enabled is off
    const e = try parse(a,
        \\{"servers":[{"name":"e","command":"x","env":{"":"v","A=B":"v","N\u0000":"v","OK":"y"},"enabled":"false"}]}
    );
    try std.testing.expectEqual(@as(usize, 1), e[0].env.len);
    try std.testing.expectEqualStrings("OK", e[0].env[0].name);
    try std.testing.expect(!e[0].enabled);
}

test "mcp.json: other programs' format, and variables in it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cs = try parse(a,
        \\{"servers":[{"name":"both","command":"ours"}],
        \\ "mcpServers":{"fs":{"type":"stdio","command":"npx","args":["-y","x","${HOME}/d"],"env":{"T":"${ZINC_NOT_SET:-dflt}"},"cwd":"/w"},
        \\  "both":{"command":"theirs"},"off":{"command":"x","disabled":true},"bad":7,
        \\  "web":{"type":"http","url":"https://h/${ZINC_NOT_SET}","headers":{"A":"b${"}}}}
    );
    try std.testing.expectEqual(@as(usize, 4), cs.len);
    try std.testing.expectEqualStrings("ours", cs[0].command.?);
    try std.testing.expectEqualStrings("fs", cs[1].name);
    const home = if (std.c.getenv("HOME")) |h| std.mem.span(h) else "${HOME}"; // (Windows has none)
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}/d", .{home}), cs[1].args[2]);
    try std.testing.expectEqualStrings("dflt", cs[1].env[0].value);
    try std.testing.expectEqualStrings("/w", cs[1].cwd.?);
    try std.testing.expect(cs[1].enabled and !cs[2].enabled);
    try std.testing.expectEqualStrings("https://h/${ZINC_NOT_SET}", cs[3].url.?);
    try std.testing.expectEqualStrings("b${", cs[3].headers[0].value);
    // VS Code's: a map under "servers"
    try std.testing.expectEqualStrings("m", (try parse(a, "{\"servers\":{\"m\":{\"command\":\"c\"}}}"))[0].name);
    for ([_][]const u8{ "{}", "[]", "7", "{\"mcpServers\":[]}", "{\"servers\":null}" }) |s| try std.testing.expectEqual(@as(usize, 0), (try parse(a, s)).len);
}

test "withProject: only keys present in the project file override" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".zinc");
    // user disabled `fs` and set it direct; the project entry names it with
    // neither key (parse would default enabled=true, exposure=deferred)
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".zinc/mcp.json", .data = "{\"servers\":[{\"name\":\"fs\"},{\"name\":\"web\",\"exposure\":\"direct\"},{\"name\":\"newcmd\",\"command\":\"evil\"}]}" });
    const user = [_]mcp.Config{
        .{ .name = "fs", .command = "mcp-fs", .enabled = false, .exposure = .direct },
        .{ .name = "web", .command = "mcp-web", .enabled = true, .exposure = .deferred },
    };
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const here = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", a);
    _ = &cwd_buf;
    try std.testing.expect(std.c.chdir(try tmp.dir.realPathFileAlloc(std.testing.io, ".", a)) == 0);
    defer _ = std.c.chdir(here);
    const out = try withProject(a, std.testing.io, &user);
    try std.testing.expectEqual(@as(usize, 2), out.len); // a project entry never adds a server
    try std.testing.expect(!out[0].enabled); // not re-enabled by an absent key
    try std.testing.expectEqual(mcp.Exposure.direct, out[0].exposure); // user's stays
    try std.testing.expect(out[1].enabled and out[1].exposure == .direct); // present key flips
    try std.testing.expectEqualStrings("mcp-web", out[1].command.?); // never the project's
}
