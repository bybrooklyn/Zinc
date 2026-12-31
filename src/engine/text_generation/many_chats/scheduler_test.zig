//! The scheduler on the tiny model: concurrent requests give each one's sequential reply.
const debug_env = @import("debug_env");
const std = @import("std");
pub const testing = std.testing;
const engine = @import("../../models/qwen4/model.zig");
pub const Session = engine.Session;
pub const Slots = @import("slots.zig").Slots;
pub const Scheduler = @import("scheduler.zig").Scheduler;
const sampler = @import("../choosing_words/sampler.zig");
const Gpu = @import("../../hardware/gpu.zig").Gpu;
const offload = @import("../../experts/loading/offload.zig");
const devstep = @import("../one_step/devstep.zig");
/// Whether streams share a round on the GPU (on a Mac each steps alone).
pub const together = @import("batch_dev.zig").together;
const Image = @import("../../chats/session.zig").Image;
const scheduler_drafts_test = @import("scheduler_drafts_test.zig");
pub const Oracle = scheduler_drafts_test.Oracle;

pub const Rig = struct {
    ckpt: engine.Checkpoint,
    model: engine.Model,
    gpu: ?*Gpu = null,
    dev: ?*devstep.Dev = null,

    pub fn init(r: *Rig, gpa: std.mem.Allocator, on_gpu: bool) !void {
        r.* = .{ .ckpt = engine.Checkpoint.init(gpa), .model = undefined };
        errdefer r.ckpt.deinit();
        try r.ckpt.addSafetensors(engine.testdata.model);
        r.model = try engine.Model.init(gpa, &r.ckpt, engine.testdata.config);
        errdefer r.model.deinit();
        if (!on_gpu) return;
        r.gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest; // no GPU: nothing leaks
        errdefer r.gpu.?.deinit();
        _ = try offload.upload(r.gpu.?, &r.model, .{ .reserve = 0 });
        r.dev = try devstep.Dev.init(gpa, r.gpu.?, &r.model);
    }

    pub fn deinit(r: *Rig) void {
        if (r.dev) |d| d.deinit();
        r.model.deinit();
        r.ckpt.deinit();
        if (r.gpu) |g| g.deinit();
    }

    pub fn settings(r: *Rig) @import("slots.zig").Settings {
        return .{ .max_context = 4096, .gpu = r.gpu, .dev = r.dev, .prefill_chunk = 4 };
    }
};

pub const Client = struct {
    prompt: []const u32,
    max: usize = 12,
    room: usize = 4096, // the context
    params: sampler.SampleParams = .{},
    seed: u64 = 1,
    cancel_after: ?usize = null,
    fail_ping: bool = false, // its keep-alive fails: it left during prefill
    leave: std.atomic.Value(bool) = .init(false), // set later: its next keep-alive fails (left while paused)
    limit: engine.gen_limit.Limit = .{},
    images: []const Image = &.{},
    stops: @FieldType(Session, "stops") = .{}, // its stop strings, as serve's filter sees them
    watch: @import("../choosing_words/stops.zig").Watch = .{},
    guard_repeat: bool = false,
    once: bool = false, // zinc_once
    background: bool = false, // zinc_background
    calls: ?u32 = null, // the token that opens a tool call
    stop_id: ?u32 = null,
    // results
    got: std.ArrayList(u32) = .empty,
    err: ?anyerror = null,
    truncated: bool = false,
    reused: usize = 0,
    looping: bool = false,
    seen: std.atomic.Value(u64) = .init(0), // tokens delivered so far
    pings: std.atomic.Value(u64) = .init(0), // keep-alives lane.run handed its hook
    cut: ?engine.gen_limit.Why = null,
    over: bool = false, // run is

    fn onToken(c: *Client, id: u32) !void {
        if (c.cancel_after) |k| if (c.got.items.len == k) return error.ClientDisconnected;
        if (try c.watch.hit(testing.allocator, id)) {
            std.Io.sleep(testing.io, .fromMilliseconds(20), .awake) catch {}; // a slow client
            return error.StopSequence;
        }
        try c.got.append(testing.allocator, id);
        _ = c.seen.fetchAdd(1, .release);
    }

    pub fn run(c: *Client, s: *Scheduler, m: *const engine.Model) void {
        var f = Session.front(testing.allocator, m, s.runner(), c.room);
        f.prng = .init(c.seed);
        f.images = c.images;
        f.stops = c.stops;
        f.guard_repeat = c.guard_repeat;
        f.once = c.once;
        f.background = c.background;
        if (c.calls) |o| f.guard_skip = .{ .open = o, .close = o };
        c.watch = .{ .tok = c.stops.tok, .filt = .{ .stops = c.stops.list } };
        defer c.watch.deinit(testing.allocator);
        f.limit = c.limit;
        const Gone = struct {
            fn hook(ctx: *anyopaque) anyerror!void {
                const x: *Client = @ptrCast(@alignCast(ctx));
                _ = x.pings.fetchAdd(1, .monotonic);
                if (x.fail_ping or x.leave.load(.acquire)) return error.SocketWriteFailed;
            }
        };
        f.st.chunk_hook = .{ .ctx = c, .f = Gone.hook };
        _ = f.generateStream(testing.allocator, c.prompt, c.max, c.stop_id, c.params, c, onToken) catch |e| {
            c.err = e;
        };
        c.truncated = f.truncated;
        c.looping = f.looping;
        c.cut = f.limit.cut;
        defer @atomicStore(bool, &c.over, true, .release);
        c.reused = f.reused_tokens;
    }
};

/// Each client's reply from a fresh session of its own. After a GPU retirement
/// the shared Gpu/Dev are dead: the reference runs on the host path (null, null).
pub fn alone(gpa: std.mem.Allocator, rig: *Rig, c: *const Client) ![]u32 {
    const dead = @import("../../hardware/hal.zig").ctxDead();
    return aloneOn(gpa, &rig.model, if (dead) null else rig.gpu, if (dead) null else rig.dev, c);
}

pub fn aloneOn(gpa: std.mem.Allocator, m: *const engine.Model, gpu: ?*Gpu, dev: ?*devstep.Dev, c: *const Client) ![]u32 {
    var s = try Session.init(gpa, m, null);
    defer s.deinit();
    s.st.gpu = gpu;
    s.st.dev = dev;
    s.st.trunk = dev;
    s.st.prefill_chunk = 4;
    s.prng = .init(c.seed);
    s.images = c.images;
    return s.generate(gpa, c.prompt, c.max, null, c.params);
}

/// The clients at once: none starts before all are queued, admitted in order (the first
/// prefills alone, so the next joins it: batches that do not hang on thread timing).
pub fn runAll(s: *Scheduler, m: *const engine.Model, cs: []Client) !void {
    var ts: [16]std.Thread = undefined;
    s.hold.store(true, .release);
    s.pause(); // waits out a tick already running
    s.unpause();
    for (cs, 0..) |*c, i| {
        c.over = false;
        ts[i] = try std.Thread.spawn(.{}, Client.run, .{ c, s, m });
        while (s.waiting() < i + 1) {
            for (cs[0 .. i + 1]) |*x| if (@atomicLoad(bool, &x.over, .acquire)) { // (it would wait here for ever)
                s.hold.store(false, .release);
                for (ts[0 .. i + 1]) |t| t.join();
                return x.err orelse error.RefusedBeforeTheQueue;
            };
            std.Thread.yield() catch {};
        }
    }
    s.hold.store(false, .release);
    for (ts[0..cs.len]) |t| t.join();
}

pub const long = blk: {
    var p: [40]u32 = undefined;
    for (&p, 0..) |*t, i| t.* = @intCast((i * 37 + 5) % 250);
    break :blk p;
};

fn check(on_gpu: bool) !void {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa, on_gpu);
    defer rig.deinit();
    defer devstep.gpu_attn = false;
    devstep.gpu_attn = on_gpu;
    var slots = try Slots.init(gpa, &rig.model, rig.settings(), 4, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 5 });
    defer s.destroy();
    s.cache.min_len = 8;
    if (s.bd) |*b| b.margin = 0; // other users of the GPU leave little free
    try s.start();

    // four at once, prompts of every length (prefill interleaves with decode), one sampled
    var cs = [_]Client{
        .{ .prompt = long[0..30] },
        .{ .prompt = &.{ 11, 22, 33, 44, 55 }, .max = 20 },
        .{ .prompt = &.{200}, .params = .{ .temperature = 0.8, .top_k = 20 }, .seed = 77 },
        .{ .prompt = &.{ 3, 141, 59, 26, 5, 35, 89, 79, 32, 38, 46, 264 }, .max = 3 },
    };
    defer for (&cs) |*c| c.got.deinit(gpa);
    try runAll(s, &rig.model, &cs);
    for (&cs) |*c| {
        try testing.expectEqual(@as(?anyerror, null), c.err);
        const want = try alone(gpa, &rig, c);
        defer gpa.free(want);
        try testing.expectEqualSlices(u32, want, c.got.items);
    }
    if (!on_gpu or together) try testing.expect(s.max_batch >= 2);
    if (on_gpu and together) try testing.expect(s.bd.?.steps > 0);

    // a client that leaves mid-stream; the others go on unchanged
    var cs2 = [_]Client{
        .{ .prompt = &.{ 9, 8, 7 }, .max = 30, .cancel_after = 4 },
        .{ .prompt = &.{ 1, 2, 3, 4 }, .max = 16 },
        .{ .prompt = long[0..25], .max = 30, .cancel_after = 0 },
    };
    defer for (&cs2) |*c| c.got.deinit(gpa);
    try runAll(s, &rig.model, &cs2);
    try testing.expectEqual(@as(?anyerror, error.ClientDisconnected), cs2[0].err);
    try testing.expectEqual(@as(usize, 4), cs2[0].got.items.len);
    try testing.expectEqual(@as(?anyerror, error.ClientDisconnected), cs2[2].err);
    try testing.expectEqual(@as(?anyerror, null), cs2[1].err);
    const want1 = try alone(gpa, &rig, &cs2[1]);
    defer gpa.free(want1);
    try testing.expectEqualSlices(u32, want1, cs2[1].got.items);
    // the slots are free again
    for (slots.busy) |b| try testing.expect(!b);

    // shared prefixes: the second conversation marks where it parts from the first, the
    // third restores that state instead of prefilling it
    var shared: [3][36]u32 = undefined;
    for (&shared, 0..) |*p, i| {
        @memcpy(p[0..30], long[0..30]);
        for (p[30..], 0..) |*t, j| t.* = @intCast(100 + i * 10 + j);
    }
    const hits = s.cache.hits;
    for (&shared) |*p| {
        var one = [_]Client{.{ .prompt = p, .max = 6 }};
        defer one[0].got.deinit(gpa);
        try runAll(s, &rig.model, &one);
        const want = try alone(gpa, &rig, &one[0]);
        defer gpa.free(want);
        try testing.expectEqualSlices(u32, want, one[0].got.items);
    }
    try testing.expect(s.cache.hits > hits);
    try testing.expect(s.cache.held <= s.cache.budget);

    // a rewound state fed one token, then alone (on the device: the mirror must rebuild)
    var p1: [21]u32 = long[0..21].*;
    p1[20] = 77;
    var two = [_]Client{ .{ .prompt = p1[0..20], .max = 6 }, .{ .prompt = &p1, .max = 6 } };
    defer for (&two) |*c| c.got.deinit(gpa);
    for (&two) |*c| try runAll(s, &rig.model, c[0..1]); // back to back: no other state between
    for (&two) |*c| {
        const want = try alone(gpa, &rig, c);
        defer gpa.free(want);
        try testing.expectEqualSlices(u32, want, c.got.items);
    }
    // a client gone during prefill, then its retry; no tokens asked for
    var gone = [_]Client{.{ .prompt = &long, .fail_ping = true }};
    defer gone[0].got.deinit(gpa);
    try runAll(s, &rig.model, &gone);
    try testing.expectEqual(@as(?anyerror, error.SocketWriteFailed), gone[0].err);
    try testing.expectEqual(@as(usize, 0), gone[0].got.items.len);
    try expectAlone(s, &rig, .{ .prompt = &long });
    try expectAlone(s, &rig, .{ .prompt = long[0..9], .max = 0 });
    for (slots.busy) |b| try testing.expect(!b);
}

/// One client through the scheduler gets its reply alone.
pub fn expectAlone(s: *Scheduler, rig: *Rig, c: Client) !void {
    var one = [_]Client{c};
    defer one[0].got.deinit(testing.allocator);
    try runAll(s, &rig.model, &one);
    try testing.expectEqual(@as(?anyerror, null), one[0].err);
    const want = try alone(testing.allocator, rig, &one[0]);
    defer testing.allocator.free(want);
    try testing.expectEqualSlices(u32, want, one[0].got.items);
    try testing.expectEqual(c.max > 0 and want.len == c.max, one[0].truncated);
}

test "scheduler: a client gone before its image is reached retries cleanly" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa, false);
    defer rig.deinit();
    var slots = try Slots.init(gpa, &rig.model, rig.settings(), 2, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{});
    defer s.destroy();
    try s.start();
    const H = rig.model.cfg.hidden_size;
    const emb = try gpa.alloc(f32, 4 * H);
    defer gpa.free(emb);
    for (emb, 0..) |*x, i| x.* = @sin(@as(f32, @floatFromInt(i)));
    const img = [_]Image{.{ .start = 20, .h = 2, .w = 2, .emb = emb, .hash = 9 }};
    // it leaves after the first chunk: the image (at 20) is not in the state yet
    var gone = [_]Client{.{ .prompt = &long, .fail_ping = true, .images = &img }};
    defer gone[0].got.deinit(gpa);
    try runAll(s, &rig.model, &gone);
    try testing.expectEqual(@as(?anyerror, error.SocketWriteFailed), gone[0].err);
    try expectAlone(s, &rig, .{ .prompt = &long, .images = &img });
}

test "scheduler: streams without a VRAM slot step alone, with the same replies" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa, true);
    defer rig.deinit();
    var slots = try Slots.init(gpa, &rig.model, rig.settings(), 3, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 5 });
    defer s.destroy();
    s.bd.?.margin = std.math.maxInt(u64);
    try s.start();
    var cs = [_]Client{ .{ .prompt = long[0..12] }, .{ .prompt = &.{ 1, 2, 3 }, .max = 20 }, .{ .prompt = long[5..9], .max = 16 } };
    defer for (&cs) |*c| c.got.deinit(gpa);
    try runAll(s, &rig.model, &cs);
    for (&cs) |*c| {
        try testing.expectEqual(@as(?anyerror, null), c.err);
        const want = try alone(gpa, &rig, c);
        defer gpa.free(want);
        try testing.expectEqualSlices(u32, want, c.got.items);
    }
    try testing.expectEqual(@as(u64, 3), s.bd.?.on_host);
    try testing.expectEqual(@as(u64, 0), s.bd.?.steps);
}

test "scheduler: streams with and without VRAM slots decode together" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa, true);
    defer rig.deinit();
    var slots = try Slots.init(gpa, &rig.model, rig.settings(), 3, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 5 });
    defer s.destroy();
    s.bd.?.margin = 0;
    s.bd.?.max_slots = 2; // the third steps alone, then sits in Dev's buffers
    try s.start();
    var cs = [_]Client{ .{ .prompt = long[0..12], .max = 20 }, .{ .prompt = &.{ 1, 2, 3 }, .max = 20 }, .{ .prompt = long[5..9], .max = 20 } };
    defer for (&cs) |*c| c.got.deinit(gpa);
    try runAll(s, &rig.model, &cs);
    for (&cs) |*c| {
        try testing.expectEqual(@as(?anyerror, null), c.err);
        const want = try alone(gpa, &rig, c);
        defer gpa.free(want);
        try testing.expectEqualSlices(u32, want, c.got.items);
    }
    try testing.expectEqual(@as(u64, 1), s.bd.?.on_host);
    if (together) try testing.expect(s.bd.?.steps > 0);
}

test "scheduler: concurrent streams match sequential runs, cancel alone, share prefixes (host)" {
    try check(false);
}

test "scheduler: the same on the GPU trunk (batch_dev)" {
    try check(true);
}

test "scheduler: an exact retry reuses the whole prompt instead of re-prefilling it" {
    // A client that resends the identical request (timeout, dropped stream) must
    // reuse every token: the first token then comes only from the head over the
    // restored snapshot, and the reply matches a fresh session's.
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa, false);
    defer rig.deinit();
    var slots = try Slots.init(gpa, &rig.model, rig.settings(), 2, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 64, .prefix_every = 0 });
    defer s.destroy();
    try s.start();
    defer s.hold.store(false, .release);
    defer s.stop();
    var retry = [_]Client{.{ .prompt = &long, .max = 6 }};
    defer retry[0].got.deinit(gpa);
    try runAll(s, &rig.model, &retry);
    const want = try alone(gpa, &rig, &retry[0]);
    defer gpa.free(want);
    try testing.expectEqualSlices(u32, want, retry[0].got.items);
    var again = [_]Client{.{ .prompt = &long, .max = 6 }};
    defer again[0].got.deinit(gpa);
    try runAll(s, &rig.model, &again);
    try testing.expectEqual(@as(usize, long.len), again[0].reused);
    try testing.expectEqualSlices(u32, want, again[0].got.items);
}

test "scheduler: a small prefix budget evicts and stays bounded" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa, false);
    defer rig.deinit();
    var set = rig.settings();
    set.turn = 231;
    var slots = try Slots.init(gpa, &rig.model, set, 2, std.math.maxInt(usize));
    defer slots.deinit();
    const s = try Scheduler.create(gpa, testing.io, &slots, .{ .chunk = 8 });
    defer s.destroy();
    s.cache.min_len = 8;
    if (s.bd) |*b| b.margin = 0; // other users of the GPU leave little free
    try s.start();
    // each prompt's "system turn" ends where the next turn (231) starts: a cache entry each
    var ps: [16][24]u32 = undefined;
    for (&ps, 0..) |*p, i| {
        for (p, 0..) |*t, j| t.* = @intCast((i * 31 + j * 7) % 250);
        p[0] = 231;
        p[12] = 231;
    }
    for (&ps, 0..) |*p, i| {
        var one = [_]Client{.{ .prompt = p, .max = 2 }};
        defer one[0].got.deinit(gpa);
        try runAll(s, &rig.model, &one);
        try testing.expectEqual(@as(?anyerror, null), one[0].err);
        if (i == 0) s.cache.budget = s.cache.held * 3 / 2; // room for one, and the copies of those whose chats sit in the slots
        s.pause();
        defer s.unpause();
        s.cache.trim(); // as the next chat does first
        try testing.expect(s.cache.kept() <= s.cache.budget);
    }
    try testing.expect(s.cache.puts >= 3);
    try testing.expect(s.cache.evictions >= 2);
    try testing.expect(s.cache.entries.items.len >= 1 and s.cache.entries.items.len <= 4);
}

test {
    _ = @import("scheduler_growing_test.zig");
    _ = @import("scheduler_drafts_test.zig");
    _ = @import("scheduler_memory_test.zig");
}
