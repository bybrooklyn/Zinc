//! matvec_mix.cu's kernels (layers with tcq3r experts): a CUDA module beside the main one, loaded the first time a cache
//! asks for it, so a model without such experts pays nothing. The sm_61 build of it serves the cards the sm_61 module does.
const std = @import("std");
const hal = @import("../hal.zig");
const B = hal.Backend;
const Gpu = @import("../gpu.zig").Gpu;

pub const ptx: [:0]const u8 = if (hal.metal) "" else @embedFile("kernels/matvec_mix.ptx");
pub const ptx80: [:0]const u8 = if (hal.metal) "" else @embedFile("kernels/matvec_mix80.ptx");
const ptx61: [:0]const u8 = if (hal.metal) "" else @embedFile("kernels/matvec_mix_sm61.ptx");
const ptx_wide: [:0]const u8 = if (hal.metal) "" else @embedFile("kernels/matvec_wide.ptx");
const ptx_wide80: [:0]const u8 = if (hal.metal) "" else @embedFile("kernels/matvec_wide80.ptx");
const ptx_wide61: [:0]const u8 = if (hal.metal) "" else @embedFile("kernels/matvec_wide_sm61.ptx");

/// Kernel `name` of the module, or null: neither CUDA nor Vulkan, or the driver refused it.
pub fn func(gpu: *Gpu, name: [*:0]const u8) !?hal.Func {
    if (hal.metal or hal.hip) return null;
    if (hal.vulkan()) return gpu.func(name) catch null; // (mix.comp, in the one module)
    if (gpu.mod_mix == null) {
        if (gpu.mix_tried) return null;
        gpu.mix_tried = true;
        gpu.src_mix = if (gpu.mma_ok) ptx else ptx61; // (mma_ok: the sm_75 kernels run)
        gpu.mod_mix = B.loadPtx(gpu.src_mix) catch {
            std.debug.print("zn: the driver rejected the tcq3r kernels (CUDA error {d}); those experts stay on the CPU\n", .{hal.loadErr()});
            return null;
        };
    }
    return try gpu.funcOf(gpu.mod_mix, gpu.src_mix, name);
}

/// Kernel `name` of matvec_wide.cu (wide layers), or null: not CUDA, or the driver refused it.
pub fn wide(gpu: *Gpu, name: [*:0]const u8) !?hal.Func {
    if (hal.metal or hal.hip or hal.vulkan()) return null;
    if (gpu.mod_wide == null) {
        if (gpu.wide_tried) return null;
        gpu.wide_tried = true;
        gpu.src_wide = if (gpu.mma_ok) ptx_wide else ptx_wide61;
        gpu.mod_wide = B.loadPtx(gpu.src_wide) catch {
            std.debug.print("zn: the driver rejected the mixed-size expert kernels (CUDA error {d}); those experts stay on the CPU\n", .{hal.loadErr()});
            return null;
        };
    }
    return try gpu.funcOf(gpu.mod_wide, gpu.src_wide, name);
}

/// Kernel `name` of matvec_wide80.cu (prefill over wide layers), or null: below compute 8.0, or refused.
pub fn wide80(gpu: *Gpu, name: [*:0]const u8) !?hal.Func {
    if (hal.metal or hal.hip or hal.vulkan() or gpu.mod80 == null) return null;
    if (gpu.mod_wide80 == null) {
        if (gpu.wide80_tried) return null;
        gpu.wide80_tried = true;
        gpu.mod_wide80 = B.loadPtx(ptx_wide80) catch {
            std.debug.print("zn: the driver rejected the mixed-size prefill kernels (CUDA error {d}); prompts run those experts on the CPU\n", .{hal.loadErr()});
            return null;
        };
    }
    return try gpu.funcOf(gpu.mod_wide80, ptx_wide80, name);
}

/// Prefill's two kernels over trellis experts (gate_up, down), or null: CUDA below compute 8.0, or refused.
pub fn prompt(gpu: *Gpu) !?[2]hal.Func {
    if (hal.metal or hal.hip) return null;
    if (hal.vulkan()) { // prefill.comp's, on cooperative matrices where the card has them
        const tc = gpu.hasTc() and !@import("../gpu.zig").tc_off;
        return .{ gpu.func(if (tc) "k_xpf_gu_mix_tc" else "k_xpf_gu_mix") catch return null, gpu.func(if (tc) "k_xpf_dn_mix_tc" else "k_xpf_dn_mix") catch return null };
    }
    return .{ try func80(gpu, "k_xpf_gu_mix80") orelse return null, try func80(gpu, "k_xpf_dn_mix80") orelse return null };
}

/// Kernel `name` of matvec_mix80.cu (prefill on the tensor cores), or null: below compute 8.0, or refused.
fn func80(gpu: *Gpu, name: [*:0]const u8) !?hal.Func {
    if (gpu.mod80 == null) return null; // (its checks: compute 8.0, ZINC_PTX)
    if (gpu.mod_mix80 == null) {
        if (gpu.mix80_tried) return null;
        gpu.mix80_tried = true;
        gpu.mod_mix80 = B.loadPtx(ptx80) catch {
            std.debug.print("zn: the driver rejected the tcq3r prefill kernels (CUDA error {d}); prompts run those experts on the CPU\n", .{hal.loadErr()});
            return null;
        };
    }
    return try gpu.funcOf(gpu.mod_mix80, ptx80, name);
}
