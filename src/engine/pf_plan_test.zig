//! How a prompt is cut and whether the lm_head is lent, at the real model's shape (prefill_dev.choose).
const std = @import("std");
const testing = std.testing;
const pd = @import("prefill_dev.zig");
const Cost = @import("xpf_cost.zig").Cost;

/// The real shape as choose() reads it: a 14.5K prompt's first slice, an int8 lm_head to lend.
fn realShape() @import("config.zig").Config {
    var c: @import("config.zig").Config = undefined;
    c.hidden_size, c.moe_inter, c.top_k, c.num_experts = .{ 2048, 512, 8, 256 };
    c.num_kv_heads, c.num_heads, c.head_dim, c.rotary_dim = .{ 2, 16, 256, 64 };
    c.idx_budget, c.idx_group, c.idx_heads, c.idx_head_dim = .{ 2048, 4, 4, 128 };
    return c;
}

fn realRoom(mb: u64) pd.Room {
    return .{ .free = mb << 20, .tok = 212436, .n_tok = 4096, .per = 512, .cap = 14552, .n_attn = 10, .layers = 40, .head = 500 << 20 };
}

test "a slice of 4096 tokens is read in one pass wherever the lent lm_head makes room for it" {
    const was = pd.plan_xb;
    defer pd.plan_xb = was;
    pd.plan_xb = null;
    const c = realShape();
    // whatever the CPU's measured rate: a fast one made 3072 + 1024 look cheaper than lending
    for ([_]f64{ 0.1, 0.3, 0.5, 1, 2 }) |cpu| {
        var k: Cost = .{};
        k.slot_us *= cpu;
        k.read_us *= cpu;
        for ([_]u64{ 1750, 1900, 2050 }) |mb| {
            const p = pd.choose(.{ .k = k }, &c, realRoom(mb));
            try testing.expectEqual(pd.Plan{ .per = 4096, .stream = true, .lend = true }, p);
        }
        // room for all: nothing lent; for neither: two passes
        try testing.expectEqual(pd.Plan{ .per = 4096, .stream = true, .lend = false }, pd.choose(.{ .k = k }, &c, realRoom(2600)));
        try testing.expect(pd.choose(.{ .k = k }, &c, realRoom(1300)).per < 4096);
    }
}

test "a chunk without the lent lm_head is planned only where the ring's planner grants it" {
    const was = pd.plan_xb;
    defer pd.plan_xb = was;
    pd.plan_xb = null;
    const c = realShape();
    // 2150 MB: enough by attention's 300 MB, but serve's planner keeps 512 for the desktop and refused
    // the ring, and the lm_head was lent after all, attention sized for a ring that never came
    var r = realRoom(2150);
    try testing.expectEqual(pd.Plan{ .per = 4096, .stream = true, .lend = false }, pd.choose(.{ .k = .{} }, &c, r));
    r.spare = 512 << 20;
    try testing.expectEqual(pd.Plan{ .per = 4096, .stream = true, .lend = true }, pd.choose(.{ .k = .{} }, &c, r));
    // half a layer's ring stands beside the buffers in the lent VRAM: nothing more from the driver
    r = realRoom(1500);
    r.spare = 512 << 20;
    try testing.expectEqual(pd.Plan{ .per = 4096, .stream = true, .lend = true }, pd.choose(.{ .k = .{} }, &c, r));
}
