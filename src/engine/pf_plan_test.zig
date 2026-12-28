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

test "what is kept from a longer slice is planned at its full size, and the lm_head lent beside it" {
    const was = pd.plan_xb;
    defer pd.plan_xb = was;
    pd.plan_xb = null;
    const c = realShape();
    const mb = 1 << 20;
    const lend = struct {
        fn of(n: usize) pd.Plan {
            return .{ .per = n, .stream = true, .lend = true };
        }
    }.of;
    // a 5,020-token prompt's last 924: counted at their own size the ring seemed to fit, was refused
    // (its buffers are the 4,096 slice's), and every expert ran on the CPU
    var r = realRoom(2035);
    r.n_tok = 924;
    r.cap = 5020;
    r.spare = 512 * mb;
    r.copy_kept = true;
    try testing.expect(!pd.choose(.{ .k = .{} }, &c, r).lend);
    r.kept = .{ .buf = 4096, .stream = 4096, .kv_n = 4096, .kv = 235 * mb, .sel_n = 4096, .sel = 44 * mb };
    try testing.expectEqual(lend(924), pd.choose(.{ .k = .{} }, &c, r));
    // the last 2,640 of a long one, more K/V held
    r.n_tok = 2640;
    r.cap = 27000;
    r.free = 2042 * mb;
    r.kept.kv = 567 * mb;
    r.kept.sel = 109 * mb;
    try testing.expectEqual(lend(2640), pd.choose(.{ .k = .{} }, &c, r));
    // a new prompt after it: the streamer alone is kept
    r = realRoom(1935);
    r.n_tok = 2273;
    r.spare = 512 * mb;
    try testing.expect(!pd.choose(.{ .k = .{} }, &c, r).lend);
    r.kept.stream = 4096;
    try testing.expectEqual(lend(2273), pd.choose(.{ .k = .{} }, &c, r));
    // room for all of it: nothing lent
    r.free = 2600 * mb;
    try testing.expectEqual(pd.Plan{ .per = 2273, .stream = true, .lend = false }, pd.choose(.{ .k = .{} }, &c, r));
}

test "Vulkan's honest plan by the VRAM a prompt has: the largest piece that leaves the keep free" {
    const was = pd.plan_xb;
    defer pd.plan_xb = was;
    pd.plan_xb = null;
    const c = realShape();
    // free MB at plan time -> tokens a piece (the lm_head lent below 3,000). 8 GB (RTX 3070 Ti, the driver's figure): 1,080 to 1,448, where
    // 2,048 kept attention on the card and 4,096 did not. The other cards' figures are assumed.
    const cards = [_]struct { mb: u64, per: usize }{
        .{ .mb = 600, .per = 512 }, // 4 GB
        .{ .mb = 900, .per = 1024 }, // 6 GB
        .{ .mb = 1080, .per = 1536 },
        .{ .mb = 1168, .per = 2048 },
        .{ .mb = 1354, .per = 2048 },
        .{ .mb = 1448, .per = 3072 },
        .{ .mb = 3000, .per = 4096 }, // 12 GB
        .{ .mb = 6000, .per = 4096 }, // 16 GB
    };
    for (cards) |card| {
        var r = realRoom(card.mb);
        r.cap = 16764;
        r.spare = 512 << 20;
        r.honest = true;
        const p = pd.choose(.{ .k = .{} }, &c, r);
        try testing.expectEqual(pd.Plan{ .per = card.per, .stream = true, .lend = card.mb > 600 and card.mb < 3000 }, p);
    }
}
