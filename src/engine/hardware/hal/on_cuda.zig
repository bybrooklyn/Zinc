//! Each call on an NVIDIA card (or AMD's twin of it).
const std = @import("std");
const hal = @import("../hal.zig");
const choose_card = @import("choose_card.zig");
const slow_start = @import("slow_start.zig");
pub const DevPtr = hal.DevPtr;
pub const Stream = hal.Stream;
pub const Event = hal.Event;
pub const Module = hal.Module;
pub const Func = hal.Func;
pub const DevInfo = choose_card.DevInfo;
pub const ccOf = choose_card.ccOf;
pub const cudaUsable = choose_card.cudaUsable;
pub const Cand = choose_card.Cand;
pub const HostRing = hal.HostRing;
pub const HostMap = hal.HostMap;
const zinc_cuda_dev_info_at = hal.zinc_cuda_dev_info_at;
const zinc_cuda_host_map = hal.zinc_cuda_host_map;
const zinc_cuda_last_error = hal.zinc_cuda_last_error;
pub const c = hal.c;
const zinc_hip_load_source = hal.zinc_hip_load_source;
const zinc_hip_status = hal.zinc_hip_status;
const zinc_hip_arch = hal.zinc_hip_arch;
const zinc_hip_last_error = hal.zinc_hip_last_error;
pub const Header = hal.Header;
pub const isPtx = slow_start.isPtx;
pub const timedLoad = slow_start.timedLoad;
pub const watch = hal.watch;

pub const Cuda = struct {
    pub fn init(ordinal: c_int) bool {
        hal.hip = if (std.c.getenv("ZINC_HIP")) |v| std.mem.eql(u8, std.mem.span(v), "1") else false;
        const kit = @import("../../../tests/testkit.zig"); // tests: the tier may hide the GPU; VRAM budget
        const t = @import("builtin").is_test;
        if (t and !kit.gpuAllowed()) return false;
        const ok = watch.run(.cuda, c("init"), .{ordinal}) and (!t or kit.vramOk());
        if (t and !ok) kit.gpuRefused();
        return ok;
    }
    pub fn deviceCount() c_int {
        return watch.run(.cuda, c("device_count"), .{});
    }
    pub fn candidatesInto(buf: []Cand) []Cand {
        var k: usize = 0;
        for (0..buf.len) |i| {
            var d: DevInfo = undefined;
            if (!zinc_cuda_dev_info_at(@intCast(i), &d)) continue;
            const cand = &buf[k]; // (k <= i: a card that did not answer leaves no hole)
            cand.* = .{ .ordinal = @intCast(i), .vram_total = d.vram_total, .vram_free = d.vram_free, .cc = ccOf(&d), .usable = cudaUsable(&d) };
            @memcpy(&cand.name, &d.name);
            k += 1;
        }
        return buf[0..k];
    }
    pub fn setDevice(ordinal: c_int) bool {
        return watch.run(.cuda, c("set_device"), .{ordinal});
    }
    pub fn shutdown() void {
        c("shutdown")();
    }
    pub fn info() ?DevInfo {
        var d: DevInfo = undefined;
        return if (c("dev_info")(&d)) d else null;
    }
    pub fn memInfo() ?struct { free: u64, total: u64 } {
        var f: u64 = 0;
        var t: u64 = 0;
        return if (c("mem_info")(&f, &t)) .{ .free = f, .total = t } else null;
    }
    /// On a refusal `oom_hook` may give VRAM back (xadapt.zig); then one retry.
    pub fn alloc(bytes: usize) !DevPtr {
        const p = c("buf_alloc")(bytes);
        if (p != 0) return p;
        if (hal.oom_hook) |h| if (h(bytes)) {
            const q = c("buf_alloc")(bytes);
            if (q != 0) return q;
        };
        return error.GpuOom;
    }
    pub fn lastError() c_int {
        return if (hal.hip) zinc_hip_last_error() else zinc_cuda_last_error();
    }
    /// Virtual memory (xslab.zig): slab granularity, 0 if unsupported.
    pub fn vmmGranularity() usize {
        return c("vmm_granularity")();
    }
    pub fn vaReserve(bytes: usize) !DevPtr {
        const p = c("va_reserve")(bytes);
        return if (p != 0) p else error.GpuOom;
    }
    pub fn vaFree(p: DevPtr, bytes: usize) void {
        c("va_free")(p, bytes);
    }
    /// Back [p, p + bytes) with VRAM: its handle.
    pub fn vmmMap(p: DevPtr, bytes: usize) !u64 {
        const h = c("vmm_map")(p, bytes);
        return if (h != 0) h else error.GpuOom;
    }
    pub fn vmmUnmap(p: DevPtr, bytes: usize, h: u64) void {
        c("vmm_unmap")(p, bytes, h);
    }
    pub fn free(ptr: DevPtr) void {
        c("buf_free")(ptr);
    }
    pub fn upload(dst: DevPtr, src: []const u8, s: Stream) !void {
        if (!c("buf_upload")(dst, src.ptr, src.len, s)) return error.GpuTransferFailed;
    }
    pub fn download(dst: []u8, src: DevPtr, s: Stream) !void {
        if (!c("buf_download")(dst.ptr, src, dst.len, s)) return error.GpuTransferFailed;
    }
    /// VRAM -> VRAM, ordered on the stream.
    pub fn copy(dst: DevPtr, src: DevPtr, bytes: usize, s: Stream) !void {
        if (!c("buf_copy")(dst, src, bytes, s)) return error.GpuTransferFailed;
    }
    pub fn createStream() Stream {
        return c("stream_create")();
    }
    pub fn destroyStream(s: Stream) void {
        c("stream_destroy")(s);
    }
    pub fn syncStream(s: Stream) !void {
        if (!c("stream_sync")(s)) return error.GpuSyncFailed;
    }
    /// Wait for a kernel on s to set f (mapped host memory).
    pub fn waitFlag(f: *const volatile u32, s: Stream) !void {
        if (!c("wait_flag")(f, s)) return error.GpuSyncFailed;
    }
    pub fn createEvent() Event {
        return c("event_create")();
    }
    pub fn createTimedEvent() Event {
        return c("event_create_timed")();
    }
    /// Milliseconds between two recorded timed events (0 if unknown).
    pub fn elapsedMs(a: Event, b: Event) f32 {
        var ms: f32 = 0;
        return if (c("event_elapsed")(a, b, &ms)) ms else 0;
    }
    pub fn destroyEvent(e: Event) void {
        c("event_destroy")(e);
    }
    pub fn recordEvent(e: Event, s: Stream) !void {
        if (!c("event_record")(e, s)) return error.GpuEventFailed;
    }
    pub fn syncEvent(e: Event) !void {
        if (!c("event_sync")(e)) return error.GpuEventFailed;
    }
    pub fn eventDone(e: Event) bool {
        return c("event_done")(e);
    }
    /// Later work on s waits for e's last record; the host does not wait.
    pub fn waitEvent(s: Stream, e: Event) !void {
        if (!c("stream_wait_event")(s, e)) return error.GpuEventFailed;
    }
    /// Page-lock host memory in place, for async copies from it.
    pub fn hostRegister(p: []const u8) bool {
        return c("host_register")(p.ptr, p.len);
    }
    pub fn hostUnregister(p: []const u8) void {
        c("host_unregister")(p.ptr);
    }
    /// Page-lock p and map it into the device address space: the address kernels read it
    /// at, or null (CUDA's cuMemHostRegister with DEVICEMAP).
    pub fn hostMap(p: []const u8) ?HostMap {
        var owned = false;
        const d = zinc_cuda_host_map(p.ptr, p.len, &owned);
        return if (d != 0) .{ .dev = d, .owned = owned } else null;
    }
    pub fn allocHostRing(bytes: usize) !HostRing {
        var r = HostRing{};
        return if (c("host_ring_alloc")(bytes, &r)) r else error.GpuHostRingFailed;
    }
    pub fn freeHostRing(ring: *HostRing) void {
        c("host_ring_free")(ring);
    }
    /// HIP: compile (or fetch from the cache) kernel source with its headers.
    /// First compile is slow like a JIT, so it gets the same one-line warning.
    pub fn loadSource(src: [*:0]const u8, headers: []const Header) !Module {
        var names: [8][*:0]const u8 = undefined;
        var texts: [8][*:0]const u8 = undefined;
        if (headers.len > 8) return error.PtxLoadFailed; // the name/text tables hold 8
        for (headers, 0..) |h, i| {
            names[i] = h.name;
            texts[i] = h.text;
        }
        const Ctx = struct { src: [*:0]const u8, names: *[8][*:0]const u8, texts: *[8][*:0]const u8, n: c_int };
        const ctx = Ctx{ .src = src, .names = &names, .texts = &texts, .n = @intCast(headers.len) };
        return timedLoad(Ctx, ctx, struct {
            fn load(k: Ctx) !Module {
                return zinc_hip_load_source(k.src, k.n, k.names, k.texts) orelse error.PtxLoadFailed;
            }
        }.load, true);
    }
    /// Why the HIP HAL refused (empty if it did not).
    pub fn hipStatus() []const u8 {
        return std.mem.span(zinc_hip_status());
    }
    /// The HIP device's gfx name.
    pub fn hipArch() []const u8 {
        return std.mem.span(zinc_hip_arch());
    }
    pub fn loadPtx(ptx: [*:0]const u8) !Module {
        return timedLoad([*:0]const u8, ptx, struct {
            fn load(p: [*:0]const u8) !Module {
                return c("load_ptx")(p) orelse error.PtxLoadFailed;
            }
        }.load, !hal.hip and isPtx(std.mem.span(ptx)));
    }
    pub fn unloadModule(m: Module) void {
        c("unload_module")(m);
    }
    pub fn getFunc(m: Module, name: [*:0]const u8) !Func {
        return c("get_func")(m, name) orelse error.PtxFuncNotFound;
    }
    pub fn graphsAvailable() bool {
        return c("graphs_available")();
    }
    pub fn captureBegin(s: Stream) bool {
        return c("capture_begin")(s);
    }
    pub fn captureEnd(s: Stream) ?*anyopaque {
        var e: ?*anyopaque = null;
        return if (c("capture_end")(s, &e)) e else null;
    }
    pub fn graphLaunch(exec: *anyopaque, s: Stream) bool {
        return c("graph_launch")(exec, s);
    }
    pub fn graphDestroy(exec: ?*anyopaque) void {
        c("graph_destroy")(exec);
    }
    pub fn launch(f: Func, grid: [3]u32, block: [3]u32, smem: u32, s: Stream, params: []?*anyopaque) !void {
        if (!c("launch")(f, grid[0], grid[1], grid[2], block[0], block[1], block[2], smem, s, params.ptr)) {
            return error.GpuLaunchFailed;
        }
    }
};
