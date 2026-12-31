//! Tests of load.zig.
const std = @import("std");
const config = @import("../../../config.zig");
const engine = @import("../../../engine/models/qwen4/model.zig");
const rowq = @import("../../../model_files/quantization/formats/rowq.zig");
const load_zig = @import("load.zig");
const Format = load_zig.Format;
const modelName = load_zig.modelName;
const defaultModelDir = load_zig.defaultModelDir;
const extractCodecs = load_zig.extractCodecs;
const perLayerCache = load_zig.perLayerCache;
const absentExperts = load_zig.absentExperts;
const parseHead = load_zig.parseHead;
const expertsHeld = load_zig.expertsHeld;
const parseFormat = load_zig.parseFormat;
const name = load_zig.name;
const bitplaneLine = load_zig.bitplaneLine;
const slowLine = load_zig.slowLine;
const ramBudget = load_zig.ramBudget;
const trunkReleased = load_zig.trunkReleased;
const plePlanned = load_zig.plePlanned;
const slackOf = load_zig.slackOf;
const builtinLinux = load_zig.builtinLinux;
const parseMemAvailable = load_zig.parseMemAvailable;

test "model names from a directory" {
    try std.testing.expectEqualStrings("Qwen3.6-35B", modelName("/h/.cache/models--Qwen--Qwen3.6-35B/snapshots/abc123"));
    try std.testing.expectEqualStrings("tiny", modelName("/x/tiny/"));
    try std.testing.expectEqualStrings("tiny", modelName("tiny"));
    try std.testing.expectEqualStrings("b", modelName("/a/b//"));
    try std.testing.expectEqualStrings("M-1", modelName("models--org--M-1"));
    try std.testing.expectEqualStrings("", modelName("/"));
}

test "parseFormat: bits, ternary, group sizes, and refusals" {
    const F = Format;
    try std.testing.expectEqual(F{ .bits = 2, .levels = 3 }, parseFormat("t").?);
    try std.testing.expectEqual(F{ .bits = 2, .levels = 4 }, parseFormat("2").?);
    try std.testing.expectEqual(F{ .bits = 3, .levels = 8 }, parseFormat("3").?);
    try std.testing.expectEqual(F{ .bits = 4, .levels = 16 }, parseFormat("4").?);
    try std.testing.expectEqual(@as(u16, 128), parseFormat("4/128").?.group);
    try std.testing.expectEqual(@as(u16, 256), parseFormat("t/256").?.group);
    try std.testing.expectEqual(@as(u16, 64), parseFormat("3/64").?.group);
    for ([_][]const u8{ "", "1", "5", "x", "tb", "4/0", "4/32", "4/512", "4/x", "4/", "/128", "4/128/junk", "4/128/" }) |s| {
        try std.testing.expect(parseFormat(s) == null);
    }
    try std.testing.expectEqualStrings("ternary", name(.{ .bits = 2, .levels = 3 }));
    try std.testing.expectEqualStrings("2-bit", name(.{ .bits = 2, .levels = 4 }));
    try std.testing.expectEqualStrings("3-bit", name(.{ .bits = 3, .levels = 8 }));
    try std.testing.expectEqualStrings("4-bit", name(.{ .bits = 4, .levels = 16 }));
}

test "the default model: the package when there is one, else the checkpoint" {
    const io = std.testing.io;
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const data = config.dataDirName(io, home);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}/{s}/models/raw", .{ home, data }), try defaultModelDir(io, a, home));
    const pkg = try std.fmt.allocPrint(a, "{s}/models/zir", .{data});
    try tmp.dir.createDirPath(io, pkg);
    try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/manifest.json", .{pkg}), .data = "{}" });
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}/{s}", .{ home, pkg }), try defaultModelDir(io, a, home));
}

test extractCodecs {
    var b: [2]?rowq.Codec = undefined;
    try std.testing.expectEqualSlices(?rowq.Codec, &.{ .q8g32, null }, extractCodecs(&b, ""));
    try std.testing.expectEqualSlices(?rowq.Codec, &.{null}, extractCodecs(&b, "bf16"));
    try std.testing.expectEqualSlices(?rowq.Codec, &.{ .q8g128, null }, extractCodecs(&b, "q8g128"));
    load_zig.ple_exact = true;
    defer load_zig.ple_exact = false;
    try std.testing.expectEqualSlices(?rowq.Codec, &.{null}, extractCodecs(&b, ""));
    try std.testing.expectEqualSlices(?rowq.Codec, &.{null}, extractCodecs(&b, "bogus")); // unparseable env: BF16 only, as bf16
}

test "the PLE row-cache budget is shared by the layers, not given to each" {
    try std.testing.expectEqual(@as(usize, 16 << 20), perLayerCache(512, 32));
    try std.testing.expectEqual(@as(usize, 512 << 20), perLayerCache(512, 1));
    try std.testing.expectEqual(@as(usize, 512 << 20), perLayerCache(512, 0));
}

test "missing expert files: the experts file must be named, and the lines say why" {
    var ob: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&ob);
    const gone = [_][]const u8{ "model-00003-of-00033.safetensors", "model-00007-of-00033.safetensors" };
    try std.testing.expectError(error.ExpertsMissing, absentExperts(&gone, "none", null, &w));
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "2 files of the model are not there. They hold only routed experts: name an experts file with --experts FILE, or download what is missing (the first is 'model-00003-of-00033.safetensors')") != null);
    try std.testing.expectError(error.ExpertsUnchecked, absentExperts(&gone, null, "/h/experts.q4x", &w));
    w = .fixed(&ob);
    try absentExperts(&gone, "/x/e.q4x", "/x/e.q4x", &w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "come from '/x/e.q4x'; zn cannot check") != null);
    try absentExperts(gone[0..1], "/x/e.q4x", "/x/e.q4x", &w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "1 file of the model is not there. It holds only routed experts") != null);
}

test "a correction head for other experts is ignored, not a load failure" {
    const H = engine.qch_mod.Header;
    const hdr: H = .{ .hidden = 4, .rank = 1, .act = 0, .experts_fp = 12345 };
    var buf: [@sizeOf(H) + 2 * 4 * 4]u8 align(4) = @splat(0);
    @memcpy(buf[0..@sizeOf(H)], std.mem.asBytes(&hdr));
    var ob: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&ob);
    try std.testing.expect(try parseHead(&buf, 4, "some other experts file", "x.qch", &w) == null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "ignoring it") != null);
    const own: H = .{ .hidden = 4, .rank = 1, .act = 0, .experts_fp = engine.qch_mod.filePrint("these") };
    @memcpy(buf[0..@sizeOf(H)], std.mem.asBytes(&own));
    try std.testing.expect(try parseHead(&buf, 4, "these", "x.qch", &w) != null);
    // a damaged file (right experts, wrong size) stays a load error
    try std.testing.expectError(error.BadQch, parseHead(buf[0 .. buf.len - 4], 4, "these", "x.qch", &w));
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "damaged") != null);
}

test "ledger: the experts probe, for a tier, a copy under way and done, locked and mapped pages" {
    const w = engine.warm;
    const saved = .{ engine.xtier.current, w.phase.load(.monotonic), w.done_bytes.load(.monotonic), load_zig.experts_mode, load_zig.experts_bytes };
    defer {
        engine.xtier.current = saved[0];
        w.phase.store(saved[1], .monotonic);
        w.done_bytes.store(saved[2], .monotonic);
        load_zig.experts_mode = saved[3];
        load_zig.experts_bytes = saved[4];
    }
    const file: [4096]u8 = @splat(0);
    load_zig.experts_bytes = &file;
    engine.xtier.current = null;
    w.phase.store(.idle, .monotonic);
    // mapped: the page cache's, not zn's anonymous bytes
    load_zig.experts_mode = "mapped";
    try std.testing.expectEqual(@as(u64, 0), expertsHeld().bytes);
    try std.testing.expect(!expertsHeld().anon);
    // locked file pages: all of them, not anonymous
    load_zig.experts_mode = "locked";
    try std.testing.expectEqual(@as(u64, 4096), expertsHeld().bytes);
    try std.testing.expect(!expertsHeld().anon);
    // a copy: what has moved while it runs, then all of it (anonymous)
    load_zig.experts_mode = "ram";
    w.done_bytes.store(1000, .monotonic);
    w.phase.store(.experts, .monotonic);
    try std.testing.expectEqual(@as(u64, 1000), expertsHeld().bytes);
    try std.testing.expect(expertsHeld().anon);
    w.phase.store(.done, .monotonic);
    try std.testing.expectEqual(@as(u64, 4096), expertsHeld().bytes);
    // a RAM tier: its resident bytes, capped by what a copy has moved so far
    var t: engine.xtier.Tiers = .{ .layers = &.{}, .counts = &.{}, .pfcounts = &.{}, .score = &.{}, .hot = &.{}, .expert_bytes = &.{}, .budget = .init(0), .span = &.{}, .max_hot = 0 };
    t.resident.store(3000, .monotonic);
    engine.xtier.current = &t;
    try std.testing.expectEqualStrings("RAM tier", expertsHeld().note);
    try std.testing.expectEqual(@as(u64, 3000), expertsHeld().bytes);
    w.phase.store(.pending, .monotonic);
    try std.testing.expectEqual(@as(u64, 1000), expertsHeld().bytes);
}

test "tcq3 layers without a tcq3 kernel are named at load" {
    const kern = @import("../../../engine/hardware/cpu/kern.zig");
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try slowLine(&w, .tcq3, 0, 40, &kern.scalar);
    try slowLine(&w, .tcq3, 3, 40, &kern.scalar); // all scalar anyway: nothing to add
    try std.testing.expectEqualStrings("", w.buffered());
    if (@import("builtin").cpu.arch != .x86_64) return;
    var f = @import("builtin").cpu.features;
    for ([_]std.Target.x86.Feature{ .avx512f, .avx512bw, .avx512vnni, .gfni, .avx512vbmi }) |x| f.removeFeature(@backingInt(x));
    for ([_]std.Target.x86.Feature{ .avx2, .f16c, .ssse3 }) |x| f.addFeature(@backingInt(x));
    try slowLine(&w, .tcq3, 0, 40, kern.x86.pickForTest(f).?);
    try slowLine(&w, .tcq3, 3, 40, kern.x86.pickForTest(f).?);
    try std.testing.expectEqualStrings("zn: WARNING: 3 of 40 expert layers are tcq3, which has no AVX2 kernel: they run on the scalar path (slow)\n", w.buffered());
    for ([_]engine.bpx.Kind{ .tcq3r, .tcq4, .q4 }) |k| try slowLine(&w, k, 3, 40, kern.x86.pickForTest(f).?); // AVX2 has these
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, w.buffered(), "WARNING"));
}

test "the bitplane line names the kernels in use, not always AVX-512" {
    const kern = @import("../../../engine/hardware/cpu/kern.zig");
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try bitplaneLine(&w, "/m/e.q4x", 3, 3 << 30, kern.label(&kern.scalar));
    try std.testing.expectEqualStrings("zn: experts from /m/e.q4x: bitplane (per-layer formats (tcq3), scalar kernels), 3.00 GiB\n", w.buffered());
    if (@import("builtin").cpu.arch != .x86_64) return;
    var f = @import("builtin").cpu.features;
    for ([_]std.Target.x86.Feature{ .avx512f, .avx512bw, .avx512vnni, .gfni, .avx512vbmi }) |x| f.removeFeature(@backingInt(x));
    for ([_]std.Target.x86.Feature{ .avx2, .f16c, .ssse3 }) |x| f.addFeature(@backingInt(x));
    var w2: std.Io.Writer = .fixed(&buf);
    try bitplaneLine(&w2, "/m/e.q4x", 1, 1 << 30, kern.label(kern.x86.pickForTest(f).?)); // ZINC_ISA=avx2's table
    try std.testing.expect(std.mem.indexOf(u8, w2.buffered(), "AVX2 kernels") != null);
    try std.testing.expect(std.mem.indexOf(u8, w2.buffered(), "AVX-512") == null);
}

test "--ram: trunk on GPU re-splits (experts up by the freed trunk, line follows)" {
    if (!builtinLinux()) return error.SkipZigTest; // trunkReleased: dontNeed frees pages on Linux only
    const rb = engine.ram_budget;
    const saved = .{ rb.request, rb.current, load_zig.experts_mode };
    defer rb.request, rb.current, load_zig.experts_mode = saved;
    defer if (engine.xtier.current) |t| t.setBudget(0);
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    rb.request = 12 << 30;
    rb.current = null;
    load_zig.experts_mode = "mapped";
    try ramBudget(null, engine.placement.qwen4.experts_file, &w, false);
    const old = rb.current.?;
    // a mapped tier at the old budget: it must come up by the trunk bytes
    const tier_budget = old.experts;
    const gpa = std.testing.allocator;
    var ckpt = engine.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var mdl = try engine.Model.init(gpa, &ckpt, engine.testdata.config);
    defer mdl.deinit();
    try trunkReleased(&w, &mdl);
    const b = rb.current.?;
    // the trunk leaves `fixed`, down to the runtime floor (ram_budget.runtime_floor)
    try std.testing.expectEqual(rb.runtime_floor, b.fixed);
    const freed = old.fixed - b.fixed;
    try std.testing.expectEqual(old.experts + freed, b.experts);
    try std.testing.expectEqual(tier_budget, old.experts); // tier raised below when present
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "RAM budget") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "fixed 1.00 GB") != null);
    // second call is a no-op (already re-split)
    const again = rb.current.?;
    try trunkReleased(&w, &mdl);
    try std.testing.expectEqual(again.experts, rb.current.?.experts);
}

test "--ram: the PLE share keeps the plan made for the attached experts file" {
    const rb = engine.ram_budget;
    const saved = .{ rb.request, rb.current };
    defer rb.request, rb.current = saved;
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    rb.request = 24 << 30;
    rb.current = null;
    const file: u64 = 17 << 30; // not the usual file's size
    try ramBudget(null, file, &w, false); // serve: the experts attached first
    const mb = try plePlanned(&w);
    try std.testing.expectEqual(file, rb.current.?.experts_file);
    try std.testing.expectEqual(rb.current.?.ple >> 20, mb);
    const b = rb.current.?;
    try std.testing.expect(b.fixed + b.experts + b.ple + b.kv + b.sessions <= b.total);
    rb.current = null; // gen, chat: the usual size until attach
    _ = try plePlanned(&w);
    try std.testing.expectEqual(engine.placement.qwen4.experts_file, rb.current.?.experts_file);
}

test "copy slack: swap, capped at an eighth of RAM, none under a cgroup cap" {
    const g: u64 = 1 << 30;
    try std.testing.expectEqual(30 * g / 8, slackOf(.{ .total = 30 * g, .avail = 12 * g, .swap_free = 30 * g }, 12 * g));
    try std.testing.expectEqual(g, slackOf(.{ .total = 30 * g, .avail = 12 * g, .swap_free = g }, 12 * g));
    try std.testing.expectEqual(@as(u64, 0), slackOf(.{ .total = 30 * g, .avail = 12 * g, .swap_free = 30 * g }, 8 * g));
}

test "available RAM from meminfo" {
    const meminfo = "MemTotal:       65536000 kB\nMemFree:         1000000 kB\nMemAvailable:   20000000 kB\nBuffers:  1 kB\n";
    try std.testing.expectEqual(@as(?u64, 20000000 * 1024), parseMemAvailable(meminfo));
    try std.testing.expectEqual(@as(?u64, null), parseMemAvailable("MemTotal: 1 kB\n"));
}
