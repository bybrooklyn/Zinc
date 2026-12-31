//! Matrix times vector or a few vectors, for matrices that lie on the card.
const std = @import("std");
const hal = @import("../hal.zig");
pub const Mat = @import("../cpu/mat.zig").Mat;
const gpu_zig = @import("../gpu.zig");
const B = gpu_zig.B;
const warp_rows_min = gpu_zig.warp_rows_min;
const prof = gpu_zig.prof;
const Gpu = gpu_zig.Gpu;
const q4gRowBytes = gpu_zig.q4gRowBytes;
const q6gRowBytes = gpu_zig.q6gRowBytes;
const Hit = Gpu.Hit;
pub const q8gRowBytes = Gpu.q8gRowBytes;
const max_group = Gpu.max_group;
const now = Gpu.now;

/// How many of ms (from the first) sit back to back in VRAM in one layout, and their rows.
pub fn run0(self: *const Gpu, ms: []const Mat) ?struct { n: usize, rows: usize, hit: Hit } {
    const first = self.findHit(ms[0]) orelse return null;
    var next = first.dev;
    var n: usize = 0;
    var rows: usize = 0;
    for (ms) |m| {
        const h = self.findHit(m) orelse break;
        // Metal: another buffer is out of a launch's reach, though its address may follow on (big
        // buffers come page by page, one after the other)
        if (n > 0 and (first.wrapped or h.wrapped or (hal.metal and h.begins))) break;
        if (h.dev != next or h.q8 != first.q8 or h.q6 != first.q6 or h.q4 != first.q4 or h.gl != first.gl or h.fact != first.fact or m.enc != ms[0].enc or m.cols != ms[0].cols) break;
        next += m.rows * (if (h.q4) q4gRowBytes(m.cols, 64) else if (h.q6) q6gRowBytes(m.cols, 64) else if (h.q8) q8gRowBytes(m.cols, h.gl) else m.rowBytes());
        n += 1;
        rows += m.rows;
        if (gpu_zig.group_off) break;
    }
    return .{ .n = n, .rows = rows, .hit = first };
}

/// Batch two small projections only when both keep the same per-row reduction.
pub fn mvDevSmallPair(self: *Gpu, ms: [2]Mat, x: hal.DevPtr, y: hal.DevPtr) !bool {
    if (!hal.metal and ms[0].rows + ms[1].rows >= warp_rows_min) return false;
    const r = self.run0(&ms) orelse return error.NotResident;
    if (r.n != ms.len) return false;
    if (prof.on) prof.shape(r.rows, ms[0].cols);
    try self.mvHit(r.hit, ms[0].enc, r.rows, ms[0].cols, x, y);
    return true;
}

/// y = [ms[0]; ms[1]; ...] x: one launch per run of matrices uploaded together, a
/// matvec each otherwise. y holds the outputs back to back.
pub fn mvDevMany(self: *Gpu, ms: []const Mat, x: hal.DevPtr, y: hal.DevPtr) !void {
    var i: usize = 0;
    var off: usize = 0;
    while (i < ms.len) {
        const r = self.run0(ms[i..]) orelse return error.NotResident;
        if (prof.on) prof.shape(r.rows, ms[i].cols);
        if (hal.metal and i > 0 and !r.hit.q6 and !r.hit.q4 and !r.hit.fact) self.noBarrier(); // (one launch each, into places of their own)
        try self.mvHit(r.hit, ms[i].enc, r.rows, ms[i].cols, x, y + off * 4);
        i += r.n;
        off += r.rows;
    }
}

pub fn find(self: *const Gpu, m: Mat) ?hal.DevPtr {
    return if (self.findHit(m)) |h| h.dev else null;
}

/// Null for host weights, true for an int8 device copy, false for a native device copy.
pub fn residentQ8(self: *const Gpu, m: Mat) ?bool {
    return if (self.findHit(m)) |hit| hit.q8 else null;
}

/// Whether m's device copy is q6g rows (residentQ8 is true for it too).
pub fn residentQ6(self: *const Gpu, m: Mat) bool {
    return if (self.findHit(m)) |hit| hit.q6 else false;
}

/// Whether m's device copy is q4g rows (residentQ8 is true for it too).
pub fn residentQ4(self: *const Gpu, m: Mat) bool {
    return if (self.findHit(m)) |hit| hit.q4 else false;
}

pub fn findHit(self: *const Gpu, m: Mat) ?Hit {
    const p = @intFromPtr(m.data.ptr);
    var lo: usize = 0;
    var hi = self.regions.items.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (self.regions.items[mid].host <= p) lo = mid + 1 else hi = mid;
    }
    if (lo == 0) return null;
    const r = self.regions.items[lo - 1];
    if (p + m.data.len > r.host + r.len) return null;
    if (!r.q8) return .{ .dev = r.dev + (p - r.host), .q8 = false, .group_rows = r.group_rows, .begins = r.owned and p == r.host };
    // a row view: whole rows of the matrix, mapped by row index
    if ((p - r.host) % r.host_row != 0 or m.data.len % r.host_row != 0) return null;
    return .{ .dev = r.dev + (p - r.host) / r.host_row * r.dev_row, .q8 = true, .gl = r.gl, .fact = r.fact, .group_rows = r.group_rows, .q6 = r.q6, .q4 = r.q4, .wrapped = r.wrapped, .begins = r.owned and p == r.host };
}

/// y = m x on the GPU when `m` is resident. False: the caller computes it.
pub fn matvec(self: *Gpu, m: Mat, x: []const f32, y: []f32) bool {
    return self.matmat(m, 1, x, y);
}

/// Y[t] = m X[t] for n tokens (X is [n][cols], Y is [n][rows]); false as for matvec.
pub fn matmat(self: *Gpu, m: Mat, n: usize, x: []const f32, y: []f32) bool {
    if (self.failed) return false;
    const w = self.findHit(m) orelse {
        self.misses += 1;
        return false;
    };
    self.run(w, m, n, x, y) catch |e| {
        self.missed(e);
        return false;
    };
    return true;
}

/// A multiply that did not run here: the CPU does it.
pub fn missed(self: *Gpu, e: anyerror) void {
    if (!softHostError(e)) self.fail(e);
    if (e == error.ScratchWait) return; // said when it was refused
    if (e == error.GpuOom or e == error.GpuHostRingFailed or e == error.OutOfMemory) {
        if (self.short_said != 0 and now() - self.short_said < 60 * std.time.ns_per_s) return;
        self.short_said = now();
    }
    std.debug.print("zn: GPU matvec failed ({s}); continuing on the CPU\n", .{@errorName(e)});
}

/// One GPU failure ends GPU use for this process: latch `failed`, abort any open
/// capture/buffered segment, and (sticky code) mark the HAL context dead.
/// The host path then serves everything; the next request must not re-fail here.
pub fn fail(self: *Gpu, e: anyerror) void {
    self.segAbort();
    hal.noteRetired(e);
    // An injected fault (tests) retires only this Gpu: latching the
    // process-wide context for it made every later Gpu in the same
    // process fail its grows as GpuDead with gigabytes free (the
    // scheduler's fault test outlived its own resetForTest). Only the
    // The first report on a Gpu claims the injection when one is
    // pending; later reports on the same Gpu stay with that verdict (a
    // real fault's Gpu must still latch on its next report).
    if (!self.failed and hal.consumeInjected()) self.failed_injected = true;
    self.failed = true;
    if (self.failed_injected) return;
    if (e == error.GpuSyncFailed or e == error.GpuTransferFailed or e == error.GpuLaunchFailed or e == error.GpuGraphFailed or e == error.GpuEventFailed or e == error.GpuDead) {
        hal.ctx_dead = true;
    }
    if (hal.stickyCode(hal.Backend.lastError())) hal.ctx_dead = true;
}

pub fn dead(self: *const Gpu) bool {
    return self.failed or hal.ctx_dead;
}

/// Errors a host-path multiply falls back from for that matrix alone: the CPU computes it
/// and later calls still use the GPU (q6 without int8 activations, or no kernel for it; no
/// room: a refused grow keeps the old scratch, and a full card is not a broken one).
pub fn softHostError(e: anyerror) bool {
    return switch (e) {
        error.Q6NeedsAct8, error.Q6NoKernel, error.GpuOom, error.GpuHostRingFailed, error.OutOfMemory, error.ScratchWait => true,
        else => false,
    };
}

pub fn run(self: *Gpu, w: Hit, m: Mat, n: usize, x: []const f32, y: []f32) !void {
    try self.runMany(&.{w}, &.{m}, n, x, &.{y});
}

/// Several matrices over the same input: one upload, a launch each, one download, one wait.
pub fn runMany(self: *Gpu, ws: []const Hit, ms: []const Mat, n: usize, x: []const f32, ys: []const []f32) !void {
    const t0 = now();
    defer self.busy_ns += now() - t0;
    self.trips += 1;
    var total: usize = 0;
    for (ms, ys) |m, y| {
        std.debug.assert(x.len == n * m.cols and y.len == n * m.rows);
        total += y.len;
    }
    try self.reserve(@max(x.len, total));
    const hx: [*]f32 = @ptrCast(@alignCast(self.hx.host_ptr.?));
    const hy: [*]f32 = @ptrCast(@alignCast(self.hy.host_ptr.?));
    @memcpy(hx[0..x.len], x);
    try B.upload(self.dx, std.mem.sliceAsBytes(hx[0..x.len]), self.stream);

    var off: usize = 0;
    for (ws, ms, ys) |w, m, y| {
        // on Metal int8 rows too: the logits after a prompt are then a step's
        const as_step = hal.metal and w.q8 and !w.fact and w.gl == 6 and self.act8 and m.cols % 64 == 0;
        if (w.q6 or w.q4 or as_step) {
            // q6 rows have no float-activation kernels: run the device step's dispatch (the
            // int8 kernels on a quantized x, or the skinny ones) on the uploaded x. Direct
            // launches: the download below reads the outputs this same turn.
            const graphs = self.graphs_on;
            self.graphs_on = false;
            defer self.graphs_on = graphs;
            if (n > 1 or as_step) {
                try self.mmHit(w, m.enc, m.rows, m.cols, n, self.dx, self.dy + off * 4);
            } else {
                try self.mvHit(w, m.enc, m.rows, m.cols, self.dx, self.dy + off * 4);
            }
            off += y.len;
            continue;
        }
        try self.floatRows(false, w, m, n, self.dx, self.dy + off * 4);
        off += y.len;
    }
    try B.download(std.mem.sliceAsBytes(hy[0..total]), self.dy, self.stream);
    try B.syncStream(self.stream);
    off = 0;
    for (ys) |y| {
        @memcpy(y, hy[off..][0..y.len]);
        off += y.len;
    }
}

/// Y = W X on a float x, for weights that are not q6 or q4: a host call's kernels (runMany),
/// launched now or, in_seg, as part of the open segment.
pub fn floatRows(self: *Gpu, comptime in_seg: bool, w: Hit, m: Mat, n: usize, x: hal.DevPtr, y: hal.DevPtr) !void {
    var pw = w.dev;
    var px = x;
    var py = y;
    var rows: u32 = @intCast(m.rows);
    var cols: u32 = @intCast(m.cols);
    var nn: u32 = @intCast(n);
    var gl: u32 = w.gl;
    var params = [_]?*anyopaque{ &pw, &px, &py, &rows, &cols, &nn, &gl };
    var p1 = [_]?*anyopaque{ &pw, &px, &py, &rows, &cols, &gl };
    const use_warp = switch (self.kind) {
        .auto => m.rows >= warp_rows_min,
        .warp => true,
        .block => false,
    };
    const fs = self.funcs(w, m.enc);
    const g = w.q8 and w.gl != 6; // the q8g kernels take gl last
    // (float weights one row at a time on the rows' kernel too: the matvecs add in another order,
    // and the n-gram layers would tell a round of drafts from steps)
    const many = n > 1 or (!w.q8 and self.kind == .auto);
    const f = if (many) fs[2] else if (use_warp) fs[0] else fs[1];
    const grid: [3]u32 = if (many) .{ (rows + 7) / 8, (nn + 7) / 8, 1 } else if (use_warp) .{ (rows + 7) / 8, 1, 1 } else .{ rows, 1, 1 };
    const args: []?*anyopaque = if (many) params[0..if (g) 7 else 6] else p1[0..if (g) 6 else 5];
    if (in_seg) return self.launch(f, grid, .{ 256, 1, 1 }, 0, args);
    try B.launch(f, grid, .{ 256, 1, 1 }, 0, self.stream, args);
    self.launches += 1;
}

/// matmats on device rows, with its bits (mmDevEach quantizes x for int8 weights, which
/// rounds otherwise).
pub fn mmDevAsHost(self: *Gpu, ms: []const Mat, n: usize, x: hal.DevPtr, ys: []const hal.DevPtr) !void {
    for (ms, ys) |m, y| {
        const w = self.findHit(m) orelse return error.NotResident;
        if (!w.q6 and !w.q4) {
            try self.floatRows(true, w, m, n, x, y);
        } else if (n > 1) {
            try self.mmHit(w, m.enc, m.rows, m.cols, n, x, y);
        } else try self.mvHit(w, m.enc, m.rows, m.cols, x, y);
    }
}

/// ys[i] = ms[i] x, all on the GPU in one round trip; false (nothing done) unless every
/// matrix is resident.
pub fn matvecs(self: *Gpu, ms: []const Mat, x: []const f32, ys: []const []f32) bool {
    return self.matmats(ms, 1, x, ys);
}

/// matvecs for n tokens (x [n][cols], each ys[i] [n][rows]).
pub fn matmats(self: *Gpu, ms: []const Mat, n: usize, x: []const f32, ys: []const []f32) bool {
    if (self.failed or ms.len > max_group) return false;
    var ws: [max_group]Hit = undefined;
    for (ms, 0..) |m, i| ws[i] = self.findHit(m) orelse return false;
    self.runMany(ws[0..ms.len], ms, n, x, ys) catch |e| {
        self.missed(e);
        return false;
    };
    return true;
}
