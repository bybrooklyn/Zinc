//! zinc_chat and zinc_complete: the steps of a /v1/chat/completions stream (server/http.zig),
//! with events instead of a socket.
const std = @import("std");
const zinc = @import("zinc");
const types = @import("types.zig");
const err = @import("err.zig");
const Engine = @import("engine.zig").Engine;
const gpa = @import("engine.zig").gpa;
const http = zinc.http;

const max_input = 64 << 20;
const max_depth = 128;

/// JSON nested deeper than this would run the schema and template code out of stack.
fn tooDeep(s: []const u8) bool {
    var depth: usize = 0;
    var quoted = false;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (quoted) {
            if (c == '\\') i += 1 else if (c == '"') quoted = false;
        } else switch (c) {
            '"' => quoted = true,
            '[', '{' => {
                depth += 1;
                if (depth > max_depth) return true;
            },
            ']', '}' => depth -|= 1,
            else => {},
        }
    }
    return false;
}

pub const Call = struct {
    on_event: types.EventFn,
    user: ?*anyopaque,
    result: types.Result = .{ .size = @sizeOf(types.Result) },

    fn send(c: *Call, ev: types.Event) !void {
        // (tokens already written are still queued here when a slow caller cancels)
        if (zinc.request_cancel.isCancelled()) return error.RequestCancelled;
        const f = c.on_event orelse return;
        if (f(c.user, &ev) != 0) return error.CallbackStop;
    }

    pub fn piece(c: *Call, kind: zinc.stream_decoder.EventKind, data: []const u8) !void {
        const z = try gpa.dupeSentinel(u8, data, 0);
        defer gpa.free(z);
        try c.send(.{ .type = if (kind == .thinking) .thinking else .text, .text = z, .text_len = z.len });
    }

    pub fn call(c: *Call, _: usize, raw: []const u8) !void {
        const tc = try http.parseToolCallAlloc(gpa, raw);
        defer tc.deinit(gpa);
        const name = try gpa.dupeSentinel(u8, tc.name, 0);
        defer gpa.free(name);
        const args = try gpa.dupeSentinel(u8, tc.arguments, 0);
        defer gpa.free(args);
        try c.send(.{ .type = .tool_call, .tool_name = name, .tool_arguments = args });
    }
};

/// The token loop of one reply.
const Loop = struct {
    dec: zinc.reply.Decode,
    call: *Call,

    fn onToken(l: *Loop, id: u32) !void {
        l.dec.count(id);
        try l.dec.push(l.call, id);
    }
};

fn generate(e: *Engine, lm: *zinc.engine.Session, ids: []const u32, gp: http.ReqGenParams, loop: *Loop) !void {
    const stop_id = e.tok.special_to_id.get("<|im_end|>");
    var usage: zinc.engine.Session.GenerationUsage = .{ .begin_ns = zinc.engine.Session.monoNs() };
    lm.generation_usage = &usage;
    defer lm.generation_usage = null;
    const c = loop.call;
    defer {
        c.result.completion_tokens = @intCast(usage.tokens);
        c.result.reasoning_tokens = @intCast(loop.dec.reasoning);
        c.result.cached_tokens = @intCast(lm.reused_tokens);
        http.noteRate(usage);
    }
    var cut = false;
    if (lm.generateStream(gpa, ids, gp.max_tokens, stop_id, gp.sample, loop, Loop.onToken)) |_| {
        cut = lm.truncated or lm.looping;
    } else |x| if (x != error.StopSequence) return x;
    try loop.dec.finish(c);
    c.result.finish = if (loop.dec.tool_idx > 0) .tool_calls else if (cut or loop.dec.dec.cut_tool) .length else .stop;
}

fn override(a: std.mem.Allocator, root: *std.json.ObjectMap, p: *const types.Params) !void {
    if (p.max_tokens != 0) {
        _ = root.swapRemove("max_completion_tokens");
        try root.put(a, "max_tokens", .{ .integer = p.max_tokens });
    }
    if (p.temperature >= 0) try root.put(a, "temperature", .{ .float = p.temperature });
    if (p.top_p >= 0) try root.put(a, "top_p", .{ .float = p.top_p });
    if (p.top_k >= 0) try root.put(a, "top_k", .{ .integer = p.top_k });
    if (p.has_seed != 0) try root.put(a, "seed", .{ .integer = @bitCast(p.seed) });
}

fn checkParams(p: *const types.Params) ?[]const u8 {
    if (std.math.isNan(p.temperature) or p.temperature > 100) return "temperature is out of range";
    if (std.math.isNan(p.top_p) or p.top_p > 1) return "top_p is out of range";
    return null;
}

fn inputProblem(text: []const u8) ?[]const u8 {
    if (text.len > max_input) return "the input is over 64 MiB";
    if (!std.unicode.utf8ValidateSlice(text)) return "the input is not valid UTF-8";
    return null;
}

pub fn chat(e: *Engine, messages_json: []const u8, params: types.Params, c: *Call) types.Status {
    if (inputProblem(messages_json) orelse checkParams(&params)) |why| return err.set(.argument, "{s}", .{why});
    if (tooDeep(messages_json)) return err.set(.argument, "messages_json is nested too deeply", .{});
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fit: ?usize = null;
    chatIn(e, arena, messages_json, &params, c, &fit) catch |x| return ended(arena, x, fit, c);
    return .ok;
}

fn ended(arena: std.mem.Allocator, x: anyerror, fit: ?usize, c: *Call) types.Status {
    switch (x) {
        error.CallbackStop => {
            c.result.finish = .callback;
            return .ok;
        },
        error.BadJson => return err.set(.argument, "messages_json must be a JSON array of messages, or an object with a \"messages\" array", .{}),
        error.Images => return err.set(.unsupported, "this version takes no images", .{}),
        else => {
            if (x == error.RequestCancelled) c.result.finish = .cancelled;
            return err.fromCall(arena, x, fit);
        },
    }
}

fn chatIn(e: *Engine, arena: std.mem.Allocator, json: []const u8, params: *const types.Params, c: *Call, fit: *?usize) !void {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch |x| return if (x == error.OutOfMemory) x else error.BadJson;
    var root: std.json.ObjectMap = .empty;
    switch (parsed) {
        .array => try root.put(arena, "messages", parsed),
        .object => |o| root = o,
        else => return error.BadJson,
    }
    if ((root.get("messages") orelse return error.BadJson) != .array) return error.BadJson;
    try override(arena, &root, params);
    if (http.paramError(root)) |x| return x;
    const cfg = e.cfg;
    const tok = &e.tok;
    http.setRequestTools(http.toolsValue(arena, .openai, root));
    defer http.setRequestTools(null);
    const body = try std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = root }, .{});
    var prompt = try http.promptIdsCapped(gpa, tok, .openai, body, cfg.chat, @max(http.contextSize(cfg), 1));
    defer prompt.deinit(gpa);
    if (prompt.images.len > 0) return error.Images;
    c.result.prompt_tokens = @intCast(prompt.ids.len);
    const room = try zinc.ctx_limit.budget(root, prompt.ids.len, http.contextSize(cfg));
    if (zinc.request_cancel.isCancelled()) return error.RequestCancelled;
    const lm = try http.sessionFor(cfg, prompt.ids, &.{});
    defer http.doneWith(cfg);
    defer fit.* = lm.last_fit;
    if (prompt.ids.len == 0) return error.EmptyPrompt;
    if (prompt.ids.len >= lm.max_context) return error.ContextTooLong;
    const turn: zinc.turn_mode.Turn = .{ .api = .openai };
    var gp = http.genParams(root, cfg.max_tokens, cfg.default_sample);
    gp.sample = http.applySample(gp.sample, cfg.default_sample, prompt.thinking, root.get("tools") != null, zinc.turn_mode.features(turn));
    if (room) |b| gp.max_tokens = @min(gp.max_tokens, b);
    var stop_buf: [zinc.stops.max_stops][]const u8 = undefined;
    gp.stops = try zinc.stops.parse(root, &stop_buf);
    var set: zinc.reply.Setup = .{};
    try set.begin(gpa, arena, cfg, lm, tok, .openai, root, prompt.thinking, turn, gp);
    defer set.end();
    var loop: Loop = .{ .call = c, .dec = .init(gpa, tok, prompt.thinking, gp.stops, .{ .no_tools = gp.no_tools, .single_call = gp.single_call }) };
    defer loop.dec.deinit();
    try generate(e, lm, prompt.ids, gp, &loop);
    try c.send(.{ .type = .done, .finish = c.result.finish });
}

pub fn complete(e: *Engine, prompt: []const u8, params: types.Params, c: *Call) types.Status {
    if (inputProblem(prompt) orelse checkParams(&params)) |why| return err.set(.argument, "{s}", .{why});
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fit: ?usize = null;
    completeIn(e, arena, prompt, &params, c, &fit) catch |x| return ended(arena, x, fit, c);
    return .ok;
}

fn completeIn(e: *Engine, arena: std.mem.Allocator, text: []const u8, params: *const types.Params, c: *Call, fit: *?usize) !void {
    const cfg = e.cfg;
    const ids = try e.tok.encode(arena, text);
    if (ids.len == 0) return error.EmptyPrompt;
    if (ids.len >= http.contextSize(cfg)) return error.ContextTooLong;
    c.result.prompt_tokens = @intCast(ids.len);
    var root: std.json.ObjectMap = .empty;
    try override(arena, &root, params);
    if (params.temperature < 0) try root.put(arena, "temperature", .{ .float = 0 });
    var gp = http.genParams(root, cfg.max_tokens, .{});
    if (try zinc.ctx_limit.budget(root, ids.len, http.contextSize(cfg))) |b| gp.max_tokens = @min(gp.max_tokens, b);
    if (zinc.request_cancel.isCancelled()) return error.RequestCancelled;
    const lm = try http.sessionFor(cfg, ids, &.{});
    defer http.doneWith(cfg);
    defer fit.* = lm.last_fit;
    http.reseed(cfg, lm, gp.seed);
    var loop: Loop = .{ .call = c, .dec = .init(gpa, &e.tok, false, &.{}, .{}) };
    loop.dec.raw = true;
    defer loop.dec.deinit();
    try generate(e, lm, ids, gp, &loop);
    try c.send(.{ .type = .done, .finish = c.result.finish });
}
