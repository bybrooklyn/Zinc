const std = @import("std");
const builtin = @import("builtin");

/// Built with -Dmetal-sim: the Metal backend on Linux, its kernels run on the CPU.
pub const metal_sim = @import("build_opts").metal_sim;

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

fn switchedOn(value: ?[:0]const u8) bool {
    const v = value orelse return false;
    return v.len > 0 and !std.mem.eql(u8, v, "0");
}

fn saidOnOff(value: ?[:0]const u8) ?bool {
    const v = value orelse return null;
    return if (v.len == 0) null else switchedOn(v);
}

test "a switch with its own default: unset and empty say nothing" {
    try std.testing.expectEqual(null, saidOnOff(null));
    try std.testing.expectEqual(null, saidOnOff(""));
    try std.testing.expectEqual(false, saidOnOff("0"));
    try std.testing.expectEqual(true, saidOnOff("1"));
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

fn ownedString(value: ?[:0]const u8) ?[:0]const u8 {
    const s = value orelse return null;
    // Keep the bytes valid for the process lifetime, including across environment edits.
    return std.heap.c_allocator.dupeSentinel(u8, s, 0) catch @panic("cannot cache debug environment");
}

fn integer(comptime T: type, comptime default: T) fn (?[:0]const u8) T {
    return struct {
        fn parse(value: ?[:0]const u8) T {
            return std.fmt.parseInt(T, value orelse return default, 10) catch default;
        }
    }.parse;
}

fn optionalInt(comptime T: type) fn (?[:0]const u8) ?T {
    return struct {
        fn parse(value: ?[:0]const u8) ?T {
            return std.fmt.parseInt(T, value orelse return null, 10) catch null;
        }
    }.parse;
}

fn packKind(value: ?[:0]const u8) u8 {
    const v = value orelse return 0;
    if (std.mem.eql(u8, v, "q6")) return '6';
    if (std.mem.eql(u8, v, "q4")) return '4';
    return 0;
}

pub fn benchCold() ?[:0]const u8 {
    return read("ZINC_BENCH_COLD", ?[:0]const u8, ownedString);
}

pub fn benchCtx() ?[:0]const u8 {
    return read("ZINC_BENCH_CTX", ?[:0]const u8, ownedString);
}

pub fn benchDisk() ?[:0]const u8 {
    return read("ZINC_BENCH_DISK", ?[:0]const u8, ownedString);
}

pub fn benchDraftUs() usize {
    return read("ZINC_BENCH_DRAFT_US", usize, integer(usize, 0));
}

pub fn benchHits() ?[:0]const u8 {
    return read("ZINC_BENCH_HITS", ?[:0]const u8, ownedString);
}

pub fn benchLayers() usize {
    return read("ZINC_BENCH_LAYERS", usize, integer(usize, 4));
}

pub fn benchPack() u8 {
    return read("ZINC_BENCH_PACK", u8, packKind);
}

pub fn benchRounds() usize {
    return read("ZINC_BENCH_ROUNDS", usize, integer(usize, 15));
}

pub fn benchShapes() ?[:0]const u8 {
    return read("ZINC_BENCH_SHAPES", ?[:0]const u8, ownedString);
}

pub fn benchSteps() ?usize {
    return read("ZINC_BENCH_STEPS", ?usize, optionalInt(usize));
}

pub fn benchThreads() usize {
    return read("ZINC_BENCH_THREADS", usize, integer(usize, 8));
}

pub fn benchTokens() ?[:0]const u8 {
    return read("ZINC_BENCH_TOKENS", ?[:0]const u8, ownedString);
}

pub fn benchVocab() ?usize {
    return read("ZINC_BENCH_VOCAB", ?usize, optionalInt(usize));
}

pub fn benchVram() usize {
    return read("ZINC_BENCH_VRAM", usize, integer(usize, 20));
}

pub fn benchXcopies() usize {
    return read("ZINC_BENCH_XCOPIES", usize, integer(usize, 1));
}

pub fn pfRead() usize {
    return read("ZINC_PF_READ", usize, integer(usize, 0));
}

pub fn xpfBenchHot() bool {
    return read("ZINC_XPF_BENCH_HOT", bool, present);
}

pub fn noThp() bool {
    return read("ZINC_NO_THP", bool, present);
}

pub fn scaleTune() bool {
    return read("ZINC_SCALE_TUNE", bool, present);
}

pub fn timeLm() bool {
    return read("ZINC_TIME_LM", bool, present);
}

fn optionalFloat(comptime T: type) fn (?[:0]const u8) ?T {
    return struct {
        fn parse(value: ?[:0]const u8) ?T {
            return std.fmt.parseFloat(T, value orelse return null) catch null;
        }
    }.parse;
}

pub fn benchAllhit() ?f32 {
    return read("ZINC_BENCH_ALLHIT", ?f32, optionalFloat(f32));
}

pub fn refine() u8 {
    return read("ZINC_REFINE", u8, integer(u8, 0));
}

pub fn xpfBenchN() ?usize {
    return read("ZINC_XPF_BENCH_N", ?usize, optionalInt(usize));
}

pub fn xpfBenchSkew() ?f32 {
    return read("ZINC_XPF_BENCH_SKEW", ?f32, optionalFloat(f32));
}

pub fn xpfBenchTrunk() ?f64 {
    return read("ZINC_XPF_BENCH_TRUNK", ?f64, optionalFloat(f64));
}

pub fn xqExperts() usize {
    return read("ZINC_XQ_EXPERTS", usize, integer(usize, 4));
}

pub fn xqFit() usize {
    return read("ZINC_XQ_FIT", usize, integer(usize, 256));
}

pub fn xqMassive() ?f32 {
    return read("ZINC_XQ_MASSIVE", ?f32, optionalFloat(f32));
}

pub fn xqMix() ?f32 {
    return read("ZINC_XQ_MIX", ?f32, optionalFloat(f32));
}

pub fn xqSeed() usize {
    return read("ZINC_XQ_SEED", usize, integer(usize, 1));
}

pub fn xqSf() ?f32 {
    return read("ZINC_XQ_SF", ?f32, optionalFloat(f32));
}

pub fn noDevstep() bool {
    return read("ZINC_NO_DEVSTEP", bool, present);
}

pub fn noDevwalk() bool {
    return read("ZINC_NO_DEVWALK", bool, present);
}

pub fn noGemm() bool {
    return read("ZINC_NO_GEMM", bool, present);
}

pub fn noGraphs() bool {
    return read("ZINC_NO_GRAPHS", bool, present);
}

pub fn noGroup() bool {
    return read("ZINC_NO_GROUP", bool, present);
}

pub fn noSkinny() bool {
    return read("ZINC_NO_SKINNY", bool, present);
}

pub fn noTc() bool {
    return read("ZINC_NO_TC", bool, present);
}

pub fn gpuSizes() bool {
    return read("ZINC_GPU_SIZES", bool, present);
}

pub fn vramLog() bool {
    return read("ZINC_VRAM_LOG", bool, present);
}

pub fn visionRef() bool {
    return read("ZINC_VISION_REF", bool, present);
}

fn notZero(value: ?[:0]const u8) bool {
    return !std.mem.eql(u8, value orelse return true, "0");
}

fn equals(comptime expected: []const u8) fn (?[:0]const u8) bool {
    return struct {
        fn parse(value: ?[:0]const u8) bool {
            return std.mem.eql(u8, value orelse return false, expected);
        }
    }.parse;
}

fn optionalZero(value: ?[:0]const u8) ?bool {
    return std.mem.eql(u8, value orelse return null, "0");
}

pub fn bf16Tc() bool {
    return read("ZINC_BF16_TC", bool, notZero);
}

pub fn gdnConv2d() bool {
    return read("ZINC_GDN_CONV2D", bool, notZero);
}

pub fn gpuProf() ?[:0]const u8 {
    return read("ZINC_GPU_PROF", ?[:0]const u8, ownedString);
}

pub fn handoff() bool {
    return read("ZINC_HANDOFF", bool, equals("sync"));
}

pub fn ptx() ?[:0]const u8 {
    return read("ZINC_PTX", ?[:0]const u8, ownedString);
}

pub fn ptxDir() ?[:0]const u8 {
    return read("ZINC_PTX_DIR", ?[:0]const u8, ownedString);
}

pub fn specOff() ?bool {
    return read("ZINC_SPEC", ?bool, optionalZero);
}

pub fn noDevprefill() bool {
    return read("ZINC_NO_DEVPREFILL", bool, present);
}

pub fn pfProf() bool {
    return read("ZINC_PF_PROF", bool, present);
}

pub fn noVmm() bool {
    return read("ZINC_NO_VMM", bool, present);
}

pub fn noXreg() bool {
    return read("ZINC_NO_XREG", bool, present);
}

pub fn xerrNoTcq3() bool {
    return read("ZINC_XERR_NO_TCQ3", bool, present);
}

fn zeroDisables(value: ?[:0]const u8) ?bool {
    return !std.mem.eql(u8, value orelse return null, "0");
}

fn firstByteNotZero(value: ?[:0]const u8) bool {
    const v = value orelse return true;
    return v[0] != '0';
}

pub fn pfAttn() bool {
    return read("ZINC_PF_ATTN", bool, notZero);
}

pub fn pfEmbedGpu() bool {
    return read("ZINC_PF_EMBED_GPU", bool, notZero);
}

pub fn pfGather() ?bool {
    return read("ZINC_PF_GATHER", ?bool, zeroDisables);
}

pub fn pfGpuprep() bool {
    return read("ZINC_PF_GPUPREP", bool, notZero);
}

/// ZINC_EXACT=1: runs that repeat word for word (engine/exact.zig).
pub fn exact() bool {
    return read("ZINC_EXACT", bool, switchedOn);
}

pub fn pfGsel() bool {
    return read("ZINC_PF_GSEL", bool, notZero);
}

pub fn pfRoute() bool {
    return read("ZINC_PF_ROUTE", bool, notZero);
}

pub fn pfSplit() bool {
    return read("ZINC_PF_SPLIT", bool, notZero);
}

pub fn pfTc() bool {
    return read("ZINC_PF_TC", bool, notZero);
}

pub fn pfTc2s() bool {
    return read("ZINC_PF_TC2S", bool, notZero);
}

pub fn pfWarm() bool {
    return read("ZINC_PF_WARM", bool, notZero);
}

pub fn routePredict() ?[:0]const u8 {
    return read("ZINC_ROUTE_PREDICT", ?[:0]const u8, ownedString);
}

pub fn routeRows() bool {
    return read("ZINC_ROUTE_ROWS", bool, firstByteNotZero);
}

pub fn attnHeads() bool {
    return read("ZINC_ATTN_HEADS", bool, present);
}

/// ZINC_ATTN_QUAD=1: four heads against each K row (attn.zig).
pub fn attnQuad() bool {
    return read("ZINC_ATTN_QUAD", bool, switchedOn);
}

pub fn gdnSnap() bool {
    return read("ZINC_GDN_SNAP", bool, present);
}

pub fn roundCpu() bool {
    return read("ZINC_ROUND_CPU", bool, present);
}

pub fn hostArgmax() bool {
    return read("ZINC_HOST_ARGMAX", bool, present);
}

pub fn cpuRoute() bool {
    return read("ZINC_CPU_ROUTE", bool, present);
}

pub fn hostVerify() bool {
    return read("ZINC_HOST_VERIFY", bool, present);
}

pub fn mtpHost() bool {
    return read("ZINC_MTP_HOST", bool, present);
}

pub fn mtpLowrankCheck() bool {
    return read("ZINC_MTP_LOWRANK_CHECK", bool, present);
}

pub fn noForcedBatch() bool {
    return read("ZINC_NO_FORCED_BATCH", bool, present);
}

pub fn noFuse() bool {
    return read("ZINC_NO_FUSE", bool, present);
}

pub fn oldGdnHead() bool {
    return read("ZINC_OLD_GDN_HEAD", bool, present);
}

pub fn roundRows() bool {
    return read("ZINC_ROUND_ROWS", bool, present);
}

pub fn serialShared() bool {
    return read("ZINC_SERIAL_SHARED", bool, present);
}

pub fn treeGreedy() bool {
    return read("ZINC_TREE_GREEDY", bool, present);
}

pub fn mtpChain() bool {
    return read("ZINC_MTP_CHAIN", bool, notZero);
}

/// ZINC_SUBAGENTS=N: how many subagents of a reply work side by side.
pub fn subagents() ?usize {
    const v = std.c.getenv("ZINC_SUBAGENTS") orelse return null;
    return std.fmt.parseInt(usize, std.mem.span(v), 10) catch null;
}

/// Drafts priced by what all chats' rounds taught (engine/spec_fit.zig); ZINC_SPEC_FIT=0: each chat anew.
pub fn specFit() bool {
    return read("ZINC_SPEC_FIT", bool, notZero);
}

/// ZINC_COPY_SHORT: copied text drafts the usual rounds where no long one can run (spec_copy.fill).
/// Null: not said, so on where the GPU is a Mac's (session.copyShortOn).
pub fn copyShort() ?bool {
    return read("ZINC_COPY_SHORT", ?bool, saidOnOff);
}

pub fn longLookup() bool {
    return read("ZINC_LONG_LOOKUP", bool, notZero);
}

/// ZINC_L3_AHEAD=N: threads that read a drafted round's likely experts while the card routes.
pub fn l3Ahead() usize {
    return read("ZINC_L3_AHEAD", usize, integer(usize, 0));
}

/// ZINC_ROUND_PARTS=N: pieces an expert is cut into in a drafted round on the processor.
pub fn roundParts() usize {
    return read("ZINC_ROUND_PARTS", usize, integer(usize, 0));
}

pub fn pfAhead() bool {
    return read("ZINC_PF_AHEAD", bool, notZero);
}

/// ZINC_HC_SLICE=N: tokens a slice of a prompt chunk's hyper-connections.
pub fn hcSlice() usize {
    return read("ZINC_HC_SLICE", usize, integer(usize, 0));
}

/// ZINC_VK_F16_GEMM=1: a prompt's multiplies on f16 cooperative matrices.
pub fn vkF16Gemm() bool {
    return read("ZINC_VK_F16_GEMM", bool, switchedOn);
}

/// ZINC_METAL_GEMM=1: a prompt's int8 multiplies on a Mac's simdgroup matrices.
pub fn metalGemm() bool {
    return read("ZINC_METAL_GEMM", bool, switchedOn);
}

/// ZINC_NUDGE=1: each written token's input on the CPU moved by the last bit, to see how far rounding alone
/// carries a text (against what another engine changes).
pub fn nudge() bool {
    return read("ZINC_NUDGE", bool, switchedOn);
}

/// ZINC_PLE_ROUND_GPU=1: a drafted round's PLE step on the GPU.
pub fn pleRoundGpu() bool {
    return read("ZINC_PLE_ROUND_GPU", bool, switchedOn);
}

pub fn mtpHeadQ4() bool {
    return read("ZINC_MTP_HEAD_Q4", bool, notZero);
}

pub fn mtpTop() bool {
    return read("ZINC_MTP_TOP", bool, notZero);
}

pub fn specRouteStats() bool {
    return read("ZINC_SPEC_ROUTE_STATS", bool, equals("1"));
}

pub fn kldPos() bool {
    return read("ZINC_KLD_POS", bool, present);
}

pub fn routeHist() bool {
    return read("ZINC_ROUTE_HIST", bool, present);
}

pub fn startupProf() bool {
    return read("ZINC_STARTUP_PROF", bool, present);
}

pub fn ttftProf() bool {
    return read("ZINC_TTFT_PROF", bool, present);
}

pub fn scopeForce() bool {
    return read("ZINC_SCOPE_FORCE", bool, present);
}

pub fn captureDir() ?[:0]const u8 {
    return read("ZINC_CAPTURE_DIR", ?[:0]const u8, ownedString);
}

pub fn commit() ?[:0]const u8 {
    return read("ZINC_COMMIT", ?[:0]const u8, ownedString);
}

pub fn dflashDump() ?[:0]const u8 {
    return read("ZINC_DFLASH_DUMP", ?[:0]const u8, ownedString);
}

pub fn logitsOut() ?[:0]const u8 {
    return read("ZINC_LOGITS_OUT", ?[:0]const u8, ownedString);
}

pub fn topOut() ?[:0]const u8 {
    return read("ZINC_TOP_OUT", ?[:0]const u8, ownedString);
}

pub fn topIn() ?[:0]const u8 {
    return read("ZINC_TOP_IN", ?[:0]const u8, ownedString);
}

pub fn routeTrace() ?[:0]const u8 {
    return read("ZINC_ROUTE_TRACE", ?[:0]const u8, ownedString);
}

pub fn traceDump() ?[:0]const u8 {
    return read("ZINC_TRACE_DUMP", ?[:0]const u8, ownedString);
}

pub fn uiDemo() ?[:0]const u8 {
    return read("ZINC_UI_DEMO", ?[:0]const u8, ownedString);
}

pub fn kernList() bool {
    return read("ZINC_KERN_LIST", bool, present);
}

pub fn vkNoXferq() bool {
    return read("ZINC_VK_NO_XFERQ", bool, present);
}

pub fn netTest() bool {
    return read("ZINC_NET_TEST", bool, present);
}

pub fn oomTests() bool {
    return read("ZINC_OOM_TESTS", bool, present);
}

pub fn testNoCgroup() bool {
    return read("ZINC_TEST_NO_CGROUP", bool, present);
}

pub fn isa() ?[:0]const u8 {
    return read("ZINC_ISA", ?[:0]const u8, ownedString);
}

/// ZINC_SME: 0 off, anything else on; unset (null) the default (engine/trunk_sme.zig).
pub fn sme() ?bool {
    return read("ZINC_SME", ?bool, struct {
        fn parse(v: ?[:0]const u8) ?bool {
            return if (v == null) null else switchedOn(v);
        }
    }.parse);
}

pub fn realTok() ?[:0]const u8 {
    return read("ZINC_REAL_TOK", ?[:0]const u8, ownedString);
}

pub fn scratch() ?[:0]const u8 {
    return read("ZINC_SCRATCH", ?[:0]const u8, ownedString);
}

pub fn vkIsa() ?[:0]const u8 {
    return read("ZINC_VK_ISA", ?[:0]const u8, ownedString);
}

pub fn vkProf() ?[:0]const u8 {
    return read("ZINC_VK_PROF", ?[:0]const u8, ownedString);
}

fn nonempty(value: ?[:0]const u8) bool {
    return (value orelse return false).len != 0;
}

fn unsigned(comptime T: type, comptime default: T) fn (?[:0]const u8) T {
    return struct {
        fn parse(value: ?[:0]const u8) T {
            return std.fmt.parseUnsigned(T, value orelse return default, 10) catch default;
        }
    }.parse;
}

fn parseHangSeconds(value: ?[:0]const u8) ?u64 {
    return std.fmt.parseUnsigned(u64, value orelse return null, 10) catch null;
}

fn parseShuffle(value: ?[:0]const u8) ?u64 {
    const v = value orelse return null;
    if (v.len == 0) return null;
    return std.fmt.parseInt(u64, v, 0) catch @panic("bad ZINC_TEST_SHUFFLE");
}

pub fn requireGpu() bool {
    return read("ZINC_REQUIRE_GPU", bool, equals("1"));
}

pub fn testBail() bool {
    return read("ZINC_TEST_BAIL", bool, nonempty);
}

pub fn testFrom() ?[:0]const u8 {
    return read("ZINC_TEST_FROM", ?[:0]const u8, ownedString);
}

pub fn testGpuHang() ?u64 {
    return read("ZINC_TEST_GPU_HANG", ?u64, optionalInt(u64));
}

/// Seconds after its start at which serve takes the card's memory for lost (server/after_sleep.zig).
pub fn testGpuGone() ?u64 {
    return read("ZINC_TEST_GPU_GONE", ?u64, optionalInt(u64));
}

pub fn testHangS() ?u64 {
    return read("ZINC_TEST_HANG_S", ?u64, parseHangSeconds);
}

pub fn testReport() ?[:0]const u8 {
    return read("ZINC_TEST_REPORT", ?[:0]const u8, ownedString);
}

/// "2/6": the second of six parts of the tier, which run beside each other (build.zig, -Dtest-parts).
pub fn testPart() ?[2]usize {
    return read("ZINC_TEST_PART", ?[2]usize, parsePart);
}

fn parsePart(raw: ?[:0]const u8) ?[2]usize {
    const v = raw orelse return null;
    const i = std.mem.indexOfScalar(u8, v, '/') orelse return null;
    const k = std.fmt.parseInt(usize, v[0..i], 10) catch return null;
    const n = std.fmt.parseInt(usize, v[i + 1 ..], 10) catch return null;
    return if (k >= 1 and k <= n) .{ k - 1, n } else null;
}

pub fn testShuffle() ?u64 {
    return read("ZINC_TEST_SHUFFLE", ?u64, parseShuffle);
}

pub fn testSlowest() usize {
    return read("ZINC_TEST_SLOWEST", usize, unsigned(usize, 10));
}

pub fn testTier() ?[:0]const u8 {
    return read("ZINC_TEST_TIER", ?[:0]const u8, ownedString);
}

pub fn testVerbose() bool {
    return read("ZINC_TEST_VERBOSE", bool, nonempty);
}

pub fn testVramMib() u64 {
    return read("ZINC_TEST_VRAM_MIB", u64, integer(u64, 1024));
}
