//! A step of xgpu.zig that ends in the middle: whatever fails, and wherever, nothing the GPU was sent waits for
//! ever, and the next step gives the right bits. The simulator's streams run on their own thread here, so the GPU
//! really is ahead of the CPU and really waits for it; a wait that nobody ends stops the test program with a word.
const std = @import("std");
const testing = std.testing;
const mz = @import("../../../models/qwen4/model.zig");
const xtier = @import("../small_ram/xtier.zig");
const xpaged = @import("xpaged.zig");
const xwrap = @import("xwrap.zig");
const offload = @import("../offload.zig");
const hal = @import("../../../hardware/hal.zig");
const metal = @import("../../../hardware/apple/metal.zig");
const Gpu = @import("../../../hardware/gpu.zig").Gpu;
const Dev = @import("../../../text_generation/one_step/devstep.zig").Dev;
const xgpu = @import("xgpu.zig");
const xahead = @import("../small_ram/xahead.zig");
const Fix = @import("../small_ram/xtier_round_test.zig").Fix;

pub const sim = @import("debug_env").metal_sim;
pub extern "c" fn zinc_sim_async(on: bool) void;
pub extern "c" fn zinc_sim_together() u64;
extern "c" fn zinc_sim_fail(launches: i64, rest: bool) bool;
extern "c" fn zinc_sim_refuse(launches: i64) bool;
extern "c" fn zinc_sim_open() u64;

/// A small model in a file, its experts a tier of that file's pages with threads that read ahead.
pub const Filed = struct {
    f: Fix,

    pub fn init(s: *Filed) !void {
        try s.f.init();
        errdefer s.f.deinit();
        const t = s.f.t;
        try xpaged.Paged.attach(t, testing.allocator, 0);
        t.ahead = xahead.Ahead.start(testing.allocator, testing.io, t) orelse return error.NoThreads;
    }

    pub fn deinit(s: *Filed) void {
        s.f.t.destroy(testing.allocator); // (before the file is unmapped)
        s.f.model.deinit();
        s.f.ck.deinit();
        s.f.tmp.cleanup();
        s.f.arena.deinit();
    }
};

/// How a step is broken off after n launches or waits.
const Break = enum {
    refused, // the CPU cannot send a launch
    failed, // a command buffer fails, those after it run
    failed_all, // and those after it do not
    wait, // a wait or a copy between CPU and GPU fails
};

const Setup = struct {
    s: *Filed,
    gpu: *Gpu,
    d: *Dev,

    /// (a failure ends the use of its Gpu: each case has one of its own)
    fn init(s: *Filed) !Setup {
        const gpu = Gpu.init(testing.allocator, 0) catch return error.SkipZigTest;
        errdefer gpu.deinit();
        const m = &s.f.model;
        _ = try offload.upload(gpu, m, .{ .reserve = 0 });
        return .{ .s = s, .gpu = gpu, .d = try Dev.init(testing.allocator, gpu, m) };
    }
    fn deinit(u: *Setup) void {
        u.d.deinit();
        u.gpu.deinit();
    }

    /// Two words from the beginning, the bits of the second.
    fn words(u: *Setup, out: []f32) !void {
        const m = &u.s.f.model;
        var st = try mz.State.init(testing.allocator, m);
        defer st.deinit();
        st.gpu = u.gpu;
        try u.d.push(&st);
        st.dev = u.d;
        defer st.dev = null;
        _ = try m.step(&st, 7, false);
        @memcpy(out, (try m.step(&st, 11, true)).?);
    }
};

test "Metal: a step on the GPU that breaks off anywhere leaves nothing waiting, and the next one is right" {
    if (comptime !hal.metal or !sim) return error.SkipZigTest;
    zinc_sim_async(true);
    defer zinc_sim_async(false);
    xwrap.room_test = 0;
    defer xwrap.room_test = null;
    xgpu.on_test = true;
    xgpu.map_first = false;
    defer xgpu.map_first = true;
    defer xgpu.on_test = null;
    var s: Filed = undefined;
    try s.init();
    defer s.deinit();
    const t = s.f.t;
    for (0..t.hot.len) |i| if (i % 2 == 0) {
        _ = xpaged.apply(t, t.paged.?, i, true);
        t.paged.?.unread[i].store(false, .monotonic);
    };
    xtier.current = t;
    defer xtier.current = null;
    defer hal.resetForTest();
    const V = s.f.model.cfg.vocab_size;
    const want = try testing.allocator.alloc(f32, 2 * V);
    defer testing.allocator.free(want);
    const got = want[V..];
    {
        var u = try Setup.init(&s);
        defer u.deinit();
        try u.words(want[0..V]);
        const x = u.d.xs.?;
        try testing.expect(x.missed > 0 and x.missed < 3 * x.layers_run);
    }
    for (std.enums.values(Break)) |how| {
        var broken: usize = 0;
        var in_run: usize = 0; // while experts were on their way
        const step: usize = if (how == .wait) 1 else 9;
        var n: usize = 0;
        while (true) : (n += step) {
            var u = try Setup.init(&s);
            defer u.deinit();
            switch (how) {
                .refused => _ = zinc_sim_refuse(@intCast(n)),
                .failed, .failed_all => _ = zinc_sim_fail(@intCast(n), how == .failed_all),
                .wait => hal.fail_after = n,
            }
            const r = u.words(got);
            const past = switch (how) { // nothing was left to break
                .refused => zinc_sim_refuse(-1),
                .failed, .failed_all => zinc_sim_fail(-1, false),
                .wait => hal.fail_after != null,
            };
            hal.fail_after = null;
            hal.resetForTest();
            // nothing waits, and the next step would not be stopped by this one
            try testing.expect(metal.Backend.before_wait == null);
            if (u.d.xs) |x| {
                try testing.expectEqual(x.sent, x.served);
                try testing.expect(x.ready.value() >= x.sent and x.mu.tryLock());
                x.mu.unlock();
                in_run += @intFromBool(x.sent > 0);
            }
            metal.Backend.syncStream(u.gpu.stream) catch {};
            try testing.expectEqual(@as(u64, 0), zinc_sim_open());
            if (!past) {
                broken += 1;
                // (a word that came all the same is the right one)
                if (!std.meta.isError(r) and !u.gpu.failed) try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(want[0..V]), std.mem.sliceAsBytes(got));
            }
            if (!u.gpu.failed) { // a new chat on the same card
                if (!past) try u.words(got) else try r;
                try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(want[0..V]), std.mem.sliceAsBytes(got));
            }
            if (past) break;
        }
        try testing.expect(broken > 3 and in_run > 3);
    }
}
