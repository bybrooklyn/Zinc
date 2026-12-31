//! Which ways to feed the same tokens give the same bits (repeat.zig), on the tiny model: what a
//! repeatable run (exact.zig) rests on.
const std = @import("std");
const testing = std.testing;
const Gpu = @import("../../hardware/gpu.zig").Gpu;
const Mat = @import("../../hardware/cpu/mat.zig").Mat;
const offload = @import("../../experts/loading/offload.zig");
const repeat = @import("repeat.zig");
const Way = repeat.Way;
const Wide = @import("determinism_test.zig").Wide;
const Pool = @import("../../hardware/cpu/pool.zig").Pool;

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
            for (raw) |*v| v.* = @import("../../../model_files/packages/safetensors.zig").f32ToBf16(rnd.floatNorm(f32));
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
    for ([_]usize{ 32, 192, 2048 }) |rows| { // the GDN's gates have 32
        const raw = try a.alloc(u16, rows * cols);
        for (raw) |*v| v.* = @import("../../../model_files/packages/safetensors.zig").f32ToBf16(rnd.floatNorm(f32));
        const m: Mat = .{ .enc = .bf16, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(raw) };
        try gpu.uploadQ8(m);
        const whole = try a.alloc(f32, most * rows);
        const part = try a.alloc(f32, most * rows);
        try testing.expect(gpu.matmats(&.{m}, most, x, &.{whole}));
        for ([_]usize{ 2, 7, 16, 17, 40, 64, 100, 200, 256, 480, 512 }) |n| { // (not one alone: from the host it goes in as floats)
            try testing.expect(gpu.matmats(&.{m}, n, x[0 .. n * cols], &.{part[0 .. n * rows]}));
            var k: usize = 0;
            for (whole[0 .. n * rows], part[0 .. n * rows]) |p, q| k += @intFromBool(@as(u32, @bitCast(p)) != @as(u32, @bitCast(q)));
            if (k > 0) std.debug.print("{d} rows, {d} tokens: {d} of {d} floats differ\n", .{ rows, n, k, n * rows });
            try testing.expectEqual(@as(usize, 0), k);
        }
    }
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
    const x: @import("../../prompt_processing/experts/xpf.zig").Opts = .{ .min_tokens = 4, .piece = 2, .mb = 64, .cpu = 0 };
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

test "repeat: with the int8 trunk and a low rank of 256, steps and rounds, whole or cut back: the same bits" {
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    gpu.act8 = true;
    Wide.real_heads = true;
    Wide.low256 = true;
    defer {
        Wide.real_heads = false;
        Wide.low256 = false;
    }
    var w: Wide = undefined;
    try w.init();
    defer w.deinit();
    _ = try offload.upload(gpu, &w.model, .{ .reserve = 0, .q8 = true, .classes = false });
    const pool = try Pool.create(gpa, testing.io, 4);
    defer pool.destroy();
    const n = 32;
    const np = 64;
    const V = w.model.cfg.vocab_size;
    var toks: [np + n + 128]u32 = undefined;
    var prng = std.Random.DefaultPrng.init(0x256);
    for (&toks) |*v| v.* = prng.random().uintLessThan(u32, 320);
    const x: @import("../../prompt_processing/experts/xpf.zig").Opts = .{ .min_tokens = 4, .piece = 2, .mb = 64, .cpu = 0 };
    const steps = try gpa.alloc(f32, n * V);
    defer gpa.free(steps);
    const got = try gpa.alloc(f32, n * V);
    defer gpa.free(got);
    var want: repeat.Parts = .{ .a = gpa };
    defer want.deinit();
    try repeat.feed(gpa, &w.model, gpu, pool, &toks, np, .{ .n = n, .x = x, .chunk = 64 }, steps, &want);
    var bad: usize = 0;
    for ([_][2]usize{ .{ 2, 2 }, .{ 4, 4 }, .{ 4, 1 }, .{ 8, 3 }, .{ 40, 17 } }) |r| { // rows, kept
        var parts: repeat.Parts = .{ .a = gpa };
        defer parts.deinit();
        try repeat.feed(gpa, &w.model, gpu, pool, &toks, np, .{ .n = n, .x = x, .chunk = 64, .rounds = &.{r} }, got, &parts);
        var buf: [4096]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        try repeat.logits(steps, got, V, &out);
        try out.writeAll(";");
        try want.diff(&parts, &out);
        if (std.mem.eql(u8, "the same bits; the same state", out.buffered())) continue;
        std.debug.print("rounds of {d}, {d} kept: {s}\n", .{ r[0], r[1], out.buffered() });
        bad += 1;
    }
    try testing.expectEqual(@as(usize, 0), bad);
}

test "repeat: a round over copied text, 17 to 200 rows, whole or cut back, is steps' bits" {
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var w: Wide = undefined;
    try w.init();
    defer w.deinit();
    _ = try offload.upload(gpu, &w.model, .{ .reserve = 0 });
    const pool = try Pool.create(gpa, testing.io, 4);
    defer pool.destroy();
    const n = 220;
    const np = 64;
    const V = w.model.cfg.vocab_size;
    var toks: [np + n + 256]u32 = undefined;
    var prng = std.Random.DefaultPrng.init(0xc0b1);
    for (&toks) |*v| v.* = prng.random().uintLessThan(u32, 320);
    const x: @import("../../prompt_processing/experts/xpf.zig").Opts = .{ .min_tokens = 4, .piece = 2, .mb = 64, .cpu = 0 };
    const steps = try gpa.alloc(f32, n * V);
    defer gpa.free(steps);
    const got = try gpa.alloc(f32, n * V);
    defer gpa.free(got);
    var want: repeat.Parts = .{ .a = gpa };
    defer want.deinit();
    try repeat.feed(gpa, &w.model, gpu, pool, &toks, np, .{ .n = n, .x = x, .chunk = 64 }, steps, &want);
    var bad: usize = 0;
    for ([_][]const [2]usize{
        &.{.{ 17, 17 }}, &.{.{ 32, 5 }}, &.{.{ 48, 48 }}, &.{.{ 64, 64 }}, &.{.{ 100, 37 }}, &.{.{ 129, 129 }}, &.{.{ 200, 200 }}, &.{.{ 200, 3 }}, &.{.{ 40, 1 }},
        &.{ .{ 90, 40 }, .{ 0, 1 }, .{ 0, 1 }, .{ 7, 3 }, .{ 0, 1 } }, // a cut back in the middle, then steps and a short round
    }) |r| for ([_]bool{ true, false }) |cache| {
        var parts: repeat.Parts = .{ .a = gpa };
        defer parts.deinit();
        try repeat.feed(gpa, &w.model, gpu, pool, &toks, np, .{ .n = n, .x = x, .chunk = 64, .rounds = r, .cache = cache }, got, &parts);
        var buf: [4096]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        try repeat.logits(steps, got, V, &out);
        try out.writeAll(";");
        try want.diff(&parts, &out);
        if (std.mem.eql(u8, "the same bits; the same state", out.buffered())) continue;
        std.debug.print("rounds of {d}, {d} kept, cache {}: {s}\n", .{ r[0][0], r[0][1], cache, out.buffered() });
        bad += 1;
    };
    try testing.expectEqual(@as(usize, 0), bad);
}

test "repeat: a prompt is the same state whole and in whatever chunks the free VRAM allows" {
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var w: Wide = undefined;
    try w.init();
    defer w.deinit();
    _ = try offload.upload(gpu, &w.model, .{ .reserve = 0 });
    const pool = try Pool.create(gpa, testing.io, 4);
    defer pool.destroy();
    var toks: [600]u32 = undefined;
    var prng = std.Random.DefaultPrng.init(0xc477);
    for (&toks) |*v| v.* = prng.random().uintLessThan(u32, 320);
    var bad: usize = 0;
    const x: @import("../../prompt_processing/experts/xpf.zig").Opts = .{ .min_tokens = 4, .piece = 2, .mb = 64, .cpu = 0 };
    for ([_]usize{ 600, 517 }) |np| { // (517: 5 tokens past a block)
        var want: repeat.Parts = .{ .a = gpa };
        defer want.deinit();
        try repeat.feed(gpa, &w.model, gpu, pool, &toks, np, .{ .x = x, .chunk = 4096 }, null, &want);
        for ([_]usize{ 512, 500, 300, 256, 150, 130 }) |chunk| {
            var parts: repeat.Parts = .{ .a = gpa };
            defer parts.deinit();
            try repeat.feed(gpa, &w.model, gpu, pool, &toks, np, .{ .x = x, .chunk = chunk }, null, &parts);
            var buf: [4096]u8 = undefined;
            var out: std.Io.Writer = .fixed(&buf);
            try want.diff(&parts, &out);
            if (std.mem.eql(u8, " the same state", out.buffered())) continue;
            std.debug.print("{d} tokens in chunks of {d}:{s}\n", .{ np, chunk, out.buffered() });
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
