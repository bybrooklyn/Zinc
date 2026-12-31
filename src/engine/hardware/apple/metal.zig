//! The HAL on Apple GPUs (metal_hal.c): the CUDA Backend's calls, kernels from embedded MSL
//! (metal/*.metal, the same names and parameters as matvec.cu). Device pointers are host
//! addresses (unified memory), so transfers are memcpy after the queue drains.
const std = @import("std");
const hal = @import("../hal.zig");
const tape = @import("metal_tape.zig");
const DevPtr = hal.DevPtr;
const Stream = hal.Stream;
const Event = hal.Event;
const Module = hal.Module;
const Func = hal.Func;

/// Every MSL kernel, one library.
pub const source: [:0]const u8 = @embedFile("metal/common.metal") ++ @embedFile("metal/matvec.metal") ++
    @embedFile("metal/trunk.metal") ++ @embedFile("metal/fused.metal") ++ @embedFile("metal/gdn.metal") ++
    @embedFile("metal/experts.metal") ++ @embedFile("metal/xlist.metal") ++ @embedFile("metal/gemm.metal") ++
    @embedFile("metal/attn_kv.metal") ++ @embedFile("metal/attn.metal") ++ @embedFile("metal/pf_attn.metal") ++ @embedFile("metal/prof.metal");

extern "c" fn zinc_mtl_init(ordinal: c_int) bool;
extern "c" fn zinc_mtl_device_count() c_int;
extern "c" fn zinc_mtl_set_device(ordinal: c_int) bool;
extern "c" fn zinc_mtl_shutdown() void;
extern "c" fn zinc_mtl_dev_info(out: *hal.DevInfo) bool;
extern "c" fn zinc_mtl_mem_info(free: *u64, total: *u64) bool;
extern "c" fn zinc_mtl_limits(max_buffer: *u64, unified: *bool) void;
extern "c" fn zinc_mtl_buf_alloc(bytes: usize) DevPtr;
extern "c" fn zinc_mtl_buf_free(p: DevPtr) void;
extern "c" fn zinc_mtl_buf_upload(dst: DevPtr, src: *const anyopaque, n: usize, s: Stream) bool;
extern "c" fn zinc_mtl_buf_download(dst: *anyopaque, src: DevPtr, n: usize, s: Stream) bool;
extern "c" fn zinc_mtl_buf_copy(dst: DevPtr, src: DevPtr, n: usize, s: Stream) bool;
extern "c" fn zinc_mtl_stream_create() Stream;
extern "c" fn zinc_mtl_stream_destroy(s: Stream) void;
extern "c" fn zinc_mtl_stream_sync(s: Stream) bool;
extern "c" fn zinc_mtl_event_create() Event;
extern "c" fn zinc_mtl_event_destroy(e: Event) void;
extern "c" fn zinc_mtl_event_record(e: Event, s: Stream) bool;
extern "c" fn zinc_mtl_event_sync(e: Event) bool;
extern "c" fn zinc_mtl_event_elapsed(a: Event, b: Event, ms: *f32) bool;
extern "c" fn zinc_mtl_stream_wait_event(s: Stream, e: Event) bool;
extern "c" fn zinc_mtl_host_register(p: *const anyopaque, n: usize) bool;
extern "c" fn zinc_mtl_host_unregister(p: *const anyopaque) void;
extern "c" fn zinc_mtl_host_ring_alloc(n: usize, out: *hal.HostRing) bool;
extern "c" fn zinc_mtl_host_ring_free(r: *hal.HostRing) void;
extern "c" fn zinc_mtl_load_source(src: [*:0]const u8) Module;
extern "c" fn zinc_mtl_unload_module(m: Module) void;
extern "c" fn zinc_mtl_get_func(m: Module, name: [*:0]const u8) Func;
extern "c" fn zinc_mtl_param_sizes(f: Func, sizes: *[24]u8) c_int;
extern "c" fn zinc_mtl_launch(f: Func, gx: u32, gy: u32, gz: u32, bx: u32, by: u32, bz: u32, smem: u32, s: Stream, params: [*]?*anyopaque) bool;

extern "c" fn zinc_mtl_wire(p: *const anyopaque, n: usize, set: c_int, s: Stream, at: *u64) ?*anyopaque;
extern "c" fn zinc_mtl_unwire(b: *anyopaque, set: c_int) void;
extern "c" fn zinc_mtl_wire_commit() void;
extern "c" fn zinc_mtl_wire_named(on: bool, more: *bool, s: Stream) u64;
extern "c" fn zinc_mtl_wire_rest(rest: bool, s: Stream) void;
extern "c" fn zinc_mtl_stream_forget(s: Stream) void;
extern "c" fn zinc_mtl_eager() bool;
extern "c" fn zinc_mtl_no_barrier(s: Stream) void;
extern "c" fn zinc_mtl_fill(on: bool) void;
extern "c" fn zinc_mtl_fill_hold(on: bool) void;
extern "c" fn zinc_mtl_gate_sleep(g: *anyopaque, v: u64, ms: u64) bool;
extern "c" fn zinc_mtl_gate_create() ?*anyopaque;
extern "c" fn zinc_mtl_gate_destroy(g: ?*anyopaque) void;
extern "c" fn zinc_mtl_gate_signal(g: *anyopaque, v: u64, s: Stream) void;
extern "c" fn zinc_mtl_gate_wait(g: *anyopaque, v: u64, s: Stream) void;
extern "c" fn zinc_mtl_gate_value(g: *anyopaque) u64;
extern "c" fn zinc_mtl_gate_set(g: *anyopaque, v: u64) void;
extern "c" fn zinc_mtl_stream_flush(s: Stream) void;
extern "c" fn zinc_mtl_stream_broken(s: Stream) bool;

pub const Wired = struct { b: *anyopaque, at: u64, set: Set };
/// What always stays wired, and what macOS can have back between the turns (wireRest).
pub const Set = enum(c_int) { stays, rests };

/// A count that a stream and the CPU raise and wait for in the middle of the stream's work.
pub const Gate = struct {
    g: *anyopaque,

    pub fn create() ?Gate {
        return .{ .g = zinc_mtl_gate_create() orelse return null };
    }
    pub fn destroy(x: Gate) void {
        zinc_mtl_gate_destroy(x.g);
    }
    /// The stream's: raised to v once everything before is done; what follows waits for v.
    pub fn signal(x: Gate, v: u64, s: Stream) void {
        zinc_mtl_gate_signal(x.g, v, s);
    }
    pub fn wait(x: Gate, v: u64, s: Stream) void {
        zinc_mtl_gate_wait(x.g, v, s);
    }
    /// The CPU's.
    pub fn value(x: Gate) u64 {
        return zinc_mtl_gate_value(x.g);
    }
    /// Asleep until it is at v, or for ms at most: whether it is.
    pub fn sleep(x: Gate, v: u64, ms: u64) bool {
        return zinc_mtl_gate_sleep(x.g, v, ms);
    }
    pub fn set(x: Gate, v: u64) void {
        zinc_mtl_gate_set(x.g, v);
    }
};

/// Tests: a kernel the library is asked for and does not have.
pub var missing: ?[]const u8 = null;

pub const Backend = struct {
    /// Auto-pick bookkeeping, same shape as the Dispatch Backend (hal.zig);
    /// Metal has one device, so auto always means ordinal 0 there.
    pub var picked_ordinal: c_int = hal.auto_ordinal;
    pub var picked_why: []const u8 = "";
    /// As the Dispatch Backend's (hal.zig): set while launches wait for the CPU (xgpu.zig), which has
    /// to do its part before anything waits for the stream.
    pub threadlocal var before_wait: ?struct { ctx: *anyopaque, f: *const fn (*anyopaque) void } = null;
    pub inline fn settle() void {
        if (before_wait) |h| h.f(h.ctx);
    }
    /// Memory that kernels reach by the address `at`, from the next wireCommit on; null: refused.
    pub fn wire(m: []const u8, set: Set, s: Stream) ?Wired {
        var at: u64 = 0;
        const b = zinc_mtl_wire(m.ptr, m.len, @backingInt(set), s, &at) orelse return null;
        return .{ .b = b, .at = at, .set = set };
    }
    /// No launch that reads it may run.
    pub fn unwire(w: Wired) void {
        zinc_mtl_unwire(w.b, @backingInt(w.set));
    }
    pub fn wireCommit() void {
        zinc_mtl_wire_commit();
    }
    /// The buffers that launches name join `rests` with the next wireCommit, or leave it: the bytes that lie in the host's
    /// memory, and whether some are new.
    pub fn wireNamed(on: bool, s: Stream) struct { u64, bool } {
        var more = false;
        const n = zinc_mtl_wire_named(on, &more, s);
        return .{ n, more };
    }
    /// What was wired as `rests`: macOS may have it (true), or it is wired again. The addresses hold, but
    /// no launch may read them meanwhile.
    pub fn wireRest(rest: bool, s: Stream) void {
        zinc_mtl_wire_rest(rest, s);
    }
    /// After a sync: nothing of what ran holds the memory it read.
    pub fn forget(s: Stream) void {
        zinc_mtl_stream_forget(s);
    }
    /// A step or a prompt begins (true) or ends: the GPU keeps its clock up in between (metal_fill.h).
    pub fn atWork(on: bool) void {
        zinc_mtl_fill(on);
    }
    /// In a step: the GPU has work of ours from now on (true), or waits for the CPU (metal_fill.h).
    pub fn busy(on: bool) void {
        zinc_mtl_fill_hold(on);
    }
    /// A launch has run when it returns (the simulator).
    pub fn eager() bool {
        return zinc_mtl_eager();
    }
    /// What is recorded goes to the GPU; nothing waits.
    pub fn flushStream(s: Stream) void {
        zinc_mtl_stream_flush(s);
    }
    pub fn broken(s: Stream) bool {
        return zinc_mtl_stream_broken(s);
    }
    pub fn init(ordinal: c_int) bool {
        return zinc_mtl_init(if (ordinal == hal.auto_ordinal) 0 else ordinal);
    }
    pub fn candidatesInto(buf: []hal.Cand) []hal.Cand {
        return buf[0..0];
    }
    pub fn deviceCount() c_int {
        return zinc_mtl_device_count();
    }
    pub fn setDevice(ordinal: c_int) bool {
        return zinc_mtl_set_device(if (ordinal == hal.auto_ordinal) 0 else ordinal);
    }
    /// HIP is not on Apple; gpu.zig names this in a branch Metal never takes.
    pub fn hipStatus() []const u8 {
        return "";
    }
    pub fn shutdown() void {
        zinc_mtl_shutdown();
        hal.ledger.clear();
    }
    pub fn info() ?hal.DevInfo {
        var d: hal.DevInfo = undefined;
        return if (zinc_mtl_dev_info(&d)) d else null;
    }
    pub fn memInfo() ?struct { free: u64, total: u64 } {
        var f: u64 = 0;
        var t: u64 = 0;
        if (hal.ctxDead()) return null; // (as hal's: a dead context is not a healthy card)
        if (!zinc_mtl_mem_info(&f, &t)) return null;
        return if (hal.fake_free) |x| .{ .free = x, .total = t } else .{ .free = f, .total = t };
    }
    /// The largest single buffer, and whether memory is unified.
    pub fn limits() struct { max_buffer: u64, unified: bool } {
        var m: u64 = 0;
        var u = false;
        zinc_mtl_limits(&m, &u);
        return .{ .max_buffer = m, .unified = u };
    }
    pub fn lastError() c_int {
        return 0; // Metal has no sticky context code; failures are per-call
    }
    pub fn alloc(bytes: usize) !DevPtr {
        return allocFor(.untagged, bytes);
    }
    /// As hal's: counted in account `a` until free.
    pub fn allocFor(a: @import("../../memory_planner/mem.zig").Vram, bytes: usize) !DevPtr {
        if (hal.ctxDead()) return error.GpuDead;
        if (hal.refuse_above) |r| if (bytes > r) return error.GpuOom;
        var p = zinc_mtl_buf_alloc(bytes);
        if (p == 0) if (hal.oom_hook) |h| if (h(bytes)) { // (as CUDA and Vulkan: the cache may give room back; one retry)
            p = zinc_mtl_buf_alloc(bytes);
        };
        if (p == 0) return error.GpuOom;
        hal.ledger.note(p, a, bytes);
        return p;
    }
    pub fn free(ptr: DevPtr) void {
        hal.ledger.drop(ptr);
        zinc_mtl_buf_free(ptr);
    }
    /// No virtual memory here: xslab.zig falls back to one fixed allocation.
    pub fn vmmGranularity() usize {
        return 0;
    }
    pub fn vaReserve(_: usize) !DevPtr {
        return error.Unsupported;
    }
    pub fn vaFree(_: DevPtr, _: usize) void {}
    pub fn vmmMap(_: DevPtr, _: usize) !u64 {
        return error.Unsupported;
    }
    pub fn vmmMapFor(_: @import("../../memory_planner/mem.zig").Vram, _: DevPtr, _: usize) !u64 {
        return error.Unsupported;
    }
    pub fn vmmUnmap(_: DevPtr, _: usize, _: u64) void {}
    pub fn upload(dst: DevPtr, src: []const u8, s: Stream) !void {
        if (hal.injectFailure()) return error.GpuTransferFailed;
        settle();
        if (!zinc_mtl_buf_upload(dst, src.ptr, src.len, s)) return error.GpuTransferFailed;
    }
    pub fn download(dst: []u8, src: DevPtr, s: Stream) !void {
        if (hal.injectFailure()) return error.GpuTransferFailed;
        settle();
        if (!zinc_mtl_buf_download(dst.ptr, src, dst.len, s)) return error.GpuTransferFailed;
    }
    pub fn copy(dst: DevPtr, src: DevPtr, bytes: usize, s: Stream) !void {
        if (hal.injectFailure()) return error.GpuTransferFailed;
        if (!zinc_mtl_buf_copy(dst, src, bytes, s)) return error.GpuTransferFailed;
    }
    pub fn createStream() Stream {
        return zinc_mtl_stream_create();
    }
    pub fn destroyStream(s: Stream) void {
        zinc_mtl_stream_destroy(s);
    }
    pub fn syncStream(s: Stream) !void {
        if (hal.injectFailure()) return error.GpuSyncFailed;
        settle();
        if (!zinc_mtl_stream_sync(s)) return error.GpuSyncFailed;
    }
    /// The flag is set once s drains (handoff.zig takes copies on Metal).
    pub fn waitFlag(_: *const volatile u32, s: Stream) !void {
        try syncStream(s);
    }
    pub fn createEvent() Event {
        return zinc_mtl_event_create();
    }
    pub fn createTimedEvent() Event {
        return zinc_mtl_event_create();
    }
    pub fn elapsedMs(a: Event, b: Event) f32 {
        var ms: f32 = 0;
        return if (zinc_mtl_event_elapsed(a, b, &ms)) ms else 0;
    }
    pub fn destroyEvent(e: Event) void {
        zinc_mtl_event_destroy(e);
    }
    pub fn recordEvent(e: Event, s: Stream) !void {
        if (!zinc_mtl_event_record(e, s)) return error.GpuEventFailed;
    }
    pub fn syncEvent(e: Event) !void {
        settle();
        if (!zinc_mtl_event_sync(e)) return error.GpuEventFailed;
    }
    pub fn eventDone(_: Event) bool {
        return false;
    }
    pub fn waitEvent(s: Stream, e: Event) !void {
        if (!zinc_mtl_stream_wait_event(s, e)) return error.GpuEventFailed;
    }
    /// Make host memory usable by kernels in place (no copy): its address is its DevPtr.
    pub fn hostRegister(p: []const u8) bool {
        return zinc_mtl_host_register(p.ptr, p.len);
    }
    pub fn hostUnregister(p: []const u8) void {
        zinc_mtl_host_unregister(p.ptr);
    }
    pub fn allocHostRing(bytes: usize) !hal.HostRing {
        var r = hal.HostRing{};
        return if (zinc_mtl_host_ring_alloc(bytes, &r)) r else error.GpuHostRingFailed;
    }
    pub fn freeHostRing(ring: *hal.HostRing) void {
        zinc_mtl_host_ring_free(ring);
    }
    /// MSL source here (the CUDA backend's PTX).
    pub fn loadPtx(src: [*:0]const u8) !Module {
        return zinc_mtl_load_source(src) orelse error.PtxLoadFailed;
    }
    pub fn unloadModule(m: Module) void {
        zinc_mtl_unload_module(m);
    }
    pub fn getFunc(m: Module, name: [*:0]const u8) !Func {
        if (missing) |x| if (std.mem.eql(u8, x, std.mem.span(name))) return error.PtxFuncNotFound;
        const f = zinc_mtl_get_func(m, name) orelse return error.PtxFuncNotFound;
        if (tape.mode != .off) tape.named(f, std.mem.span(name));
        return f;
    }
    /// Byte sizes of f's parameters, as gpu.zig's ptxParams reads them from PTX.
    pub fn paramSizes(f: Func, out: *[24]u8) ?usize {
        const n = zinc_mtl_param_sizes(f, out);
        return if (n < 0) null else @intCast(n);
    }
    pub fn graphsAvailable() bool {
        return false;
    }
    pub fn captureBegin(_: Stream) bool {
        return false;
    }
    pub fn captureEnd(_: Stream) ?*anyopaque {
        return null;
    }
    pub fn graphLaunch(_: *anyopaque, _: Stream) bool {
        return false;
    }
    pub fn graphDestroy(_: ?*anyopaque) void {}
    pub fn noBarrier(s: Stream) void {
        if (tape.mode == .off) zinc_mtl_no_barrier(s);
    }
    pub fn onGraphInvalidate(_: *const fn () void) void {}
    pub fn launch(f: Func, grid: [3]u32, block: [3]u32, smem: u32, s: Stream, params: []?*anyopaque) !void {
        if (tape.mode != .off) if (tape.nameOf(f)) |name| return tape.launch(f, name, grid, block, smem, s, params);
        return launchNow(f, grid, block, smem, s, params);
    }
    pub fn launchNow(f: Func, grid: [3]u32, block: [3]u32, smem: u32, s: Stream, params: []?*anyopaque) !void {
        if (!zinc_mtl_launch(f, grid[0], grid[1], grid[2], block[0], block[1], block[2], smem, s, params.ptr)) return error.GpuLaunchFailed;
    }
};

test "every kernel's buffer indices run 0, 1, 2, ... (the HAL binds CUDA parameter i to buffer i)" {
    var it = std.mem.splitSequence(u8, source, "kernel void ");
    _ = it.next();
    var n: usize = 0;
    while (it.next()) |rest| {
        const params = rest[0 .. std.mem.indexOfScalar(u8, rest, '{') orelse rest.len];
        var want: usize = 0;
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, params, at, "[[buffer(")) |i| {
            const end = std.mem.indexOfScalarPos(u8, params, i, ')').?;
            try std.testing.expectEqual(want, try std.fmt.parseInt(usize, params[i + 9 .. end], 10));
            want += 1;
            at = end;
        }
        n += 1;
    }
    try std.testing.expect(n >= 30);
    // what Gpu.init looks up must be there, spelled out (no macros)
    for ([_][]const u8{ "mv_warp_bf16(", "mv_block_f16(", "mm_f32(", "mm_q8(", "mv_warp_q8g(", "k_mx_sel(" }) |k|
        try std.testing.expect(std.mem.indexOf(u8, source, k) != null);
}

test "every pointer in the kernels names its address space (the Metal compiler insists)" {
    const gen = @import("metal/sim/gen.zig");
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| if (gen.bare(line)) {
        std.debug.print("no address space: {s}\n", .{line});
        return error.NoAddressSpace;
    };
}
