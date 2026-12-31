//! zn's tool loop behind /v1/chat/completions and the conversations API (docs/29).
//! chatTurn is the one entry: request in, events out through a Sink, the turn back.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const http = @import("../http.zig");
const link_judge = @import("../../link_judge.zig");
const reqlog = @import("../status/reqlog.zig");
pub const fallbacks = @import("../status/fallbacks.zig");
const ctx_limit = @import("../status/ctx_limit.zig");
const grammar_req = @import("../../../engine/text_generation/answer_format/grammar_req.zig");
const Groups = @import("../../../agent_tools/web/groups.zig").Groups;
const stream_decoder = @import("../../../engine/tokenizer/stream_decoder.zig");
const bpe = @import("../../../engine/tokenizer/bpe.zig");
pub const tools = @import("../../../agent_tools/tools.zig");
const prefetch = @import("agent_input.zig");
pub const Image = @import("../../../engine/chats/session.zig").Image;
const engine = @import("../../../engine/models/qwen4/model.zig");
const zstats = @import("../status/stats.zig");
const chat_usage = @import("../formats/usage.zig").Chat;
pub const stops = @import("../../../engine/text_generation/choosing_words/stops.zig");
pub const shutdown = @import("../../../operating_systems/shutdown.zig");
const conv_ids = @import("../../chat_history/conv_ids.zig");
pub const chat = @import("../../../engine/tokenizer/chat.zig");
const agent_api = @import("agent_api.zig");
const turn_mode = @import("turn_mode.zig");
const think_req = @import("../formats/think_req.zig");
pub const repeat_guard = @import("../../../engine/text_generation/choosing_words/repeat_guard.zig");
const think_level = @import("../../../engine/text_generation/thinking/think_level.zig");
const sampler = @import("../../../engine/text_generation/choosing_words/sampler.zig");
const agent_request = @import("agent_request.zig");
const agent_generator = @import("agent_generator.zig");
const agent_events = @import("agent_events.zig");
const Written = agent_events.Written;
pub const Request = agent_request.Request;
pub const wants = agent_request.wants;
pub const wantsTurn = agent_request.wantsTurn;
pub const optIn = agent_request.optIn;
pub const modeOf = agent_request.modeOf;
const bodyOptIn = agent_request.bodyOptIn;
pub const runs = agent_request.runs;
const beforeWords = agent_request.beforeWords;
const withTools = agent_request.withTools;
const withToolsOpt = agent_request.withToolsOpt;
const named = agent_request.named;
pub const toolBody = agent_request.toolBody;
pub const hasTool = agent_request.hasTool;
pub const Gen = agent_generator.Gen;
const Looking = agent_events.Looking;
pub const Out = agent_events.Out;
pub const loop = tools.loop;
pub const Value = std.json.Value;

/// One turn with zn's tools: pasted URLs and attachments into the last user message, the
/// built-ins beside the request's tools, then the loop. The caller holds the model
/// (http.lockModel, or the seat /v1 routes take) and deinits the outcome.
pub fn chatTurn(alloc: std.mem.Allocator, cfg: http.ServerConfig, req: Request, sink: loop.Sink) !loop.Outcome {
    const rt = cfg.tools orelse return error.ToolsOff;
    const tok = cfg.tokenizer orelse return error.NoTokenizer;
    var o: loop.Outcome = .{ .arena = .init(alloc) };
    errdefer o.deinit();
    const a = o.arena.allocator();
    o.tainted = req.tainted;
    const root_v = std.json.parseFromSliceLeaky(Value, a, req.body, .{}) catch return error.InvalidRequest;
    if (root_v != .object) return error.InvalidRequest;
    var root = root_v.object;
    // (zn chat says when web text, somebody's tool or a private file came into the chat earlier)
    o.foreign = req.foreign or (if (root.get("zinc_foreign_text")) |v| v == .bool and v.bool else false);
    if (root.get("zinc_pages_free")) |v| o.pages_free = v == .bool and v.bool;
    o.said = try prefetch.said(a, &root, req.msgs);
    const conv = if (req.conversation.len > 0) req.conversation else try freshId(a, cfg.io);
    var env: loop.Env = .{ .tok = tok, .gen = undefined, .reg = rt.tools(), .tenv = &rt.env, .mode = tools.settings.get().mode, .max_steps = rt.max_steps, .parallel = req.mode == .harness, .doom_guard = turn_mode.features(.{ .mode = req.mode }).doom_guard, .harness = turn_mode.features(.{ .mode = req.mode }).harness };
    var list: []Value = undefined;
    if (req.api == .openai) {
        // harness only: an API turn renders exactly what the client sent (no prefetch)
        if (req.mode == .harness) {
            if (root.get("zinc_rounds")) |v| env.rounds = v == .bool and v.bool;
            if (root.get("zinc_hooks")) |v| if (v == .array) for (v.array.items) |x| if (x == .string) {
                env.hooks.before = env.hooks.before or std.mem.eql(u8, x.string, "before");
                env.hooks.after = env.hooks.after or std.mem.eql(u8, x.string, "after");
            };
            // a search ahead of its call would leave before a hook could say no
            if (env.hooks.before) {
                const own = try a.create(tools.tool.Env);
                own.* = rt.env;
                own.prefetch = null;
                env.tenv = own;
            }
            // the pages the client keeps have their numbers already
            if (root.get("zinc_next_source")) |v| if (v == .integer and v.integer > 0 and v.integer < 1 << 20) {
                o.cites.base = @intCast(v.integer);
                o.next_source = o.cites.base;
            };
        }
        // web off: nothing is searched ahead either
        if (!Groups.fromOff(root.get("zinc_groups_off")).web) {
            const own = try a.create(tools.tool.Env);
            own.* = env.tenv.*;
            own.prefetch = null;
            env.tenv = own;
        }
        // a chat goes on until the model is done
        if (req.chat or env.rounds) {
            env.long = true;
            env.max_steps = rt.max_rounds;
            env.context = http.contextSize(cfg);
            env.live = req.chat;
        }
        if (req.mode == .harness and Groups.fromOff(root.get("zinc_groups_off")).web) try prefetch.input(a, env, &o, &root, conv, req.attachments, sink);
        const sub = try a.create(tools.tool.Registry);
        sub.* = .{ .gpa = a };
        const opt: turn_mode.ApiTools = if (req.mode == .harness) .all else blk: {
            if (req.tools_opt != .none) break :blk req.tools_opt;
            break :blk bodyOptIn(root);
        };
        const add_guard = req.guard and (req.mode == .harness or opt != .none);
        list = try withToolsOpt(a, rt, &root, sub, add_guard, opt, req.chat);
        env.reg = sub; // a client tool named like a built-in goes back to the client
    } else { // the entry binds only the free web tools (prepare refuses .all): consent
        // rides the entry and free tools skip approval anyway; settings mode stays.
        const p = try agent_api.prepare(a, req.api, rt, &root, if (req.tools_opt != .none) req.tools_opt else bodyOptIn(root));
        env.reg = p.reg;
        list = p.list;
    }
    env.reg = try runs(a, root, env.reg);
    const merged: Value = .{ .array = std.json.Array.fromOwnedSlice(a, list) };
    // warm run_code shell ahead of generation (warm.zig): harness turns only —
    // keyed on the turn mode (turn_mode.features), never on the conversation id:
    // /v1 turns each took one of the 4 shells for 10 min while harness turns fell
    // back to one-shot. API turns stay faithful to the client (one-shot runs).
    if (turn_mode.features(.{ .mode = req.mode }).builtin_tools and req.mode == .harness and hasTool(list, "run_code") and env.reg.find("run_code") != null) {
        if (rt.env.warm) |pool| if (rt.env.store) |store| if (store.workspace(a, conv)) |work| pool.prepare(conv, work, .{}) else |_| {};
    }
    o.harness_warm = turn_mode.features(.{ .mode = req.mode }).builtin_tools and req.mode == .harness;
    const body = try std.json.Stringify.valueAlloc(a, Value{ .object = root }, .{});

    var prompt = try http.promptIdsCapped(alloc, tok, req.api, body, cfg.chat, @max(http.contextSize(cfg), 1));
    defer prompt.deinit(alloc);
    if (req.msgs.len > 0) {
        const ids = try alloc.dupe(u32, try conv_ids.spliceTok(a, tok, prompt.ids, req.msgs));
        alloc.free(prompt.ids);
        prompt.ids = ids;
    }
    if (root.get("zinc_read_ahead")) |v| if (v == .bool and v.bool) try beforeWords(alloc, tok, &prompt.ids);
    var looks: Looking = .{ .sink = sink };
    var vis = try http.withImagesFit(alloc, cfg, tok, &prompt, if (sink.tick != null) .{ .ctx = @ptrCast(&looks), .f = Looking.layer } else null);
    defer if (vis) |*v| v.deinit(alloc);
    var gp = http.parseGenParams(alloc, body, cfg.max_tokens, cfg.default_sample);
    if (gp.chat == 0) gp.chat = http.chatMark(req.conversation);
    // sampling by turn mode: harness fills unset fields from generation_config over
    // the Qwen defaults (presence 0 with tools); an API turn keeps the client's own.
    const feats = turn_mode.features(.{ .mode = req.mode, .tools = req.tools_opt });
    gp.sample = http.applySample(gp.sample, cfg.default_sample, prompt.thinking, true, feats);
    var stop_buf: [stops.max_stops][]const u8 = undefined;
    gp.stops = try stops.parse(root, &stop_buf);
    if (try ctx_limit.budget(root, prompt.ids.len, http.contextSize(cfg))) |b| gp.max_tokens = @min(gp.max_tokens, b);
    var gen: Gen = .{ .gpa = alloc, .cfg = cfg, .tok = tok, .root = root, .api = req.api, .tools = list, .head_tools = list.len, .images = if (vis) |v| v.images else &.{}, .gp = gp, .fd = req.fd, .thinking = prompt.thinking, .seed = gp.seed orelse cfg.fresh_seed(cfg.io), .reg = env.reg, .turn = .{ .mode = req.mode, .api = req.api }, .show_calls = req.chat, .guard_repeat = feats.repeat_guard };
    defer gen.releaseHeld();
    var e = env;
    e.gen = .{ .ctx = &gen, .step = Gen.step };
    var web: link_judge.Web = .{ .a = alloc, .cfg = cfg, .sink = sink };
    if (req.chat) {
        e.decides = true; // the web chat asks nothing about an address
        e.judge = web.judged();
    }
    // streamed prefill is harness-only: /v1 opt-in turns stay faithful
    const harness_turn = turn_mode.features(.{ .mode = req.mode }).zinc_prompt or req.mode == .harness;
    if (harness_turn) e.prefill = .{ .ctx = &gen, .begin = Gen.pfBegin, .try_begin = Gen.pfTryBegin, .feed = Gen.pfFeed, .finish = Gen.pfFinish, .release_for_tool = Gen.pfReleaseForTool, .rollback = Gen.pfRollback };
    // zn chat against a server says when its prompt carries AGENTS.md/CLAUDE.md
    // (the server cannot tell them from a user's own system text); it can only
    // add taint, so the client's word is safe to take
    const zpi = root.get("zinc_project_instructions");
    const project = req.project_instructions or (zpi != null and zpi.? == .bool and zpi.?.bool);
    try loop.runInto(&o, e, .{ .prompt = prompt.ids, .thinking = prompt.thinking, .tools = merged, .conversation = conv, .user = try think_level.typedUser(a, root), .project_instructions = project }, sink);
    return o;
}

test "zinc_tools_only narrows the built-ins" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const v = try std.json.parseFromSliceLeaky(Value, ar.allocator(), "[\"web_search\",\"mcp__*\"]", .{});
    try std.testing.expect(named(v, "web_search") and named(v, "mcp__git__log") and named(.null, "run_code"));
    try std.testing.expect(!named(v, "run_code") and !named(v, "web_search2") and !named(v, "mcp"));
}

fn freshId(a: std.mem.Allocator, io: ?std.Io) ![]const u8 {
    return std.fmt.allocPrint(a, "chat-{x:0>16}", .{http.freshSeed(io)});
}

/// /v1/chat/completions with zn's tools: SSE (deltas + `event: zinc`) or one JSON reply.
pub fn serve(alloc: std.mem.Allocator, cfg: http.ServerConfig, req: []const u8, fd: libc.fd_t) void {
    const body = if (std.mem.indexOf(u8, req, "\r\n\r\n")) |o| req[o + 4 ..] else "";
    const stream = http.wantsStream(alloc, req);
    var conv: []const u8 = "";
    var parsed = std.json.parseFromSlice(Value, alloc, body, .{}) catch return http.reportChatFailure(fd, .openai, error.InvalidRequest, false, null);
    defer parsed.deinit();
    if (parsed.value == .object) if (parsed.value.object.get("zinc_conversation")) |c| if (c == .string) {
        conv = c.string;
    };
    const gp = http.parseGenParams(alloc, body, cfg.max_tokens, cfg.default_sample);
    http.startChunks();
    // zinc events follow the opt-in (body or X-Zinc-Tools header alike, via `opt`): a
    // streamed turn must show tool_approval events, else a manual-mode call can never
    // be approved (Out.sink can_ask checks the same flag).
    const opt = optIn(alloc, req);
    const mode = modeOf(alloc, req);
    var out: Out = .{ .zinc_events = opt == .all, .alloc = alloc, .fd = fd, .stream = stream, .usage = gp.include_usage, .timings = gp.include_usage or gp.timings_per_token, .raw = gp.raw_reasoning };
    // headers go out with the first event: a request refused before that gets its 4xx
    var o = chatTurn(alloc, cfg, .{ .body = body, .conversation = conv, .fd = fd, .tools_opt = opt, .mode = mode }, out.sink()) catch |e| return http.reportChatFailure(fd, .openai, e, out.headers, http.frontFit());
    defer o.deinit();
    http.owes(o.client_calls.len > 0);
    (if (stream) out.end(&o) else out.reply(&o)) catch {};
}

test "a call as far as it is written: the tool, the file, the lines" {
    const eq = std.testing.expectEqualStrings;
    try eq("", Written.of("<functi").name);
    try eq("write_file", Written.of("<function=write_file>\n<param").name);
    const w = Written.of("<function=write_file>\n<parameter=path>\na/b.py\n</parameter>\n<parameter=content>\nx = 1\ny = 2\nz");
    try eq("a/b.py", w.what);
    try std.testing.expectEqual(@as(usize, 3), w.lines);
    try eq("", Written.of("<function=run_command>\n<parameter=command>\nls -").what);
}

test {
    _ = @import("agent_test.zig");
}

test "a client tool named like a built-in is not run as the built-in" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const T = struct {
        fn call(_: *const tools.tool.Tool, _: *tools.tool.Ctx, _: std.json.ObjectMap) anyerror!tools.tool.Result {
            unreachable;
        }
    };
    var rt: tools.Runtime = .{ .reg = .{ .gpa = a } };
    for ([_][]const u8{ "web_search", "fetch_url", "run_code", "read_file" }) |n| try rt.reg.add(.{ .name = n, .description = "", .schema = "{}", .call = T.call });
    var root = (try std.json.parseFromSliceLeaky(Value, a, "{\"tools\":[{\"type\":\"web_search\"},{\"type\":\"function\",\"function\":{\"name\":\"run_code\"}}]}", .{})).object;
    var sub: tools.tool.Registry = .{ .gpa = a };
    _ = try withTools(a, &rt, &root, &sub, true);
    try std.testing.expect(sub.find("web_search") != null and sub.find("fetch_url") != null);
    try std.testing.expect(sub.find("run_code") == null and sub.find("read_file") == null);
}

test "a chat's own tools: in a conversation, never for an API client that did not name them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rt: tools.Runtime = .{ .reg = .{ .gpa = a } };
    try tools.builtins.addAll(&rt.reg);
    for ([_]struct { []const u8, bool, bool }{
        .{ "{\"zinc_tools\":true}", false, false },
        .{ "{\"zinc_tools\":true,\"zinc_tools_only\":[\"web_search\",\"mcp__*\"]}", false, false },
        .{ "{\"zinc_tools\":true,\"zinc_tools_only\":[\"write_file\",\"edit_file\"]}", false, true },
        .{ "{}", true, true },
    }) |c| {
        var root = (try std.json.parseFromSliceLeaky(Value, a, c[0], .{})).object;
        const list = try withToolsOpt(a, &rt, &root, null, false, .all, c[1]);
        try std.testing.expectEqual(c[2], hasTool(list, "write_file"));
        try std.testing.expectEqual(c[2], hasTool(list, "edit_file"));
    }
}

test "a turn's switches take their tools away, and only those" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rt: tools.Runtime = .{ .reg = .{ .gpa = a } };
    try tools.builtins.addAll(&rt.reg);
    var root = (try std.json.parseFromSliceLeaky(Value, a, "{\"zinc_groups_off\":[\"web\",\"files\"]}", .{})).object;
    var sub: tools.tool.Registry = .{ .gpa = a };
    const list = try withToolsOpt(a, &rt, &root, &sub, false, .all, true);
    for ([_][]const u8{ "web_search", "fetch_url", "write_file", "edit_file" }) |n| try std.testing.expect(!hasTool(list, n) and sub.find(n) == null);
    for ([_][]const u8{ "run_code", "read_file" }) |n| try std.testing.expect(hasTool(list, n) and sub.find(n) != null);
}

test "search_only opt-in (web_fetch entry) adds web_search + fetch_url only; raw entry dropped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const T = struct {
        fn call(_: *const tools.tool.Tool, _: *tools.tool.Ctx, _: std.json.ObjectMap) anyerror!tools.tool.Result {
            unreachable;
        }
    };
    var rt: tools.Runtime = .{ .reg = .{ .gpa = a } };
    for ([_][]const u8{ "web_search", "fetch_url", "run_code", "read_file" }) |n| try rt.reg.add(.{ .name = n, .description = "", .schema = "{}", .call = T.call });
    for ([_][]const u8{ "{\"type\":\"web_fetch\"}", "{\"type\":\"web_search\"}", "{\"type\":\"web_fetch_20260318\",\"name\":\"web_fetch\"}" }) |entry| {
        const body = try std.fmt.allocPrint(a, "{{\"messages\":[{{\"role\":\"user\",\"content\":\"hi\"}}],\"tools\":[{s}]}}", .{entry});
        var root = (try std.json.parseFromSliceLeaky(Value, a, body, .{})).object;
        var sub: tools.tool.Registry = .{ .gpa = a };
        const list = try withToolsOpt(a, &rt, &root, &sub, true, .search_only, false);
        const ser = try std.json.Stringify.valueAlloc(a, Value{ .object = root }, .{});
        try std.testing.expect(std.mem.indexOf(u8, ser, "\"web_fetch\":\"") == null and std.mem.indexOf(u8, ser, "\"type\":\"web_fetch\"") == null);
        try std.testing.expect(sub.find("web_search") != null and sub.find("fetch_url") != null);
        try std.testing.expect(sub.find("run_code") == null and sub.find("read_file") == null);
        var seen_search = false;
        for (list) |t| if (t == .object) if (t.object.get("function")) |f| if (f == .object) if (f.object.get("name")) |n| if (n == .string and std.mem.eql(u8, n.string, "web_search")) {
            seen_search = true;
        };
        try std.testing.expect(seen_search);
    }
    // .all still adds everything (bodyOptIn path, existing test above covers web_search entry)
}

pub fn refreshTools(a: std.mem.Allocator, offered_in: []const Value, head_n: usize, reg: *const tools.tool.Registry) []const Value {
    const tail = reg.tail(a) catch return offered_in;
    var offered: std.ArrayList(Value) = .empty;
    offered.appendSlice(a, offered_in[0..@min(head_n, offered_in.len)]) catch return offered_in;
    for (tail) |tv| offered.append(a, tv) catch {};
    return offered.items;
}

test "Gen.step: the loaded tail is rebuilt, not re-appended each step" {
    // the refresh alone: head + tail, applied any number of times, never grows
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r: tools.tool.Registry = .{ .gpa = a };
    defer r.deinit();
    const Echo2 = struct {
        fn call(_: *const tools.tool.Tool, _: *tools.tool.Ctx, _: std.json.ObjectMap) anyerror!tools.tool.Result {
            return .{ .text = "x" };
        }
    };
    try r.add(.{ .name = "mcp__s__t", .description = "d", .schema = tools.tool.stub_schema, .full_schema = "{}", .deferred = true, .loaded = true, .call = Echo2.call });
    const head = try r.values(a);
    var offered: []const Value = head;
    for (0..3) |_| offered = refreshTools(a, offered, head.len, &r);
    try std.testing.expectEqual(head.len + 1, offered.len);
}
