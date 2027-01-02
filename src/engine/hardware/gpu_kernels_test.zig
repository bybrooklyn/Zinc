//! Tests of gpu.zig.
const debug_env = @import("debug_env");
const std = @import("std");
const hal = @import("hal.zig");
const Mat = @import("cpu/mat.zig").Mat;
const gpu_zig = @import("gpu.zig");
const B = gpu_zig.B;
const ptx = gpu_zig.ptx;
const ptx61 = gpu_zig.ptx61;
const ptx80 = gpu_zig.ptx80;
const hip_src = gpu_zig.hip_src;
const hip_headers = gpu_zig.hip_headers;
const Params = gpu_zig.Params;
const ptxParams = gpu_zig.ptxParams;
const Gpu = gpu_zig.Gpu;
const q6gRowBytes = gpu_zig.q6gRowBytes;
const quantRowQ6G = gpu_zig.quantRowQ6G;
const unpackQ6 = gpu_zig.unpackQ6;
const dequantRowQ6G = gpu_zig.dequantRowQ6G;
const matvecQ6G = gpu_zig.matvecQ6G;

test "matrices that follow on in memory are one launch, on Metal only inside one buffer" {
    var g: Gpu = undefined; // (run0 looks at the regions only)
    g.regions = .empty;
    defer g.regions.deinit(std.testing.allocator);
    var bytes: [2 * 4 * 64 * 2]u8 align(2) = @splat(0);
    const half = bytes.len / 2;
    const a: Mat = .{ .enc = .bf16, .rows = 4, .cols = 64, .data = bytes[0..half] };
    const b: Mat = .{ .enc = .bf16, .rows = 4, .cols = 64, .data = bytes[half..] };
    try g.regions.ensureUnusedCapacity(std.testing.allocator, 2);
    for ([_]bool{ false, true }) |own| {
        g.regions.clearRetainingCapacity();
        g.insertRegion(.{ .host = @intFromPtr(a.data.ptr), .len = half, .dev = 0x10000 });
        g.insertRegion(.{ .host = @intFromPtr(b.data.ptr), .len = half, .dev = 0x10000 + half, .owned = own });
        const r = g.run0(&.{ a, b }).?;
        try std.testing.expectEqual(@as(usize, if (hal.metal and own) 1 else if (gpu_zig.group_off) 1 else 2), r.n);
    }
}

test "q6: pack and unpack round trip" {
    // Every code -31..31 (then 0 padding), scale exactly 1 because the group holds +-31.
    var w: [64]f32 = @splat(0);
    var c: i32 = -31;
    var i: usize = 0;
    while (c <= 31) : (c += 1) {
        w[i] = @floatFromInt(c);
        i += 1;
    }
    var row: [q6gRowBytes(64, 64)]u8 = undefined;
    quantRowQ6G(&w, &row, 64);
    var codes: [64]i8 = undefined;
    unpackQ6(&row, &codes);
    for (w, codes) |wv, cv| try std.testing.expectEqual(@as(i8, @intFromFloat(wv)), cv);

    // Random codes; +-31 in each group keeps the scale at exactly 1.
    var prng = std.Random.DefaultPrng.init(0x6a7);
    const rnd = prng.random();
    var rw: [128]f32 = undefined;
    for (&rw) |*v| v.* = @floatFromInt(rnd.intRangeAtMost(i32, -31, 31));
    rw[0] = 31;
    rw[1] = -31;
    rw[64] = 31;
    rw[65] = -31;
    var rrow: [q6gRowBytes(128, 64)]u8 = undefined;
    quantRowQ6G(&rw, &rrow, 64);
    var rcodes: [128]i8 = undefined;
    unpackQ6(&rrow, &rcodes);
    for (rw, rcodes) |wv, cv| try std.testing.expectEqual(@as(i8, @intFromFloat(wv)), cv);
}

test "q6: known bytes for codes 1 -1 31 -31" {
    // 6-bit fields: 1 = 000001, -1 = 111111, 31 = 011111, -31 = 100001 (33).
    // v = 1 | 63 << 6 | 31 << 12 | 33 << 18 = 0x85FFC1, so the bytes are C1 FF 85.
    const expected = [_]u8{ 0xC1, 0xFF, 0x85 };
    var w = [_]f32{ 1, -1, 31, -31, 0, 0, 0, 0 };
    var row: [q6gRowBytes(8, 8)]u8 = undefined;
    quantRowQ6G(&w, &row, 8);
    try std.testing.expectEqualSlices(u8, &expected, row[0..3]);
    var codes: [4]i8 = undefined;
    unpackQ6(&expected, &codes);
    try std.testing.expectEqualSlices(i8, &.{ 1, -1, 31, -31 }, &codes);
}

test "q6: matvec stays within the dequantization error of the float product" {
    var prng = std.Random.DefaultPrng.init(0x3a7);
    const rnd = prng.random();
    const n_rows = 37;
    const cols = 256;
    for ([_]usize{ 64, 32 }) |gs| {
        const w = try std.testing.allocator.alloc(f32, n_rows * cols);
        defer std.testing.allocator.free(w);
        for (w) |*v| v.* = rnd.floatNorm(f32);
        const x = try std.testing.allocator.alloc(f32, cols);
        defer std.testing.allocator.free(x);
        for (x) |*v| v.* = rnd.floatNorm(f32);

        const rb = q6gRowBytes(cols, gs);
        const mat = try std.testing.allocator.alloc(u8, n_rows * rb);
        defer std.testing.allocator.free(mat);
        for (0..n_rows) |r| quantRowQ6G(w[r * cols ..][0..cols], mat[r * rb ..][0..rb], gs);

        const y = try std.testing.allocator.alloc(f32, n_rows);
        defer std.testing.allocator.free(y);
        matvecQ6G(mat, n_rows, cols, gs, x, y);

        const dq = try std.testing.allocator.alloc(f32, cols);
        defer std.testing.allocator.free(dq);
        for (0..n_rows) |r| {
            const row = mat[r * rb ..][0..rb];
            dequantRowQ6G(row, gs, dq);
            var yf: f64 = 0;
            var bound: f64 = 0; // each weight's own error (the search may clip the largest)
            for (0..cols) |i| {
                yf += @as(f64, w[r * cols + i]) * @as(f64, x[i]);
                bound += @abs(@as(f64, x[i])) * @abs(@as(f64, w[r * cols + i]) - @as(f64, dq[i]));
            }
            try std.testing.expect(@abs(@as(f64, y[r]) - yf) <= bound + 1e-4 * (1 + @abs(yf)));
            var ed: f64 = 0;
            for (dq, x) |d, xv| ed += @as(f64, d) * @as(f64, xv);
            try std.testing.expect(@abs(@as(f64, y[r]) - ed) <= 1e-4 * (1 + @abs(ed)));
        }
    }
}

test "q6: row sizes" {
    // 64/64: 48 + 2 = 50 -> 64. 4096/64: 3072 + 128 = 3200. 256/32: 192 + 16 = 208 -> 208.
    try std.testing.expectEqual(@as(usize, 64), q6gRowBytes(64, 64));
    try std.testing.expectEqual(@as(usize, 3200), q6gRowBytes(4096, 64));
    try std.testing.expectEqual(@as(usize, 208), q6gRowBytes(256, 32));
    // Gpu.q8gRowBytes(4096, 6) = 4096 + 2 * 64 = 4224.
    try std.testing.expect(q6gRowBytes(4096, 64) < Gpu.q8gRowBytes(4096, 6));
}

test "kernel parameter sizes come from the PTX" {
    if (hal.metal) return error.SkipZigTest;
    const ps = ptxParams(ptx, "mv_warp_bf16").?;
    try std.testing.expectEqualSlices(u8, &.{ 8, 8, 8, 4, 4 }, ps.size[0..ps.n]);
    try std.testing.expect(ptxParams(ptx, "mv_warp_bf") == null);
    try std.testing.expect(ptxParams(".entry k(\n.param .b8 a[16]\n)", "k") == null);
}

/// Every entry's parameter sizes in one pass: ptxParams rescans from the top for each
/// name, which took ~25 s over both PTX texts. A slice holding one entry parses the same.
fn paramsByEntry(a: std.mem.Allocator, src: []const u8) !std.StringHashMapUnmanaged(Params) {
    var map: std.StringHashMapUnmanaged(Params) = .empty;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, src, at, ".entry ")) |i| {
        const name_start = i + ".entry ".len;
        const open = std.mem.indexOfScalarPos(u8, src, name_start, '(') orelse break;
        const next = std.mem.indexOfPos(u8, src, open, ".entry ") orelse src.len;
        if (ptxParams(src[i..next], src[name_start..open])) |p| try map.put(a, src[name_start..open], p);
        at = next;
    }
    return map;
}

test "the sm_61 PTX has every kernel but the tensor-core ones, with the same parameters" {
    if (hal.metal) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const want = try paramsByEntry(a, ptx);
    const got = try paramsByEntry(a, ptx61);
    var n: usize = 0;
    var it = want.iterator();
    while (it.next()) |e| {
        const name = e.key_ptr.*;
        const mma = std.mem.startsWith(u8, name, "vg_mma_") or std.mem.startsWith(u8, name, "vg_flash_") or std.mem.endsWith(u8, name, "_tc");
        const b = got.get(name) orelse {
            try std.testing.expect(mma);
            continue;
        };
        try std.testing.expect(!mma);
        const wa = e.value_ptr.*;
        try std.testing.expectEqualSlices(u8, wa.size[0..wa.n], b.size[0..b.n]);
        n += 1;
    }
    try std.testing.expect(n > 50);
}

test "ZINC_PTX=61 loads the sm_61 kernels" {
    const g = Gpu.init(std.testing.allocator, 0) catch return error.SkipZigTest;
    defer g.deinit();
    const forced = std.mem.eql(u8, debug_env.ptx() orelse "", "61");
    if (!forced) return @import("../../tests/testkit.zig").skip("set ZINC_PTX=61 to run it", .{});
    try std.testing.expect(!g.hasMma());
    try std.testing.expectError(error.PtxFuncNotFound, B.getFunc(g.mod, "vg_mma_bf16"));
}

test "every Vulkan kernel has its PTX twin's parameter sizes" {
    if (hal.metal) return error.SkipZigTest;
    const V = @import("vulkan/vulkan.zig");
    if (!@import("../../tests/testkit.zig").gpuAllowed() or !V.Backend.init(0)) return error.SkipZigTest;
    const m = try V.Backend.loadModule();
    defer V.Backend.unloadModule(m);
    for (V.table) |e| {
        const name = std.mem.span(e.name);
        if (std.mem.endsWith(u8, name, ".dot")) continue;
        const twin_name: []const u8 = if (std.mem.eql(u8, name, "mv_warp_q4q8_r2") or std.mem.eql(u8, name, "mv_warp_q6q8_r2"))
            "mv_warp_q8q8"
        else if (std.mem.eql(u8, name, "mv_block_q4q8_r2") or std.mem.eql(u8, name, "mv_block_q6q8_r2"))
            "mv_block_q8q8"
        else if (std.mem.eql(u8, name, "mmw_q4q8") or std.mem.eql(u8, name, "mmw_q6q8"))
            "mmw_q8q8"
        else if (std.mem.eql(u8, name, "mmb_q4q8") or std.mem.eql(u8, name, "mmb_q6q8"))
            "mmb_q8q8"
        else if (std.mem.eql(u8, name, "mm_q4q8_tc") or std.mem.eql(u8, name, "mm_q4q8_tc64") or std.mem.eql(u8, name, "mm_q6q8_tc") or std.mem.eql(u8, name, "mm_q6q8_tc64"))
            "mm_q8q8"
        else if (std.mem.startsWith(u8, name, "k_xpf_gu4_res"))
            "k_xpf_gu_res"
        else if (std.mem.startsWith(u8, name, "k_xpf_gu_mix"))
            "k_xpf_gu_mix80"
        else if (std.mem.startsWith(u8, name, "k_xpf_dn_mix"))
            "k_xpf_dn_mix80"
        else if (std.mem.eql(u8, name, "k_xpf_dn_res_tcf"))
            "k_xpf_dn_res"
        else if (std.mem.eql(u8, name, "mm_bf16_tcf"))
            "mm_bf16_tc80"
        else if (std.mem.eql(u8, name, "mm_q8q8_tcf") or std.mem.eql(u8, name, "mm_q4q8_tcf"))
            "mm_q8q8"
        else
            name;
        const want = ptxParams(ptx, twin_name) orelse ptxParams(ptx80, twin_name) orelse ptxParams(@import("nvidia/gpu_mix.zig").ptx, twin_name) orelse ptxParams(@import("nvidia/gpu_mix.zig").ptx80, twin_name) orelse
            (if (std.mem.endsWith(u8, twin_name, "_tc")) ptxParams(ptx, twin_name[0 .. twin_name.len - 3]) else null) orelse
            (if (std.mem.endsWith(u8, twin_name, "_tc64")) ptxParams(ptx, twin_name[0 .. twin_name.len - 5]) else null) orelse
            (if (std.mem.eql(u8, name, "k_topconf") or std.mem.eql(u8, name, "mm_q8q8_tck") or std.mem.eql(u8, name, "k_ksum")) continue else null) orelse // (Vulkan only)
            (if (std.mem.endsWith(u8, twin_name, "_r2")) ptxParams(ptx, twin_name[0 .. twin_name.len - 3]) else null) orelse
            return error.NoPtxTwin;
        var sz: [24]u8 = undefined;
        const f = V.Backend.getFunc(m, e.name) catch |err| {
            // (cooperative-matrix kernels load only where the device has them)
            if (std.mem.indexOf(u8, name, "_tc") != null and !V.Backend.info().?.has_fp16_mma) continue;
            return err;
        };
        const n = V.Backend.paramSizes(f, &sz).?;
        std.testing.expectEqualSlices(u8, want.size[0..want.n], sz[0..n]) catch |err| {
            std.debug.print("kernel {s}\n", .{name});
            return err;
        };
    }
}

test "every CUDA kernel but the listed CUDA-only ones is in the Vulkan manifest" {
    if (hal.metal) return error.SkipZigTest;
    const V = @import("vulkan/vulkan.zig");
    // shape-specialized matvecs (off on Vulkan), the vision tower (CPU on Vulkan), GPU routing (off by default),
    // the fused mv_spec kernels and k_route_t (their unfused twins run on Vulkan), the PLE step of a round on the GPU (off by default)
    const cuda_only = [_][]const u8{ "mvs_", "k_ple_norms_x", "k_ple_conv_x", "k_ple_ring_x", "mms_", "vg_", "k_xroute", "k_xland", "k_xloop_", "k_hc_up_mix", "k_hc_up_mix_ref", "k_mv_silu_q8_512", "k_mv_silu_q4_512", "k_mv_silu_q6_512", "k_top", "k_i8_to_bf16", "k_route_ref", "k_route_t", "k_gdn_conv_head_rowsn", "k_gdn_keep_layers", "k_attn_topl", "k_attn_topf", "k_attn_score2", "k_tl_gu", "k_xe_g_", "k_xe_tp", "k_attn_prep_rows", "k_attn_score_rows", "k_attn_score8_rows", "k_attn_topk_rows", "k_attn_attend_rows", "k_attn_attend4_rows", "k_attn_combine_rows", "ds2_lat", "ds2_gate", "ds2_top2", "ds2_softmax", "ds2_spine", "ds2_tail_in", "ds2_tail_attn", "ds2_mv5" }; // (CUDA only)
    var it = std.mem.splitSequence(u8, ptx, ".entry ");
    _ = it.next();
    next: while (it.next()) |rest| {
        const name = rest[0 .. std.mem.indexOfScalar(u8, rest, '(') orelse continue];
        for (cuda_only) |p| if (std.mem.startsWith(u8, name, p)) continue :next;
        for (V.table) |e| if (std.mem.eql(u8, std.mem.span(e.name), name)) continue :next;
        std.debug.print("{s}: no Vulkan kernel (src/engine/hardware/vulkan/kernels.zig)\n", .{name});
        return error.NoVulkanTwin;
    }
}

test "every local header included by matvec.cu under ZINC_HIP is in hip_headers" {
    const Sources = struct {
        fn hasHeader(name: []const u8) bool {
            for (hip_headers) |h| if (std.mem.eql(u8, std.mem.span(h.name), name)) return true;
            return false;
        }
        fn checkText(text: []const u8) !void {
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| {
                const t = std.mem.trim(u8, line, " \t\r");
                if (!std.mem.startsWith(u8, t, "#include \"")) continue;
                const rest = t["#include \"".len..];
                const end = std.mem.indexOfScalar(u8, rest, '"') orelse continue;
                const inc = rest[0..end];
                if (std.mem.eql(u8, inc, "vision.cu")) continue; // guarded by #ifndef ZINC_HIP
                if (!hasHeader(inc)) {
                    std.debug.print("HIP header missing from gpu.zig hip_headers: {s}\n", .{inc});
                    return error.MissingHipHeader;
                }
            }
        }
    };
    try Sources.checkText(hip_src);
    for (hip_headers) |h| try Sources.checkText(std.mem.span(h.text));
}

test "PTX override without the core kernels falls back to the builtin PTX" {
    // A stale ZINC_PTX_DIR/matvec.ptx loads fine as a module but lacks kernels Gpu.init
    // needs; it must be rejected (probe) instead of failing init with PtxFuncNotFound.
    if (hal.metal or hal.vulkan() or hal.hip) return error.SkipZigTest;
    if (!B.init(0)) return error.SkipZigTest;
    defer B.shutdown();
    const d = B.info() orelse return error.SkipZigTest;
    if (d.cc_major * 10 + d.cc_minor < 75) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bogus: [:0]const u8 = ".version 7.0\n.target sm_80\n.address_size 64\n.visible .entry vec_add_f32(.param .u64 p) { ret; }\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "matvec.ptx", .data = bogus });
    var dirbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dirpath = try std.fmt.bufPrint(&dirbuf, "{s}/{s}", .{ std.testing.TmpDir.parent_dir_path, tmp.sub_path });
    const envx = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    var dirz: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
    @memcpy(dirz[0..dirpath.len], dirpath);
    dirz[dirpath.len] = 0;
    _ = envx.setenv("ZINC_PTX_DIR", &dirz, 1);
    debug_env.resetForTest();
    defer {
        _ = envx.unsetenv("ZINC_PTX_DIR");
        debug_env.resetForTest();
    }
    var src: [:0]const u8 = ptx;
    var owned = false;
    var mma_ok = false;
    const m = Gpu.loadMod(std.testing.allocator, &src, &owned, &mma_ok) orelse return error.SkipZigTest;
    defer B.unloadModule(m);
    try std.testing.expect(!owned); // bogus override rejected: builtin PTX in use
    try std.testing.expectEqual(@as([:0]const u8, ptx).ptr, src.ptr);
    if (owned) std.testing.allocator.free(src);
}

test "graph records read a u32 as 4 bytes and hash pointers in full" {
    var ps: Params = .{ .n = 2 };
    ps.size[0] = 8;
    ps.size[1] = 4;
    const sig = struct {
        fn f(p: Params, ptr: u64, n: *[2]u32) [2]u64 {
            var pl: Gpu.Pending = undefined;
            var h = std.hash.Wyhash.init(0);
            var pp = ptr;
            var params = [_]?*anyopaque{ &pp, &n[0] };
            Gpu.record(&pl, &h, p, &params);
            return .{ h.final(), pl.vals[1] };
        }
    }.f;
    var n = [2]u32{ 7, 0xdeadbeef }; // the word after the u32 must not be read
    const a = sig(ps, 0x1_0000_1000, &n);
    try std.testing.expectEqual(@as(u64, 7), a[1]);
    // same low 32 bits, another pointer: another graph
    try std.testing.expect(a[0] != sig(ps, 0x2_0000_1000, &n)[0]);
    n[1] = 0;
    try std.testing.expectEqual(a[0], sig(ps, 0x1_0000_1000, &n)[0]);
}

test "every kernel gpu.zig asks for by name is in the Metal library, or listed as not ported" {
    const metal = @import("apple/metal.zig").source;
    // not in MSL yet (docs/32 §3): each is behind a !hal.metal / hasTc / CUDA-only gate
    const unported = [_][]const u8{
        "k_hc_up_mix4",     "k_hc_up_mix4_q6", "k_mv_silu_q4_512_r2", "k_mv_silu_q6_512_r2", "k_mv_silu_q8_512_r2", "k_q4_unpack",
        "k_q6_unpack",      "k_rows_scatter",  "mm_hc_up_mix",        "mm_hc_up_mix_tc",     "mm_q4q8_tc",          "mm_q4q8_tc64",
        "mm_q6q8_tc",       "mm_q6q8_tc64",    "mm_q8q8_tc",          "mm_q8q8_tc64",        "mv_block_q4q8_r2",    "mv_block_q6q8_r2",
        "mv_block_q8q8_r2", "mv_warp_q4q8_r2", "mv_warp_q6q8_r2",     "mv_warp_q8q8_r2",     "mm_q8q8_tck",         "k_ksum",
    };
    const src = @embedFile("gpu.zig");
    const pre = "self.func(\"";
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, src, i, pre)) |at| {
        const a = at + pre.len;
        const e = std.mem.indexOfScalarPos(u8, src, a, '"') orelse break;
        i = e;
        const name = src[a..e];
        if (name.len > 60 or std.mem.indexOfScalar(u8, name, '\\') != null) continue;
        if (src[e + 1] != ')') continue; // the first part of a name put together with ++
        var key: [96]u8 = undefined;
        const k = std.fmt.bufPrint(&key, "kernel void {s}(", .{name}) catch continue;
        if (std.mem.indexOf(u8, metal, k) != null) continue;
        const listed = for (unported) |u| {
            if (std.mem.eql(u8, u, name)) break true;
        } else false;
        if (!listed) {
            std.debug.print("gpu.zig asks for {s}, which the Metal library does not define\n", .{name});
            return error.NotInMetal;
        }
    }
}

test "spirv: the committed k_hc_up_mix4 blobs match a rebuild (zig build spirv flags)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const glslc = if (std.c.getenv("GLSLC")) |g| std.mem.span(g) else "glslc";
    const rel = try std.fmt.allocPrint(a, "{s}/vulkan/kernels", .{std.fs.path.dirname(@src().file) orelse "."});
    // @src().file is relative to the src/ module root: take the prefix that exists here
    const dir = blk: {
        std.Io.Dir.cwd().access(io, rel, .{}) catch break :blk try std.fmt.allocPrint(a, "src/{s}", .{rel});
        break :blk rel;
    };
    const specs = [_]struct { name: []const u8, src: []const u8, committed: []const u8 }{
        .{ .name = "k_hc_up_mix4", .src = "trunk", .committed = @embedFile("vulkan/kernels/spv/k_hc_up_mix4.spv") },
        .{ .name = "k_hc_up_mix4", .src = "trunk", .committed = @embedFile("vulkan/kernels/spv/k_hc_up_mix4.dot.spv") },
        .{ .name = "k_hc_up_mix4_q6", .src = "q4", .committed = @embedFile("vulkan/kernels/spv/k_hc_up_mix4_q6.spv") },
        .{ .name = "k_hc_up_mix4_q6", .src = "q4", .committed = @embedFile("vulkan/kernels/spv/k_hc_up_mix4_q6.dot.spv") },
    };
    inline for (specs, 0..) |sp, idx| {
        const dot = idx % 2 == 1;
        const out = try std.fmt.allocPrint(a, ".zig-cache/zinc-spirv-fresh-{s}{s}.spv", .{ sp.name, if (dot) ".dot" else "" });
        defer std.Io.Dir.cwd().deleteFile(io, out) catch {};
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{ glslc, "-fshader-stage=compute", "--target-env=vulkan1.2", "-O" });
        try argv.append(a, try std.fmt.allocPrint(a, "-I{s}", .{dir}));
        try argv.append(a, try std.fmt.allocPrint(a, "-DK_{s}", .{sp.name}));
        if (dot) try argv.append(a, "-DDOT=1");
        try argv.append(a, try std.fmt.allocPrint(a, "{s}/{s}.comp", .{ dir, sp.src }));
        try argv.appendSlice(a, &.{ "-o", out });
        var child = std.process.spawn(io, .{ .argv = argv.items, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch |e| {
            return if (e == error.FileNotFound) error.SkipZigTest else e;
        };
        const term = try child.wait(io);
        try std.testing.expect(term == .exited and term.exited == 0);
        const got = try std.Io.Dir.cwd().readFileAlloc(io, out, a, .limited(1 << 20));
        // stale (rebuild with `zig build spirv`) if this differs
        try std.testing.expectEqualSlices(u8, sp.committed, got);
    }
}
