//! Speculative rounds on the GPU-resident trunk (verify_dev.zig), on the tiny model.
const std = @import("std");
const KvCodec = @import("../../models/qwen4/state.zig").KvCodec;
pub const testing = std.testing;
const hal = @import("../../hardware/hal.zig");
const Gpu = @import("../../hardware/gpu.zig").Gpu;
const offload = @import("../../experts/loading/offload.zig");
const model_zig = @import("../../models/qwen4/model.zig");
const devstep = @import("../../text_generation/one_step/devstep.zig");
const verify_dev = @import("verify_dev.zig");
const gdn_round = @import("../../attention/linear/gdn_round.zig");
const session_zig = @import("../../chats/session.zig");
pub const Session = session_zig.Session;
const tiny = @import("../../../tests/testdata.zig");
const pc = @import("../../../operating_systems/pc.zig");
const env_unset = struct {
    extern "c" fn unsetenv(name: [*:0]const u8) c_int;
}.unsetenv;
pub fn saveEvict() ?[*:0]const u8 {
    return std.c.getenv("ZINC_SPEC_EVICT");
}
pub fn restoreEvict(saved: ?[*:0]const u8) void {
    if (saved) |v| _ = pc.setenv("ZINC_SPEC_EVICT", v, 1) else _ = env_unset("ZINC_SPEC_EVICT");
}

pub const Rig = struct {
    gpu: *Gpu,
    ckpt: model_zig.Checkpoint,
    model: model_zig.Model,

    pub fn init(r: *Rig, gpa: std.mem.Allocator) !void {
        r.gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
        errdefer r.gpu.deinit();
        r.ckpt = model_zig.Checkpoint.init(gpa);
        errdefer r.ckpt.deinit();
        try r.ckpt.addSafetensors(tiny.model);
        r.model = try model_zig.Model.init(gpa, &r.ckpt, tiny.config);
        errdefer r.model.deinit();
        // (a failed test that leaks hangs the test runner printing the leaks)
        _ = offload.upload(r.gpu, &r.model, .{ .reserve = 0 }) catch return error.SkipZigTest;
    }

    pub fn deinit(r: *Rig) void {
        r.model.deinit();
        r.ckpt.deinit();
        r.gpu.deinit();
    }

    pub fn session(r: *Rig, gpa: std.mem.Allocator, dev: *devstep.Dev) !Session {
        var s = try Session.init(gpa, &r.model, null);
        s.st.gpu = r.gpu;
        s.st.dev = dev;
        s.st.trunk = dev;
        return s;
    }
};

test "speculative rounds on the device trunk give plain device decoding's tokens" {
    const saved = saveEvict();
    defer restoreEvict(saved);
    _ = pc.setenv("ZINC_SPEC_EVICT", "0", 1); // these pin fixed depths' shapes; pricing is covered in spec_sel_test
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa);
    defer rig.deinit();
    const dev = try devstep.Dev.init(gpa, rig.gpu, &rig.model);
    defer dev.deinit();
    defer devstep.gpu_attn = false;
    var mtp: session_zig.TinyMtp = undefined;
    try mtp.init(gpa, &rig.model);
    defer mtp.deinit(gpa);

    const prompts = [_][]const u32{ &.{ 11, 22, 33, 44, 55 }, &.{ 3, 141, 59, 26, 5, 35, 89, 79, 32, 38, 46, 264 }, &.{200} };
    defer gdn_round.snap = null;
    for ([_]bool{ false, true }) |old| for ([_]bool{ false, true }) |ga| {
        gdn_round.snap = old;
        devstep.gpu_attn = ga;
        for (prompts) |prompt| {
            var plain = try rig.session(gpa, dev);
            defer plain.deinit();
            const free_run = try plain.generate(gpa, prompt, 20, null, .{});
            defer gpa.free(free_run);
            try testing.expect(free_run.len >= 4);
            for ([_]?u32{ null, free_run[2] }) |stop| {
                for ([_]usize{ 2, 3, 20 }) |max_tokens| {
                    const want = try plain.generate(gpa, prompt, max_tokens, stop, .{});
                    defer gpa.free(want);
                    for (1..5) |depth| {
                        for ([_]bool{ false, true }) |oracle| {
                            var o: session_zig.OracleMtp = .{ .inner = mtp.drafter.drafter(), .continuation = free_run, .prompt_len = prompt.len, .vocab = @intCast(rig.model.cfg.vocab_size) };
                            var s = try rig.session(gpa, dev);
                            defer s.deinit();
                            s.st.prefill_chunk = 5;
                            var profile: model_zig.DecodeProfile = .{};
                            s.decode_profile = &profile;
                            s.speculative = .{ .drafter = if (oracle) o.drafter() else mtp.drafter.drafter(), .max_draft = depth };
                            const got = try s.generate(gpa, prompt, max_tokens, stop, .{});
                            defer gpa.free(got);
                            try testing.expectEqualSlices(u32, want, got);
                            try testing.expectEqualSlices(u32, plain.history.items, s.history.items);
                            try testing.expectEqual(plain.st.pos, s.st.pos);
                            try testing.expectEqual(plain.truncated, s.truncated);
                            try testing.expectEqual(s.history.items.len - 1, mtp.head.state.pos);
                            const stats = s.spec_stats;
                            try testing.expectEqual(stats.rounds, stats.draft.rounds + stats.no_draft.rounds);
                            try testing.expectEqual(stats.rounds, profile.device_calls);
                            try testing.expectEqual(0, profile.host_calls);
                            try testing.expectEqual(0, stats.save_bytes);
                            if (oracle and max_tokens == 20 and stop == null) {
                                try testing.expect(stats.accepted > 0 and stats.accepted < stats.drafted);
                                try testing.expect(profile.device_save_bytes > 0);
                                try testing.expectEqual(old, profile.device_restore_bytes > 0); // no copies without ZINC_GDN_SNAP
                            }
                        }
                    }
                }
            }
        }
    };
    try testing.expect(dev.vf != null); // rounds ran on the device
    try testing.expect(!rig.gpu.failed);
}

test "a cut-back round, or a tree's kept branch, leaves the state of a round of only the kept tokens" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa);
    defer rig.deinit();
    defer devstep.gpu_attn = false;
    devstep.gpu_attn = true;
    const m = &rig.model;
    const gsz = m.cfg.idx_group;
    const toks = [_]u32{ 17, 250, 99, 4 };
    const alt = [_]u32{ 17, 201, 202 }; // a second branch from the same root
    // start positions on every offset in an index group, so cuts straddle a group's close;
    // a chain, and a two-branch tree keeping either branch (modes 1, 2). A tree's PLE step
    // runs on the host, a chain's on the device where it can: the last bits differ, so the
    // trees are held to a chain with the host step, and mode 3 is that chain cut back
    const round_dev = @import("round_dev.zig");
    const ple_was = round_dev.ple_gpu;
    defer round_dev.ple_gpu = ple_was;
    defer gdn_round.snap = null;
    for ([_]bool{ false, true }) |old| for (0..gsz) |o| for (0..4) |mode| for ([_]KvCodec{ .bf16, .nvfp4 }) |codec| {
        gdn_round.snap = old;
        round_dev.ple_gpu = mode == 0;
        for ([_]usize{ 1, 2, 3 }) |kept| {
            var devs: [2]*devstep.Dev = undefined;
            var sts: [2]model_zig.State = undefined;
            for (&devs, &sts) |*d, *st| {
                d.* = try devstep.Dev.init(gpa, rig.gpu, m);
                st.* = try model_zig.State.init(gpa, m);
                st.kv_codec = codec;
                st.gpu = rig.gpu;
                st.trunk = d.*;
                st.prefill_chunk = 4;
                var prompt: [12]u32 = undefined;
                for (&prompt, 0..) |*t, i| t.* = @intCast(31 + 7 * i);
                _ = try m.prefill(st, prompt[0 .. 8 + o], false, null);
                try d.*.push(st);
                st.dev = d.*;
                _ = try m.step(st, 5, false); // builds the attention mirror
            }
            defer for (&devs, &sts) |d, *st| {
                st.deinit();
                d.deinit();
            };
            const V = m.cfg.vocab_size;
            const W = sts[0].streams.len;
            var logits: [6 * 320]f32 = undefined;
            const rows = try gpa.alloc(f32, 6 * W);
            defer gpa.free(rows);
            // a: three tokens (or two branches of three), cut to `kept`; b: only the kept ones
            const nodes = toks[0..3].* ++ alt;
            const path: []const u32 = if (mode == 2) &alt else toks[0..3];
            if (mode == 0 or mode == 3) {
                try verify_dev.run(m, &sts[0], devs[0], toks[0..3], &.{3}, logits[0 .. 3 * V], rows);
            } else try verify_dev.run(m, &sts[0], devs[0], &nodes, &.{ 3, 3 }, logits[0 .. 6 * V], rows);
            try verify_dev.keep(m, &sts[0], devs[0], if (mode == 2) 1 else 0, path, kept);
            if (mode == 2) @memcpy(rows[0 .. 3 * W], rows[3 * W ..][0 .. 3 * W]);
            try verify_dev.run(m, &sts[1], devs[1], path[0..kept], &.{kept}, logits[0 .. kept * V], null);
            try verify_dev.keep(m, &sts[1], devs[1], 0, path[0..kept], kept);
            const exact = kept > 1; // one token takes the matvec, not the batched multiply
            try expectSameState(&sts[0], &sts[1], devs, exact);
            try expectMirror(&sts[0], devs[0]);
            // and both step on alike
            devs[0].want_streams = true;
            const la = try gpa.dupe(f32, (try m.step(&sts[0], 9, true)).?);
            defer gpa.free(la);
            const lb = (try m.step(&sts[1], 9, true)).?;
            for (la, lb) |x, y| try testing.expectApproxEqAbs(x, y, if (exact) 0 else 1e-4 * (1 + @abs(x)));
            // the streams an MTP head reads are a host step's: each round row, then the step's
            var cpu: [2]model_zig.State = undefined;
            for (&cpu) |*c| {
                c.* = try model_zig.State.init(gpa, m);
                c.kv_codec = codec;
                for (0..8 + o) |t| _ = try m.step(c, @intCast(31 + 7 * t), false);
                _ = try m.step(c, 5, false);
            }
            defer for (&cpu) |*c| c.deinit();
            for (path, 0..) |t, i| {
                _ = try m.step(&cpu[0], t, false);
                try near(cpu[0].streams, rows[i * W ..][0..W], false);
            }
            for (path[0..kept]) |t| _ = try m.step(&cpu[1], t, false);
            _ = try m.step(&cpu[1], 9, false);
            try near(cpu[1].streams, sts[0].streams, false);
        }
    };
    try testing.expect(!rig.gpu.failed);
}

test "a round's PLE step on the GPU under CUDA: the host step's bits, after a cut back too" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa);
    defer rig.deinit();
    if (hal.api != .cuda or hal.hip or hal.metal) return error.SkipZigTest;
    defer devstep.gpu_attn = false;
    devstep.gpu_attn = true;
    const m = &rig.model;
    const round_dev = @import("round_dev.zig");
    const ple_was = round_dev.ple_gpu;
    defer round_dev.ple_gpu = ple_was;

    var devs: [2]*devstep.Dev = undefined;
    var sts: [2]model_zig.State = undefined;
    for (&devs, &sts) |*d, *st| {
        d.* = try devstep.Dev.init(gpa, rig.gpu, m);
        st.* = try model_zig.State.init(gpa, m);
        st.gpu = rig.gpu;
        st.trunk = d.*;
        st.prefill_chunk = 4;
        var prompt: [12]u32 = undefined;
        for (&prompt, 0..) |*t, i| t.* = @intCast(31 + 7 * i);
        _ = try m.prefill(st, &prompt, false, null);
        try d.*.push(st);
        st.dev = d.*;
        _ = try m.step(st, 5, false);
    }
    defer for (&devs, &sts) |d, *st| {
        st.deinit();
        d.deinit();
    };
    const V = m.cfg.vocab_size;
    const W = sts[0].streams.len;
    const toks = [_]u32{ 17, 250, 99, 4, 201, 202, 8, 61 };
    var logits: [2][8 * 320]f32 = undefined;
    var rows: [2][]f32 = undefined;
    for (&rows) |*r| r.* = try gpa.alloc(f32, 8 * W);
    defer for (rows) |r| gpa.free(r);
    // rounds of 1, 3 and 8 rows, each cut back to `kept`, then more on what is left
    for ([_]usize{ 1, 3, 8, 3, 8 }, [_]usize{ 1, 2, 5, 3, 8 }) |n, kept| {
        for (0..2) |k| {
            round_dev.ple_gpu = k == 1;
            try verify_dev.run(m, &sts[k], devs[k], toks[0..n], &.{n}, logits[k][0 .. n * V], rows[k][0 .. n * W]);
            try verify_dev.keep(m, &sts[k], devs[k], 0, toks[0..n], kept);
        }
        try testing.expectEqualSlices(u32, @ptrCast(rows[0][0 .. n * W]), @ptrCast(rows[1][0 .. n * W]));
        try testing.expectEqualSlices(u32, @ptrCast(logits[0][0 .. n * V]), @ptrCast(logits[1][0 .. n * V]));
        for (sts[0].layers, sts[1].layers) |*a, *b| if (a.ple) |*x| {
            try testing.expectEqual(x.next, b.ple.?.next);
            try testing.expectEqualSlices(u32, x.hist, b.ple.?.hist);
            try testing.expectEqualSlices(u32, @ptrCast(x.ring), @ptrCast(b.ple.?.ring));
        };
    }
    try testing.expect(!rig.gpu.failed);
}

/// Host KV, index groups, PLE and the device GDN state of a and b agree.
pub fn expectSameState(a: *model_zig.State, b: *model_zig.State, devs: [2]*devstep.Dev, exact: bool) !void {
    try testing.expectEqual(a.pos, b.pos);
    for (a.layers, b.layers, devs[0].gdn, devs[1].gdn) |*la, *lb, ga, gb| {
        if (la.attn) |*x| {
            const y = &lb.attn.?;
            for ([_]*const @TypeOf(x.k){ &x.k, &x.v, &x.k4, &x.v4, &x.groups }, [_]*const @TypeOf(x.k){ &y.k, &y.v, &y.k4, &y.v4, &y.groups }) |r, s| {
                try testing.expectEqual(r.len, s.len);
                for (0..r.len) |t| if (exact) try testing.expectEqualSlices(u8, r.row(t), s.row(t));
            }
            try testing.expectEqual(x.tail_n, y.tail_n);
            if (x.tail_n > 0) try testing.expectEqualSlices(i64, &x.tail_pos3, &y.tail_pos3);
            try near(x.tail, y.tail, exact);
        }
        if (la.ple) |*x| {
            const y = &lb.ple.?;
            try testing.expectEqualSlices(u32, x.hist, y.hist);
            try testing.expectEqual(x.next, y.next);
            try near(x.ring, y.ring, exact);
        }
        if (ga) |x| {
            const g = la.gdn.?;
            const sa = try testing.allocator.alloc(f32, 2 * (g.s.len + g.hist.len));
            defer testing.allocator.free(sa);
            const n = g.s.len + g.hist.len;
            try devs[0].gpu.get(sa[0..g.s.len], x.s);
            try devs[0].gpu.get(sa[g.s.len..n], x.hist);
            try devs[1].gpu.get(sa[n..][0..g.s.len], gb.?.s);
            try devs[1].gpu.get(sa[n + g.s.len ..], gb.?.hist);
            try near(sa[0..n], sa[n..], exact);
        }
    }
}

pub fn near(x: []const f32, y: []const f32, exact: bool) !void {
    if (exact) return testing.expectEqualSlices(u32, @ptrCast(x), @ptrCast(y));
    for (x, y) |p, q| try testing.expectApproxEqAbs(p, q, 2e-3 * (1 + @abs(p)));
}

/// The attention mirror holds the host's rows, groups and open group.
pub fn expectMirror(st: *const model_zig.State, d: *devstep.Dev) !void {
    const a = d.ad.?;
    try testing.expect(!a.stale and a.pos == st.pos);
    var buf: [4096]u8 align(4) = undefined;
    for (st.layers, a.layers) |*ls, l| if (l) |x| {
        const as = &ls.attn.?;
        const nv4 = st.kv_codec == .nvfp4;
        for ([_]*const @TypeOf(as.k){ if (nv4) &as.k4 else &as.k, if (nv4) &as.v4 else &as.v, &as.groups }, [_]hal.DevPtr{ x.k, x.v, x.g }) |r, p| {
            for (0..r.len) |t| {
                const got = buf[0..r.row_bytes];
                try hal.Backend.download(got, p + t * r.row_bytes, d.gpu.stream);
                try hal.Backend.syncStream(d.gpu.stream);
                try testing.expectEqualSlices(u8, r.row(t), got);
            }
        }
        const tail = std.mem.bytesAsSlice(f32, buf[0 .. as.tail.len * 4]);
        try hal.Backend.download(buf[0 .. as.tail.len * 4], x.tail, d.gpu.stream);
        try hal.Backend.syncStream(d.gpu.stream);
        for (as.tail, tail) |p, q| try testing.expectEqual(p, q);
    };
}

test "verify maxTokens is the smallest PLE ring in frames, at least 1" {
    const gpa = testing.allocator;
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(tiny.model);
    var m = try model_zig.Model.init(gpa, &ckpt, tiny.config);
    defer m.deinit();
    var st = try model_zig.State.init(gpa, &m);
    defer st.deinit();
    const W = st.streams.len;
    // every PLE layer's ring, in frames of streams.len; 1 when there is none
    var frames: usize = std.math.maxInt(usize);
    for (st.layers) |*ls| if (ls.ple) |ps| {
        frames = @min(frames, ps.ring.len / W);
    };
    try testing.expectEqual(@max(frames, 1), verify_dev.Verify.maxTokens(&st));
    // shrink the ring in place: maxTokens follows (a rejected token must not overwrite a kept slot)
    for (st.layers) |*ls| if (ls.ple) |*ps| {
        ps.ring = ps.ring[0 .. 2 * W];
    };
    try testing.expectEqual(@as(usize, 2), verify_dev.Verify.maxTokens(&st));
    // no PLE layer at all: usize max (no cap from this rule)
    for (st.layers) |*ls| ls.ple = null;
    try testing.expectEqual(std.math.maxInt(usize), verify_dev.Verify.maxTokens(&st));
}

test "verify keepTail copies the tail into its token's slot only" {
    const gpa = testing.allocator;
    const alloc = gpa;
    const v = try alloc.create(verify_dev.Verify);
    defer alloc.destroy(v);
    const cap = 4;
    const D = 3;
    v.* = .{ .arena = .init(alloc), .cap = cap, .gdn = &.{}, .attn = &.{}, .ple = &.{} };
    defer v.arena.deinit();
    const aa = v.arena.allocator();
    v.attn = try aa.alloc(?verify_dev.AttnSave, 2);
    v.attn[0] = .{ .tails = try aa.alloc(f32, cap * D) };
    v.attn[1] = null;
    @memset(v.attn[0].?.tails, 0);
    const tail = [_]f32{ 9, 8, 7 };
    v.keepTail(0, 2, &tail);
    try testing.expectEqualSlices(f32, &tail, v.attn[0].?.tails[2 * D ..][0..D]);
    for (v.attn[0].?.tails[0 .. 2 * D]) |x| try testing.expectEqual(@as(f32, 0), x);
    for (v.attn[0].?.tails[3 * D ..]) |x| try testing.expectEqual(@as(f32, 0), x);
}

test "speculative turns replay the device step's graphs rather than record them again" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa);
    defer rig.deinit();
    const dev = try devstep.Dev.init(gpa, rig.gpu, &rig.model);
    defer dev.deinit();
    defer devstep.gpu_attn = false;
    devstep.gpu_attn = true;
    var mtp: session_zig.TinyMtp = undefined;
    try mtp.init(gpa, &rig.model);
    defer mtp.deinit(gpa);
    mtp.head.useGpu(rig.gpu); // as gen and serve run it
    const prompt = [_]u32{ 11, 22, 33, 44, 55 };
    var plain = try rig.session(gpa, dev);
    defer plain.deinit();
    const cont = try plain.generate(gpa, &prompt, 24, null, .{});
    defer gpa.free(cont);
    var o: session_zig.OracleMtp = .{ .inner = mtp.drafter.drafter(), .continuation = cont, .prompt_len = prompt.len, .vocab = @intCast(rig.model.cfg.vocab_size) };
    var growth: [3]u64 = undefined;
    for (&growth) |*g| { // the same turn again
        const rr = rig.gpu.rerecords;
        o.round = 0;
        var s = try rig.session(gpa, dev);
        defer s.deinit();
        s.speculative = .{ .drafter = o.drafter(), .max_draft = 2 };
        gpa.free(try s.generate(gpa, &prompt, 24, null, .{}));
        g.* = rig.gpu.rerecords - rr;
    }
    // a gate that pauses drafting (the prose fallback): device steps between batched
    // rounds, the same tokens, and the steps' graphs replay
    var gated: [3]u64 = undefined;
    for (&gated) |*gr| {
        const rr = rig.gpu.rerecords;
        const rp = rig.gpu.replays;
        var g = try rig.session(gpa, dev);
        defer g.deinit();
        g.speculative = .{ .drafter = mtp.drafter.drafter(), .max_draft = 2, .min_accept = 0.99, .pause = 3 };
        const got = try g.generate(gpa, &prompt, 24, null, .{});
        defer gpa.free(got);
        try testing.expectEqualSlices(u32, cont, got);
        try testing.expect(g.spec_stats.drafted > 0 and g.spec_stats.drafted < g.spec_stats.rounds); // paused rounds draft nothing
        if (rig.gpu.graphs_on) try testing.expect(rig.gpu.replays > rp);
        gr.* = rig.gpu.rerecords - rr;
    }
    // an adaptive depth (spec.Depth): the same tokens whatever depths it picks
    for ([_]bool{ true, false }) |oracle| {
        o.round = 0;
        var a = try rig.session(gpa, dev);
        defer a.deinit();
        a.speculative = .{ .drafter = if (oracle) o.drafter() else mtp.drafter.drafter(), .max_draft = 4, .adapt = true };
        const got = try a.generate(gpa, &prompt, 24, null, .{});
        defer gpa.free(got);
        try testing.expectEqualSlices(u32, cont, got);
        try testing.expect(a.spec_stats.drafted > 0 and a.spec_depth.rounds > 0);
    }
    std.debug.print("gated turns, graph re-records: {any}\n", .{gated});
    if (rig.gpu.graphs_on) try testing.expect(gated[2] <= 2);
    std.debug.print("speculative turns, graph re-records: {any}\n", .{growth});
    if (rig.gpu.graphs_on) try testing.expect(growth[2] <= 2);
    try testing.expect(!rig.gpu.failed);
}

test "launches and round trips: a round against a device step" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa);
    defer rig.deinit();
    const dev = try devstep.Dev.init(gpa, rig.gpu, &rig.model);
    defer dev.deinit();
    defer devstep.gpu_attn = false;
    devstep.gpu_attn = true;
    const prompt = [_]u32{ 11, 22, 33, 44, 55 };
    var plain = try rig.session(gpa, dev);
    defer plain.deinit();
    const cont = try plain.generate(gpa, &prompt, 40, null, .{});
    defer gpa.free(cont);
    const g = rig.gpu;
    var l0 = g.launches;
    var t0 = g.trips;
    gpa.free(try plain.generate(gpa, &prompt, 40, null, .{}));
    const sl = (g.launches - l0) / 40;
    const strips = (g.trips - t0) / 40;
    var mtp: session_zig.TinyMtp = undefined;
    try mtp.init(gpa, &rig.model);
    defer mtp.deinit(gpa);
    mtp.head.useGpu(rig.gpu);
    var o: session_zig.OracleMtp = .{ .inner = mtp.drafter.drafter(), .continuation = cont, .prompt_len = prompt.len, .vocab = @intCast(rig.model.cfg.vocab_size) };
    for (0..2) |_| { // the second turn replays what the first recorded
        var s = try rig.session(gpa, dev);
        defer s.deinit();
        s.speculative = .{ .drafter = o.drafter(), .max_draft = 2 };
        o.round = 0;
        l0 = g.launches;
        t0 = g.trips;
        const r0 = g.replays;
        const rr = g.rerecords;
        const got = try s.generate(gpa, &prompt, 40, null, .{});
        defer gpa.free(got);
        try testing.expectEqualSlices(u32, cont, got);
        const r = s.spec_stats.rounds;
        const hd = s.spec_stats.head_trips;
        std.debug.print("tiny, a round of up to 3 tokens: {d} launches, {d} trips ({d} the MTP head's; {d} replays, {d} re-records over {d} rounds); a device step: {d} launches, {d} trips\n", .{ (g.launches - l0) / r, (g.trips - t0) / r, hd / r, g.replays - r0, g.rerecords - rr, r, sl, strips });
    }
}

test "k_top takes what the sampler's top_k takes: the best first, ties the lower id, NaN and -inf never" {
    if (hal.metal or hal.vulkan()) return error.SkipZigTest; // (no kernel there: the server keeps the rows)
    const gpa = testing.allocator;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    var d: @import("../../text_generation/one_step/devstep.zig").Dev = undefined;
    d.gpu = gpu;
    d.k_top = null;
    const V = 70_001;
    const rows = 4;
    const x = try gpa.alloc(f32, rows * V);
    defer gpa.free(x);
    var prng = std.Random.DefaultPrng.init(9);
    const rnd = prng.random();
    for (x) |*v| v.* = @round(rnd.floatNorm(f32) * 4) / 4; // ties all the way down
    for (0..200) |_| x[rnd.uintLessThan(usize, V)] = std.math.nan(f32);
    // row 1: equal best ones in other blocks and the last id; row 2: fewer than K; row 3: none
    for ([_]usize{ 0, 1023, 1024, 40_000, V - 1 }) |i| x[V + i] = 99;
    @memset(x[2 * V ..][0 .. 2 * V], -std.math.inf(f32));
    for ([_]usize{ 70_000, 5, 33_000 }) |i| x[2 * V + i] = 1;
    x[2 * V + 6] = std.math.nan(f32);
    x[3 * V + 1] = std.math.nan(f32);
    const top_most = @import("round_dev.zig").top_most;
    const dx = try gpu.allocF32(rows * V);
    defer gpu.freeDev(dx);
    const part = try gpu.allocF32(rows * @import("round_dev.zig").argmax_split * top_most * 2);
    defer gpu.freeDev(part);
    const out = try gpu.allocF32(rows * top_most * 2);
    defer gpu.freeDev(out);
    try gpu.put(dx, x);
    const order = try gpa.alloc(u32, V);
    defer gpa.free(order);
    var got: [rows * top_most * 2]f32 = undefined;
    for ([_]usize{ 1, 20, top_most }) |K| {
        try @import("round_dev.zig").top(&d, dx, V, rows, K, part, out);
        try gpu.get(got[0 .. rows * K * 2], out);
        for (0..rows) |r| {
            const row: []f32 = x[r * V ..][0..V];
            var m: usize = 0;
            for (row, 0..) |v, id| if (!std.math.isNan(v) and v != -std.math.inf(f32)) {
                order[m] = @intCast(id);
                m += 1;
            };
            std.mem.sort(u32, order[0..m], row, struct {
                fn better(rw: []f32, a: u32, b: u32) bool {
                    return rw[a] > rw[b] or (rw[a] == rw[b] and a < b);
                }
            }.better);
            for (0..K) |k| {
                const e = got[(r * K + k) * 2 ..][0..2];
                if (k < m) {
                    try testing.expectEqual(order[k], @as(u32, @bitCast(e[1])));
                    try testing.expectEqual(row[order[k]], e[0]);
                } else try testing.expectEqual(-std.math.inf(f32), e[0]);
            }
        }
    }
}

test "k_argmax picks what sampler.argmax picks: ties, NaN, infinities, empty rows" {
    const sampler = @import("../../text_generation/choosing_words/sampler.zig");
    const gpu = Gpu.init(testing.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    const V = 5000;
    const rows = 6;
    var x: [rows * V]f32 = undefined;
    var prng = std.Random.DefaultPrng.init(0xa9a);
    for (&x) |*v| v.* = prng.random().floatNorm(f32);
    x[3] = 9; // a tie: the first wins
    x[4000] = 9;
    for (x[V..][0..V], 0..) |*v, i| v.* = if (i % 3 == 0) std.math.nan(f32) else -std.math.inf(f32);
    @memset(x[2 * V ..][0..V], -std.math.inf(f32));
    x[3 * V + 77] = std.math.inf(f32);
    x[3 * V + 900] = std.math.inf(f32);
    x[4 * V + 10] = std.math.nan(f32);
    @memset(x[5 * V ..][0..V], 0);
    x[5 * V + 4999] = -0.0;
    const dx = try gpu.allocF32(x.len);
    defer gpu.freeDev(dx);
    const di = try gpu.allocF32(rows);
    defer gpu.freeDev(di);
    try gpu.put(dx, &x);
    const part = try gpu.allocF32(rows * 64);
    defer gpu.freeDev(part);
    var d: devstep.Dev = undefined;
    d.gpu = gpu;
    d.k_argmax = null;
    try @import("round_dev.zig").argmax(&d, dx, V, rows, part, di);
    var got: [rows]f32 = undefined;
    try gpu.get(&got, di);
    for (0..rows) |r| try testing.expectEqual(sampler.argmax(x[r * V ..][0..V]), @as(u32, @bitCast(got[r])));
}

// A round no drafter consumes streams from (lookup: no accept hook) must not pay the
// final-streams download: st.streams stays as it was (main overwrote it with the last
// row, one full sync per round for data nobody reads). Tokens stay plain's.
test "rounds without a streams consumer do not publish st.streams" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa);
    defer rig.deinit();
    const dev = try devstep.Dev.init(gpa, rig.gpu, &rig.model);
    defer dev.deinit();
    defer devstep.gpu_attn = false;
    devstep.gpu_attn = true;
    const prompt: [60]u32 = @splat(305); // lookup drafts and accepts here
    var plain = try rig.session(gpa, dev);
    defer plain.deinit();
    const want = try plain.generate(gpa, &prompt, 24, null, .{});
    defer gpa.free(want);
    var s = try rig.session(gpa, dev);
    defer s.deinit();
    s.lookup = try @import("../spec.zig").Lookup.init(gpa, 8, .{ .min_match = 1 });
    gpa.free(try s.generate(gpa, &prompt, 4, null, .{})); // warm the round graphs
    // one round by hand, st.streams sentinel-marked
    const m = &rig.model;
    const V = m.cfg.vocab_size;
    var logits: [9 * 320]f32 = undefined;
    const toks = [_]u32{ 305, 305, 305, 305, 305 };
    for (s.st.streams) |*x| x.* = 777;
    try verify_dev.run(m, &s.st, dev, &toks, &.{5}, logits[0 .. 5 * V], null);
    try verify_dev.keep(m, &s.st, dev, 0, &toks, 5);
    for (s.st.streams) |x| try testing.expectEqual(@as(f32, 777), x);
    // and the session path still gives plain's tokens
    const got = try s.generate(gpa, &prompt, 24, null, .{});
    defer gpa.free(got);
    try testing.expectEqualSlices(u32, want, got);
    try testing.expect(s.spec_stats.drafted > 0);
    try testing.expect(!rig.gpu.failed);
}

// The round's host downloads (streams, router x + logits) ride the handoff kernels:
// their buffers are page-locked (Verify.pinned). Main downloaded into pageable memory
// (two stream syncs a get, plus an unwatched async copy of x): hand.gets stayed 0 here.
test "round downloads ride the handoff kernels" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.init(gpa);
    defer rig.deinit();
    const dev = try devstep.Dev.init(gpa, rig.gpu, &rig.model);
    defer dev.deinit();
    defer devstep.gpu_attn = false;
    devstep.gpu_attn = true;
    const m = &rig.model;
    const V = m.cfg.vocab_size;
    var s = try rig.session(gpa, dev);
    defer s.deinit();
    const prompt = [_]u32{ 11, 22, 33, 44, 55 };
    _ = try m.prefill(&s.st, &prompt, false, null);
    try dev.push(&s.st);
    s.st.dev = dev;
    var logits: [5 * 320]f32 = undefined;
    var rows: [5 * 192]f32 = undefined;
    const toks = [_]u32{ 17, 250, 99, 4, 201 };
    try verify_dev.run(m, &s.st, dev, &toks, &.{5}, logits[0 .. 5 * V], rows[0..]); // warm-up (graphs, pins)
    try verify_dev.keep(m, &s.st, dev, 0, &toks, 5);
    if (!rig.gpu.hand.mapped(dev.vf.?.ch.xs) or dev.vf.?.pinned[1].host_ptr == null) return error.SkipZigTest; // no slot free: copies, as main
    const g0 = rig.gpu.hand.gets;
    try verify_dev.run(m, &s.st, dev, &toks, &.{5}, logits[0 .. 5 * V], rows[0..]);
    try verify_dev.keep(m, &s.st, dev, 0, &toks, 5);
    try testing.expect(rig.gpu.hand.gets > g0);
    try testing.expect(!rig.gpu.failed);
}

test {
    _ = @import("verify_drafters_test.zig");
}
