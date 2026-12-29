//! Fuzz targets for what providers send: a reply's events in the three formats, errors, lists of
//! models, sign-ins. A reply stays in the chat and goes back with every later request, so the
//! next request has to be JSON whatever came, in all three formats.
const std = @import("std");
const fuzz = @import("../../../tests/broken_input/fuzz.zig");
const got = @import("got.zig");
const wire = @import("../connection/wire.zig");
const prep = @import("prep.zig");
const fault = @import("../connection/fault.zig");
const models = @import("../models/models.zig");
const oauth = @import("../sign_in/oauth.zig");
const chatgpt = @import("../sign_in/chatgpt.zig");
const Hold = @import("../keep_private/hold.zig").Hold;
const Want = @import("want.zig").Want;
const Model = @import("../models/model.zig").Model;
const Entry = @import("../models/table.zig").Entry;
const Convo = @import("../../terminal_chat/convo.zig").Convo;
const Call = @import("../../terminal_chat/convo.zig").Call;
const deep = @import("../../../server/api/formats/json_deep.zig");
const as_chat = @import("as_chat.zig");
const as_messages = @import("as_messages.zig");
const as_responses = @import("as_responses.zig");
const Allocator = std.mem.Allocator;

/// Hands each event to a format's reader, as conn.zig does.
fn Take(comptime F: type) type {
    return struct {
        g: got.Got,
        r: F.Reader = .{},
        ev: *std.heap.ArenaAllocator,

        pub fn event(t: *@This(), d: []const u8) !bool {
            defer _ = t.ev.reset(.free_all); // what an event leaves behind must not be needed later
            return t.r.event(&t.g, d);
        }
    };
}

fn send(a: Allocator, c: *const Convo, by: []const u8) !void {
    const m: Model = .{ .id = "m", .out = 64_000, .budget = true, .eyes = true };
    inline for (.{ as_chat, as_messages, as_responses }, [_]@FieldType(Entry, "format"){ .chat, .messages, .responses }) |F, f| {
        const e: Entry = .{ .id = "p", .name = "P", .url = "https://p.example", .format = f };
        var out: std.Io.Writer.Allocating = .init(a);
        const x: Want = .{ .model = &m, .entry = &e, .talk = try prep.talk(a, c, .{ .by = by, .eyes = true, .hold = &.{} }) };
        try F.send(a, &out.writer, &x);
        try fuzz.expectJson(a, out.written());
    }
}

fn reply(comptime F: type, gpa: Allocator, in: []const u8) !void {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    var ev: std.heap.ArenaAllocator = .init(gpa);
    defer ev.deinit();
    var t: Take(F) = .{ .g = .init(a, got.quiet.sink), .ev = &ev };
    t.g.ev = ev.allocator();
    var e: wire.Events = .{};
    // the pieces that the network makes of it have nothing to do with the events
    const step = 1 + std.hash.Wyhash.hash(0, in) % 200;
    var i: usize = 0;
    while (i < in.len) : (i += step) if (e.feed(a, in[i..@min(in.len, i + step)], &t) catch |err| switch (err) {
        error.BrokenOff => return, // it is refused, and asked for again
        else => return err,
    }) break;
    const g = &t.g;
    try g.flush();
    _ = g.use.all() + g.use.out;
    _ = g.wrote();
    try t.r.finish(g);
    const proof = g.proof.written();
    if (proof.len > 0) try fuzz.expectJson(a, @import("sent_back.zig").Proof.of(proof).blocks);
    if (g.search.list.items.len > 0) try fuzz.expectJson(a, try g.search.json(a));
    // into the chat, and back: to whom it came from, and to another
    var calls: std.ArrayList(Call) = .empty;
    for (g.parts.items) |p| if (p.name.len > 0) try calls.append(a, .{ .id = p.id, .name = p.name, .args = if (p.args.items.len > 0) deep.arguments(p.args.items) else "{}" });
    var c: Convo = .init(gpa);
    defer c.deinit();
    try c.add(.{ .role = .user, .content = "go" });
    try c.add(.{ .role = .assistant, .content = g.text.items, .reasoning = g.think.items, .calls = calls.items, .by = "p/m", .proof = proof });
    for (calls.items) |x| try c.add(.{ .role = .tool, .content = "done", .call_id = x.id });
    try c.add(.{ .role = .user, .content = "on" });
    // (a proof belongs to the format it came in: another provider does not get it)
    const Same = struct {
        fn f(a_: Allocator, c_: *const Convo) !void {
            const m: Model = .{ .id = "m", .out = 64_000 };
            const en: Entry = .{ .id = "p", .name = "P", .url = "https://p.example" };
            var out: std.Io.Writer.Allocating = .init(a_);
            try F.send(a_, &out.writer, &.{ .model = &m, .entry = &en, .talk = try prep.talk(a_, c_, .{ .by = "p/m" }) });
            try fuzz.expectJson(a_, out.written());
        }
    };
    try Same.f(a, &c);
    try send(a, &c, "other/m");
    // and saved and read again
    const saved = try c.toJson(a);
    try fuzz.expectJson(a, saved);
    var d: Convo = .init(gpa);
    defer d.deinit();
    try d.load(saved);
    if (d.msgs.items.len != c.msgs.items.len) return error.Invariant;
}

fn One(comptime F: type) type {
    return struct {
        fn f(_: void, gpa: Allocator, in: []const u8) anyerror!void {
            return reply(F, gpa, in);
        }
    };
}

const some = [_][]const u8{
    "\n\n",    "data: ",   "data:",                        ": x\n",                                "\r\n\r\n",            "\"index\":0",                                "\"index\":1",                   "\"index\":255",           "\"index\":256", "\"index\":4096", "\"index\":-1", "\"index\":1e14", "9223372036854775807", "1e999", "null", "{}", "[]", "\\ud83d", "\\ude00", "\\u0000", "\xff", "\u{e9}",
    "<think>", "</think>", "\"finish_reason\":\"length\"", "\"finish_reason\":\"content_filter\"", "\"signature\":\"s\"", "\"error\":{\"message\":\"m\",\"code\":429}", "\"arguments\":\"{\\\"a\\\":\"", "\"arguments\":{\"a\":1}", "\"id\":\"b\"",  "\"id\":\"\"",
};

const chat_words = some ++ [_][]const u8{
    "data: {\"choices\":[{\"delta\":{\"content\":\"a\"}}]}\n\n",                                                                                           "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"t\"}}]}\n\n",
    "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"a\",\"function\":{\"name\":\"f\",\"arguments\":\"{}\"}}]}}]}\n\n",              "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"b\",\"function\":{\"name\":\"g\"}}]}}]}\n\n",
    "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":200,\"extra_content\":{\"g\":{\"s\":\"S\"}},\"function\":{\"arguments\":\"x\"}}]}}]}\n\n", "data: {\"choices\":[{\"delta\":{\"reasoning_details\":[{\"type\":\"reasoning.text\",\"index\":0,\"text\":\"A\",\"signature\":\"s\"}]}}]}\n\n",
    "data: {\"choices\":[{\"delta\":{\"reasoning_details\":[{\"type\":\"reasoning.encrypted\",\"text\":7,\"data\":\"zz\"}]}}]}\n\n",                       "data: {\"choices\":[{\"delta\":{\"refusal\":\"no\"}}]}\n\n",
    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n",                                                                           "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":9223372036854775807,\"completion_tokens\":9223372036854775807,\"prompt_tokens_details\":{\"cached_tokens\":9223372036854775807,\"cache_write_tokens\":9223372036854775807}}}\n\n",
    "data: [DONE]\n\n",
};

test "fuzz: a reply as chat completions" {
    const seeds = [_][]const u8{
        "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\",\"content\":\"\",\"reasoning_content\":\"hm \",\"reasoning\":\"hm \"}}]}\n\ndata: {\"choices\":[{\"delta\":{\"content\":\"Look\"}}]}\n\n" ++
            "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"a\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{\\\"pa\"}}]}}]}\n\ndata: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"th\\\":1}\"}}]}}]}\n\n" ++
            "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\ndata: {\"choices\":[],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":7,\"cost\":0.25,\"prompt_tokens_details\":{\"cached_tokens\":60}}}\n\ndata: [DONE]\n\n",
        "data: {\"choices\":[{\"delta\":{\"content\":\"<think>a</think>b\"}}]}\r\n\r\ndata: {\"choices\":[{\"delta\":{\"content\":[{\"type\":\"thinking\",\"thinking\":[{\"type\":\"text\",\"text\":\"mm\"}]},{\"type\":\"text\",\"text\":\"Oui\"}]},\"finish_reason\":\"length\"}]}\n\n",
    };
    try fuzz.run("reply_chat", &seeds, .{ .iters = 600, .words = &chat_words }, {}, One(as_chat).f);
}

const message_words = some ++ [_][]const u8{
    "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":9223372036854775807,\"cache_read_input_tokens\":9223372036854775807,\"cache_creation_input_tokens\":9223372036854775807}}}\n\n",
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}}\n\n",
    "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t\",\"name\":\"f\",\"input\":{\"a\":[1]}}}\n\n",
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"redacted_thinking\",\"data\":\"zz\"}}\n\n",
    "data: {\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"text\",\"text\":\"a\"}}\n\n",
    "data: {\"type\":\"content_block_start\",\"index\":3,\"content_block\":{\"type\":\"server_tool_use\",\"id\":\"srvtoolu_1\",\"name\":\"web_search\",\"input\":{\"query\":\"q\"}}}\n\n",
    "data: {\"type\":\"content_block_stop\",\"index\":3}\n\n",
    "data: {\"type\":\"content_block_start\",\"index\":4,\"content_block\":{\"type\":\"web_search_tool_result\",\"tool_use_id\":\"srvtoolu_1\",\"content\":[{\"url\":\"https://a\",\"title\":\"b\"}]}}\n\n",
    "data: {\"type\":\"content_block_start\",\"index\":4,\"content_block\":{\"type\":\"web_search_tool_result\",\"tool_use_id\":\"srvtoolu_1\",\"content\":{\"error_code\":\"unavailable\"}}}\n\n",
    "data: {\"type\":\"content_block_delta\",\"index\":2,\"delta\":{\"type\":\"citations_delta\",\"citation\":{\"url\":\"https://a\"}}}\n\n",
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"pause_turn\",\"container\":{\"id\":\"c\"}}}\n\n",
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"t\",\"estimated_tokens\":9223372036854775807}}\n\n",
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"s\"}}\n\n",
    "data: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"b\\\":\"}}\n\n",
    "data: {\"type\":\"content_block_delta\",\"index\":3000,\"delta\":{\"type\":\"text_delta\",\"text\":\"x\"}}\n\n",
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"refusal\",\"stop_details\":{\"category\":\"c\"}},\"usage\":{\"output_tokens\":9}}\n\n",
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}\n\n",
    "data: {\"type\":\"message_stop\"}\n\n",
    "data: {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"m\"}}\n\n",
};

test "fuzz: a reply as Messages" {
    const seeds = [_][]const u8{
        "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":5,\"cache_creation\":{\"ephemeral_1h_input_tokens\":200},\"output_tokens\":1}}}\n\n" ++
            "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}}\n\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"hm\"}}\n\n" ++
            "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"sig\"}}\n\ndata: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
            "data: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"I look\"}}\n\ndata: {\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"read_file\",\"input\":{}}}\n\n" ++
            "data: {\"type\":\"content_block_delta\",\"index\":2,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"path\\\":\\\"a\\\"}\"}}\n\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":9}}\n\ndata: {\"type\":\"message_stop\"}\n\n",
        @embedFile("../testdata/search.sse"),
        @embedFile("../testdata/search_code.sse"),
        @embedFile("../testdata/search_beside.sse"),
    };
    try fuzz.run("reply_messages", &seeds, .{ .iters = 600, .words = &message_words }, {}, One(as_messages).f);
}

const response_words = some ++ [_][]const u8{
    "data: {\"type\":\"response.output_text.delta\",\"delta\":\"a\"}\n\n",
    "data: {\"type\":\"response.reasoning_summary_text.delta\",\"delta\":\"t\"}\n\n",
    "data: {\"type\":\"response.reasoning_summary_part.added\"}\n\n",
    "data: {\"type\":\"response.output_item.added\",\"item\":{\"type\":\"function_call\",\"id\":\"i\",\"call_id\":\"c\",\"name\":\"zinc.f\"}}\n\n",
    "data: {\"type\":\"response.output_item.added\",\"item\":{\"type\":\"function_call\",\"name\":\"g\"}}\n\n",
    "data: {\"type\":\"response.function_call_arguments.delta\",\"item_id\":\"i\",\"delta\":\"{\\\"a\\\"\"}\n\n",
    "data: {\"type\":\"response.function_call_arguments.delta\",\"delta\":\"x\"}\n\n",
    "data: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"function_call\",\"id\":\"i\",\"call_id\":\"c\",\"name\":\"f\",\"arguments\":\"{}\"}}\n\n",
    "data: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"reasoning\",\"encrypted_content\":\"zz\",\"summary\":[]}}\n\n",
    "data: {\"type\":\"response.refusal.delta\",\"delta\":\"no\"}\n\n",
    "data: {\"type\":\"response.incomplete\",\"response\":{\"incomplete_details\":{\"reason\":\"max_output_tokens\"}}}\n\n",
    "data: {\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"server_error\",\"message\":\"f\"}}}\n\n",
    "data: {\"type\":\"response.completed\",\"response\":{\"usage\":{\"input_tokens\":9223372036854775807,\"output_tokens\":9223372036854775807,\"input_tokens_details\":{\"cached_tokens\":9223372036854775807}}}}\n\n",
};

test "fuzz: a reply as Responses" {
    const seeds = [_][]const u8{
        "event: x\ndata: {\"type\":\"response.reasoning_summary_text.delta\",\"delta\":\"hm\"}\n\ndata: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"reasoning\",\"id\":\"r\",\"encrypted_content\":\"zz\"}}\n\n" ++
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"I look\"}\n\ndata: {\"type\":\"response.output_item.added\",\"item\":{\"type\":\"function_call\",\"id\":\"i\",\"call_id\":\"c\",\"name\":\"read_file\"}}\n\n" ++
            "data: {\"type\":\"response.function_call_arguments.delta\",\"item_id\":\"i\",\"delta\":\"{\\\"path\\\":\"}\n\ndata: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"function_call\",\"id\":\"i\",\"call_id\":\"c\",\"name\":\"read_file\",\"arguments\":\"{\\\"path\\\":\\\"a\\\"}\"}}\n\n" ++
            "data: {\"type\":\"response.completed\",\"response\":{\"usage\":{\"input_tokens\":10,\"output_tokens\":4,\"input_tokens_details\":{\"cached_tokens\":3}}}}\n\n",
    };
    try fuzz.run("reply_responses", &seeds, .{ .iters = 600, .words = &response_words }, {}, One(as_responses).f);
}

fn answerOne(_: void, gpa: Allocator, in: []const u8) !void {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]u16{ 0, 400, 429, 500 }) |st| {
        const f = try fault.of(a, st, in, .{});
        if (f.wait_s) |s| _ = s / 60 + 1;
    }
    const known = got.parse(a, in);
    if (models.read(a, in, known)) |l| {
        _ = try models.latest(a, l);
        if ((try models.front(a, l, 8, &.{"anthropic"})).len > 8) return error.Invariant;
        for (l) |*m| {
            if (m.id.len == 0) return error.Invariant;
            _ = m.effort(.{ .tokens = 700 });
            if (std.math.isNan(m.cost(.{ .fresh = 9, .read = 3, .write = 4, .hour = 5, .out = 2 }))) return error.Invariant;
            if (known) |k| {
                var x = m.*;
                try models.enrich(a, &x, k);
            }
        }
    } else |_| {}
    _ = chatgpt.Session.read(a, in);
}

test "fuzz: errors and lists of models" {
    const seeds = [_][]const u8{
        "{\"error\":{\"code\":429,\"message\":\"Provider returned error\",\"metadata\":{\"raw\":\"{\\\"error\\\":{\\\"message\\\":\\\"slow down\\\"}}\",\"provider_name\":\"X\",\"reasons\":[\"violence\"]}}}",
        "[{\"error\":{\"code\":429,\"message\":\"e\",\"status\":\"RESOURCE_EXHAUSTED\",\"details\":[{\"@type\":\"t\",\"retryDelay\":\"33.4s\"}],\"resets_in_seconds\":7}}]",
        "{\"detail\":[{\"type\":\"extra_forbidden\",\"loc\":[\"body\",\"store\"],\"msg\":\"no\"}]}",
        "{\"data\":[{\"id\":\"anthropic/claude-opus-5.6\",\"name\":\"Anthropic: Claude\",\"created\":1766600000,\"context_length\":1000000,\"architecture\":{\"input_modalities\":[\"text\",\"image\"],\"output_modalities\":[\"text\"]},\"pricing\":{\"prompt\":\"0.000004\",\"completion\":\"0.00002\"},\"top_provider\":{\"max_completion_tokens\":128000},\"reasoning\":{\"supported_efforts\":[\"low\",\"high\"],\"mandatory\":false},\"supported_parameters\":[\"tools\"]},{\"id\":\"b-7b\",\"created_at\":\"2026-12-24T00:00:00Z\",\"capabilities\":{\"effort\":{\"low\":{\"supported\":true}},\"thinking\":{\"types\":{\"adaptive\":{\"supported\":true}}}}}]}",
        "{\"m1\":{\"name\":\"M\",\"family\":\"m\",\"release_date\":\"2026-01-02\",\"tool_call\":true,\"limit\":{\"context\":100,\"output\":10},\"cost\":{\"input\":1,\"output\":2,\"tiers\":[{\"tier\":{\"size\":200000},\"input\":3}]},\"reasoning_options\":[{\"type\":\"effort\",\"values\":[\"low\"]}]},\"models\":[{\"name\":\"m1\"}]}",
        "{\"client_id\":\"c\",\"access_token\":\"a\",\"refresh_token\":\"r\",\"until\":1766600000}",
    };
    try fuzz.run("provider_json", &seeds, .{ .iters = 1000, .json = true, .words = &some }, {}, answerOne);
}

fn signOne(_: void, gpa: Allocator, in: []const u8) !void {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const cut = std.mem.indexOfScalar(u8, in, '\n') orelse in.len;
    const rest = in[@min(in.len, cut + 1)..];
    if (chatgpt.verify(a, in[0..cut], rest, "app", "n", 1766600000)) |_| return error.Invariant else |_| {} // nobody signed it
    for ([_][]const u8{ "code", "state" }) |k| if (try oauth.param(a, rest, k)) |v| {
        const again = (try oauth.param(a, try oauth.form(a, &.{.{ k, v }}), k)) orelse return error.Invariant;
        if (!std.mem.eql(u8, v, again)) return error.Invariant;
    };
    _ = try @import("../sign_in/openrouter.zig").codeOf(a, rest);
    const h: Hold = .{};
    const clean = try h.clean(a, in);
    if (!std.mem.eql(u8, clean, try h.clean(a, clean))) return error.Invariant; // a key that is cut out leaves none behind
    _ = try @import("../keep_private/reads.zig").inCommand(a, in);
    _ = try @import("../keep_private/hold.zig").search(a, in);
}

test "fuzz: sign-ins, and logins in a text" {
    const seeds = [_][]const u8{
        "{\"keys\":[{\"kid\":\"k\",\"kty\":\"RSA\",\"e\":\"AQAB\",\"n\":\"sXchDaQebHnPiGvyDOAT4saGEUetSyo9MKLOoWFsueri23bOdgWp4Dy1WlUzewbgBHod5pcM9H95GQRV3JDXboIRROSBigeC5yjU1hGzHHyXss8UDprecbAYxknTcQkhslANGRUZmdTOQ5qTRsLAt6BTYuyvVRdhS8exSZEy_c4gs_7svlJJQ4H9_NxsiIoLwAEk7-Q3UXERGYw_75IDrGA84-lA_-Ct4eTlXHBIY2EaV7t7LjJaynVJCpkv4LKjTTAumiGUIuQhrNhZLuF_RJLqHpM2kgWFLU7-VTdL1VbC2tejvcI2BlMkEpk1BzBZI0KQB0GaDWFLN-aEAw3vRw\"}]}\n" ++
            "eyJhbGciOiJSUzI1NiIsImtpZCI6ImsifQ.eyJpc3MiOiJodHRwczovL2F1dGgub3BlbmFpLmNvbSIsImF1ZCI6ImFwcCIsIm5vbmNlIjoibiIsImV4cCI6OTk5OTk5OTk5OX0.c2ln",
        "x\nhttp://localhost:4321/callback?code=c%2D2&state=s+t#x",
        "API_KEY=sk-abcdefghijklmnopqrstuvwxyz0123 and https://user:hunter2hunter@h.example/ -----BEGIN PRIVATE KEY-----\nMIIB\n-----END PRIVATE KEY-----\n.env: 3\n4:x",
    };
    try fuzz.run("sign_in", &seeds, .{ .iters = 600, .words = &(some ++ [_][]const u8{ "%", "%2", "%zz", "+", "&", "=", ".", "sk-", "ghp_", "-----BEGIN ", "PRIVATE KEY-----", "://a:b@", "\"n\":\"\"", "\"e\":\"AQ\"", "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" }) }, {}, signOne);
}

fn savedOne(_: void, gpa: Allocator, in: []const u8) !void {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    if (deep.tooDeep(in)) return;
    var c: Convo = .init(gpa);
    defer c.deinit();
    try c.load(in);
    for (c.msgs.items) |*m| {
        _ = m.said();
        if (m.proof.len > 0 and !(try std.json.validate(a, m.proof))) return; // (it is written only when it is JSON)
    }
    try fuzz.expectJson(a, try c.toJson(a));
    try send(a, &c, "p/m");
}

test "fuzz: a saved chat, read and sent on" {
    const seeds = [_][]const u8{
        "{\"thinking_budget\":700,\"messages\":[{\"role\":\"system\",\"content\":\"s\"},{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"look\"},{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,QUJD\"}}]},{\"role\":\"assistant\",\"content\":\"I look\",\"reasoning_content\":\"hm\",\"tool_calls\":[{\"id\":\"a\",\"type\":\"function\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{}\"}}],\"zinc_by\":\"p/m\",\"zinc_proof\":\"[]\"},{\"role\":\"tool\",\"content\":\"t\",\"tool_call_id\":\"a\",\"zinc_step\":{\"sum\":\"s\",\"show\":\"x\",\"ok\":true,\"ms\":3}},{\"role\":\"user\",\"content\":\"on\",\"aside\":true}]}",
    };
    try fuzz.run("saved_chat", &seeds, .{ .iters = 600, .json = true, .words = &some }, {}, savedOne);
}
