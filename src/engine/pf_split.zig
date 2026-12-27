//! ZINC_METAL_PFSPLIT=1 (off): while a Mac's processor reads a prompt, the GPU takes the first rows of each
//! large int8 trunk matrix (mm_q8q8m) and the processor the rest, at the same time, into the same output.
//! The GPU's share follows who had to wait. The weights are the GPU's decode copy; new here are the
//! tokens' and the GPU's outputs' buffers, 64 MB at most, freed when the prompt ends.
const std = @import("std");
const hal = @import("../gpu/hal.zig");
const debug_env = @import("debug_env");
const Gpu = @import("gpu.zig").Gpu;
const Mat = @import("mat.zig").Mat;

/// Tests set it (and `gpu` through begin).
pub var forced: ?bool = null;
var gpu: ?*Gpu = null;
var owner: std.Thread.Id = undefined;
var x_dev: Buf = .{};
var y_dev: Buf = .{};
var share: usize = 50; // % of a matrix's rows that the GPU takes
var sent_at: u64 = 0;
pub var sends: usize = 0;

const Buf = struct {
    dev: hal.DevPtr = undefined,
    len: usize = 0,

    fn room(b: *Buf, g: *Gpu, n: usize) !void {
        if (n <= b.len) return;
        b.free(g);
        b.dev = try g.allocF32(n);
        b.len = n;
    }
    fn free(b: *Buf, g: *Gpu) void {
        if (b.len > 0) g.freeDev(b.dev);
        b.len = 0;
    }
};

/// A prompt the processor reads begins, on this thread.
pub fn begin(g: *Gpu) void {
    if (comptime !hal.metal) return;
    if (!(forced orelse debug_env.metalPfsplit())) return;
    gpu = g;
    owner = std.Thread.getCurrentId();
    hal.Backend.atWork(true);
}

pub fn end() void {
    if (comptime !hal.metal) return;
    const g = gpu orelse return;
    gpu = null;
    x_dev.free(g);
    y_dev.free(g);
    hal.Backend.atWork(false);
}

/// Sends the GPU its rows of m x (n tokens). The number sent: 0, the processor does all.
pub fn send(m: Mat, n: usize, x: []const f32) usize {
    if (comptime !hal.metal) return 0;
    const g = gpu orelse return 0;
    if (std.Thread.getCurrentId() != owner or n < 64 or m.rows < 256 or m.rows * m.cols * n < 1 << 28) return 0;
    const rows = std.mem.alignBackward(usize, m.rows * share / 100, 64);
    if (rows == 0) return 0;
    const took = sendRows(g, m, n, x, rows) catch false;
    if (!took) return 0;
    sends += 1;
    return rows;
}

fn sendRows(g: *Gpu, m: Mat, n: usize, x: []const f32, rows: usize) !bool {
    try x_dev.room(g, n * m.cols);
    try y_dev.room(g, n * rows);
    try g.put(x_dev.dev, x);
    if (!try g.mmFirstRows(m, rows, n, x_dev.dev, y_dev.dev)) return false;
    hal.Backend.flushStream(g.stream);
    sent_at = Gpu.now();
    return true;
}

/// The processor's rows are done: the GPU's, into y ([n][total]). An error leaves them to the caller.
pub fn take(y: []f32, total: usize, rows: usize, n: usize) !void {
    if (comptime !hal.metal) return;
    const g = gpu.?;
    const mine = Gpu.now();
    try hal.Backend.syncStream(g.stream);
    const waited = Gpu.now() - mine;
    share = next(share, waited, mine - sent_at);
    // the output's rows lie behind one another in the GPU's buffer, apart in y
    for (0..n) |t| try hal.Backend.download(std.mem.sliceAsBytes(y[t * total ..][0..rows]), y_dev.dev + t * rows * 4, g.stream);
}

/// Less for the GPU if the processor waited for it over a sixteenth of its own time, more if hardly at all.
fn next(was: usize, waited: u64, worked: u64) usize {
    if (waited > worked / 16) return @max(20, was - 2);
    if (waited < worked / 64) return @min(80, was + 2);
    return was;
}

/// ZINC_PF_LOGITS=FILE (to compare two runs): the next token's logits after a prompt of 1,000 tokens
/// or more, appended to FILE as f32.
pub var long_read = false;

pub fn keep(logits: []const f32) void {
    if (!long_read) return;
    long_read = false;
    const path = std.c.getenv("ZINC_PF_LOGITS") orelse return;
    const f = std.c.fopen(path, "ab") orelse return;
    defer _ = std.c.fclose(f);
    _ = std.c.fwrite(@ptrCast(logits.ptr), 4, logits.len, f);
}

test "the split's share follows who waits" {
    try std.testing.expectEqual(@as(usize, 48), next(50, 100, 1000));
    try std.testing.expectEqual(@as(usize, 52), next(50, 0, 1000));
    try std.testing.expectEqual(@as(usize, 50), next(50, 40, 1000));
    try std.testing.expectEqual(@as(usize, 20), next(20, 1000, 1000));
    try std.testing.expectEqual(@as(usize, 80), next(80, 0, 1000));
}

test "Metal: a matrix with its first rows on the GPU is within rounding of the processor's" {
    if (comptime !hal.metal) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const trunk8 = @import("trunk8.zig");
    const mat = @import("mat.zig");
    const g = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer g.deinit();
    g.act8 = true; // (Dev.init's)
    const pool = try @import("pool.zig").Pool.create(gpa, std.testing.io, 3);
    defer pool.destroy();
    const rows = 512;
    const cols = 4096;
    const n = 160;
    var prng = std.Random.DefaultPrng.init(3);
    const rnd = prng.random();
    const rb = mat.q8RowBytes(cols);
    const raw = try gpa.alloc(u8, rows * rb);
    defer gpa.free(raw);
    for (0..rows) |r| {
        for (raw[r * rb ..][0..cols]) |*v| v.* = @bitCast(rnd.intRangeAtMost(i8, -127, 127));
        for (0..cols / 64) |k| std.mem.writeInt(u16, raw[r * rb + cols + 2 * k ..][0..2], @bitCast(@as(f16, 0.01)), .little);
    }
    const m: Mat = .{ .enc = .q8r64, .rows = rows, .cols = cols, .data = raw };
    try g.upload(m);
    const x = try gpa.alloc(f32, n * cols);
    defer gpa.free(x);
    for (x) |*v| v.* = rnd.floatNorm(f32);
    const want = try gpa.alloc(f32, n * rows);
    defer gpa.free(want);
    const got = try gpa.alloc(f32, n * rows);
    defer gpa.free(got);
    const plain: trunk8.Kernels = .{ .dot = trunk8.plain };
    const was = trunk8.forced;
    defer trunk8.forced = was;
    if (trunk8.takes(m) == null) trunk8.forced = @as(?*const trunk8.Kernels, &plain);
    try std.testing.expect(trunk8.matmat(pool, m, n, x, want));
    forced = true;
    defer forced = null;
    const before = sends;
    begin(g);
    defer end();
    try std.testing.expect(trunk8.matmat(pool, m, n, x, got));
    try std.testing.expectEqual(before + 1, sends);
    var big: f32 = 0;
    var off: f32 = 0;
    for (want, got) |w, v| {
        big = @max(big, @abs(w));
        off = @max(off, @abs(w - v));
    }
    try std.testing.expect(off < 1e-4 * big);
}
