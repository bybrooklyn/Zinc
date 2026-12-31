//! A QR code in byte mode, error correction level M, versions 1 to 10, and the same code
//! drawn in a terminal with half-block characters. No dependencies beyond std.
//!
//! `encode` picks the smallest version that fits and fails with `error.TooLong` past
//! version 10. The caller owns the returned square and frees it with `freeSquare`.
const std = @import("std");

/// A square of modules, row by row from the top: true is a dark module.
pub const Square = [][]bool;

const total_codewords = [_]usize{ 26, 44, 70, 100, 134, 172, 196, 242, 292, 346 };
const ec_per_block_m = [_]usize{ 10, 16, 26, 18, 24, 16, 18, 22, 22, 26 };
const num_blocks_m = [_]usize{ 1, 1, 1, 2, 2, 4, 4, 4, 5, 5 };
const remainder_bits = [_]usize{ 0, 7, 7, 7, 7, 7, 0, 0, 0, 0 };

const Spec = struct {
    version: usize,
    total: usize,
    ec_per_block: usize,
    num_blocks: usize,
    data_codewords: usize,
    count_bits: usize,
    size: usize,
    remainder_bits: usize,
};

fn specFor(version: usize) Spec {
    const i = version - 1;
    const total = total_codewords[i];
    const ec = ec_per_block_m[i];
    const blocks = num_blocks_m[i];
    return .{
        .version = version,
        .total = total,
        .ec_per_block = ec,
        .num_blocks = blocks,
        .data_codewords = total - ec * blocks,
        .count_bits = if (version < 10) 8 else 16,
        .size = 17 + 4 * version,
        .remainder_bits = remainder_bits[i],
    };
}

fn alignmentCenters(version: usize) []const usize {
    return switch (version) {
        1 => &.{},
        2 => &.{ 6, 18 },
        3 => &.{ 6, 22 },
        4 => &.{ 6, 26 },
        5 => &.{ 6, 30 },
        6 => &.{ 6, 34 },
        7 => &.{ 6, 22, 38 },
        8 => &.{ 6, 24, 42 },
        9 => &.{ 6, 26, 46 },
        10 => &.{ 6, 28, 50 },
        else => unreachable,
    };
}

/// GF(256) with primitive polynomial 0x11D and generator element 2.
const Gf = struct {
    exp: [512]u8,
    log: [256]u8,

    fn init() Gf {
        var gf: Gf = undefined;
        var x: u32 = 1;
        for (0..255) |i| {
            const v: u8 = @truncate(x);
            gf.exp[i] = v;
            gf.log[v] = @intCast(i);
            x <<= 1;
            if ((x & 0x100) != 0) x ^= 0x11D;
        }
        for (255..512) |i| gf.exp[i] = gf.exp[i - 255];
        return gf;
    }

    fn mul(self: *const Gf, a: u8, b: u8) u8 {
        if (a == 0 or b == 0) return 0;
        return self.exp[@as(usize, self.log[a]) + @as(usize, self.log[b])];
    }
};

/// The generator polynomial (x-a^0)(x-a^1)...(x-a^(n-1)) as all but its leading
/// coefficient, highest degree first.
fn rsDivisor(gf: *const Gf, degree: usize, out: []u8) void {
    std.debug.assert(out.len == degree);
    std.debug.assert(degree < 64);
    var poly: [64]u8 = undefined;
    var len: usize = 1;
    poly[0] = 1;
    var root: u8 = 1;
    for (0..degree) |_| {
        poly[len] = gf.mul(poly[len - 1], root);
        var j = len - 1;
        while (j >= 1) : (j -= 1) {
            poly[j] ^= gf.mul(poly[j - 1], root);
        }
        len += 1;
        root = gf.mul(root, 2);
    }
    @memcpy(out, poly[1..len]);
}

fn rsRemainder(gf: *const Gf, data: []const u8, divisor: []const u8, out: []u8) void {
    std.debug.assert(out.len == divisor.len and out.len > 0);
    @memset(out, 0);
    for (data) |byte| {
        const factor = byte ^ out[0];
        for (0..out.len - 1) |j| out[j] = out[j + 1];
        out[out.len - 1] = 0;
        if (factor == 0) continue;
        for (divisor, 0..) |coef, j| out[j] ^= gf.mul(coef, factor);
    }
}

const BitWriter = struct {
    buf: []u8,
    bitPos: usize = 0,

    fn put(self: *BitWriter, value: u32, count: usize) void {
        var i = count;
        while (i > 0) : (i -= 1) {
            const shift: u5 = @intCast(i - 1);
            if (((value >> shift) & 1) != 0) {
                const bit_shift: u3 = @intCast(7 - (self.bitPos % 8));
                self.buf[self.bitPos / 8] |= @as(u8, 1) << bit_shift;
            }
            self.bitPos += 1;
        }
    }
};

/// Mode 0100, the character count (8 bits in versions 1-9, 16 in version 10), the bytes,
/// a terminator of up to 4 zero bits, padding to a byte, then EC 11 EC 11 pads.
fn buildDataCodewords(text: []const u8, spec: Spec, out: []u8) void {
    std.debug.assert(out.len == spec.data_codewords);
    @memset(out, 0);
    var writer: BitWriter = .{ .buf = out };
    writer.put(0b0100, 4);
    const len32: u32 = @intCast(text.len);
    writer.put(len32, spec.count_bits);
    for (text) |byte| writer.put(byte, 8);
    const left = out.len * 8 - writer.bitPos;
    writer.put(0, @min(4, left));
    while (writer.bitPos % 8 != 0) writer.put(0, 1);
    var high = false;
    while (writer.bitPos < out.len * 8) {
        const pad: u32 = if (high) 0x11 else 0xEC;
        writer.put(pad, 8);
        high = !high;
    }
    std.debug.assert(writer.bitPos == out.len * 8);
}

/// Data split into blocks (the shorter blocks first), each with its own Reed-Solomon
/// remainder, then data bytes interleaved across the blocks and error bytes likewise.
fn buildFinalStream(gf: *const Gf, text: []const u8, spec: Spec, out: []u8) void {
    std.debug.assert(out.len == spec.total);
    std.debug.assert(spec.data_codewords <= 216);
    std.debug.assert(spec.num_blocks <= 10 and spec.ec_per_block <= 26);
    var data_store: [216]u8 = undefined;
    const data = data_store[0..spec.data_codewords];
    buildDataCodewords(text, spec, data);

    const short_len = data.len / spec.num_blocks;
    const num_long = data.len % spec.num_blocks;
    var offsets: [10]usize = undefined;
    var block_lens: [10]usize = undefined;
    var start: usize = 0;
    for (0..spec.num_blocks) |b| {
        const len = short_len + if (num_long > 0 and b >= spec.num_blocks - num_long) @as(usize, 1) else 0;
        offsets[b] = start;
        block_lens[b] = len;
        start += len;
    }
    std.debug.assert(start == data.len);

    var divisor_store: [26]u8 = undefined;
    const divisor = divisor_store[0..spec.ec_per_block];
    rsDivisor(gf, spec.ec_per_block, divisor);
    var ec_store: [10][26]u8 = undefined;
    for (0..spec.num_blocks) |b| {
        rsRemainder(gf, data[offsets[b]..][0..block_lens[b]], divisor, ec_store[b][0..spec.ec_per_block]);
    }

    var idx: usize = 0;
    const longest = short_len + @intFromBool(num_long > 0);
    for (0..longest) |i| {
        for (0..spec.num_blocks) |b| {
            if (i >= block_lens[b]) continue;
            out[idx] = data[offsets[b] + i];
            idx += 1;
        }
    }
    for (0..spec.ec_per_block) |i| {
        for (0..spec.num_blocks) |b| {
            out[idx] = ec_store[b][i];
            idx += 1;
        }
    }
    std.debug.assert(idx == out.len);
}

fn bitAt(bits: u32, i: usize) bool {
    const shift: u5 = @intCast(i);
    return ((bits >> shift) & 1) != 0;
}

/// BCH(15,5) with generator 0x537, masked with 0x5412. Level M has indicator bits 00.
fn formatBits(mask: usize) u32 {
    const data: u32 = @intCast(mask);
    var rem = data << 10;
    const generator: u32 = 0x537;
    for (0..5) |k| {
        const bit: u5 = @intCast(14 - k);
        if (((rem >> bit) & 1) != 0) {
            const shift: u5 = @intCast(14 - k - 10);
            rem ^= generator << shift;
        }
    }
    return ((data << 10) | rem) ^ 0x5412;
}

/// BCH(18,6) with generator 0x1F25, no mask.
fn versionBits(version: usize) u32 {
    const data: u32 = @intCast(version);
    var rem = data << 12;
    const generator: u32 = 0x1F25;
    for (0..6) |k| {
        const bit: u5 = @intCast(17 - k);
        if (((rem >> bit) & 1) != 0) {
            const shift: u5 = @intCast(17 - k - 12);
            rem ^= generator << shift;
        }
    }
    return (data << 12) | rem;
}

fn putModule(modules: []bool, function_modules: []bool, size: usize, x: usize, y: usize, dark: bool) void {
    const at = y * size + x;
    modules[at] = dark;
    function_modules[at] = true;
}

fn putModuleSigned(modules: []bool, function_modules: []bool, size: usize, x: i32, y: i32, dark: bool) void {
    if (x < 0 or y < 0) return;
    const ux: usize = @intCast(x);
    const uy: usize = @intCast(y);
    if (ux >= size or uy >= size) return;
    putModule(modules, function_modules, size, ux, uy, dark);
}

fn markFunction(function_modules: []bool, size: usize, x: usize, y: usize) void {
    function_modules[y * size + x] = true;
}

fn finderPattern(modules: []bool, function_modules: []bool, size: usize, center_x: usize, center_y: usize) void {
    const cx: i32 = @intCast(center_x);
    const cy: i32 = @intCast(center_y);
    var dy: i32 = -4;
    while (dy <= 4) : (dy += 1) {
        var dx: i32 = -4;
        while (dx <= 4) : (dx += 1) {
            const dist = @max(@abs(dx), @abs(dy));
            // Dark to the centre and on the rim, light between, light separator outside.
            putModuleSigned(modules, function_modules, size, cx + dx, cy + dy, dist != 2 and dist != 4);
        }
    }
}

fn alignmentPattern(modules: []bool, function_modules: []bool, size: usize, center_x: usize, center_y: usize) void {
    const cx: i32 = @intCast(center_x);
    const cy: i32 = @intCast(center_y);
    var dy: i32 = -2;
    while (dy <= 2) : (dy += 1) {
        var dx: i32 = -2;
        while (dx <= 2) : (dx += 1) {
            const dist = @max(@abs(dx), @abs(dy));
            putModuleSigned(modules, function_modules, size, cx + dx, cy + dy, dist != 1);
        }
    }
}

fn drawFormatInfo(modules: []bool, function_modules: []bool, size: usize, mask: usize) void {
    const bits = formatBits(mask);
    for (0..6) |i| putModule(modules, function_modules, size, 8, i, bitAt(bits, i));
    putModule(modules, function_modules, size, 8, 7, bitAt(bits, 6));
    putModule(modules, function_modules, size, 8, 8, bitAt(bits, 7));
    putModule(modules, function_modules, size, 9, 8, bitAt(bits, 8));
    for (9..15) |i| putModule(modules, function_modules, size, 14 - i, 8, bitAt(bits, i));
    for (0..8) |i| putModule(modules, function_modules, size, size - 1 - i, 8, bitAt(bits, i));
    for (8..15) |i| putModule(modules, function_modules, size, 8, size - 15 + i, bitAt(bits, i));
    putModule(modules, function_modules, size, 8, size - 8, true); // the dark module
}

fn drawVersionInfo(modules: []bool, function_modules: []bool, spec: Spec) void {
    const bits = versionBits(spec.version);
    const size = spec.size;
    for (0..18) |i| {
        const dark = bitAt(bits, i);
        putModule(modules, function_modules, size, size - 11 + i % 3, i / 3, dark);
        putModule(modules, function_modules, size, i / 3, size - 11 + i % 3, dark);
    }
}

/// Everything that does not depend on the mask: timing, finders with separators,
/// alignment patterns, and the reserved (dark module included) or drawn format and
/// version areas.
fn buildBase(modules: []bool, function_modules: []bool, spec: Spec) void {
    const size = spec.size;
    @memset(modules, false);
    @memset(function_modules, false);
    for (0..size) |i| {
        putModule(modules, function_modules, size, i, 6, i % 2 == 0);
        putModule(modules, function_modules, size, 6, i, i % 2 == 0);
    }
    finderPattern(modules, function_modules, size, 3, 3);
    finderPattern(modules, function_modules, size, size - 4, 3);
    finderPattern(modules, function_modules, size, 3, size - 4);

    const centers = alignmentCenters(spec.version);
    if (centers.len > 0) {
        const first = centers[0];
        const last = centers[centers.len - 1];
        for (centers) |cx| {
            for (centers) |cy| {
                const corner = (cx == first and cy == first) or (cx == first and cy == last) or (cx == last and cy == first);
                if (!corner) alignmentPattern(modules, function_modules, size, cx, cy);
            }
        }
    }

    for (0..6) |i| markFunction(function_modules, size, 8, i);
    markFunction(function_modules, size, 8, 7);
    markFunction(function_modules, size, 8, 8);
    markFunction(function_modules, size, 9, 8);
    for (9..15) |i| markFunction(function_modules, size, 14 - i, 8);
    for (0..8) |i| markFunction(function_modules, size, size - 1 - i, 8);
    for (8..15) |i| markFunction(function_modules, size, 8, size - 15 + i);
    putModule(modules, function_modules, size, 8, size - 8, true); // the dark module

    if (spec.version >= 7) drawVersionInfo(modules, function_modules, spec);
}

fn maskFlips(mask: usize, x: usize, y: usize) bool {
    return switch (mask) {
        0 => (y + x) % 2 == 0,
        1 => y % 2 == 0,
        2 => x % 3 == 0,
        3 => (y + x) % 3 == 0,
        4 => (y / 2 + x / 3) % 2 == 0,
        5 => (y * x) % 2 + (y * x) % 3 == 0,
        6 => ((y * x) % 2 + (y * x) % 3) % 2 == 0,
        7 => ((y + x) % 2 + (y * x) % 3) % 2 == 0,
        else => unreachable,
    };
}

/// The zigzag from the bottom right, in column pairs going up then down, column 6
/// (the vertical timing pattern) skipped. Bits past the stream are the remainder bits.
fn placeData(modules: []bool, function_modules: []bool, size: usize, stream: []const u8, mask: usize, expected_bits: usize) void {
    var bit_index: usize = 0;
    var right: isize = @intCast(size - 1);
    while (right >= 1) : (right -= 2) {
        if (right == 6) right = 5;
        const upward = ((right + 1) & 2) == 0;
        for (0..size) |vert| {
            const y = if (upward) size - 1 - vert else vert;
            for (0..2) |j| {
                const xj: isize = @intCast(j);
                const ux: usize = @intCast(right - xj);
                if (function_modules[y * size + ux]) continue;
                var dark = false;
                if (bit_index < stream.len * 8) {
                    const shift: u3 = @intCast(7 - (bit_index % 8));
                    dark = ((stream[bit_index / 8] >> shift) & 1) != 0;
                }
                if (maskFlips(mask, ux, y)) dark = !dark;
                modules[y * size + ux] = dark;
                bit_index += 1;
            }
        }
    }
    std.debug.assert(bit_index == expected_bits);
}

/// Rules 1 and 3 for one row or column.
fn linePenalty(line: []const bool) usize {
    if (line.len == 0) return 0;
    var score: usize = 0;
    var run_len: usize = 1;
    for (1..line.len) |i| {
        if (line[i] == line[i - 1]) {
            run_len += 1;
        } else {
            if (run_len >= 5) score += 3 + (run_len - 5);
            run_len = 1;
        }
    }
    if (run_len >= 5) score += 3 + (run_len - 5);

    if (line.len >= 7) {
        for (0..line.len - 6) |start| {
            const core = line[start] and !line[start + 1] and line[start + 2] and line[start + 3] and line[start + 4] and !line[start + 5] and line[start + 6];
            if (!core) continue;
            var before: usize = 0;
            var k = start;
            while (k > 0 and !line[k - 1]) : (k -= 1) before += 1;
            var after: usize = 0;
            var m = start + 7;
            while (m < line.len and !line[m]) : (m += 1) after += 1;
            // Past an edge stands the quiet zone, which is light.
            if (start == 0 or before >= 4 or after >= 4 or start + 7 == line.len) score += 40;
        }
    }
    return score;
}

/// The four penalty rules: runs (rule 1), 2x2 blocks (rule 2), finder-like patterns
/// (rule 3) and the dark proportion (rule 4: the bracketing multiples of five percent
/// around the actual one, scored by the nearer of the two against 50%).
fn penaltyScore(modules: []const bool, size: usize) usize {
    var score: usize = 0;
    var line: [57]bool = undefined;
    for (0..size) |y| score += linePenalty(modules[y * size ..][0..size]);
    for (0..size) |x| {
        for (0..size) |y| line[y] = modules[y * size + x];
        score += linePenalty(line[0..size]);
    }
    for (0..size - 1) |y| {
        for (0..size - 1) |x| {
            const a = modules[y * size + x];
            if (a == modules[y * size + x + 1] and a == modules[(y + 1) * size + x] and a == modules[(y + 1) * size + x + 1]) score += 3;
        }
    }
    var dark: usize = 0;
    for (modules) |m| if (m) {
        dark += 1;
    };
    const total: usize = size * size;
    const diff = if (100 * dark >= 50 * total) 100 * dark - 50 * total else 50 * total - 100 * dark;
    score += (diff / (5 * total)) * 10;
    return score;
}

pub fn freeSquare(gpa: std.mem.Allocator, square: Square) void {
    for (square) |row| gpa.free(row);
    gpa.free(square);
}

/// The smallest version (1 to 10, level M, byte mode) that fits `text`:
/// `error.TooLong` if none does.
pub fn encode(gpa: std.mem.Allocator, text: []const u8) !Square {
    var version: usize = 0;
    for (1..11) |v| {
        const sp = specFor(v);
        const capacity = (sp.data_codewords * 8 - 4 - sp.count_bits) / 8;
        if (text.len <= capacity) {
            version = v;
            break;
        }
    }
    if (version == 0) return error.TooLong;
    const spec = specFor(version);

    const gf = Gf.init();
    var stream_store: [346]u8 = undefined;
    const stream = stream_store[0..spec.total];
    buildFinalStream(&gf, text, spec, stream);

    const size = spec.size;
    const base = try gpa.alloc(bool, size * size);
    defer gpa.free(base);
    const function_modules = try gpa.alloc(bool, size * size);
    defer gpa.free(function_modules);
    const work = try gpa.alloc(bool, size * size);
    defer gpa.free(work);
    const best = try gpa.alloc(bool, size * size);
    defer gpa.free(best);
    buildBase(base, function_modules, spec);
    @memcpy(best, base);

    var best_score: usize = std.math.maxInt(usize);
    for (0..8) |mask| {
        @memcpy(work, base);
        placeData(work, function_modules, size, stream, mask, spec.total * 8 + spec.remainder_bits);
        drawFormatInfo(work, function_modules, size, mask);
        const score = penaltyScore(work, size);
        if (score < best_score) {
            best_score = score;
            @memcpy(best, work);
        }
    }

    const square = gpa.alloc([]bool, size) catch return error.OutOfMemory;
    var filled: usize = 0;
    while (filled < size) : (filled += 1) {
        square[filled] = gpa.alloc(bool, size) catch {
            for (square[0..filled]) |row| gpa.free(row);
            gpa.free(square);
            return error.OutOfMemory;
        };
        @memcpy(square[filled], best[filled * size ..][0..size]);
    }
    return square;
}

fn extendedModule(square: []const []bool, width: usize, height: usize, x: usize, y: usize) bool {
    if (x < 4 or y < 4 or x >= width + 4 or y >= height + 4) return false;
    const row = square[y - 4];
    if (x - 4 >= row.len) return false;
    return row[x - 4];
}

/// `square` with a 4-module quiet zone, two rows to a line as half blocks. Black on
/// white is set at the start of every line and reset at its end, so the code scans the
/// same on a dark terminal and a light one.
pub fn draw(writer: *std.Io.Writer, square: []const []bool) !void {
    const height = square.len;
    const width = if (height == 0) 0 else square[0].len;
    var y: usize = 0;
    while (y < height + 8) : (y += 2) {
        try writer.writeAll("\x1b[30m\x1b[47m");
        for (0..width + 8) |x| {
            const top = extendedModule(square, width, height, x, y);
            const bottom = extendedModule(square, width, height, x, y + 1);
            const cell: []const u8 = if (top and bottom) "\u{2588}" else if (top) "\u{2580}" else if (bottom) "\u{2584}" else " ";
            try writer.writeAll(cell);
        }
        try writer.writeAll("\x1b[0m\n");
    }
    try writer.flush();
}

fn polyEval(gf: *const Gf, coeffs: []const u8, x: u8) u8 {
    var r: u8 = 0;
    for (coeffs) |c| r = gf.mul(r, x) ^ c;
    return r;
}

test "reed-solomon: gf arithmetic and a divisor of degree 2" {
    const gf = Gf.init();
    try std.testing.expectEqual(@as(u8, 29), gf.mul(128, 2)); // a^8, past the end of a byte
    try std.testing.expectEqual(@as(u8, 0), gf.mul(0, 123));
    try std.testing.expectEqual(@as(u8, 200), gf.mul(1, 200));

    // (x-1)(x-a) = x^2 + 3x + 2 over GF(256).
    var divisor: [2]u8 = undefined;
    rsDivisor(&gf, 2, &divisor);
    const want_divisor = [_]u8{ 3, 2 };
    try std.testing.expectEqualSlices(u8, &want_divisor, &divisor);

    var ecc: [2]u8 = undefined;
    rsRemainder(&gf, &.{1}, &divisor, &ecc);
    const want1 = [_]u8{ 3, 2 };
    try std.testing.expectEqualSlices(u8, &want1, &ecc);
    rsRemainder(&gf, &.{128}, &divisor, &ecc);
    const want128 = [_]u8{ 157, 29 }; // 3*128 and 2*128 in the field
    try std.testing.expectEqualSlices(u8, &want128, &ecc);
}

test "reed-solomon: HELLO WORLD at 1-M" {
    const gf = Gf.init();
    const spec = specFor(1);
    try std.testing.expectEqual(@as(usize, 26), spec.total);
    try std.testing.expectEqual(@as(usize, 16), spec.data_codewords);
    try std.testing.expectEqual(@as(usize, 10), spec.ec_per_block);

    // The known data codewords: mode and count, the eleven bytes, the terminator
    // bringing the stream to 13 bytes, then EC 11 EC pads to 16.
    var data: [16]u8 = undefined;
    buildDataCodewords("HELLO WORLD", spec, &data);
    const want = [_]u8{ 0x40, 0xB4, 0x84, 0x54, 0xC4, 0xC4, 0xF2, 0x05, 0x74, 0xF5, 0x24, 0xC4, 0x40, 0xEC, 0x11, 0xEC };
    try std.testing.expectEqualSlices(u8, &want, &data);

    // The error bytes are the determined remainder: the 26-byte codeword polynomial
    // vanishes at a^0 to a^9, the ten roots of its generator, which leaves no other
    // ten error bytes possible.
    var divisor: [10]u8 = undefined;
    rsDivisor(&gf, 10, &divisor);
    var ecc: [10]u8 = undefined;
    rsRemainder(&gf, &data, &divisor, &ecc);
    var codeword: [26]u8 = undefined;
    @memcpy(codeword[0..16], &data);
    @memcpy(codeword[16..26], &ecc);
    var root: u8 = 1;
    for (0..10) |_| {
        try std.testing.expectEqual(@as(u8, 0), polyEval(&gf, &codeword, root));
        root = gf.mul(root, 2);
    }
}

test "format bits: level M, masks 0 to 7" {
    const want = [_]u32{ 0x5412, 0x5125, 0x5E7C, 0x5B4B, 0x45F9, 0x40CE, 0x4F97, 0x4AA0 };
    for (want, 0..) |bits, mask| try std.testing.expectEqual(bits, formatBits(mask));
}

test "version bits: versions 7 to 10" {
    const versions = [_]usize{ 7, 8, 9, 10 };
    const want = [_]u32{ 0x07C94, 0x085BC, 0x09A99, 0x0A4D3 };
    for (versions, want) |v, bits| try std.testing.expectEqual(bits, versionBits(v));
}

test "encode: smallest version by byte capacity, and too long past 10-M" {
    const gpa = std.testing.allocator;
    // Byte capacities at level M, versions 1 to 10.
    const capacities = [_]usize{ 14, 26, 42, 62, 84, 106, 122, 152, 180, 213 };
    for (capacities, 0..) |cap, i| {
        const text = try gpa.alloc(u8, cap);
        defer gpa.free(text);
        @memset(text, 'A');
        const square = try encode(gpa, text);
        defer freeSquare(gpa, square);
        try std.testing.expectEqual(@as(usize, 21 + 4 * i), square.len);
        for (square) |row| try std.testing.expectEqual(square.len, row.len);
    }

    const long = try gpa.alloc(u8, 214);
    defer gpa.free(long);
    @memset(long, 'A');
    try std.testing.expectError(error.TooLong, encode(gpa, long));
}

test "encode: HELLO WORLD is a 21x21 square" {
    const gpa = std.testing.allocator;
    const square = try encode(gpa, "HELLO WORLD");
    defer freeSquare(gpa, square);
    try std.testing.expectEqual(@as(usize, 21), square.len);
    for (square) |row| try std.testing.expectEqual(@as(usize, 21), row.len);
    // The finder patterns stand in three corners.
    try std.testing.expect(square[0][0] and square[0][20] and square[20][0]);
}

test "draw: half blocks, quiet zone, black on white reset at each line end" {
    const gpa = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    var row0 = [_]bool{ true, false };
    var row1 = [_]bool{ false, true };
    const square = [_][]bool{ row0[0..], row1[0..] };
    try draw(&out.writer, &square);
    const got = out.written();
    try std.testing.expectStringStartsWith(got, "\x1b[30m\x1b[47m");
    // 2 + 8 quiet rows, two to a line.
    try std.testing.expectEqual(@as(usize, 5), std.mem.count(u8, got, "\n"));
    try std.testing.expectEqual(@as(usize, 5), std.mem.count(u8, got, "\x1b[0m\n"));
    try std.testing.expect(std.mem.indexOf(u8, got, "\u{2580}") != null); // dark over light
    try std.testing.expect(std.mem.indexOf(u8, got, "\u{2584}") != null); // light over dark

    const hello = try encode(gpa, "HELLO WORLD");
    defer freeSquare(gpa, hello);
    out.clearRetainingCapacity();
    try draw(&out.writer, hello);
    // 21 + 8 rows, the odd last row paired with a light one below.
    try std.testing.expectEqual(@as(usize, 15), std.mem.count(u8, out.written(), "\n"));
    try std.testing.expectEqual(@as(usize, 15), std.mem.count(u8, out.written(), "\x1b[0m\n"));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\u{2588}") != null);
}

test "otpauth: the module grid, dumped only under ZINC_QR_DUMP" {
    const gpa = std.testing.allocator;
    const square = try encode(gpa, "otpauth://totp/Zinc:test?secret=JBSWY3DPEHPK3PXP&issuer=Zinc");
    defer freeSquare(gpa, square);
    // 60 bytes: past 3-M (42), inside 4-M (62).
    try std.testing.expectEqual(@as(usize, 33), square.len);
    if (std.c.getenv("ZINC_QR_DUMP") == null) return;
    for (square) |row| {
        for (row) |cell| std.debug.print("{d}", .{@intFromBool(cell)});
        std.debug.print("\n", .{});
    }
}
