//! Which ways to feed the same tokens give the same bits (repeat.zig), on the tiny model: what a
//! repeatable run (exact.zig) rests on.
const std = @import("std");
const testing = std.testing;
const Gpu = @import("gpu.zig").Gpu;
const hal = @import("../gpu/hal.zig");
const Mat = @import("mat.zig").Mat;
const offload = @import("offload.zig");
const repeat = @import("repeat.zig");
const Way = repeat.Way;
const Wide = @import("determinism_test.zig").Wide;
const Pool = @import("pool.zig").Pool;

test "repeat: the n-gram layer's two multiplies give a row the same floats alone and beside others" {
    const gpu = Gpu.init(testing.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x91e);
    const rnd = prng.random();
    const cols = 2048;
    const most = 40;
    const x = try a.alloc(f32, most * cols);
    for (x) |*v| v.* = rnd.floatNorm(f32);
    for ([_]bool{ false, true }) |q8| {
        var ms: [2]Mat = undefined;
        for (&ms, [_]usize{ 8192, 2048 }) |*m, rows| { // key, value
            const raw = try a.alloc(u16, rows * cols);
            for (raw) |*v| v.* = @import("../pack/safetensors.zig").f32ToBf16(rnd.floatNorm(f32));
            m.* = .{ .enc = .bf16, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(raw) };
            try (if (q8) gpu.uploadQ8(m.*) else gpu.upload(m.*));
        }
        const one = [_][]f32{ try a.alloc(f32, most * 8192), try a.alloc(f32, most * 2048) };
        const all = [_][]f32{ try a.alloc(f32, most * 8192), try a.alloc(f32, most * 2048) };
        for (0..most) |t| try testing.expect(gpu.matvecs(&ms, x[t * cols ..][0..cols], &.{ one[0][t * 8192 ..][0..8192], one[1][t * 2048 ..][0..2048] }));
        for ([_]usize{ 2, 3, 8, 16, most }) |n| {
            try testing.expect(gpu.matmats(&ms, n, x[0 .. n * cols], &.{ all[0][0 .. n * 8192], all[1][0 .. n * 2048] }));
            for (one, all, ms) |w, g, m| {
                var k: usize = 0;
                for (w[0 .. n * m.rows], g[0 .. n * m.rows]) |p, q| k += @intFromBool(@as(u32, @bitCast(p)) != @as(u32, @bitCast(q)));
                try testing.expectEqual(@as(usize, 0), k);
            }
        }
    }
    try testing.expect(!gpu.failed);
}

test "repeat: a row of a small int8 matrix is the same bits among any number of rows" {
    const gpu = Gpu.init(testing.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x6a7e);
    const rnd = prng.random();
    const cols = 2048;
    const most = 600;
    const x = try a.alloc(f32, most * cols);
    for (x) |*v| v.* = rnd.floatNorm(f32);
    var bad: usize = 0;
    for ([_]usize{ 32, 192, 2048 }) |rows| { // the GDN's gates have 32
        const raw = try a.alloc(u16, rows * cols);
        for (raw) |*v| v.* = @import("../pack/safetensors.zig").f32ToBf16(rnd.floatNorm(f32));
        const m: Mat = .{ .enc = .bf16, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(raw) };
        try gpu.uploadQ8(m);
        const whole = try a.alloc(f32, most * rows);
        const part = try a.alloc(f32, most * rows);
        try testing.expect(gpu.matmats(&.{m}, most, x, &.{whole}));
        // (not one alone: from the host it goes in as floats, where a step's is int8 on the card)
        for ([_]usize{ 2, 7, 16, 17, 40, 64, 100, 256, 480, 512 }) |n| {
            try testing.expect(gpu.matmats(&.{m}, n, x[0 .. n * cols], &.{part[0 .. n * rows]}));
            var k: usize = 0;
            for (whole[0 .. n * rows], part[0 .. n * rows]) |p, q| k += @intFromBool(@as(u32, @bitCast(p)) != @as(u32, @bitCast(q)));
            if (k > 0) std.debug.print("{d} rows, {d} tokens: {d} of {d} floats differ\n", .{ rows, n, k, n * rows });
            bad += k;
        }
    }
    try testing.expectEqual(@as(usize, 0), bad);
    try testing.expect(!gpu.failed);
}

test "repeat: steps, rounds of any size, cut back or not, with a cache or none: the same bits" {
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var w: Wide = undefined;
    try w.init();
    defer w.deinit();
    _ = try offload.upload(gpu, &w.model, .{ .reserve = 0 });
    const pool = try Pool.create(gpa, testing.io, 4);
    defer pool.destroy();
    const n = 32;
    const np = 64;
    const V = w.model.cfg.vocab_size;
    var toks: [np + n + 128]u32 = undefined;
    var prng = std.Random.DefaultPrng.init(0xde7);
    for (&toks) |*v| v.* = prng.random().uintLessThan(u32, 320);
    var bad: usize = 0;
    const x: @import("xpf.zig").Opts = .{ .min_tokens = 4, .piece = 2, .mb = 64, .cpu = 0 };
    const two: []const [2]usize = &.{.{ 2, 2 }};
    for ([_][2]Way{
        .{ .{ .name = "the same again" }, .{} },
        .{ .{ .name = "steps / rounds of 1", .rounds = &.{.{ 1, 1 }} }, .{} },
        .{ .{ .name = "steps / rounds of 2", .rounds = two }, .{} },
        .{ .{ .name = "steps / rounds of 3", .rounds = &.{.{ 3, 3 }} }, .{} },
        .{ .{ .name = "steps / rounds of 8", .rounds = &.{.{ 8, 8 }} }, .{} },
        .{ .{ .name = "steps / one of 4 kept", .rounds = &.{.{ 4, 1 }} }, .{} },
        .{ .{ .name = "steps / rounds and steps by turns", .rounds = &.{ .{ 5, 3 }, .{ 0, 1 } } }, .{} },
        .{ .{ .name = "steps / rounds of 2 without a cache", .rounds = two, .cache = false }, .{} },
        .{ .{ .name = "steps / rounds of 2 routed on the CPU", .rounds = two, .route = false }, .{} },
        .{ .{ .name = "steps / two branches of 3, the first kept", .rounds = &.{.{ 3, 3 }}, .tree = true }, .{} },
        .{ .{ .name = "steps / two branches of 3, two rows kept", .rounds = &.{.{ 3, 2 }}, .tree = true }, .{} },
    }) |pair| {
        var rows: [2][]f32 = undefined;
        for (&rows) |*r| r.* = try gpa.alloc(f32, n * V);
        defer for (rows) |r| gpa.free(r);
        var parts: [2]repeat.Parts = .{ .{ .a = gpa }, .{ .a = gpa } };
        defer for (&parts) |*p| p.deinit();
        for (pair, rows, &parts) |way, r, *p| {
            var y = way;
            y.n = n;
            y.x = x;
            y.chunk = 64;
            try repeat.feed(gpa, &w.model, gpu, pool, &toks, np, y, r, p);
        }
        var buf: [4096]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        try repeat.logits(rows[0], rows[1], V, &out);
        try out.writeAll(";");
        try parts[0].diff(&parts[1], &out);
        if (!std.mem.eql(u8, "the same bits; the same state", out.buffered())) {
            std.debug.print("{s}: {s}\n", .{ pair[0].name, out.buffered() });
            bad += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), bad);
}

test "repeat: an expert in the VRAM cache changes no bit of a round" {
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var w: Wide = undefined;
    try w.init();
    defer w.deinit();
    _ = try offload.upload(gpu, &w.model, .{ .reserve = 0 });
    const pool = try Pool.create(gpa, testing.io, 4);
    defer pool.destroy();
    const n = 64;
    const np = 16;
    const V = w.model.cfg.vocab_size;
    const a = try gpa.alloc(f32, n * V);
    defer gpa.free(a);
    const b = try gpa.alloc(f32, n * V);
    defer gpa.free(b);
    for ([_]usize{ 1, 2, 4, 8 }) |rows| {
        var bad: usize = 0; // (1 to 5 of 24 with another silu in moe.bpSplit)
        for (0..24) |seed| {
            var toks: [np + n + 16]u32 = undefined;
            var prng = std.Random.DefaultPrng.init(seed);
            for (&toks) |*v| v.* = prng.random().uintLessThan(u32, 320);
            const r: []const [2]usize = if (rows == 0) &.{} else &.{.{ rows, rows }};
            try repeat.feed(gpa, &w.model, gpu, pool, &toks, np, .{ .chunk = 16, .n = n, .rounds = r }, a, null);
            try repeat.feed(gpa, &w.model, gpu, pool, &toks, np, .{ .chunk = 16, .n = n, .rounds = r, .cache = false }, b, null);
            bad += @intFromBool(!std.mem.eql(u8, std.mem.sliceAsBytes(a), std.mem.sliceAsBytes(b)));
        }
        try testing.expectEqual(@as(usize, 0), bad);
    }
}

test "repeat: what the card's memory held before changes no bit (ZINC_VRAM_FILL)" {
    const setenv = @import("../sys/pc.zig").setenv;
    if (hal.vulkan() or hal.hip or hal.metal) return error.SkipZigTest; // (the switch: CUDA only)
    const gpa = testing.allocator;
    defer _ = @import("../sys/pc.zig").unsetenv("ZINC_VRAM_FILL");
    const n = 32;
    const np = 64;
    var toks: [np + n + 128]u32 = undefined;
    var prng = std.Random.DefaultPrng.init(0xf111);
    for (&toks) |*v| v.* = prng.random().uintLessThan(u32, 320);
    var rows: [12][]f32 = undefined;
    var made: usize = 0;
    defer for (rows[0..made]) |r| gpa.free(r);
    var parts: [12]repeat.Parts = @splat(.{ .a = gpa });
    defer for (&parts) |*p| p.deinit();
    var bad: usize = 0;
    // none and zeros twice each (is a card opened new the same at all?), NaN, huge; steps, then rounds of 8
    for ([_][*:0]const u8{ "", "", "00", "00", "ff", "7f" }, 0..) |byte, i| {
        _ = setenv("ZINC_VRAM_FILL", byte, 1);
        var w: Wide = undefined;
        try w.init();
        defer w.deinit();
        const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
        defer gpu.deinit();
        const at = try gpu.gpa.alloc(f32, 4); // a new block does hold the byte
        defer gpu.gpa.free(at);
        const block = try hal.Backend.alloc(16);
        defer hal.Backend.free(block);
        try gpu.get(at, block);
        if (byte[0] != 0) for (std.mem.sliceAsBytes(at)) |b| try testing.expectEqual(try std.fmt.parseInt(u8, std.mem.span(byte), 16), b);
        _ = try offload.upload(gpu, &w.model, .{ .reserve = 0 });
        const pool = try Pool.create(gpa, testing.io, 4);
        defer pool.destroy();
        for ([_][]const [2]usize{ &.{}, &.{.{ 8, 8 }} }, 0..) |rounds, k| {
            const to = 2 * i + k;
            rows[to] = try gpa.alloc(f32, n * w.model.cfg.vocab_size);
            made = to + 1;
            try repeat.feed(gpa, &w.model, gpu, pool, &toks, np, .{ .n = n, .rounds = rounds, .chunk = 64, .x = .{ .min_tokens = 4, .piece = 2, .mb = 64, .cpu = 0 } }, rows[to], &parts[to]);
            var buf: [4096]u8 = undefined;
            var out: std.Io.Writer = .fixed(&buf);
            try repeat.logits(rows[0], rows[to], w.model.cfg.vocab_size, &out);
            try out.writeAll(";");
            try parts[0].diff(&parts[to], &out);
            if (!std.mem.eql(u8, "the same bits; the same state", out.buffered())) {
                var nan: usize = 0;
                for (rows[to]) |v| nan += @intFromBool(std.math.isNan(v));
                std.debug.print("arm {d} ({s}), {s}: {d} NaN; {s}\n", .{ i, byte, if (k == 0) "steps" else "rounds", nan, out.buffered() });
                bad += 1;
            }
        }
    }
    try testing.expectEqual(@as(usize, 0), bad);
}
