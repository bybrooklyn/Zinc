//! What a request asks of Zinc's own tools.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const http = @import("../http.zig");
const bpe = @import("../../../engine/tokenizer/bpe.zig");
pub const tools = @import("../../../agent_tools/tools.zig");
pub const chat = @import("../../../engine/tokenizer/chat.zig");
const turn_mode = @import("turn_mode.zig");
const Groups = @import("../../../agent_tools/web/groups.zig").Groups;
const agent = @import("agent.zig");
pub const Value = agent.Value;

pub const Request = struct {
    /// A chat request body in `api`'s shape: messages, tools?, tool_choice?, sampling.
    body: []const u8,
    /// Anthropic and Responses: their server-tool entries pick the tools (agent_api.zig).
    api: chat.Api = .openai,
    /// Names the workspace and the approvals; "" makes a fresh one for this turn.
    conversation: []const u8 = "",
    /// File ids from POST /zinc/files, for the last user message.
    attachments: []const []const u8 = &.{},
    /// The client's socket: the turn stops when it leaves (keep-alives go through sink.tick).
    fd: ?libc.fd_t = null,
    /// Untrusted content is already in the conversation (earlier turns' pages and files).
    tainted: bool = false,
    /// Not only the project's own files are: loop.Outcome.foreign.
    foreign: bool = false,
    /// The stored history `body` came from: its replies' own ids go in (conv_ids.zig).
    msgs: []const Value = &.{},
    /// A turn of a conversation (the web chat): the tools that are only there are offered.
    chat: bool = false,
    /// Put tools.guard first; false: the body's system prompt has it (Zinc's chats).
    guard: bool = true,
    /// Turn kind (turn_mode.zig): harness turns prefetch pasted URLs; API turns never do.
    mode: turn_mode.Mode = .api,
    /// API opt-in to built-ins: none (client tools only, no guard), search_only, all.
    /// A harness turn ignores this (the conversation's tools switch decides).
    tools_opt: turn_mode.ApiTools = .none,
    /// AGENTS.md/CLAUDE.md project instructions are in the prompt: the turn
    /// starts tainted (the injection gate in loop.zig).
    project_instructions: bool = false,
};

/// Whether this /v1/chat/completions request runs zn's tools: only on an explicit opt-in
/// (turn_mode.classify: "zinc_tools": true, X-Zinc-Tools, or a web_search server-tool entry).
pub fn wants(alloc: std.mem.Allocator, cfg: http.ServerConfig, req: []const u8) bool {
    if (cfg.tools == null) return false;
    // an arena: classify parses leaky; alloc is the request arena and dies with it
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    return wantsTurn(cfg, turn_mode.classify(arena.allocator(), req));
}

/// wants, for a request classified already.
pub fn wantsTurn(cfg: http.ServerConfig, t: turn_mode.Turn) bool {
    return cfg.tools != null and t.tools != .none;
}

/// This API request's opt-in (above), for chatTurn's gating.
pub fn optIn(alloc: std.mem.Allocator, req: []const u8) turn_mode.ApiTools {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    return turn_mode.classify(arena.allocator(), req).tools;
}

/// This request's turn mode (turn_mode.zig), for chatTurn's gating.
pub fn modeOf(alloc: std.mem.Allocator, req: []const u8) turn_mode.Mode {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    return turn_mode.classify(arena.allocator(), req).mode;
}

/// Built-ins a `search_only` opt-in may add: web search and fetch only.
fn webOnlyTool(name: []const u8) bool {
    return std.mem.eql(u8, name, "web_search") or std.mem.eql(u8, name, "fetch_url");
}

/// The body opts in to web search only (a server-tool entry, no "zinc_tools": true).
fn webSearchOnly(root: std.json.ObjectMap) bool {
    if (root.get("zinc_tools")) |v| if (v == .bool and v.bool) return false;
    const list = root.get("tools") orelse return false;
    if (list != .array) return false;
    for (list.array.items) |t| if (turn_mode.isServerToolEntry(t)) return true;
    return false;
}

/// withTools' opt-in from the body alone (zn's own tools / tests, no HTTP head).
pub fn bodyOptIn(root: std.json.ObjectMap) turn_mode.ApiTools {
    if (root.get("zinc_tools")) |v| if (v == .bool and v.bool) return .all;
    return if (webSearchOnly(root)) .search_only else .none;
}

/// The tools that run here. "tool_choice":"none": the tools stand in the prompt as ever (it is read
/// already), and a call that the model writes all the same runs nowhere: it goes to the client, who
/// said that there is none now.
pub fn runs(a: std.mem.Allocator, root: std.json.ObjectMap, reg: *const tools.tool.Registry) !*const tools.tool.Registry {
    const v = root.get("tool_choice") orelse return reg;
    if (v != .string or !std.mem.eql(u8, v.string, "none")) return reg;
    const none = try a.create(tools.tool.Registry);
    none.* = .{ .gpa = a };
    return none;
}

/// "zinc_read_ahead": the prompt up to where the last user message's words begin. `zn chat`
/// sends it while the user reads or types: whatever they write then goes on from there.
pub fn beforeWords(alloc: std.mem.Allocator, tok: *const bpe.Tokenizer, ids: *[]u32) !void {
    const head = try tok.encode(alloc, "<|im_start|>user\n");
    defer alloc.free(head);
    const at = std.mem.lastIndexOf(u32, ids.*, head) orelse return;
    const cut = try alloc.dupe(u32, ids.*[0 .. at + head.len]);
    alloc.free(ids.*);
    ids.* = cut;
}

/// The guard first (if `guard`), the built-ins after the request's own tools (a client tool
/// of the same name wins); a server-tool entry ({"type":"web_search"}) brings web_search and
/// fetch_url only. Returns the merged list, also put in `root`; `added` gets the built-ins in it.
pub fn withTools(a: std.mem.Allocator, rt: *const tools.Runtime, root: *std.json.ObjectMap, added: ?*tools.tool.Registry, guard: bool) ![]Value {
    return withToolsOpt(a, rt, root, added, guard, bodyOptIn(root.*), false);
}

pub fn withToolsOpt(a: std.mem.Allocator, rt: *const tools.Runtime, root: *std.json.ObjectMap, added: ?*tools.tool.Registry, guard: bool, opt: turn_mode.ApiTools, chat_turn: bool) ![]Value {
    const do_guard = guard and opt != .none;
    if (do_guard) try tools.guard.inject(a, root, if (root.get("zinc_tools_only") != null) tools.guard.short else tools.guard.text);
    var list: std.ArrayList(Value) = .empty;
    if (root.get("tools")) |t| if (t == .array) for (t.array.items) |x| if (!turn_mode.isServerToolEntry(x)) try list.append(a, x);
    const all = rt.tools();
    const groups = Groups.fromOff(root.get("zinc_groups_off"));
    if (opt != .none) for (try all.values(a), all.list.items) |b, t| {
        const name = t.name;
        if (opt == .search_only and !webOnlyTool(name)) continue;
        const only = root.get("zinc_tools_only");
        if (only) |x| if (!named(x, name)) continue;
        // a chat's own tool: an API client gets it only by naming it
        if (t.chat and !chat_turn and (only == null or only.? != .array)) continue;
        if (hasTool(list.items, name)) continue;
        if (!groups.allows(name)) continue;
        if (!t.unlisted) try list.append(a, b);
        if (added) |r| {
            try r.add(t);
            if (t.deferred and try hasDefinition(a, root, name)) r.list.items[r.list.items.len - 1].loaded = true;
        }
    };
    try root.put(a, "tools", .{ .array = std.json.Array.fromOwnedSlice(a, list.items) });
    return list.items;
}

/// Whether a tool_search earlier in this very chat gave the definition of `name` (a client that
/// keeps the rounds sends its results along): its arguments are typed by it then.
fn hasDefinition(a: std.mem.Allocator, root: *const std.json.ObjectMap, name: []const u8) !bool {
    const msgs = root.get("messages") orelse return false;
    if (msgs != .array) return false;
    const want = try std.fmt.allocPrint(a, "\n{s} - ", .{name}); // (builtins.zig, toolSearch)
    var ids: std.ArrayList([]const u8) = .empty;
    for (msgs.array.items) |m| if (m == .object) {
        if (m.object.get("tool_calls")) |l| if (l == .array) for (l.array.items) |x| if (x == .object) if (x.object.get("function")) |f| if (f == .object) if (f.object.get("name")) |n| if (n == .string and std.mem.eql(u8, n.string, "tool_search")) if (x.object.get("id")) |id| if (id == .string) try ids.append(a, id.string);
        const id = m.object.get("tool_call_id") orelse continue;
        const text = m.object.get("content") orelse continue;
        if (id != .string or text != .string) continue;
        for (ids.items) |x| if (std.mem.eql(u8, x, id.string) and std.mem.indexOf(u8, text.string, want) != null) return true;
    };
    return false;
}

/// "zinc_tools_only" leaves built-ins out and never adds one: names, `mcp__*` for a prefix.
pub fn named(only: Value, name: []const u8) bool {
    if (only != .array) return true;
    for (only.array.items) |v| if (v == .string) {
        const s = v.string;
        if (std.mem.eql(u8, s, name) or (std.mem.endsWith(u8, s, "*") and std.mem.startsWith(u8, name, s[0 .. s.len - 1]))) return true;
    };
    return false;
}

/// A chat's `body` as chatTurn renders it (tools; its system prompt has the guard; no pasted
/// URLs or attachments), for a prefix that matches its prompts.
pub fn toolBody(a: std.mem.Allocator, cfg: http.ServerConfig, body: []const u8) ![]const u8 {
    const rt = cfg.tools orelse return body;
    const v = try std.json.parseFromSliceLeaky(Value, a, body, .{});
    if (v != .object) return error.InvalidRequest;
    var root = v.object;
    _ = try withToolsOpt(a, rt, &root, null, false, .all, true);
    return std.json.Stringify.valueAlloc(a, Value{ .object = root }, .{});
}

pub fn hasTool(list: []const Value, name: []const u8) bool {
    for (list) |t| {
        if (t != .object) continue;
        const f = t.object.get("function") orelse t;
        const n = if (f == .object) f.object.get("name") orelse continue else continue;
        if (n == .string and std.mem.eql(u8, n.string, name)) return true;
    }
    return false;
}
