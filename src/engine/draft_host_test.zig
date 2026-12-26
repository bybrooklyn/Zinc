//! Drafting on the processor with the experts as pages of the model's file: what a round is priced by,
//! what the drive is asked for before it, and the head's entries that wait for the next draft.
const std = @import("std");
const t = std.testing;
const engine = @import("model.zig");
const xtier = @import("xtier.zig");
const xpaged = @import("xpaged.zig");
const xahead = @import("xahead.zig");
const sr = @import("spec_route.zig");
const Sel = @import("spec_sel.zig").Sel;
const Depth = @import("spec.zig").Depth;
const MtpDrafter = @import("spec.zig").MtpDrafter;
const Fix = @import("xtier_round_test.zig").Fix;
const windows = @import("builtin").os.tag == .windows;

fn wait(a: *xahead.Ahead, bytes: u64) !void {
    for (0..10_000) |_| {
        if (a.read.load(.monotonic) >= bytes) break;
        std.Io.sleep(t.io, .fromMilliseconds(1), .awake) catch {};
    }
    try t.expectEqual(bytes, a.read.load(.monotonic));
}

test "a draft whose experts would come from the drive is not verified; with them in memory it is" {
    if (windows) return error.SkipZigTest;
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    try xpaged.Paged.attach(f.t, t.allocator, 0);
    xtier.current = f.t;
    defer xtier.current = null;
    var st = try engine.State.init(t.allocator, &f.model);
    defer st.deinit();
    const s = Sel.create(t.allocator, &f.model) orelse return error.NoSel;
    defer s.destroy();
    const L = s.log.L;
    const k = s.log.k;
    const row = try t.allocator.alloc(u16, L * k);
    defer t.allocator.free(row);
    for ([_]u32{ 7, 9 }, 0..) |tok, j| { // the root's experts and the draft's: not one shared
        for (row, 0..) |*x, i| x.* = @intCast(j * k + i % k);
        s.table.learn(tok, row);
    }
    var d: Depth = .{};
    d.onFilePages();
    d.seed(&.{0.7});
    for (1..3) |n| d.ms[n] = ([_]f64{ 10, 12 })[n - 1]; // (this model has few layers)
    d.expert0 = 1;
    const p0 = f.t.paged.?;
    for (0..L) |li| for (0..k) |e| {
        _ = p0.touch(li * f.t.layers[0].gu.len + e, 1); // the root's are there
    };
    try t.expectEqual(0, s.choose(&d, &st, 0, 7, &.{9}, &.{}, 0, 0, null).ka);
    for (0..L) |li| for (k..2 * k) |e| {
        _ = p0.touch(li * f.t.layers[0].gu.len + e, 1);
    };
    try t.expectEqual(1, s.choose(&d, &st, 0, 7, &.{9}, &.{}, 0, 0, null).ka);
}

test "a draft's likely experts are asked of the drive before its round, and the right ones counted" {
    if (windows) return error.SkipZigTest;
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    try xpaged.Paged.attach(f.t, t.allocator, 0);
    f.t.ahead = xahead.Ahead.start(t.allocator, t.io, f.t) orelse return error.NoThreads;
    xtier.current = f.t;
    defer xtier.current = null;
    var st = try engine.State.init(t.allocator, &f.model);
    defer st.deinit();
    const s = Sel.create(t.allocator, &f.model) orelse return error.NoSel;
    defer s.destroy();
    const k = s.log.k;
    const row = try t.allocator.alloc(u16, s.log.L * k);
    defer t.allocator.free(row);
    for (row, 0..) |*x, i| x.* = @intCast(i % k); // experts 0..k of each layer
    s.table.learn(9, row);
    try t.expect(!f.t.here(0, 0));
    s.begin(&st, 0, 7, &.{9}, &.{}, 0);
    try t.expectEqual(s.log.L * k, s.n_early); // (the root is not known: nothing for it)
    try t.expect(f.t.here(0, 0));
    try t.expectEqual(0, f.t.counts[0].load(.monotonic)); // a guess is no use
    try wait(f.t.ahead.?, s.log.L * k * f.t.expert_bytes[0]);
    // the round routes the draft to expert 0 and to others in every layer
    var sel: [16]u32 = undefined;
    for (sel[0 .. 2 * k], 0..) |*e, i| e.* = @intCast(if (i == k) 0 else 5 + i % 3);
    for (0..s.log.L) |li| s.log.put(li, 2, sel[0 .. 2 * k], k);
    var d: Depth = .{};
    _ = s.end(&d, &st);
    try t.expectEqual(s.log.L * k, s.asked);
    try t.expectEqual(s.log.L, s.asked_right);
    // all of them there: the next round asks for none again
    s.begin(&st, 0, 9, &.{}, &.{}, 0);
    try t.expectEqual(0, std.mem.count(u16, s.early[0..s.n_early], &.{0}));
    s.abort(&st);
}

test "a head's own experts are read ahead too, until its file goes" {
    if (windows) return error.SkipZigTest;
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    try xpaged.Paged.attach(f.t, t.allocator, 0);
    const a = xahead.Ahead.start(t.allocator, t.io, f.t) orelse return error.NoThreads;
    f.t.ahead = a;
    var l = f.t.layers[2]; // the same matrices under another list: a layer the tier does not know
    l.gu = try t.allocator.dupe(@TypeOf(l.gu[0]), l.gu);
    defer t.allocator.free(l.gu);
    f.t.note(l, &.{1});
    try t.expectEqual(0, a.tail);
    a.setOther(l);
    if (@import("../sys/os.zig").darwin) return; // (there every use is asked for, and not counted as read)
    a.ask(f.t.hot.len + 1, true);
    a.wake();
    try wait(a, f.t.expert_bytes[2 * f.t.layers[0].gu.len + 1]);
    a.setOther(null);
    a.ask(f.t.hot.len + 2, true);
    a.wake();
    f.t.note(f.t.layers[0], &.{3}); // read after it: the other was passed over
    try wait(a, f.t.expert_bytes[2 * f.t.layers[0].gu.len + 1] + f.t.expert_bytes[3]);
}

test "MTP on the processor: accepted tokens that wait for the next draft change no draft" {
    const gpa = t.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var ckpt = engine.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(gpa, &ckpt, engine.testdata.config);
    defer model.deinit();
    var mck = engine.Checkpoint.init(gpa);
    defer mck.deinit();
    try mck.addSafetensors(try @import("mtp.zig").tinyMtpFile(a, model.cfg));
    var heads: [2]engine.Mtp = undefined;
    var drafters: [2]MtpDrafter = undefined;
    for (&heads, &drafters, 0..) |*h, *d, i| {
        h.* = try engine.Mtp.init(gpa, &model, &mck);
        d.* = try MtpDrafter.init(gpa, h);
        d.window = if (i == 0) 0 else 256; // 0: every entry goes in as it comes
    }
    defer for (&heads, &drafters) |*h, *d| {
        d.deinit(gpa);
        h.deinit();
    };
    const w = heads[0].state.streams.len;
    var prng = std.Random.DefaultPrng.init(4);
    const r = prng.random();
    const rows = try a.alloc(f32, 80 * w);
    for (rows) |*x| x.* = r.floatNorm(f32);
    var history: std.ArrayList(u32) = .empty;
    try history.appendSlice(a, &.{ 5, 6, 7 });
    for (&drafters) |*d| {
        d.drafter().prompt.?(d, &.{}, false);
        d.drafter().accept.?(d, history.items, rows[0 .. 3 * w]);
    }
    // rounds that keep 1 to 40 tokens, some of them without a draft before
    for ([_]usize{ 2, 1, 3, 1, 1, 40, 2, 1, 30, 5, 2 }, 0..) |keep, round| {
        const next = r.uintLessThan(u32, 300);
        try history.append(a, next);
        if (round % 4 != 3) {
            var got: [2][2]u32 = undefined;
            for (&drafters, &got) |*d, *g| try t.expectEqual(2, d.drafter().propose(d, history.items, g));
            try t.expectEqualSlices(u32, &got[0], &got[1]);
            for (drafters[0].conf[0..2], drafters[1].conf[0..2]) |x, y| try t.expectApproxEqAbs(x, y, 1e-5);
            try t.expectEqual(0, drafters[1].late_t.items.len);
        }
        const from = history.items.len - 1;
        for (1..keep) |_| try history.append(a, r.uintLessThan(u32, 300));
        for (&drafters) |*d| d.drafter().accept.?(d, history.items[from..], rows[round * w ..][0 .. keep * w]);
    }
}

test "a reply's first draft, slow for the prompt's sake, does not end drafting on file pages" {
    var d: Depth = .{};
    d.onFilePages();
    d.seed(&.{0.7});
    const ms = std.time.ns_per_ms;
    try t.expect(d.pick(3) > 0);
    d.timed(2, 87 * ms, 120 * ms, 1, null);
    try t.expect(d.draft_ms < 7);
    d.timed(1, 62 * ms, 0, 0, null);
    d.timed(3, 93 * ms, 6 * ms, 2, null);
    var drafts: usize = 0;
    for (0..32) |_| drafts += @intFromBool(d.pick(3) > 0);
    try t.expect(drafts > 24);
}

/// Tokens a second of `rounds` rounds on a Mac whose rounds of 1.. rows take `ms`; fixed: that depth always.
fn onMac(ms: [4]f64, take: [3]f64, rounds: usize, fixed: ?usize) f64 {
    var d: Depth = .{};
    d.onFilePages();
    d.seed(&@import("spec.zig").mtp_prior);
    var prng = std.Random.DefaultPrng.init(3);
    const r = prng.random();
    var tokens: f64 = 0;
    var all: f64 = 0;
    for (0..rounds) |i| {
        const k = fixed orelse d.pick(3);
        var ok: usize = 0;
        while (ok < k and r.float(f64) < take[ok]) ok += 1;
        const cold = 1 + 0.4 * @exp(-@as(f64, @floatFromInt(i)) / 4); // (the first rounds after a prompt)
        const one = ms[k] * cold * (0.9 + 0.2 * r.float(f64));
        d.timed(k + 1, @intFromFloat(one * 1e6), k * 2_800_000, k, null);
        d.observe(ok, k);
        tokens += @floatFromInt(ok + 1);
        all += one + 2.8 * @as(f64, @floatFromInt(k));
    }
    return 1000 * tokens / all;
}

test "on file pages the depth follows this machine's measured rounds, not the start table" {
    // a chat of 4,000 tokens: a second draft costs more than it brings; a short one: it pays; one where none does
    for ([_][4]f64{ .{ 58, 88, 125, 152 }, .{ 62, 79, 93, 158 }, .{ 50, 110, 160, 210 } }, [_][3]f64{ .{ 0.64, 0.54, 0.6 }, .{ 0.63, 0.75, 0.6 }, .{ 0.6, 0.5, 0.5 } }) |ms, take| {
        var best: f64 = 0;
        for (0..4) |k| best = @max(best, onMac(ms, take, 4000, k));
        try t.expect(onMac(ms, take, 4000, null) > 0.95 * best);
    }
}

test "on file pages 0, 1 and 2 drafts are timed before one is chosen, and all of them again later" {
    var d: Depth = .{};
    d.onFilePages();
    d.seed(&.{0.7});
    const ms = std.time.ns_per_ms;
    for ([_]usize{ 1, 0, 2, 1, 0, 2 }) |want| {
        const k = d.pick(3);
        try t.expectEqual(want, k);
        d.timed(k + 1, ([_]u64{ 62, 79, 93 })[k] * ms, 3 * k * ms, k, null);
    }
    var n: [4]usize = @splat(0);
    for (0..64) |_| n[d.pick(3)] += 1;
    try t.expect(n[2] > 50 and n[0] >= 2 and n[1] >= 2 and n[3] >= 1);
    // a drafter with nothing to say does not hold the choice up for ever
    var e: Depth = .{};
    e.onFilePages();
    for (0..20) |_| {
        _ = e.pick(3);
        e.timed(1, 60 * ms, 0, 0, null);
    }
    try t.expect(e.rounds > 16 and e.pick(0) == 0);
}

test "ZINC_DRAFT_DEPTH: that many drafts every round" {
    const env = struct {
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    if (windows) return error.SkipZigTest;
    const pc = @import("../sys/pc.zig");
    defer _ = env.unsetenv("ZINC_DRAFT_DEPTH");
    var d: Depth = .{};
    d.onFilePages();
    for ([_][*:0]const u8{ "0", "2", "9" }, [_]usize{ 0, 2, 3 }) |v, want| {
        _ = pc.setenv("ZINC_DRAFT_DEPTH", v, 1);
        for (0..70) |_| try t.expectEqual(want, d.pick(3));
        try t.expect(d.probe);
    }
    _ = pc.setenv("ZINC_DRAFT_DEPTH", "", 1);
    d.rounds = 0;
    try t.expectEqual(1, d.pick(3)); // the choice again: its first look
}
