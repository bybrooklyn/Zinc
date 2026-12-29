//! DFlash2's config file, read and checked.
const std = @import("std");

pub const Config = struct {
    hidden: usize,
    inter: usize,
    layers: usize,
    heads: usize,
    kv_heads: usize,
    head_dim: usize,
    vocab: usize,
    eps: f32,
    theta: f64,
    block: usize,
    mask: u32,
    conv_k: usize,
    conv_group: usize,
    rank: usize,
    top_k: usize,
    window: usize, // 0: none
    causal: bool,
    targets: []const usize,

    pub fn qDim(c: Config) usize {
        return c.heads * c.head_dim;
    }
    pub fn kvDim(c: Config) usize {
        return c.kv_heads * c.head_dim;
    }
    pub fn groups(c: Config) usize {
        return c.hidden / c.conv_group;
    }
    /// A row of conv coefficients: [2 sides][conv_k taps][groups].
    pub fn dynDim(c: Config) usize {
        return 2 * c.conv_k * c.groups();
    }
};

const Raw = struct {
    hidden_size: usize,
    intermediate_size: usize,
    num_hidden_layers: usize,
    num_attention_heads: usize,
    num_key_value_heads: ?usize = null,
    head_dim: ?usize = null,
    vocab_size: usize,
    rms_norm_eps: f64 = 1e-6,
    rope_theta: ?f64 = null,
    rope_parameters: ?struct { rope_theta: ?f64 = null, partial_rotary_factor: ?f64 = null } = null,
    sliding_window: ?usize = null,
    use_sliding_window: ?bool = null,
    is_causal: ?bool = null,
    block_size: ?usize = null,
    dflash_config: struct {
        block_size: ?usize = null,
        target_layer_ids: []const usize,
        mask_token_id: u32,
        conv_kernel_size: usize = 0,
        conv_group_size: usize = 0,
        selector_rank: usize = 0,
        selector_top_k: usize = 16,
        output_multiplier: ?f64 = null,
        final_logit_softcapping: ?f64 = null,
        attention_value_scale: ?f64 = null,
        shift_label: ?bool = null,
        attention_sink_bias: ?bool = null,
    },
};

pub fn parseConfig(a: std.mem.Allocator, json: []const u8) !Config {
    const r = std.json.parseFromSliceLeaky(Raw, a, json, .{ .ignore_unknown_fields = true }) catch return error.BadDFlashConfig;
    const d = r.dflash_config;
    const theta = if (r.rope_parameters) |p| p.rope_theta orelse r.rope_theta orelse 10000 else r.rope_theta orelse 10000;
    if (r.rope_parameters) |p| if (p.partial_rotary_factor) |f| if (f != 1) return error.UnsupportedDFlash;
    // the transforms llama.cpp applies only when set: none in the checkpoints this reads
    if (d.output_multiplier) |m| if (m != 1) return error.UnsupportedDFlash;
    if (d.final_logit_softcapping) |s| if (s != 0) return error.UnsupportedDFlash;
    if (d.attention_value_scale != null or (d.shift_label orelse false) or (d.attention_sink_bias orelse false)) return error.UnsupportedDFlash;
    if (!std.math.isFinite(theta) or !(theta > 0)) return error.UnsupportedDFlash;
    const heads = r.num_attention_heads;
    if (heads == 0) return error.UnsupportedDFlash; // (head_dim below divides by it)
    const c: Config = .{
        .hidden = r.hidden_size,
        .inter = r.intermediate_size,
        .layers = r.num_hidden_layers,
        .heads = heads,
        .kv_heads = r.num_key_value_heads orelse heads,
        .head_dim = r.head_dim orelse r.hidden_size / heads,
        .vocab = r.vocab_size,
        .eps = @floatCast(r.rms_norm_eps),
        .theta = theta,
        .block = d.block_size orelse r.block_size orelse 16,
        .mask = d.mask_token_id,
        .conv_k = d.conv_kernel_size,
        .conv_group = d.conv_group_size,
        .rank = d.selector_rank,
        .top_k = d.selector_top_k,
        .window = if (r.use_sliding_window orelse (r.sliding_window != null)) r.sliding_window orelse 0 else 0,
        .causal = r.is_causal orelse false,
        .targets = d.target_layer_ids,
    };
    // sizes the divisions and modulos below, and the kernels, take as non-zero
    if (c.hidden == 0 or c.inter == 0 or c.layers == 0 or c.kv_heads == 0 or c.head_dim == 0 or c.vocab == 0) return error.UnsupportedDFlash;
    // DFlash2 only: the conv and the selector (DFlash1 samples the head's logits instead)
    if (c.conv_k == 0 or c.conv_group == 0 or c.hidden % c.conv_group != 0 or c.rank == 0) return error.UnsupportedDFlash;
    if (c.top_k == 0 or c.top_k > max_top_k or c.block < 2 or c.block > max_block or c.targets.len == 0) return error.UnsupportedDFlash;
    if (c.heads % c.kv_heads != 0 or c.head_dim % 32 != 0 or c.head_dim > 128) return error.UnsupportedDFlash;
    // the head's top-k are k distinct ids; a tap slot is found by its layer id (taps.zig), so a
    // repeated id would leave its second slot never written
    if (c.top_k > c.vocab) return error.UnsupportedDFlash;
    for (c.targets, 0..) |l, i| if (std.mem.indexOfScalar(usize, c.targets[0..i], l) != null) return error.UnsupportedDFlash;
    // the context keys sit in a ring of the window's rows; the GPU attention's scores in shared memory
    if (c.window == 0 or c.window > max_window) return error.UnsupportedDFlash;
    return c;
}

pub const max_top_k = 32;

pub const max_block = 16;

pub const max_window = 8192;
