//! What a request asks for: how long, how random, what to think, and which of it is wrong.
const std = @import("std");
pub const chat = @import("../../engine/tokenizer/chat.zig");
pub const stops = @import("../../engine/text_generation/choosing_words/stops.zig");
const grammar_req = @import("../../engine/text_generation/answer_format/grammar_req.zig");
const turn_mode = @import("agent/turn_mode.zig");
const sampler = @import("../../engine/text_generation/choosing_words/sampler.zig");
const http = @import("http.zig");

pub const ReqGenParams = struct {
    max_tokens: usize,
    sample: sampler.SampleParams,
    stops: []const []const u8 = &.{}, // request stop strings (point into the request JSON)
    seed: ?u64 = null,
    include_usage: bool = false,
    timings_per_token: bool = false,
    raw_reasoning: bool = false,
    no_tools: bool = false, // tool_choice none: no call reaches the client
    single_call: bool = false, // parallel_tool_calls:false / disable_parallel_tool_use:true
    once: bool = false, // zinc_once: nobody goes on with this chat once it is answered (docs/28)
    background: bool = false, // zinc_background: held while any other request is answered
    chat: u32 = 0, // whose words these are (chatMark)
};

/// The mark of chat `id` in what is kept of it (forget.zig); 0: of none that is known.
pub fn chatMark(id: []const u8) u32 {
    return if (id.len == 0) 0 else @import("../../engine/chats/conv_store.zig").chatKey(id);
}

/// Chat options this server cannot honor: n above 1, max_tokens of 0 or less
/// (-1 is llama.cpp's "no limit"), and sampling fields that are no numbers.
pub fn paramError(root: ?std.json.ObjectMap) ?anyerror {
    const obj = root orelse return null;
    if (obj.get("n")) |n| if (n != .null and !(n == .integer and n.integer == 1)) return error.UnsupportedN;
    for ([_][]const u8{ "max_tokens", "max_completion_tokens", "max_output_tokens" }) |k| {
        if (obj.get(k)) |v| if (v != .null) {
            if (v != .integer or !(v.integer == -1 or v.integer >= 1)) return error.InvalidMaxTokens;
        };
    }
    // a client that meant to set one must not be served the default without a word
    inline for (.{ "temperature", "top_p", "min_p", "presence_penalty", "frequency_penalty", "repetition_penalty" }) |k| {
        if (obj.get(k)) |v| if (v != .null and v != .integer and v != .float) return badSampling(k ++ " must be a number");
    }
    // (top_k -1 is "off" for many clients; a seed past 63 bits comes as a number_string)
    if (obj.get("top_k")) |v| if (v != .null and v != .integer) return badSampling("top_k must be a whole number");
    if (obj.get("seed")) |v| if (v != .null and seedOf(v) == null) return badSampling("seed must be a whole number");
    return null;
}

fn seedOf(v: std.json.Value) ?u64 {
    return switch (v) {
        .integer => |i| @bitCast(i),
        .number_string => |n| std.fmt.parseInt(u64, n, 10) catch null,
        else => null,
    };
}

fn badSampling(comptime what: []const u8) anyerror {
    http.sampling_fault = what;
    return error.InvalidSampling;
}

/// Sampling for one request by turn mode (turn_mode.zig): harness turns fill
/// unset fields from generation_config over the Qwen mode defaults; API turns
/// keep the client's fields over the neutral base (effectiveClient), and only a
/// client that sent nothing gets default_sample over the mode defaults.
pub fn applySample(p: sampler.SampleParams, default_sample: sampler.SampleParams, thinking: bool, tools_present: bool, feats: turn_mode.Features) sampler.SampleParams {
    const mode_defaults = sampler.modelDefaults(thinking, tools_present);
    return if (feats.zinc_defaults) sampler.effectiveOver(p, sampler.effectiveOver(default_sample, mode_defaults)) else sampler.effectiveClient(p, sampler.effectiveOver(default_sample, mode_defaults));
}

pub fn parseGenParams(alloc: std.mem.Allocator, body: []const u8, default_max: usize, default_sample: sampler.SampleParams) ReqGenParams {
    // fields a client sends win verbatim; the rest start from the server defaults.
    // Given-tracking (SamplerParams.given) records only what THIS client sent (the
    // seeded default_sample's bits are cleared), so effectiveClient can apply the
    // /v1 rule afterwards.
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch return genParams(null, default_max, default_sample);
    defer parsed.deinit();
    return genParams(if (parsed.value == .object) parsed.value.object else null, default_max, default_sample);
}

/// parseGenParams over a body parsed already (null: not an object).
pub fn genParams(root: ?std.json.ObjectMap, default_max: usize, default_sample: sampler.SampleParams) ReqGenParams {
    var out = ReqGenParams{ .max_tokens = default_max, .sample = default_sample };
    out.sample.given = 0;
    const obj = root orelse return out;
    const pol = grammar_req.toolPolicy(obj);
    out.no_tools = pol.no_tools;
    out.single_call = pol.single_call;
    if (obj.get("stream_options")) |options| {
        if (options == .object) {
            if (options.object.get("include_usage")) |usage| out.include_usage = usage == .bool and usage.bool;
        }
    }
    if (obj.get("timings_per_token")) |v| out.timings_per_token = v == .bool and v.bool;
    if (obj.get("reasoning_format")) |v| out.raw_reasoning = v == .string and std.mem.eql(u8, v.string, "none");
    // the first one given as a number (null skips); the context bounds any size
    for ([_][]const u8{ "max_tokens", "max_completion_tokens", "max_output_tokens", "n_predict" }) |k| {
        const mt = obj.get(k) orelse continue;
        if (mt != .integer) continue;
        if (mt.integer == -1) out.max_tokens = std.math.maxInt(usize);
        if (mt.integer > 0) out.max_tokens = @intCast(mt.integer);
        break;
    }
    if (obj.get("n_predict")) |v| {
        if (v == .integer and v.integer == 0) out.max_tokens = 0;
    }
    if (obj.get("temperature")) |t| if (t != .null) {
        const tf: f32 = switch (t) {
            .float => @floatCast(t.float),
            .integer => @floatFromInt(t.integer),
            else => 0.0,
        };
        out.sample.temperature = std.math.clamp(tf, 0.0, 2.0);
        out.sample.given |= sampler.SampleParams.given_temperature;
    };
    if (obj.get("top_p")) |tp| if (tp != .null) {
        const pf: f32 = switch (tp) {
            .float => @floatCast(tp.float),
            .integer => @floatFromInt(tp.integer),
            else => 0.95,
        };
        out.sample.top_p = std.math.clamp(pf, 0.05, 1.0);
        out.sample.given |= sampler.SampleParams.given_top_p;
    };
    if (obj.get("min_p")) |mp| if (mp != .null) {
        const f: f32 = switch (mp) {
            .float => @floatCast(mp.float),
            .integer => @floatFromInt(mp.integer),
            else => 0,
        };
        out.sample.min_p = std.math.clamp(f, 0.0, 1.0);
        out.sample.given |= sampler.SampleParams.given_min_p;
    };
    // repetition guards (OpenAI's presence/frequency, HF's multiplicative repetition):
    // accepted on every API (OpenAI, Anthropic, Responses) as extension fields; signals
    // other than temperature/top_p/top_k (Anthropic's own sampling) stay off here.
    // (zinc_chat: the stored chat, when the terminal goes by another name for its workspace)
    for ([_][]const u8{ "zinc_conversation", "zinc_chat" }) |k| if (obj.get(k)) |v| if (v == .string and v.string.len > 0) {
        out.chat = chatMark(v.string);
    };
    if (obj.get("zinc_once")) |v| out.once = v == .bool and v.bool;
    if (obj.get("zinc_background")) |v| out.background = v == .bool and v.bool;
    if (obj.get("zinc_no_dash")) |v| out.sample.no_dash = v == .bool and v.bool; // engine/text_generation/choosing_words/dash.zig
    if (obj.get("presence_penalty")) |v| if (v != .null) {
        const f: f32 = switch (v) {
            .float => @floatCast(v.float),
            .integer => @floatFromInt(v.integer),
            else => 0,
        };
        out.sample.presence_penalty = std.math.clamp(f, -2.0, 2.0);
        out.sample.given |= sampler.SampleParams.given_presence;
    };
    if (obj.get("frequency_penalty")) |v| if (v != .null) {
        const f: f32 = switch (v) {
            .float => @floatCast(v.float),
            .integer => @floatFromInt(v.integer),
            else => 0,
        };
        out.sample.frequency_penalty = std.math.clamp(f, -2.0, 2.0);
        out.sample.given |= sampler.SampleParams.given_frequency;
    };
    if (obj.get("repetition_penalty")) |v| if (v != .null) {
        const f: f32 = switch (v) {
            .float => @floatCast(v.float),
            .integer => @floatFromInt(v.integer),
            else => 1,
        };
        out.sample.repetition_penalty = std.math.clamp(f, 0.0, 2.0);
        out.sample.given |= sampler.SampleParams.given_repetition;
    };
    if (obj.get("seed")) |sd| out.seed = seedOf(sd);
    if (obj.get("top_k")) |tk| {
        if (tk == .integer) {
            out.sample.top_k = @intCast(std.math.clamp(tk.integer, 0, 1 << 20)); // 0 and less: off
            out.sample.given |= sampler.SampleParams.given_top_k;
        }
    }
    return out;
}

fn paramErrOf(alloc: std.mem.Allocator, body: []const u8) ?anyerror {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch return null;
    defer parsed.deinit();
    return paramError(if (parsed.value == .object) parsed.value.object else null);
}

test "paramError: n, max-token fields, and every sampling field's type" {
    const a = std.testing.allocator;
    try std.testing.expect(paramError(null) == null);
    for ([_][]const u8{
        "{}",                           "null", // not an object reads as no fields
        "{\"n\":1}",                    "{\"n\":null}",
        "{\"max_tokens\":-1}",          "{\"max_tokens\":1}",
        "{\"max_tokens\":null}",        "{\"max_completion_tokens\":5}",
        "{\"max_output_tokens\":-1}",   "{\"temperature\":0.7}",
        "{\"temperature\":2}",          "{\"temperature\":null}",
        "{\"top_p\":1}",                "{\"top_p\":null}",
        "{\"min_p\":0.1}",              "{\"presence_penalty\":-2}",
        "{\"frequency_penalty\":null}", "{\"repetition_penalty\":1.5}",
        "{\"top_k\":0}",                "{\"top_k\":20}",
        "{\"seed\":-1}",                "{\"seed\":42}",
        "{\"n_predict\":0}",
    }) |body| try std.testing.expect(paramErrOf(a, body) == null);
    const bad = [_]struct { []const u8, anyerror }{
        .{ "{\"n\":2}", error.UnsupportedN },
        .{ "{\"n\":1.0}", error.UnsupportedN },
        .{ "{\"n\":\"1\"}", error.UnsupportedN },
        .{ "{\"max_tokens\":0}", error.InvalidMaxTokens },
        .{ "{\"max_tokens\":-2}", error.InvalidMaxTokens },
        .{ "{\"max_tokens\":1.5}", error.InvalidMaxTokens },
        .{ "{\"max_completion_tokens\":0}", error.InvalidMaxTokens },
        .{ "{\"max_output_tokens\":\"5\"}", error.InvalidMaxTokens },
        .{ "{\"temperature\":\"hot\"}", error.InvalidSampling },
        .{ "{\"top_p\":true}", error.InvalidSampling },
        .{ "{\"min_p\":\"x\"}", error.InvalidSampling },
        .{ "{\"presence_penalty\":false}", error.InvalidSampling },
        .{ "{\"frequency_penalty\":{}}", error.InvalidSampling },
        .{ "{\"repetition_penalty\":\"x\"}", error.InvalidSampling },
        .{ "{\"top_k\":1.5}", error.InvalidSampling },
        .{ "{\"seed\":1.5}", error.InvalidSampling },
        .{ "{\"seed\":\"5\"}", error.InvalidSampling },
    };
    for (bad) |c| {
        const got = paramErrOf(a, c[0]);
        try std.testing.expect(got != null and got.? == c[1]);
    }
}

test "genParams: sampling clamps and given bits, top_k cap, seed bitcast, max-token precedence" {
    const a = std.testing.allocator;
    const d: sampler.SampleParams = .{ .temperature = 0.7, .top_p = 0.8, .top_k = 20, .repetition_penalty = 1.0 };
    const g = struct {
        fn of(alloc: std.mem.Allocator, body: []const u8, def: sampler.SampleParams) ReqGenParams {
            return parseGenParams(alloc, body, 256, def);
        }
    }.of;
    // clamps (integers and floats alike); a mistyped later field is ignored, not clamped into place
    try std.testing.expectEqual(@as(f32, 2.0), g(a, "{\"temperature\":99}", d).sample.temperature);
    try std.testing.expectEqual(@as(f32, 0), g(a, "{\"temperature\":-3}", d).sample.temperature);
    try std.testing.expectEqual(@as(f32, 0.05), g(a, "{\"top_p\":0}", d).sample.top_p);
    try std.testing.expectEqual(@as(f32, 1.0), g(a, "{\"top_p\":7}", d).sample.top_p);
    try std.testing.expectEqual(@as(f32, 0), g(a, "{\"temperature\":\"hot\"}", d).sample.temperature);
    try std.testing.expectEqual(@as(f32, 0), g(a, "{\"min_p\":-1}", d).sample.min_p);
    try std.testing.expectEqual(@as(f32, 1.0), g(a, "{\"min_p\":2}", d).sample.min_p);
    try std.testing.expectEqual(@as(f32, 2.0), g(a, "{\"presence_penalty\":99}", d).sample.presence_penalty);
    try std.testing.expectEqual(@as(f32, -2.0), g(a, "{\"frequency_penalty\":-99}", d).sample.frequency_penalty);
    try std.testing.expectEqual(@as(f32, 2.0), g(a, "{\"repetition_penalty\":99}", d).sample.repetition_penalty);
    try std.testing.expectEqual(@as(f32, 0), g(a, "{\"repetition_penalty\":-1}", d).sample.repetition_penalty);
    // given bits follow what was actually taken, and only that
    const one = g(a, "{\"top_p\":0.5}", d);
    try std.testing.expectEqual(@as(u32, sampler.SampleParams.given_top_p), one.sample.given & sampler.SampleParams.given_top_p);
    try std.testing.expectEqual(@as(u32, 0), one.sample.given & ~@as(u32, sampler.SampleParams.given_top_p));
    // top_k: capped, negative and non-integer ignored (keeps the default, no given bit)
    try std.testing.expectEqual(@as(u32, 1 << 20), g(a, "{\"top_k\":1073741824}", d).sample.top_k);
    try std.testing.expectEqual(@as(u32, 20), g(a, "{\"top_k\":5.0}", d).sample.top_k);
    // seed: -1 bitcasts to all-ones, 0 is a real seed (not unset), a float is ignored
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), g(a, "{\"seed\":-1}", d).seed);
    try std.testing.expectEqual(@as(?u64, 0), g(a, "{\"seed\":0}", d).seed);
    try std.testing.expectEqual(@as(?u64, null), g(a, "{\"seed\":1.5}", d).seed);
    // max tokens: first named number wins, in field order; -1 is unlimited; n_predict 0 is 0
    try std.testing.expectEqual(@as(usize, 77), g(a, "{\"max_completion_tokens\":77,\"max_output_tokens\":88}", d).max_tokens);
    try std.testing.expectEqual(@as(usize, 88), g(a, "{\"max_output_tokens\":88,\"n_predict\":99}", d).max_tokens);
    try std.testing.expectEqual(@as(usize, 33), g(a, "{\"n_predict\":33}", d).max_tokens);
    try std.testing.expectEqual(@as(usize, 0), g(a, "{\"n_predict\":0}", d).max_tokens);
    try std.testing.expectEqual(std.math.maxInt(usize), g(a, "{\"max_tokens\":-1,\"max_completion_tokens\":77}", d).max_tokens);
    // extension flags need the exact types: bool true, the string \"none\"
    try std.testing.expect(g(a, "{\"stream_options\":{\"include_usage\":true}}", d).include_usage);
    try std.testing.expect(!g(a, "{\"stream_options\":{\"include_usage\":1}}", d).include_usage);
    try std.testing.expect(!g(a, "{\"stream_options\":true}", d).include_usage);
    try std.testing.expect(g(a, "{\"timings_per_token\":true}", d).timings_per_token);
    try std.testing.expect(!g(a, "{\"timings_per_token\":1}", d).timings_per_token);
    try std.testing.expect(g(a, "{\"reasoning_format\":\"none\"}", d).raw_reasoning);
    try std.testing.expect(!g(a, "{\"reasoning_format\":\"None\"}", d).raw_reasoning);
    // junk and non-objects fall back to the defaults with nothing given
    for ([_][]const u8{ "not json", "[1,2]", "\"x\"", "5" }) |body| {
        const f = g(a, body, d);
        try std.testing.expectEqual(@as(usize, 256), f.max_tokens);
        try std.testing.expectEqual(@as(f32, 0.7), f.sample.temperature);
        try std.testing.expectEqual(@as(u32, 0), f.sample.given);
        try std.testing.expectEqual(@as(?u64, null), f.seed);
    }
}
