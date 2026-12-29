const std = @import("std");
const mat = @import("../../../engine/hardware/cpu/mat.zig");
const Pool = @import("../../../engine/hardware/cpu/pool.zig").Pool;

pub fn main(init: std.process.Init) !void {
    const rows = 248320;
    const cols = 2048;
    const allowed = 127754;
    const io = init.io;
    const alloc = init.arena.allocator();
    const threads = @max(1, (std.Thread.getCpuCount() catch 2) / 2);
    const pool = try Pool.create(init.gpa, io, threads);
    defer pool.destroy();

    var prng = std.Random.DefaultPrng.init(0xA5C11);
    const random = prng.random();
    const weights = try alloc.alloc(u16, rows * cols);
    random.bytes(std.mem.sliceAsBytes(weights));
    // Keep the random sign and fraction. Use finite values with magnitudes in [0.5, 1).
    for (weights) |*w| w.* = (w.* & 0x807f) | 0x3f00;
    var input: [cols]f32 = undefined;
    for (&input) |*v| v.* = random.floatNorm(f32);

    const ids = try alloc.alloc(u32, allowed);
    var selected: usize = 0;
    for (0..rows) |row| {
        if (random.uintLessThan(usize, rows - row) < allowed - selected) {
            ids[selected] = @intCast(row);
            selected += 1;
        }
    }
    const full = try alloc.alloc(f32, rows);
    const compact = try alloc.alloc(f32, allowed);
    const head: mat.Mat = .{ .enc = .bf16, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(weights) };

    pool.matvec(head, &input, full);
    pool.matvecGather(head, &input, ids, compact);
    for (ids, compact) |row, value| {
        if (@as(u32, @bitCast(full[row])) != @as(u32, @bitCast(value))) return error.LogitMismatch;
    }

    var full_ns: [7]i96 = undefined;
    var gather_ns: [7]i96 = undefined;
    for (&full_ns, &gather_ns, 0..) |*f, *g, i| {
        // Alternate the order to reduce bias from which kernel ran last.
        if (i % 2 == 0) {
            f.* = timeFull(io, pool, head, &input, full);
            g.* = timeGather(io, pool, head, &input, ids, compact);
        } else {
            g.* = timeGather(io, pool, head, &input, ids, compact);
            f.* = timeFull(io, pool, head, &input, full);
        }
    }
    std.mem.sort(i96, &full_ns, {}, std.sort.asc(i96));
    std.mem.sort(i96, &gather_ns, {}, std.sort.asc(i96));
    const full_ms = @as(f64, @floatFromInt(full_ns[3])) / 1e6;
    const gather_ms = @as(f64, @floatFromInt(gather_ns[3])) / 1e6;
    std.debug.print("BF16 {d}x{d}, {d} threads, {d} selected rows: full {d:.2} ms, restricted {d:.2} ms, {d:.2}x speedup\n", .{
        rows, cols, threads, allowed, full_ms, gather_ms, full_ms / gather_ms,
    });
}

fn timeFull(io: std.Io, pool: *Pool, head: mat.Mat, input: []const f32, full: []f32) i96 {
    const start = std.Io.Timestamp.now(io, .awake);
    pool.matvec(head, input, full);
    return start.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds;
}

fn timeGather(io: std.Io, pool: *Pool, head: mat.Mat, input: []const f32, ids: []const u32, compact: []f32) i96 {
    const start = std.Io.Timestamp.now(io, .awake);
    pool.matvecGather(head, input, ids, compact);
    return start.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds;
}

test "bench-lm-head restricted rows reproduce the full projection, bit exact, any order" {
    const t = std.testing;
    const gpa = t.allocator;
    const io = t.io;
    const bf = @import("../../../model_files/packages/safetensors.zig");
    const rows = 37;
    const cols = 24;
    const w = try gpa.alloc(u16, rows * cols);
    defer gpa.free(w);
    const x = try gpa.alloc(f32, cols);
    defer gpa.free(x);
    var prng = std.Random.DefaultPrng.init(0xA5C11);
    const r = prng.random();
    for (w) |*v| v.* = bf.f32ToBf16(r.floatNorm(f32));
    for (x) |*v| v.* = r.floatNorm(f32);
    const head: mat.Mat = .{ .enc = .bf16, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(w) };
    const full = try gpa.alloc(f32, rows);
    defer gpa.free(full);
    mat.matvec(head, x, full);
    // Every row, in reverse, a duplicate, and the empty selection the main never runs
    // (allowed == rows sampled without replacement): each compact row must still be the
    // full row's bits, in the order the ids were given.
    const pool = try Pool.create(gpa, io, 3);
    defer pool.destroy();
    const cases = [_][]const u32{ &.{}, &.{ 0, 36 }, &.{ 36, 0, 36, 17, 17 } };
    for (cases) |ids| {
        const compact = try gpa.alloc(f32, ids.len);
        defer gpa.free(compact);
        pool.matvecGather(head, x, ids, compact);
        for (ids, compact) |row, value|
            try t.expectEqual(@as(u32, @bitCast(full[row])), @as(u32, @bitCast(value)));
        // single-threaded: the same bits again (no order dependence in the gather)
        mat.matvecGather(head, x, ids, compact);
        for (ids, compact) |row, value|
            try t.expectEqual(@as(u32, @bitCast(full[row])), @as(u32, @bitCast(value)));
    }
    // All rows through the pool equal the serial full projection.
    var all: [rows]u32 = undefined;
    for (&all, 0..) |*id, i| id.* = @intCast(i);
    const got = try gpa.alloc(f32, rows);
    defer gpa.free(got);
    pool.matvecGather(head, x, &all, got);
    try t.expectEqualSlices(f32, full, got);
}
