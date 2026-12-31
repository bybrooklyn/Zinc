//! What the server tells about itself: health, slots, properties, the card.
const std = @import("std");
const zstats = @import("stats.zig");
const engine = @import("../../../engine/models/qwen4/model.zig");
const sampler = @import("../../../engine/text_generation/choosing_words/sampler.zig");
const http = @import("../http.zig");
const routes_zig = @import("../routes.zig");
pub const model_id = http.model_id;
pub const ServerConfig = http.ServerConfig;
pub const hasModel = http.hasModel;
const gpuOf = http.gpuOf;
pub const Response = http.Response;
pub const jsonResponse = routes_zig.jsonResponse;
const hal = http.hal;

/// Every model name a client may send is answered by the one served model:
/// generic OpenAI clients, `zn pi --model x`, hermes, Claude Code's tiers
/// (`claude-*` and `[1m]` variants) all map to it. A foreign name is logged
/// once, never rejected (main accepted any name before the launcher branch).
pub fn modelServed(name: []const u8) bool {
    _ = name;
    return true;
}

pub fn contextSize(cfg: ServerConfig) usize {
    if (cfg.slots) |sl| return sl.settings.max_context;
    if (cfg.loaded_model) |lm| return lm.max_context;
    return 0;
}

/// /health's and /zinc/stats' gpu state: none (no Gpu wired), ok (live), retired
/// (the device path failed and the host serves now; `gpu_error` names it).
pub fn gpuState(cfg: ServerConfig) hal.GpuState {
    // a retired device loses its pointers (scheduler retireDevices nulls st.gpu),
    // so the latch answers even with no live Gpu: retired, not none.
    if (hal.isRetired()) return .{ .state = "retired", .error_name = hal.retiredError() orelse "GpuDead" };
    if (gpuOf(cfg)) |x| return if (x.dead()) .{ .state = "retired", .error_name = hal.retiredError() orelse "GpuDead" } else .{ .state = "ok" };
    return .{};
}

pub fn engineStats(cfg: ServerConfig) zstats.Engine {
    const gs = gpuState(cfg);
    var e: zstats.Engine = .{ .model = model_id, .loaded = hasModel(cfg), .context_limit = contextSize(cfg), .experts = cfg.experts_mode, .gpu_error = gs.error_name, .gpu_state = gs.state };
    var dev: ?*engine.devstep.Dev = null;
    if (cfg.slots) |sl| {
        while (!sl.lock.tryLock()) std.atomic.spinLoopHint();
        defer sl.lock.unlock();
        e.generating = if (cfg.scheduler) |s| s.real_active.load(.monotonic) > 0 else sl.active != null;
        var newest: u64 = 0;
        for (sl.stats) |st| if (st.live and st.used >= newest) {
            newest = st.used;
            e.context_used = st.tokens;
        };
        dev = sl.settings.dev;
    } else if (cfg.loaded_model) |lm| {
        e.context_used = lm.history.items.len;
        dev = lm.st.dev;
    }
    if (dev) |d| if (d.xc) |xc| {
        e.expert_cache = .{
            .hits = @atomicLoad(u64, &xc.s.hits, .monotonic),
            .lookups = @atomicLoad(u64, &xc.s.lookups, .monotonic),
            .fills = @atomicLoad(u64, &xc.s.fills, .monotonic),
            .uses = @atomicLoad(u64, &xc.uses, .monotonic),
            .served = @atomicLoad(u64, &xc.s.hits, .monotonic) + @atomicLoad(u64, &xc.res_uses, .monotonic),
        };
    };
    if (engine.xadapt.active) |a| e.vram_plan = a.report();
    if (engine.placement.current) |p| e.planned = engine.placement.planned(p);
    if (cfg.tools) |rt| {
        if (rt.env.warm) |p| e.warm_shells = p.stats();
    }
    return e;
}

/// The vision tower, loading it now if lazy (null: none, or it failed to load).
pub fn visionOf(cfg: ServerConfig) ?*const engine.vision.Vision {
    return cfg.vision orelse if (cfg.vision_lazy) |l| l.get() else null;
}

pub fn hasVision(cfg: ServerConfig) bool {
    return cfg.vision != null or cfg.vision_lazy != null;
}

pub fn props(alloc: std.mem.Allocator, cfg: ServerConfig, full_path: bool) !Response {
    const ready = hasModel(cfg) and cfg.tokenizer != null;
    // report the sampling a request that sends none would get: default_sample over
    // the thinking-on, no-tools mode defaults (generation_config already folded in)
    const real = sampler.effective(cfg.default_sample, true, false);
    return jsonResponse(alloc, .{
        .role = "model",
        .model_path = if (full_path) cfg.model_path orelse "" else std.fs.path.basename(cfg.model_path orelse ""),
        .commit = @import("build_info").commit, // zn eval keys its history on these two
        .grammar = cfg.grammar,
        .zinc_background = cfg.scheduler != null,
        .total_slots = if (cfg.slots) |sl| sl.sessions.len else @as(usize, @intFromBool(cfg.loaded_model != null)),
        .default_generation_settings = .{
            .n_ctx = contextSize(cfg),
            .card_ctx = @import("../../../engine/kv_cache/kv_room.zig").cardCtx(), // tokens at full speed (0: not known)
            .params = .{
                .n_predict = cfg.max_tokens,
                .temperature = real.temperature,
                .top_k = real.top_k,
                .top_p = real.top_p,
                .min_p = real.min_p,
                .presence_penalty = real.presence_penalty,
                .frequency_penalty = real.frequency_penalty,
                .repetition_penalty = real.repetition_penalty,
            },
        },
        // The encoder is native Zig. Expose its reasoning delimiters for the UI's template check.
        .chat_template = if (ready) "{# Zinc native chat encoder: <think>...</think> #}" else "",
        .chat_template_caps = .{ .reasoning_effort_levels = if (ready)
            @as([]const []const u8, &.{ "low", "high", "xhigh" })
        else
            @as([]const []const u8, &.{}) },
        .modalities = .{ .vision = ready and hasVision(cfg), .audio = false, .video = false },
        .cors_proxy_enabled = false,
        .ui_agent = false,
        .warming = engine.warm.status(),
    });
}

/// The body of GET /zinc/stats.
pub fn statsJson(alloc: std.mem.Allocator, cfg: ServerConfig) ![]u8 {
    return zstats.json(alloc, engineStats(cfg));
}

pub fn slotsResponse(alloc: std.mem.Allocator, cfg: ServerConfig) !Response {
    const Slot = struct { id: usize, n_ctx: usize, is_processing: bool };
    const n = if (cfg.slots) |sl| sl.sessions.len else @as(usize, @intFromBool(cfg.loaded_model != null));
    const sl = cfg.slots;
    const result = try alloc.alloc(Slot, n);
    defer alloc.free(result);
    for (result, 0..) |*slot, id| slot.* = .{ .id = id, .n_ctx = contextSize(cfg), .is_processing = if (sl) |x| x.processing(id) else false };
    return jsonResponse(alloc, result);
}
