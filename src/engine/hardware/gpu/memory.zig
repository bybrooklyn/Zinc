//! Memory on the card that is no weight, and the recorded steps that point into it.
const std = @import("std");
const hal = @import("../hal.zig");
pub const mem = @import("../../memory_planner/mem.zig");
const gpu_zig = @import("../gpu.zig");
const B = gpu_zig.B;
const Gpu = gpu_zig.Gpu;
const now = Gpu.now;
const scr_wait_min = Gpu.scr_wait_min;
const scr_wait_max = Gpu.scr_wait_max;

/// n floats of VRAM, zeroed (the ledger's `untagged`: allocFor names the account).
pub fn allocF32(self: *Gpu, n: usize) !hal.DevPtr {
    return self.allocFor(.untagged, n);
}

/// n floats of VRAM, zeroed, counted in account `a`.
pub fn allocFor(self: *Gpu, a: mem.Vram, n: usize) !hal.DevPtr {
    const d = try B.allocFor(a, @max(1, n) * 4);
    errdefer B.free(d);
    const z = try self.gpa.alloc(f32, @max(1, n));
    defer self.gpa.free(z);
    @memset(z, 0);
    try B.upload(d, std.mem.sliceAsBytes(z), self.stream);
    try B.syncStream(self.stream);
    return d;
}

pub fn freeDev(self: *Gpu, d: hal.DevPtr) void {
    self.dropGraphs();
    B.free(d);
}

/// Forget every recorded graph: a buffer free may recycle its address for a different
/// allocation, and a replay would write the old buffer's address. Next step re-records.
/// Vulkan only: CUDA graphs are addressed by kernels, not baked buffer addresses alone,
/// and main's CUDA path must not change.
pub fn dropGraphs(self: *Gpu) void {
    if (!hal.vulkan() or self.dropping_graphs) return;
    self.dropping_graphs = true;
    defer self.dropping_graphs = false;
    self.segAbort();
    for (self.segs.items) |sg| B.graphDestroy(sg.exec);
    self.segs.clearRetainingCapacity();
}

pub fn liveLock() void {
    while (!Gpu.live_mu.tryLock()) std.atomic.spinLoopHint();
}

pub fn liveAdd(g: *Gpu) void {
    liveLock();
    defer Gpu.live_mu.unlock();
    for (&Gpu.live_items) |*it| if (it.* == null) {
        it.* = g;
        return;
    };
}

pub fn liveRemove(g: *Gpu) void {
    liveLock();
    defer Gpu.live_mu.unlock();
    for (&Gpu.live_items) |*it| if (it.* == g) {
        it.* = null;
        return;
    };
}

pub fn dropLiveGraphs() void {
    var snapshot: [8]?*Gpu = undefined;
    {
        liveLock();
        defer Gpu.live_mu.unlock();
        snapshot = Gpu.live_items;
    }
    for (&snapshot) |*it| if (it.*) |g| g.dropGraphs();
}

/// Host -> VRAM, ordered on the stream.
pub fn put(self: *Gpu, d: hal.DevPtr, data: []const f32) !void {
    if (try self.hand.put(self, d, data)) return;
    try self.segEnd();
    try B.upload(d, std.mem.sliceAsBytes(data), self.cur);
}

/// VRAM -> VRAM, n floats, ordered on the stream.
pub fn copy(self: *Gpu, dst: hal.DevPtr, src: hal.DevPtr, n: usize) !void {
    try self.join();
    try self.segEnd();
    try B.copy(dst, src, n * 4, self.cur);
}

pub fn reserve(self: *Gpu, n: usize) !void {
    if (n <= self.cap) return;
    if (now() < self.scr_until) return error.ScratchWait;
    errdefer {
        self.scr_wait = std.math.clamp(self.scr_wait * 2, scr_wait_min, scr_wait_max);
        self.scr_until = now() + self.scr_wait;
    }
    const cap = std.math.ceilPowerOfTwo(usize, n) catch n;
    // Alloc-before-free: the new pair first, so a refused grow keeps the old
    // scratch usable (never traded for a hole that may not fit). The caller
    // falls back for this call; the next smaller request still runs.
    const dx = B.allocFor(.scratch, cap * 4) catch |e| {
        hal.noteGrowFail("gpu.reserve", cap * 4, e);
        return e;
    };
    errdefer B.free(dx);
    const dy = B.allocFor(.scratch, cap * 4) catch |e| {
        hal.noteGrowFail("gpu.reserve", cap * 4, e);
        return e;
    };
    errdefer B.free(dy);
    var hx = B.allocHostRing(cap * 4) catch |e| {
        hal.noteGrowFail("gpu.reserve", cap * 4, e);
        return e;
    };
    const hy = B.allocHostRing(cap * 4) catch |e| {
        hal.noteGrowFail("gpu.reserve", cap * 4, e);
        B.freeHostRing(&hx);
        return e;
    };
    self.freeScratch();
    self.dx = dx;
    self.dy = dy;
    self.hx = hx;
    self.hy = hy;
    self.cap = cap;
    self.scr_wait = 0;
}

pub fn freeScratch(self: *Gpu) void {
    if (self.dx != 0) B.free(self.dx);
    if (self.dy != 0) B.free(self.dy);
    if (self.hx.host_ptr != null) B.freeHostRing(&self.hx);
    if (self.hy.host_ptr != null) B.freeHostRing(&self.hy);
    self.dx = 0;
    self.dy = 0;
    self.cap = 0;
}
