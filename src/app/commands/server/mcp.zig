//! `zn mcp`: the user's MCP servers in <data>/mcp.json (docs/29). `add` tries the server and
//! writes it down only when it works; `zn serve` reads the file when it starts.
const std = @import("std");
const config = @import("../../../config.zig");
const mcp = @import("../../../agent_tools/mcp/mcp.zig");
const running = @import("running.zig");
const settings_api = @import("../../../server/api/settings/settings_api.zig");
const text_mod = @import("../../terminal_chat/screen/text.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
pub const Obj = std.json.ObjectMap;

const usage =
    \\usage: zn mcp list                                  each server, whether it starts, its tools
    \\       zn mcp add NAME [--env K=V] COMMAND [ARGS]   a server that runs here
    \\       zn mcp add NAME https://... [--header K=V]   a server on the web
    \\       zn mcp remove NAME
    \\
;

const examples =
    \\Two that work as they stand:
    \\  zn mcp add files npx -y @modelcontextprotocol/server-filesystem ~/Documents
    \\  zn mcp add deepwiki https://mcp.deepwiki.com/mcp
    \\One that wants a token: --env GITHUB_TOKEN=... before the command, or for an address
    \\--header "Authorization: Bearer ..."
    \\
;

pub const later = "The server that is running takes this up when it starts again: zn stop, then zn serve or zinc.";

pub fn run(io: std.Io, a: Allocator, args: []const []const u8, out: *std.Io.Writer) !u8 {
    // names, commands and what a server says are the user's: not for a telemetry report
    var b: [1024]u8 = undefined;
    var un = @import("../checks/telemetry.zig").Unmirrored.init(out, &b);
    return runIn(io, a, args, &un.w, config.homeDir());
}

pub fn runIn(io: std.Io, a: Allocator, args: []const []const u8, out: *std.Io.Writer, home: []const u8) !u8 {
    defer out.flush() catch {};
    const bad = @backingInt(config.ExitCode.usage);
    const path = try file(a, io, home);
    const what = if (args.len > 0) args[0] else "";
    if (eql(what, "list") or eql(what, "ls")) return list(io, a, path, out);
    if (eql(what, "add") and args.len == 1) {
        try out.writeAll(usage ++ examples);
        return 0;
    }
    const said = if (eql(what, "add")) blk: {
        const o = switch (try parse(a, args[1..])) {
            .server => |o| o,
            .wrong => |w| {
                try out.print("zn mcp add: {s}\n{s}", .{ w, usage });
                return bad;
            },
        };
        try out.print("Trying {s}\n", .{try shown(a, try hidden(a, o))});
        try out.flush();
        break :blk try add(a, io, path, o);
    } else if ((eql(what, "remove") or eql(what, "rm")) and args.len == 2) try remove(a, io, path, args[1]) else {
        try out.writeAll(usage);
        return if (eql(what, "--help") or eql(what, "-h")) 0 else bad;
    };
    try out.print("{f}\n", .{text_mod.safe(said.text)});
    if (said.ok and running.probe(a, running.target(io, a, home).port) != null) try out.writeAll(later ++ "\n");
    return if (said.ok) 0 else 1;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

pub fn file(a: Allocator, io: std.Io, home: []const u8) ![]const u8 {
    return std.fs.path.join(a, &.{ home, config.dataDirName(io, home), "mcp.json" });
}

fn str(o: Obj, k: []const u8) ?[]const u8 {
    const v = o.get(k) orelse return null;
    return if (v == .string) v.string else null;
}

fn isUrl(s: []const u8) bool {
    return std.mem.startsWith(u8, s, "https://") or std.mem.startsWith(u8, s, "http://");
}

const Parsed = union(enum) { server: Obj, wrong: []const u8 };

/// NAME and COMMAND [ARGS] or an address, as mcp.json has them. Options stand before the
/// command: after it all is the command's own. `claude mcp add` lines work too.
fn parse(a: Allocator, args: []const []const u8) !Parsed {
    var o: Obj = .empty;
    var env: Obj = .empty;
    var headers: Obj = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const x = args[i];
        const is_env = eql(x, "--env") or eql(x, "-e");
        const is_header = eql(x, "--header") or eql(x, "-H");
        const passed = for ([_][]const u8{ "--transport", "-t", "--scope", "-s" }) |f| {
            if (eql(x, f)) break true; // claude's: the address says the first, and there is one list
        } else false;
        if (is_env or is_header or passed) {
            i += 1;
            if (i == args.len) return .{ .wrong = try std.fmt.allocPrint(a, "{s} needs a value", .{x}) };
            if (passed) continue;
            const kv = args[i];
            const at = std.mem.indexOfAny(u8, kv, if (is_env) "=" else "=:") orelse 0;
            if (at == 0) return .{ .wrong = try std.fmt.allocPrint(a, "{s} takes NAME=VALUE", .{x}) };
            try (if (is_env) &env else &headers).put(a, std.mem.trim(u8, kv[0..at], " "), .{ .string = if (is_env) kv[at + 1 ..] else std.mem.trim(u8, kv[at + 1 ..], " ") });
        } else if (eql(x, "--")) {
            continue;
        } else if (x.len > 0 and x[0] == '-') {
            return .{ .wrong = try std.fmt.allocPrint(a, "there is no option {s}", .{x}) };
        } else if (o.get("name") == null) {
            try o.put(a, "name", .{ .string = x });
        } else if (o.get("url") != null) {
            return .{ .wrong = "an address takes no arguments" };
        } else if (isUrl(x)) {
            try o.put(a, "url", .{ .string = x });
        } else {
            try o.put(a, "command", .{ .string = x });
            var rest: std.json.Array = .init(a);
            for (args[i + 1 ..]) |r| try rest.append(.{ .string = r });
            if (rest.items.len > 0) try o.put(a, "args", .{ .array = rest });
            break;
        }
    }
    if (o.get("name") == null or o.count() < 2) return .{ .wrong = "it takes a name, and a command or an address" };
    if (o.get("url") != null and env.count() > 0) return .{ .wrong = "--env is for a command; an address takes --header" };
    if (o.get("url") == null and headers.count() > 0) return .{ .wrong = "--header is for an address; a command takes --env" };
    if (env.count() > 0) try o.put(a, "env", .{ .object = env });
    if (headers.count() > 0) try o.put(a, "headers", .{ .object = headers });
    return .{ .server = o };
}

pub const Said = struct { ok: bool, text: []const u8 };

fn no(a: Allocator, comptime fmt: []const u8, args: anytype) !Said {
    return .{ .ok = false, .text = try std.fmt.allocPrint(a, fmt, args) };
}

/// The servers in `path`; null: the file is there, but is no JSON.
pub fn servers(a: Allocator, io: std.Io, path: []const u8) !?Obj {
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20)) catch |e| if (e == error.FileNotFound) "{}" else return e;
    const v = std.json.parseFromSliceLeaky(Value, a, if (std.mem.trim(u8, raw, " \t\r\n").len == 0) "{}" else raw, .{}) catch return null;
    const n = try mcp.config.normal(a, v);
    return if (n == .object) n.object else null;
}

fn find(root: Obj, name: []const u8) ?usize {
    for (root.get("servers").?.array.items, 0..) |s, i| if (s == .object) if (str(s.object, "name")) |n| if (eql(n, name)) return i;
    return null;
}

fn save(a: Allocator, io: std.Io, path: []const u8, root: Obj) !void {
    try settings_api.writeAtomic(a, io, path, try std.json.Stringify.valueAlloc(a, Value{ .object = root }, .{ .whitespace = .indent_2 }));
}

/// Try the server `o` ({name, command or url, ...}); when it works it goes into `path`.
pub fn add(a: Allocator, io: std.Io, path: []const u8, o: Obj) !Said {
    const name = str(o, "name") orelse "";
    if (!mcp.manager.validName(name)) return no(a, "\"{s}\" cannot be a server's name: use letters, digits, - and _.", .{name});
    var root = try servers(a, io, path) orelse return no(a, "{s} is not valid JSON: mend it first.", .{path});
    if (find(root, name) != null) return no(a, "There is a server {s} already. To change it: zn mcp remove {s}, then add it again.", .{ name, name });
    const t = try attempt(a, io, try mcp.config.one(a, o), 90_000);
    if (t.wrong.len > 0) return no(a, "Not added: {s}.{s}", .{ t.wrong, try indented(a, t.said) });
    var l = root.get("servers").?.array;
    var put = o;
    if (o.get("enabled") == null) try put.put(a, "enabled", .{ .bool = true }); // the web UI's switch reads it
    try l.append(.{ .object = put });
    try root.put(a, "servers", .{ .array = l });
    try save(a, io, path, root);
    return .{ .ok = true, .text = try std.fmt.allocPrint(a, "Added {s}, {s}", .{ name, try toolLine(a, t.tools, 12) }) };
}

fn remove(a: Allocator, io: std.Io, path: []const u8, name: []const u8) !Said {
    var root = try servers(a, io, path) orelse return no(a, "{s} is not valid JSON: mend it first.", .{path});
    const i = find(root, name) orelse return no(a, "There is no server {s}. zn mcp list shows them.", .{name});
    var l = root.get("servers").?.array;
    _ = l.orderedRemove(i);
    try root.put(a, "servers", .{ .array = l });
    try save(a, io, path, root);
    return .{ .ok = true, .text = try std.fmt.allocPrint(a, "Removed {s}.", .{name}) };
}

fn list(io: std.Io, a: Allocator, path: []const u8, out: *std.Io.Writer) !u8 {
    const root = try servers(a, io, path) orelse {
        try out.print("{s} is not valid JSON: no server is used.\n", .{path});
        return 1;
    };
    const l = root.get("servers").?.array.items;
    if (l.len == 0) try out.writeAll("No MCP servers yet.\n" ++ examples);
    for (l) |s| if (s == .object) {
        const cfg = try mcp.config.one(a, s.object);
        const t: Tried = if (cfg.enabled) try attempt(a, io, cfg, 30_000) else .{ .wrong = "off" };
        const state = if (t.wrong.len > 0) try std.mem.concat(a, u8, &.{ t.wrong, try indented(a, t.said) }) else try toolLine(a, t.tools, 12);
        try out.print("{f}\n", .{text_mod.safe(try std.fmt.allocPrint(a, "{s}: {s}\n  {s}", .{ cfg.name, state, try shown(a, try hidden(a, s.object)) }))});
        try out.flush();
    };
    return 0;
}

/// "26 tools: a, b, c and 23 more".
pub fn toolLine(a: Allocator, tools: []const []const u8, max: usize) ![]const u8 {
    var s: std.ArrayList(u8) = .empty;
    try s.print(a, "{d} tool{s}", .{ tools.len, if (tools.len == 1) "" else "s" });
    const n = if (tools.len <= max + 1) tools.len else max;
    for (tools[0..n], 0..) |t, i| try s.print(a, "{s}{s}", .{ if (i == 0) ": " else ", ", t });
    if (n < tools.len) try s.print(a, " and {d} more", .{tools.len - n});
    return s.items;
}

/// The values that may be secrets, not shown.
fn hidden(a: Allocator, o: Obj) !Obj {
    var c = try o.clone(a);
    for ([_][]const u8{ "env", "headers" }) |k| if (o.get(k)) |m| if (m == .object) {
        var h: Obj = .empty;
        for (m.object.keys()) |n| try h.put(a, n, .{ .string = "..." });
        try c.put(a, k, .{ .object = h });
    };
    return c;
}

/// What a server runs or calls, all of it, as one would type it.
pub fn shown(a: Allocator, o: Obj) ![]const u8 {
    var s: std.ArrayList(u8) = .empty;
    if (o.get("env")) |m| if (m == .object) for (m.object.keys(), m.object.values()) |k, v| if (v == .string) try s.print(a, "{s}={s} ", .{ k, try quoted(a, v.string) });
    try s.appendSlice(a, if (str(o, "url")) |u| u else try quoted(a, str(o, "command") orelse ""));
    if (o.get("args")) |l| if (l == .array) for (l.array.items) |x| if (x == .string) try s.print(a, " {s}", .{try quoted(a, x.string)});
    if (o.get("headers")) |m| if (m == .object) for (m.object.keys(), m.object.values()) |k, v| if (v == .string) try s.print(a, " ({s}: {s})", .{ k, v.string });
    return s.items;
}

fn quoted(a: Allocator, s: []const u8) ![]const u8 {
    for (s) |c| if (c <= ' ' or c == '"' or c == '\'' or c == 0x7f) return std.json.Stringify.valueAlloc(a, s, .{});
    return if (s.len == 0) "\"\"" else s;
}

fn indented(a: Allocator, s: []const u8) ![]const u8 {
    const t = std.mem.trim(u8, s, " \r\n");
    if (t.len == 0) return "";
    return std.mem.concat(a, u8, &.{ " It said:\n  ", try std.mem.replaceOwned(u8, a, t, "\n", "\n  ") });
}

/// `wrong` empty: it works.
pub const Tried = struct { tools: []const []const u8 = &.{}, wrong: []const u8 = "", said: []const u8 = "" };

/// Start the server, ask for its tools, end it.
fn attempt(a: Allocator, io: std.Io, cfg_in: mcp.Config, wait_ms: u32) !Tried {
    const gpa = std.heap.smp_allocator; // the client has a thread of its own
    var cfg = cfg_in;
    cfg.init_timeout_ms = wait_ms; // npx may have to download it first
    cfg.timeout_ms = 30_000;
    var why: mcp.Why = .{};
    const c = mcp.Client.startWhy(gpa, io, cfg, &why) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return .{ .wrong = try inWords(a, cfg, e, why.status), .said = try a.dupe(u8, lastLines(why.text(), 6)) };
    };
    defer c.stop();
    const defs = c.listTools() catch |e| return .{ .wrong = try inWords(a, cfg, e, 0), .said = try a.dupe(u8, if (e == error.RpcError) c.lastError() else "") };
    defer mcp.freeTools(gpa, defs);
    const names = try a.alloc([]const u8, defs.len);
    for (names, defs) |*n, d| n.* = try a.dupe(u8, d.name);
    return .{ .tools = names };
}

fn lastLines(s_in: []const u8, n: usize) []const u8 {
    const s = std.mem.trimEnd(u8, s_in, " \r\n");
    var i = s.len;
    var seen: usize = 0;
    while (i > 0) : (i -= 1) if (s[i - 1] == '\n') {
        seen += 1;
        if (seen == n) break;
    };
    return s[i..];
}

fn inWords(a: Allocator, cfg: mcp.Config, e: anyerror, status: u16) ![]const u8 {
    const at = cfg.command orelse cfg.url orelse return "it has neither a command nor an address";
    const f = std.fmt.allocPrint;
    return switch (e) {
        error.FileNotFound => f(a, "there is no program {s} on this machine, or it is not on PATH", .{at}),
        error.AccessDenied, error.PermissionDenied => f(a, "{s} may not be run", .{at}),
        error.Timeout => f(a, "it did not answer in {d} seconds", .{cfg.init_timeout_ms / 1000}),
        error.ServerDied, error.BrokenPipe, error.WriteFailed => "it ended before it answered",
        error.ConnectionRefused => f(a, "nothing listens at {s}", .{at}),
        error.UnknownHostName, error.NameServerFailure, error.HostLacksNetworkAddresses, error.NoAddressReturned => f(a, "the address {s} was not found", .{at}),
        error.TlsInitializationFailed, error.CertificateBundleLoadFailure => f(a, "no safe connection to {s} could be made", .{at}),
        error.HttpStatus => switch (status) {
            401, 403 => f(a, "it wants a login ({d}). If you have a token for it, add --header \"Authorization: Bearer TOKEN\"", .{status}),
            300...399 => f(a, "it has moved ({d}): use its new address", .{status}),
            400, 404...406, 410 => f(a, "there is no MCP server at that address ({d})", .{status}),
            else => f(a, "it answered with an error ({d})", .{status}),
        },
        error.BadResponse, error.NoResponse, error.RpcError, error.SyntaxError, error.UnsupportedProtocolVersion, error.UnexpectedEndOfInput => "it answers, but not as an MCP server Zinc understands",
        else => f(a, "it failed ({s})", .{@errorName(e)}),
    };
}

test {
    _ = @import("mcp_test.zig");
}
