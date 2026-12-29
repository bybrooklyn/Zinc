const std = @import("std");
const vmem = @import("../../../operating_systems/vmem.zig");
const safetensors = @import("../../../model_files/packages/safetensors.zig");

pub const Mat = struct {
    enc: Enc,
    rows: usize,
    cols: usize,
    data: []const u8,
    uncached: bool = false, // data lies in VRAM the CPU maps (ple_vram.moveEmbed): row copies it out first

    /// q8r64: per row `cols` int8, `cols/64` f16 scales, zero-padded to 16 bytes (the GPU's
    /// int8 layout, `gpu.quantRowQ8`); from ZIR packages.
    pub const Enc = enum { bf16, f16, f32, q8r64 };

    /// Bytes from one row to the next.
    pub fn rowBytes(self: Mat) usize {
        return switch (self.enc) {
            .bf16, .f16 => 2 * self.cols,
            .f32 => 4 * self.cols,
            .q8r64 => q8RowBytes(self.cols),
        };
    }

    pub fn rowsView(self: Mat, start: usize, n: usize) Mat {
        std.debug.assert(start + n <= self.rows);
        const stride = self.rowBytes();
        return .{ .enc = self.enc, .rows = n, .cols = self.cols, .data = self.data[start * stride ..][0 .. n * stride] };
    }

    /// Ask the kernel to read this matrix in now, in large requests. Page faults alone
    /// pull a cold mapping in at ~150 MB/s here; this is what makes a cold start usable.
    pub fn willNeed(self: Mat) void {
        if (@import("builtin").os.tag != .linux or self.data.len == 0) return;
        const page = std.heap.pageSize();
        const start = @intFromPtr(self.data.ptr) & ~(page - 1);
        const len = @intFromPtr(self.data.ptr) + self.data.len - start;
        vmem.madvise(@ptrFromInt(start), len, vmem.MADV.WILLNEED) catch {};
    }

    /// Rows are read one at a time from scattered places (lookup tables): turn readahead
    /// off, or every 256-byte row pulls in a large block and pushes useful pages out.
    pub fn randomAccess(self: Mat) void {
        if (@import("builtin").os.tag != .linux or self.data.len == 0) return;
        const page = std.heap.pageSize();
        const start = @intFromPtr(self.data.ptr) & ~(page - 1);
        const len = @intFromPtr(self.data.ptr) + self.data.len - start;
        vmem.madvise(@ptrFromInt(start), len, vmem.MADV.RANDOM) catch {};
    }

    /// Drop this matrix's pages from the process (it lives in VRAM now). File mappings only:
    /// DONTNEED on anonymous memory zeroes it, so a matrix in no registered file map keeps
    /// its host copy (a failed upload must still be able to run this matrix on the CPU).
    pub fn dontNeed(self: Mat) void {
        if (@import("builtin").os.tag != .linux or self.data.len == 0) return;
        const page = std.heap.pageSize();
        const start = std.mem.alignForward(usize, @intFromPtr(self.data.ptr), page);
        const end = std.mem.alignBackward(usize, @intFromPtr(self.data.ptr) + self.data.len, page);
        if (end <= start) return;
        var at = start;
        while (at < end) at = (@import("../filemap.zig").piece(at) orelse return).hi;
        vmem.madvise(@ptrFromInt(start), end - start, vmem.MADV.DONTNEED) catch {};
    }

    pub fn row(self: Mat, r: usize, out: []f32) void {
        std.debug.assert(r < self.rows and out.len == self.cols);
        const stride = self.rowBytes();
        const raw = self.data[r * stride ..][0..stride];
        var buf: [4096]u8 align(64) = undefined;
        if (self.uncached and stride <= buf.len) {
            @import("../../../model_files/quantization/formats/rowq.zig").copyUncached(buf[0..stride], raw);
            return decode(self.enc, buf[0..stride], out);
        }
        decode(self.enc, raw, out);
    }
};

/// Bytes of a q8r64 row: cols int8, cols/64 f16 scales, padded to 16.
pub fn q8RowBytes(cols: usize) usize {
    return std.mem.alignForward(usize, cols + cols / 32, 16);
}

fn q8Scale(row: [*]const u8, cols: usize, g: usize) f32 {
    return @floatCast(@as(f16, @bitCast(std.mem.readInt(u16, row[cols + 2 * g ..][0..2], .little))));
}

/// Decode `raw` into `out`; for q8r64, `raw` is one row of `out.len` columns.
pub fn decode(enc: Mat.Enc, raw: []const u8, out: []f32) void {
    switch (enc) {
        .q8r64 => {
            std.debug.assert(out.len % 64 == 0 and raw.len == q8RowBytes(out.len));
            for (out, 0..) |*o, i| o.* = @as(f32, @floatFromInt(@as(i8, @bitCast(raw[i])))) * q8Scale(raw.ptr, out.len, i / 64);
        },
        .bf16 => {
            const src = std.mem.bytesAsSlice(u16, raw);
            std.debug.assert(src.len == out.len);
            for (src, out) |b, *o| o.* = @bitCast(@as(u32, b) << 16);
        },
        .f16 => {
            const src = std.mem.bytesAsSlice(f16, raw);
            std.debug.assert(src.len == out.len);
            for (src, out) |h, *o| o.* = @floatCast(h);
        },
        .f32 => {
            const src = std.mem.bytesAsSlice(f32, raw);
            std.debug.assert(src.len == out.len);
            for (src, out) |v, *o| o.* = v;
        },
    }
}

const VL = 16;
const VF = @Vector(VL, f32);

/// VL values at p, whatever its alignment. (A @bitCast of the bytes compiled to loads of one byte
/// at a time: 7 GB/s on four threads where memory gave 35.)
inline fn load(comptime T: type, p: [*]const u8) @Vector(VL, T) {
    return @as(*align(1) const [VL]T, @ptrCast(p)).*;
}

inline fn loadVec(comptime enc: Mat.Enc, p: [*]const u8) VF {
    switch (enc) {
        .bf16 => {
            const v = load(u16, p);
            const w: @Vector(VL, u32) = v;
            return @bitCast(w << @as(@Vector(VL, u5), @splat(16)));
        },
        .f16 => {
            return @floatCast(load(f16, p));
        },
        .f32 => return load(f32, p),
        .q8r64 => unreachable,
    }
}

inline fn loadScalar(comptime enc: Mat.Enc, p: [*]const u8) f32 {
    return switch (enc) {
        .bf16 => @bitCast(@as(u32, std.mem.readInt(u16, p[0..2], .little)) << 16),
        .f16 => @floatCast(@as(f16, @bitCast(std.mem.readInt(u16, p[0..2], .little)))),
        .f32 => @bitCast(std.mem.readInt(u32, p[0..4], .little)),
        .q8r64 => unreachable,
    };
}

/// acc + a * b. On ARM in one step, rounded once: the separate add costs its pipes half their speed
/// there. x86 keeps the two steps its numbers were measured with.
pub inline fn addMul(comptime V: type, acc: V, a: V, b: V) V {
    return if (comptime @import("builtin").cpu.arch.isAARCH64()) @mulAdd(V, a, b, acc) else acc + a * b;
}

/// VL weights of a row from column i on, i + VL <= cols.
inline fn weights(comptime enc: Mat.Enc, w: [*]const u8, cols: usize, i: usize) VF {
    if (enc != .q8r64) return loadVec(enc, w + i * @as(usize, if (enc == .f32) 4 else 2));
    const q: @Vector(VL, i8) = @bitCast(w[i..][0..VL].*);
    return @as(VF, @floatFromInt(q)) * @as(VF, @splat(q8Scale(w, cols, i / 64)));
}

/// k rows dotted with x, a sum of VL lanes for each: the order of matmat.range, so a token gives the
/// same bits alone and beside others. How many go together follows from measured times (rounds of
/// drafts), and must not show in the text. Several rows at once keep the adders busy.
inline fn dotRows(comptime enc: Mat.Enc, comptime k: usize, w: [k][*]const u8, x: []const f32) [k]f32 {
    var acc: [k]VF = @splat(@splat(0));
    var i: usize = 0;
    while (i + VL <= x.len) : (i += VL) {
        const xv: VF = x[i..][0..VL].*;
        inline for (0..k) |r| acc[r] = addMul(VF, acc[r], weights(enc, w[r], x.len, i), xv);
    }
    if (enc != .q8r64 and i < x.len) { // (int8 rows are whole groups of 64)
        const es = @as(usize, if (enc == .f32) 4 else 2);
        var xs: [VL]f32 = @splat(0);
        @memcpy(xs[0 .. x.len - i], x[i..]);
        inline for (0..k) |r| {
            var ws: [VL]f32 = @splat(0);
            for (ws[0 .. x.len - i], i..) |*o, c| o.* = loadScalar(enc, w[r] + c * es);
            acc[r] = addMul(VF, acc[r], ws, xs);
        }
    }
    var y: [k]f32 = undefined;
    inline for (0..k) |r| y[r] = @reduce(.Add, acc[r]);
    return y;
}

fn dotRow(comptime enc: Mat.Enc, w: [*]const u8, x: []const f32) f32 {
    return dotRows(enc, 1, .{w}, x)[0];
}

fn matvecRows(comptime enc: Mat.Enc, m: Mat, x: []const f32, y: []f32, r0: usize, r1: usize) void {
    const st = m.rowBytes();
    const d = m.data.ptr;
    var r = r0;
    while (r + 4 <= r1) : (r += 4) y[r..][0..4].* = dotRows(enc, 4, .{ d + r * st, d + (r + 1) * st, d + (r + 2) * st, d + (r + 3) * st }, x);
    while (r < r1) : (r += 1) y[r] = dotRow(enc, d + r * st, x);
}

pub fn matvecRange(m: Mat, x: []const f32, y: []f32, r0: usize, r1: usize) void {
    std.debug.assert(x.len == m.cols and y.len == m.rows and r1 <= m.rows);
    switch (m.enc) {
        inline else => |enc| matvecRows(enc, m, x, y, r0, r1),
    }
}

pub fn matvec(m: Mat, x: []const f32, y: []f32) void {
    matvecRange(m, x, y, 0, m.rows);
}

/// Write the selected rows' dot products in the order of row_ids.
pub fn matvecGather(m: Mat, x: []const f32, row_ids: []const u32, y: []f32) void {
    std.debug.assert(x.len == m.cols and y.len == row_ids.len);
    const stride = m.rowBytes();
    switch (m.enc) {
        inline else => |enc| for (row_ids, y) |r, *out| {
            if (r >= m.rows) @panic("matvecGather: row index out of bounds");
            out.* = dotRow(enc, m.data.ptr + @as(usize, r) * stride, x);
        },
    }
}

test "dense kernels agree with a scalar loop for every encoding and odd length" {
    var prng = std.Random.DefaultPrng.init(0xD07);
    const rnd = prng.random();
    const rows = 5;
    inline for (.{ 1, 15, 16, 17, 64, 131 }) |cols| {
        var wf: [rows * cols]f32 = undefined;
        var x: [cols]f32 = undefined;
        for (&x) |*v| v.* = rnd.floatNorm(f32);

        // bf16
        var wb: [rows * cols]u16 = undefined;
        for (&wb, &wf) |*b, *f| {
            b.* = safetensors.f32ToBf16(rnd.floatNorm(f32));
            f.* = safetensors.bf16ToF32(b.*);
        }
        // byte offset 1 forces an unaligned payload, like a real safetensors file can have
        var raw: [rows * cols * 2 + 1]u8 = undefined;
        @memcpy(raw[1..], std.mem.sliceAsBytes(&wb));
        const m: Mat = .{ .enc = .bf16, .rows = rows, .cols = cols, .data = raw[1..] };
        var y: [rows]f32 = undefined;
        matvec(m, &x, &y);
        for (0..rows) |r| {
            var ref: f64 = 0;
            for (0..cols) |c| ref += @as(f64, wf[r * cols + c]) * x[c];
            try std.testing.expectApproxEqAbs(@as(f32, @floatCast(ref)), y[r], 1e-4);
        }

        // f16
        var wh: [rows * cols]f16 = undefined;
        for (&wh, &wf) |*h, *f| {
            h.* = @floatCast(rnd.floatNorm(f32));
            f.* = h.*;
        }
        const mh: Mat = .{ .enc = .f16, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(&wh) };
        matvec(mh, &x, &y);
        for (0..rows) |r| {
            var ref: f64 = 0;
            for (0..cols) |c| ref += @as(f64, wf[r * cols + c]) * x[c];
            try std.testing.expectApproxEqAbs(@as(f32, @floatCast(ref)), y[r], 1e-4);
        }

        // f32
        const mf: Mat = .{ .enc = .f32, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(&wf) };
        matvec(mf, &x, &y);
        for (0..rows) |r| {
            var ref: f64 = 0;
            for (0..cols) |c| ref += @as(f64, wf[r * cols + c]) * x[c];
            try std.testing.expectApproxEqAbs(@as(f32, @floatCast(ref)), y[r], 1e-4);
        }
    }
}

test "q8r64 rows decode and dot as int8 times the f16 scale of each 64" {
    var prng = std.Random.DefaultPrng.init(0x98);
    const rnd = prng.random();
    const rows = 3;
    const cols = 192;
    const rb = comptime q8RowBytes(cols);
    var raw: [rows * rb]u8 = @splat(0);
    var want: [rows * cols]f32 = undefined;
    for (0..rows) |r| for (0..cols / 64) |g| {
        const sc: f16 = @floatCast(rnd.float(f32) * 0.1);
        std.mem.writeInt(u16, raw[r * rb + cols + 2 * g ..][0..2], @bitCast(sc), .little);
        for (0..64) |i| {
            const q = rnd.intRangeAtMost(i8, -127, 127);
            raw[r * rb + g * 64 + i] = @bitCast(q);
            want[r * cols + g * 64 + i] = @as(f32, @floatFromInt(q)) * @as(f32, sc);
        }
    };
    const m: Mat = .{ .enc = .q8r64, .rows = rows, .cols = cols, .data = &raw };
    var row_f: [cols]f32 = undefined;
    m.rowsView(1, 2).row(1, &row_f);
    try std.testing.expectEqualSlices(f32, want[2 * cols ..][0..cols], &row_f);
    var x: [cols]f32 = undefined;
    for (&x) |*v| v.* = rnd.floatNorm(f32);
    var y: [rows]f32 = undefined;
    matvec(m, &x, &y);
    for (0..rows) |r| {
        var ref: f64 = 0;
        for (0..cols) |c| ref += @as(f64, want[r * cols + c]) * x[c];
        try std.testing.expectApproxEqAbs(@as(f32, @floatCast(ref)), y[r], 1e-4);
    }
}
