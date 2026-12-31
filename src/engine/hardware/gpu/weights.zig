//! The model's matrices on their way to the card, in each number format.
const debug_env = @import("debug_env");
const std = @import("std");
const hal = @import("../hal.zig");
pub const Mat = @import("../cpu/mat.zig").Mat;
const tcache = @import("../trunk_cache.zig");
const trunk_wrap = @import("../apple/trunk_wrap.zig");
const gpu_zig = @import("../gpu.zig");
const B = gpu_zig.B;
const envIs = gpu_zig.envIs;
const Gpu = gpu_zig.Gpu;
const q4gRowBytes = gpu_zig.q4gRowBytes;
const q6gRowBytes = gpu_zig.q6gRowBytes;
const Region = Gpu.Region;
const Lent = Gpu.Lent;

pub fn freeVram(_: *const Gpu) u64 {
    return if (B.memInfo()) |m| m.free else 0;
}

/// Copy `m` to VRAM; later matvecs on it, or on a row range of it, run on the GPU.
pub fn upload(self: *Gpu, m: Mat) !void {
    return if (m.enc == .q8r64) self.uploadQ8(m) else self.uploadRaw(m);
}

pub fn uploadRaw(self: *Gpu, m: Mat) !void {
    if (self.find(m) != null) return;
    var hold: ?[]u8 = null;
    defer if (hold) |h| self.gpa.free(h);
    const src = try tcache.rawBytes(self.gpa, self.cache, &.{m}, &hold);
    const dev = try B.allocFor(self.weights, m.data.len);
    errdefer B.free(dev);
    // On the kernels' stream, and waited for: a default-stream copy from pageable memory
    // can return before the data lands, and a non-blocking stream does not wait for it.
    try B.upload(dev, src, self.stream);
    try B.syncStream(self.stream);
    const r: Region = .{ .host = @intFromPtr(m.data.ptr), .len = m.data.len, .dev = dev };
    var i = self.regions.items.len;
    while (i > 0 and self.regions.items[i - 1].host > r.host) i -= 1;
    try self.regions.insert(self.gpa, i, r);
    self.resident_bytes += m.data.len;
}

/// Forget m's VRAM copy (its host memory is about to go: a later allocation at the
/// same address must not find it). Matrices uploaded as a group go together.
pub fn drop(self: *Gpu, m: Mat) void {
    const lo = @intFromPtr(m.data.ptr);
    var i: usize = 0;
    while (i < self.regions.items.len) {
        const r = self.regions.items[i];
        if (r.host >= lo and r.host < lo + @max(m.data.len, 1)) {
            if (self.lent_copy) |k| if (k.dev == r.dev) self.dropLentCopy();
            freeRegion(r);
            _ = self.regions.orderedRemove(i);
        } else i += 1;
    }
}

/// Lend m's VRAM (prefill's expert ring takes the lm_head's): its bytes come down, the
/// region stays (the same address after: recorded graphs stay valid), and nothing may
/// read m until `restore`. The VRAM never goes back to the driver, so restore cannot be
/// refused. Null if m is not resident alone in a buffer of its own.
pub fn lend(self: *Gpu, m: Mat) !?Lent {
    const n = self.lendable(m);
    if (n == 0) return null;
    const r = self.regions.items[self.regionOf(m).?];
    if (self.lent_copy) |k| if (k.dev == r.dev and k.host.len == n) {
        try self.segEnd();
        try B.syncStream(self.stream);
        self.lent_copy = null;
        return k;
    };
    self.dropLentCopy();
    const host = try self.gpa.alloc(u8, n);
    errdefer self.gpa.free(host);
    try self.segEnd();
    try B.syncStream(self.stream);
    try B.download(host, r.dev, self.stream);
    try B.syncStream(self.stream);
    return .{ .dev = r.dev, .host = host };
}

/// Bytes lend(m) would lend: m's device buffer if m is resident alone in it, else 0.
pub fn lendable(self: *const Gpu, m: Mat) usize {
    const r = self.regions.items[self.regionOf(m) orelse return 0];
    if (!r.owned or r.len != m.data.len or (r.group_rows != 0 and r.group_rows != m.rows)) return 0;
    return if (r.q8) m.rows * r.dev_row else r.len;
}

pub fn regionOf(self: *const Gpu, m: Mat) ?usize {
    const p = @intFromPtr(m.data.ptr);
    for (self.regions.items, 0..) |x, i| if (x.host == p) return i;
    return null;
}

/// m's bytes back where lend found them (its borrowers done: their streams synced).
/// `keep`: the host copy stays for the next lend of m (dropLentCopy frees it).
pub fn restore(self: *Gpu, l: Lent, keep: bool) !void {
    var kept = false;
    defer if (!kept) self.gpa.free(l.host);
    try self.segEnd();
    try B.syncStream(self.stream);
    try B.upload(l.dev, l.host, self.stream);
    try B.syncStream(self.stream);
    if (!keep) return;
    self.dropLentCopy();
    self.lent_copy = l;
    kept = true;
}

pub fn dropLentCopy(self: *Gpu) void {
    if (self.lent_copy) |k| self.gpa.free(k.host);
    self.lent_copy = null;
}

pub fn freeRegion(r: Region) void {
    if (r.wrapped) B.hostUnregister(@as([*]const u8, @ptrFromInt(r.host))[0..r.len]) else if (r.owned) B.free(r.dev);
}

/// m read in place (trunk_wrap.zig). False: it has to be copied.
pub fn wrapQ8(self: *Gpu, m: Mat) !bool {
    if (!trunk_wrap.fits(m)) return false;
    try self.regions.ensureUnusedCapacity(self.gpa, 1);
    if (!B.hostRegister(m.data)) return false;
    const at = @intFromPtr(m.data.ptr);
    self.insertRegion(.{ .host = at, .len = m.data.len, .dev = at, .q8 = true, .host_row = m.rowBytes(), .dev_row = m.rowBytes(), .owned = false, .group_rows = @intCast(m.rows), .wrapped = true });
    return true;
}

/// Room for it was reserved: its buffer is on the card already, and must have a record.
pub fn insertRegion(self: *Gpu, r: Region) void {
    var i = self.regions.items.len;
    while (i > 0 and self.regions.items[i - 1].host > r.host) i -= 1;
    self.regions.insertAssumeCapacity(i, r);
}

/// Device bytes of an int8 row with a scale per 2^gl.
pub fn q8gRowBytes(cols: usize, gl: u8) usize {
    return std.mem.alignForward(usize, cols + 2 * (cols >> @intCast(gl)), 16);
}

/// Whether `m` can be stored as int8 (whole 64-weight groups only).
pub fn q8Ok(m: Mat) bool {
    return m.cols % 64 == 0;
}

/// Copy `m` to VRAM as int8 with an f16 scale per 64 weights: half of bf16, for when the
/// weights would not otherwise fit. A q8r64 matrix is in this layout already: copied as is.
pub fn uploadQ8(self: *Gpu, m: Mat) !void {
    return self.uploadQ8G(m, 6, false);
}

/// uploadQ8 with an f16 scale per 2^gl weights (4 <= gl <= 6; q8r64 input keeps 6);
/// fact: always float activations.
pub fn uploadQ8G(self: *Gpu, m: Mat, gl: u8, fact: bool) !void {
    if (self.find(m) != null) return;
    if (!q8Ok(m)) return self.uploadRaw(m);
    return self.uploadQ8ManyG(&.{m}, gl, fact);
}

/// Matrices that read the same input, as int8 rows back to back in one buffer, so
/// mvDevMany runs them as one matrix. Same width, all int8-able, none resident yet.
pub fn uploadQ8Many(self: *Gpu, ms: []const Mat) !void {
    return self.uploadQ8ManyG(ms, 6, false);
}

pub fn uploadQ8ManyG(self: *Gpu, ms: []const Mat, gl_want: u8, fact: bool) !void {
    const cols = ms[0].cols;
    for (ms) |m| if (m.cols != cols or !q8Ok(m) or self.find(m) != null) return error.CannotGroup;
    if (ms.len == 1 and try self.wrapQ8(ms[0])) return;
    var pre = false; // q8r64 rows are copied as is: per 64
    for (ms) |m| pre = pre or m.enc == .q8r64;
    const gl: u8 = if (pre) 6 else gl_want;
    std.debug.assert(gl >= 4 and gl <= 6);
    const rb = q8gRowBytes(cols, gl);
    var rows: usize = 0;
    for (ms) |m| rows += m.rows;
    var hold: ?[]u8 = null;
    defer if (hold) |b| self.gpa.free(b);
    const buf = try tcache.q8Rows(self.gpa, self.cache, ms, gl, rb, &hold);
    std.debug.assert(buf.len == rows * rb);
    // room first: the inserts below cannot fail, so no record outlives a freed buffer
    try self.regions.ensureUnusedCapacity(self.gpa, ms.len);
    const dev = try B.allocFor(self.weights, buf.len);
    errdefer B.free(dev);
    try B.upload(dev, buf, self.stream);
    try B.syncStream(self.stream);
    var off: usize = 0;
    for (ms, 0..) |m, i| {
        self.insertRegion(.{ .host = @intFromPtr(m.data.ptr), .len = m.data.len, .dev = dev + off * rb, .q8 = true, .gl = gl, .fact = fact, .host_row = m.rowBytes(), .dev_row = rb, .owned = i == 0, .group_rows = @intCast(rows) });
        off += m.rows;
    }
    self.resident_bytes += buf.len;
}

/// Copy `m` to VRAM as q6g rows (6-bit codes, an f16 scale per 64: quantRowQ6G), three
/// quarters of int8's bytes. Only for the paths that have q6 kernels (dispatch in mvHit,
/// skinny, mmQ6); a q8r64 matrix is re-quantized from its floats.
pub fn uploadQ6(self: *Gpu, m: Mat) !void {
    if (self.find(m) != null) return;
    if (!q8Ok(m)) return self.uploadRaw(m);
    return self.uploadQ6Many(&.{m});
}

/// uploadQ8Many for q6g rows.
pub fn uploadQ6Many(self: *Gpu, ms: []const Mat) !void {
    const cols = ms[0].cols;
    for (ms) |m| if (m.cols != cols or !q8Ok(m) or self.find(m) != null) return error.CannotGroup;
    const rb = q6gRowBytes(cols, 64);
    var rows: usize = 0;
    for (ms) |m| rows += m.rows;
    var hold: ?[]u8 = null;
    defer if (hold) |b| self.gpa.free(b);
    const buf = try tcache.q6Rows(self.gpa, self.cache, ms, rb, &hold);
    std.debug.assert(buf.len == rows * rb);
    try self.regions.ensureUnusedCapacity(self.gpa, ms.len);
    const dev = try B.allocFor(self.weights, buf.len);
    errdefer B.free(dev);
    try B.upload(dev, buf, self.stream);
    try B.syncStream(self.stream);
    var off: usize = 0;
    for (ms, 0..) |m, i| {
        self.insertRegion(.{ .host = @intFromPtr(m.data.ptr), .len = m.data.len, .dev = dev + off * rb, .q8 = true, .q6 = true, .gl = 6, .host_row = m.rowBytes(), .dev_row = rb, .owned = i == 0, .group_rows = @intCast(rows) });
        off += m.rows;
    }
    self.resident_bytes += buf.len;
}

/// ZINC_TRUNK_Q6=1, and every path a q6 weight takes has its kernels: CUDA's or Vulkan's (not
/// Metal's or HIP's), the specialized matvecs on (ZINC_SPEC), int8 activations (ZINC_GPU_ACT8)
/// and the device step (ZINC_NO_DEVSTEP unset: the per-matvec path reads int8 rows).
/// Opt-in: KL 0.0521 against int8's 0.0393 with the same experts (2026-12-18).
/// Read once, by gpu_opt.setup; says why in one line when the switch is set and ignored.
pub fn trunkQ6Usable() bool {
    if (!trunkQ6Asked()) return false;
    const why: ?[]const u8 = blk: {
        if (hal.metal or hal.hip) break :blk "only the CUDA and Vulkan backends have q6 kernels";
        if (!hal.vulkan() and (debug_env.specOff() orelse false)) break :blk "it needs the specialized kernels (ZINC_SPEC=0)";
        if (envIs("ZINC_GPU_ACT8", "0")) break :blk "it needs int8 activations (ZINC_GPU_ACT8=0)";
        if (debug_env.noDevstep()) break :blk "it needs the device step (ZINC_NO_DEVSTEP)";
        break :blk null;
    };
    if (why) |w| std.debug.print("zn: ZINC_TRUNK_Q6=1 ignored: {s}\n", .{w});
    return why == null;
}

/// ZINC_TRUNK_Q6=1 set.
pub fn trunkQ6Asked() bool {
    return envIs("ZINC_TRUNK_Q6", "1");
}

/// Copy `m` to VRAM as q4g rows (4-bit biased codes, f16 scale per 64: quantRowQ4G).
pub fn uploadQ4(self: *Gpu, m: Mat) !void {
    if (self.find(m) != null) return;
    if (!q8Ok(m)) return self.uploadRaw(m);
    return self.uploadQ4Many(&.{m});
}

/// uploadQ8Many for q4g rows.
pub fn uploadQ4Many(self: *Gpu, ms: []const Mat) !void {
    const cols = ms[0].cols;
    for (ms) |m| if (m.cols != cols or !q8Ok(m) or self.find(m) != null) return error.CannotGroup;
    const rb = q4gRowBytes(cols, 64);
    var rows: usize = 0;
    for (ms) |m| rows += m.rows;
    var hold: ?[]u8 = null;
    defer if (hold) |b| self.gpa.free(b);
    const buf = try tcache.q4Rows(self.gpa, self.cache, ms, rb, &hold);
    std.debug.assert(buf.len == rows * rb);
    try self.regions.ensureUnusedCapacity(self.gpa, ms.len);
    const dev = try B.allocFor(self.weights, buf.len);
    errdefer B.free(dev);
    try B.upload(dev, buf, self.stream);
    try B.syncStream(self.stream);
    var off: usize = 0;
    for (ms, 0..) |m, i| {
        self.insertRegion(.{ .host = @intFromPtr(m.data.ptr), .len = m.data.len, .dev = dev + off * rb, .q8 = true, .q4 = true, .gl = 6, .host_row = m.rowBytes(), .dev_row = rb, .owned = i == 0, .group_rows = @intCast(rows) });
        off += m.rows;
    }
    self.resident_bytes += buf.len;
}

/// The 4-bit trunk: opt-in with ZINC_TRUNK_Q4=1 (the default trunk is int8),
/// and every path a q4 weight takes has its kernels.
pub fn trunkQ4Usable() bool {
    if (!trunkQ4Asked()) return false;
    const why: ?[]const u8 = blk: {
        if (hal.metal or hal.hip) break :blk "only the CUDA and Vulkan backends have q4 kernels";
        if (!hal.vulkan() and (debug_env.specOff() orelse false)) break :blk "it needs the specialized kernels (ZINC_SPEC=0)";
        if (envIs("ZINC_GPU_ACT8", "0")) break :blk "it needs int8 activations (ZINC_GPU_ACT8=0)";
        if (debug_env.noDevstep()) break :blk "it needs the device step (ZINC_NO_DEVSTEP)";
        break :blk null;
    };
    if (why) |w| {
        std.debug.print("zn: ZINC_TRUNK_Q4=1 ignored: {s}\n", .{w});
        return false;
    }
    return true;
}

/// A ZINC_TRUNK_MIX trunk: the paths of the q4 and q6 trunks (CUDA and Vulkan, specialized
/// matvecs, int8 activations, the device step). Says why in one line when it is ignored.
pub fn trunkMixUsable() bool {
    const why: ?[]const u8 = blk: {
        if (hal.metal or hal.hip) break :blk "only the CUDA and Vulkan backends have q4/q6 kernels";
        if (!hal.vulkan() and (debug_env.specOff() orelse false)) break :blk "it needs the specialized kernels (ZINC_SPEC=0)";
        if (envIs("ZINC_GPU_ACT8", "0")) break :blk "it needs int8 activations (ZINC_GPU_ACT8=0)";
        if (debug_env.noDevstep()) break :blk "it needs the device step (ZINC_NO_DEVSTEP)";
        break :blk null;
    };
    if (why) |w| std.debug.print("zn: ZINC_TRUNK_MIX ignored: {s}\n", .{w});
    return why == null;
}

/// ZINC_TRUNK_Q4=1 set explicitly.
pub fn trunkQ4Asked() bool {
    return envIs("ZINC_TRUNK_Q4", "1");
}

/// Float matrices of one encoding and width back to back in one buffer (as uploadQ8Many).
pub fn uploadMany(self: *Gpu, ms: []const Mat) !void {
    for (ms) |m| if (m.enc != ms[0].enc or m.enc == .q8r64 or m.cols != ms[0].cols or self.find(m) != null) return error.CannotGroup;
    var rows: usize = 0;
    for (ms) |m| rows += m.rows;
    var hold: ?[]u8 = null;
    defer if (hold) |b| self.gpa.free(b);
    const buf = try tcache.rawBytes(self.gpa, self.cache, ms, &hold);
    const len = buf.len;
    var at: usize = 0;
    try self.regions.ensureUnusedCapacity(self.gpa, ms.len);
    const dev = try B.allocFor(self.weights, len);
    errdefer B.free(dev);
    try B.upload(dev, buf, self.stream);
    try B.syncStream(self.stream);
    at = 0;
    for (ms, 0..) |m, i| {
        self.insertRegion(.{ .host = @intFromPtr(m.data.ptr), .len = m.data.len, .dev = dev + at, .owned = i == 0, .group_rows = @intCast(rows) });
        at += m.data.len;
    }
    self.resident_bytes += len;
}
