//! Tests of kld.zig.
const std = @import("std");
const shutdown = @import("../../../operating_systems/shutdown.zig");
const engine = @import("../../../engine/models/qwen4/model.zig");
const kld_zig = @import("kld.zig");
const usage = kld_zig.usage;
const setEnvPair = kld_zig.setEnvPair;
const Header = kld_zig.Header;
const refIds = kld_zig.refIds;
const top5 = kld_zig.top5;
const bucketOf = kld_zig.bucketOf;
const Result = kld_zig.Result;
const refPplOf = kld_zig.refPplOf;
const saveBatched = kld_zig.saveBatched;
const sameSwitch = kld_zig.sameSwitch;
const skipPrefillClash = kld_zig.skipPrefillClash;
const compareBatched = kld_zig.compareBatched;
const Chunks = kld_zig.Chunks;
const run = kld_zig.run;
const runWithResult = kld_zig.runWithResult;
const parseLayerList = kld_zig.parseLayerList;
const layerList = kld_zig.layerList;
const bad = kld_zig.bad;

test "setEnvPair sets NAME (not NAME=value) and removes it" {
    setEnvPair("ZN_TEST_SETENVPAIR=nvfp4");
    try std.testing.expectEqualStrings("nvfp4", std.mem.span(std.c.getenv("ZN_TEST_SETENVPAIR").?));
    setEnvPair("ZN_TEST_SETENVPAIR=<unset>");
    try std.testing.expect(std.c.getenv("ZN_TEST_SETENVPAIR") == null);
}

test "refIds refuses a token id outside the vocabulary" {
    var buf: [@sizeOf(Header) + 4 * 3 + 4 * 4 * 2]u8 align(4) = @splat(0);
    const h: Header = .{ .tokens = 3, .vocab = 4, .fingerprint = 7 };
    @memcpy(buf[0..@sizeOf(Header)], std.mem.asBytes(&h));
    std.mem.writeInt(u32, buf[@sizeOf(Header)..][0..4], 3, .little);
    const old = kld_zig.skip;
    kld_zig.skip = 0;
    defer kld_zig.skip = old;
    try std.testing.expect(refIds(&buf, 4, 7) != null);
    std.mem.writeInt(u32, buf[@sizeOf(Header) + 4 ..][0..4], 4, .little);
    try std.testing.expect(refIds(&buf, 4, 7) == null);
}

test "paired env specs must name the same switch" {
    try std.testing.expect(sameSwitch("ZINC_KV=nvfp4", "ZINC_KV=bf16"));
    try std.testing.expect(!sameSwitch("ZINC_PLE_CODEC=q8", "ZINC_KV=nvfp4"));
}

test "--skip with --prefill is refused" {
    const s0, const p0 = .{ kld_zig.skip, kld_zig.prefill_n };
    defer {
        kld_zig.skip = s0;
        kld_zig.prefill_n = p0;
    }
    kld_zig.skip = 4;
    kld_zig.prefill_n = 0;
    try std.testing.expect(!skipPrefillClash());
    kld_zig.prefill_n = 8;
    try std.testing.expect(skipPrefillClash());
    kld_zig.skip = 0;
    try std.testing.expect(!skipPrefillClash());
}

test parseLayerList {
    try std.testing.expect(parseLayerList("0,2,5"));
    try std.testing.expect(parseLayerList("7"));
    try std.testing.expect(!parseLayerList(""));
    try std.testing.expect(!parseLayerList("a"));
    try std.testing.expect(!parseLayerList("1,,2"));
    try std.testing.expect(!parseLayerList("1,"));
    const ls = try layerList(std.testing.allocator, "0,2,5");
    defer std.testing.allocator.free(ls);
}

test "save accepts an experts file" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const args = [_][]const u8{ "--model", "/nonexistent", "--text", "t", "--save", "r", "--experts", "e" };
    // 4: the arguments pass and the model fails to load (1 would be the usage error)
    try std.testing.expectEqual(4, try run(std.testing.io, std.testing.allocator, arena.allocator(), &args, &out.writer));
}

test "top5 and the comparison's top-5 counts" {
    const x = [_]f32{ 0.1, 5, -1, 3, 9, 2, 7, 4 };
    try std.testing.expectEqual([5]usize{ 4, 6, 1, 7, 3 }, top5(&x));
    const y = [_]f32{ 9, 5, -1, 3, 0, 2, 7, 4 }; // the reference's top (4) drops out
    var r: Result = .{};
    defer r.deinit(std.testing.allocator);
    try r.add(std.testing.allocator, &x, &y, 1);
    try std.testing.expectEqual(@as(usize, 0), r.top5_has);
    try std.testing.expectEqual(@as(usize, 4), r.top5_shared);
    const s = r.summary();
    try std.testing.expectEqual(@as(usize, 1), s.positions);
    try std.testing.expectApproxEqAbs(@as(f64, 0.8), s.top5_overlap, 1e-12);
}

test "bad usage prints once; run rejects bad numbers and flags before loading" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try std.testing.expectEqual(@as(u8, 1), try bad(&out.writer));
    try std.testing.expectEqualStrings(usage, out.written());
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const cases = [_][]const []const u8{
        &.{ "--tokens", "x" },
        &.{ "--tokens", "1" },
        &.{ "--batch", "0" },
        &.{ "--batch", "257" },
        &.{ "--window", "1", "--texts", "d", "--save-topk", "o" },
        &.{"--model"},
    };
    for (cases) |args| {
        out.clearRetainingCapacity();
        try std.testing.expectEqual(@as(u8, 1), try run(std.testing.io, a, arena.allocator(), args, &out.writer));
    }
    out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 1), try run(std.testing.io, a, arena.allocator(), &.{ "--bogus", "x" }, &out.writer));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "unknown flag '--bogus'") != null);
}

test "setEnvPair ignores malformed and oversized specs; empty value unsets" {
    const a = std.testing.allocator;
    defer _ = setEnvPair("ZINC_KLD_EDGE=<unset>");
    setEnvPair("ZINC_KLD_EDGE=first");
    setEnvPair(null);
    setEnvPair("NOEQUALS");
    setEnvPair("=v");
    try std.testing.expectEqualStrings("first", std.mem.span(std.c.getenv("ZINC_KLD_EDGE").?));
    // a value with '=' keeps everything after the first one
    setEnvPair("ZINC_KLD_EDGE=a=b");
    try std.testing.expectEqualStrings("a=b", std.mem.span(std.c.getenv("ZINC_KLD_EDGE").?));
    // 512 value bytes do not fit beside the NUL: refused, not truncated and set
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const big = try al.alloc(u8, 512);
    @memset(big, 'x');
    setEnvPair(try std.fmt.allocPrint(al, "ZINC_KLD_EDGE={s}", .{big}));
    try std.testing.expectEqualStrings("a=b", std.mem.span(std.c.getenv("ZINC_KLD_EDGE").?));
    // a 128-byte name does not fit beside the NUL either
    const name = try al.alloc(u8, 128);
    @memset(name, 'Z');
    setEnvPair(try std.fmt.allocPrint(al, "{s}=v", .{name}));
    try std.testing.expect(std.c.getenv(try al.dupeSentinel(u8, name, 0)) == null);
    // both halves at their max-1 fit and set
    const name127 = name[0..127];
    setEnvPair(try std.fmt.allocPrint(al, "{s}=v", .{name127}));
    const unset127 = try std.fmt.allocPrint(al, "{s}=<unset>", .{name127});
    defer _ = setEnvPair(unset127);
    try std.testing.expectEqualStrings("v", std.mem.span(std.c.getenv(try al.dupeSentinel(u8, name127, 0)).?));
    setEnvPair("ZINC_KLD_EDGE=");
    try std.testing.expect(std.c.getenv("ZINC_KLD_EDGE") == null);
}

test "refIds rejects short, mismatched, truncated and overflow refs; skip shrinks rows" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    // a valid ref: 4 tokens, vocab 3, three all-zero logit rows (ppl = vocab)
    const mk = struct {
        fn f(al2: std.mem.Allocator, tokens: u32, vocab: u32, fp: u64, rows: usize) ![]u8 {
            var buf = try al2.alloc(u8, @sizeOf(Header) + tokens * 4 + rows * vocab * 4);
            const h: Header = .{ .tokens = tokens, .vocab = vocab, .fingerprint = fp };
            @memcpy(buf[0..@sizeOf(Header)], std.mem.asBytes(&h));
            @memset(buf[@sizeOf(Header) .. @sizeOf(Header) + tokens * 4], 0);
            @memset(buf[@sizeOf(Header) + tokens * 4 ..], 0);
            return buf;
        }
    }.f;
    const valid = try mk(al, 4, 3, 7, 3);
    try std.testing.expectEqual(@as(usize, 4), refIds(valid, 3, 7).?.len);
    try std.testing.expectApproxEqAbs(@as(f64, 3), refPplOf(valid, 3, 7).?, 1e-12);
    try std.testing.expect(refIds(valid[0..10], 3, 7) == null);
    try std.testing.expect(refIds(valid, 4, 7) == null);
    try std.testing.expect(refIds(valid, 3, 8) == null);
    try std.testing.expect(refIds(valid[0 .. valid.len - 4], 3, 7) == null);
    const extra = try al.alloc(u8, valid.len + 1);
    @memcpy(extra[0..valid.len], valid);
    extra[valid.len] = 0;
    try std.testing.expect(refIds(extra, 3, 7) == null);
    const muts = [_]struct { field: []const u8, val: u64 }{
        .{ .field = "magic", .val = 'X' },
        .{ .field = "version", .val = 2 },
        .{ .field = "tokens", .val = 1 },
    };
    for (muts) |m| {
        const mbuf = try al.dupe(u8, valid);
        if (std.mem.eql(u8, m.field, "magic")) {
            mbuf[0] = @intCast(m.val);
        } else if (std.mem.eql(u8, m.field, "version")) {
            std.mem.writeInt(u32, mbuf[@offsetOf(Header, "version")..][0..4], @intCast(m.val), .little);
        } else {
            std.mem.writeInt(u32, mbuf[@offsetOf(Header, "tokens")..][0..4], @intCast(m.val), .little);
        }
        try std.testing.expect(refIds(mbuf, 3, 7) == null);
    }
    // a header claiming maxInt tokens in a header-only file: null, no wrap into a match
    var hb: [@sizeOf(Header)]u8 = undefined;
    const hh: Header = .{ .tokens = std.math.maxInt(u32), .vocab = 3, .fingerprint = 7 };
    @memcpy(&hb, std.mem.asBytes(&hh));
    try std.testing.expect(refIds(&hb, 3, 7) == null);
    // --skip: only the rows after the skipped context are in the file
    defer kld_zig.skip = 0;
    kld_zig.skip = 1;
    const skipped = try mk(al, 4, 3, 7, 2);
    try std.testing.expect(refIds(skipped, 3, 7) != null);
    try std.testing.expectApproxEqAbs(@as(f64, 3), refPplOf(skipped, 3, 7).?, 1e-12);
    try std.testing.expect(refIds(valid, 3, 7) == null); // full-length file under --skip
    kld_zig.skip = 3;
    try std.testing.expect(refIds(skipped, 3, 7) == null); // fewer than skip+2 tokens
}

test "bucketOf boundaries; Result buckets, nonfinite, empty summaries and merge" {
    const a = std.testing.allocator;
    try std.testing.expectEqual(@as(?usize, 0), bucketOf(0));
    try std.testing.expectEqual(@as(?usize, 0), bucketOf(1023));
    try std.testing.expectEqual(@as(?usize, 1), bucketOf(1024));
    try std.testing.expectEqual(@as(?usize, 1), bucketOf(4095));
    try std.testing.expectEqual(@as(?usize, 2), bucketOf(4096));
    try std.testing.expectEqual(@as(?usize, 2), bucketOf(16383));
    try std.testing.expectEqual(@as(?usize, 3), bucketOf(16384));
    try std.testing.expectEqual(@as(?usize, null), bucketOf(std.math.maxInt(usize)));
    var empty: Result = .{};
    defer empty.deinit(a);
    try std.testing.expectEqual(@as(f64, 0), empty.refPpl());
    try std.testing.expectEqual(@as(usize, 0), empty.summary().positions);
    for (empty.bucketSummaries()) |s| try std.testing.expectEqual(@as(usize, 0), s.positions);
    const x = [_]f32{ 0.1, 5, -1, 3, 9, 2, 7, 4 };
    var r: Result = .{};
    defer r.deinit(a);
    try r.addAt(a, &x, &x, 1, 0);
    var bad_got = x;
    bad_got[0] = std.math.nan(f32);
    try r.addAt(a, &x, &bad_got, 1, 1024);
    try std.testing.expectEqual(@as(usize, 1), r.nonfinite);
    const bs = r.bucketSummaries();
    try std.testing.expectEqual(@as(usize, 1), bs[0].positions);
    try std.testing.expectApproxEqAbs(@as(f64, 1), bs[0].top1, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0), bs[0].kl_mean, 1e-12);
    try std.testing.expectEqual(@as(usize, 1), bs[1].positions);
    try std.testing.expectEqual(@as(usize, 0), bs[2].positions);
    // add() places by first_pos + count (--skip/prefill offset)
    var off: Result = .{};
    defer off.deinit(a);
    off.first_pos = 4096;
    try off.add(a, &x, &x, 1);
    try std.testing.expectEqual(@as(usize, 1), off.bucketSummaries()[2].positions);
    // merge pools positions, top-1 and the nonfinite tally
    var m: Result = .{};
    defer m.deinit(a);
    try m.merge(a, &off);
    try m.merge(a, &r);
    try std.testing.expectEqual(@as(usize, 3), m.summary().positions);
    try std.testing.expectEqual(@as(usize, 1), m.nonfinite);
}

test "Chunks.init rejects short ids, zero batch, skip past end and vocab overflow" {
    const a = std.testing.allocator;
    const ids = [_]u32{ 1, 2, 3 };
    try std.testing.expectError(error.InvalidBatch, Chunks.init(a, ids[0..1], 1, 8));
    try std.testing.expectError(error.InvalidBatch, Chunks.init(a, &.{}, 1, 8));
    try std.testing.expectError(error.InvalidBatch, Chunks.init(a, ids[0..], 0, 8));
    defer kld_zig.skip = 0;
    kld_zig.skip = 2;
    try std.testing.expectError(error.InvalidBatch, Chunks.init(a, ids[0..], 1, 8));
    kld_zig.skip = 0;
    try std.testing.expectError(error.Overflow, Chunks.init(a, ids[0..], 2, std.math.maxInt(usize)));
    const c = try Chunks.init(a, ids[0..], 7, 8);
    defer a.free(c.logits);
    try std.testing.expectEqual(@as(usize, 16), c.logits.len);
    try std.testing.expectEqual(@as(usize, 0), c.first);
    kld_zig.skip = 1;
    const cs = try Chunks.init(a, ids[0..], 7, 8);
    defer a.free(cs.logits);
    try std.testing.expectEqual(@as(usize, 1), cs.first);
}

test "layerList returns the parsed layers; parseLayerList rejects overflow and signs" {
    const a = std.testing.allocator;
    try std.testing.expect(!parseLayerList("18446744073709551616"));
    try std.testing.expect(!parseLayerList("-1"));
    try std.testing.expect(!parseLayerList("1, 2"));
    const ls = try layerList(a, "0,2,5");
    defer a.free(ls);
    try std.testing.expectEqualSlices(usize, &.{ 0, 2, 5 }, ls);
    const one = try layerList(a, "7");
    defer a.free(one);
    try std.testing.expectEqualSlices(usize, &.{7}, one);
}

test "tiny model batched KL and perplexity match token decode" {
    const a = std.testing.allocator;
    var ckpt = engine.Checkpoint.init(a);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(a, &ckpt, engine.testdata.config);
    defer model.deinit();
    var st = try engine.State.init(a, &model);
    defer st.deinit();
    var ids: [263]u32 = undefined;
    var rng = std.Random.DefaultPrng.init(9);
    for (&ids) |*id| id.* = rng.random().uintLessThan(u32, @intCast(model.cfg.vocab_size));
    var one: std.Io.Writer.Allocating = .init(a);
    defer one.deinit();
    var seven: std.Io.Writer.Allocating = .init(a);
    defer seven.deinit();
    const p1 = try saveBatched(&model, &st, &ids, 0, &one.writer, null, 1);
    st.reset(&model);
    const p7 = try saveBatched(&model, &st, &ids, 0, &seven.writer, null, 7);
    try std.testing.expectApproxEqRel(p1, p7, 1e-5);
    for ([_][]const u8{ one.written(), seven.written() }) |ref| {
        for ([_]usize{ 1, 7 }) |batch| {
            st.reset(&model);
            var got = try compareBatched(a, &model, &st, ref, 0, null, batch);
            defer got.deinit(a);
            const report = got.summary();
            try std.testing.expectEqual(ids.len - 1, report.positions);
            try std.testing.expectEqual(0, report.nonfinite);
            try std.testing.expectApproxEqAbs(@as(f64, 0), report.kl_max, 1e-7);
            try std.testing.expectApproxEqRel(p1, report.ppl_got, 1e-5);
        }
    }
    const offset = @sizeOf(Header) + ids.len * @sizeOf(u32);
    const x = std.mem.bytesAsSlice(f32, one.written()[offset..]);
    const y = std.mem.bytesAsSlice(f32, seven.written()[offset..]);
    for (x, y) |want, got| try std.testing.expectApproxEqAbs(want, got, 1e-3);
    // refPplOf reads the same perplexity off the file, no model run
    try std.testing.expectApproxEqRel(p1, refPplOf(one.written(), model.cfg.vocab_size, 0).?, 1e-9);
    try std.testing.expect(refPplOf(one.written(), model.cfg.vocab_size, 1) == null);
}

test "--skip: the context is prefilled, only the rest measured; its rows are the full run's" {
    const a = std.testing.allocator;
    var ckpt = engine.Checkpoint.init(a);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(a, &ckpt, engine.testdata.config);
    defer model.deinit();
    var st = try engine.State.init(a, &model);
    defer st.deinit();
    var ids: [300]u32 = undefined;
    var rng = std.Random.DefaultPrng.init(4);
    for (&ids) |*id| id.* = rng.random().uintLessThan(u32, @intCast(model.cfg.vocab_size));
    var full: std.Io.Writer.Allocating = .init(a);
    defer full.deinit();
    _ = try saveBatched(&model, &st, &ids, 0, &full.writer, null, 1);
    defer kld_zig.skip = 0;
    kld_zig.skip = 280;
    st.reset(&model);
    var part: std.Io.Writer.Allocating = .init(a);
    defer part.deinit();
    _ = try saveBatched(&model, &st, &ids, 0, &part.writer, null, 1);
    const V = model.cfg.vocab_size;
    const base = @sizeOf(Header) + ids.len * 4;
    try std.testing.expectEqual(base + 19 * V * 4, part.written().len);
    const x = std.mem.bytesAsSlice(f32, full.written()[base + 280 * V * 4 ..]);
    const y = std.mem.bytesAsSlice(f32, part.written()[base..]);
    for (x, y) |want, got| try std.testing.expectApproxEqAbs(want, got, 2e-3 * (1 + @abs(want)));
    st.reset(&model);
    var got = try compareBatched(a, &model, &st, part.written(), 0, null, 1);
    defer got.deinit(a);
    try std.testing.expectEqual(@as(usize, 19), got.summary().positions);
    try std.testing.expectApproxEqAbs(@as(f64, 0), got.summary().kl_max, 1e-7);
}

test "kld batch sizes 1 and 7 agree and can read each other's reference files" {
    const testing = std.testing;
    const io = testing.io;
    const gpa = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = engine.testdata.config });
    try tmp.dir.writeFile(io, .{ .sub_path = "model.safetensors", .data = engine.testdata.model });
    try tmp.dir.writeFile(io, .{
        .sub_path = "tokenizer.json",
        .data =
        \\{"model":{"type":"BPE","vocab":{"a":231,"b":101,"c":88,"d":175,"e":303,"f":257,"g":283,"h":173},"merges":[]}}
        ,
    });
    var input: [264]u8 = undefined;
    for (0..input.len / 8) |i| @memcpy(input[i * 8 ..][0..8], "abcdefgh");
    try tmp.dir.writeFile(io, .{ .sub_path = "text.txt", .data = &input });
    const dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ testing.TmpDir.parent_dir_path, tmp.sub_path });
    const text_file = try std.fs.path.join(a, &.{ dir, "text.txt" });
    const experts = try std.fs.path.join(a, &.{ dir, "experts.q4x" });
    const refs = [_][]const u8{
        try std.fs.path.join(a, &.{ dir, "one.ref" }),
        try std.fs.path.join(a, &.{ dir, "seven.ref" }),
    };
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try testing.expectEqual(0, try @import("quant.zig").run(io, gpa, a, &.{
        "--model", dir, "--out", experts, "--threads", "1",
    }, &out.writer));

    const sizes = [_][]const u8{ "1", "7" };
    for (sizes, refs) |size, path| {
        out.writer.end = 0;
        try testing.expectEqual(0, try run(io, gpa, a, &.{
            "--model", dir,  "--text",    text_file, "--save", path,  "--tokens", "261",
            "--batch", size, "--threads", "1",       "--gpu",  "off",
        }, &out.writer));
        try testing.expect(std.mem.indexOf(u8, out.written(), "260/260 positions, ") != null);
    }

    var baseline: Result = .{};
    defer baseline.deinit(gpa);
    for (refs, 0..) |path, ref_index| {
        for (sizes, 0..) |size, batch_index| {
            out.writer.end = 0;
            var result: Result = .{};
            defer result.deinit(gpa);
            const json = try std.fs.path.join(a, &.{ dir, "kl.json" });
            try testing.expectEqual(0, try runWithResult(io, gpa, a, &.{
                "--model", dir,  "--experts", experts, "--ref", path,
                "--batch", size, "--threads", "1",     "--gpu", "off",
                "--json",  json,
            }, &out.writer, &result));
            const jr = try std.Io.Dir.cwd().readFileAlloc(io, json, a, .limited(4096));
            const jv = try std.json.parseFromSliceLeaky(struct { positions: usize, kl: f64, top1: f64 }, a, jr, .{ .ignore_unknown_fields = true });
            try testing.expectEqual(@as(usize, 260), jv.positions);
            try testing.expectApproxEqRel(result.rep.mean(), jv.kl, 1e-9);
            try testing.expect(std.mem.indexOf(u8, out.written(), "260/260 positions, ") != null);
            try testing.expectEqual(260, result.rep.kls.items.len);
            if (ref_index == 0 and batch_index == 0) {
                std.mem.swap(Result, &baseline, &result);
                continue;
            }
            try testing.expectEqual(0, result.nonfinite);
            // Report.print sorts the KL values. Comparing all of them covers the reported percentiles.
            for (baseline.rep.kls.items, result.rep.kls.items) |want, got| {
                try testing.expectApproxEqAbs(want, got, 1e-4);
            }
            try testing.expectApproxEqAbs(baseline.rep.mean(), result.rep.mean(), 1e-4);
            try testing.expectEqual(baseline.rep.top1_same, result.rep.top1_same);
            // Perplexity exponentiates the mean NLL, so compare its relative error.
            try testing.expectApproxEqRel(@exp(baseline.rep.nll_ref / 260), @exp(result.rep.nll_ref / 260), 1e-4);
            try testing.expectApproxEqRel(@exp(baseline.rep.nll_got / 260), @exp(result.rep.nll_got / 260), 1e-4);
        }
    }
}

test {
    _ = @import("../../../tests/speed/quality/kld_xsens.zig");
    _ = @import("../../../tests/speed/quality/kld_topk.zig");
    _ = @import("../../../tests/speed/quality/kld_paired.zig");
    _ = @import("../../../tests/speed/quality/kld_domains.zig");
}

test "Ctrl+C stops kld at the next chunk" {
    const a = std.testing.allocator;
    var ckpt = engine.Checkpoint.init(a);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(a, &ckpt, engine.testdata.config);
    defer model.deinit();
    var st = try engine.State.init(a, &model);
    defer st.deinit();
    var ids: [40]u32 = undefined;
    for (&ids, 0..) |*id, i| id.* = @intCast(i * 7 % model.cfg.vocab_size);
    var w: std.Io.Writer.Allocating = .init(a);
    defer w.deinit();
    shutdown.request();
    defer shutdown.reset();
    try std.testing.expectError(error.Interrupted, saveBatched(&model, &st, &ids, 0, &w.writer, null, 4));
    // the header and tokens only: no chunk of logits went out after the stop
    try std.testing.expectEqual(@sizeOf(Header) + ids.len * 4, w.written().len);
}
