//! `zn bench step repeat`: which ways of feeding the same tokens give the same bits at the real
//! model's shapes (step_bench.zig's random weights), and in which part of the state they part first.
//! `... repeat 16 100`: steps and rounds of 16 by turns, 100 times each, every one against the first of its kind: a
//! result that is wrong now and then. The wrong and the right logits and state go to files (ZINC_BENCH_DUMP, a folder).
const std = @import("std");
const engine = @import("../engine/model.zig");
const repeat = @import("../engine/repeat.zig");
const Way = repeat.Way;

const np = 1536;
const all = std.math.maxInt(usize);

pub fn run(gpa: std.mem.Allocator, model: *const engine.Model, gpu: *engine.Gpu, pool: *engine.Pool, out: *std.Io.Writer) !void {
    const V = model.cfg.vocab_size;
    const n = 66;
    var toks: [np + n + 128]u32 = undefined;
    var prng = std.Random.DefaultPrng.init(7);
    for (&toks) |*t| t.* = prng.random().uintLessThan(u32, @intCast(V));
    const two: []const [2]usize = &.{.{ 2, 2 }};
    const none: @import("../engine/xpf.zig").Opts = .{ .min_tokens = all };
    const card: @import("../engine/xpf.zig").Opts = .{ .cpu = 0 };
    for ([_][2]Way{
        .{ .{ .name = "steps / the same again", .n = n }, .{ .n = n } },
        .{ .{ .name = "rounds of 2 / steps", .n = n, .rounds = two }, .{ .n = n } },
        .{ .{ .name = "rounds of 2 / 4, attention on the CPU, no expert cache", .n = n, .rounds = two, .attn = false, .cache = false }, .{ .n = n, .rounds = &.{.{ 4, 4 }} } },
        .{ .{ .name = "steps / 5 of 9 kept", .n = n }, .{ .n = n, .rounds = &.{.{ 9, 5 }} } },
        .{ .{ .name = "steps / rounds of 16", .n = n }, .{ .n = n, .rounds = &.{.{ 16, 16 }} } },
        .{ .{ .name = "steps / rounds of 17", .n = n }, .{ .n = n, .rounds = &.{.{ 17, 17 }} } },
        .{ .{ .name = "steps / rounds of 64", .n = n }, .{ .n = n, .rounds = &.{.{ 64, 64 }} } },
        .{ .{ .name = "rounds of 17 / 64", .n = n, .rounds = &.{.{ 17, 17 }} }, .{ .n = n, .rounds = &.{.{ 64, 64 }} } },
        .{ .{ .name = "rounds of 64 / 20 of 64 kept", .n = n, .rounds = &.{.{ 64, 64 }} }, .{ .n = n, .rounds = &.{.{ 64, 20 }} } },
        .{ .{ .name = "prompt whole / again", .x = card }, .{ .x = card } },
        .{ .{ .name = "prompt whole / 768 + 768", .x = card }, .{ .chunk = 768, .x = card } },
        .{ .{ .name = "prompt whole / 512s", .x = card }, .{ .chunk = 512, .x = card } },
        .{ .{ .name = "prompt whole / 256s", .x = card }, .{ .chunk = 256, .x = card } },
        .{ .{ .name = "prompt whole / 1024 + 512", .x = card }, .{ .chunk = 1024, .x = card } },
        .{ .{ .name = "prompt whole / 1280 + 256", .x = card }, .{ .chunk = 1280, .x = card } },
        .{ .{ .name = "prompt whole / 1408 + 128", .x = card }, .{ .chunk = 1408, .x = card } },
        .{ .{ .name = "prompt whole / 1000 (cut at 960)", .x = card }, .{ .chunk = 1000, .x = card } },
        .{ .{ .name = "prompt whole / 1530 (cut at 1472)", .x = card }, .{ .chunk = 1530, .x = card } },
        .{ .{ .name = "prompt whole / 1500 (cut at 1472)", .x = card }, .{ .chunk = 1500, .x = card } },
        .{ .{ .name = "prompt whole / 128s", .x = none }, .{ .chunk = 128, .x = none } },
        .{ .{ .name = "prompt whole / 16s", .x = none }, .{ .chunk = 16, .x = none } },
        .{ .{ .name = "prompt whole: experts on the card / a quarter on the CPU", .x = card }, .{ .x = .{ .cpu = 0.25 } } },
        .{ .{ .name = "prompt whole: experts on the card / half on the CPU", .x = card }, .{ .x = .{ .cpu = 0.5 } } },
        .{ .{ .name = "prompt whole: experts on the card / all on the CPU", .x = card }, .{ .x = none } },
        .{ .{ .name = "prompt whole: attention on the card / on the CPU", .x = card }, .{ .x = card, .attn = false } },
    }) |pair| {
        var rows: [2][]f32 = undefined;
        for (&rows) |*r| r.* = try gpa.alloc(f32, n * V);
        defer for (rows) |r| gpa.free(r);
        var parts: [2]repeat.Parts = .{ .{ .a = gpa }, .{ .a = gpa } };
        defer for (&parts) |*p| p.deinit();
        for (pair, rows, &parts) |w, r, *p| try repeat.feed(gpa, model, gpu, pool, &toks, np, w, if (w.n > 0) r else null, p);
        try out.print("{s}:\n    ", .{pair[0].name});
        const k = pair[0].n * V;
        if (k > 0) {
            try repeat.logits(rows[0][0..k], rows[1][0..k], V, out);
            try out.writeAll("\n   ");
        }
        try parts[0].diff(&parts[1], out);
        try out.writeAll("\n");
        try out.flush();
    }
}

/// 0 only when every result was the first's. rows_n: a round's rows.
pub fn loop(gpa: std.mem.Allocator, io: std.Io, model: *const engine.Model, gpu: *engine.Gpu, pool: *engine.Pool, rows_n: []const u8, times: usize, out: *std.Io.Writer) !u8 {
    const V = model.cfg.vocab_size;
    const n = 66;
    const r = try std.fmt.parseInt(usize, rows_n, 10);
    var toks: [np + n + 128]u32 = undefined;
    var prng = std.Random.DefaultPrng.init(7); // (run's tokens)
    for (&toks) |*t| t.* = prng.random().uintLessThan(u32, @intCast(V));
    const ways = [2]Way{ .{ .name = "steps", .n = n }, .{ .name = "rounds", .n = n, .rounds = &.{.{ r, r }} } };
    var ref: [2][]f32 = undefined;
    for (&ref) |*x| x.* = try gpa.alloc(f32, n * V);
    defer for (ref) |x| gpa.free(x);
    var refp: [2]repeat.Parts = .{ .{ .a = gpa }, .{ .a = gpa } };
    defer for (&refp) |*p| p.deinit();
    const got = try gpa.alloc(f32, n * V);
    defer gpa.free(got);
    var bad: [2]usize = @splat(0);
    for (0..times) |i| for (ways, 0..) |w, k| {
        if (i == 0) {
            try repeat.feed(gpa, model, gpu, pool, &toks, np, w, ref[k], &refp[k]);
            continue;
        }
        var p: repeat.Parts = .{ .a = gpa };
        defer p.deinit();
        try repeat.feed(gpa, model, gpu, pool, &toks, np, w, got, &p);
        var buf: [8192]u8 = undefined;
        var line: std.Io.Writer = .fixed(&buf);
        try repeat.logits(ref[k], got, V, &line);
        const same = std.mem.eql(u8, line.buffered(), "the same bits");
        try refp[k].diff(&p, &line);
        if (same and std.mem.endsWith(u8, line.buffered(), " the same state")) continue;
        bad[k] += 1;
        try out.print("HIT {s} {d}: {s}\n", .{ w.name, i, line.buffered() });
        try out.flush();
        if (std.c.getenv("ZINC_BENCH_DUMP")) |d| for ([_][]const f32{ ref[k], got }, [_]*const repeat.Parts{ &refp[k], &p }, [_][]const u8{ "right", "wrong" }) |lg, parts, what| {
            var name: [512]u8 = undefined;
            const f = try std.Io.Dir.cwd().createFile(io, try std.fmt.bufPrint(&name, "{s}/{s}-{d}-{s}.bin", .{ std.mem.span(d), w.name, i, what }), .{});
            defer f.close(io);
            var fb: [1 << 16]u8 = undefined;
            var fw = f.writer(io, &fb);
            const o = &fw.interface;
            try o.print("logits 0 {d}\n", .{lg.len * 4}); // each part: a line with its name, layer and bytes, then those
            try o.writeAll(std.mem.sliceAsBytes(lg));
            for (parts.list.items) |x| {
                try o.print("{t} {d} {d}\n", .{ x.what, x.layer, x.b.len });
                try o.writeAll(x.b);
            }
            try o.flush();
        };
    };
    var line: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&line);
    try repeat.logits(ref[0], ref[1], V, &w);
    try out.print("{d} times: steps wrong {d}, rounds of {d} wrong {d}; the first of each against the other: {s}\n", .{ times, bad[0], r, bad[1], w.buffered() });
    for (ref, &refp, ways) |lg, *p, way| { // to hold against another run's (ZINC_VRAM_FILL, another build)
        var h: std.hash.XxHash64 = .init(0);
        h.update(std.mem.sliceAsBytes(lg));
        for (p.list.items) |x| h.update(x.b);
        try out.print("{s}: checksum of logits and state {x:0>16}\n", .{ way.name, h.final() });
    }
    return @intFromBool(bad[0] + bad[1] > 0);
}
