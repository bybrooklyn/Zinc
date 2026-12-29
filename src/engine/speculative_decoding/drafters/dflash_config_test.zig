//! Tests of dflash.zig.
const std = @import("std");
const dflash = @import("dflash.zig");
const Config = dflash.Config;
const parseConfig = dflash.parseConfig;
const Weights = dflash.Weights;
const Heads = dflash.Heads;
const walk = dflash.walk;
const rope = dflash.rope;
const conv = dflash.conv;
const topK = dflash.topK;
const tinyConfig = dflash.tinyConfig;

const testing = std.testing;

test "DFlash2 config: the checkpoint's fields" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const c = try parseConfig(arena.allocator(), try tinyConfig(arena.allocator(), 48, 320, &.{ 1, 3 }));
    try testing.expectEqual(@as(usize, 5), c.block);
    try testing.expectEqual(@as(usize, 6), c.window);
    try testing.expect(c.causal);
    try testing.expectEqual(@as(usize, 2 * 2 * 3), c.dynDim());
    try testing.expectEqualSlices(usize, &.{ 1, 3 }, c.targets);
    try testing.expectEqual(@as(f64, 1e7), c.theta);
}

/// config.json fields of the tiny drafter, with the ones the tests below break.
fn badConfig(a: std.mem.Allocator, heads: usize, kv_heads: usize, hidden: usize, vocab: usize, top_k: usize, targets: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\{{"hidden_size":{d},"intermediate_size":40,"num_hidden_layers":2,"num_attention_heads":{d},
        \\"num_key_value_heads":{d},"vocab_size":{d},"sliding_window":6,"use_sliding_window":true,
        \\"dflash_config":{{"block_size":5,"target_layer_ids":{s},"mask_token_id":1,
        \\"conv_kernel_size":2,"conv_group_size":16,"selector_rank":8,"selector_top_k":{d}}}}}
    , .{ hidden, heads, kv_heads, vocab, targets, top_k });
}

test "DFlash2 config: sizes that would divide by zero, repeated taps and a top-k wider than the vocab are refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // the base: head_dim 128 / 4 heads = 32
    _ = try parseConfig(a, try badConfig(a, 4, 2, 128, 320, 4, "[1,3]"));
    try testing.expectError(error.UnsupportedDFlash, parseConfig(a, try badConfig(a, 4, 0, 128, 320, 4, "[1,3]"))); // kv heads 0: heads % 0
    try testing.expectError(error.UnsupportedDFlash, parseConfig(a, try badConfig(a, 0, 0, 128, 320, 4, "[1,3]"))); // heads 0: hidden / 0
    try testing.expectError(error.UnsupportedDFlash, parseConfig(a, try badConfig(a, 256, 256, 128, 320, 4, "[1,3]"))); // head_dim 128 / 256 = 0
    try testing.expectError(error.UnsupportedDFlash, parseConfig(a, try badConfig(a, 4, 2, 128, 320, 4, "[1,3,1]"))); // tap of layer 2 twice
    try testing.expectError(error.UnsupportedDFlash, parseConfig(a, try badConfig(a, 4, 2, 128, 3, 4, "[1,3]"))); // 4 best of 3 ids
}

test "topK: best first, ties to the lower id" {
    var ids: [3]u32 = undefined;
    topK(&.{ 1, 5, 3, 5, 0, 4 }, &ids);
    try testing.expectEqualSlices(u32, &.{ 1, 3, 5 }, &ids);
}

test "DFlash2 walk: the best successor wins each row, and its id is the next row's predecessor" {
    const gpa = testing.allocator;
    const c: Config = .{ .hidden = 2, .inter = 1, .layers = 1, .heads = 1, .kv_heads = 1, .head_dim = 32, .vocab = 6, .eps = 1e-6, .theta = 1e4, .block = 4, .mask = 0, .conv_k = 1, .conv_group = 2, .rank = 2, .top_k = 3, .window = 1, .causal = true, .targets = &.{0} };
    const prev_data = try gpa.alloc(u8, 6 * 2 * 4);
    defer gpa.free(prev_data);
    const next_data = try gpa.alloc(u8, 6 * 2 * 4);
    defer gpa.free(next_data);
    // prev=(1,0) for every id but a spike at 2: (0,10); next=(1,0) for ids 0,2 else (0,1)
    const prevv = [_]f32{ 1, 0, 1, 0, 0, 10, 1, 0, 1, 0, 1, 0 };
    const nextv = [_]f32{ 1, 0, 0, 1, 1, 0, 0, 1, 0, 1, 0, 1 };
    @memcpy(prev_data, std.mem.sliceAsBytes(&prevv));
    @memcpy(next_data, std.mem.sliceAsBytes(&nextv));
    var w: Weights = undefined;
    w.prev = .{ .enc = .f32, .rows = 6, .cols = 2, .data = prev_data };
    w.next = .{ .enc = .f32, .rows = 6, .cols = 2, .data = next_data };
    // row 0 gate (1,0): prev[anchor]=(1,0); dots (1,0,0) -> id 2 wins.
    // row 1 gate (0,1): prev[2]=(0,10); next dots (0,10,10) + unary (5,0,0) -> id 5 wins
    // (the predecessor effect beats id 0's unary lead; the 10/10 tie keeps the earlier id 5).
    // row 2 gate (1,0): prev[5]=(1,0), all dots 0 and unary tied -> first candidate, id 3.
    var h: Heads = undefined;
    h.cand = @constCast(&[_]u32{ 2, 3, 4, 0, 5, 1, 3, 4, 5 });
    h.unary = @constCast(&[_]f32{ 0, 0, 0, 5, 0, 0, 0, 0, 0 });
    h.gate = @constCast(&[_]f32{ 1, 0, 0, 1, 1, 0 });
    var out: [4]u32 = .{ 99, 99, 99, 99 };
    var scratch: [2 * c.rank]f32 = undefined;
    try testing.expectEqual(@as(usize, 3), walk(c, &w, h, 0, &out, &scratch));
    try testing.expectEqualSlices(u32, &.{ 2, 5, 3 }, out[0..3]);
    // zero-length out proposes nothing; a one-wide buffer walks one row
    try testing.expectEqual(@as(usize, 0), walk(c, &w, h, 0, &.{}, &scratch));
    try testing.expectEqual(@as(usize, 1), walk(c, &w, h, 0, out[0..1], &scratch));
    try testing.expectEqual(@as(u32, 2), out[0]);
}

test "DFlash2 config: unsupported transforms and out-of-range sizes are refused; malformed JSON is its own error" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mk = struct {
        // badConfig's fields, with root-extra `re` and dflash-extra `de` spliced in
        fn f(al: std.mem.Allocator, re: []const u8, de: []const u8) ![]const u8 {
            const b = try badConfig(al, 4, 2, 128, 320, 4, "[1,3]");
            const with_re = try std.mem.replaceOwned(u8, al, b, "\"sliding_window\":6", try std.fmt.allocPrint(al, "\"sliding_window\":6{s}", .{re}));
            return std.mem.replaceOwned(u8, al, with_re, "\"selector_top_k\":4", try std.fmt.allocPrint(al, "\"selector_top_k\":4{s}", .{de}));
        }
    }.f;
    try testing.expectError(error.BadDFlashConfig, parseConfig(a, "{"));
    try testing.expectError(error.BadDFlashConfig, parseConfig(a, "{}"));
    // transforms llama.cpp/idle defaults would change the forward: only the identity passes
    try testing.expectError(error.UnsupportedDFlash, parseConfig(a, try mk(a, ",\"rope_parameters\":{\"partial_rotary_factor\":0.5}", "")));
    try testing.expectError(error.UnsupportedDFlash, parseConfig(a, try mk(a, "", ",\"output_multiplier\":2")));
    _ = try parseConfig(a, try mk(a, "", ",\"output_multiplier\":1"));
    try testing.expectError(error.UnsupportedDFlash, parseConfig(a, try mk(a, "", ",\"final_logit_softcapping\":30")));
    _ = try parseConfig(a, try mk(a, "", ",\"final_logit_softcapping\":0"));
    try testing.expectError(error.UnsupportedDFlash, parseConfig(a, try mk(a, "", ",\"attention_value_scale\":1.0")));
    try testing.expectError(error.UnsupportedDFlash, parseConfig(a, try mk(a, "", ",\"shift_label\":true")));
    _ = try parseConfig(a, try mk(a, "", ",\"shift_label\":false"));
    // root rope_theta is honoured when rope_parameters carries none
    const c = try parseConfig(a, try mk(a, ",\"rope_theta\":5000", ""));
    try testing.expectEqual(@as(f64, 5000), c.theta);
    _ = try parseConfig(a, try mk(a, "", ",\"future_field\":0")); // unknown fields are ignored
    // block, window and top-k bounds
    try testing.expectError(error.UnsupportedDFlash, parseConfig(a, try std.mem.replaceOwned(u8, a, try mk(a, "", ""), "\"block_size\":5", "\"block_size\":1")));
    try testing.expectError(error.UnsupportedDFlash, parseConfig(a, try std.mem.replaceOwned(u8, a, try mk(a, "", ""), "\"block_size\":5", "\"block_size\":17")));
    try testing.expectError(error.UnsupportedDFlash, parseConfig(a, try std.mem.replaceOwned(u8, a, try mk(a, "", ""), "\"selector_top_k\":4", "\"selector_top_k\":33")));
    try testing.expectError(error.UnsupportedDFlash, parseConfig(a, try std.mem.replaceOwned(u8, a, try mk(a, "", ""), "\"sliding_window\":6", "\"sliding_window\":8193")));
    try testing.expectError(error.UnsupportedDFlash, parseConfig(a, try std.mem.replaceOwned(u8, a, try mk(a, "", ""), "\"sliding_window\":6,\"use_sliding_window\":true,", ""))); // no window: refused
}

test "topK: an empty row, one slot and a row of ties" {
    topK(&.{ 1, 2, 3 }, &.{}); // no slots: nothing to write, no panic
    var one: [1]u32 = undefined;
    topK(&.{ 5, 5, 5 }, &one); // a tie for the single slot: the lowest id
    try testing.expectEqualSlices(u32, &.{0}, &one);
    var two: [2]u32 = undefined;
    topK(&.{ 2, 2, 2, 2 }, &two); // ties fill in id order
    try testing.expectEqualSlices(u32, &.{ 0, 1 }, &two);
    var all: [3]u32 = undefined;
    topK(&.{ -1, -2, -3 }, &all); // strictly decreasing stays in id order
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, &all);
}

test "rope: position 0 is the identity, and a quarter turn swaps the halves (negated)" {
    var x = [_]f32{ 3, 4, 5, 6 };
    const orig = x;
    rope(&x, 0, 10000);
    try testing.expectEqualSlices(f32, &orig, &x);
    // head_dim 2: half=1, angle at pos 1 is 1 rad; check against the rotation form
    var y = [_]f32{ 1, 0 };
    rope(&y, 1, 10000);
    try testing.expectApproxEqAbs(@as(f32, @cos(@as(f32, 1))), y[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, @sin(@as(f32, 1))), y[1], 1e-6);
}

test "conv: taps restart at each block" {
    const c: Config = .{ .hidden = 2, .inter = 1, .layers = 1, .heads = 1, .kv_heads = 1, .head_dim = 2, .vocab = 4, .eps = 1e-6, .theta = 1e4, .block = 2, .mask = 0, .conv_k = 2, .conv_group = 2, .rank = 1, .top_k = 1, .window = 0, .causal = true, .targets = &.{0} };
    // base [side][tap][H], dyn rows [side][tap][group]
    const base = [_]f32{ 1, 1, 0.5, 0.5, 0, 0, 0, 0 };
    const dyn = [_]f32{ 0, 1, 0, 0, 0, 1, 0, 0 };
    const x = [_]f32{ 1, 2, 3, 4 };
    var out: [4]f32 = undefined;
    conv(c, &x, &dyn, &base, 0, &out, false);
    // row 0: tap 0 only; row 1: (1 + 0) * x1 + (0.5 + 1) * x0
    try testing.expectEqualSlices(f32, &.{ 1, 2, 3 + 1.5, 4 + 3 }, &out);
}
