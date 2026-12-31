//! Matrix times many vectors: prompts and speculative rounds.
const std = @import("std");
const hal = @import("../hal.zig");
pub const Mat = @import("../cpu/mat.zig").Mat;
pub const spec = @import("../nvidia/mv_spec.zig");
const gpu_zig = @import("../gpu.zig");
const B = gpu_zig.B;
const warp_rows_min = gpu_zig.warp_rows_min;
const q6_min_chunk = gpu_zig.q6_min_chunk;
const skinny_max = gpu_zig.skinny_max;
const prof = gpu_zig.prof;
const Gpu = gpu_zig.Gpu;
const q4gRowBytes = gpu_zig.q4gRowBytes;
const q6gRowBytes = gpu_zig.q6gRowBytes;
const Hit = Gpu.Hit;
const XSlot = Gpu.XSlot;
const Out = Gpu.Out;
const SkinnyFmt = Gpu.SkinnyFmt;

/// Whether n rows go skinny_max at a time: a multiply of more takes a GEMM, which adds a row's floats in
/// another order than a step does.
pub fn pieces(self: *const Gpu, n: usize) bool {
    return self.step_bits and n > skinny_max and !hal.metal;
}

/// The next piece of `left` rows, never one row over: alone it takes its matrix's kernel, not its group's.
pub fn piece(left: usize) usize {
    return if (left == skinny_max + 1) skinny_max - 1 else @min(skinny_max, left);
}

/// Y[t] = [ms[0]; ms[1]; ...] X[t] for n tokens: each token's outputs back to back, as
/// mvDevMany's. One multiply when the matrices went up together, a matvec each otherwise.
pub fn mmDevMany(self: *Gpu, ms: []const Mat, n: usize, x: hal.DevPtr, y: hal.DevPtr) !void {
    var rows: usize = 0;
    for (ms) |m| rows += m.rows;
    if (n == 1) return self.mvDevMany(ms, x, y);
    if (hal.metal) return self.mmManyMetal(ms, n, rows, x, y);
    if (self.pieces(n)) {
        var t: usize = 0;
        while (t < n) : (t += piece(n - t)) try self.mmDevMany(ms, piece(n - t), x + t * ms[0].cols * 4, y + t * rows * 4);
        return;
    }
    if (self.run0(ms)) |r| if (r.n == ms.len) return self.mmHit(r.hit, ms[0].enc, rows, ms[0].cols, n, x, y);
    for (0..n) |t| {
        var off: usize = 0;
        for (ms) |m| {
            try self.mvDev(m, x + t * m.cols * 4, y + (t * rows + off) * 4);
            off += m.rows;
        }
    }
}

/// The tokens of the last quantRows times int8 rows, token t's outputs at y + t * wide.
pub fn mmMetal(self: *Gpu, w: hal.DevPtr, rows_n: usize, cols_n: usize, n: usize, y: hal.DevPtr, wide_n: usize) !void {
    var pw = w;
    var pq = self.bq;
    var ps = self.bs;
    var py = y;
    var rows: u32 = @intCast(rows_n);
    var cols: u32 = @intCast(cols_n);
    var nn: u32 = @intCast(n);
    var wide: u32 = @intCast(wide_n);
    const groups = (rows + 7) / 8;
    if (self.few == null) self.few = std.c.getenv("ZINC_DEV_MM_ANY") == null;
    // a round's few rows: a kernel for each number of them, with the bits of any
    if (n == 1 and self.few.?) {
        var p1 = [_]?*anyopaque{ &pw, &pq, &ps, &py, &rows, &cols };
        return self.launch((try self.act8Funcs())[1], .{ groups, 1, 1 }, .{ 256, 1, 1 }, 0, &p1);
    }
    if (n >= 2 and n <= 4 and self.few.?) {
        const f = &self.k_few[n - 2];
        if (f.* == null) f.* = try self.func(([_][*:0]const u8{ "mm_q8q8_2", "mm_q8q8_3", "mm_q8q8_4" })[n - 2]);
        var pf = [_]?*anyopaque{ &pw, &pq, &ps, &py, &rows, &cols, &wide };
        return self.launch(f.*.?, .{ groups, 1, 1 }, .{ 256, 1, 1 }, 0, &pf);
    }
    var pg = [_]?*anyopaque{ &pw, &pq, &ps, &py, &rows, &cols, &nn, &wide };
    if (self.k_gemm == null) self.k_gemm = try self.func("mm_q8q8");
    return self.launch(self.k_gemm.?, .{ groups, (nn + 7) / 8, 1 }, .{ 256, 1, 1 }, 0, &pg);
}

/// mmDevMany where matrices of one layer lie in buffers of their own (Metal), with a step's bits: x goes to
/// int8 once for all that are int8, and the others take it as it is.
pub fn mmManyMetal(self: *Gpu, ms: []const Mat, n: usize, wide: usize, x: hal.DevPtr, y: hal.DevPtr) !void {
    var keep = false;
    var i: usize = 0;
    var off: usize = 0;
    while (i < ms.len) {
        const r = self.run0(ms[i..]) orelse return error.NotResident;
        const cols = ms[i].cols;
        if (r.hit.q8 and !r.hit.fact and r.hit.gl == 6 and self.act8 and cols % 64 == 0) {
            try self.quantRows(x, cols, n, keep);
            if (keep) self.noBarrier();
            keep = true;
            try self.mmMetal(r.hit.dev, r.rows, cols, n, y + off * 4, wide);
        } else for (0..n) |t| try self.mvHit(r.hit, ms[i].enc, r.rows, cols, x + t * cols * 4, y + (t * wide + off) * 4);
        i += r.n;
        off += r.rows;
    }
}

/// mmDev of each ms[i] into ys[i], all on x: x goes to int8 once.
/// Members that went up together run as one skinny multiply (the plain step's launch).
pub fn mmDevEach(self: *Gpu, ms: []const Mat, n: usize, x: hal.DevPtr, ys: []const hal.DevPtr) !void {
    if (self.pieces(n)) {
        self.bq_pre = false; // (it holds all n rows)
        var part: [8]hal.DevPtr = undefined;
        var t: usize = 0;
        while (t < n) : (t += piece(n - t)) {
            for (ms, ys, part[0..ms.len]) |m, y, *p| p.* = y + t * m.rows * 4;
            try self.mmDevEach(ms, piece(n - t), x + t * ms[0].cols * 4, part[0..ms.len]);
        }
        return;
    }
    if (!self.bq_pre) self.bq_of = @splat(0); // (x may have changed since bq was made)
    defer self.bq_keep = false; // (on an error too: the next mmDev's x may differ)
    var i: usize = 0;
    while (i < ms.len) {
        self.bq_keep = i > 0;
        if (hal.metal and i > 0) self.noBarrier(); // (x is in int8 already)
        if (try self.mmGroup(ms[i..], n, x, ys[i..])) |k| {
            i += k;
            continue;
        }
        try self.mmDev(ms[i], n, x, ys[i]);
        i += 1;
    }
}

/// ms[0] and the members uploaded with it after it (2 to 4) in one mms_ launch, each
/// into its y; how many ran (null: none, run them one by one).
pub fn mmGroup(self: *Gpu, ms: []const Mat, n: usize, x: hal.DevPtr, ys: []const hal.DevPtr) !?usize {
    if (n < 2 or n > skinny_max or gpu_zig.skinny_off or hal.metal or ms.len < 2) return null;
    const r = self.run0(ms[0..@min(ms.len, 4)]) orelse return null;
    if (r.n < 2) return null;
    var out: Out = .{ .y = @splat(ys[r.n - 1]), .e = @splat(@intCast(r.rows)) };
    var e: usize = 0;
    for (0..r.n - 1) |j| {
        out.y[j] = ys[j];
        e += ms[j].rows;
        out.e[j] = @intCast(e);
    }
    const prev_keep = self.bq_keep;
    const prev_pre = self.bq_pre;
    const keep = self.takeKeep(x, ms[0].cols, n);
    if (try self.skinnySpec(r.hit, ms[0].enc, r.rows, ms[0].cols, n, x, out, keep)) return r.n;
    self.bq_keep = prev_keep;
    self.bq_pre = prev_pre;
    return null;
}

/// The next multiply is on the last one's x, unchanged since: its int8 copy stands.
pub fn sameRows(self: *Gpu) void {
    self.bq_pre = self.bq_of[0] != 0;
}

/// Whether bq holds x's ([n][cols]) int8 copy for this multiply (mmDevEach, rowsQ);
/// either way the next multiply asks again.
pub fn takeKeep(self: *Gpu, x: hal.DevPtr, cols: usize, n: usize) bool {
    const keep = (self.bq_keep or self.bq_pre) and self.bq_of[0] == x and self.bq_of[1] == cols and self.bq_of[2] == n;
    self.bq_keep = false;
    self.bq_pre = false;
    return keep;
}

/// Y[t] = m X[t] for n tokens, X [n][cols] and Y [n][rows] in VRAM; no copy, no wait.
pub fn mmDev(self: *Gpu, m: Mat, n: usize, x: hal.DevPtr, y: hal.DevPtr) !void {
    if (n == 1 and !hal.metal) return self.mvDev(m, x, y); // (on Metal that takes float inputs where x has no slot)
    if (self.pieces(n)) {
        self.bq_pre = false;
        var t: usize = 0;
        while (t < n) : (t += piece(n - t)) try self.mmDev(m, piece(n - t), x + t * m.cols * 4, y + t * m.rows * 4);
        return;
    }
    const w = self.findHit(m) orelse return error.NotResident;
    return self.mmHit(w, m.enc, m.rows, m.cols, n, x, y);
}

pub fn mmHit(self: *Gpu, w: Hit, enc: Mat.Enc, rows_n: usize, cols_n: usize, n: usize, x: hal.DevPtr, y: hal.DevPtr) !void {
    if (w.q6 or w.q4) return self.mmPacked(w, enc, rows_n, cols_n, n, x, y);
    return self.mmI8(w, enc, rows_n, rows_n, cols_n, n, x, y);
}

/// Y = a q6 or q4 weight X: skinny rows go to mms_q6q8/q4q8; larger n unpacks to int8
/// (k_q6_unpack / k_q4_unpack into q6w) and runs the int8 Tensor Core GEMMs.
pub fn mmPacked(self: *Gpu, w: Hit, enc: Mat.Enc, rows_n: usize, cols_n: usize, n: usize, x: hal.DevPtr, y: hal.DevPtr) !void {
    if (n <= skinny_max and !gpu_zig.skinny_off and !hal.metal) {
        const keep = self.takeKeep(x, cols_n, n);
        return self.skinny(w, enc, rows_n, cols_n, n, x, y, keep);
    }
    const tc_blocks = (rows_n + 63) / 64 * ((n + 31) / 32);
    // direct q4g x q8 Tensor Core GEMM: skips k_q4_unpack, q6w/q6y scratch, and halves weight bandwidth
    if (w.q4 and self.q6_direct_forced and !self.k_q4_80_off and self.act8 and cols_n % 64 == 0 and n >= 64 and tc_blocks >= 16 and !gpu_zig.tc_off and !gpu_zig.gemm_off and self.mod80 != null) {
        if (self.k_q4_80 == null) {
            if (self.mod120 != null) {
                const f0 = try self.func120("mm_q4q8_tc120");
                const f1 = try self.func120("mm_q4q8_tc120s");
                if (f0 != null and f1 != null) {
                    self.k_q4_80 = .{ f0.?, f1.? };
                    self.k_q4_80_smem = .{ 61440, 48128 };
                }
            }
            if (self.k_q4_80 == null) {
                const f0 = try self.func80("mm_q4q8_tc80");
                const f1 = try self.func80("mm_q4q8_tc80s");
                if (f0 != null and f1 != null) {
                    self.k_q4_80 = .{ f0.?, f1.? };
                    self.k_q4_80_smem = .{ 0, 0 };
                } else self.k_q4_80_off = true;
            }
        }
        if (self.k_q4_80) |k| {
            const keep = self.takeKeep(x, cols_n, n);
            try self.quantRows(x, cols_n, n, keep);
            var pw = w.dev;
            var pq = self.bq;
            var ps = self.bs;
            var py = y;
            var rows: u32 = @intCast(rows_n);
            var cols: u32 = @intCast(cols_n);
            var nn: u32 = @intCast(n);
            var pg = [_]?*anyopaque{ &pw, &pq, &ps, &py, &rows, &cols, &nn };
            const bm: u32 = if (self.mod120 != null or rows_n < 1024) 64 else 128;
            const idx: usize = @intFromBool(bm == 64);
            return self.launch(k[idx], .{ (rows + bm - 1) / bm * ((nn + 127) / 128), 1, 1 }, .{ 256, 1, 1 }, self.k_q4_80_smem[idx], &pg);
        }
    }
    // direct q6g x q8 Tensor Core GEMM: skips k_q6_unpack and q6w/q6y scratch
    if (w.q6 and !gpu_zig.q6tc_off and (self.mod120 != null or gpu_zig.q6tc_80 or self.q6_direct_forced) and !self.k_q6_80_off and self.act8 and cols_n % 64 == 0 and n >= 64 and tc_blocks >= 16 and !gpu_zig.tc_off and !gpu_zig.gemm_off and self.mod80 != null) {
        if (self.k_q6_80 == null) {
            if (self.mod120 != null) {
                const f0 = try self.func120("mm_q6q8_tc120");
                const f1 = try self.func120("mm_q6q8_tc120s");
                if (f0 != null and f1 != null) {
                    self.k_q6_80 = .{ f0.?, f1.? };
                    self.k_q6_80_smem = .{ 69632, 39168 };
                }
            }
            if (self.k_q6_80 == null) {
                const f0 = try self.func80("mm_q6q8_tc80");
                const f1 = try self.func80("mm_q6q8_tc80s");
                if (f0 != null and f1 != null) {
                    self.k_q6_80 = .{ f0.?, f1.? };
                    self.k_q6_80_smem = .{ 0, 0 };
                } else self.k_q6_80_off = true;
            }
        }
        if (self.k_q6_80) |k| {
            const keep = self.takeKeep(x, cols_n, n);
            try self.quantRows(x, cols_n, n, keep);
            var pw = w.dev;
            var pq = self.bq;
            var ps = self.bs;
            var py = y;
            var rows: u32 = @intCast(rows_n);
            var cols: u32 = @intCast(cols_n);
            var nn: u32 = @intCast(n);
            var pg = [_]?*anyopaque{ &pw, &pq, &ps, &py, &rows, &cols, &nn };
            const bm: u32 = if (self.mod120 != null or rows_n < 1024) 64 else 128;
            const idx: usize = @intFromBool(bm == 64);
            return self.launch(k[idx], .{ (rows + bm - 1) / bm * ((nn + 127) / 128), 1, 1 }, .{ 256, 1, 1 }, self.k_q6_80_smem[idx], &pg);
        }
    }
    // Vulkan, f16 cooperative matrices: q4g64 as it is, no unpack
    if (w.q4 and self.act8 and !gpu_zig.gemm_off and n >= 64 and tc_blocks >= 16) if (self.tcf(cols_n)) |k| {
        const keep = self.takeKeep(x, cols_n, n);
        try self.quantRows(x, cols_n, n, keep);
        return self.launchTcf(k[1], w.dev, rows_n, cols_n, n, y);
    };
    // Vulkan direct q4g/q6g x q8 cooperative-matrix GEMM: unpacks in fetch(), skips unpack scratch
    if (hal.vulkan() and self.coop and self.act8 and cols_n % 64 == 0 and n >= 64 and tc_blocks >= 16 and !gpu_zig.tc_off and !gpu_zig.gemm_off and ((w.q4 and self.q6_direct_forced) or (w.q6 and !gpu_zig.q6tc_off))) {
        const fns = if (w.q4) blk: {
            if (self.k_q4_tc == null) self.k_q4_tc = .{ try self.func("mm_q4q8_tc"), try self.func("mm_q4q8_tc64") };
            break :blk self.k_q4_tc.?;
        } else blk: {
            if (self.k_q6_tc == null) self.k_q6_tc = .{ try self.func("mm_q6q8_tc"), try self.func("mm_q6q8_tc64") };
            break :blk self.k_q6_tc.?;
        };
        const keep = self.takeKeep(x, cols_n, n);
        try self.quantRows(x, cols_n, n, keep);
        var pw = w.dev;
        var pq = self.bq;
        var ps = self.bs;
        var py = y;
        var rows: u32 = @intCast(rows_n);
        var cols: u32 = @intCast(cols_n);
        var nn: u32 = @intCast(n);
        var pg = [_]?*anyopaque{ &pw, &pq, &ps, &py, &rows, &cols, &nn };
        const g128 = (rows + 63) / 64 * ((nn + 127) / 128);
        if (g128 < 64) return self.launch(fns[1], .{ (rows + 63) / 64 * ((nn + 63) / 64), 1, 1 }, .{ 128, 1, 1 }, 0, &pg);
        return self.launch(fns[0], .{ g128, 1, 1 }, .{ 256, 1, 1 }, 0, &pg);
    }
    const rbp = if (w.q4) q4gRowBytes(cols_n, 64) else q6gRowBytes(cols_n, 64);
    const rb8 = @import("../cpu/mat.zig").q8RowBytes(cols_n);
    var chunk = rows_n;
    if (rows_n * rb8 > gpu_zig.q6_chunk_cap) chunk = @min(rows_n, @max(1024, gpu_zig.q6_chunk_cap / rb8 / 1024 * 1024));
    if (chunk < rows_n) chunk = @min(chunk, @max(1024, gpu_zig.q6_chunk_cap / 4 / n / 1024 * 1024)); // (q6y: [n][chunk] floats)
    if (self.k_q6 == null) self.k_q6 = .{ try self.func("k_q6_unpack"), try self.func("k_rows_scatter") };
    if (w.q4 and self.k_q4_unpack == null) self.k_q4_unpack = try self.func("k_q4_unpack");
    const unpack_f = if (w.q4) self.k_q4_unpack.? else self.k_q6.?[0];
    var r0: usize = 0;
    while (r0 < rows_n) : (r0 += chunk) {
        var cr = @min(chunk, rows_n - r0);
        // the scratch is allocated outside the plan: when it does not fit, smaller chunks, then the direct kernel
        while (true) {
            self.ensureQ6(cr * rb8, if (cr < rows_n) n * cr * 4 else 0) catch |e| {
                if (cr > q6_min_chunk) {
                    chunk = @max(q6_min_chunk, cr / 2);
                    cr = chunk;
                    continue;
                }
                if (self.q6_direct_forced) return e;
                self.q6_direct_forced = true; // (for good: the scratch will not fit later either)
                std.debug.print("zn: no room for the q6/q4 unpack scratch ({s}); prefill uses the direct kernels\n", .{@errorName(e)});
                return self.mmPacked(w, enc, rows_n, cols_n, n, x, y);
            };
            break;
        }
        var ps = w.dev + r0 * rbp;
        var pd = self.q6w;
        var rows: u32 = @intCast(cr);
        var cols: u32 = @intCast(cols_n);
        var pu = [_]?*anyopaque{ &ps, &pd, &rows, &cols };
        try self.launch(unpack_f, .{ rows, 1, 1 }, .{ 256, 1, 1 }, 0, &pu);
        const wi: Hit = .{ .dev = self.q6w, .q8 = true, .gl = 6, .group_rows = w.group_rows };
        if (cr == rows_n) return self.mmI8(wi, enc, rows_n, rows_n, cols_n, n, x, y);
        try self.mmI8(wi, enc, cr, rows_n, cols_n, n, x, self.q6y);
        var py = y;
        var pt = self.q6y;
        var tr: u32 = @intCast(rows_n);
        var tr0: u32 = @intCast(r0);
        var nn: u32 = @intCast(n);
        var psc = [_]?*anyopaque{ &pt, &py, &rows, &tr, &tr0, &nn };
        try self.launch(self.k_q6.?[1], .{ @intCast((n * cr + 255) / 256), 1, 1 }, .{ 256, 1, 1 }, 0, &psc);
        if (r0 + cr < rows_n) self.bq_keep = true; // (x as int8 is in bq now: the next chunk reuses it)
    }
}

/// q6w of `w_bytes` and q6y of `y_bytes` (0: not needed), or more.
pub fn ensureQ6(self: *Gpu, w_bytes: usize, y_bytes: usize) !void {
    if (@import("builtin").is_test and w_bytes + y_bytes > gpu_zig.test_q6_room) return error.OutOfMemory;
    if (w_bytes <= self.q6w_cap and y_bytes <= self.q6y_cap) return;
    try self.segEnd(); // allocating syncs: not inside a capture
    if (w_bytes > self.q6w_cap) {
        var p = B.allocFor(.scratch, w_bytes) catch |e| {
            hal.noteGrowFail("gpu.ensureQ6", w_bytes, e);
            return e;
        };
        B.free(self.q6w);
        self.q6w = p;
        self.q6w_cap = w_bytes;
        _ = &p;
    }
    if (y_bytes > self.q6y_cap) {
        const p = B.allocFor(.scratch, y_bytes) catch |e| {
            hal.noteGrowFail("gpu.ensureQ6", y_bytes, e);
            return e;
        };
        B.free(self.q6y);
        self.q6y = p;
        self.q6y_cap = y_bytes;
    }
}

/// mmHit's int8 and float weights. dec_rows: the rows the kernel choices go by (m.rows
/// but for a chunk of a q6 matrix: its whole).
pub fn mmI8(self: *Gpu, w: Hit, enc: Mat.Enc, rows_n: usize, dec_rows: usize, cols_n: usize, n: usize, x: hal.DevPtr, y: hal.DevPtr) !void {
    std.debug.assert(!w.q6 and !w.q4);
    const m = struct { rows: usize, cols: usize }{ .rows = rows_n, .cols = cols_n };
    var pw = w.dev;
    var px = x;
    var py = y;
    var rows: u32 = @intCast(m.rows);
    var cols: u32 = @intCast(m.cols);
    var nn: u32 = @intCast(n);
    var gl: u32 = w.gl;
    var params = [_]?*anyopaque{ &pw, &px, &py, &rows, &cols, &nn, &gl };
    // enough 64-row x 32-token blocks to fill the GPU (zn bench gpu: 256x8192 at 256
    // tokens 1090 -> 152 us; 4x8192 is slower on the GEMM at any count)
    const blocks = (dec_rows + 63) / 64 * ((n + 31) / 32);
    const keep = self.takeKeep(x, m.cols, n);
    if (n <= skinny_max and !gpu_zig.skinny_off and !hal.metal) {
        if (try self.skinnySpec(w, enc, m.rows, m.cols, n, x, .{ .y = @splat(y), .e = @splat(rows) }, keep)) return;
        return self.skinny(w, enc, m.rows, m.cols, n, x, y, keep);
    }
    // bf16 weights on the tensor cores: the tokens to F16 (scaled a row), F32 sums
    if (self.bf_tc and !w.q8 and enc == .bf16 and m.rows >= 32 and m.cols % 32 == 0 and !gpu_zig.tc_off and !gpu_zig.bf_tc_off and self.mod80 != null) {
        if (self.k_bf80 == null) self.k_bf80 = .{ (try self.func80("k_f16_rows")).?, (try self.func80("mm_bf16_tc80")).?, (try self.func80("mm_bf16_tc80s")).? };
        const k = self.k_bf80.?;
        const same = keep and self.bq_of[3] == 1;
        try self.ensureBq(2 * n * m.cols);
        var pq = self.bq;
        var ps = self.bs;
        if (!same) {
            var pc = cols;
            var pr = [_]?*anyopaque{ &px, &pq, &ps, &pc };
            try self.launch(k[0], .{ nn, 1, 1 }, .{ 256, 1, 1 }, 0, &pr);
        }
        self.bq_of = .{ x, m.cols, n, 1 };
        gpu_zig.bf80_calls += 1;
        const bm: u32 = if (dec_rows >= 1024) 128 else 64;
        var pg = [_]?*anyopaque{ &pw, &pq, &ps, &py, &rows, &cols, &nn };
        return self.launch(k[@as(usize, 1) + @intFromBool(bm == 64)], .{ (rows + bm - 1) / bm * ((nn + 127) / 128), 1, 1 }, .{ 256, 1, 1 }, 0, &pg);
    }
    // the same on Vulkan's f16 cooperative matrices
    if (self.bf_tc and !w.q8 and enc == .bf16 and n >= 64 and !gpu_zig.bf_tc_off) if (self.tcf(m.cols)) |k| {
        const same = keep and self.bq_of[3] == 1;
        try self.ensureBq(2 * n * m.cols);
        if (!same) {
            var pq = self.bq;
            var ps = self.bs;
            var pr = [_]?*anyopaque{ &px, &pq, &ps, &cols };
            try self.launch(k[3], .{ nn, 1, 1 }, .{ 256, 1, 1 }, 0, &pr);
        }
        self.bq_of = .{ x, m.cols, n, 1 };
        return self.launchTcf(k[2], w.dev, m.rows, m.cols, n, y);
    };
    if (hal.metal and w.q8 and !w.fact and w.gl == 6 and self.act8 and m.cols % 64 == 0 and !(gpu_zig.mtl_gemm and n >= 32 and m.rows >= 64)) {
        // the tokens to int8, as a step's: a prompt gives the bits of single steps
        try self.quantRows(x, m.cols, n, keep);
        return self.mmMetal(w.dev, m.rows, m.cols, n, y, m.rows);
    }
    // few rows or few tokens too, on CUDA: int8 as decode's matvecs, not float activations.
    // (which one ran went by n: a prompt's GDN gates, 32 rows, took other bits in chunks under
    // 481 tokens, so its text changed with the chunk, and long rounds had other bits than steps)
    const few = !hal.metal and !hal.vulkan() and n > skinny_max;
    if (w.q8 and !w.fact and w.gl == 6 and self.act8 and !hal.metal and m.cols % 64 == 0 and (few or ((dec_rows >= 256 or n >= 64) and blocks >= 16)) and !gpu_zig.gemm_off) {
        // the tokens to int8 too, then the tiled GEMM (weights read once per 32 tokens)
        try self.quantRows(x, m.cols, n, keep);
        // its 16-byte reads: w a cuMemAlloc base + whole q8RowBytes rows, bq a base
        if (comptime !hal.metal) if (!hal.vulkan()) std.debug.assert(pw % 16 == 0 and self.bq % 16 == 0);
        var pq = self.bq;
        var ps = self.bs;
        var pg = [_]?*anyopaque{ &pw, &pq, &ps, &py, &rows, &cols, &nn };
        if (n >= 64 and !gpu_zig.tc_off and self.hasTc()) {
            gpu_zig.tc_calls += 1;
            if (try self.ensureGemm80()) |k| { // m16n8k32: 128 x 128 tiles, 64 x 128 under 1024 rows
                gpu_zig.tc80_calls += 1;
                const tile = self.ktGemm80(w, m.rows, m.cols, n, self.bq, self.bs);
                const bm: u32 = if (tile == 0) 128 else 64;
                const idx: usize = @intFromBool(bm == 64);
                return self.launch(k[idx], .{ (rows + bm - 1) / bm * ((nn + 127) / 128), 1, 1 }, .{ 256, 1, 1 }, self.k_gemm80_smem[idx], &pg);
            }
            if (m.rows >= 128 and m.rows <= 256 and m.cols >= 4096 and n <= 512 and y != self.q6y and self.tcf(m.cols) != null) {
                if (self.k_tck == null) self.k_tck = .{ try self.func("mm_q8q8_tck"), try self.func("k_ksum") };
                var part: u32 = 32; // 1,024 columns
                var parts: u32 = (cols / 32 + part - 1) / part;
                try self.ensureQ6(0, parts * n * m.rows * 4);
                var pp = self.q6y;
                var pk = [_]?*anyopaque{ &pw, &pq, &ps, &pp, &rows, &cols, &nn, &part };
                gpu_zig.tcf_calls += 1;
                try self.launch(self.k_tck.?[0], .{ (rows + 127) / 128, (nn + 63) / 64, parts }, .{ 256, 1, 1 }, 0, &pk);
                var count: u32 = rows * nn;
                var pa = [_]?*anyopaque{ &pp, &py, &count, &parts };
                return self.launch(self.k_tck.?[1], .{ (count + 255) / 256, 1, 1 }, .{ 256, 1, 1 }, 0, &pa);
            }
            if (m.rows >= 128) if (self.tcf(m.cols)) |k| return self.launchTcf(k[0], w.dev, m.rows, m.cols, n, y);
            if (self.k_gemm_tc == null) self.k_gemm_tc = try self.func("mm_q8q8_tc");
            if (hal.vulkan()) {
                const g128 = (rows + 63) / 64 * ((nn + 127) / 128);
                if (g128 < 64) {
                    if (self.k_gemm_tc64 == null) self.k_gemm_tc64 = self.func("mm_q8q8_tc64") catch null;
                    if (self.k_gemm_tc64) |k64| return self.launch(k64, .{ (rows + 63) / 64 * ((nn + 63) / 64), 1, 1 }, .{ 128, 1, 1 }, 0, &pg);
                }
                return self.launch(self.k_gemm_tc.?, .{ g128, 1, 1 }, .{ 256, 1, 1 }, 0, &pg);
            }
            return self.launch(self.k_gemm_tc.?, .{ (rows + 63) / 64, (nn + 63) / 64, 1 }, .{ 128, 1, 1 }, 0, &pg);
        }
        if (self.k_gemm == null) self.k_gemm = try self.func("mm_q8q8");
        return self.launch(self.k_gemm.?, .{ (rows + 63) / 64, (nn + 31) / 32, 1 }, .{ 256, 1, 1 }, 0, &pg);
    }
    if (hal.metal and gpu_zig.mtl_gemm and w.q8 and !w.fact and w.gl == 6 and n >= 32 and m.rows >= 64 and m.cols % 64 == 0) {
        gpu_zig.mtl_gemm_calls += 1;
        return self.launch(try self.func("mm_q8h"), .{ (nn + 63) / 64, (rows + 63) / 64, 1 }, .{ 128, 1, 1 }, 0, params[0..6]);
    }
    const np: usize = if (w.q8 and w.gl != 6) 7 else 6;
    if (hal.metal and !w.q8 and enc == .bf16 and rows * nn <= 32) {
        if (self.k_few_bf == null) self.k_few_bf = try self.func("mm_bf16_few");
        return self.launch(self.k_few_bf.?, .{ (rows * nn + 7) / 8, 1, 1 }, .{ 256, 1, 1 }, 0, params[0..6]);
    }
    if (hal.metal and !w.q8 and enc == .bf16 and n >= 2 and n <= 4) { // a round's: the sums of all in a register each
        if (self.few == null) self.few = std.c.getenv("ZINC_DEV_MM_ANY") == null;
        if (self.few.?) {
            const f = &self.k_few_rows[n - 2];
            if (f.* == null) f.* = try self.func(([_][*:0]const u8{ "mm_bf16_2", "mm_bf16_3", "mm_bf16_4" })[n - 2]);
            return self.launch(f.*.?, .{ (rows + 7) / 8, 1, 1 }, .{ 256, 1, 1 }, 0, params[0..5]);
        }
    }
    try self.launch(self.funcs(w, enc)[2], .{ (rows + 7) / 8, (nn + 7) / 8, 1 }, .{ 256, 1, 1 }, 0, params[0..np]);
}

/// The f16 cooperative-matrix GEMMs for `cols` columns, or null: not Vulkan, no f16
/// matrices on the device, or turned off.
pub fn tcf(self: *Gpu, cols: usize) ?[4]hal.Func {
    if (!hal.vulkan() or gpu_zig.tcf_off or gpu_zig.tc_off or cols % 64 != 0) return null;
    if (self.k_tcf == null) {
        var k: [4]hal.Func = @splat(null);
        inline for (.{ "mm_q8q8_tcf", "mm_q4q8_tcf", "mm_bf16_tcf", "k_f16_rows" }, &k) |name, *f| f.* = self.func(name) catch {
            gpu_zig.tcf_off = true;
            return null;
        };
        self.k_tcf = k;
    }
    return self.k_tcf;
}

/// One of them over bq and bs.
pub fn launchTcf(self: *Gpu, f: hal.Func, w: hal.DevPtr, rows_n: usize, cols_n: usize, n: usize, y: hal.DevPtr) !void {
    gpu_zig.tcf_calls += 1;
    var pw = w;
    var pq = self.bq;
    var ps = self.bs;
    var py = y;
    var rows: u32 = @intCast(rows_n);
    var cols: u32 = @intCast(cols_n);
    var nn: u32 = @intCast(n);
    var pg = [_]?*anyopaque{ &pw, &pq, &ps, &py, &rows, &cols, &nn };
    return self.launch(f, .{ (rows + 127) / 128, (nn + 63) / 64, 1 }, .{ 256, 1, 1 }, 0, &pg);
}

/// x ([n][cols]) to int8 per 64 in bq and bs; keep: they hold it already (mmDevEach).
pub fn quantRows(self: *Gpu, x: hal.DevPtr, cols: usize, n: usize, keep: bool) !void {
    const need = n * cols;
    const same = keep and self.bq_of[3] == 0; // (not an F16 copy)
    try self.ensureBq(need);
    var px = x;
    var pq = self.bq;
    var ps = self.bs;
    var flat: u32 = @intCast(need);
    var pqx = [_]?*anyopaque{ &px, &pq, &ps, &flat };
    if (!same) try self.launch((try self.act8Funcs())[0], .{ @intCast((need / 64 + 7) / 8), 1, 1 }, .{ 256, 1, 1 }, 0, &pqx);
    self.bq_of = .{ x, cols, n, 0 };
}

/// Where a kernel that leaves x's ([n][cols]) int8 copy as quantRows does (k_group_rms_q,
/// k_rank_act_q, k_mix_qn, k_silu_mul_q) writes it, so the next multiply, which must be on
/// x and come before x changes, skips quantRows. Null: no int8 x here (or one row: mvDev).
pub fn rowsQ(self: *Gpu, x: hal.DevPtr, cols: usize, n: usize) !?struct { xq: hal.DevPtr, xs: hal.DevPtr } {
    if (!self.act8 or n < 2 or cols % 64 != 0 or hal.metal) return null;
    try self.ensureBq(n * cols);
    self.bq_of = .{ x, cols, n, 0 };
    self.bq_pre = true;
    return .{ .xq = self.bq, .xs = self.bs };
}

/// bq of `bytes` or more, bs of a sixteenth (int8's scale per 64; F16's per token);
/// prefill makes it before its first chunk.
pub fn ensureBq(self: *Gpu, bytes: usize) !void {
    if (bytes <= self.bcap) return;
    try self.segEnd(); // allocating syncs: not inside a capture
    const bq = B.allocFor(.scratch, bytes) catch |e| {
        hal.noteGrowFail("gpu.ensureBq", bytes, e);
        return e;
    };
    errdefer B.free(bq);
    const bs = B.allocFor(.scratch, bytes / 16) catch |e| {
        hal.noteGrowFail("gpu.ensureBq", bytes / 16, e);
        return e;
    };
    self.dropBq();
    self.bq = bq;
    self.bs = bs;
    self.bcap = bytes;
}

/// Y = W X for a few rows of X (rounds) on the shape-specialized mms_ kernel: the weights
/// read once, each row summed as mvHit sums one. Kernel and T go by the upload group's
/// rows (plain steps run each group whole), so a round's rows match plain steps' bit for
/// bit. False: no such kernel here (nothing launched).
pub fn skinnySpec(self: *Gpu, w: Hit, enc: Mat.Enc, rows_n: usize, cols_n: usize, n: usize, x: hal.DevPtr, out: Out, keep: bool) !bool {
    var pw = w.dev;
    var px = x;
    var rows: u32 = @intCast(rows_n);
    var nn: u32 = @intCast(n);
    var o = out;
    const key = @max(rows_n, w.group_rows); // the step's shape
    const q8q8 = w.q8 and !w.fact and self.act8 and cols_n % 64 == 0;
    const sf: ?spec.Fmt = if (q8q8) (if (w.q4) .q4q8 else if (w.q6) .q6q8 else .q8q8) else if (w.q8) (if (w.gl == 5) .q8g else null) else if (enc == .bf16) .bf16 else null;
    const fmt = sf orelse return false;
    // (6144: DSpine2's down projection, built at T = 32 alone, mmw_q8q8's split)
    const wide = fmt == .q8q8 and cols_n == 6144 and key >= 1024 and !self.spec.off and !hal.vulkan();
    const k: spec.Pick = if (wide) .{ .f = try self.wideKernel(), .t = 32 } else (try self.specMulti(fmt, key, cols_n)) orelse return false;
    if (prof.on) prof.shape(rows_n, cols_n);
    const sh = spec.shapeMulti(fmt, rows_n, cols_n, k.t);
    if (q8q8) {
        try self.quantRows(x, cols_n, n, keep);
        var pq = self.bq;
        var ps = self.bs;
        var p = [_]?*anyopaque{ &pw, &pq, &ps, &o.y[0], &o.y[1], &o.y[2], &o.y[3], &o.e[0], &o.e[1], &o.e[2], &rows, &nn };
        try self.launch(k.f, sh.grid, sh.block, 0, &p);
    } else {
        var p = [_]?*anyopaque{ &pw, &px, &o.y[0], &o.y[1], &o.y[2], &o.y[3], &o.e[0], &o.e[1], &o.e[2], &rows, &nn };
        try self.launch(k.f, sh.grid, sh.block, 0, &p);
    }
    return true;
}

pub fn wideKernel(self: *Gpu) !hal.Func {
    if (self.k_w6144 == null) self.k_w6144 = try self.func("mms_q8q8_6144_32");
    return self.k_w6144;
}

/// skinnySpec's generic twin (mmw_ / mmb_), for shapes without an mms_ kernel.
pub fn skinny(self: *Gpu, w: Hit, enc: Mat.Enc, rows_n: usize, cols_n: usize, n: usize, x: hal.DevPtr, y: hal.DevPtr, keep: bool) !void {
    var pw = w.dev;
    var px = x;
    var py = y;
    var rows: u32 = @intCast(rows_n);
    var cols: u32 = @intCast(cols_n);
    var nn: u32 = @intCast(n);
    var gl: u32 = w.gl;
    const key = @max(rows_n, w.group_rows); // the step's shape
    const warp = key >= warp_rows_min;
    const ggrid: [3]u32 = .{ if (warp) (rows + 7) / 8 else rows, (nn + 7) / 8, 1 };
    if (w.q6 or w.q4) { // mms_q6q8/q4q8 at the T mms_q8q8 would take (Vulkan: mmw/mmb_q6q8/q4q8)
        if (!self.act8 or cols_n % 64 != 0) return error.Q6NeedsAct8;
        if (hal.vulkan()) {
            try self.quantRows(x, cols_n, n, keep);
            var pq = self.bq;
            var ps = self.bs;
            if (prof.on) prof.shape(rows_n, cols_n);
            var p = [_]?*anyopaque{ &pw, &pq, &ps, &py, &rows, &cols, &nn };
            return self.launch(try self.skinnyFunc(if (w.q4) .q4q8 else .q6q8, warp), ggrid, .{ 256, 1, 1 }, 0, &p);
        }
        const fmt: spec.Fmt = if (w.q4) .q4q8 else .q6q8;
        const k = (try self.specMulti(fmt, key, cols_n)) orelse return error.Q6NoKernel;
        try self.quantRows(x, cols_n, n, keep);
        var pq = self.bq;
        var ps = self.bs;
        if (prof.on) prof.shape(rows_n, cols_n);
        // one matrix: every group member is y0 (Group.at's e0 = rows sends every row there)
        var p = [_]?*anyopaque{ &pw, &pq, &ps, &py, &py, &py, &py, &rows, &rows, &rows, &rows, &nn };
        const sh = spec.shapeMulti(fmt, rows_n, cols_n, k.t);
        return self.launch(k.f, sh.grid, sh.block, 0, &p);
    }
    if (prof.on) prof.shape(rows_n, cols_n);
    if (w.q8 and !w.fact and self.act8 and cols_n % 64 == 0) {
        try self.quantRows(x, cols_n, n, keep);
        var pq = self.bq;
        var ps = self.bs;
        var p = [_]?*anyopaque{ &pw, &pq, &ps, &py, &rows, &cols, &nn };
        return self.launch(try self.skinnyFunc(.q8q8, warp), ggrid, .{ 256, 1, 1 }, 0, &p);
    }
    const g: SkinnyFmt = if (w.q8) .q8 else switch (enc) {
        .bf16 => .bf16,
        .f16 => .f16,
        .f32 => .f32,
        .q8r64 => unreachable, // always int8 on the device
    };
    var p = [_]?*anyopaque{ &pw, &px, &py, &rows, &cols, &nn, &gl };
    return self.launch(try self.skinnyFunc(g, warp), ggrid, .{ 256, 1, 1 }, 0, &p);
}

/// mmw_<fmt> (a warp a row) or mmb_<fmt> (a block a row), looked up once.
pub fn skinnyFunc(self: *Gpu, f: SkinnyFmt, warp: bool) !hal.Func {
    const slot = &self.k_skinny[@backingInt(f)][@intFromBool(warp)];
    if (slot.* == null) {
        var buf: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "{s}_{s}", .{ if (warp) "mmw" else "mmb", @tagName(f) });
        slot.* = try self.funcOwned(name);
    }
    return slot.*.?;
}

/// Quantize the device vector x (cols floats) to int8 per 64 for the int8 matvecs that
/// read it next. Call after every write to x; a no-op unless act8.
pub fn act8Funcs(self: *Gpu) ![3]hal.Func {
    if (self.k8 == null) self.k8 = .{ try self.func("k_quant_x"), try self.func("mv_warp_q8q8"), try self.func("mv_block_q8q8") };
    return self.k8.?;
}

/// The int8 slot for x (made on first use); null without act8 or a free slot. A kernel
/// that fills it itself (fused quantization) uses this instead of quantX.
pub fn slotFor(self: *Gpu, x: hal.DevPtr, cols: usize) !?*XSlot {
    if (!self.act8 or cols % 64 != 0) return null;
    for (self.xslots[0..self.n_xslots]) |*sl| {
        if (sl.src == x and sl.cols == cols) return sl;
    }
    if (self.n_xslots == self.xslots.len) return null;
    const sl = &self.xslots[self.n_xslots];
    const xq = try B.allocFor(.scratch, cols);
    errdefer B.free(xq);
    sl.* = .{ .src = x, .cols = cols, .xq = xq, .xs = try B.allocFor(.scratch, cols / 64 * 4) };
    self.n_xslots += 1;
    return sl;
}

/// Forget every int8 slot (benchmarks that make many short-lived inputs).
/// Free bq and bs (a raised prefill's: the next GEMM makes them at its own size).
pub fn dropBq(self: *Gpu) void {
    self.bq_of = @splat(0);
    self.bq_pre = false;
    B.free(self.bq);
    B.free(self.bs);
    self.bq = 0;
    self.bs = 0;
    self.bcap = 0;
}

pub fn dropSlots(self: *Gpu) void {
    for (self.xslots[0..self.n_xslots]) |x| {
        B.free(x.xq);
        B.free(x.xs);
    }
    self.n_xslots = 0;
}

pub fn quantX(self: *Gpu, x: hal.DevPtr, cols: usize) !void {
    const slot = (try self.slotFor(x, cols)) orelse return;
    var px = x;
    var pq = slot.xq;
    var ps = slot.xs;
    var c: u32 = @intCast(cols);
    var params = [_]?*anyopaque{ &px, &pq, &ps, &c };
    const groups: u32 = @intCast(cols / 64);
    try self.launch((try self.act8Funcs())[0], .{ (groups + 7) / 8, 1, 1 }, .{ 256, 1, 1 }, 0, &params);
}

/// int8 rows times int8 x: the warp kernel for many rows, a block a row for few.
pub fn launchQ8(self: *Gpu, w: hal.DevPtr, xq: hal.DevPtr, xs: hal.DevPtr, y: hal.DevPtr, rows_n: usize, cols_n: usize) !void {
    var pw = w;
    var pq = xq;
    var ps = xs;
    var py = y;
    var rows: u32 = @intCast(rows_n);
    var cols: u32 = @intCast(cols_n);
    var params = [_]?*anyopaque{ &pw, &pq, &ps, &py, &rows, &cols };
    if (try self.specFor(.q8q8, rows_n, cols_n)) |k| {
        const sh = spec.shape(rows_n, k.t, k.rw);
        return self.launch(k.f, sh.grid, sh.block, 0, params[0..5]);
    }
    if (!self.spec.off and self.spec.model != null) {
        // the autotuned RW at the default T (bit-identical to the generic kernel)
        const hit: Hit = .{ .dev = w, .q8 = true, .gl = 6 };
        if (self.ktMvPick(hit, .bf16, rows_n, cols_n, 0)) |rw| {
            if (rw > 1) {
                var b: [64]u8 = undefined;
                const nm = try std.fmt.bufPrint(&b, "mvs_q8q8_{d}_{d}_r{d}", .{ cols_n, spec.default(.q8q8, rows_n, cols_n), rw });
                const f = try self.funcOwned(nm);
                const sh = spec.shape(rows_n, spec.default(.q8q8, rows_n, cols_n), rw);
                return self.launch(f, sh.grid, sh.block, 0, params[0..5]);
            }
        }
    }
    if (hal.vulkan()) {
        if (self.k8_r2 == null) self.k8_r2 = .{ try self.func("mv_warp_q8q8_r2"), try self.func("mv_block_q8q8_r2") };
        if (rows_n >= warp_rows_min) return self.launch(self.k8_r2.?[0], .{ (rows + 15) / 16, 1, 1 }, .{ 256, 1, 1 }, 0, &params);
        if (rows_n >= 128) return self.launch(self.k8_r2.?[1], .{ (rows + 1) / 2, 1, 1 }, .{ 256, 1, 1 }, 0, &params);
        return self.launch((try self.act8Funcs())[2], .{ rows, 1, 1 }, .{ 256, 1, 1 }, 0, &params);
    }
    if (rows_n >= warp_rows_min) return self.launch((try self.act8Funcs())[1], .{ (rows + 7) / 8, 1, 1 }, .{ 256, 1, 1 }, 0, &params);
    return self.launch((try self.act8Funcs())[2], .{ rows, 1, 1 }, .{ 256, 1, 1 }, 0, &params);
}
