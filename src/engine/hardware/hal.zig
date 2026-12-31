//! The GPU backend interface (CUDA, Vulkan, HIP, Metal): devices, memory, streams, events
//! and kernel modules, and the choice of the card.
const std = @import("std");
pub const mem = @import("../memory_planner/mem.zig");
const choose_card = @import("hal/choose_card.zig");
const on_cuda = @import("hal/on_cuda.zig");
const on_any = @import("hal/on_any.zig");
const slow_start = @import("hal/slow_start.zig");
pub const DevInfo = choose_card.DevInfo;
pub const min_cc = choose_card.min_cc;
pub const ccOf = choose_card.ccOf;
pub const cudaUsable = choose_card.cudaUsable;
pub const Cand = choose_card.Cand;
pub const Pick = choose_card.Pick;
pub const pickCuda = choose_card.pickCuda;
pub const pickVulkan = choose_card.pickVulkan;
pub const vulkanOrdinal = choose_card.vulkanOrdinal;
pub const jitKept = slow_start.jitKept;
pub const jitKeptWith = slow_start.jitKeptWith;
pub const ptxTargetCc = slow_start.ptxTargetCc;
pub const isPtx = slow_start.isPtx;
pub const timedLoad = slow_start.timedLoad;
const Dispatch = on_any.Dispatch;
pub const Cuda = on_cuda.Cuda;

pub const DevPtr = u64;
pub const Stream = ?*anyopaque;
pub const Event = ?*anyopaque;
pub const Module = ?*anyopaque;
pub const Func = ?*anyopaque;

/// Ordinal that means "pick for me" (auto `--gpu`): a capable card, most VRAM.
pub const auto_ordinal: c_int = -1;

/// Zero-copy mapped host ring for 4 KB layer-boundary activations (docs/11 §4, docs/17 §6).
pub const HostRing = extern struct {
    host_ptr: ?*anyopaque = null,
    dev_ptr: DevPtr = 0,
    bytes: usize = 0,
};

/// Existing host memory a kernel can read (hostMap): its device address; owned when the
/// mapping page-locked it (hostUnregister frees it), else it lay in a range locked already.
pub const HostMap = struct { dev: DevPtr, owned: bool };

extern "c" fn zinc_cuda_init(device_ordinal: c_int) bool;
pub extern "c" fn zinc_cuda_device_count() c_int;
extern "c" fn zinc_cuda_set_device(device_ordinal: c_int) bool;
extern "c" fn zinc_cuda_shutdown() void;
extern "c" fn zinc_cuda_dev_info(out: *DevInfo) bool;
pub extern "c" fn zinc_cuda_dev_info_at(ordinal: c_int, out: *DevInfo) bool;
extern "c" fn zinc_cuda_display() c_int;
extern "c" fn zinc_cuda_mem_info(out_free: *u64, out_total: *u64) bool;
extern "c" fn zinc_cuda_buf_alloc(bytes: usize) DevPtr;
extern "c" fn zinc_cuda_buf_free(ptr: DevPtr) void;
extern "c" fn zinc_cuda_buf_upload(dst: DevPtr, src: *const anyopaque, bytes: usize, s: Stream) bool;
extern "c" fn zinc_cuda_buf_download(dst: *anyopaque, src: DevPtr, bytes: usize, s: Stream) bool;
extern "c" fn zinc_cuda_buf_copy(dst: DevPtr, src: DevPtr, bytes: usize, s: Stream) bool;
extern "c" fn zinc_cuda_vmm_granularity() usize;
extern "c" fn zinc_cuda_va_reserve(bytes: usize) DevPtr;
extern "c" fn zinc_cuda_va_free(p: DevPtr, bytes: usize) void;
extern "c" fn zinc_cuda_vmm_map(p: DevPtr, bytes: usize) u64;
extern "c" fn zinc_cuda_vmm_unmap(p: DevPtr, bytes: usize, h: u64) void;
extern "c" fn zinc_cuda_stream_create() Stream;
extern "c" fn zinc_cuda_graphs_available() bool;
extern "c" fn zinc_cuda_capture_begin(s: Stream) bool;
extern "c" fn zinc_cuda_capture_end(s: Stream, exec: *?*anyopaque) bool;
extern "c" fn zinc_cuda_graph_launch(exec: *anyopaque, s: Stream) bool;
extern "c" fn zinc_cuda_graph_destroy(exec: ?*anyopaque) void;
extern "c" fn zinc_cuda_stream_destroy(s: Stream) void;
extern "c" fn zinc_cuda_stream_sync(s: Stream) bool;
extern "c" fn zinc_cuda_wait_flag(f: *const volatile u32, s: Stream) bool;
extern "c" fn zinc_cuda_event_create() Event;
extern "c" fn zinc_cuda_event_create_timed() Event;
extern "c" fn zinc_cuda_event_elapsed(a: Event, b: Event, ms: *f32) bool;
extern "c" fn zinc_cuda_event_destroy(e: Event) void;
extern "c" fn zinc_cuda_event_record(e: Event, s: Stream) bool;
extern "c" fn zinc_cuda_event_sync(e: Event) bool;
extern "c" fn zinc_cuda_event_done(e: Event) bool;
extern "c" fn zinc_cuda_stream_wait_event(s: Stream, e: Event) bool;
extern "c" fn zinc_cuda_host_register(p: *const anyopaque, bytes: usize) bool;
extern "c" fn zinc_cuda_host_unregister(p: *const anyopaque) void;
pub extern "c" fn zinc_cuda_host_map(p: *const anyopaque, bytes: usize, owned: *bool) u64;
extern "c" fn zinc_cuda_host_ring_alloc(bytes: usize, out: *HostRing) bool;
extern "c" fn zinc_cuda_host_ring_free(ring: *HostRing) void;
extern "c" fn zinc_cuda_load_ptx(ptx_src: [*:0]const u8) Module;
extern "c" fn zinc_cuda_load_err() c_int;
extern "c" fn zinc_cuda_unload_module(mod: Module) void;
extern "c" fn zinc_cuda_get_func(mod: Module, name: [*:0]const u8) Func;
extern "c" fn zinc_cuda_launch(fn_ptr: Func, gx: u32, gy: u32, gz: u32, bx: u32, by: u32, bz: u32, smem: u32, s: Stream, params: [*]?*anyopaque) bool;
pub extern "c" fn zinc_cuda_last_error() c_int;
extern "c" fn zinc_cuda_clear_last_error() void;
extern "c" fn zinc_hip_clear_last_error() void;

/// Faults after which the CUDA context is dead (every later call fails): illegal
/// address (700), launch failure (719), context destroyed/launch timeout/pending
/// launch (711/712/715), invalid context (711), unspecified launch (715/750 class).
pub fn stickyCode(code: c_int) bool {
    return switch (code) {
        700, 711, 712, 715, 719, 750 => true,
        else => false,
    };
}

/// The context is dead: allocations fail as GpuOom and memory info disappears, yet
/// host math still works. Recover by falling back to the host path for good (there
/// is no portable context rebuild: every device pointer and graph dies with it).
pub var ctx_dead = false;

/// The device path was retired by the server (a GPU failure latched the engine)
/// and lost its pointers: /health and /zinc/stats say retired even then. The
/// first failure's error name, for `gpu_error`.
pub var retired = std.atomic.Value(bool).init(false);
pub var retired_err = std.atomic.Value(u32).init(0); // 0: none; else 1 + the enum index

pub const FailKind = enum(u32) { none, GpuSyncFailed, GpuTransferFailed, GpuLaunchFailed, GpuGraphFailed, GpuEventFailed, GpuDead, GpuOom, Other };

/// GPU state for /health and /zinc/stats: none (no Gpu), ok (alive), retired.
pub const GpuState = struct {
    state: []const u8 = "none", // none | ok | retired
    error_name: ?[]const u8 = null,

    pub fn degraded(self: GpuState) bool {
        return std.mem.eql(u8, self.state, "retired");
    }
};

/// Record a retirement (first failure's name sticks; a later one does not rewrite it).
pub fn noteRetired(e: anyerror) void {
    const name = @errorName(e);
    const kind: FailKind = std.meta.stringToEnum(FailKind, name) orelse .Other;
    _ = retired_err.cmpxchgWeak(0, @backingInt(kind) + 1, .acq_rel, .acquire);
    retired.store(true, .release);
}

/// The retired error's name, if any.
pub fn retiredError() ?[]const u8 {
    const v = retired_err.load(.acquire);
    if (v == 0) return null;
    const k: FailKind = @fromBackingInt(@intCast(v - 1));
    return if (k == .none) null else @tagName(k);
}

/// Is the device path retired (by the engine latch, the scheduler or ctx_dead)?
pub fn isRetired() bool {
    return retired.load(.acquire) or ctxDead();
}

/// Tests only: clear the latch between tests (a real sticky fault kills the process's
/// GPU use for good; the runner would otherwise poison every later GPU test).
pub fn resetForTest() void {
    if (!@import("builtin").is_test) return;
    ctx_dead = false;
    retired.store(false, .release);
    retired_err.store(0, .release);
    fail_ops = 0;
    injected_pending.store(0, .release);
    if (!metal and !vulkan() and api == .cuda) {
        zinc_cuda_clear_last_error();
        if (hip) zinc_hip_clear_last_error();
    }
}

pub fn ctxDead() bool {
    if (ctx_dead) return true;
    if (!metal and vulkan() and Vk.lost()) ctx_dead = true;
    if (ctx_dead) return true;
    if (metal or vulkan() or api != .cuda) return false;
    if (stickyCode(Cuda.lastError())) {
        ctx_dead = true;
        return true;
    }
    return false;
}

/// Tests: the next `fail_ops` sync/transfer calls fail (injected fault), once each.
pub var fail_ops: usize = 0;
/// Tests: the call after so many fails.
pub var fail_after: ?usize = null;
pub fn injectFailure() bool {
    if (fail_after) |n| {
        fail_after = if (n > 0) n - 1 else null;
        if (n == 0) fail_ops = 1;
    }
    if (fail_ops == 0) return false;
    fail_ops -= 1;
    _ = injected_pending.fetchAdd(1, .acq_rel);
    return true;
}

/// Injected failures not yet claimed by `Gpu.fail` (tests only): an injected
/// fault retires only its own Gpu, never the process-wide context. Without
/// this, the scheduler's fault test latched `ctx_dead` and every later
/// test's grows failed GpuDead while memInfo reported gigabytes free.
/// A counter, not a bool: `fail_ops = 64` injects many faults, and one
/// incident is reported to `fail` more than once (matvec, then recovery).
pub var injected_pending = std.atomic.Value(u64).init(0);

/// Claim one injected failure; true if one was pending.
pub fn consumeInjected() bool {
    var cur = injected_pending.load(.acquire);
    while (cur > 0) {
        cur = injected_pending.cmpxchgWeak(cur, cur - 1, .acq_rel, .acquire) orelse return true;
    }
    return false;
}

/// ZINC_HIP=1 selects the AMD HIP HAL (hip_hal.c) over CUDA: the same calls, kernels from
/// source through hipRTC (docs/37). Set by Backend.init; never the default.
pub var hip = false;

/// The C entry point `name`: zinc_cuda_<name>, or zinc_hip_<name> when `hip`.
pub inline fn c(comptime name: []const u8) *const @TypeOf(@field(@This(), "zinc_cuda_" ++ name)) {
    const T = @TypeOf(@field(@This(), "zinc_cuda_" ++ name));
    return if (hip) @extern(*const T, .{ .name = "zinc_hip_" ++ name }) else &@field(@This(), "zinc_cuda_" ++ name);
}

pub extern "c" fn zinc_hip_load_source(src: [*:0]const u8, n: c_int, names: [*]const [*:0]const u8, texts: [*]const [*:0]const u8) Module;
pub extern "c" fn zinc_hip_status() [*:0]const u8;
pub extern "c" fn zinc_hip_arch() [*:0]const u8;
pub extern "c" fn zinc_hip_last_error() c_int;

/// A named header for hipRTC (kernel source `#include "name"`).
pub const Header = struct { name: [*:0]const u8, text: [*:0]const u8 };

/// Called when an allocation is refused, with its size; true: VRAM was given back, retry.
pub var oom_hook: ?*const fn (bytes: usize) bool = null;
/// Tests: allocations of more bytes than this are refused (VRAM short, on any GPU).
pub var refuse_above: ?usize = null;
/// Tests: memInfo reports this many free bytes (VRAM pressure at planning time).
pub var fake_free: ?u64 = null;
/// Tests: a card of `total` bytes, `outside` of them another's: free is what the ledger
/// leaves, and an allocation past it is refused at once (counted; no oom_hook retry).
pub const FakeCard = struct {
    total: u64,
    outside: u64,
    refused: usize = 0,
    pub fn free(k: *const FakeCard) u64 {
        return k.total -| k.outside -| mem.vramHeld();
    }
};
pub var fake_card: ?*FakeCard = null;

const GrowTable = struct {
    pub var seen: [32][]const u8 = @splat("");
    var lock: std.atomic.Mutex = .unlocked;
    var fails: [32]u64 = @splat(0); // per site, for tests
    var last: [32]u64 = @splat(0); // its last asked bytes
};

/// Grow-by-realloc sites (engine buffers that free then take a bigger one) report a
/// failed grow here: once per site per run, with the size asked and the free VRAM then,
/// so a fragmentation failure (free >= ask, refused anyway) reads apart from a plain
/// shortage. Cheap: a small static table keyed by site name, no allocation, no clock.
/// A refusal that is not a VRAM refusal (a host OutOfMemory from the zeroing
/// buffer in Gpu.allocFor, a GpuHostRingFailed for pinned RAM) is not a grow
/// failure: counting it here prints a false 'fragmentation?' line. Callers pass
/// the error; only GpuOom/GpuDead are counted.
pub fn noteGrowFail(site: []const u8, bytes: usize, e: anyerror) void {
    if (e != error.GpuOom and e != error.GpuDead) return;
    while (!GrowTable.lock.tryLock()) std.atomic.spinLoopHint();
    defer GrowTable.lock.unlock();
    var i: usize = 0;
    while (i < GrowTable.seen.len and GrowTable.seen[i].len != 0 and !std.mem.eql(u8, GrowTable.seen[i], site)) i += 1;
    if (i == GrowTable.seen.len) return; // table full: stay silent rather than spam
    const first = GrowTable.seen[i].len == 0;
    if (first) GrowTable.seen[i] = site;
    GrowTable.fails[i] += 1;
    GrowTable.last[i] = bytes;
    if (!first) return;
    const free = if (Backend.memInfo()) |m| m.free else 0;
    if (fake_card != null or refuse_above != null or fake_free != null) {
        std.debug.print("zn: VRAM grow failed at {s}: asked {d} bytes, {d} bytes free (injected test refusal)\n", .{ site, bytes, free });
    } else {
        std.debug.print("zn: VRAM grow failed at {s}: asked {d} bytes, {d} bytes free ({s})\n", .{ site, bytes, free, if (free >= bytes) "free covered the ask: fragmentation?" else "plain shortage" });
    }
}

/// Tests: failed grows logged for `site` this run (and the last size asked).
pub fn growFails(site: []const u8) struct { n: u64, last_bytes: u64 } {
    while (!GrowTable.lock.tryLock()) std.atomic.spinLoopHint();
    defer GrowTable.lock.unlock();
    for (GrowTable.seen, GrowTable.fails, GrowTable.last) |s, n, b| {
        if (std.mem.eql(u8, s, site)) return .{ .n = n, .last_bytes = b };
    }
    return .{ .n = 0, .last_bytes = 0 };
}
/// First-start JIT message: loading PTX makes the
/// driver JIT-compile it (seconds for the multi-MB kernel sets) unless its
/// cache already holds the cubin (ms).
/// `timedLoad` warns only when such a load is still running after ~1 s, so
/// a cache hit prints nothing.
pub const jit_msg_ns: u64 = std.time.ns_per_s;
/// Tests: lower the wait so a 200 ms injected load crosses it.
pub var jit_warn_after_ns: u64 = jit_msg_ns;
pub const jit_msg = "zn: preparing the graphics card, once after an update, about half a minute\n";
pub const jit_msg_each = "zn: preparing the graphics card, about half a minute at each start: CUDA_CACHE_DISABLE or CUDA_CACHE_MAXSIZE keeps the driver from saving it\n";

/// Tests: capture the JIT line here instead of stderr.
pub var jit_sink: ?*std.Io.Writer = null;
pub var jit_announced: std.atomic.Value(bool) = .init(false);

pub fn sleepNs(ns: u64) void {
    const pc = @import("../../operating_systems/pc.zig").c; // std.c on POSIX, shim on Windows
    var ts: pc.timespec = .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) };
    _ = pc.nanosleep(&ts, &ts);
}

/// The ledger's side in the HAL (mem.zig): each live device allocation's account and size,
/// so `free` gives back to the account that took it. 0 and unknown pointers give nothing.
pub const ledger = struct {
    var lock: std.atomic.Mutex = .unlocked;
    var map: std.AutoHashMapUnmanaged(DevPtr, Tag) = .empty;
    /// Allocations and frees counted so far (tests: none a token).
    pub var ops: std.atomic.Value(u64) = .init(0);
    pub const Tag = struct { acct: mem.Vram, bytes: u64 };

    pub fn take() void {
        while (!lock.tryLock()) std.atomic.spinLoopHint();
    }
    pub fn note(p: DevPtr, a: mem.Vram, bytes: u64) void {
        if (p == 0) return;
        take();
        defer lock.unlock();
        const g = map.getOrPut(std.heap.c_allocator, p) catch return; // (uncounted, then)
        if (g.found_existing) mem.vram.getPtr(g.value_ptr.acct).give(g.value_ptr.bytes);
        g.value_ptr.* = .{ .acct = a, .bytes = bytes };
        mem.vram.getPtr(a).take(bytes);
        _ = ops.fetchAdd(1, .monotonic);
    }
    pub fn drop(p: DevPtr) void {
        if (p == 0) return;
        take();
        defer lock.unlock();
        const kv = map.fetchRemove(p) orelse return;
        mem.vram.getPtr(kv.value.acct).give(kv.value.bytes);
        _ = ops.fetchAdd(1, .monotonic);
    }
    /// Bytes this process holds on the card.
    pub fn held() u64 {
        var n: u64 = 0;
        for (std.enums.values(mem.Vram)) |a| n += mem.vram.getPtr(a).get();
        return n;
    }
    /// The context is gone: nothing is held.
    pub fn clear() void {
        take();
        defer lock.unlock();
        map.clearAndFree(std.heap.c_allocator);
        mem.vramReset();
    }
    /// Tests: p's account and size.
    pub fn of(p: DevPtr) ?Tag {
        take();
        defer lock.unlock();
        return map.get(p);
    }
};

/// Apple GPUs run the Metal HAL (metal.zig); elsewhere CUDA or Vulkan, picked at init.
/// -Dmetal-sim: that HAL on Linux too, over a simulator (metal/sim).
pub const metal = @import("builtin").os.tag.isDarwin() or @import("debug_env").metal_sim;
/// CUresult of the last CUDA loadPtx (0 elsewhere or after a success); 222 = PTX newer than the driver.
pub fn loadErr() c_int {
    return if (metal or hip or vulkan()) 0 else zinc_cuda_load_err();
}

pub const Backend = if (metal) @import("apple/metal.zig").Backend else Dispatch;
const Vk = @import("vulkan/vulkan.zig").Backend;
/// A driver that never answers a new context gets a stderr line (init_watch.zig).
pub const watch = @import("init_watch.zig");

/// ZINC_GPU=cuda|vulkan|cpu; unset: CUDA when an NVIDIA driver answers, else Vulkan.
/// (On a Mac: engine/hardware/apple/mac_pick.zig, unless ZINC_GPU=metal, ZINC_GPU=cpu or ZINC_METAL=1 decides.)
pub const Api = enum { none, cuda, vulkan };
pub var api: Api = .none;
pub var chosen = false;
/// The backend of the card saved by `zn setup` (app/setup/gpu_saved.zig); ZINC_GPU goes before it.
pub var prefer: Api = .none;
/// A chip that shares the PC's RAM (engine/memory_planner/placement_shared.zig): what it may still take of it, given
/// what this process holds on it. Its driver counts only what the GPU may address.
pub var ram_left: ?*const fn (used: u64) u64 = null;

/// Whether a display runs on the GPU (CUDA's KERNEL_EXEC_TIMEOUT: its watchdog); null when
/// it cannot be told (Vulkan, HIP). A Mac always has one.
pub fn displayOn() ?bool {
    if (comptime metal) return true;
    if (api != .cuda or hip) return null;
    const v = zinc_cuda_display();
    return if (v < 0) null else v != 0;
}

/// Whether the Vulkan HAL is the one in use.
pub fn vulkan() bool {
    return !metal and api == .vulkan;
}

/// On a Mac: its GPU writes the answers and the processor reads the prompts and drafts (app/setup/mac_start.zig decides).
pub var mac_gpu: bool = false;

/// On a Mac: whether Metal is to be used (mac_gpu, ZINC_GPU=metal or ZINC_METAL=1; ZINC_GPU=cpu wins).
pub fn metalWanted() bool {
    const want = if (std.c.getenv("ZINC_GPU")) |v| std.mem.span(v) else "";
    if (std.mem.eql(u8, want, "cpu")) return false;
    return std.mem.eql(u8, want, "metal") or std.c.getenv("ZINC_METAL") != null or mac_gpu;
}

pub fn choose(ordinal: c_int) void {
    chosen = true;
    const want = if (std.c.getenv("ZINC_GPU")) |v| std.mem.span(v) else "";
    if (std.mem.eql(u8, want, "cpu") or std.mem.eql(u8, want, "metal")) return;
    const hip_on = if (std.c.getenv("ZINC_HIP")) |v| std.mem.eql(u8, std.mem.span(v), "1") else false;
    // auto (-1) asks as ordinal 0 does: CUDA when any card answers, the pick after (was
    // init(-1), always false: an NVIDIA box ran on Vulkan, its display unknown)
    if (std.mem.eql(u8, want, "vulkan") or (want.len == 0 and prefer == .vulkan)) {
        api = .vulkan;
    } else if (hip_on or std.mem.eql(u8, want, "cuda") or watch.run(.cuda, zinc_cuda_init, .{@max(ordinal, 0)})) {
        api = .cuda; // (ZINC_HIP=1: the Cuda struct's calls go to hip_hal.c)
        hip = hip_on; // (now: the device count below asks hip_hal.c, not libcuda)
    } else api = .vulkan;
}


test {
    _ = @import("hal_test.zig");
}

test "Cuda.loadSource refuses more headers than its tables hold" {
    // 9 headers overflowed the [8] name/text tables before the guard.
    const hs: [9]Header = @splat(.{ .name = "h", .text = "t" });
    try std.testing.expectError(error.PtxLoadFailed, Cuda.loadSource("x", &hs));
}
