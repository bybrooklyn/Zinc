//! Each call, passed on to the driver in use.
const std = @import("std");
pub const mem = @import("../../memory_planner/mem.zig");
const Vk = @import("../vulkan/vulkan.zig").Backend;
const hal = @import("../hal.zig");
const choose_card = @import("choose_card.zig");
const on_cuda = @import("on_cuda.zig");
const DevPtr = hal.DevPtr;
const Stream = hal.Stream;
const Event = hal.Event;
const Module = hal.Module;
const Func = hal.Func;
pub const DevInfo = choose_card.DevInfo;
const auto_ordinal = hal.auto_ordinal;
pub const Cand = choose_card.Cand;
pub const pickCuda = choose_card.pickCuda;
pub const pickVulkan = choose_card.pickVulkan;
const HostRing = hal.HostRing;
const HostMap = hal.HostMap;
const stickyCode = hal.stickyCode;
const ctxDead = hal.ctxDead;
const injectFailure = hal.injectFailure;
const Header = hal.Header;
const ledger = hal.ledger;
const metal = hal.metal;
const watch = hal.watch;
pub const vulkan = hal.vulkan;
const choose = hal.choose;
pub const Cuda = on_cuda.Cuda;

/// Each call goes to the HAL `api` names.
pub const Dispatch = struct {
    /// The card auto-pick chose (set by init on the auto path; -1 = none yet).
    pub var picked_ordinal: c_int = auto_ordinal;
    pub var picked_why: []const u8 = "";

    /// Every enumerated card on the chosen backend (CUDA: name/CC/VRAM per
    /// ordinal, Vulkan: per-device info) into `buf`. Empty when none answer.
    pub fn candidates(buf: []Cand) []Cand {
        if (!hal.chosen) choose(0);
        if (hal.api == .vulkan) return Vk.candidatesInto(buf);
        if (hal.api == .cuda) return Cuda.candidatesInto(buf);
        return buf[0..0];
    }

    fn notePick(cand: *const Cand, why: []const u8) void {
        picked_ordinal = cand.ordinal;
        picked_why = why;
        std.debug.print("zn: GPU {d} picked: {s} ({d:.1} GiB, {s}); {s}\n", .{ cand.ordinal, cand.nameSlice(), @as(f64, @floatFromInt(cand.vram_total)) / (1 << 30), if (hal.api == .cuda) "capable" else @tagName(backend_kind(cand)), why });
    }
    fn backend_kind(cand: *const Cand) enum { discrete, integrated, other } {
        return switch (cand.rank) {
            0 => .discrete,
            1 => .integrated,
            else => .other,
        };
    }

    pub fn init(ordinal: c_int) bool {
        const kit = @import("../../../tests/testkit.zig"); // tests: as Cuda.init, the tier may hide the GPU
        const t = @import("builtin").is_test;
        if (t and !kit.gpuAllowed()) return false;
        if (!hal.chosen) choose(ordinal);
        if (hal.api == .cuda and hal.hip and ordinal == auto_ordinal) return Cuda.init(0); // (hip_hal.c has no auto-pick)
        if (hal.api == .cuda and ordinal == auto_ordinal) {
            const n = Cuda.deviceCount();
            if (n > 0) {
                var buf: [16]Cand = undefined;
                const m: usize = @intCast(@min(@max(n, 0), 16));
                const cs = Cuda.candidatesInto(buf[0..m]);
                const p = pickCuda(cs);
                if (p.idx) |i| {
                    notePick(&cs[i], p.why);
                    return Cuda.init(cs[i].ordinal);
                }
                std.debug.print("zn: no capable CUDA card (need compute 6.1+); --gpu off runs on the CPU\n", .{});
                return false;
            }
        }
        if (hal.api == .vulkan and ordinal == auto_ordinal) {
            const n = Vk.deviceCount();
            if (n > 0) {
                var buf: [16]Cand = undefined;
                const m: usize = @intCast(@min(@max(n, 0), 16));
                const cs = Vk.candidatesInto(buf[0..m]);
                const p = pickVulkan(cs);
                if (p.idx) |i| {
                    notePick(&cs[i], p.why);
                    return Vk.init(cs[i].ordinal);
                }
                std.debug.print("zn: no usable Vulkan device; --gpu off runs on the CPU\n", .{});
                return false;
            }
        }
        return switch (hal.api) {
            .none => false,
            .cuda => Cuda.init(ordinal),
            .vulkan => blk: {
                const ok = Vk.init(ordinal) and (!t or kit.vramOk());
                if (t and !ok) kit.gpuRefused();
                break :blk ok;
            },
        };
    }
    pub fn deviceCount() c_int {
        if (!hal.chosen) choose(0);
        return if (hal.api == .vulkan) Vk.deviceCount() else if (hal.api == .cuda) Cuda.deviceCount() else 0;
    }
    pub fn setDevice(ordinal: c_int) bool {
        return if (vulkan()) Vk.setDevice(ordinal) else Cuda.setDevice(ordinal);
    }
    pub fn shutdown() void {
        if (vulkan()) Vk.shutdown() else Cuda.shutdown();
        ledger.clear();
    }
    pub fn info() ?DevInfo {
        return if (vulkan()) Vk.info() else Cuda.info();
    }
    pub const MemInfo = struct { free: u64, total: u64 };
    pub fn memInfo() ?MemInfo {
        if (ctxDead()) return null;
        const m = memInfoReal() orelse return null;
        if (hal.fake_card) |k| return .{ .free = k.free(), .total = k.total };
        return if (hal.fake_free) |f| .{ .free = f, .total = m.total } else m;
    }
    fn memInfoReal() ?MemInfo {
        if (vulkan()) {
            const m = Vk.memInfo() orelse return null;
            return .{ .free = if (hal.ram_left) |f| @min(m.free, f(ledger.held())) else m.free, .total = m.total };
        }
        const m = Cuda.memInfo() orelse {
            if (stickyCode(Cuda.lastError())) hal.ctx_dead = true;
            return null;
        };
        return .{ .free = m.free, .total = m.total };
    }
    /// Run before every call below that may block this thread on the GPU (waits, copies,
    /// allocations, frees), when a kernel may be waiting for this thread (xround.zig).
    pub threadlocal var before_wait: ?struct { ctx: *anyopaque, f: *const fn (*anyopaque) void } = null;
    pub inline fn settle() void {
        if (before_wait) |h| h.f(h.ctx);
    }
    /// Device memory counted in `untagged` (allocFor names the account).
    pub fn alloc(bytes: usize) !DevPtr {
        return allocFor(.untagged, bytes);
    }
    /// Device memory counted in account `a` until `free`.
    pub fn allocFor(a: mem.Vram, bytes: usize) !DevPtr {
        settle();
        const p = if (!first_alloc.load(.monotonic) and !first_alloc.swap(true, .acq_rel)) blk: { // the driver's first
            const t = watch.begin(if (vulkan()) .vulkan else .cuda);
            defer watch.end(t);
            break :blk try allocNow(bytes);
        } else try allocNow(bytes);
        ledger.note(p, a, bytes);
        return p;
    }
    var first_alloc = std.atomic.Value(bool).init(false);
    fn allocNow(bytes: usize) !DevPtr {
        if (ctxDead()) return error.GpuDead;
        if (hal.refuse_above) |r| if (bytes > r) return error.GpuOom; // (tests: CUDA's and Vulkan's)
        if (hal.fake_card) |k| if (bytes > k.free()) {
            k.refused += 1;
            return error.GpuOom;
        };
        if (!vulkan()) return Cuda.alloc(bytes);
        const p = Vk.alloc(bytes);
        if (p != 0) return p;
        if (hal.oom_hook) |h| if (h(bytes)) {
            const q = Vk.alloc(bytes);
            if (q != 0) return q;
        };
        return error.GpuOom;
    }
    pub fn vmmGranularity() usize {
        return if (vulkan()) 0 else Cuda.vmmGranularity();
    }
    pub fn vaReserve(bytes: usize) !DevPtr {
        return if (vulkan()) error.Unsupported else Cuda.vaReserve(bytes);
    }
    pub fn vaFree(p: DevPtr, bytes: usize) void {
        if (!vulkan()) Cuda.vaFree(p, bytes);
    }
    pub fn vmmMap(p: DevPtr, bytes: usize) !u64 {
        return vmmMapFor(.untagged, p, bytes);
    }
    /// vmmMap counted in account `a` until vmmUnmap.
    pub fn vmmMapFor(a: mem.Vram, p: DevPtr, bytes: usize) !u64 {
        const h = if (vulkan()) return error.Unsupported else try Cuda.vmmMap(p, bytes);
        ledger.note(p, a, bytes);
        return h;
    }
    pub fn vmmUnmap(p: DevPtr, bytes: usize, h: u64) void {
        ledger.drop(p);
        if (!vulkan()) Cuda.vmmUnmap(p, bytes, h);
    }
    pub fn free(ptr: DevPtr) void {
        settle();
        ledger.drop(ptr);
        if (vulkan()) Vk.free(ptr) else Cuda.free(ptr);
        if (vulkan() and ptr != 0) graphsInvalidate();
    }

    /// Vulkan command-buffer graphs bake device addresses in push constants: freeing a
    /// buffer may recycle its address, so every recorded graph on every stream is stale.
    /// Hooks registered by gpu.zig (the graph owner) run here; a no-op on other backends.
    pub fn graphsInvalidate() void {
        if (!vulkan()) return;
        var i: usize = 0;
        while (i < n_graph_hooks) : (i += 1) graph_hooks[i]();
    }
    const max_graph_hooks = 8;
    var graph_hooks: [max_graph_hooks]*const fn () void = @splat(&struct {
        fn f() void {}
    }.f);
    var n_graph_hooks: usize = 0;
    pub fn onGraphInvalidate(hook: *const fn () void) void {
        if (n_graph_hooks < max_graph_hooks) {
            graph_hooks[n_graph_hooks] = hook;
            n_graph_hooks += 1;
        }
    }
    pub fn upload(dst: DevPtr, src: []const u8, s: Stream) !void {
        settle();
        if (injectFailure()) return error.GpuTransferFailed;
        return if (vulkan()) Vk.upload(dst, src, s) else Cuda.upload(dst, src, s);
    }
    pub fn download(dst: []u8, src: DevPtr, s: Stream) !void {
        settle();
        if (injectFailure()) return error.GpuTransferFailed;
        return if (vulkan()) Vk.download(dst, src, s) else Cuda.download(dst, src, s);
    }
    pub fn copy(dst: DevPtr, src: DevPtr, bytes: usize, s: Stream) !void {
        if (injectFailure()) return error.GpuTransferFailed;
        return if (vulkan()) Vk.copy(dst, src, bytes, s) else Cuda.copy(dst, src, bytes, s);
    }
    pub fn createStream() Stream {
        return if (vulkan()) Vk.createStream() else Cuda.createStream();
    }
    pub fn destroyStream(s: Stream) void {
        if (vulkan()) Vk.destroyStream(s) else Cuda.destroyStream(s);
    }
    pub fn syncStream(s: Stream) !void {
        settle();
        if (injectFailure()) return error.GpuSyncFailed;
        return if (vulkan()) Vk.syncStream(s) else Cuda.syncStream(s);
    }
    pub fn waitFlag(f: *const volatile u32, s: Stream) !void {
        settle();
        if (injectFailure()) return error.GpuSyncFailed;
        return if (vulkan()) Vk.waitFlag(f, s) else Cuda.waitFlag(f, s);
    }
    pub fn createEvent() Event {
        return if (vulkan()) Vk.createEvent() else Cuda.createEvent();
    }
    pub fn createTimedEvent() Event {
        return if (vulkan()) Vk.createTimedEvent() else Cuda.createTimedEvent();
    }
    pub fn elapsedMs(a: Event, b: Event) f32 {
        return if (vulkan()) Vk.elapsedMs(a, b) else Cuda.elapsedMs(a, b);
    }
    pub fn destroyEvent(e: Event) void {
        if (vulkan()) Vk.destroyEvent(e) else Cuda.destroyEvent(e);
    }
    pub fn recordEvent(e: Event, s: Stream) !void {
        return if (vulkan()) Vk.recordEvent(e, s) else Cuda.recordEvent(e, s);
    }
    pub fn syncEvent(e: Event) !void {
        settle();
        return if (vulkan()) Vk.syncEvent(e) else Cuda.syncEvent(e);
    }
    /// Whether e's last record has completed, without waiting (CUDA and HIP; Vulkan: false).
    pub fn eventDone(e: Event) bool {
        return !vulkan() and Cuda.eventDone(e);
    }
    pub fn waitEvent(s: Stream, e: Event) !void {
        return if (vulkan()) Vk.waitEvent(s, e) else Cuda.waitEvent(s, e);
    }
    pub fn hostRegister(p: []const u8) bool {
        return if (vulkan()) Vk.hostRegister(p) else Cuda.hostRegister(p);
    }
    pub fn hostUnregister(p: []const u8) void {
        if (vulkan()) Vk.hostUnregister(p) else Cuda.hostUnregister(p);
    }
    /// Page-lock p and map it so kernels read it at the returned device address (CUDA only;
    /// owned: free with hostUnregister; else it lay in a range page-locked already). null:
    /// not mapped, the caller keeps to VRAM.
    pub fn hostMap(p: []const u8) ?HostMap {
        if (vulkan() or hal.hip or metal) return null;
        return Cuda.hostMap(p);
    }
    /// Pinned host memory, counted in RAM's `staging`. Not in RssAnon: CUDA's pinned pages
    /// are the driver's shared mapping (RssShmem; on a 3070 Ti a touched 64 MiB ring
    /// moved RssAnon 0, RssShmem 64 MiB), so the ledger keeps staging out of `runtime`.
    pub fn allocHostRing(bytes: usize) !HostRing {
        const r = if (vulkan()) try Vk.allocHostRing(bytes) else try Cuda.allocHostRing(bytes);
        mem.ram.getPtr(.staging).take(r.bytes);
        return r;
    }
    pub fn freeHostRing(ring: *HostRing) void {
        if (ring.host_ptr != null) mem.ram.getPtr(.staging).give(ring.bytes);
        if (vulkan()) Vk.freeHostRing(ring) else Cuda.freeHostRing(ring);
    }
    /// VRAM the CPU can address too, uncached there and not cleared (Vulkan only), counted in
    /// account `a` until freeBar.
    pub fn allocBar(a: mem.Vram, bytes: usize) !HostRing {
        if (metal or !vulkan()) return error.Unsupported;
        if (ctxDead()) return error.GpuDead;
        const r = try Vk.allocBar(bytes);
        ledger.note(r.dev_ptr, a, bytes);
        return r;
    }
    pub fn freeBar(ring: *HostRing) void {
        ledger.drop(ring.dev_ptr);
        Vk.freeHostRing(ring);
    }
    /// PTX for CUDA; Vulkan loads its embedded SPIR-V and ignores it.
    pub fn loadPtx(ptx: [*:0]const u8) !Module {
        return if (vulkan()) Vk.loadModule() else Cuda.loadPtx(ptx);
    }
    /// HIP's kernels from source (hipRTC); not on Vulkan.
    pub fn loadSource(src: [*:0]const u8, headers: []const Header) !Module {
        return if (vulkan()) error.PtxLoadFailed else Cuda.loadSource(src, headers);
    }
    pub fn hipStatus() []const u8 {
        return if (vulkan()) "Vulkan in use" else Cuda.hipStatus();
    }
    pub fn hipArch() []const u8 {
        return if (vulkan()) "" else Cuda.hipArch();
    }
    pub fn unloadModule(m: Module) void {
        if (vulkan()) Vk.unloadModule(m) else Cuda.unloadModule(m);
    }
    pub fn getFunc(m: Module, name: [*:0]const u8) !Func {
        return if (vulkan()) Vk.getFunc(m, name) else Cuda.getFunc(m, name);
    }
    /// Vulkan: the sizes read from the SPIR-V; CUDA: null (gpu.zig reads the PTX).
    pub fn paramSizes(f: Func, out: *[24]u8) ?usize {
        return if (vulkan()) Vk.paramSizes(f, out) else null;
    }
    pub fn lastError() c_int {
        return if (vulkan() or metal) 0 else Cuda.lastError();
    }
    pub fn graphsAvailable() bool {
        return if (vulkan()) Vk.graphsAvailable() else Cuda.graphsAvailable();
    }
    pub fn noBarrier(s: Stream) void {
        if (vulkan()) Vk.noBarrier(s);
    }
    pub fn captureBegin(s: Stream) bool {
        return if (vulkan()) Vk.captureBegin(s) else Cuda.captureBegin(s);
    }
    pub fn captureEnd(s: Stream) ?*anyopaque {
        return if (vulkan()) Vk.captureEnd(s) else Cuda.captureEnd(s);
    }
    pub fn graphLaunch(exec: *anyopaque, s: Stream) bool {
        return if (vulkan()) Vk.graphLaunch(exec, s) else Cuda.graphLaunch(exec, s);
    }
    pub fn graphDestroy(exec: ?*anyopaque) void {
        if (vulkan()) Vk.graphDestroy(exec) else Cuda.graphDestroy(exec);
    }
    pub fn launch(f: Func, grid: [3]u32, block: [3]u32, smem: u32, s: Stream, params: []?*anyopaque) !void {
        return if (vulkan()) Vk.launch(f, grid, block, smem, s, params) else Cuda.launch(f, grid, block, smem, s, params);
    }
};
