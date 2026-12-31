//! The quality gate's thresholds and verdicts (docs/04 ship gates).
const std = @import("std");
const kld = @import("kld.zig");

/// A bound: within `target` passes, past `fail` fails, between is a miss.
pub const Limit = struct { target: f64, fail: f64 };

/// Defaults are docs/04's gates; a JSON file (dev_tools/gate/thresholds.json) may override any.
pub const Thresholds = struct {
    mean_kl: Limit = .{ .target = 0.040, .fail = 0.050 },
    p99_kl: Limit = .{ .target = 0.50, .fail = 0.80 },
    code_mean_kl: Limit = .{ .target = 0.030, .fail = 0.040 },
    top1: Limit = .{ .target = 0.935, .fail = 0.920 }, // higher is better
    top5: Limit = .{ .target = 0.996, .fail = 0.993 }, // reference top token in our top 5
    /// A reference whose own perplexity on its text exceeds this is stale or wrong.
    max_ref_ppl: f64 = 100,
    /// Sets the refs dir must hold; a missing one fails the gate.
    sets: []const []const u8 = &.{ "prose", "code", "tools", "math" },
};

pub fn parseThresholds(arena: std.mem.Allocator, json: []const u8) !Thresholds {
    return std.json.parseFromSliceLeaky(Thresholds, arena, json, .{});
}

pub const Verdict = enum { pass, miss, fail };

pub const Check = struct {
    metric: []const u8,
    value: f64,
    limit: Limit,
    higher: bool = false,
    verdict: Verdict,
};

fn judge(metric: []const u8, value: f64, l: Limit, higher: bool) Check {
    const v: Verdict = if (std.math.isNan(value))
        .fail
    else if (higher)
        (if (value >= l.target) .pass else if (value >= l.fail) .miss else .fail)
    else
        (if (value <= l.target) .pass else if (value <= l.fail) .miss else .fail);
    return .{ .metric = metric, .value = value, .limit = l, .higher = higher, .verdict = v };
}

pub const Kind = enum { general, code };

/// A set's kind by name: "code*" is code.
pub fn kindOf(name: []const u8) Kind {
    return if (std.mem.startsWith(u8, name, "code")) .code else .general;
}

pub const Set = struct {
    name: []const u8,
    path: []const u8,
    kind: Kind,
    s: kld.Summary,
    checks: []Check,
    verdict: Verdict,
    buckets: [kld.buckets.len]kld.Summary = @splat(.{}),
    bucket_checks: [kld.buckets.len][]Check = @splat(&.{}),
    ref_ppl: f64 = 0,
};

pub const Report = struct {
    sets: []Set,
    overall: Set,
    missing: []const []const u8,
    verdict: Verdict,
};

fn worst(checks: []const Check) Verdict {
    var v: Verdict = .pass;
    for (checks) |c| v = @fromBackingInt(@intCast(@max(@backingInt(v), @backingInt(c.verdict))));
    return v;
}

/// The checks for one set (or the pooled overall, as a general set).
pub fn checkSet(arena: std.mem.Allocator, name: []const u8, path: []const u8, kind: Kind, s: kld.Summary, th: *const Thresholds) !Set {
    return checkSetFull(arena, name, path, kind, s, &.{}, 0, th);
}

pub fn checkSetFull(arena: std.mem.Allocator, name: []const u8, path: []const u8, kind: Kind, s: kld.Summary, bk: []const kld.Summary, ref_ppl: f64, th: *const Thresholds) !Set {
    const cs = try arena.alloc(Check, 5);
    cs[0] = if (kind == .code) judge("code_mean_kl", s.kl_mean, th.code_mean_kl, false) else judge("mean_kl", s.kl_mean, th.mean_kl, false);
    cs[1] = judge("p99_kl", s.kl_p99, th.p99_kl, false);
    cs[2] = judge("top1", s.top1, th.top1, true);
    cs[3] = judge("top5", s.top5, th.top5, true);
    // any NaN or infinite logit fails: KL cannot see it
    cs[4] = judge("nonfinite_positions", @floatFromInt(s.nonfinite), .{ .target = 0, .fail = 0 }, false);
    var set: Set = .{ .name = name, .path = path, .kind = kind, .s = s, .checks = cs, .verdict = worst(cs), .ref_ppl = ref_ppl };
    for (bk, 0..) |b, bi| {
        set.buckets[bi] = b;
        if (b.positions == 0) continue;
        const bc = try arena.alloc(Check, 2);
        bc[0] = if (kind == .code) judge("code_mean_kl", b.kl_mean, th.code_mean_kl, false) else judge("mean_kl", b.kl_mean, th.mean_kl, false);
        bc[1] = judge("p99_kl", b.kl_p99, th.p99_kl, false);
        set.bucket_checks[bi] = bc;
        set.verdict = @fromBackingInt(@intCast(@max(@backingInt(set.verdict), @backingInt(worst(bc)))));
    }
    return set;
}

/// Judge every set and the pool of all of them. `results` is consumed (sorted in place).
pub fn build(arena: std.mem.Allocator, gpa: std.mem.Allocator, names: []const []const u8, paths: []const []const u8, results: []kld.Result, th: *const Thresholds) !Report {
    var all: kld.Result = .{};
    defer all.deinit(gpa);
    const sets = try arena.alloc(Set, results.len);
    var v: Verdict = .pass;
    for (results, names, paths, sets) |*r, n, p, *s| {
        try all.merge(gpa, r);
        s.* = try checkSetFull(arena, n, p, kindOf(n), r.summary(), &r.bucketSummaries(), r.refPpl(), th);
        v = @fromBackingInt(@intCast(@max(@backingInt(v), @backingInt(s.verdict))));
    }
    var missing: std.ArrayList([]const u8) = .empty;
    for (th.sets) |want| {
        for (names) |n| {
            if (std.mem.eql(u8, n, want)) break;
        } else try missing.append(arena, want);
    }
    const overall = try checkSetFull(arena, "overall", "", .general, all.summary(), &all.bucketSummaries(), 0, th);
    v = @fromBackingInt(@intCast(@max(@backingInt(v), @backingInt(overall.verdict))));
    if (missing.items.len > 0 or results.len == 0) v = .fail;
    return .{ .sets = sets, .overall = overall, .missing = missing.items, .verdict = v };
}

test "verdicts: higher-is-better edges, infinity, code kind, NaN fails the set" {
    const t: Limit = .{ .target = 0.935, .fail = 0.920 };
    try std.testing.expectEqual(Verdict.pass, judge("t", 0.935, t, true).verdict);
    try std.testing.expectEqual(Verdict.pass, judge("t", 1.0, t, true).verdict);
    try std.testing.expectEqual(Verdict.miss, judge("t", 0.92, t, true).verdict);
    try std.testing.expectEqual(Verdict.fail, judge("t", 0.9199, t, true).verdict);
    const l: Limit = .{ .target = 0.04, .fail = 0.05 };
    try std.testing.expectEqual(Verdict.miss, judge("m", 0.05, l, false).verdict);
    try std.testing.expectEqual(Verdict.fail, judge("m", std.math.inf(f64), l, false).verdict);
    try std.testing.expectEqual(Kind.code, kindOf("code"));
    try std.testing.expectEqual(Kind.code, kindOf("code-tools"));
    try std.testing.expectEqual(Kind.general, kindOf("prose"));
    try std.testing.expectEqual(Kind.general, kindOf(""));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const th: Thresholds = .{};
    // a code set is judged by code_mean_kl, and any nonfinite position fails the set
    const s = try checkSet(a, "code", "r/code.logits", .code, .{ .positions = 10, .kl_mean = 0.045, .kl_p99 = 0.4, .top1 = 0.99, .top5 = 0.999, .nonfinite = 2 }, &th);
    try std.testing.expectEqualStrings("code_mean_kl", s.checks[0].metric);
    try std.testing.expectEqual(Verdict.fail, s.checks[4].verdict);
    try std.testing.expectEqual(Verdict.fail, s.verdict);
    const ok = try checkSet(a, "prose", "r/prose.logits", .general, .{ .positions = 10, .kl_mean = 0.045, .kl_p99 = 0.4, .top1 = 0.93, .top5 = 0.999 }, &th);
    try std.testing.expectEqualStrings("mean_kl", ok.checks[0].metric);
    try std.testing.expectEqual(Verdict.miss, ok.verdict); // mean 0.045 in (0.04, 0.05], top1 0.93 in [0.92, 0.935)
}

test "build: missing sets fail the gate, an empty run fails, buckets lift the verdict" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const gpa = std.testing.allocator;
    const th: Thresholds = .{};
    // no results at all: fail, and every wanted set is missing
    var no_names: [0][]const u8 = .{};
    var no_paths: [0][]const u8 = .{};
    var no_results: [0]kld.Result = .{};
    const empty = try build(a, gpa, &no_names, &no_paths, &no_results, &th);
    try std.testing.expectEqual(Verdict.fail, empty.verdict);
    try std.testing.expectEqual(@as(usize, 4), empty.missing.len);
    // one good set still fails the gate: the other three are missing
    var r: kld.Result = .{};
    defer r.deinit(gpa);
    try r.rep.kls.append(gpa, 0.01);
    r.rep.top1_same = 1;
    r.top5_has = 1;
    r.top5_shared = 5;
    r.rep.nll_ref = 2.0;
    r.rep.nll_got = 2.0;
    var rr = [_]kld.Result{r};
    const one = try build(a, gpa, &.{"prose"}, &.{"r/prose.logits"}, &rr, &th);
    // build consumed (sorted) r; the report's own copy is judged here
    try std.testing.expectEqual(Verdict.fail, one.verdict);
    try std.testing.expectEqual(@as(usize, 3), one.missing.len);
    try std.testing.expectEqual(Verdict.pass, one.sets[0].verdict);
    try std.testing.expectEqual(@as(f64, @exp(2.0)), one.sets[0].s.ppl_ref);
}

test "parseThresholds: defaults survive, bad JSON and unknown empty are refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const th = try parseThresholds(arena.allocator(), "{}");
    try std.testing.expectEqual(@as(f64, 0.04), th.mean_kl.target);
    try std.testing.expectEqual(@as(f64, 100), th.max_ref_ppl);
    try std.testing.expectEqual(@as(usize, 4), th.sets.len);
    try std.testing.expectError(error.SyntaxError, parseThresholds(arena.allocator(), "not json"));
}

test "verdicts at the limits" {
    const l: Limit = .{ .target = 0.04, .fail = 0.05 };
    try std.testing.expectEqual(Verdict.pass, judge("m", 0.04, l, false).verdict);
    try std.testing.expectEqual(Verdict.miss, judge("m", 0.045, l, false).verdict);
    try std.testing.expectEqual(Verdict.fail, judge("m", 0.108, l, false).verdict);
    try std.testing.expectEqual(Verdict.fail, judge("m", std.math.nan(f64), l, false).verdict);
    const t: Limit = .{ .target = 0.935, .fail = 0.92 };
    try std.testing.expectEqual(Verdict.fail, judge("t", 0.865, t, true).verdict);
    try std.testing.expectEqual(Verdict.miss, judge("t", 0.93, t, true).verdict);
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const th = try parseThresholds(a.allocator(), "{\"mean_kl\":{\"target\":0.1,\"fail\":0.2},\"sets\":[\"x\"]}");
    try std.testing.expectEqual(@as(f64, 0.2), th.mean_kl.fail);
    try std.testing.expectEqual(@as(f64, 0.80), th.p99_kl.fail);
    try std.testing.expectEqualStrings("x", th.sets[0]);
}
