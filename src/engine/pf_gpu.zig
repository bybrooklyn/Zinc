//! ZINC_METAL_PFATTN=1, ZINC_METAL_PFGDN=1 (both off): on a Mac whose processor reads a prompt, the GPU does a
//! piece's attention (pf_attn.zig's gathered K/V: each layer's call copies the rows it needs from the
//! processor's K/V into one buffer) or its GDN recurrence (devstep.zig's gdnChunk: the layer's state goes up
//! and comes back). The rest stays on the processor. New buffers: 16,384 K/V rows (32 MB, and the same in
//! staging) and, for GDN, a 256-token chunk's (about 25 MB). Freed when the prompt ends.
const std = @import("std");
const hal = @import("../gpu/hal.zig");
const debug_env = @import("debug_env");
const attn = @import("attn.zig");
const indexer = @import("indexer.zig");
const Gpu = @import("gpu.zig").Gpu;
const Config = @import("config.zig").Config;
const State = @import("state.zig").State;
const Dev = @import("devstep.zig").Dev;
const PfAttn = @import("pf_attn.zig").PfAttn;

/// Tests set them.
pub var forced_attn: ?bool = null;
pub var forced_gdn: ?bool = null;
pub var attends: usize = 0;
pub var gdns: usize = 0;

const kv_rows = 16384; // a layer call that needs more stays on the processor
const gdn_piece = 256; // tokens a gdnChunk call takes

var owner: ?*const State = null;
var gpu: *Gpu = undefined;
var dev: ?*Dev = null;
var want_attn = false;
var want_gdn = false;
var x: ?*PfAttn = null;
var out: hal.DevPtr = undefined;
var out_len: usize = 0;

/// A prompt the processor reads begins: `st` is its state, g and d what was put aside.
pub fn begin(st: *const State, g: *Gpu, d: ?*Dev) void {
    if (comptime !hal.metal) return;
    want_attn = forced_attn orelse debug_env.metalPfattn();
    want_gdn = forced_gdn orelse debug_env.metalPfgdn();
    if (!want_attn and !want_gdn) return;
    owner = st;
    gpu = g;
    dev = d;
    hal.Backend.atWork(true);
}

pub fn end() void {
    if (comptime !hal.metal) return;
    if (owner == null) return;
    owner = null;
    if (x) |p| p.deinit();
    x = null;
    if (out_len > 0) gpu.freeDev(out);
    out_len = 0;
    if (want_gdn) if (dev) |d| d.freeChunk();
    hal.Backend.atWork(false);
}

/// The layer's GDN recurrence on the GPU. False: not taken, the processor's.
pub fn gdn(c: *const Config, st: *const State, li: usize, gs: anytype, n: usize, raw: []const f32, z: []const f32, a: []const f32, b: []const f32, o: []f32) bool {
    if (comptime !hal.metal) return false;
    if (owner != st or !want_gdn or n < 2) return false;
    const d = dev orelse return false;
    const nv = c.num_v_heads;
    const vd = nv * c.v_head_dim;
    const cd = 2 * c.num_k_heads * c.k_head_dim + vd;
    var t: usize = 0;
    while (t < n) {
        const m = @min(gdn_piece, n - t);
        d.gdnChunk(c, li, gs, m, raw[t * cd ..], z[t * vd ..], a[t * nv ..], b[t * nv ..], o[t * vd ..]) catch |e| {
            // a failure with the state half moved: nothing to fall back to
            if (t > 0) std.debug.panic("zn: a prompt's GDN on the GPU failed part way: {s}", .{@errorName(e)});
            return false;
        };
        t += m;
    }
    gdns += 1;
    return true;
}

const By = struct {
    c: *const Config,
    st: *State,
    as: *attn.AttnState,

    pub fn chunkSel(by: *By, li: usize, groups: anytype, p0: usize, n: usize, iq: []const f32, sel: []u32) !void {
        _ = groups;
        try attn.chunkSelPart(by.c, by.st, by.as, li, p0, n, iq, sel, 0, n);
    }
    pub fn attend(by: *By, li: usize, as: *const attn.AttnState, p0: usize, n: usize, q: []const f32, sel: []const u32) !bool {
        _ = li;
        return x.?.gatherAttendPool(by.st.pool, as, by.st.kv_codec, p0, n, q, sel, out) catch false;
    }
};

/// attn.chunk with the attending on the GPU. False: nothing done.
pub fn attend(c: *const Config, st: *State, a: *const attn.Attn, as: *attn.AttnState, li: usize, p0: usize, n: usize, qg: []f32, kk: []f32, vv: []const f32, iq: []f32, o: []f32) !bool {
    if (comptime !hal.metal) return false;
    if (owner != st or !want_attn or st.kv_f32 or st.gdn_round != null or !attn.batched(n)) return false;
    const qd = c.num_heads * c.head_dim;
    if (x == null) {
        x = PfAttn.initGather(st.allocator, gpu, c, kv_rows, @max(n, 1024)) catch null;
        if (x == null) {
            want_attn = false; // no room: the processor's, for this prompt
            return false;
        }
    }
    if (n > x.?.n_cap) return false;
    if (n * qd > out_len) {
        if (out_len > 0) gpu.freeDev(out);
        out_len = 0;
        out = try gpu.allocF32(n * qd);
        out_len = n * qd;
    }
    var by: By = .{ .c = c, .st = st, .as = as };
    if (try attn.chunkBy(c, st, a, as, li, p0, n, qg, kk, vv, iq, o, &by)) {
        try hal.Backend.syncStream(gpu.stream);
        try hal.Backend.download(std.mem.sliceAsBytes(o[0 .. n * qd]), out, gpu.stream);
        attends += 1;
    }
    return true;
}

test "Metal: a prompt's attention and GDN on the GPU are within rounding of the processor's" {
    if (comptime !hal.metal) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const tiny = @import("testdata.zig");
    const engine = @import("model.zig");
    var ckpt = engine.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(tiny.model);
    var model = try engine.Model.init(gpa, &ckpt, tiny.config);
    defer model.deinit();
    const g = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer g.deinit();
    _ = try engine.offload.upload(g, &model, .{ .q8 = false, .classes = false, .reserve = 0 });
    const d = try Dev.init(gpa, g, &model);
    defer d.deinit();
    const pool = try engine.Pool.create(gpa, std.testing.io, 2);
    defer pool.destroy();
    var prompt: [64]u32 = undefined;
    for (&prompt, 0..) |*t, i| t.* = @intCast((i * 7 + 3) % 300);
    const run = @import("prefill.zig").run;
    var a = try State.init(gpa, &model);
    defer a.deinit();
    a.pool = pool;
    try run(&model, &a, &prompt, 16, null, null, null);
    var b = try State.init(gpa, &model);
    defer b.deinit();
    b.pool = pool;
    forced_attn = true;
    forced_gdn = true;
    defer {
        forced_attn = null;
        forced_gdn = null;
    }
    const was = .{ attends, gdns };
    {
        begin(&b, g, d);
        defer end();
        try run(&model, &b, &prompt, 16, null, null, null);
    }
    try std.testing.expect(attends > was[0] and gdns > was[1]);
    for (a.layers, b.layers) |*p, *q| if (p.gdn) |*s| for (s.s, q.gdn.?.s) |v, w| try std.testing.expectApproxEqAbs(v, w, 1e-4 * (1 + @abs(v)));
    for (a.x, b.x) |v, w| try std.testing.expectApproxEqAbs(v, w, 1e-3 * (1 + @abs(v)));
}
