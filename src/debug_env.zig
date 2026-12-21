const std = @import("std");
const builtin = @import("builtin");

var test_epoch: usize = 1;

/// Call after changing the environment in a test, with readers stopped.
pub fn resetForTest() void {
    if (!builtin.is_test) @compileError("debug environment reset is for tests");
    test_epoch += 1;
}

fn Storage(comptime name: [:0]const u8, comptime T: type) type {
    return struct {
        const env_name = name;
        // Zero is unread. The maximum value marks a reader filling the cache.
        var epoch = std.atomic.Value(usize).init(0);
        var value: T = undefined;
    };
}

fn read(comptime name: [:0]const u8, comptime T: type, comptime parse: fn (?[:0]const u8) T) T {
    const Cache = Storage(name, T);
    const busy = std.math.maxInt(usize);
    const epoch = if (builtin.is_test) test_epoch else 1;
    var seen = Cache.epoch.load(.acquire);
    while (seen != epoch) {
        if (seen != busy) {
            seen = Cache.epoch.cmpxchgStrong(seen, busy, .acq_rel, .acquire) orelse {
                const raw = std.c.getenv(Cache.env_name);
                Cache.value = parse(if (raw) |v| std.mem.span(v) else null);
                Cache.epoch.store(epoch, .release);
                break;
            };
        } else {
            std.atomic.spinLoopHint();
            seen = Cache.epoch.load(.acquire);
        }
    }
    return Cache.value;
}

fn present(value: ?[:0]const u8) bool {
    return value != null;
}

test "debug environment gives each flag separate storage" {
    try std.testing.expect(Storage("ZINC_ATTN_HEADS", bool) != Storage("ZINC_NO_TC", bool));
    const String = ?[:0]const u8;
    try std.testing.expect(Storage("ZINC_TEST_TIER", String) != Storage("ZINC_TEST_REPORT", String));
}

pub fn attnBench() bool {
    return read("ZINC_ATTN_BENCH", bool, present);
}

pub fn benchBatch() bool {
    return read("ZINC_BENCH_BATCH", bool, present);
}

pub fn benchBf16() bool {
    return read("ZINC_BENCH_BF16", bool, present);
}

pub fn benchEach() bool {
    return read("ZINC_BENCH_EACH", bool, present);
}

pub fn benchGpuOnly() bool {
    return read("ZINC_BENCH_GPU_ONLY", bool, present);
}

pub fn benchMtpSmall() bool {
    return read("ZINC_BENCH_MTP_SMALL", bool, present);
}

pub fn benchProf() bool {
    return read("ZINC_BENCH_PROF", bool, present);
}

pub fn benchRoomy() bool {
    return read("ZINC_BENCH_ROOMY", bool, present);
}

pub fn benchStartup() bool {
    return read("ZINC_BENCH_STARTUP", bool, present);
}

pub fn fuseBench() bool {
    return read("ZINC_FUSE_BENCH", bool, present);
}

pub fn gdnBench() bool {
    return read("ZINC_GDN_BENCH", bool, present);
}

pub fn gdnHostBench() bool {
    return read("ZINC_GDN_HOST_BENCH", bool, present);
}

pub fn gdnRoundBench() bool {
    return read("ZINC_GDN_ROUND_BENCH", bool, present);
}

pub fn moeBench() bool {
    return read("ZINC_MOE_BENCH", bool, present);
}

pub fn qchBench() bool {
    return read("ZINC_QCH_BENCH", bool, present);
}

pub fn qchSweep() bool {
    return read("ZINC_QCH_SWEEP", bool, present);
}
