//! Tests of qch_train.zig.
const std = @import("std");
const engine = @import("../../../engine/models/qwen4/model.zig");
const load = @import("../server/load.zig");
const kld = @import("kld.zig");
const fit = @import("../../../model_files/training/qch_fit.zig");
const Net = @import("../../../model_files/training/qch.zig").Net;
const Mat = @import("../../../engine/hardware/cpu/mat.zig").Mat;
const topkmod = @import("../../../tests/speed/quality/kld_topk.zig");
const qch_train = @import("qch_train.zig");
const run = qch_train.run;
const collectWindows = qch_train.collectWindows;
const positions = qch_train.positions;

fn score(gpa: std.mem.Allocator, pool: ?*engine.Pool, net: ?*Net, lm: Mat, sets: []const fit.Set) !struct { m: fit.Metrics, n: usize } {
    var m: fit.Metrics = .{};
    var n: usize = 0;
    for (sets) |s| {
        const e = try fit.evalFull(gpa, pool, net, lm, s);
        const w: f64 = @floatFromInt(s.n);
        m.kl += e.kl * w;
        m.top1 += e.top1 * w;
        m.ppl += @log(e.ppl) * w;
        m.ppl_teacher += @log(e.ppl_teacher) * w;
        n += s.n;
    }
    const nf: f64 = @floatFromInt(@max(n, 1));
    return .{ .m = .{ .kl = m.kl / nf, .top1 = m.top1 / nf, .ppl = @exp(m.ppl / nf), .ppl_teacher = @exp(m.ppl_teacher / nf) }, .n = n };
}

test "qch-train: trains from a top-k reference directory, writes a head load attaches" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const rt = @import("../../../engine/experts/loading/rot_test.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ std.testing.TmpDir.parent_dir_path, tmp.sub_path });
    const cfg = try rt.wideConfig(a);
    const st_bytes = try @import("../../../engine/text_generation/one_step/determinism_test.zig").widen(a);
    try tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = cfg });
    try tmp.dir.writeFile(io, .{ .sub_path = "model.safetensors", .data = st_bytes });
    var ck = engine.Checkpoint.init(gpa);
    defer ck.deinit();
    try ck.addSafetensors(st_bytes);
    var m = try engine.Model.init(gpa, &ck, cfg);
    defer m.deinit();
    const l = engine.bpx.Layout.forModel(&m);
    const xb = try a.alignedAlloc(u8, .@"64", l.fileBytes());
    @memset(xb, 0);
    var sink: engine.bpx.MemSink = .{ .bytes = xb };
    _ = try engine.bpx.fill(gpa, null, &m, null, false, &sink, null);
    try tmp.dir.writeFile(io, .{ .sub_path = "x.q4zb", .data = xb });
    const fp = engine.xfile.fingerprint(&m);
    var prng = std.Random.DefaultPrng.init(11);
    const mk = struct {
        fn f(al: std.mem.Allocator, t: *std.testing.TmpDir, model: *engine.Model, st: *engine.State, sub: []const u8, n: usize, rng: anytype, ffp: u64, k: usize) !void {
            try t.dir.createDirPath(io, sub);
            const ids = try al.alloc(u32, n);
            for (ids) |*x| x.* = rng.random().uintLessThan(u32, 320);
            var w: std.Io.Writer.Allocating = .init(al);
            try topkmod.saveWindow(model, st, ids, ffp, k, "train", 0, 32, &w.writer);
            try t.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(al, "{s}/train-000.topk", .{sub}), .data = w.written() });
        }
    }.f;
    var st = try engine.State.init(gpa, &m);
    defer st.deinit();
    try mk(a, &tmp, &m, &st, "teach", 2600, &prng, fp, 32);
    try mk(a, &tmp, &m, &st, "testd", 300, &prng, fp, 32);
    const p = struct {
        fn f(al: std.mem.Allocator, d: []const u8, name: []const u8) ![]const u8 {
            return std.fmt.allocPrint(al, "{s}/{s}", .{ d, name });
        }
    }.f;
    var log: std.Io.Writer.Allocating = .init(a);
    const td = try p(a, dir, "teach");
    const sd = try p(a, dir, "testd");
    const args = [_][]const u8{ "--model", dir, "--experts", try p(a, dir, "x.q4zb"), "--teacher", td, "--test", sd, "--rank", "4", "--epochs", "2", "--threads", "2", "--gpu", "off", "--k", "32" };
    try std.testing.expectEqual(@as(u8, 0), try run(io, gpa, a, &args, &log.writer));
    try std.testing.expect(std.mem.indexOf(u8, log.written(), "test (299 positions)") != null);
    var ck2: engine.Checkpoint = undefined;
    var m2 = try load.model(io, gpa, a, dir, &ck2, &log.writer);
    defer ck2.deinit();
    defer m2.deinit();
    _ = try load.experts(io, &ck2, &m2, try p(a, dir, "x.q4zb"), &log.writer);
    try std.testing.expect(m2.qch != null and m2.qch.?.r == 4);
    // windows of different k, or one with an id past the vocabulary: refused, not a panic
    try tmp.dir.createDirPath(io, "mixk");
    try tmp.dir.createDirPath(io, "badid");
    var w0: std.Io.Writer.Allocating = .init(a);
    var w1: std.Io.Writer.Allocating = .init(a);
    const mids = try a.alloc(u32, 2600);
    for (mids) |*x| x.* = prng.random().uintLessThan(u32, 320);
    try topkmod.saveWindow(&m, &st, mids, fp, 32, "train", 0, 32, &w0.writer);
    try topkmod.saveWindow(&m, &st, mids[0..300], fp, 40, "train", 1, 32, &w1.writer);
    try tmp.dir.writeFile(io, .{ .sub_path = "mixk/train-000.topk", .data = w0.written() });
    try tmp.dir.writeFile(io, .{ .sub_path = "mixk/train-001.topk", .data = w1.written() });
    const badb = try a.dupe(u8, w0.written());
    std.mem.writeInt(u32, badb[@sizeOf(topkmod.Header) + 2600 * 4 + 8 ..][0..4], 0xFFFF_FFFF, .little);
    try tmp.dir.writeFile(io, .{ .sub_path = "badid/train-000.topk", .data = badb });
    for ([_][]const u8{ "mixk", "badid" }) |sub| {
        const bargs = [_][]const u8{ "--model", dir, "--experts", try p(a, dir, "x.q4zb"), "--teacher", try p(a, dir, sub), "--rank", "4", "--epochs", "1", "--threads", "2", "--gpu", "off", "--k", "32" };
        try std.testing.expectEqual(@as(u8, 4), try run(io, gpa, a, &bargs, &log.writer));
    }
}

test "review: collectWindows runs each window from a fresh state (no context leak)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const rt = @import("../../../engine/experts/loading/rot_test.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const cfg = try rt.wideConfig(a);
    const st_bytes = try @import("../../../engine/text_generation/one_step/determinism_test.zig").widen(a);
    try tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = cfg });
    try tmp.dir.writeFile(io, .{ .sub_path = "model.safetensors", .data = st_bytes });
    var ck = engine.Checkpoint.init(gpa);
    defer ck.deinit();
    try ck.addSafetensors(st_bytes);
    var m = try engine.Model.init(gpa, &ck, cfg);
    defer m.deinit();
    const fp = engine.xfile.fingerprint(&m);
    var st = try engine.State.init(gpa, &m);
    defer st.deinit();
    var prng = std.Random.DefaultPrng.init(7);
    const mk = struct {
        fn f(al: std.mem.Allocator, t: *std.testing.TmpDir, model: *const engine.Model, s: *engine.State, sub: []const u8, n: usize, rng: *std.Random.DefaultPrng, ffp: u64) ![]u32 {
            try t.dir.createDirPath(io, sub);
            const ids = try al.alloc(u32, n);
            for (ids) |*x| x.* = rng.random().uintLessThan(u32, 320);
            var w: std.Io.Writer.Allocating = .init(al);
            try topkmod.saveWindow(model, s, ids, ffp, 8, "train", 0, 32, &w.writer);
            try t.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(al, "{s}/train-000.topk", .{sub}), .data = w.written() });
            return ids;
        }
    }.f;
    _ = try mk(a, &tmp, &m, &st, "w1", 130, &prng, fp);
    const ids2 = try mk(a, &tmp, &m, &st, "w2", 130, &prng, fp);
    const f1 = try tmp.dir.readFileAlloc(io, "w1/train-000.topk", a, .unlimited);
    const f2 = try tmp.dir.readFileAlloc(io, "w2/train-000.topk", a, .unlimited);
    const H = m.cfg.hidden_size;
    const got = try collectWindows(gpa, a, &m, &st, &.{ f1, f2 }, null);
    try std.testing.expectEqual(@as(usize, 258), got.len / H);
    st.reset(&m);
    const want2 = try positions(gpa, a, &m, &st, ids2, null);
    try std.testing.expectEqualSlices(f32, want2, got[129 * H ..][0..want2.len]);
}

test "qch-train: trains from a reference, writes <experts>.qch, which load then attaches" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const rt = @import("../../../engine/experts/loading/rot_test.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ std.testing.TmpDir.parent_dir_path, tmp.sub_path });
    const cfg = try rt.wideConfig(a);
    const st_bytes = try @import("../../../engine/text_generation/one_step/determinism_test.zig").widen(a);
    try tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = cfg });
    try tmp.dir.writeFile(io, .{ .sub_path = "model.safetensors", .data = st_bytes });
    var ck = engine.Checkpoint.init(gpa);
    defer ck.deinit();
    try ck.addSafetensors(st_bytes);
    var m = try engine.Model.init(gpa, &ck, cfg);
    defer m.deinit();
    const l = engine.bpx.Layout.forModel(&m);
    const xb = try a.alignedAlloc(u8, .@"64", l.fileBytes());
    @memset(xb, 0);
    var sink: engine.bpx.MemSink = .{ .bytes = xb };
    _ = try engine.bpx.fill(gpa, null, &m, null, false, &sink, null);
    try tmp.dir.writeFile(io, .{ .sub_path = "x.q4zb", .data = xb });
    // BF16 references: a training text and a test text
    const fp = engine.xfile.fingerprint(&m);
    var prng = std.Random.DefaultPrng.init(9);
    for ([_][]const u8{ "t.ref", "u.ref" }, [_]usize{ 2600, 300 }) |name, n| {
        const ids = try a.alloc(u32, n);
        for (ids) |*t| t.* = prng.random().uintLessThan(u32, 320);
        var st = try engine.State.init(gpa, &m);
        defer st.deinit();
        var w: std.Io.Writer.Allocating = .init(a);
        _ = try kld.saveBatched(&m, &st, ids, fp, &w.writer, null, 32);
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = w.written() });
    }
    const p = struct {
        fn f(al: std.mem.Allocator, d: []const u8, name: []const u8) ![]const u8 {
            return std.fmt.allocPrint(al, "{s}/{s}", .{ d, name });
        }
    }.f;
    var log: std.Io.Writer.Allocating = .init(a);
    const args = [_][]const u8{ "--model", dir, "--experts", try p(a, dir, "x.q4zb"), "--teacher", try p(a, dir, "t.ref"), "--test", try p(a, dir, "u.ref"), "--rank", "4", "--epochs", "3", "--threads", "2", "--gpu", "off" };
    try std.testing.expectEqual(@as(u8, 0), try run(io, gpa, a, &args, &log.writer));
    try std.testing.expect(std.mem.indexOf(u8, log.written(), "test (299 positions)") != null);
    // without --test: scored on the validation blocks (positions 2304..2559)
    const args2 = [_][]const u8{ "--model", dir, "--experts", try p(a, dir, "x.q4zb"), "--teacher", try p(a, dir, "t.ref"), "--rank", "4", "--epochs", "1", "--threads", "2", "--gpu", "off", "--out", try p(a, dir, "v.qch") };
    try std.testing.expectEqual(@as(u8, 0), try run(io, gpa, a, &args2, &log.writer));
    try std.testing.expect(std.mem.indexOf(u8, log.written(), "validation (256 positions)") != null);
    // over a draft vocabulary of 200 of the 320 rows; scored on all of them
    const args3 = [_][]const u8{ "--model", dir, "--experts", try p(a, dir, "x.q4zb"), "--teacher", try p(a, dir, "t.ref"), "--rank", "4", "--epochs", "1", "--vocab", "200", "--threads", "2", "--gpu", "off", "--out", try p(a, dir, "v.qch") };
    try std.testing.expectEqual(@as(u8, 0), try run(io, gpa, a, &args3, &log.writer));
    try std.testing.expect(std.mem.indexOf(u8, log.written(), "draft vocabulary of 200 rows") != null);
    // load attaches it beside the experts; qch_off leaves it out
    var ck2: engine.Checkpoint = undefined;
    var m2 = try load.model(io, gpa, a, dir, &ck2, &log.writer);
    defer ck2.deinit();
    defer m2.deinit();
    _ = try load.experts(io, &ck2, &m2, try p(a, dir, "x.q4zb"), &log.writer);
    try std.testing.expect(m2.qch != null and m2.qch.?.r == 4);
    load.qch_off = true;
    defer load.qch_off = false;
    _ = try load.experts(io, &ck2, &m2, try p(a, dir, "x.q4zb"), &log.writer);
    load.qch_off = false;
    try std.testing.expect(m2.qch == null);
    // --lr that would write an identity head: usage error; --experts none: a message, not a panic
    for ([_][]const u8{ "nan", "0", "-1" }) |lr| {
        const largs = [_][]const u8{ "--model", dir, "--experts", try p(a, dir, "x.q4zb"), "--teacher", try p(a, dir, "t.ref"), "--rank", "4", "--lr", lr };
        try std.testing.expectEqual(@as(u8, 1), try run(io, gpa, a, &largs, &log.writer));
    }
    const nargs = [_][]const u8{ "--model", dir, "--experts", "none", "--teacher", try p(a, dir, "t.ref"), "--rank", "4", "--threads", "2", "--gpu", "off" };
    try std.testing.expectEqual(@as(u8, 4), try run(io, gpa, a, &nargs, &log.writer));
}
