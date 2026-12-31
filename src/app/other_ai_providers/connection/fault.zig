//! What went wrong at a provider, one type for all of them: a kind, its own word and sentence,
//! how long to wait, and what Zinc does about it. Every form it comes in is read here: an
//! answer with an error's status, an error inside of a good answer, and the word a reply ended
//! with. What is not known stays unknown: nothing is guessed.
const std = @import("std");
const got = @import("../formats/got.zig");
const deep = @import("../../../server/api/formats/json_deep.zig");
const Allocator = std.mem.Allocator;

pub const Kind = enum {
    refused, // its safety system, or a filter before it
    key, // wrong, run out, or without the right
    credit, // no money, or a limit of spending
    often, // too many requests
    busy, // overloaded, or down
    long, // the chat is too long for the model
    model, // not there, retired, or closed to this account or place
    input, // something in the request that it does not take
    line, // no answer, or the connection broke
    unended, // the reply stopped without its end
    page, // no provider's answer at all: a web page, or the way to another address
    unknown,

    /// Asked again by itself: only where the same request can go well the next time.
    pub fn passes(k: Kind) bool {
        return switch (k) {
            .often, .busy, .line, .unended => true,
            else => false,
        };
    }
};

pub const Fault = struct {
    kind: Kind = .unknown,
    status: u16 = 0, // 0: inside of an answer that began well
    word: []const u8 = "", // the provider's own: "overloaded_error"
    say: []const u8 = "", // and its sentence
    why: []const u8 = "", // what a safety system took it for: "cyber"
    from: []const u8 = "", // who said it, when that is somebody behind the provider
    wait_s: ?u64 = null,
    final: bool = false, // it says that asking again does not help
};

/// What the head of the answer says of asking again.
pub const Head = struct { wait_s: ?u64 = null, again: ?bool = null };

const Word = struct { Kind, []const []const u8 };
/// The words the providers send, as they document them (type, code, status, error_type, a stop
/// reason). An error can have several: the first kind that has one of them is what it is.
const words = [_]Word{
    .{ .refused, &.{
        "refusal",          "refused",            "content_filter",     "content_policy_violation", "image_content_policy_violation", "responsibleaipolicyviolation", "cyber_policy",    "misalignment_policy_violation",
        "safety",           "recitation",         "prohibited_content", "spii",                     "blocklist",                      "image_safety",                 "content_blocked", "image_prohibited_content",
        "image_recitation", "moderation_blocked", "content_policy",
    } },
    .{ .often, &.{"openrouter_in_flight_budget"} }, // (a 402 that ends by itself)
    .{ .credit, &.{
        "insufficient_quota",                        "billing_error",        "enforced_spend_limit_reached", "credit_balance_exhausted",    "organization_spend_limit_exceeded", "project_spend_limit_exceeded", "api_key_spend_limit_exceeded", "organization_usage_limit_exceeded",
        "payment_required",                          "openrouter_key_limit", "openrouter_guardrail_budget",  "openrouter_workspace_budget", "openrouter_credits",                "quota_exceeded",               "billing_wallet_depleted",      "insufficient_balance",
        "subscription_sharing_usage_limit_exceeded", "usage_limit_reached",
    } },
    .{ .long, &.{ "context_length_exceeded", "request_too_large", "payload_too_large", "string_too_long", "model_context_window_exceeded", "exceed_context_size_error", "3059" } },
    .{ .model, &.{ "model_not_found", "invalid_model", "1500", "model_decommissioned", "model_deprecated", "deploymentnotfound", "not_found_error", "not_found", "unsupported_country_region_territory", "model_not_available", "model_not_supported" } },
    .{ .key, &.{
        "authentication_error", "authentication",                         "invalid_api_key",                   "unauthenticated",                  "permission_error",                          "permission_denied",                        "invalid_authentication", "token_expired",
        "ip_not_authorized",    "subscription_sharing_user_not_eligible", "subscription_sharing_invalid_user", "chatpass_v2_scope_not_authorized", "chatpass_v2_invalid_authorization_context", "subscription_sharing_route_not_supported",
    } },
    .{ .busy, &.{
        "overloaded_error", "server_is_overloaded",  "service_unavailable_error", "service_unavailable",     "provider_overloaded",                    "provider_unavailable",                  "unavailable",                  "api_error",
        "server_error",     "internal_server_error", "internal_error",            "internal",                "server",                                 "timeout",                               "timeout_error",                "deadline_exceeded",
        "3505",             "3801",                  "1000",                      "engine_overloaded_error", "subscription_sharing_usage_unavailable", "subscription_sharing_user_unavailable", "insufficient_system_resource", "capacity_exceeded",
    } },
    .{ .often, &.{ "rate_limit_error", "rate_limit_exceeded", "rate_limited", "slow_down", "resource_exhausted", "too_many_requests", "ramp_limit_exceeded", "openrouter_guardrail_rate_limit", "1300" } },
    .{ .unended, &.{ "aborted", "malformed_function_call", "malformed_tool_call", "malformed_response", "error" } },
    .{ .input, &.{
        "invalid_request", "unsupported_parameter", "unsupported_value",        "invalid_json_schema", "invalid_encrypted_content", "unprocessable",                 "invalid_image",             "image_too_large",
        "image_too_small", "image_download_failed", "unsupported_image_format", "parameter_unknown",   "out_of_range",              "compaction_model_incompatible", "missing_thought_signature", "subscription_sharing_unsupported_capability",
        "invalid_prompt",  "3051",                  "3054",
    } },
};

/// Sentences of those that send no word of their own, or one for everything.
const sayings = [_]struct { Kind, []const []const u8 }{
    .{ .refused, &.{ "content management policy", "content filter", "content policy", "usage polic", "safety system", "safety filter", "safety polic", "prohibited content", "request blocked:", "flagged as", "was flagged" } },
    .{ .credit, &.{ "insufficient balance", "insufficient credit", "out of credit", "credit balance", "more credits", "spend limit", "spending limit", "usage limits: " } },
    .{ .long, &.{ "maximum context", "context length", "context window", "prompt is too long", "exceeds the context", "exceeds the maximum number of tokens", "too many tokens", "exceed_context_size" } },
    .{ .key, &.{ "api key not valid", "incorrect api key", "invalid api key", "api key expired", "no auth credentials" } },
    .{ .model, &.{ "is not a valid model", "model not found", "decommissioned", "does not exist or you do not have access", "model is not available in your" } },
};

/// An error's body, in any of the forms they come in. `status` 0: it stood inside of an answer.
pub fn of(a: Allocator, status: u16, body: []const u8, head: Head) Allocator.Error!Fault {
    var r: Read = .{ .a = a, .f = .{ .status = status, .wait_s = head.wait_s, .final = head.again == false } };
    if (page(body)) |t| switch (status) { // (413 and 5xx say what it is also with a page; a proxy uses the others)
        0, 200, 401, 403, 404, 405, 407, 451, 511 => {
            r.f.kind = .page;
            r.f.say = t;
            return r.f;
        },
        else => {},
    };
    if (status >= 300 and status < 400) {
        r.f.kind = .page;
        return r.f;
    }
    if (!deep.tooDeep(body)) if (std.json.parseFromSliceLeaky(std.json.Value, a, body, .{})) |v| try r.value(v) else |_| {};
    return r.done();
}

/// The title of a web page; null: it is none.
pub fn page(body: []const u8) ?[]const u8 {
    const s = std.mem.trimStart(u8, body, " \t\r\n\xef\xbb\xbf");
    for ([_][]const u8{ "<!doctype", "<html", "<head", "<body" }) |x| {
        if (std.ascii.startsWithIgnoreCase(s, x)) break;
    } else return null;
    const at = std.ascii.findIgnoreCase(s, "<title") orelse return "";
    const from = (std.mem.indexOfScalarPos(u8, s, at, '>') orelse return "") + 1;
    return std.mem.trim(u8, s[from .. std.mem.indexOfScalarPos(u8, s, from, '<') orelse return ""], " \t\r\n");
}

/// A reply's last word that is no good end ("content_filter"). Null: nothing is wrong.
pub fn ended(word: []const u8) ?Kind {
    for (words) |w| if (has(w[1], word)) return switch (w[0]) {
        .refused, .busy, .unended => w[0],
        else => null,
    };
    return null;
}

const Read = struct {
    a: Allocator,
    f: Fault,
    all: std.ArrayList([]const u8) = .empty, // every word it has for it

    fn value(r: *Read, v: std.json.Value) Allocator.Error!void {
        const o = switch (v) {
            .object => |o| o,
            .array => |l| return if (l.items.len > 0) r.value(l.items[0]), // Google
            .string => |s| {
                if (r.f.say.len == 0) r.f.say = s;
                return;
            },
            else => return,
        };
        // deepest first: an answer that failed, an error, what is behind it
        if (o.get("response")) |x| if (x == .object) return r.value(x);
        for ([_][]const u8{ "error_type", "limit_source" }) |k| try r.word(got.str(o, k));
        if (o.get("error")) |e| if (e != .null) return r.one(if (e == .object) e.object else {
            try r.value(e);
            return r.one(o);
        });
        for (got.list(o, "choices")) |c| if (c == .object) if (got.obj(c.object, "error")) |e| return r.one(e);
        try r.one(o);
    }

    fn one(r: *Read, e: got.Obj) Allocator.Error!void {
        for ([_][]const u8{ "error_type", "code", "type", "status", "reason" }) |k| try r.word(got.str(e, k));
        if (got.int(e, "code")) |n| { // 429, or a number of its own (Mistral: 1300)
            if (n >= 400 and n < 600) {
                if (r.f.status == 0) r.f.status = @intCast(n);
            } else try r.word(try std.fmt.allocPrint(r.a, "{d}", .{n}));
        }
        if (r.f.say.len == 0) for ([_][]const u8{ "message", "error", "detail", "msg" }) |k| {
            if (r.f.say.len == 0) r.f.say = got.str(e, k);
        };
        for (got.list(e, "detail")) |x| if (x == .object and r.f.say.len == 0) { // Mistral: [{loc, msg}]
            const l = got.list(x.object, "loc");
            const at = if (l.len > 0 and l[l.len - 1] == .string) l[l.len - 1].string else "";
            r.f.say = if (at.len > 0) try std.fmt.allocPrint(r.a, "{s}: {s}", .{ at, got.str(x.object, "msg") }) else got.str(x.object, "msg");
        };
        if (got.obj(e, "innererror")) |x| try r.word(got.str(x, "code")); // Azure
        if (got.obj(e, "details")) |x| try r.word(got.str(x, "error_code")); // Anthropic
        for (got.list(e, "details")) |x| if (x == .object) { // Google
            const d = got.str(x.object, "retryDelay");
            if (d.len > 1 and d[d.len - 1] == 's' and r.f.wait_s == null) r.f.wait_s = seconds(d[0 .. d.len - 1]);
        };
        if (got.int(e, "resets_in_seconds")) |n| if (r.f.wait_s == null) { // a ChatGPT plan
            r.f.wait_s = n;
        };
        if (got.obj(e, "metadata")) |m| try r.behind(m);
    }

    /// OpenRouter: who was asked, and what they said.
    fn behind(r: *Read, m: got.Obj) Allocator.Error!void {
        for ([_][]const u8{ "error_type", "limit_source", "provider_code", "reason" }) |k| try r.word(got.str(m, k));
        r.f.from = got.str(m, "provider_name");
        const why = got.list(m, "reasons"); // its moderation
        if (why.len > 0 and why[0] == .string) {
            try r.word("content_policy_violation");
            r.f.why = why[0].string;
        }
        if (m.get("raw")) |raw| {
            var in: Read = .{ .a = r.a, .f = .{} };
            if (raw == .string and !deep.tooDeep(raw.string)) {
                if (std.json.parseFromSliceLeaky(std.json.Value, r.a, raw.string, .{})) |v| try in.value(v) else |_| in.f.say = raw.string;
            } else if (raw != .string) try in.value(raw);
            if (in.f.say.len > 0) r.f.say = in.f.say;
            for (in.all.items) |w| try r.word(w);
        }
    }

    fn word(r: *Read, w: []const u8) Allocator.Error!void {
        if (w.len > 0 and w.len < 80) try r.all.append(r.a, w);
    }

    fn done(r: *Read) Fault {
        var f = r.f;
        f.kind = kind: {
            for (words) |w| for (r.all.items) |x| if (has(w[1], x)) {
                f.word = x;
                // "invalid_prompt" is a policy's or a mistake's, "not found" and "invalid" are said of anything
                if (w[0] == .input or w[0] == .model or w[0] == .key or w[0] == .often) if (said(f)) |k| break :kind k;
                break :kind w[0];
            };
            if (r.all.items.len > 0) f.word = r.all.items[0];
            if (said(f)) |k| break :kind k;
            break :kind switch (f.status) {
                401, 403, 407 => .key,
                402 => .credit,
                408, 409, 425, 498, 500, 502...504, 520...530 => .busy,
                413 => .long,
                429 => if (std.ascii.findIgnoreCase(f.say, "capacity") != null) .busy else .often,
                400, 415, 422 => if (f.say.len > 0) .input else .unknown,
                404 => if (std.ascii.findIgnoreCase(f.say, "model") != null) .model else .unknown,
                else => .unknown,
            };
        };
        if (f.kind == .busy and f.status == 429 and std.mem.startsWith(u8, f.word, "rate")) f.kind = .often;
        if (f.kind == .refused and f.why.len == 0 and !std.mem.eql(u8, f.word, "refusal")) f.why = f.word;
        return f;
    }

    fn said(f: Fault) ?Kind {
        switch (f.status) {
            0, 400, 403, 404, 413, 422, 429, 451 => {},
            else => return null,
        }
        for (sayings) |s| for (s[1]) |x| if (std.ascii.findIgnoreCase(f.say, x) != null) return s[0];
        return null;
    }
};

fn has(list: []const []const u8, w: []const u8) bool {
    for (list) |x| if (std.ascii.eqlIgnoreCase(x, w)) return true;
    return false;
}

/// "34" and "0.5"
pub fn seconds(s: []const u8) ?u64 {
    const x = std.fmt.parseFloat(f64, std.mem.trim(u8, s, " ")) catch return null;
    return if (x >= 0 and x < 1e9) @intFromFloat(@ceil(x)) else null;
}

test "fault: what the providers send, each for what it is" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const E = struct { Kind, u16, []const u8, []const u8 }; // kind, status, body, its sentence
    for ([_]E{
        // Anthropic Messages
        .{ .key, 401, "{\"type\":\"error\",\"error\":{\"type\":\"authentication_error\",\"message\":\"invalid x-api-key\"}}", "invalid x-api-key" },
        .{ .key, 403, "{\"type\":\"error\",\"error\":{\"type\":\"permission_error\",\"message\":\"no access\"}}", "no access" },
        .{ .credit, 402, "{\"type\":\"error\",\"error\":{\"type\":\"billing_error\",\"message\":\"b\"}}", "b" },
        .{ .credit, 400, "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"Your credit balance is too low to access the Anthropic API.\"}}", "Your credit balance is too low to access the Anthropic API." },
        .{ .credit, 429, "{\"type\":\"error\",\"error\":{\"type\":\"rate_limit_error\",\"message\":\"You have reached\",\"details\":{\"error_code\":\"enforced_spend_limit_reached\"}}}", "You have reached" },
        .{ .often, 429, "{\"type\":\"error\",\"error\":{\"type\":\"rate_limit_error\",\"message\":\"r\"}}", "r" },
        .{ .busy, 529, "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}", "Overloaded" },
        .{ .busy, 0, "{\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"Internal\"}}", "Internal" },
        .{ .long, 400, "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"prompt is too long: 208310 tokens > 200000 maximum\"}}", "prompt is too long: 208310 tokens > 200000 maximum" },
        .{ .long, 413, "{\"type\":\"error\",\"error\":{\"type\":\"request_too_large\",\"message\":\"m\"}}", "m" },
        .{ .model, 404, "{\"type\":\"error\",\"error\":{\"type\":\"not_found_error\",\"message\":\"model: claude-x\"}}", "model: claude-x" },
        .{ .input, 400, "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"tools.0: bad\"}}", "tools.0: bad" },
        // OpenAI, both formats
        .{ .key, 401, "{\"error\":{\"message\":\"Incorrect API key provided\",\"type\":\"invalid_request_error\",\"code\":\"invalid_api_key\"}}", "Incorrect API key provided" },
        .{ .credit, 429, "{\"error\":{\"message\":\"q\",\"type\":\"insufficient_quota\",\"code\":\"credit_balance_exhausted\"}}", "q" },
        .{ .credit, 429, "{\"error\":{\"message\":\"p\",\"type\":\"insufficient_quota\",\"code\":\"project_spend_limit_exceeded\"}}", "p" },
        .{ .often, 429, "{\"error\":{\"message\":\"s\",\"type\":\"rate_limit_error\",\"code\":\"slow_down\"}}", "s" },
        .{ .busy, 503, "{\"error\":{\"message\":\"o\",\"type\":\"service_unavailable_error\",\"code\":\"server_is_overloaded\"}}", "o" },
        .{ .long, 400, "{\"error\":{\"message\":\"l\",\"type\":\"invalid_request_error\",\"code\":\"context_length_exceeded\"}}", "l" },
        .{ .model, 404, "{\"error\":{\"message\":\"The model `x` does not exist\",\"type\":\"invalid_request_error\",\"code\":\"model_not_found\"}}", "The model `x` does not exist" },
        .{ .model, 403, "{\"error\":{\"message\":\"Country not supported\",\"type\":\"request_forbidden\",\"code\":\"unsupported_country_region_territory\"}}", "Country not supported" },
        .{ .input, 400, "{\"error\":{\"message\":\"u\",\"type\":\"invalid_request_error\",\"code\":\"unsupported_parameter\",\"param\":\"x\"}}", "u" },
        .{ .refused, 400, "{\"error\":{\"message\":\"c\",\"type\":\"invalid_request_error\",\"code\":\"cyber_policy\"}}", "c" },
        .{ .refused, 403, "{\"error\":{\"message\":\"m\",\"type\":\"invalid_request_error\",\"code\":\"misalignment_policy_violation\"}}", "m" },
        .{ .refused, 400, "{\"error\":{\"message\":\"Invalid prompt: your prompt was flagged as potentially violating our usage policy.\",\"code\":\"invalid_prompt\"}}", "Invalid prompt: your prompt was flagged as potentially violating our usage policy." },
        .{ .input, 400, "{\"error\":{\"message\":\"Invalid prompt: an item has no type.\",\"code\":\"invalid_prompt\"}}", "Invalid prompt: an item has no type." },
        .{ .refused, 0, "{\"type\":\"error\",\"code\":\"cyber_policy\",\"message\":\"stopped\",\"sequence_number\":3}", "stopped" },
        .{ .busy, 0, "{\"type\":\"response.failed\",\"response\":{\"status\":\"failed\",\"error\":{\"code\":\"server_error\",\"message\":\"f\"}}}", "f" },
        .{ .key, 401, "{\"detail\":\"Could not validate\"}", "Could not validate" }, // a ChatGPT plan's door
        .{ .credit, 429, "{\"error\":{\"code\":\"subscription_sharing_usage_limit_exceeded\",\"message\":\"u\"}}", "u" },
        // OpenRouter, its word in any of its three places
        .{ .refused, 403, "{\"error\":{\"code\":403,\"message\":\"Provider returned error\",\"metadata\":{\"error_type\":\"content_policy_violation\",\"provider_name\":\"Google\"}}}", "Provider returned error" },
        .{ .refused, 403, "{\"error\":{\"code\":403,\"message\":\"flagged\",\"metadata\":{\"reasons\":[\"violence\"],\"flagged_input\":\"...\",\"provider_name\":\"OpenAI\"}}}", "flagged" },
        .{ .refused, 403, "{\"error\":{\"code\":403,\"message\":\"Request blocked: prompt injection patterns detected\",\"metadata\":{\"patterns\":[\"x\"]}}}", "Request blocked: prompt injection patterns detected" },
        .{ .credit, 402, "{\"error\":{\"code\":402,\"message\":\"This request requires more credits\",\"metadata\":{\"limit_source\":\"openrouter_credits\"}}}", "This request requires more credits" },
        .{ .credit, 403, "{\"error\":{\"code\":403,\"message\":\"Key limit exceeded\",\"metadata\":{\"limit_source\":\"openrouter_key_limit\"}}}", "Key limit exceeded" },
        .{ .often, 402, "{\"error\":{\"code\":402,\"message\":\"in flight\",\"metadata\":{\"reason\":\"in_flight_budget_exhausted\",\"limit_source\":\"openrouter_in_flight_budget\"}}}", "in flight" },
        .{ .often, 0, "{\"id\":\"g\",\"error\":{\"code\":429,\"message\":\"Rate limit exceeded\",\"metadata\":{\"error_type\":\"rate_limit_exceeded\"}},\"choices\":[{\"index\":0,\"delta\":{\"content\":\"\"},\"finish_reason\":\"error\"}]}", "Rate limit exceeded" },
        .{ .busy, 0, "{\"choices\":[{\"finish_reason\":\"error\",\"error\":{\"code\":502,\"message\":\"Provider disconnected\",\"metadata\":{\"error_type\":\"provider_unavailable\"}}}]}", "Provider disconnected" },
        .{ .key, 0, "{\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"server_error\",\"message\":\"Invalid credentials\"},\"error_type\":\"authentication\"}}", "Invalid credentials" },
        .{ .often, 429, "{\"error\":{\"message\":\"Provider returned error\",\"code\":429,\"metadata\":{\"raw\":\"{\\\"error\\\":{\\\"message\\\":\\\"slow down\\\"}}\"}}}", "slow down" },
        // Google
        .{ .key, 400, "[{\"error\":{\"code\":400,\"message\":\"API key not valid. Please pass a valid API key.\",\"status\":\"INVALID_ARGUMENT\"}}]", "API key not valid. Please pass a valid API key." },
        .{ .often, 429, "[{\"error\":{\"code\":429,\"message\":\"e\",\"status\":\"RESOURCE_EXHAUSTED\",\"details\":[{\"@type\":\"t\",\"retryDelay\":\"33.4s\"}]}}]", "e" },
        .{ .busy, 503, "{\"error\":{\"code\":503,\"message\":\"The model is overloaded\",\"status\":\"UNAVAILABLE\"}}", "The model is overloaded" },
        .{ .long, 400, "{\"error\":{\"code\":400,\"message\":\"The input token count (1100000) exceeds the maximum number of tokens allowed (1048576).\",\"status\":\"INVALID_ARGUMENT\"}}", "The input token count (1100000) exceeds the maximum number of tokens allowed (1048576)." },
        .{ .refused, 0, "{\"error\":{\"code\":\"prohibited_content\",\"message\":\"b\"}}", "b" },
        // Mistral, DeepSeek, xAI, Groq, Azure
        .{ .key, 401, "{\"detail\":\"Invalid API Key\"}", "Invalid API Key" },
        .{ .credit, 402, "{\"object\":\"error\",\"message\":\"Out of credits.\",\"type\":\"billing_wallet_depleted\",\"code\":\"2308\",\"raw_status_code\":402}", "Out of credits." },
        .{ .often, 429, "{\"object\":\"error\",\"message\":\"Rate limit exceeded\",\"type\":\"rate_limited\",\"code\":\"1300\"}", "Rate limit exceeded" },
        .{ .busy, 429, "{\"object\":\"error\",\"message\":\"Not enough capacity available for this request, please retry later.\",\"code\":\"3505\"}", "Not enough capacity available for this request, please retry later." },
        .{ .long, 400, "{\"object\":\"error\",\"message\":\"Prompt contains 1 tokens\",\"code\":\"3059\"}", "Prompt contains 1 tokens" },
        .{ .model, 400, "{\"object\":\"error\",\"message\":\"Invalid model: x\",\"type\":\"invalid_model\",\"code\":\"1500\"}", "Invalid model: x" },
        .{ .input, 422, "{\"detail\":[{\"type\":\"extra_forbidden\",\"loc\":[\"body\",\"store\"],\"msg\":\"Extra inputs are not permitted\"}]}", "store: Extra inputs are not permitted" },
        .{ .credit, 402, "{\"error\":{\"message\":\"Insufficient Balance\",\"type\":\"unknown_error\",\"code\":\"invalid_request_error\"}}", "Insufficient Balance" },
        .{ .key, 400, "{\"code\":\"Client specified an invalid argument\",\"error\":\"Incorrect API key provided: xa***\"}", "Incorrect API key provided: xa***" },
        .{ .model, 400, "{\"error\":{\"message\":\"The model has been decommissioned\",\"type\":\"invalid_request_error\",\"code\":\"model_decommissioned\"}}", "The model has been decommissioned" },
        .{ .refused, 400, "{\"error\":{\"message\":\"The response was filtered\",\"type\":null,\"param\":\"prompt\",\"code\":\"content_filter\",\"status\":400,\"innererror\":{\"code\":\"ResponsibleAIPolicyViolation\"}}}", "The response was filtered" },
        // on this computer, and what nobody has seen before
        .{ .long, 400, "{\"error\":{\"code\":400,\"message\":\"the request exceeds the available context size\",\"type\":\"exceed_context_size_error\"}}", "the request exceeds the available context size" },
        .{ .unknown, 418, "{\"error\":{\"message\":\"I am a teapot\",\"type\":\"teapot\"}}", "I am a teapot" },
        .{ .unknown, 0, "{\"error\":\"boom\"}", "boom" },
        .{ .unknown, 400, "<html>", "" },
        .{ .page, 403, "\n<!DOCTYPE html><html><head><title lang=en>\n Access blocked </title></head><body>Ask IT</body></html>", "Access blocked" },
        .{ .page, 0, "<html><body>hi</body></html>", "" },
        .{ .page, 302, "", "" },
        .{ .long, 413, "<html><head><title>413</title></head></html>", "" },
        .{ .busy, 502, "<html>", "" },
    }) |x| {
        const f = try of(a, x[1], x[2], .{});
        std.testing.expectEqual(x[0], f.kind) catch |e| {
            std.debug.print("{s}\n", .{x[2]});
            return e;
        };
        try std.testing.expectEqualStrings(x[3], f.say);
    }
}

test "fault: who, why, and how long" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var f = try of(a, 403, "{\"error\":{\"code\":403,\"message\":\"m\",\"metadata\":{\"reasons\":[\"violence\"],\"provider_name\":\"OpenAI\"}}}", .{});
    try std.testing.expect(std.mem.eql(u8, f.from, "OpenAI") and std.mem.eql(u8, f.why, "violence"));
    f = try of(a, 429, "{\"error\":{\"status\":\"RESOURCE_EXHAUSTED\",\"details\":[{\"retryDelay\":\"33.4s\"}]}}", .{});
    try std.testing.expectEqual(@as(?u64, 34), f.wait_s);
    f = try of(a, 429, "{\"error\":{\"status\":\"RESOURCE_EXHAUSTED\",\"details\":[{\"retryDelay\":\"33.4s\"}]}}", .{ .wait_s = 5, .again = false });
    try std.testing.expect(f.wait_s.? == 5 and f.final);
    const open: [300]u8 = @splat('[');
    try std.testing.expect((try of(a, 500, &open, .{})).kind == .busy);
    try std.testing.expect(ended("content_filter") == .refused and ended("SAFETY") == .refused and ended("insufficient_system_resource") == .busy and ended("aborted") == .unended);
    for ([_][]const u8{ "stop", "tool_calls", "length", "end_turn", "STOP", "MAX_TOKENS", "" }) |w| try std.testing.expect(ended(w) == null);
    for (std.enums.values(Kind)) |k| try std.testing.expectEqual(k == .often or k == .busy or k == .line or k == .unended, k.passes());
}
