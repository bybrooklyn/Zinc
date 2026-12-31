//! Top-k KL: the bound against the full KL, and the domain dump and compare end to end
//! on the tiny model.
const std = @import("std");
const engine = @import("../../../engine/models/qwen4/model.zig");
const topk = @import("kld_topk.zig");
const kld = @import("../../../app/commands/make_models/kld.zig");
const t = std.testing;

fn rep(a: std.mem.Allocator, s: []const u8, n: usize) ![]u8 {
    const r = try a.alloc(u8, s.len * n);
    for (0..n) |i| @memcpy(r[i * s.len ..][0..s.len], s);
    return r;
}

/// A reference record from full logits.
fn record(a: std.mem.Allocator, ref: []const f32, k: usize, next: u32) ![]u8 {
    const r = try a.alloc(u8, topk.recBytes(k));
    const ids = try a.alloc(u32, k);
    const vals = try a.alloc(f32, k);
    topk.topk(ref, ids, vals);
    var m: f32 = -std.math.inf(f32);
    for (ref) |v| m = @max(m, v);
    var s: f64 = 0;
    for (ref) |v| s += @exp(@as(f64, v) - m);
    const head = [2]f32{ @floatCast(@as(f64, m) + @log(s)), ref[next] };
    @memcpy(r[0..8], std.mem.sliceAsBytes(&head));
    @memcpy(r[8..][0 .. 4 * k], std.mem.sliceAsBytes(ids));
    @memcpy(r[8 + 4 * k ..], std.mem.sliceAsBytes(vals));
    return r;
}

test "topk: largest first; the full k equals the full KL, a small k is a lower bound" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ids: [3]u32 = undefined;
    var vals: [3]f32 = undefined;
    topk.topk(&.{ 0.5, 3, -1, 7, 2 }, &ids, &vals);
    try t.expectEqualSlices(u32, &.{ 3, 1, 4 }, &ids);
    var rng = std.Random.DefaultPrng.init(3);
    const r = rng.random();
    for (0..20) |_| {
        var p: [200]f32 = undefined;
        var q: [200]f32 = undefined;
        for (&p, &q) |*x, *y| {
            x.* = 4 * r.floatNorm(f32);
            y.* = x.* + 0.7 * r.floatNorm(f32);
        }
        const full = engine.kld.kl(&p, &q);
        const all = topk.position(try record(a, &p, p.len, 5), p.len, &q, 5);
        try t.expectApproxEqAbs(full, all.kl, 1e-4);
        try t.expectApproxEqAbs(engine.kld.nll(&p, 5), all.nll_ref, 1e-4);
        try t.expectApproxEqAbs(engine.kld.nll(&q, 5), all.nll, 1e-9);
        for ([_]usize{ 1, 8, 64 }) |k| {
            const part = topk.position(try record(a, &p, k, 5), k, &q, 5);
            try t.expect(part.kl <= full + 1e-6);
            try t.expect(part.mass <= 1.0 + 1e-6);
        }
    }
}

test "topk: intervals over windows and the KL gate" {
    const ci = topk.meanCi(&.{ 1, 2, 3, 4 });
    try t.expectApproxEqAbs(@as(f64, 2.5), ci[0], 1e-12);
    try t.expectApproxEqAbs(1.959964 * @sqrt(5.0 / 3.0 / 4.0), ci[1], 1e-9);
    var w: std.Io.Writer.Allocating = .init(t.allocator);
    defer w.deinit();
    const base = [_]topk.Summary{.{ .name = "wiki", .kl_mean = 0.05, .kl_hi = 0.06, .top1_lo = 0.85 }};
    try t.expect(!try topk.regressed(&.{.{ .name = "wiki", .kl_mean = 0.058, .top1 = 0.9 }}, &base, &w.writer));
    try t.expect(try topk.regressed(&.{.{ .name = "wiki", .kl_mean = 0.07, .top1 = 0.9 }}, &base, &w.writer));
    try t.expect(try topk.regressed(&.{.{ .name = "wiki", .kl_mean = 0.05, .top1 = 0.8 }}, &base, &w.writer));
}

test "topk: a NaN candidate and a domain missing from the baseline both fail the gate" {
    var w: std.Io.Writer.Allocating = .init(t.allocator);
    defer w.deinit();
    const base = [_]topk.Summary{.{ .name = "wiki", .kl_mean = 0.05, .kl_hi = 0.06, .top1_lo = 0.85 }};
    try t.expect(try topk.regressed(&.{.{ .name = "code", .kl_mean = 0.01, .top1 = 0.9 }}, &base, &w.writer));
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = [_]f32{ 2, 1, 0, -1 };
    const q = [_]f32{ std.math.nan(f32), 1, 0, -1 };
    const pos = topk.position(try record(a, &p, p.len, 0), p.len, &q, 0);
    try t.expect(std.math.isInf(pos.kl)); // not clamped to 0
}

test "kld: domains saved as top-k windows, compared, gated, and calibration text refused" {
    const io = t.io;
    const gpa = t.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = engine.testdata.config });
    try tmp.dir.writeFile(io, .{ .sub_path = "model.safetensors", .data = engine.testdata.model });
    try tmp.dir.writeFile(io, .{ .sub_path = "tokenizer.json", .data =
        \\{"model":{"type":"BPE","vocab":{"a":231,"b":101,"c":88,"d":175,"e":303,"f":257,"g":283,"h":173},"merges":[]}}
    });
    try tmp.dir.createDirPath(io, "kl");
    try tmp.dir.writeFile(io, .{ .sub_path = "kl/code.txt", .data = try rep(a, "abcdefgh", 12) });
    try tmp.dir.writeFile(io, .{ .sub_path = "kl/wiki.txt", .data = try rep(a, "hgfedcba", 9) });
    const dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ t.TmpDir.parent_dir_path, tmp.sub_path });
    const p = struct {
        fn f(al: std.mem.Allocator, d: []const u8, n: []const u8) []const u8 {
            return std.fs.path.join(al, &.{ d, n }) catch unreachable;
        }
    }.f;
    var out: std.Io.Writer.Allocating = .init(a);
    try t.expectEqual(0, try @import("../../../app/commands/make_models/quant.zig").run(io, gpa, a, &.{ "--model", dir, "--out", p(a, dir, "experts.q4x"), "--threads", "1" }, &out.writer));
    const common = [_][]const u8{ "--threads", "1", "--gpu", "off", "--batch", "7" };
    try t.expectEqual(0, try kld.run(io, gpa, a, &([_][]const u8{ "--model", dir, "--texts", p(a, dir, "kl"), "--save-topk", p(a, dir, "ref"), "--window", "40", "--topk", "16" } ++ common), &out.writer));
    // 96 and 72 tokens: windows of 40, 40, 16 and 40, 32
    var n: usize = 0;
    var d = try tmp.dir.openDir(io, "ref", .{ .iterate = true });
    var it = d.iterate();
    while (try it.next(io)) |e| n += @intFromBool(std.mem.endsWith(u8, e.name, ".topk"));
    d.close(io);
    try t.expectEqual(@as(usize, 5), n);
    // a second save finds every window done
    out.clearRetainingCapacity();
    try t.expectEqual(0, try kld.run(io, gpa, a, &([_][]const u8{ "--model", dir, "--texts", p(a, dir, "kl"), "--save-topk", p(a, dir, "ref"), "--window", "40", "--topk", "16" } ++ common), &out.writer));
    try t.expect(std.mem.indexOf(u8, out.written(), "window") == null);

    const json = p(a, dir, "kl.json");
    try t.expectEqual(0, try kld.run(io, gpa, a, &([_][]const u8{ "--model", dir, "--experts", p(a, dir, "experts.q4x"), "--ref-topk", p(a, dir, "ref"), "--json", json } ++ common), &out.writer));
    const body = try tmp.dir.readFileAlloc(io, "kl.json", a, .limited(1 << 20));
    const v = try std.json.parseFromSliceLeaky(struct { domains: []const topk.Summary }, a, body, .{ .ignore_unknown_fields = true });
    try t.expectEqual(@as(usize, 3), v.domains.len);
    try t.expectEqualStrings("code", v.domains[0].name);
    try t.expectEqual(@as(usize, 39 + 39 + 15), v.domains[0].positions);
    try t.expectEqual(@as(usize, 3), v.domains[0].windows);
    try t.expectEqualStrings("all", v.domains[2].name);
    try t.expect(v.domains[2].kl_mean > 0 and v.domains[2].kl_lo <= v.domains[2].kl_mean and v.domains[2].kl_mean <= v.domains[2].kl_hi);
    try t.expect(v.domains[2].mass > 0 and v.domains[2].mass <= 1.0001); // the tiny model is near uniform
    // the run is its own baseline: no regression
    try t.expectEqual(0, try kld.run(io, gpa, a, &([_][]const u8{ "--model", dir, "--experts", p(a, dir, "experts.q4x"), "--ref-topk", p(a, dir, "ref"), "--baseline", json } ++ common), &out.writer));
    // a text that quotes the calibration text is not held out
    try tmp.dir.writeFile(io, .{ .sub_path = "kl/leak.txt", .data = @import("../../../app/setup/setup_steps.zig").calib_text[0..4000] });
    try t.expectEqual(4, try kld.run(io, gpa, a, &([_][]const u8{ "--model", dir, "--texts", p(a, dir, "kl"), "--save-topk", p(a, dir, "ref2") } ++ common), &out.writer));
}

fn refFile(a: std.mem.Allocator, tokens: u32, k: u32, version: u32) ![]u8 {
    const want = @sizeOf(topk.Header) + @as(usize, tokens) * 4 + (@as(usize, tokens) -| 1) * topk.recBytes(k);
    const buf = try a.alloc(u8, want);
    var h: topk.Header = .{ .version = version, .k = k, .vocab = 99, .fingerprint = 7, .tokens = tokens, .window = 5 };
    @memcpy(h.domain[0..4], "code");
    @memcpy(buf[0..@sizeOf(topk.Header)], std.mem.asBytes(&h));
    return buf;
}

test "topk header: a well-formed file parses; short, bad magic/version, tokens<2, k=0, truncated and oversized refuse" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try refFile(a, 3, 2, 1);
    const h = topk.header(good).?;
    try t.expectEqualSlices(u8, "Q4ZT", &h.magic);
    try t.expectEqual(@as(u32, 1), h.version);
    try t.expectEqual(@as(u32, 2), h.k);
    try t.expectEqual(@as(u32, 99), h.vocab);
    try t.expectEqual(@as(u32, 3), h.tokens);
    try t.expectEqual(@as(u64, 7), h.fingerprint);
    try t.expectEqualSlices(u8, "code", h.domain[0..4]);
    try t.expect(topk.header(good[0..8]) == null); // shorter than a Header
    try t.expect(topk.header(good[0 .. good.len - 1]) == null); // truncated by one byte
    const big = try a.alloc(u8, good.len + 1);
    @memcpy(big[0..good.len], good);
    try t.expect(topk.header(big) == null); // one trailing byte too many
    const bad_magic = try a.dupe(u8, good);
    bad_magic[0] = 'X';
    try t.expect(topk.header(bad_magic) == null);
    try t.expect(topk.header(try refFile(a, 3, 2, 2)) == null); // version 2
    try t.expect(topk.header(try refFile(a, 1, 2, 1)) == null); // tokens < 2: no positions
    try t.expect(topk.header(try refFile(a, 0, 2, 1)) == null);
    try t.expect(topk.header(try refFile(a, 3, 0, 1)) == null); // k = 0
}

test "topk: ties keep the earlier index, and k=0 asks for nothing" {
    var ids: [2]u32 = undefined;
    var vals: [2]f32 = undefined;
    topk.topk(&.{ 1, 3, 3, 2 }, &ids, &vals);
    try t.expectEqualSlices(u32, &.{ 1, 2 }, &ids);
    try t.expectEqualSlices(f32, &.{ 3, 3 }, &vals);
    topk.topk(&.{ 5, 5, 5 }, &ids, &vals);
    try t.expectEqualSlices(u32, &.{ 0, 1 }, &ids);
    topk.topk(&.{ 1, 2 }, &.{}, &.{}); // k=0 was a vals[-1] underflow panic
    topk.topk(&.{}, &ids, &vals); // empty input leaves the buffers alone
}

test "summary: empty accumulator, clamped intervals, and merge adds up" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqual([2]f64{ 0, 0 }, topk.meanCi(&.{}));
    try t.expectEqual([2]f64{ 2.5, 0 }, topk.meanCi(&.{2.5}));
    var acc: topk.Acc = .{};
    defer acc.deinit(a);
    const empty = try topk.summary(a, "none", &acc);
    try t.expectEqualStrings("none", empty.name);
    try t.expectEqual(@as(usize, 0), empty.positions);
    try t.expectEqual(@as(f64, 0), empty.kl_mean);
    try t.expectEqual(@as(f64, 0), empty.ppl);
    // one window over two positions: KL mean 0.2 over windows {0, 0.4} -> CI crosses 0, clamped
    try acc.kls.appendSlice(a, &.{ 0.1, 0.3 });
    try acc.win_kl.appendSlice(a, &.{ 0, 0.4 });
    try acc.win_top1.appendSlice(a, &.{ 0, 1 });
    try acc.win_nll.appendSlice(a, &.{ 1, 3 });
    acc.top1 = 1;
    acc.nll_ref = 1; // 0.5 a position
    acc.nll = 4; // 2 a position
    acc.mass = 1.6; // 0.8 a position
    const pre = try topk.summary(a, "wiki", &acc);
    try t.expectEqual(@as(f64, 0), pre.kl_lo); // 0.2 - 1.96*sqrt(0.08/2) < 0: clamped at 0
    try t.expectApproxEqAbs(0.2 + 1.959964 * @sqrt(@as(f64, 0.04)), pre.kl_hi, 1e-9);
    var other: topk.Acc = .{};
    defer other.deinit(a);
    try other.kls.append(a, 0.5);
    try other.win_kl.append(a, 0.5);
    other.top1 = 1;
    other.nll_ref = 0.5;
    other.nll = 1;
    other.mass = 0.4;
    try topk.merge(a, &acc, &other);
    const s = try topk.summary(a, "wiki", &acc);
    try t.expectEqual(@as(usize, 3), s.positions);
    try t.expectEqual(@as(usize, 3), s.windows);
    try t.expectApproxEqAbs(0.3, s.kl_mean, 1e-12); // (0.1+0.3+0.5)/3
    try t.expect(s.kl_lo >= 0 and s.kl_lo <= s.kl_mean);
    try t.expect(s.kl_hi > s.kl_mean);
    try t.expectApproxEqAbs(0.3, s.kl_median, 1e-12);
    try t.expectApproxEqAbs(0.5, s.kl_p99, 1e-12);
    try t.expectApproxEqAbs(@as(f64, 2) / 3, s.top1, 1e-12);
    try t.expectApproxEqAbs(@exp(0.5), s.ppl_ref, 1e-12); // (1+0.5)/3
    try t.expectApproxEqAbs(@exp(@as(f64, 5) / 3), s.ppl, 1e-12);
    try t.expect(s.ppl_lo <= s.ppl and s.ppl <= s.ppl_hi);
    try t.expectApproxEqAbs(@as(f64, 2) / 3, s.mass, 1e-12); // (1.6+0.4)/3
}
