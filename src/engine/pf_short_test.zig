//! pf_short on the widened tiny model: the prefill it gives is the streamer's within the
//! streamer's own tolerance (xpf_test), with experts run from the cache, uploaded and on the CPU.
const std = @import("std");
const testing = std.testing;
const mz = @import("model.zig");
const bpx = @import("bpx.zig");
const rt = @import("rot_test.zig");
const xpf = @import("xpf.zig");
const xcache = @import("xcache.zig");
const pfs = @import("pf_short.zig");
const kl = @import("kld.zig").kl;
const Gpu = @import("gpu.zig").Gpu;
const Pool = @import("pool.zig").Pool;

const toks = [_]u32{ 7, 231, 101, 88, 175, 303, 257, 283, 173, 28, 34, 9, 140, 66 };

test "a short turn beside the cache: the streamed prefill's logits, no ring, the cache as it was" {
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var ck = mz.Checkpoint.init(gpa);
    defer ck.deinit();
    try ck.addSafetensors(try rt.widen(a));
    var m = try mz.Model.init(gpa, &ck, try rt.wideConfig(a));
    defer m.deinit();
    const c = &m.cfg;
    const l = bpx.Layout.forModel(&m);
    const file = try a.alignedAlloc(u8, .fromByteUnits(4096), l.fileBytes());
    var sink: bpx.MemSink = .{ .bytes = file };
    _ = try bpx.fillRot(gpa, null, &m, null, @import("rot.zig").default_seed, false, &sink, null);
    try bpx.attach(&m, file);
    _ = try @import("offload.zig").upload(gpu, &m, .{ .reserve = 0 });
    const dev = try mz.devstep.Dev.init(gpa, gpu, &m);
    defer dev.deinit();
    const pool = try Pool.create(gpa, testing.io, 2);
    defer pool.destroy();
    defer xpf.Opts.override = null;
    defer pfs.override = null;
    const L = m.layers.len;
    const sb = xcache.XCache.slotBytesBits(c.hidden_size, c.moe_inter, .{ 3, 4 });
    if (dev.xc) |x| x.deinit();
    dev.xc = null;
    dev.xc = (try xcache.XCache.init(gpa, gpu, L, c.num_experts, c.hidden_size, c.moe_inter, 2 * L * sb, c.top_k, .{ .bits = .{ 3, 4 } })).?;
    const xc = dev.xc.?;
    if (m.layers[0].moe.bp.?.rot != null) xc.rot = try @import("xrot.zig").XRot.init(gpa, gpu, c.hidden_size, c.moe_inter) orelse return error.SkipZigTest;

    const Run = struct {
        fn go(al: std.mem.Allocator, g: *Gpu, d: *mz.devstep.Dev, mo: *mz.Model, p: *Pool, decode: bool) ![]f32 {
            var st = try mz.State.init(testing.allocator, mo);
            defer st.deinit();
            st.gpu = g;
            st.trunk = d;
            st.pool = p;
            const r = try al.dupe(f32, (try mo.prefill(&st, &toks, true, null)).?);
            if (decode) { // the cache's slots filled the way decode fills them
                try d.push(&st);
                st.dev = d;
                for ([_]u32{ 42, 7, 99 }) |t| _ = try d.step(mo, &st, t, true, null);
                st.dev = null;
                try d.pull(&st);
            }
            return r;
        }
    };
    pfs.override = 0;
    xpf.Opts.override = .{ .min_tokens = 1000 }; // the CPU's experts, and the slots filled
    const cpu = try Run.go(a, gpu, dev, &m, pool, true);
    var first: ?[]f32 = null; // the streamer's logits: the same bits whatever carries them
    for ([_]bool{ true, false, true }, [_]bool{ false, false, true }) |pin, map| {
        if (dev.xpf) |x| x.deinit();
        dev.xpf = null;
        xpf.Opts.override = .{ .min_tokens = 4, .piece = 5, .mb = 64, .cpu = 0.5, .adapt = false, .pin = pin, .map = map };
        pfs.override = 0;
        const streamed = try Run.go(a, gpu, dev, &m, pool, false);
        try testing.expectEqual(map, dev.xpf.?.map.host_ptr != null);
        if (first) |f| try testing.expectEqualSlices(f32, f, streamed) else first = streamed;
        pfs.override = 64;
        const mapped = xc.region.mapped;
        const slot_of = try a.dupe(i32, xc.s.slot_of);
        const uses = xc.uses;
        for ([_]f64{ 0.05, 3, 1e4 }) |k| { // a quick CPU, a slow one, one that gets nothing
            dev.xpf.?.cpu_k = k;
            const was = pfs.counts;
            const got = try Run.go(a, gpu, dev, &m, pool, false);
            const n = [3]u64{ pfs.counts[0] - was[0], pfs.counts[1] - was[1], pfs.counts[2] - was[2] };
            const e = [2]f64{ kl(cpu, got), kl(streamed, got) };
            std.debug.print("short turn, {s}, cpu_k {d}: {d} from the cache, {d} uploaded, {d} on the CPU; KL {e:.2} vs CPU experts, {e:.2} vs streamed\n", .{ if (map) "mapped" else if (dev.xpf.?.reg != null) "in place" else "staged", k, n[0], n[1], n[2], e[0], e[1] });
            try testing.expect(n[0] > 0);
            try testing.expectEqual(k < 1, n[1] == 0);
            try testing.expectEqual(k > 100, n[2] == 0);
            try testing.expect(e[0] < 1e-9 and e[1] < 1e-9);
            try testing.expectEqual(@as(@TypeOf(dev.xpf.?.ring), 0), dev.xpf.?.ring);
            try testing.expectEqual(@as(?u64, null), xpf.lean);
        }
        // decode's cache: the same slots, memory and counts
        try testing.expectEqual(mapped, xc.region.mapped);
        try testing.expectEqualSlices(i32, slot_of, xc.s.slot_of);
        try testing.expectEqual(uses, xc.uses);
        // the streamer afterwards, its work buffers at full size again: the same bits
        pfs.override = 0;
        dev.xpf.?.cpu_k = 1;
        try testing.expectEqualSlices(f32, streamed, try Run.go(a, gpu, dev, &m, pool, false));
    }
    try testing.expect(!gpu.failed);
}
