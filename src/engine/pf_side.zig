//! Which side reads a prompt where GPU and processor share one memory (a Mac). A small one reads
//! faster on its processor, a big one has five times the GPU, so it is measured, once a run: a trunk
//! matrix times 64 tokens on each. The state goes over whole either way: prefill ends with it on the
//! host, and Dev.push sends it before the first written token. ZINC_PF_SIDE=cpu or gpu decides.
const std = @import("std");
const hal = @import("../gpu/hal.zig");
const Gpu = @import("gpu.zig").Gpu;
const Model = @import("model.zig").Model;
const State = @import("state.zig").State;
const Dev = @import("devstep.zig").Dev;
const split = @import("pf_split.zig");
const pf_gpu = @import("pf_gpu.zig");

pub const Side = enum { cpu, gpu };
var known: ?Side = null; // this run's (one model a process)

/// The state's GPU, put aside while the processor reads.
pub const Aside = struct {
    gpu: ?*Gpu,
    trunk: ?*Dev,
    dev: ?*Dev,

    pub fn back(a: Aside, st: *State) void {
        split.end();
        pf_gpu.end();
        st.gpu = a.gpu;
        st.trunk = a.trunk;
        st.dev = a.dev;
    }
};

/// Before a prompt's tokens: null where the GPU reads them (or there is none).
pub fn aside(m: *const Model, st: *State) ?Aside {
    if (comptime !hal.metal) return null;
    if (st.trunk == null or st.pool == null) return null;
    const side = known orelse blk: {
        const s = asked() orelse measure(m, st) catch .cpu;
        known = s;
        break :blk s;
    };
    if (side == .gpu) return null;
    const a: Aside = .{ .gpu = st.gpu, .trunk = st.trunk, .dev = st.dev };
    st.gpu = null;
    st.trunk = null;
    st.dev = null;
    split.begin(a.gpu orelse return a);
    pf_gpu.begin(st, a.gpu.?, a.trunk);
    return a;
}

/// The processor reads the prompts, whoever writes the answers.
pub fn processor() bool {
    return asked() == .cpu;
}

fn asked() ?Side {
    const v = std.c.getenv("ZINC_PF_SIDE") orelse return if (hal.mac_gpu) .cpu else null; // (measured so on those Macs)
    return std.meta.stringToEnum(Side, std.mem.span(v));
}

const tokens = 64;

fn measure(m: *const Model, st: *State) !Side {
    const gpu = st.gpu orelse return .cpu;
    const w = for (m.layers) |*l| {
        if (l.gdn) |g| if (gpu.find(g.qkv) != null) break g.qkv;
    } else return .cpu;
    const gpa = st.allocator;
    const x = try gpa.alloc(f32, tokens * w.cols);
    defer gpa.free(x);
    for (x, 0..) |*v, i| v.* = (@as(f32, @floatFromInt(i * 37 % 201)) - 100) * 0.01;
    const y = try gpa.alloc(f32, tokens * w.rows);
    defer gpa.free(y);
    const dx = try gpu.allocF32(x.len);
    defer gpu.freeDev(dx);
    const dy = try gpu.allocF32(y.len);
    defer gpu.freeDev(dy);
    try gpu.put(dx, x);
    var t: [2]u64 = @splat(std.math.maxInt(u64)); // the better of two: the first finds cold pages
    for (0..2) |_| {
        const t0 = Gpu.now();
        try gpu.mmDev(w, tokens, dx, dy);
        try hal.Backend.syncStream(gpu.stream);
        t[0] = @min(t[0], Gpu.now() - t0);
        const t1 = Gpu.now();
        st.gpu = null;
        st.matmat(w, tokens, x, y);
        st.gpu = gpu;
        t[1] = @min(t[1], Gpu.now() - t1);
    }
    const s = faster(t[0], t[1]);
    if (!@import("builtin").is_test) std.debug.print("zn: prompts are read on the {s} here: {d} tokens through one matrix took the GPU {d:.1} ms, the processor {d:.1}\n", .{ if (s == .gpu) "GPU" else "processor", tokens, ms(t[0]), ms(t[1]) });
    return s;
}

fn faster(gpu_ns: u64, cpu_ns: u64) Side {
    return if (gpu_ns < cpu_ns) .gpu else .cpu;
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

test "the faster side reads" {
    try std.testing.expectEqual(Side.gpu, faster(5, 9));
    try std.testing.expectEqual(Side.cpu, faster(9, 5));
}

test "Metal: a prompt read by the processor, then written on the GPU: the state goes over whole" {
    if (comptime !hal.metal) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const tiny = @import("testdata.zig");
    const engine = @import("model.zig");
    var ckpt = engine.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(tiny.model);
    var model = try Model.init(gpa, &ckpt, tiny.config);
    defer model.deinit();
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    _ = try engine.offload.upload(gpu, &model, .{ .q8 = false, .classes = false, .reserve = 0 });
    const d = try Dev.init(gpa, gpu, &model);
    defer d.deinit();
    const was = known;
    defer known = was;
    const prompt = [_]u32{ 3, 9, 27, 81, 5, 15, 45, 7, 21, 63, 11, 33 };
    const pool = try engine.Pool.create(gpa, std.testing.io, 2);
    defer pool.destroy();
    var a = try State.init(gpa, &model); // the processor alone, prompt and steps
    defer a.deinit();
    a.pool = pool;
    try @import("prefill.zig").run(&model, &a, &prompt, 5, null, null, null);
    var b = try State.init(gpa, &model);
    defer b.deinit();
    b.pool = pool;
    b.gpu = gpu;
    b.trunk = d;
    known = .cpu;
    try @import("prefill.zig").run(&model, &b, &prompt, 5, null, null, null);
    try std.testing.expect(b.gpu == gpu and b.trunk == d); // (back for the writing)
    for (a.layers, b.layers) |*p, *q| if (p.gdn) |*s| try std.testing.expectEqualSlices(f32, s.s, q.gdn.?.s); // bit for bit
    b.dev = d;
    try d.push(&b);
    for ([_]u32{ 2, 4, 8 }) |id| {
        const want = (try model.step(&a, id, true)).?;
        const got = (try model.step(&b, id, true)).?;
        for (want, got) |v, g| try std.testing.expectApproxEqAbs(v, g, 2e-3 * (1 + @abs(v)));
    }
}
