//! The card's kernels: which files fit this card, loaded once, and each kernel by its name.
const debug_env = @import("debug_env");
const std = @import("std");
const hal = @import("../hal.zig");
pub const Mat = @import("../cpu/mat.zig").Mat;
const pin = @import("../nvidia/ptx_pin.zig");
const gpu_zig = @import("../gpu.zig");
const B = gpu_zig.B;
pub const ptx = gpu_zig.ptx;
const ptx61 = gpu_zig.ptx61;
pub const ptx80 = gpu_zig.ptx80;
const ptx120 = gpu_zig.ptx120;
const hip_src = gpu_zig.hip_src;
const hip_headers = gpu_zig.hip_headers;
const prof = gpu_zig.prof;
const ptxParams = gpu_zig.ptxParams;
const kernelParams = gpu_zig.kernelParams;
const Gpu = gpu_zig.Gpu;
const Hit = Gpu.Hit;

pub fn readPtxOverride(gpa: std.mem.Allocator, name: []const u8) ?[:0]u8 {
    const dir = debug_env.ptxDir() orelse return null;
    if (dir.len == 0) return null;
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const p = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, name }) catch return null;
    const io = std.Io.Threaded.global_single_threaded.io();
    return std.Io.Dir.cwd().readFileAllocOptions(io, p, gpa, .limited(64 << 20), .of(u8), 0) catch null;
}

/// An override module is usable only if it has the kernels init look up first
/// (a stale matvec.ptx loads fine but lacks them: probe, else init dies later).
pub fn modUsable(m: hal.Module, names: []const [*:0]const u8) bool {
    for (names) |n| _ = B.getFunc(m, n) catch return false;
    return true;
}

/// The sm_75 kernels, else (compute < 7.5, ZINC_PTX=61, or a driver older than the
/// sm_75 PTX's CUDA 10.2) the sm_61 ones; `src` says which.
pub fn loadMod(gpa: std.mem.Allocator, src: *[:0]const u8, owned: *bool, mma_ok: *bool) ?hal.Module {
    if (hal.metal or hal.vulkan()) return B.loadPtx(ptx) catch null; // MSL or SPIR-V: one set
    if (comptime !hal.metal) {
        if (hal.hip) {
            src.* = hip_src;
            return B.loadSource(hip_src, &hip_headers) catch null;
        }
    }
    const cc = if (B.info()) |d| d.cc_major * 10 + d.cc_minor else 0;
    const force = std.mem.eql(u8, debug_env.ptx() orelse "", "61");
    if (!force and cc >= 75) {
        if (readPtxOverride(gpa, "matvec.ptx")) |ov| {
            if (B.loadPtx(ov)) |m| {
                if (modUsable(m, &.{
                    "mv_warp_bf16", "mv_warp_f16",  "mv_warp_f32", "mv_block_bf16", "mv_block_f16", "mv_block_f32",
                    "mm_bf16",      "mm_f16",       "mm_f32",      "mv_warp_q8",    "mv_block_q8",  "mm_q8",
                    "mv_warp_q8g",  "mv_block_q8g", "mm_q8g",
                })) {
                    src.* = ov;
                    owned.* = true;
                    mma_ok.* = true;
                    return m;
                }
                B.unloadModule(m);
                std.debug.print("zn: ZINC_PTX_DIR matvec.ptx lacks the core kernels; using the builtin ones\n", .{});
            } else |_| {}
            gpa.free(ov);
        }
        if (B.loadPtx(ptx)) |m| {
            mma_ok.* = true;
            return m;
        } else |_| {}
        std.debug.print("zn: the driver rejected the sm_75 kernels (CUDA error {d}); using the slower sm_61 ones. Update the NVIDIA driver to CUDA {s} or newer for full speed\n", .{ hal.loadErr(), pin.main_cuda });
    }
    if (readPtxOverride(gpa, "matvec_sm61.ptx")) |ov| {
        if (B.loadPtx(ov)) |m| {
            if (modUsable(m, &.{
                "mv_warp_bf16", "mv_warp_f16",  "mv_warp_f32", "mv_block_bf16", "mv_block_f16", "mv_block_f32",
                "mm_bf16",      "mm_f16",       "mm_f32",      "mv_warp_q8",    "mv_block_q8",  "mm_q8",
                "mv_warp_q8g",  "mv_block_q8g", "mm_q8g",
            })) {
                src.* = ov;
                owned.* = true;
                return m;
            }
            B.unloadModule(m);
            std.debug.print("zn: ZINC_PTX_DIR matvec_sm61.ptx lacks the core kernels; using the builtin ones\n", .{});
        } else |_| {}
        gpa.free(ov);
    }
    src.* = ptx61;
    return B.loadPtx(ptx61) catch null;
}

/// ptx80 on cc >= 8.0 beside the sm_75 kernels (not with ZINC_PTX=75 or 61), else null.
pub fn load80(self: *Gpu) hal.Module {
    if (hal.metal or hal.vulkan()) return null;
    if (!self.hasMma()) return null;
    const d = B.info() orelse return null;
    if (d.cc_major < 8) return null;
    if (debug_env.ptx()) |v| if (std.mem.eql(u8, v, "75")) return null;
    if (readPtxOverride(self.gpa, "matvec_sm80.ptx")) |ov| {
        if (B.loadPtx(ov)) |m| {
            if (modUsable(m, &.{ "mm_bf16_tc80", "mm_q8q8_tc80", "k_f16_rows" })) {
                self.src80 = ov;
                self.src80_owned = true;
                return m;
            }
            B.unloadModule(m);
            std.debug.print("zn: ZINC_PTX_DIR matvec_sm80.ptx lacks the core kernels; using the builtin ones\n", .{});
        } else |_| {}
        self.gpa.free(ov);
    }
    return B.loadPtx(ptx80) catch {
        std.debug.print("zn: the driver rejected the sm_80 kernels (CUDA error {d}); using the base ones. Update the NVIDIA driver to CUDA {s} or newer for full speed\n", .{ hal.loadErr(), pin.pins[1].cuda });
        return null;
    };
}

/// Kernel `name` of ptx80, or null without it.
pub fn func80(self: *Gpu, name: [*:0]const u8) !?hal.Func {
    if (self.mod80 == null) return null;
    const f = try B.getFunc(self.mod80, name);
    prof.name(f, name);
    const g = try self.params.getOrPut(self.gpa, f);
    if (!g.found_existing) g.value_ptr.* = ptxParams(self.src80, std.mem.span(name)) orelse {
        self.params.removeByPtr(g.key_ptr);
        return error.PtxParams;
    };
    return f;
}

/// Kernel `name` of module mod, whose PTX is src.
pub fn funcOf(self: *Gpu, mod: hal.Module, src: [:0]const u8, name: [*:0]const u8) !hal.Func {
    const f = try B.getFunc(mod, name);
    prof.name(f, name);
    const g = try self.params.getOrPut(self.gpa, f);
    if (!g.found_existing) g.value_ptr.* = ptxParams(src, std.mem.span(name)) orelse {
        self.params.removeByPtr(g.key_ptr);
        return error.PtxParams;
    };
    return f;
}

/// ptx120 on cc >= 12.0 beside the sm_80 kernels (not with ZINC_PTX=80, 75 or 61), else null.
pub fn load120(self: *Gpu) hal.Module {
    if (hal.metal or hal.vulkan() or hal.hip) return null;
    if (self.mod80 == null) return null;
    const d = B.info() orelse return null;
    if (d.cc_major < 12) return null;
    if (debug_env.ptx()) |s| {
        if (std.mem.eql(u8, s, "80") or std.mem.eql(u8, s, "75") or std.mem.eql(u8, s, "61")) return null;
    }
    if (readPtxOverride(self.gpa, "matvec_sm120.ptx")) |ov| {
        if (B.loadPtx(ov)) |m| {
            self.src120 = ov;
            self.src120_owned = true;
            return m;
        } else |_| self.gpa.free(ov);
    }
    return B.loadPtx(ptx120) catch {
        std.debug.print("zn: the driver rejected the sm_120 kernels (CUDA error {d}); using the sm_80 ones. Update the NVIDIA driver to CUDA {s} or newer for full speed\n", .{ hal.loadErr(), pin.pins[2].cuda });
        return null;
    };
}

/// Kernel `name` of ptx120, or null without it.
pub fn func120(self: *Gpu, name: [*:0]const u8) !?hal.Func {
    if (self.mod120 == null) return null;
    const f = try B.getFunc(self.mod120, name);
    prof.name(f, name);
    const g = try self.params.getOrPut(self.gpa, f);
    if (!g.found_existing) g.value_ptr.* = ptxParams(self.src120, std.mem.span(name)) orelse {
        self.params.removeByPtr(g.key_ptr);
        return error.PtxParams;
    };
    return f;
}

/// Whether the tensor-core kernels (vision) are loaded.
pub fn hasMma(self: *const Gpu) bool {
    return !hal.metal and !hal.vulkan() and self.mma_ok;
}

/// Whether mm_q8q8_tc runs: CUDA's tensor cores or Vulkan's cooperative matrices.
pub fn hasTc(self: *const Gpu) bool {
    return (self.hasMma() and !self.tc_slow) or self.coop;
}

pub fn funcOwned(self: *Gpu, name: []const u8) !hal.Func {
    const owned = try self.gpa.dupeSentinel(u8, name, 0);
    errdefer self.gpa.free(owned);
    const f = try self.func(owned.ptr);
    try self.spec.names.append(self.gpa, owned);
    return f;
}

pub fn func(self: *Gpu, name: [*:0]const u8) !hal.Func {
    const f = B.getFunc(self.mod, name) catch |e| {
        // ZINC_METAL=1 tests: a kernel not ported to MSL yet (docs/32 §3) skips, as no GPU does
        if (hal.metal and @import("builtin").is_test and e == error.PtxFuncNotFound) return error.SkipZigTest;
        return e;
    };
    prof.name(f, name);
    const g = try self.params.getOrPut(self.gpa, f);
    if (!g.found_existing) g.value_ptr.* = kernelParams(f, self.src, std.mem.span(name)) orelse {
        self.params.removeByPtr(g.key_ptr);
        return error.PtxParams;
    };
    return f;
}

/// Float-activation kernels (warp, block, batch) for a resident matrix.
pub fn funcs(self: *const Gpu, w: Hit, enc: Mat.Enc) [3]hal.Func {
    std.debug.assert(!w.q6 and !w.q4); // int8 kernels on q6/q4 rows would read garbage
    if (w.q8) return if (w.gl == 6) self.q8 else self.q8g;
    const e = @backingInt(enc);
    return .{ self.warp[e], self.block[e], self.batch[e] };
}
