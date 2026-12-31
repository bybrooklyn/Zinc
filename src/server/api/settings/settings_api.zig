//! /zinc/settings (UI settings, `<data>/settings.json`), /zinc/admin (serve's settings in
//! config.json, applied by POST /zinc/admin/restart) and /zinc/mcp (`<data>/mcp.json`).
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const wizard = @import("../../../app/setup/wizard.zig");
const access = @import("../../access/access.zig");
const config = @import("../../../config.zig");
const mcp_secrets = @import("../agent/mcp_secrets.zig");
const Value = std.json.Value;

pub const Reply = struct { status: []const u8, body: []u8 };

pub const Settings = struct {
    instructions: []const u8 = "",
    thinking: []const u8 = "auto",
    tools: struct { enabled: bool = true, mode: []const u8 = "auto" } = .{},
    theme: []const u8 = "system",
    /// /superverify. model: its questions to the model, off until its false alarms are counted.
    superverify: struct { model: bool = false } = .{},
    /// Zinc's system prompt (sys_prompt.zig): text "" is the built-in one; api: also for
    /// /v1/chat/completions (before the client's own system messages).
    prompt: struct {
        enabled: bool = true,
        text: []const u8 = "",
        personality: []const u8 = "friendly",
        custom: []const u8 = "",
        verbosity: []const u8 = "balanced",
        api: bool = false,
    } = .{},
    /// `zn chat`'s own (app/terminal_chat/slash_commands/prefs.zig): thinking on screen: lines, line or all.
    chat: struct { thinking: []const u8 = "lines", notify: bool = true, awake: bool = true, screen: []const u8 = "own", editor: []const u8 = "auto", own: []const u8 = "ask", remote: []const u8 = "ask", memory: bool = true, lsp: bool = false, note: bool = false, status: []const u8 = "model,speed,context,cost,folder,branch,ram,vram" } = .{},
};

const thinking_values = [_][]const u8{ "auto", "off", "low", "medium", "high", "xhigh" };
const sys_prompt = @import("../agent/sys_prompt.zig");

/// The prompt settings as sys_prompt takes them (valid: checked on load and PUT).
pub fn promptOptions(s: Settings) sys_prompt.Options {
    const p = s.prompt;
    return .{
        .enabled = p.enabled,
        .text = p.text,
        .personality = std.meta.stringToEnum(sys_prompt.Personality, p.personality) orelse .friendly,
        .custom = p.custom,
        .verbosity = std.meta.stringToEnum(sys_prompt.Verbosity, p.verbosity) orelse .balanced,
        .instructions = s.instructions,
    };
}

const tool_settings = @import("../../../agent_tools/permissions/settings.zig");
pub var tools_now: tool_settings.Settings = .{};

/// For `tools.settings.source`: the saved tools switch and mode (serve calls loadTools).
pub fn toolSettings() tool_settings.Settings {
    return tools_now;
}

pub fn loadTools(io: std.Io, home: []const u8) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    setTools(load(arena.allocator(), io, home));
}

fn setTools(s: Settings) void {
    tools_now = .{ .enabled = s.tools.enabled, .mode = if (std.mem.eql(u8, s.tools.mode, "manual")) .manual else .auto };
}

pub fn dataPath(a: std.mem.Allocator, io: std.Io, home: []const u8, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{s}/{s}/{s}", .{ home, config.dataDirName(io, home), name });
}

/// load() and the mcp view read at most this: a PUT may not write more, or the next load reverts it.
pub const max_file = 1 << 20;

/// The saved UI settings (defaults for what is missing or bad). Strings live in `a`.
pub fn load(a: std.mem.Allocator, io: std.Io, home: []const u8) Settings {
    const p = dataPath(a, io, home, "settings.json") catch return .{};
    const raw = std.Io.Dir.cwd().readFileAlloc(io, p, a, .limited(max_file)) catch return .{};
    const s = std.json.parseFromSliceLeaky(Settings, a, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return .{};
    return if (valid(s)) s else .{};
}

pub const damaged_text = "~/.zinc/settings.json cannot be read as settings, so what is usual holds, and nothing is saved over it. Mend the file, or delete it.";

/// The file is there, and is not what `load` takes: what the user had set does not hold.
pub fn damaged(a: std.mem.Allocator, io: std.Io, home: []const u8) bool {
    const p = dataPath(a, io, home, "settings.json") catch return false;
    const raw = std.Io.Dir.cwd().readFileAlloc(io, p, a, .limited(max_file)) catch |e| return e != error.FileNotFound;
    const s = std.json.parseFromSliceLeaky(Settings, a, raw, .{ .ignore_unknown_fields = true }) catch return true;
    return !valid(s);
}

fn valid(s: Settings) bool {
    const t = for (thinking_values) |v| (if (std.mem.eql(u8, v, s.thinking)) break true) else false;
    const p = std.meta.stringToEnum(sys_prompt.Personality, s.prompt.personality) != null and std.meta.stringToEnum(sys_prompt.Verbosity, s.prompt.verbosity) != null;
    const c = for ([_][]const u8{ "lines", "line", "all" }) |v| (if (std.mem.eql(u8, v, s.chat.thinking)) break true) else false;
    return t and p and c and (std.mem.eql(u8, s.tools.mode, "auto") or std.mem.eql(u8, s.tools.mode, "manual"));
}

/// `data` to `p` (0600, in a 0700 directory: mcp.json holds MCP secrets) by a rename.
pub fn writeAtomic(a: std.mem.Allocator, io: std.Io, p: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(p)) |d| privateDir(a, io, d);
    // one temp name per write: two PUTs at once must not share (and tear) a file
    const tmp = try std.fmt.allocPrint(a, "{s}.{x}.tmp", .{ p, @import("../formats/responses.zig").newId() });
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp, .data = data, .flags = .{ .exclusive = true, .permissions = if (win) .default_file else .fromMode(0o600) } }) catch |e| {
        if (e != error.PathAlreadyExists) std.Io.Dir.cwd().deleteFile(io, tmp) catch {}; // a partial file holds secrets
        return e;
    };
    std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), p, io) catch |e| {
        std.Io.Dir.cwd().deleteFile(io, tmp) catch {};
        return e;
    };
}

pub const win = @import("builtin").os.tag == .windows;

/// The data dir, made if missing, owner-only (0700; Windows: %LOCALAPPDATA% is the user's).
pub fn privateDir(a: std.mem.Allocator, io: std.Io, d: []const u8) void {
    // an existing directory keeps its mode (the user may have set it); only a new one is made 0700
    const existed = if (std.Io.Dir.cwd().openDir(io, d, .{})) |x| blk: {
        x.close(io);
        break :blk true;
    } else |_| false;
    std.Io.Dir.cwd().createDirPath(io, d) catch return;
    if (comptime !win) {
        if (existed) return;
        const z = a.dupeSentinel(u8, d, 0) catch return;
        _ = std.c.chmod(z, 0o700);
    }
}

fn ok(a: std.mem.Allocator, v: anytype) !Reply {
    return .{ .status = "200 OK", .body = try std.json.Stringify.valueAlloc(a, v, .{}) };
}

fn bad(a: std.mem.Allocator, msg: []const u8) !Reply {
    return .{ .status = "400 Bad Request", .body = try std.json.Stringify.valueAlloc(a, .{ .@"error" = .{ .type = "invalid_request_error", .message = msg } }, .{}) };
}

/// What restart does: re-exec serve so config.json applies (null: not available).
pub const Restart = ?*const fn () void;

/// The routes above; null when `path` is not one of them. `a` is an arena; `who` sent it.
pub fn handle(a: std.mem.Allocator, io: std.Io, home: []const u8, method: []const u8, path: []const u8, body: []const u8, restart: Restart, who: access.Caller) !?Reply {
    const get = std.mem.eql(u8, method, "GET");
    const put = std.mem.eql(u8, method, "PUT");
    if (std.mem.eql(u8, path, "/zinc/settings")) {
        var s = load(a, io, home);
        if (put) {
            if (damaged(a, io, home)) return .{ .status = "409 Conflict", .body = try std.json.Stringify.valueAlloc(a, .{ .@"error" = .{ .type = "conflict", .message = damaged_text } }, .{}) };
            const v = std.json.parseFromSliceLeaky(Value, a, body, .{}) catch return try bad(a, "body must be JSON");
            if (v != .object) return try bad(a, "body must be an object");
            const o = v.object;
            if (o.get("instructions")) |x| s.instructions = if (x == .string) x.string else return try bad(a, "instructions: a string");
            if (o.get("theme")) |x| s.theme = if (x == .string) x.string else return try bad(a, "theme: a string");
            if (o.get("thinking")) |x| s.thinking = if (x == .string) x.string else return try bad(a, "thinking: auto, off, low, medium, high or xhigh");
            if (o.get("tools")) |t| if (t != .object) return try bad(a, "tools: an object") else {
                if (t.object.get("enabled")) |x| s.tools.enabled = if (x == .bool) x.bool else return try bad(a, "tools.enabled: a boolean");
                if (t.object.get("mode")) |x| s.tools.mode = if (x == .string) x.string else return try bad(a, "tools.mode: auto or manual");
            };
            if (o.get("chat")) |t| if (t != .object) return try bad(a, "chat: an object") else {
                if (t.object.get("thinking")) |x| s.chat.thinking = if (x == .string) x.string else return try bad(a, "chat.thinking: lines, line or all");
                if (t.object.get("screen")) |x| s.chat.screen = if (x == .string and (std.mem.eql(u8, x.string, "own") or std.mem.eql(u8, x.string, "terminal"))) x.string else return try bad(a, "chat.screen: own|terminal");
                if (t.object.get("notify")) |x| s.chat.notify = if (x == .bool) x.bool else return try bad(a, "chat.notify: a boolean");
                if (t.object.get("awake")) |x| s.chat.awake = if (x == .bool) x.bool else return try bad(a, "chat.awake: a boolean");
                if (t.object.get("memory")) |x| s.chat.memory = if (x == .bool) x.bool else return try bad(a, "chat.memory: a boolean");
                if (t.object.get("lsp")) |x| s.chat.lsp = if (x == .bool) x.bool else return try bad(a, "chat.lsp: a boolean");
                if (t.object.get("note")) |x| s.chat.note = if (x == .bool) x.bool else return try bad(a, "chat.note: a boolean");
                if (t.object.get("own")) |x| s.chat.own = if (x == .string and (std.mem.eql(u8, x.string, "ask") or std.mem.eql(u8, x.string, "always"))) x.string else return try bad(a, "chat.own: ask|always");
                if (t.object.get("remote")) |x| s.chat.remote = if (x == .string and (std.mem.eql(u8, x.string, "ask") or std.mem.eql(u8, x.string, "on") or std.mem.eql(u8, x.string, "off"))) x.string else return try bad(a, "chat.remote: ask|on|off");
                if (t.object.get("status")) |x| s.chat.status = if (x == .string and x.string.len < 200) x.string else return try bad(a, "chat.status: part names, as \"model,context,ram\"");
                if (t.object.get("editor")) |x| s.chat.editor = if (x == .string and x.string.len < 32) x.string else return try bad(a, "chat.editor: auto, code, cursor, zed, sublime or system");
            };
            if (o.get("prompt")) |p| if (p != .object) return try bad(a, "prompt: an object") else {
                inline for (.{ "enabled", "api" }) |k| if (p.object.get(k)) |x| {
                    @field(s.prompt, k) = if (x == .bool) x.bool else return try bad(a, "prompt." ++ k ++ ": a boolean");
                };
                inline for (.{ "text", "personality", "custom", "verbosity" }) |k| if (p.object.get(k)) |x| {
                    @field(s.prompt, k) = if (x == .string) x.string else return try bad(a, "prompt." ++ k ++ ": a string");
                };
            };
            if (o.get("superverify")) |t| if (t != .object) return try bad(a, "superverify: an object") else {
                if (t.object.get("model")) |x| s.superverify.model = if (x == .bool) x.bool else return try bad(a, "superverify.model: a boolean");
            };
            if (!valid(s)) return try bad(a, "thinking: auto|off|low|medium|high|xhigh; tools.mode: auto|manual; chat.thinking: lines|line|all; prompt.personality: neutral|friendly|technical|professional|custom; prompt.verbosity: concise|balanced|detailed");
            const out = try std.json.Stringify.valueAlloc(a, s, .{ .whitespace = .indent_2 });
            if (out.len > max_file) return try bad(a, "settings: too large (the saved file may not pass 1 MiB)");
            try writeAtomic(a, io, try dataPath(a, io, home, "settings.json"), out);
            setTools(s);
        } else if (!get) return null;
        return try ok(a, s);
    }
    if (std.mem.eql(u8, path, "/zinc/admin")) {
        var c = wizard.loadDeviceConfig(io, home);
        if (put) {
            const v = std.json.parseFromSliceLeaky(Value, a, body, .{}) catch return try bad(a, "body must be JSON");
            if (v != .object) return try bad(a, "body must be an object");
            const o = v.object;
            // 0: the default (what a RAM budget holds, else 1M), as `zn setup` saves it on a small box
            const was = c;
            if (o.get("context")) |x| c.ctx = if (x == .integer and (x.integer == 0 or (x.integer >= 1024 and x.integer <= config.Model.max_ctx))) @intCast(x.integer) else return try bad(a, "context: tokens, 1024 to 1048576 (0: the default)");
            if (o.get("ram")) |x| c.ram_mib = if (x == .integer and x.integer >= 0) @intCast(x.integer) else return try bad(a, "ram: MiB, 0 for what is free");
            if (o.get("vram")) |x| c.vram_mib = if (x == .integer and x.integer >= 0) @intCast(x.integer) else return try bad(a, "vram: MiB, 0 for what is free");
            // a shared card's knobs (app/commands/server/vram_knobs.zig), applied at the next start
            if (o.get("vram_keep")) |x| c.vram_keep_mib = if (x == .null) null else if (x == .integer and x.integer >= 0) @intCast(x.integer) else return try bad(a, "vram_keep: MiB of VRAM left free for other programs, null for zn's own margin");
            if (o.get("expert_cache_max")) |x| c.expert_cache_max_mib = if (x == .null) null else if (x == .integer and x.integer >= 0) @intCast(x.integer) else return try bad(a, "expert_cache_max: MiB of VRAM the experts may hold, null for no cap");
            if (o.get("experts")) |x| if (x != .string or !c.setExperts(x.string)) return try bad(a, "experts: a path, \"none\" or \"\"");
            if (o.get("mtp")) |x| c.mtp = (if (x == .string) std.meta.stringToEnum(@TypeOf(c.mtp), x.string) else null) orelse return try bad(a, "mtp: auto, on or off");
            if (o.get("host")) |x| c.host = (if (x == .string) access.parse4(x.string) else null) orelse return try bad(a, "host: an IPv4 address");
            if (o.get("tailscale")) |x| c.tailscale = if (x == .bool) x.bool else return try bad(a, "tailscale: a boolean");
            if (o.get("tailscale_owner")) |x| c.tailscale_owner = if (x == .bool) x.bool else return try bad(a, "tailscale_owner: a boolean");
            // where zn listens: only from this machine, with the key (a keyless caller, or
            // a tailnet device, could otherwise open the next start to the LAN)
            if ((!std.mem.eql(u8, &c.host, &was.host) or c.tailscale != was.tailscale or c.tailscale_owner != was.tailscale_owner) and !((who.peer == .loopback or who.peer == .owner) and who.keyed))
                return .{ .status = "403 Forbidden", .body = try std.json.Stringify.valueAlloc(a, .{ .@"error" = .{ .type = "forbidden", .message = "host and tailscale: changing where zn listens needs the API key, sent from this machine" } }, .{}) };
            if (knobOverride(was, c)) |msg| return .{ .status = "409 Conflict", .body = try std.json.Stringify.valueAlloc(a, .{ .@"error" = .{ .type = "conflict", .message = msg } }, .{}) };
            if (try unusable(a, io, home, c)) |msg| return try bad(a, msg);
            wizard.saveDeviceConfig(io, home, c) catch |e| switch (e) {
                error.BadConfig, error.NewerConfig => {
                    var mb: [1024]u8 = undefined;
                    const msg = wizard.configProblem(io, home, &mb) orelse "config.json cannot be read, so it is not overwritten";
                    return .{ .status = "409 Conflict", .body = try std.json.Stringify.valueAlloc(a, .{ .@"error" = .{ .type = "conflict", .message = msg } }, .{}) };
                },
                else => return e,
            };
        } else if (!get) return null;
        return try ok(a, try adminView(a, io, home, c));
    }
    if (std.mem.eql(u8, path, "/zinc/admin/restart") and std.mem.eql(u8, method, "POST")) {
        const r = restart orelse return .{ .status = "501 Not Implemented", .body = try a.dupe(u8, "{\"error\":{\"message\":\"restart is not available here\"}}") };
        r();
        return .{ .status = "202 Accepted", .body = try a.dupe(u8, "{\"restarting\":true}") };
    }
    if (std.mem.eql(u8, path, "/zinc/mcp")) {
        const p = try dataPath(a, io, home, "mcp.json");
        const empty: Value = .{ .object = .empty };
        const old: Value = if (std.Io.Dir.cwd().readFileAlloc(io, p, a, .limited(max_file))) |raw|
            try @import("../../../agent_tools/mcp/mcp_config.zig").normal(a, std.json.parseFromSliceLeaky(Value, a, raw, .{}) catch empty)
        else |_|
            empty;
        var v = old;
        if (put) {
            v = std.json.parseFromSliceLeaky(Value, a, body, .{}) catch return try bad(a, "body must be JSON");
            // what the loader would read has to be checked, whichever way it is written
            if (v == .object and v.object.get("mcpServers") != null) v = try @import("../../../agent_tools/mcp/mcp_config.zig").normal(a, v);
            if (checkMcp(v)) |msg| return try bad(a, msg);
            if (try mcp_secrets.restore(a, v, old)) |msg| return try bad(a, msg);
            const out = try std.json.Stringify.valueAlloc(a, v, .{ .whitespace = .indent_2 });
            if (out.len > max_file) return try bad(a, "servers: too large (the saved file may not pass 1 MiB)");
            try writeAtomic(a, io, p, out);
        } else if (!get) return null;
        if (v != .object or v.object.get("servers") == null) return .{ .status = "200 OK", .body = try a.dupe(u8, "{\"servers\":[]}") };
        return .{ .status = "200 OK", .body = try std.json.Stringify.valueAlloc(a, try mcp_secrets.view(a, v, who.keyed), .{}) };
    }
    return null;
}

const vk = @import("../../../app/commands/server/vram_knobs.zig");
const keep_names = [2][]const u8{ "--vram-keep", "ZINC_VRAM_KEEP_MB" };
const cap_names = [2][]const u8{ "--expert-cache-max", "ZINC_XCACHE_MAX_MB" };

fn source(f: vk.From, names: [2][]const u8) []const u8 {
    return switch (f) {
        .flag => names[0],
        .env => names[1],
        .file => "config.json",
    };
}

/// A change of a VRAM knob (MiB) that a flag or variable set at start: the restart keeps
/// both, and they win over config.json, so it could not take effect. Why, else null.
fn knobOverride(was: wizard.SavedConfig, c: wizard.SavedConfig) ?[]const u8 {
    const s = vk.started;
    if (overrides(s.keep, was.vram_keep_mib, c.vram_keep_mib, s.knobs.keep)) |f| return switch (f) {
        .flag => "vram_keep: serve was started with --vram-keep, which a restart keeps and which wins over config.json: change the flag",
        else => "vram_keep: ZINC_VRAM_KEEP_MB (this environment, or zn service's ~/.zinc/serve.env) wins over config.json at a restart too: change it there",
    };
    if (overrides(s.cache_max, was.expert_cache_max_mib, c.expert_cache_max_mib, s.knobs.cache_max)) |f| return switch (f) {
        .flag => "expert_cache_max: serve was started with --expert-cache-max, which a restart keeps and which wins over config.json: change the flag",
        else => "expert_cache_max: ZINC_XCACHE_MAX_MB (this environment, or zn service's ~/.zinc/serve.env) wins over config.json at a restart too: change it there",
    };
    return null;
}

/// The flag or variable that would win over a change from `old` to `new` MiB (none when
/// unchanged, or to the value in force `now`, bytes).
fn overrides(from: ?vk.From, old: ?u64, new: ?u64, now: ?u64) ?vk.From {
    const f = from orelse return null;
    if (f == .file or std.meta.eql(old, new)) return null;
    if (new != null and now != null and new.? *| (1 << 20) == now.?) return null;
    return f;
}

/// The knobs serve runs with (MiB, null: unset) and what set each: a flag or variable wins
/// over vram_keep / expert_cache_max (config.json's, for the next start) at a restart too.
fn vramRunning(a: std.mem.Allocator) !Value {
    const s = vk.started;
    var o: std.json.ObjectMap = .empty;
    inline for (.{ .{ "vram_keep", s.knobs.keep, s.keep, keep_names }, .{ "expert_cache_max", s.knobs.cache_max, s.cache_max, cap_names } }) |k| {
        var e: std.json.ObjectMap = .empty;
        try e.put(a, "mib", if (k[1]) |b| .{ .integer = @intCast(b >> 20) } else .null);
        try e.put(a, "from", if (k[2]) |f| .{ .string = source(f, k[3]) } else .null);
        try o.put(a, k[0], .{ .object = e });
    }
    return .{ .object = o };
}

/// What would keep serve from starting with `c` (a restart could not come back), or null.
fn unusable(a: std.mem.Allocator, io: std.Io, home: []const u8, c: wizard.SavedConfig) !?[]const u8 {
    const e = c.experts();
    if (e.len > 0 and !std.mem.eql(u8, e, "none")) if (expertsProblem(io, e)) |msg| return msg;
    if (c.mtp == .on) std.Io.Dir.cwd().access(io, try dataPath(a, io, home, "models/mtp.safetensors"), .{}) catch return "mtp: on needs the MTP head (zn pull --mtp)";
    // the address must be this machine's: bind it on any free port
    const sock = @import("../../../operating_systems/os.zig").tcpSocket();
    if (sock < 0) return "host: cannot check it now (no free socket)";
    defer _ = libc.close(sock);
    var addr: libc.sockaddr.in = .{ .family = libc.AF.INET, .port = 0, .addr = @bitCast(c.host) };
    if (libc.bind(sock, @ptrCast(&addr), @sizeOf(libc.sockaddr.in)) != 0) return "host: not an address of this machine";
    return null;
}

/// What the loader (app/commands/server/load.zig: experts, then xfile or bpx attach) would refuse in an
/// experts file, from its header alone, or null. Stat first: opening a FIFO would block.
fn expertsProblem(io: std.Io, path: []const u8) ?[]const u8 {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return "experts: no such file";
    if (st.kind != .file) return "experts: not a regular file";
    const f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return "experts: cannot open it";
    defer f.close(io);
    var h: [8]u8 = undefined;
    const n = f.readPositionalAll(io, &h, 0) catch return "experts: cannot read it";
    const ver = std.mem.readInt(u32, h[4..8], .little);
    if (n == h.len and std.mem.eql(u8, h[0..4], "Q4ZX") and ver == 1) return null;
    if (n == h.len and std.mem.eql(u8, h[0..4], "Q4ZB") and ver >= 1 and ver <= 4) return null;
    return "experts: not a zinc experts file (zn quant makes one)";
}

/// Null when `v` is a valid MCP list, else what is wrong.
fn checkMcp(v: Value) ?[]const u8 {
    if (v != .object) return "body must be an object";
    const list = v.object.get("servers") orelse return "servers: a list";
    if (list != .array) return "servers: a list";
    for (list.array.items, 0..) |s, i| {
        if (s != .object) return "each server is an object";
        const o = s.object;
        const name = o.get("name") orelse return "each server needs a name";
        if (name != .string or name.string.len == 0) return "name: a string";
        for (list.array.items[0..i]) |p| if (p == .object) if (p.object.get("name")) |pn| if (pn == .string and std.mem.eql(u8, pn.string, name.string)) return "name: each server needs its own";
        const cmd = o.get("command");
        const url = o.get("url");
        if ((cmd == null) == (url == null)) return "each server has a command or a url";
        if (cmd) |x| if (x != .string) return "command: a string";
        if (url) |x| if (x != .string) return "url: a string";
        if (o.get("args")) |x| {
            if (x != .array) return "args: a list of strings";
            for (x.array.items) |e| if (e != .string) return "args: a list of strings";
        }
        if (o.get("env")) |x| {
            if (x != .object) return "env: an object of strings";
            for (x.object.values()) |e| if (e != .string) return "env: an object of strings";
            for (x.object.keys()) |k| if (!@import("../../../agent_tools/mcp/mcp_config.zig").envKeyOk(k)) return "env: names are not empty and have no '=' or NUL";
        }
        if (o.get("headers")) |x| {
            if (x != .object) return "headers: an object of strings";
            for (x.object.values()) |e| if (e != .string) return "headers: an object of strings";
        }
        if (o.get("enabled")) |x| if (x != .bool) return "enabled: a boolean";
    }
    return null;
}

fn adminView(a: std.mem.Allocator, io: std.Io, home: []const u8, c: wizard.SavedConfig) !Value {
    var o: std.json.ObjectMap = .empty;
    try o.put(a, "context", .{ .integer = @intCast(c.ctx) });
    try o.put(a, "ram", .{ .integer = @intCast(c.ram_mib) });
    try o.put(a, "vram", .{ .integer = @intCast(c.vram_mib) });
    try o.put(a, "vram_keep", if (c.vram_keep_mib) |v| .{ .integer = @intCast(v) } else .null);
    try o.put(a, "expert_cache_max", if (c.expert_cache_max_mib) |v| .{ .integer = @intCast(v) } else .null);
    try o.put(a, "vram_running", try vramRunning(a));
    try o.put(a, "experts", .{ .string = try a.dupe(u8, c.experts()) });
    try o.put(a, "mtp", .{ .string = @tagName(c.mtp) });
    try o.put(a, "host", .{ .string = try std.fmt.allocPrint(a, "{d}.{d}.{d}.{d}", .{ c.host[0], c.host[1], c.host[2], c.host[3] }) });
    try o.put(a, "tailscale", .{ .bool = c.tailscale });
    try o.put(a, "tailscale_owner", .{ .bool = c.tailscale_owner });
    const ts = access.tailscaleAddr();
    try o.put(a, "tailscale_address", if (ts) |t| .{ .string = try std.fmt.allocPrint(a, "{d}.{d}.{d}.{d}", .{ t[0], t[1], t[2], t[3] }) } else .null);
    // status: the last line of `zn compile`s progress (WORK/status.jsonl), if any
    var compile: Value = .null;
    if (std.Io.Dir.cwd().readFileAlloc(io, try dataPath(a, io, home, "compile/status.jsonl"), a, .limited(16 << 20))) |raw| {
        var it = std.mem.splitBackwardsScalar(u8, std.mem.trimEnd(u8, raw, "\n"), '\n');
        if (it.next()) |l| compile = std.json.parseFromSliceLeaky(Value, a, l, .{}) catch .null;
    } else |_| {}
    try o.put(a, "status", compile);
    return .{ .object = o };
}

test {
    _ = @import("settings_api_test.zig");
}

test "a saved tools off stays off through other saves, until enabled is named" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer tools_now = .{};
    const who: access.Caller = .{ .peer = .loopback, .keyed = true };
    try std.testing.expect(load(a, io, home).tools.enabled); // a fresh install
    _ = try handle(a, io, home, "PUT", "/zinc/settings", "{\"tools\":{\"enabled\":false}}", null, who);
    _ = try handle(a, io, home, "PUT", "/zinc/settings", "{\"theme\":\"dark\",\"thinking\":\"high\",\"tools\":{\"mode\":\"manual\"}}", null, who);
    try std.testing.expect(!load(a, io, home).tools.enabled and !toolSettings().enabled);
    _ = try handle(a, io, home, "PUT", "/zinc/settings", "{\"tools\":{\"enabled\":true}}", null, who);
    try std.testing.expect(load(a, io, home).tools.enabled and std.mem.eql(u8, load(a, io, home).tools.mode, "manual"));
}
