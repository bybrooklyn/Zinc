//! zinc_open and zinc_close: the same loading as `zn serve`, into one struct that can be
//! taken down again. The engine's globals are put back at close.
const std = @import("std");
const zinc = @import("zinc");
const types = @import("types.zig");
const log = @import("log.zig");
const err = @import("err.zig");
const engine = zinc.engine;
const load = zinc.load;
const slots = zinc.slots;
const Scheduler = zinc.scheduler.Scheduler;

pub const gpa = std.heap.c_allocator;
/// No thread pool and no signal handlers (std.Io.Threaded.init would take SIGIO and SIGPIPE).
var threaded: std.Io.Threaded = .init_single_threaded;

/// What the engine keeps in globals, as it was before the open.
const Saved = struct {
    current: @TypeOf(engine.placement.current),
    want: @TypeOf(engine.placement.want),
    ram_free: ?u64,
    ram_slack: u64,
    experts_file: u64,
    mtp_pending: u64,
    start_codec: @TypeOf(engine.kv_room.start_codec),
    nvfp4_after: @TypeOf(engine.kv_room.nvfp4_after),
    request: ?u64,
    budget: @TypeOf(engine.ram_budget.current),
    auto: bool,
    max_cap: @TypeOf(zinc.attn_dev.max_cap),
    ttft: @TypeOf(engine.ttft.enabled),
    chip: @TypeOf(engine.placement_shared.chip),
    mix: @TypeOf(engine.gpu_prec.mix),
    trunk_q4: bool,
    trunk_q6: bool,
    auto_exact: @TypeOf(engine.gpu_prec.auto_exact),
    experts_mode: []const u8,

    fn take() Saved {
        const p = engine.placement;
        const rb = engine.ram_budget;
        const g = engine.gpu_prec;
        return .{ .current = p.current, .want = p.want, .ram_free = p.ram_free, .ram_slack = p.ram_slack, .experts_file = p.experts_file, .mtp_pending = p.mtp_pending, .start_codec = engine.kv_room.start_codec, .nvfp4_after = engine.kv_room.nvfp4_after, .request = rb.request, .budget = rb.current, .auto = rb.auto, .max_cap = zinc.attn_dev.max_cap, .ttft = engine.ttft.enabled, .chip = engine.placement_shared.chip, .mix = g.mix, .trunk_q4 = g.trunk_q4, .trunk_q6 = g.trunk_q6, .auto_exact = g.auto_exact, .experts_mode = load.experts_mode };
    }

    fn restore(s: Saved) void {
        const p = engine.placement;
        const rb = engine.ram_budget;
        const g = engine.gpu_prec;
        p.current = s.current;
        p.want = s.want;
        p.ram_free = s.ram_free;
        p.ram_slack = s.ram_slack;
        p.experts_file = s.experts_file;
        p.mtp_pending = s.mtp_pending;
        engine.kv_room.start_codec = s.start_codec;
        engine.kv_room.nvfp4_after = s.nvfp4_after;
        rb.request = s.request;
        rb.current = s.budget;
        rb.auto = s.auto;
        zinc.attn_dev.max_cap = s.max_cap;
        engine.ttft.enabled = s.ttft;
        engine.placement_shared.chip = s.chip;
        g.mix = s.mix;
        g.trunk_q4 = s.trunk_q4;
        g.trunk_q6 = s.trunk_q6;
        g.auto_exact = s.auto_exact;
        load.experts_mode = s.experts_mode;
    }
};

pub const Engine = struct {
    arena: std.heap.ArenaAllocator,
    saved: Saved,
    io: std.Io,
    ckpt: ?engine.Checkpoint = null,
    model: ?engine.Model = null,
    pool: ?*engine.Pool = null,
    gpu: ?*engine.Gpu = null,
    dev: ?*engine.devstep.Dev = null,
    ple: ?load.PleVram = null,
    tok: zinc.bpe.Tokenizer = undefined,
    mtp: zinc.gen.Mtp = .{},
    dflash: zinc.gen.DFlash = .{},
    sessions: ?slots.Slots = null,
    sched: ?*Scheduler = null,
    cfg: zinc.http.ServerConfig = .{},

    /// Saved conversation state and caches go; the next call makes what it needs again.
    pub fn trim(e: *Engine) void {
        const s = e.sched.?;
        s.pause();
        defer s.unpause();
        for (0..e.sessions.?.sessions.len) |i| _ = e.sessions.?.dropIdle(i);
        while (s.cache.evictFreeing()) {}
        for (e.model.?.layers) |*l| if (l.ple) |*p| if (zinc.ple.cacheOf(p)) |c| {
            c.setWays(0);
            c.setWays(std.math.maxInt(u32));
        };
        zinc.heap.trim();
    }

    /// Everything open() made, in reverse, then the globals. Safe after a failed open.
    pub fn destroy(e: *Engine) void {
        if (e.sched) |s| s.destroy();
        if (e.sessions) |*s| s.deinit();
        e.dflash.deinit();
        e.mtp.deinit(gpa);
        if (e.ple) |*p| p.deinit();
        if (e.dev) |d| d.deinit();
        if (e.gpu) |g| g.deinit();
        if (e.pool) |p| p.destroy();
        // the experts' movers stop before the model and the mappings go
        engine.warm.stop();
        engine.xtier.stop();
        if (e.model) |*m| m.deinit();
        if (e.ckpt) |*c| c.deinit();
        e.saved.restore();
        e.arena.deinit();
        gpa.destroy(e);
        zinc.heap.trim();
    }
};

const Progress = struct {
    f: types.ProgressFn,
    user: ?*anyopaque,
    done: c_int = 0,
    const total = 9;

    fn step(p: *Progress, stage: [*:0]const u8) !void {
        if (p.f) |f| if (f(p.user, stage, p.done, total) != 0) return error.Stopped;
        p.done += 1;
    }
};

fn span(p: ?[*:0]const u8) ?[]const u8 {
    return if (p) |s| std.mem.span(s) else null;
}

fn check(o: *const types.Options) ?[]const u8 {
    if (o.device < types.device_cpu) return "device is not ZINC_DEVICE_AUTO, ZINC_DEVICE_CPU or a card's number";
    if (o.parallel > zinc.batch_dev.max_streams) return "parallel is too large";
    if (o.threads > 1024) return "threads is too large";
    if (o.context_length > 1 << 24) return "context_length is too large";
    for ([_]?[]const u8{ span(o.model_dir), span(o.experts_file) }) |s| if (s) |v| {
        if (v.len == 0 or v.len > 4096) return "a path is empty or too long";
        if (!std.unicode.utf8ValidateSlice(v)) return "a path is not valid UTF-8";
    };
    return null;
}

/// Load the model. On failure the sentence is set (err.zig) and nothing is left behind.
pub fn open(o: *const types.Options) types.Status {
    if (check(o)) |why| return err.set(.argument, "{s}", .{why});
    var buf: [256]u8 = undefined;
    const lacks = zinc.guard.lacks(&buf);
    if (lacks.len > 0) return err.set(.unsupported, "this library was built for CPU features this CPU lacks: {s}", .{lacks});
    const e = gpa.create(Engine) catch return err.set(.memory, "not enough memory", .{});
    e.* = .{ .arena = .init(gpa), .saved = .take(), .io = threaded.io() };
    var stage: []const u8 = "start";
    log.forget();
    fill(e, o, &stage) catch |x| {
        const status = err.fromLoad(x, stage, log.lastLine(), engine.diag.last);
        e.destroy();
        return status;
    };
    current = e;
    return .ok;
}

/// The open engine, if any (root.zig guards it).
pub var current: ?*Engine = null;

fn fill(e: *Engine, o: *const types.Options, stage: *[]const u8) !void {
    const io = e.io;
    const arena = e.arena.allocator();
    const out = &log.writer;
    var progress: Progress = .{ .f = o.progress, .user = o.progress_user };
    const home = zinc.config.homeDir();
    const spec: zinc.gpu_opt.Spec = switch (o.device) {
        types.device_auto => .{},
        types.device_cpu => .{ .mode = .off },
        else => .{ .mode = .on, .ordinal = o.device },
    };
    const gpu_on = spec.mode != .off;
    const n: usize = @max(1, o.parallel);
    var ctx: usize = if (o.context_length == 0) 1 << 20 else @intCast(o.context_length);
    const model_dir = span(o.model_dir) orelse try load.defaultModelDir(io, arena, home);
    const experts: ?[]const u8 = if (span(o.experts_file)) |x| try arena.dupe(u8, x) else null;
    if (o.ram_limit_bytes != 0) engine.ram_budget.request = o.ram_limit_bytes;

    // the startup plan's knobs (placement.zig)
    const want = &engine.placement.want;
    want.ctx = ctx;
    if (o.vram_keep_bytes != 0) want.keep = o.vram_keep_bytes;
    if (o.expert_cache_max_bytes != 0) want.xcache_max = o.expert_cache_max_bytes;
    engine.kv_room.pickStart(gpu_on);
    engine.placement_shared.look(gpu_on, spec.wanted());
    want.sessions = n;
    want.lends = false; // no adapter: a library does not watch the card for others
    engine.placement.ram_free = slots.knownRam(io);

    stage.* = "open";
    try progress.step("opening the model");
    e.ckpt = load.open(io, gpa, try arena.dupe(u8, model_dir)) catch |x| {
        out.print("cannot open the model in '{s}'\n", .{model_dir}) catch {};
        return x;
    };
    const ckpt = &e.ckpt.?;
    const dir = try arena.dupe(u8, model_dir);

    // drafters, chosen before the plan as serve does
    var dflash_dir: ?[]const u8 = null;
    var mtp_path: ?[]const u8 = null;
    const drafting = o.drafting != 0;
    if (drafting and gpu_on and zinc.draft_pick.dsCard()) dflash_dir = try zinc.pull_drafter.find(io, arena, try std.fmt.allocPrint(arena, "{s}/{s}", .{ home, zinc.config.dataDirName(io, home) }));
    const mtp_auto = drafting and gpu_on and dflash_dir == null;
    if (mtp_auto) mtp_path = try zinc.draft_pick.autoHead(io, arena, home, dir, ckpt);
    want.mtp = mtp_path != null;
    want.mtp_auto = mtp_auto;
    if (dflash_dir) |d| want.dflash = (try zinc.gen.DFlash.vramFor(io, arena, d)).int8;
    engine.trunk_cache.source = ckpt; // gpu_opt.setup uses it once
    defer engine.trunk_cache.source = null;

    stage.* = "model";
    try progress.step("reading the model");
    const cfg_json = load.modelFile(io, arena, dir, ckpt, &.{"config.json"}) orelse {
        out.print("no config.json in the model at '{s}'\n", .{dir}) catch {};
        return error.FileNotFound;
    };
    e.model = try engine.Model.init(gpa, ckpt, cfg_json);
    const model = &e.model.?;

    stage.* = "experts";
    try progress.step("loading the experts");
    const xbytes = try load.useExperts(io, arena, ckpt, model, experts, out);
    _ = xbytes;
    const fit = engine.kv_room.budgetFit(model);
    ctx = engine.kv_room.contextCap(ctx, o.context_length != 0, fit);
    want.ctx = ctx;

    stage.* = "ple";
    try progress.step("loading the tables");
    try load.pleSetup(io, arena, ckpt, model, out);

    stage.* = "device";
    try progress.step("copying weights to the card");
    e.gpu = try zinc.gpu_opt.setup(gpa, model, spec, out);
    const gpu = e.gpu;
    if (o.context_length == 0) if (engine.kv_room.budgetFit(model)) |f2| {
        ctx = engine.kv_room.contextCap(ctx, false, f2);
        want.ctx = ctx;
    };
    engine.warm.start();
    model.preload(gpu);
    if (mtp_auto and mtp_path != null and !zinc.draft_pick.autoFits(gpu != null)) dropHead(&mtp_path);
    const small_auto = drafting and mtp_path == null and dflash_dir == null;
    if (small_auto) mtp_path = try zinc.small_head.find(io, arena, home, dir, gpu != null);

    stage.* = "tokenizer";
    try progress.step("reading the tokenizer");
    const tok_json = load.modelFile(io, arena, dir, ckpt, &.{ "tokenizer.json", "tokenizer-compat/tokenizer.json" }) orelse {
        out.print("no tokenizer.json in '{s}'\n", .{dir}) catch {};
        return error.FileNotFound;
    };
    e.tok = try zinc.bpe.Tokenizer.loadHuggingFaceJson(arena, tok_json);

    stage.* = "threads";
    try progress.step("starting threads");
    const threads: usize = if (o.threads == 0) zinc.sys_os.defaultThreads() else o.threads;
    e.pool = try engine.Pool.create(gpa, io, threads);
    const pool = e.pool.?;
    var settings: slots.Settings = .{ .pool = pool, .max_context = ctx, .gpu = gpu };

    stage.* = "drafter";
    try progress.step("loading the drafter");
    if (drafting and mtp_path == null and dflash_dir == null) settings.lookup_depth = engine.spec.default_lookup_depth;
    if (mtp_path) |path| {
        settings.speculative = e.mtp.load(io, gpa, model, pool, gpu, path, 0, &e.tok) catch blk: {
            out.print("the drafting head in '{s}' cannot be loaded ({s}); going on without\n", .{ path, engine.diag.last }) catch {};
            e.mtp.deinit(gpa);
            e.mtp = .{};
            dropHead(&mtp_path);
            settings.lookup_depth = engine.spec.default_lookup_depth;
            break :blk null;
        };
    }
    if (dflash_dir) |path| {
        const got = e.dflash.load(io, gpa, model, pool, gpu, path, 0, .int8) catch null;
        if (got != null and e.dflash.ds != null) {
            settings.speculative = got;
        } else {
            e.dflash.deinit();
            e.dflash = .{};
            engine.placement.want.dflash = 0;
            settings.lookup_depth = engine.spec.default_lookup_depth;
        }
    }
    e.dev = zinc.gpu_opt.devstep(gpa, gpu, model, out);
    settings.dev = e.dev;
    e.ple = try load.pleVram(gpa, io, pool, model, gpu, out);
    if (e.mtp.head) |*h| h.decoder.embed = model.embed; // (loaded before the rows moved)
    if (@import("builtin").os.tag == .windows) zinc.win_mem.trimWorkingSet();

    stage.* = "sessions";
    try progress.step("making the conversation slots");
    const planned = if (engine.ram_budget.current) |b| b.kv + b.sessions else if (engine.placement.current) |p| (if (p.ram != null) p.session_bytes else null) else null;
    const budget = planned orelse slots.defaultBudget(model, ctx, n, slots.availableRam(io));
    const prefix_budget = @max(budget / 4, slots.perConversation(model, @min(ctx, 32768)));
    settings.turn = e.tok.special_to_id.get("<|im_start|>");
    e.sessions = try slots.Slots.init(gpa, model, settings, n, budget);
    e.sched = try Scheduler.create(gpa, io, &e.sessions.?, .{ .chunk_most = 2048, .prefix_budget = prefix_budget, .mtp = if (e.mtp.head) |*h| h else null, .dspine2 = e.dflash.ds });
    try e.sched.?.start();
    e.cfg = .{
        .io = io,
        .tokenizer = &e.tok,
        .slots = &e.sessions.?,
        .scheduler = e.sched,
        .max_tokens = 131072,
        .chat = .{ .stable_effort = true },
        .default_sample = zinc.serve_cmd.sampleDefaults(arena, load.modelFile(io, arena, dir, ckpt, &.{"generation_config.json"})),
        .model_path = dir,
        .experts_mode = load.experts_mode,
    };
    try progress.step("ready");
}

fn dropHead(path: *?[]const u8) void {
    path.* = null;
    engine.placement.want.mtp = false;
    engine.placement.mtp_pending = 0;
}
