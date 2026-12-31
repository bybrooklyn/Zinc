//! Which of the two networks Tencent calls DSpine2 a checkpoint holds; its config.json tells them apart.
const std = @import("std");
const diag = @import("../../hardware/diag.zig");

pub const Design = enum {
    /// A bridge after each of the first four layers: soft tokens from 8,192 core words and two word
    /// clusters, steering the next layer's queries; a learned GDN gate; a tail with attention.
    clusters,
    /// A bridge inside layers 3 and 4, before the MLP: soft tokens from the 16 best core words;
    /// a constant GDN gate; a tail without attention, twice as wide.
    spine,
};

/// The keys that differ. Every other size is the same in both, and the tensors' shapes are checked.
const Raw = struct {
    clsm_gate_mode: []const u8 = "",
    use_per_layer_ctx_inject: bool = true,
    qsp_minimal_spine: bool = false,
    qsp_inject_pos: []const u8 = "",
    qsp_hop_layers: []const u32 = &.{},
    qsp_top_m: u32 = 0,
    tail_intermediate_size: u32 = 0,
    tail_use_self_attn: bool = true,
    tail_use_lm_head_emb: bool = true,
    // the first design's, off or absent in the second
    clsm_use_sink_gate: bool = false,
    qsp_enable_dynamic_clusters: bool = false,
    qsp_enable_query_steer: bool = false,
    qsp_enable_tail_innovation: bool = false,
};

pub fn of(gpa: std.mem.Allocator, config_json: []const u8) !Design {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const c = (std.json.parseFromSliceLeaky(struct { dspine2_config: Raw }, arena.allocator(), config_json, .{ .ignore_unknown_fields = true }) catch return error.BadDFlashConfig).dspine2_config;
    if (!c.qsp_minimal_spine and c.clsm_gate_mode.len == 0) return .clusters;
    const old = c.clsm_use_sink_gate or c.qsp_enable_dynamic_clusters or c.qsp_enable_query_steer or c.qsp_enable_tail_innovation;
    if (old or !c.qsp_minimal_spine or !std.mem.eql(u8, c.clsm_gate_mode, "static") or !c.use_per_layer_ctx_inject or
        !std.mem.eql(u8, c.qsp_inject_pos, "pre_mlp") or !std.mem.eql(u32, c.qsp_hop_layers, &.{ 3, 4 }) or c.qsp_top_m != 16 or
        c.tail_intermediate_size != 4096 or c.tail_use_self_attn or c.tail_use_lm_head_emb)
    {
        diag.set("this DSpine2 is of a design this version does not know", .{});
        return error.UnsupportedDFlash;
    }
    return .spine;
}

const testing = std.testing;

test "a DSpine2 config names its design; one that is neither is refused with the reason" {
    const first =
        \\{"model_type": "qwen3", "dspine2_config": {"version": 2, "clsm_use_sink_gate": true, "qsp_num_clusters": 1024,
        \\ "qsp_enable_dynamic_clusters": true, "qsp_enable_query_steer": true, "qsp_enable_tail_innovation": true, "tail_intermediate_size": 2048}}
    ;
    const second =
        \\{"model_type": "qwen3", "dspine2_config": {"version": 2, "use_per_layer_ctx_inject": true, "clsm_gate_mode": "static", "qsp_top_m": 16,
        \\ "qsp_inject_pos": "pre_mlp", "qsp_hop_layers": [3, 4], "qsp_minimal_spine": true, "tail_intermediate_size": 4096,
        \\ "tail_use_self_attn": false, "tail_use_lm_head_emb": false}}
    ;
    try testing.expectEqual(Design.clusters, try of(testing.allocator, first));
    try testing.expectEqual(Design.spine, try of(testing.allocator, second));
    // one key changed, each of them something the pass does otherwise
    for ([_][2][]const u8{
        .{ "\"static\"", "\"dynamic\"" },                          .{ "[3, 4]", "[2, 4]" },
        .{ "\"pre_mlp\"", "\"post_mlp\"" },                        .{ "\"qsp_top_m\": 16", "\"qsp_top_m\": 32" },
        .{ "\"tail_use_self_attn\": false", "\"x\": 0" },          .{ "\"tail_use_lm_head_emb\": false", "\"tail_use_lm_head_emb\": true" },
        .{ "\"version\": 2", "\"qsp_enable_query_steer\": true" },
    }) |r| {
        const s = try std.mem.replaceOwned(u8, testing.allocator, second, r[0], r[1]);
        defer testing.allocator.free(s);
        try testing.expect(!std.mem.eql(u8, s, second));
        diag.last = "";
        try testing.expectError(error.UnsupportedDFlash, of(testing.allocator, s));
        try testing.expect(std.mem.indexOf(u8, diag.last, "DSpine2") != null);
    }
    try testing.expectError(error.BadDFlashConfig, of(testing.allocator, "{}"));
}
