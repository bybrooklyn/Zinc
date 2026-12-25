//! `zn bench step repeat`: which ways of feeding the same tokens give the same bits at the real
//! model's shapes (step_bench.zig's random weights), and in which part of the state they part first.
const std = @import("std");
const engine = @import("../engine/model.zig");
const repeat = @import("../engine/repeat.zig");
const Way = repeat.Way;

const np = 1536;
const np_long = 5020; // more than one slice of a prompt
const all = std.math.maxInt(usize);

pub fn run(gpa: std.mem.Allocator, model: *const engine.Model, gpu: *engine.Gpu, pool: *engine.Pool, out: *std.Io.Writer) !void {
    const V = model.cfg.vocab_size;
    const n = 66;
    var toks: [np_long + n + 256]u32 = undefined;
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
        .{ .{ .name = "steps / rounds of 40", .n = n }, .{ .n = n, .rounds = &.{.{ 40, 40 }} } },
        .{ .{ .name = "steps / 30 of 100 kept", .n = n }, .{ .n = n, .rounds = &.{.{ 100, 30 }} } },
        .{ .{ .name = "steps / 7 of 200 kept", .n = n }, .{ .n = n, .rounds = &.{.{ 200, 7 }} } },
        .{ .{ .name = "rounds of 17 / 64", .n = n, .rounds = &.{.{ 17, 17 }} }, .{ .n = n, .rounds = &.{.{ 64, 64 }} } },
        .{ .{ .name = "rounds of 64 / 20 of 64 kept", .n = n, .rounds = &.{.{ 64, 64 }} }, .{ .n = n, .rounds = &.{.{ 64, 20 }} } },
        .{ .{ .name = "prompt whole / again", .x = card }, .{ .x = card } },
        .{ .{ .name = "prompt whole / 768 + 768", .x = card }, .{ .chunk = 768, .x = card } },
        .{ .{ .name = "prompt whole / 512s", .x = card }, .{ .chunk = 512, .x = card } },
        .{ .{ .name = "prompt whole / 256s", .x = card }, .{ .chunk = 256, .x = card } },
        .{ .{ .name = "prompt whole / 1024 + 512", .x = card }, .{ .chunk = 1024, .x = card } },
        .{ .{ .name = "prompt whole / 1280 + 256", .x = card }, .{ .chunk = 1280, .x = card } },
        .{ .{ .name = "prompt whole / 1408 + 128", .x = card }, .{ .chunk = 1408, .x = card } },
        .{ .{ .name = "prompt whole / 1000 + 536", .x = card }, .{ .chunk = 1000, .x = card } },
        .{ .{ .name = "prompt whole / 1530 + 6", .x = card }, .{ .chunk = 1530, .x = card } },
        .{ .{ .name = "prompt whole / 1500 + 36", .x = card }, .{ .chunk = 1500, .x = card } },
        .{ .{ .name = "prompt whole / 128s", .x = none }, .{ .chunk = 128, .x = none } },
        .{ .{ .name = "prompt whole / 16s", .x = none }, .{ .chunk = 16, .x = none } },
        .{ .{ .name = "prompt whole: experts on the card / a quarter on the CPU", .x = card }, .{ .x = .{ .cpu = 0.25 } } },
        .{ .{ .name = "prompt whole: experts on the card / half on the CPU", .x = card }, .{ .x = .{ .cpu = 0.5 } } },
        .{ .{ .name = "prompt whole: experts on the card / all on the CPU", .x = card }, .{ .x = none } },
        .{ .{ .name = "prompt whole: attention on the card / on the CPU", .x = card }, .{ .x = card, .attn = false } },
        .{ .{ .name = "5,020 tokens as 4,096 + 924 / 2,560 + 2,460 (ZINC_PF_EVEN)", .x = card }, .{ .chunk = 2560, .x = card } },
    }) |pair| {
        const prompt: usize = if (pair[1].chunk == 2560) np_long else np;
        var rows: [2][]f32 = undefined;
        for (&rows) |*r| r.* = try gpa.alloc(f32, n * V);
        defer for (rows) |r| gpa.free(r);
        var parts: [2]repeat.Parts = .{ .{ .a = gpa }, .{ .a = gpa } };
        defer for (&parts) |*p| p.deinit();
        for (pair, rows, &parts) |w, r, *p| try repeat.feed(gpa, model, gpu, pool, &toks, prompt, w, if (w.n > 0) r else null, p);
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
