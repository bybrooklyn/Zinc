//! The server over a socket: what its routes answer, on the tiny model.
const std = @import("std");
pub const chat = @import("../../engine/tokenizer/chat.zig");
pub const responses = @import("formats/responses.zig");
const grammar_req = @import("../../engine/text_generation/answer_format/grammar_req.zig");
const bpe = @import("../../engine/tokenizer/bpe.zig");
const ctl = @import("../../engine/tokenizer/ctl.zig");
const engine = @import("../../engine/models/qwen4/model.zig");
pub const Slots = @import("../../engine/text_generation/many_chats/slots.zig").Slots;
pub const Governor = @import("../../engine/memory_planner/governor.zig").Governor;
const friendly = @import("status/friendly_err.zig");
const http = @import("http.zig");
const reply_json = @import("formats/reply_json.zig");
const reply_stream = @import("formats/reply_stream.zig");
const prompt_tokens_zig = @import("prompt_tokens.zig");
const http_stream_test = @import("http_stream_test.zig");
const model_id = http.model_id;
const modelServed = http.modelServed;
const ServerConfig = http.ServerConfig;
pub const formatOpenAiResponse = reply_json.formatOpenAiResponse;
pub const formatOpenAiContentPol = reply_json.formatOpenAiContentPol;
pub const formatAnthropicResponse = reply_json.formatAnthropicResponse;
const formatAnthropicResponseWithThinking = reply_json.formatAnthropicResponseWithThinking;
pub const formatAnthropicResponsePol = reply_json.formatAnthropicResponsePol;
pub const formatOpenAiSse = reply_stream.formatOpenAiSse;
pub const formatOpenAiSsePol = reply_stream.formatOpenAiSsePol;
pub const formatAnthropicSse = reply_stream.formatAnthropicSse;
const formatAnthropicSseWithThinking = reply_stream.formatAnthropicSseWithThinking;
pub const formatAnthropicSsePol = reply_stream.formatAnthropicSsePol;
pub const promptIds = prompt_tokens_zig.promptIds;
const cutAtStop = http.cutAtStop;
const hal = http.hal;
const handleRequest = http.handleRequest;
const expectSocketResponse = http_stream_test.expectSocketResponse;
const expectSocketResponseWithout = http_stream_test.expectSocketResponseWithout;

test "HTTP API: OpenAI & Anthropic formatting with <think> and <tool_call>" {
    const alloc = std.testing.allocator;
    const raw = ctl.marked("<think>Check main.zig</think>" ++
        "Opening café/日本語.zig 🙂." ++
        "<tool_call>\n<function=read_file>\n<parameter=path>\nsrc/main.zig\n</parameter>\n</function>\n</tool_call><|im_end|>");

    const oai = try formatOpenAiResponse(alloc, raw);
    defer alloc.free(oai);
    try std.testing.expect(std.mem.indexOf(u8, oai, "Opening café/日本語.zig 🙂.") != null);
    try std.testing.expect(std.mem.indexOf(u8, oai, "\"reasoning_content\":\"Check main.zig\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, oai, "\"finish_reason\":\"tool_calls\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, oai, "\"name\":\"read_file\"") != null);

    const ant = try formatAnthropicResponse(alloc, raw);
    defer alloc.free(ant);
    try std.testing.expect(std.mem.indexOf(u8, ant, "Opening café/日本語.zig 🙂.") != null);
    try std.testing.expect(std.mem.indexOf(u8, ant, "\"type\":\"thinking\",\"thinking\":\"Check main.zig\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ant, "\"signature\":\"zinc\"") != null); // handed back next round, still rendered
    try std.testing.expect(std.mem.indexOf(u8, ant, "\"type\":\"tool_use\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ant, "\"stop_reason\":\"tool_use\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ant, "\"input\":{\"path\": \"src/main.zig\"}") != null);
}

test "any model name is answered by the served model (never a model 404)" {
    const alloc = std.testing.allocator;
    try std.testing.expect(modelServed(model_id));
    try std.testing.expect(modelServed("claude-sonnet-4-5"));
    try std.testing.expect(modelServed("claude-opus-4-1[1m]"));
    try std.testing.expect(modelServed("gpt-4o"));
    try std.testing.expect(modelServed("llama.cpp"));
    try std.testing.expect(modelServed("zinc/anything"));
    try std.testing.expect(modelServed(""));
    // no model loaded: 503 (not 404) for every name a generic client may send
    for ([_][]const u8{ "claude-sonnet-4-5", "gpt-4o", "llama-3", "x" }) |name| {
        const req = try std.fmt.allocPrint(alloc, "POST /v1/messages HTTP/1.1\r\nHost: localhost\r\n\r\n{{\"model\":\"{s}\",\"messages\":[{{\"role\":\"user\",\"content\":\"hi\"}}]}}", .{name});
        defer alloc.free(req);
        const r = try handleRequest(alloc, .{}, req);
        defer alloc.free(r.body);
        try std.testing.expectEqualStrings("503 Service Unavailable", r.status);
    }
    const one = try handleRequest(alloc, .{}, "GET /v1/models/llama-3 HTTP/1.1\r\nHost: localhost\r\n\r\n");
    defer alloc.free(one.body);
    try std.testing.expectEqualStrings("200 OK", one.status);
    try std.testing.expect(std.mem.indexOf(u8, one.body, model_id) != null);
}

test "health says warming, with progress, while the experts move into RAM" {
    const alloc = std.testing.allocator;
    const warm = engine.warm;
    defer warm.reset();
    const fake: [4096]u8 = @splat(0);
    warm.plan(&fake, .copy);
    warm.done_bytes.store(1024, .release);
    const h = try handleRequest(alloc, .{}, "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n");
    defer alloc.free(h.body);
    const v = try std.json.parseFromSlice(std.json.Value, alloc, h.body, .{});
    defer v.deinit();
    try std.testing.expectEqualStrings("warming", v.value.object.get("status").?.string);
    try std.testing.expectEqual(@as(i64, 4096), v.value.object.get("warming").?.object.get("total_bytes").?.integer);
    const p = try handleRequest(alloc, .{}, "GET /props HTTP/1.1\r\nHost: localhost\r\n\r\n");
    defer alloc.free(p.body);
    try std.testing.expect(std.mem.indexOf(u8, p.body, "\"warming\":{\"active\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, p.body, "\"grammar\":true") != null);
    warm.phase.store(.done, .release);
    const d = try handleRequest(alloc, .{}, "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n");
    defer alloc.free(d.body);
    try std.testing.expect(std.mem.startsWith(u8, d.body, "{\"status\":\"ok\""));
    try std.testing.expect(std.mem.indexOf(u8, d.body, "\"experts\"") == null); // unknown
    const c = try handleRequest(alloc, .{ .experts_mode = "cgroup" }, "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n");
    defer alloc.free(c.body);
    const cv = try std.json.parseFromSlice(std.json.Value, alloc, c.body, .{});
    defer cv.deinit();
    try std.testing.expectEqualStrings("cgroup", cv.value.object.get("experts").?.string);
}

test "health and stats say gpu none, ok, and retired with the error" {
    const alloc = std.testing.allocator;
    const stats = @import("status/stats.zig");
    const gpu = engine.Gpu;
    var g: gpu = undefined;
    @memset(std.mem.asBytes(&g), 0);
    g.regions = .empty;
    g.segs = .empty;
    g.pend = .empty;
    defer hal.resetForTest();
    hal.resetForTest();
    hal.retired.store(false, .release);
    hal.retired_err.store(0, .release);
    const none = try handleRequest(alloc, .{}, "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n");
    defer alloc.free(none.body);
    try std.testing.expectEqualStrings("200 OK", none.status);
    try std.testing.expect(std.mem.indexOf(u8, none.body, "\"engine\":\"zinc\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, none.body, "\"gpu\":\"none\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, none.body, "\"status\":\"ok\"") != null);
    // a live Gpu with no failure: ok. (loaded_model's st.gpu is the read path.)
    var session: engine.Session = undefined;
    @memset(std.mem.asBytes(&session), 0);
    session.st.gpu = &g;
    const ok = try handleRequest(alloc, .{ .loaded_model = &session }, "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n");
    defer alloc.free(ok.body);
    try std.testing.expectEqualStrings("200 OK", ok.status);
    try std.testing.expect(std.mem.indexOf(u8, ok.body, "\"gpu\":\"ok\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ok.body, "\"status\":\"ok\"") != null);
    g.fail(error.GpuSyncFailed);
    const dead = try handleRequest(alloc, .{ .loaded_model = &session }, "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n");
    defer alloc.free(dead.body);
    try std.testing.expectEqualStrings("200 OK", dead.status);
    try std.testing.expect(std.mem.indexOf(u8, dead.body, "\"engine\":\"zinc\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, dead.body, "\"gpu\":\"retired\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, dead.body, "\"gpu_error\":\"GpuSyncFailed\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, dead.body, "\"degraded\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, dead.body, "\"status\":\"degraded\"") != null);
    const st = try stats.json(alloc, .{ .gpu_error = "GpuSyncFailed", .gpu_state = "retired", .loaded = true });
    defer alloc.free(st);
    try std.testing.expect(std.mem.indexOf(u8, st, "\"gpu\":\"retired\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, st, "\"gpu_error\":\"GpuSyncFailed\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, st, "\"degraded\":true") != null);
    const ok_st = try stats.json(alloc, .{ .gpu_state = "ok", .loaded = true });
    defer alloc.free(ok_st);
    try std.testing.expect(std.mem.indexOf(u8, ok_st, "\"gpu\":\"ok\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ok_st, "degraded") == null);
}

test "health is valid JSON with slots, the governor (before and after a reading) and warming" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var ckpt = engine.Checkpoint.init(alloc);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(alloc, &ckpt, engine.testdata.config);
    defer model.deinit();
    var sl = try Slots.init(alloc, &model, .{}, 2, std.math.maxInt(usize));
    defer sl.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try @import("../../engine/memory_planner/sample.zig").fakeRoot(io, tmp.dir);
    var rb: [128]u8 = undefined;
    const S = struct {
        fn vram() ?u64 {
            return 5 << 30;
        }
    };
    var g = Governor.init(io, .{ .root = try std.fmt.bufPrint(&rb, ".zig-cache/tmp/{s}", .{tmp.sub_path}), .vram_free = S.vram });
    defer g.deinit();
    const warm = engine.warm;
    defer warm.reset();
    const fake: [4096]u8 = @splat(0);
    for (0..4) |i| {
        if (i == 1) g.tick(false, 10_000);
        if (i == 2) warm.plan(&fake, .copy);
        const cfg: ServerConfig = .{ .slots = &sl, .governor = if (i < 3) &g else null };
        const h = try handleRequest(alloc, cfg, "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n");
        defer alloc.free(h.body);
        const v = try std.json.parseFromSlice(std.json.Value, alloc, h.body, .{});
        defer v.deinit();
        try std.testing.expect(v.value.object.get("sessions") != null);
        try std.testing.expectEqual(i < 3, v.value.object.get("memory") != null);
    }
}

test "HTTP router: health, models, 503 without model, and SSE streaming" {
    const alloc = std.testing.allocator;
    const h = try handleRequest(alloc, .{}, "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n");
    defer alloc.free(h.body);
    try std.testing.expectEqualStrings("200 OK", h.status);
    try std.testing.expect(std.mem.indexOf(u8, h.body, "\"engine\":\"zinc\"") != null);

    const no_model = try handleRequest(alloc, .{}, "POST /v1/messages HTTP/1.1\r\nHost: localhost\r\n\r\n");
    defer alloc.free(no_model.body);
    try std.testing.expectEqualStrings("503 Service Unavailable", no_model.status);

    // Security: DNS rebinding and cross-origin browser requests must be blocked with 403
    const rebind = try handleRequest(alloc, .{}, "GET /health HTTP/1.1\r\nHost: evil.attacker.com\r\n\r\n");
    defer alloc.free(rebind.body);
    try std.testing.expectEqualStrings("403 Forbidden", rebind.status);

    const cors = try handleRequest(alloc, .{}, "GET /health HTTP/1.1\r\nHost: localhost:8080\r\nOrigin: https://evil.com\r\n\r\n");
    defer alloc.free(cors.body);
    try std.testing.expectEqualStrings("403 Forbidden", cors.status);

    // Security: malformed tool_call JSON must safely sanitize to {}
    const bad_tool = try formatAnthropicResponse(alloc, ctl.marked("<tool_call>{\"name\":\"x\",\"arguments\":{BROKEN}}</tool_call>"));
    defer alloc.free(bad_tool);
    try std.testing.expect(std.mem.indexOf(u8, bad_tool, "\"input\":{}") != null);

    const m = try handleRequest(alloc, .{}, "GET /v1/models HTTP/1.1\r\nHost: localhost\r\n\r\n");
    defer alloc.free(m.body);
    try std.testing.expect(std.mem.indexOf(u8, m.body, "\"data\":[]") != null);

    const oai_sse = try formatOpenAiSse(alloc, ctl.marked("<think>Plan</think>café 日本語 🙂<tool_call>{\"name\":\"ls\",\"arguments\":{}}</tool_call><|im_end|>"));
    defer alloc.free(oai_sse);
    try std.testing.expect(std.mem.indexOf(u8, oai_sse, "café 日本語 🙂") != null);
    try std.testing.expect(std.mem.indexOf(u8, oai_sse, "\"reasoning_content\":\"Plan\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, oai_sse, "\"tool_calls\":[{\"index\":0") != null); // was dropped
    try std.testing.expect(std.mem.indexOf(u8, oai_sse, "\"type\":\"function\",\"function\":{\"name\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, oai_sse, "data: [DONE]") != null);

    const ant_sse = try formatAnthropicSse(alloc, ctl.marked("<think>Plan</think>café 日本語 🙂<tool_call>{\"name\":\"ls\",\"arguments\":{}}</tool_call><|im_end|>"));
    defer alloc.free(ant_sse);
    try std.testing.expect(std.mem.indexOf(u8, ant_sse, "café 日本語 🙂") != null);
    try std.testing.expect(std.mem.indexOf(u8, ant_sse, "event: message_start") != null);
    try std.testing.expect(std.mem.indexOf(u8, ant_sse, "\"type\":\"input_json_delta\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ant_sse, "event: message_stop") != null);
}

test "tool_choice none drops the call; single-call caps at one (buffered)" {
    const alloc = std.testing.allocator;
    const one = ctl.marked("<tool_call>{\"name\":\"ls\",\"arguments\":{}}</tool_call><|im_end|>");
    const two = ctl.marked("<tool_call>{\"name\":\"ls\",\"arguments\":{}}</tool_call><tool_call>{\"name\":\"pwd\",\"arguments\":{}}</tool_call><|im_end|>");
    const none: grammar_req.ToolPolicy = .{ .no_tools = true };
    const single: grammar_req.ToolPolicy = .{ .single_call = true };
    http.reply_truncated = false; // an earlier test may have left it on
    defer http.reply_stop = null;
    const OaContent = struct {
        fn f(a: std.mem.Allocator, raw: []const u8, thinking: bool, pol: grammar_req.ToolPolicy) ![]u8 {
            return formatOpenAiContentPol(a, raw, thinking, false, pol);
        }
    };
    const cases = [_]struct { format: *const fn (std.mem.Allocator, []const u8, bool, grammar_req.ToolPolicy) anyerror![]u8, call: []const u8, two: usize, finish: []const u8, single_finish: []const u8 }{
        .{ .format = OaContent.f, .call = "\"tool_calls\":[", .two = 1, .finish = "\"finish_reason\":\"stop\"", .single_finish = "\"finish_reason\":\"tool_calls\"" },
        .{ .format = formatAnthropicResponsePol, .call = "\"tool_use\"", .two = 3, .finish = "\"stop_reason\":\"end_turn\"", .single_finish = "\"stop_reason\":\"tool_use\"" },
        .{ .format = formatOpenAiSsePol, .call = "\"tool_calls\":[", .two = 2, .finish = "\"finish_reason\":\"stop\"", .single_finish = "\"finish_reason\":\"tool_calls\"" },
        .{ .format = formatAnthropicSsePol, .call = "\"tool_use\"", .two = 3, .finish = "\"stop_reason\":\"end_turn\"", .single_finish = "\"stop_reason\":\"tool_use\"" },
    };
    for (cases) |case| {
        const dropped = try case.format(alloc, one, false, none);
        defer alloc.free(dropped);
        try std.testing.expect(std.mem.indexOf(u8, dropped, case.call) == null);
        try std.testing.expect(std.mem.indexOf(u8, dropped, case.finish) != null);
        const both = try case.format(alloc, two, false, .{});
        defer alloc.free(both);
        try std.testing.expectEqual(@as(usize, case.two), std.mem.count(u8, both, case.call));
        try std.testing.expect(std.mem.indexOf(u8, both, "pwd") != null);
        const capped = try case.format(alloc, two, false, single);
        defer alloc.free(capped);
        try std.testing.expectEqual(@as(usize, if (std.mem.eql(u8, case.call, "\"tool_use\"")) 2 else 1), std.mem.count(u8, capped, case.call));
        try std.testing.expect(std.mem.indexOf(u8, capped, case.single_finish) != null);
        try std.testing.expect(std.mem.indexOf(u8, capped, "pwd") == null);
    }
    const resp_none = try responses.formatPol(alloc, one, false, null, &.{}, .{}, none);
    defer alloc.free(resp_none);
    try std.testing.expect(std.mem.indexOf(u8, resp_none, "function_call") == null);
    try std.testing.expect(std.mem.indexOf(u8, resp_none, "\"status\":\"completed\"") != null);
    const resp_two = try responses.formatPol(alloc, two, false, null, &.{}, .{}, .{});
    defer alloc.free(resp_two);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, resp_two, "\"type\":\"function_call\""));
    const resp_one = try responses.formatPol(alloc, two, false, null, &.{}, .{}, single);
    defer alloc.free(resp_one);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, resp_one, "\"type\":\"function_call\""));
    try std.testing.expect(std.mem.indexOf(u8, resp_one, "pwd") == null);
}

test "Anthropic reply cut at a stop string: stop_sequence names it" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqualStrings("ab", try cutAtStop(std.testing.allocator, "abENDcd", &.{ "zz", "END" }));
    http.reply_truncated = false; // an earlier test may have left it on
    defer http.reply_stop = null;
    const r = try formatAnthropicResponseWithThinking(alloc, "ab", false);
    defer alloc.free(r);
    try std.testing.expect(std.mem.indexOf(u8, r, "\"stop_reason\":\"stop_sequence\",\"stop_sequence\":\"END\"") != null);
    _ = try cutAtStop(std.testing.allocator, "abcd", &.{"END"});
    const r2 = try formatAnthropicResponseWithThinking(alloc, "ab", false);
    defer alloc.free(r2);
    try std.testing.expect(std.mem.indexOf(u8, r2, "\"stop_reason\":\"end_turn\",\"stop_sequence\":null") != null);
}

test "generated Anthropic blocks round-trip: prompt2 extends prompt1 by the generated bytes" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    // a streamed round: thinking block (with signature), text, tool_use
    const sse = try formatAnthropicSseWithThinking(alloc, ctl.marked("\n auditing\n</think>Got it - full audit. Let me first get oriented.\n<tool_call>\n<function=read_file>\n<parameter=path>\nsrc/main.zig\n</parameter>\n</function>\n</tool_call><|im_end|>"), true);
    defer alloc.free(sse);
    try std.testing.expect(std.mem.indexOf(u8, sse, "\"signature\":\"\"") != null);
    // buffered SSE emits signature_delta before content_block_stop (like srv_anthropic)
    const sd = std.mem.indexOf(u8, sse, "\"type\":\"signature_delta\",\"signature\":\"zinc\"") orelse return error.MissingSignatureDelta;
    const sto = std.mem.indexOfPos(u8, sse, sd, "event: content_block_stop") orelse return error.MissingStop;
    try std.testing.expect(sd < sto);
    // the non-streamed round carries signature "zinc"; the client hands both back
    const json = try formatAnthropicResponseWithThinking(alloc, ctl.marked("\n auditing\n</think>Got it - full audit. Let me first get oriented.\n<tool_call>\n<function=read_file>\n<parameter=path>\nsrc/main.zig\n</parameter>\n</function>\n</tool_call><|im_end|>"), true);
    defer alloc.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"signature\":\"zinc\"") != null);
    // rebuild the assistant turn as a client would (blocks as sent), render round 2
    const head = "{\"thinking\":{\"type\":\"enabled\",\"budget_tokens\":16000},\"tools\":[{\"name\":\"read_file\",\"description\":\"Read\",\"input_schema\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}}}}],\"system\":\"Be brief.\",\"messages\":[{\"role\":\"user\",\"content\":\"audit\"}";
    const p1 = try chat.encode(a, .anthropic, head ++ "]}", .{});
    const t1 = try p1.text(a);
    const turn = "{\"role\":\"assistant\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"\\n auditing\\n\",\"signature\":\"zinc\"},{\"type\":\"text\",\"text\":\"Got it - full audit. Let me first get oriented.\\n\"},{\"type\":\"tool_use\",\"id\":\"toolu_zinc_1_0\",\"name\":\"read_file\",\"input\":{\"path\":\"src/main.zig\"}}]}";
    const p2 = try chat.encode(a, .anthropic, head ++ "," ++ turn ++ ",{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"toolu_zinc_1_0\",\"content\":\"file body\"}]}]}", .{});
    const t2 = try p2.text(a);
    const want = try std.fmt.allocPrint(a, "{s}\n auditing\n</think>Got it - full audit. Let me first get oriented.\n<tool_call>\n<function=read_file>\n<parameter=path>\nsrc/main.zig\n</parameter>\n</function>\n</tool_call><|im_end|>\n<|im_start|>tool\nfile body\n<|im_end|>\n<|im_start|>assistant\n<think>", .{t1});
    try std.testing.expectEqualStrings(want, t2);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, t2, "Got it - full audit"));
}

test "serve pipeline on the reference fixture: OpenAI, Anthropic, health, context limit" {
    const alloc = std.testing.allocator;
    const hf_tok =
        \\{"added_tokens":[{"id":4,"content":"<|im_end|>","special":true}],
        \\ "model":{"type":"BPE","vocab":{"a":0,"b":1,"c":2,"hi":3},"merges":[]}}
    ;
    var tok = try bpe.Tokenizer.loadHuggingFaceJson(alloc, hf_tok);
    defer tok.deinit();

    var ckpt = engine.Checkpoint.init(alloc);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(alloc, &ckpt, engine.testdata.config);
    defer model.deinit();
    var session = try engine.Session.init(alloc, &model, null);
    defer session.deinit();

    const cfg = ServerConfig{ .model_path = "fixture", .tensors_loaded = ckpt.map.count(), .loaded_model = &session, .tokenizer = &tok, .max_tokens = 3 };

    try expectSocketResponse(alloc, cfg, "GET /props HTTP/1.1\r\nHost: localhost\r\n\r\n", "200", "\"role\":\"model\"");
    try expectSocketResponse(alloc, cfg, "GET /v1/models HTTP/1.1\r\nHost: localhost\r\n\r\n", "200", "\"value\":\"loaded\"");
    try expectSocketResponse(alloc, cfg, "GET /slots HTTP/1.1\r\nHost: localhost\r\n\r\n", "200", "\"is_processing\":false");
    try expectSocketResponse(alloc, cfg, "POST /tokenize HTTP/1.1\r\nHost: localhost\r\n\r\n{\"content\":\"abc\"}", "200", "\"tokens\":[0,1,2]");
    try expectSocketResponse(alloc, cfg, "POST /tokenize HTTP/1.1\r\nHost: localhost\r\n\r\n{\"texts\":[\"abc\",\"\",\"ab\"]}", "200", "\"counts\":[3,0,2]");
    try expectSocketResponse(alloc, cfg, "POST /tokenize HTTP/1.1\r\nHost: localhost\r\n\r\n{\"texts\":[\"abc\",7]}", "400", "content string");
    try expectSocketResponse(alloc, cfg, "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost\r\n\r\n{\"n_predict\":0,\"messages\":[{\"role\":\"user\",\"content\":\"abc\"}]}", "200", "\"predicted_n\":0");

    const req_oai = "POST /v1/chat/completions HTTP/1.1\r\nHost: 127.0.0.1:8080\r\n\r\n{\"messages\":[{\"role\":\"user\",\"content\":\"abc\"}]}";
    const r1 = try handleRequest(alloc, cfg, req_oai);
    defer alloc.free(r1.body);
    try std.testing.expectEqualStrings("200 OK", r1.status);
    try std.testing.expect(std.mem.indexOf(u8, r1.body, "\"object\":\"chat.completion\"") != null);
    // a reply cut off by max_tokens says so
    if (session.truncated) try std.testing.expect(std.mem.indexOf(u8, r1.body, "\"finish_reason\":\"length\"") != null);
    const img = "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost\r\n\r\n{\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"image_url\",\"image_url\":{\"url\":\"x\"}}]}]}";
    const ri = try handleRequest(alloc, cfg, img);
    defer alloc.free(ri.body);
    try std.testing.expectEqualStrings("400 Bad Request", ri.status);
    try std.testing.expect(std.mem.indexOf(u8, ri.body, "no remote URLs") != null);
    // a real data URL, but this server has no vision encoder
    const img2 = "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost\r\n\r\n{\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,QUJD\"}}]}]}";
    const ri2 = try handleRequest(alloc, cfg, img2);
    defer alloc.free(ri2.body);
    try std.testing.expectEqualStrings("400 Bad Request", ri2.status);
    try std.testing.expect(std.mem.indexOf(u8, ri2.body, "without the vision encoder") != null);

    const req_ant = "POST /v1/messages HTTP/1.1\r\nHost: localhost:8080\r\n\r\n{\"messages\":[{\"role\":\"user\",\"content\":\"abc\"}]}";
    const r2 = try handleRequest(alloc, cfg, req_ant);
    defer alloc.free(r2.body);
    try std.testing.expectEqualStrings("200 OK", r2.status);
    try std.testing.expect(std.mem.indexOf(u8, r2.body, "\"type\":\"message\"") != null);

    const req_resp = "POST /v1/responses HTTP/1.1\r\nHost: localhost:8080\r\n\r\n{\"instructions\":\"x\",\"input\":[{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"abc\"}]}]}";
    const r4 = try handleRequest(alloc, cfg, req_resp);
    defer alloc.free(r4.body);
    try std.testing.expectEqualStrings("200 OK", r4.status);
    try std.testing.expect(std.mem.indexOf(u8, r4.body, "\"object\":\"response\"") != null);
    if (session.truncated) {
        try std.testing.expect(std.mem.indexOf(u8, r4.body, "\"status\":\"incomplete\",") != null);
        try std.testing.expect(std.mem.indexOf(u8, r4.body, "\"reason\":\"max_output_tokens\"") != null);
    } else try std.testing.expect(std.mem.indexOf(u8, r4.body, "\"status\":\"completed\"") != null);
    const resp_stream = "POST /v1/responses HTTP/1.1\r\nHost: localhost\r\n\r\n{\"stream\":true,\"temperature\":0,\"input\":\"abc\"}"; // the same reply twice: the first says how the second ends
    try expectSocketResponse(alloc, cfg, resp_stream, "200 OK", "event: response.created");
    try expectSocketResponse(alloc, cfg, resp_stream, "200 OK", if (session.truncated) "event: response.incomplete" else "event: response.completed");

    const openai_stream = "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost\r\n\r\n" ++
        "{\"stream\":true,\"max_tokens\":1,\"temperature\":0,\"messages\":[{\"role\":\"user\",\"content\":\"abc\"}]";
    try expectSocketResponse(alloc, cfg, openai_stream ++ ",\"timings_per_token\":true,\"chat_template_kwargs\":{\"enable_thinking\":false}}", "200 OK", "\"predicted_n\":1");
    try expectSocketResponse(alloc, cfg, openai_stream ++ ",\"stream_options\":{\"include_usage\":true}}", "200 OK", "\"completion_tokens\":1,");
    try expectSocketResponse(alloc, cfg, openai_stream ++ ",\"stream_options\":{\"include_usage\":true}}", "200 OK", "\"timings\":{");
    try expectSocketResponse(alloc, cfg, openai_stream ++ ",\"stream_options\":{\"include_usage\":true}}", "200 OK", "\"restored_n\":0,\"restore_ms\":0,\"total_ms\":");
    try expectSocketResponse(alloc, cfg, openai_stream ++ ",\"timings_per_token\":true}", "200 OK", "\"ttft_ms\":");
    // a client that asked for neither gets no choices-less timing chunk
    try expectSocketResponseWithout(alloc, cfg, openai_stream ++ ",\"stream_options\":{\"include_usage\":false}}", "200 OK", "\"finish_reason\":\"length\"}]}\n\ndata: [DONE]\n\n", "\"choices\":[]");
    try expectSocketResponseWithout(alloc, cfg, openai_stream ++ "}", "200 OK", "data: [DONE]\n\n", "\"timings\"");

    const h = try handleRequest(alloc, cfg, "GET /health HTTP/1.1\r\nHost: localhost:8080\r\n\r\n");
    defer alloc.free(h.body);
    try std.testing.expect(std.mem.indexOf(u8, h.body, "\"model_loaded\":true") != null);
    try std.testing.expect(session.tokens_generated > 0);

    // more than 8 stop strings is a 400, on either key and both paths; 8 generate
    const stops8 = "[\"q0\",\"q1\",\"q2\",\"q3\",\"q4\",\"q5\",\"q6\",\"q7\"]";
    const stops9 = "[\"q0\",\"q1\",\"q2\",\"q3\",\"q4\",\"q5\",\"q6\",\"q7\",\"q8\"]";
    const msg8 = "{\"messages\":[{\"role\":\"user\",\"content\":\"abc\"}],\"stop\":" ++ stops8 ++ "}";
    const msg9 = "{\"messages\":[{\"role\":\"user\",\"content\":\"abc\"}],\"stop\":" ++ stops9 ++ "}";
    const ant8 = "{\"messages\":[{\"role\":\"user\",\"content\":\"abc\"}],\"stop_sequences\":" ++ stops8 ++ "}";
    const ant9 = "{\"messages\":[{\"role\":\"user\",\"content\":\"abc\"}],\"stop_sequences\":" ++ stops9 ++ "}";
    const head_oai_s = "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost\r\n\r\n";
    const head_ant_s = "POST /v1/messages HTTP/1.1\r\nHost: localhost\r\n\r\n";
    try expectSocketResponse(alloc, cfg, head_oai_s ++ msg8, "200 OK", "\"object\":\"chat.completion\"");
    try expectSocketResponse(alloc, cfg, head_ant_s ++ ant8, "200 OK", "\"type\":\"message\"");
    try expectSocketResponse(alloc, cfg, head_oai_s ++ msg9, "400 Bad Request", "\"error\":{\"type\":\"invalid_request_error\",\"message\":\"at most 8 stop strings\"}");
    try expectSocketResponse(alloc, cfg, head_ant_s ++ ant9, "400 Bad Request", "\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"at most 8 stop strings\"}");
    // ... and on the streamed path too (400 before any SSE header, so it is not an error chunk)
    const msg9s = "{\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"abc\"}],\"stop\":" ++ stops9 ++ "}";
    try expectSocketResponse(alloc, cfg, head_oai_s ++ msg9s, "400 Bad Request", "\"message\":\"at most 8 stop strings\"");
    const msg8s = "{\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"abc\"}],\"stop\":" ++ stops8 ++ "}";
    try expectSocketResponse(alloc, cfg, head_oai_s ++ msg8s, "200 OK", "data: [DONE]");

    const bad_vocab = "{\"model\":{\"type\":\"BPE\",\"vocab\":{\"x\":320},\"merges\":[]}}";
    var bad_tok = try bpe.Tokenizer.loadHuggingFaceJson(alloc, bad_vocab);
    defer bad_tok.deinit();
    const bad_body = "{\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]";
    const prompt = try promptIds(alloc, &bad_tok, .openai, bad_body ++ "}", .{});
    defer prompt.deinit(alloc);
    try std.testing.expectEqualSlices(u32, &.{320}, prompt.ids);
    try std.testing.expectError(error.TokenOutOfRange, session.generate(alloc, prompt.ids, 1, null, .{}));

    var bad_cfg = cfg;
    bad_cfg.tokenizer = &bad_tok;
    const oai = "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost\r\n\r\n";
    const ant = "POST /v1/messages HTTP/1.1\r\nHost: localhost\r\n\r\n";
    const oai_error = "{\"error\":{\"type\":\"server_error\",\"message\":\"chat generation failed: retry next moment; if it keeps failing, `zn doctor` names the problem and its fix\"}}";
    const ant_error = "{\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"chat generation failed: retry next moment; if it keeps failing, `zn doctor` names the problem and its fix\"}}";
    try expectSocketResponse(alloc, bad_cfg, oai ++ bad_body ++ "}", "500 Internal Server Error", "\r\n\r\n" ++ oai_error);
    try expectSocketResponse(alloc, bad_cfg, ant ++ bad_body ++ "}", "500 Internal Server Error", "\r\n\r\n" ++ ant_error);
    try expectSocketResponse(alloc, bad_cfg, oai ++ bad_body ++ ",\"stream\":true}", "200 OK", "data: " ++ oai_error ++ "\n\ndata: [DONE]\n\n");
    try expectSocketResponse(alloc, bad_cfg, ant ++ bad_body ++ ",\"stream\":true}", "200 OK", "event: error\ndata: " ++ ant_error ++ "\n\n");
    try expectSocketResponse(alloc, cfg, oai ++ "{", "400 Bad Request", "\r\n\r\n{\"error\":{\"type\":\"invalid_request_error\"");
    try expectSocketResponse(alloc, cfg, ant ++ "{\"stream\":true,", "400 Bad Request", "\r\n\r\n{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\"");

    session.max_context = 20;
    // Claude Code: /prompt is too long\W{0,3}\d+ tokens? > \d+/ and nothing after "maximum"; Pi: /prompt (?:is )?too long/
    for ([_][]const u8{ oai, ant }) |route| for ([_][]const u8{ "", ",\"stream\":true" }) |more| {
        const long = try std.fmt.allocPrint(alloc, "{s}{{\"max_tokens\":4{s},\"messages\":[{{\"role\":\"user\",\"content\":\"{s}\"}}]}}", .{ route, more, &@as([600]u8, @splat('a')) });
        defer alloc.free(long);
        try expectSocketResponse(alloc, cfg, long, "400 Bad Request", if (std.mem.eql(u8, route, ant)) "\"message\":\"prompt is too long: " else "\"code\":\"context_length_exceeded\",\"param\":\"messages\",\"message\":\"prompt is too long: ");
        try expectSocketResponse(alloc, cfg, long, "400 Bad Request", if (std.mem.eql(u8, route, ant)) " tokens > 19 maximum\"" else " tokens > 19 maximum: ");
        try std.testing.expect(friendly.size.prompt > 600 and friendly.size.prompt < 800); // counted on from the first 20
    };
    session.max_context = 2;
    const r3 = try handleRequest(alloc, cfg, req_oai);
    defer alloc.free(r3.body);
    try std.testing.expectEqualStrings("400 Bad Request", r3.status);
    try std.testing.expect(std.mem.indexOf(u8, r3.body, "\"type\":\"invalid_request_error\",\"code\":\"context_length_exceeded\"") != null);
}

test "Host and Origin must name localhost exactly, once" {
    const alloc = std.testing.allocator;
    const ok = [_][]const u8{
        "Host: localhost\r\n",
        "Host: LocalHost:8080\r\n",
        "Host: 127.0.0.1\r\n",
        "Host: 127.0.0.1:65535\r\n",
        "Host: [::1]:1\r\nOrigin: http://localhost:1\r\n",
        "Host: [::1]\r\nOrigin: https://127.0.0.1\r\n",
    };
    const bad = [_][]const u8{
        "",
        "Host: localhost.evil.com\r\n",
        "Host: 127.0.0.1.evil.com\r\n",
        "Host: [::1]evil\r\n",
        "Host: localhost:\r\n",
        "Host: localhost:65536\r\n",
        "Host: localhost:+80\r\n",
        "Host: localhost:8_0\r\n",
        "Host: localhost@evil.com\r\n",
        "Host: localhost\r\nHost: evil.com\r\n",
        "Host: localhost\r\nHost: localhost\r\n",
        "Host: localhost\r\nOrigin: http://localhost.evil.com\r\n",
        "Host: localhost\r\nOrigin: http://localhost/x\r\n",
        "Host: localhost\r\nOrigin: http://localhost\r\nOrigin: http://localhost\r\n",
        "Host: localhost\r\nOrigin: null\r\n",
        "Host: 127.0.0.1:8080\r\nOrigin: http://localhost:3000\r\n", // another local page
    };
    for (ok ++ bad, 0..) |hdrs, i| {
        const req = try std.mem.concat(alloc, u8, &.{ "GET /health HTTP/1.1\r\n", hdrs, "\r\n" });
        defer alloc.free(req);
        const r = try handleRequest(alloc, .{}, req);
        defer alloc.free(r.body);
        try std.testing.expectEqualStrings(if (i < ok.len) "200 OK" else "403 Forbidden", r.status);
    }
}
