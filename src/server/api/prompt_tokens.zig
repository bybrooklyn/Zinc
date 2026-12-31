//! A request's prompt as tokens, with its pictures read on the way.
const std = @import("std");
pub const chat = @import("../../engine/tokenizer/chat.zig");
const bpe = @import("../../engine/tokenizer/bpe.zig");
const engine = @import("../../engine/models/qwen4/model.zig");
pub const shutdown = @import("../../operating_systems/shutdown.zig");
const friendly = @import("status/friendly_err.zig");
pub const fallbacks = @import("status/fallbacks.zig");
const http = @import("http.zig");
pub const ServerConfig = http.ServerConfig;
pub const nowMs = http.nowMs;
const cpuPool = http.cpuPool;
const maxContext = http.maxContext;
const gpuOf = http.gpuOf;
pub const KeepAlive = http.KeepAlive;
pub const keepAlive = http.keepAlive;
pub const writeAll = http.writeAll;
pub const checkConnection = http.checkConnection;
const visionOf = http.visionOf;
const toolsValue = http.toolsValue;

pub const Prompt = struct {
    ids: []u32,
    thinking: bool,
    images: [][]u8 = &.{}, // base64, one per <|image_pad|> in ids
    rendered: []u8 = &.{}, // chat.encode text for these ids (capture; freed in deinit)
    headers_sent: bool = false, // a stream's headers went out before the image encode

    pub fn deinit(p: Prompt, alloc: std.mem.Allocator) void {
        alloc.free(p.ids);
        alloc.free(p.rendered);
        for (p.images) |im| alloc.free(im);
        alloc.free(p.images);
    }
};

fn imageOpts(cfg: ServerConfig, hook: ?engine.Hook) engine.vision_input.Opts {
    return .{ .pool = cpuPool(cfg), .gpu = gpuOf(cfg), .hook = hook, .max_pixels = cfg.image_max_pixels, .resident = cfg.vision_resident, .cache = cfg.image_cache, .log = cfg.io != null };
}

/// Decode and resize the prompt's images: a bad one is refused here, before any encoding.
pub fn planImages(alloc: std.mem.Allocator, cfg: ServerConfig, tok: *const bpe.Tokenizer, prompt: *const Prompt) !?engine.vision_input.Plan {
    fallbacks.begin();
    if (prompt.images.len == 0) return null;
    // with the scheduler, decode runs meanwhile: the image cache, pool and GPU are shared
    if (cfg.scheduler) |s| s.pause();
    defer if (cfg.scheduler) |s| s.unpause();
    const v = visionOf(cfg) orelse return error.NoVision;
    const pad = tok.special_to_id.get("<|image_pad|>") orelse return error.NoVision;
    var o = imageOpts(cfg, null);
    // with no size set the pictures leave the reply 1024 tokens of the context
    const text = prompt.ids.len - prompt.images.len + engine.vision_input.reply_reserve;
    o.room = if (maxContext(cfg) > text) maxContext(cfg) - text else 0;
    var pics: @import("../chat_history/held_pics.zig").Pics = undefined;
    if (cfg.scheduler) |s| { // (paused above)
        pics = .{ .slots = s.slots, .ids = prompt.ids, .pad = pad };
        o.held = pics.held();
    }
    const p = try engine.vision_input.plan(alloc, v, prompt.ids, pad, prompt.images, o);
    fallbacks.planned(p.small);
    return p;
}

/// Encode the prompt's images (under the model lock) and expand each pad to its patch count.
/// Null when there are none; deinit the result after the request (the session's images
/// point into it). `abort` (a draft's preempt flag) ends it between encoder layers.
pub fn withImages(alloc: std.mem.Allocator, cfg: ServerConfig, tok: *const bpe.Tokenizer, prompt: *Prompt) !?engine.vision_input.Out {
    return withImagesHook(alloc, cfg, tok, prompt, null);
}

/// withImages that refuses before encoding when the expanded prompt cannot fit the context.
/// `hook` runs after each encoder layer (null: only a stop of the server ends it).
pub fn withImagesFit(alloc: std.mem.Allocator, cfg: ServerConfig, tok: *const bpe.Tokenizer, prompt: *Prompt, hook: ?engine.Hook) !?engine.vision_input.Out {
    var p = try planImages(alloc, cfg, tok, prompt) orelse return null;
    defer p.deinit(alloc);
    if (tooManyWith(cfg, prompt, p)) return error.ContextTooLong;
    return try encodeImages(alloc, cfg, tok, prompt, &p, hook);
}

/// The prompt's tokens once its images stand in it, none encoded.
pub fn lengthWithImages(alloc: std.mem.Allocator, cfg: ServerConfig, tok: *const bpe.Tokenizer, prompt: *const Prompt) !usize {
    var p = try planImages(alloc, cfg, tok, prompt) orelse return prompt.ids.len;
    defer p.deinit(alloc);
    _ = tooManyWith(cfg, prompt, p);
    return friendly.size.prompt;
}

/// Whether the prompt is over the context once its images stand in it.
pub fn tooManyWith(cfg: ServerConfig, prompt: *const Prompt, p: engine.vision_input.Plan) bool {
    friendly.size.prompt = prompt.ids.len - p.ones.len + engine.vision_input.tokens(p, visionOf(cfg).?);
    return friendly.size.prompt >= maxContext(cfg);
}

/// withImages with an extra per-layer abort check (read-ahead: the scheduler's preempt).
pub fn withImagesHook(alloc: std.mem.Allocator, cfg: ServerConfig, tok: *const bpe.Tokenizer, prompt: *Prompt, abort: ?*const std.atomic.Value(bool)) !?engine.vision_input.Out {
    var p = try planImages(alloc, cfg, tok, prompt) orelse return null;
    defer p.deinit(alloc);
    const hook: ?engine.Hook = if (abort) |flag| .{ .ctx = @constCast(flag), .f = abortCheck } else null;
    return try encodeImages(alloc, cfg, tok, prompt, &p, hook);
}

fn abortCheck(ctx: *anyopaque) anyerror!void {
    const flag: *const std.atomic.Value(bool) = @ptrCast(@alignCast(ctx));
    if (flag.load(.acquire)) return error.ClientDisconnected;
    try shutdown.chunkCheck(ctx);
}

/// withImages after planImages; `hook` runs after each encoder layer.
pub fn encodeImages(alloc: std.mem.Allocator, cfg: ServerConfig, tok: *const bpe.Tokenizer, prompt: *Prompt, p: *engine.vision_input.Plan, hook: ?engine.Hook) !engine.vision_input.Out {
    const pad = tok.special_to_id.get("<|image_pad|>").?;
    if (cfg.scheduler) |s| s.pause();
    defer if (cfg.scheduler) |s| s.unpause();
    // a stop ends it between encoder layers, so the scheduler's pause lifts (operating_systems/shutdown.zig)
    var none: u8 = 0;
    const h = hook orelse engine.Hook{ .ctx = &none, .f = shutdown.chunkCheck };
    var vis = try engine.vision_input.run(alloc, visionOf(cfg) orelse return error.NoVision, p, prompt.ids, pad, imageOpts(cfg, h));
    errdefer vis.deinit(alloc);
    if (vis.slow) fallbacks.onCpu();
    const expanded = try alloc.dupe(u32, vis.ids);
    alloc.free(prompt.ids);
    prompt.ids = expanded;
    return vis;
}

/// A stream's progress while its images are encoded: llama.cpp's prompt_progress for clients
/// that ask (return_progress; its UI shows a percentage), else the usual keep-alive.
pub const ImageProgress = struct {
    ka: KeepAlive,
    progress: bool,
    done: usize = 0,
    total: usize = 0,
    t0: i64,

    pub fn f(ctx: *anyopaque) anyerror!void {
        const p: *ImageProgress = @ptrCast(@alignCast(ctx));
        if (shutdown.requested()) return error.ShuttingDown;
        if (!p.progress) return keepAlive(@ptrCast(&p.ka));
        try checkConnection(p.ka.fd);
        var buf: [160]u8 = undefined;
        try writeAll(p.ka.fd, try std.fmt.bufPrint(&buf, "data: {{\"choices\":[],\"prompt_progress\":{{\"total\":{d},\"cache\":0,\"processed\":{d},\"time_ms\":{d}}}}}\n\n", .{ p.total, p.done, nowMs() - p.t0 }));
    }

    pub fn layer(ctx: *anyopaque) anyerror!void {
        const p: *ImageProgress = @ptrCast(@alignCast(ctx));
        p.done += 1;
        return f(ctx);
    }
};

pub fn wantsProgress(root: ?std.json.ObjectMap) bool {
    const v = (root orelse return false).get("return_progress") orelse return false;
    return v == .bool and v.bool;
}

/// Request body -> prompt token ids. `thinking` says the prompt ends inside an open <think>.
/// Tokenize `body` up to `max_ids` prompt tokens; past that, error.ContextTooLong
/// (the loopback callers that only count ids then over-count by at most one
/// segment — bounded work, which is the point: a 2 MiB tool result must not
/// tokenize whole). maxInt: no cap.
pub fn promptIdsCapped(alloc: std.mem.Allocator, tok: *const bpe.Tokenizer, api: chat.Api, body: []const u8, opts: chat.Options, max_ids: usize) !Prompt {
    engine.ttft.begin();
    const t0 = engine.ttft.now();
    defer engine.ttft.add(.tokenize, t0);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const prompt = try chat.encode(arena.allocator(), api, body, opts);
    if (opts.ascii_only) {
        std.debug.print("zn serve: ASCII-only input: {d} dropped, {d} replaced\n", .{
            prompt.ascii_stats.dropped, prompt.ascii_stats.replaced,
        });
    }
    const images = try alloc.alloc([]u8, prompt.images.len);
    var n: usize = 0;
    errdefer {
        for (images[0..n]) |im| alloc.free(im);
        alloc.free(images);
    }
    for (images, prompt.images) |*d, s| {
        d.* = try alloc.dupe(u8, s);
        n += 1;
    }
    const rendered = try prompt.text(alloc);
    errdefer alloc.free(rendered);
    // Tokenize segment by segment, stopping the moment the prompt passes the
    // cap: a multi-MB tool result must cost ~cap tokens of work, not its whole
    // length (serve-fuzz: a 2 MiB result once asked for 80 MiB at once).
    var ids: std.ArrayList(u32) = .empty;
    errdefer ids.deinit(alloc);
    friendly.size = .{ .most = max_ids -| 1 };
    var read: usize = 0; // bytes
    for (prompt.segments) |seg| {
        if (seg.special) {
            const part = try tok.encode(alloc, seg.text);
            defer alloc.free(part);
            if (ids.items.len + part.len > max_ids) return overBy(rendered.len, read + seg.text.len, ids.items.len + part.len);
            try ids.appendSlice(alloc, part);
        } else {
            const part = try tok.encodeOrdinaryFrom(alloc, seg.text, ids.items.len, max_ids);
            defer alloc.free(part.ids);
            if (part.over) return overBy(rendered.len, read + part.at, ids.items.len + part.ids.len);
            try ids.appendSlice(alloc, part.ids);
        }
        read += seg.text.len;
    }
    friendly.size.prompt = ids.items.len;
    return .{ .ids = try ids.toOwnedSlice(alloc), .thinking = prompt.effort != .off, .images = images, .rendered = rendered };
}

/// Too long: how long, for the client, by the tokens its first `read` bytes made.
fn overBy(all: usize, read: usize, ids: usize) error{ContextTooLong} {
    friendly.size.prompt = @max(ids, @as(usize, @intFromFloat(@as(f64, @floatFromInt(ids)) * @as(f64, @floatFromInt(all)) / @as(f64, @floatFromInt(@max(1, read))))));
    return error.ContextTooLong;
}

pub fn promptIds(alloc: std.mem.Allocator, tok: *const bpe.Tokenizer, api: chat.Api, body: []const u8, opts: chat.Options) !Prompt {
    return promptIdsCapped(alloc, tok, api, body, opts, std.math.maxInt(usize));
}

test "promptIds frees what it made when an allocation fails" {
    const hf_tok =
        \\{"added_tokens":[{"id":4,"content":"<|im_end|>","special":true}],
        \\ "model":{"type":"BPE","vocab":{"a":0,"b":1,"c":2,"hi":3},"merges":[]}}
    ;
    var tok = try bpe.Tokenizer.loadHuggingFaceJson(std.testing.allocator, hf_tok);
    defer tok.deinit();
    const body =
        \\{"messages":[{"role":"user","content":[{"type":"image_url","image_url":{"url":"data:image/png;base64,QUJD"}},
        \\{"type":"image_url","image_url":{"url":"data:image/png;base64,REVG"}},{"type":"text","text":"abc"}]}]}
    ;
    // count the allocations, then fail each of the last few (the images' copies, the ids)
    var count: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    (try promptIds(count.allocator(), &tok, .openai, body, .{})).deinit(count.allocator());
    const n = count.alloc_index;
    for (n - @min(n, 6)..n) |i| {
        var fa: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = i });
        if (promptIds(fa.allocator(), &tok, .openai, body, .{})) |p| p.deinit(fa.allocator()) else |_| {}
    }
}

test "prompt and grammar agree on every entry: toolsValue passes all, prompt renders all" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const body = "{\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"tools\":[{\"name\":\"lookup\",\"input_schema\":{\"type\":\"object\",\"properties\":{\"k\":{\"type\":\"string\"}},\"required\":[\"k\"]}},{\"type\":\"memory_20250818\",\"name\":\"memory\"},{\"type\":\"web_search_20250305\",\"name\":\"web_search\"}]}";
    const root = (try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{})).object;
    const tv = toolsValue(a, .anthropic, root).?;
    const names = blk: {
        var ns: std.ArrayList([]const u8) = .empty;
        for (tv.array.items) |t| {
            const n = t.object.get("name").?.string;
            try ns.append(a, n);
        }
        break :blk ns.items;
    };
    try std.testing.expectEqualStrings("lookup", names[0]);
    try std.testing.expectEqualStrings("memory", names[1]);
    try std.testing.expectEqual(@as(usize, 3), names.len); // web_search entry passes through too
    const p = try chat.encode(a, .anthropic, body, .{});
    const t = try p.text(a);
    try std.testing.expect(std.mem.indexOf(u8, t, "\"name\": \"lookup\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, t, "\"name\": \"memory\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, t, "\"name\": \"web_search\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, t, "\"required\": [\"command\", \"path\"]") != null);
}
