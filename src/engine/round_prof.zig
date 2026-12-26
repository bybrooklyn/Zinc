//! ZINC_ROUND_PROF=1: where decode's time goes with drafts, for `serve` and `gen`. The host's
//! clock is always in exactly one part, so the parts add up to the time between a reply's first
//! round and its last. =2: the card's too, from events around each job of a round (a round
//! routed on the card, xround.zig): working, waiting for the CPU's experts, or with nothing
//! queued. One line a reply. Off, a call is one branch.
const std = @import("std");
const debug_env = @import("debug_env");
const hal = @import("../gpu/hal.zig");
const B = hal.Backend;

pub const Part = enum {
    off, // not decode (a prompt, no request): not counted
    draft, // the drafter, its waits for the card included
    launch, // the round's jobs made ready and queued, routing counted, fills
    card, // waiting for the card: a layer's routing
    experts, // the CPU's experts
    rows, // n-gram rows read
    ngrams, // the rest of the n-gram layers
    last, // waiting for the round's end: the last layers, the logits, their way down
    sample,
    keep, // the kept rows into the state
    step, // a token alone, without drafts
    rest, // the drafter told, tokens handed over, the loop
};
const n_parts = std.enums.values(Part).len;
/// Rounds of this many rows or more share a line.
const most_rows = 10;

pub var on = false;
pub var card = false;

const Sizes = struct { n: u64 = 0, ns: u64 = 0, kept: u64 = 0, read: u64 = 0, pairs: u64 = 0, hits: u64 = 0 };
/// A reply's rounds up to here, then up to there, then the rest: the first ones find the expert
/// cache as the prompt left it.
const starts = [_]u64{ 4, 16, std.math.maxInt(u64) };
const Sum = struct {
    ns: [n_parts]u64 = @splat(0),
    rounds: u64 = 0,
    rows: u64 = 0,
    kept: u64 = 0,
    drafted: u64 = 0,
    pairs: u64 = 0, // (row, expert) pairs, of them from VRAM, and distinct experts the CPU read
    hits: u64 = 0,
    read: u64 = 0,
    by: [most_rows + 1]Sizes = @splat(.{}),
    age: [starts.len]Sizes = @splat(.{}),
    work_ms: f64 = 0,
    gate_ms: f64 = 0,
    idle_ms: f64 = 0,
    jobs: u64 = 0,

    fn wall(s: *const Sum) u64 {
        var t: u64 = 0;
        for (s.ns) |v| t += v;
        return t - s.ns[@backingInt(Part.off)];
    }
};
var sum: Sum = .{};
var cur: Part = .off;
var since: u64 = 0;
var seen: u64 = 0; // wall at the last round's end
var counted: [3]u64 = @splat(0);
const Counts = @import("round_dev.zig").Prof;

/// For tests: the clock.
pub var clock: *const fn () u64 = @import("gpu.zig").Gpu.now;

pub fn init() void {
    const v = debug_env.roundProf();
    on = v > 0;
    card = v > 1;
}

/// The host goes on in part p; the part it was in, to go back to. A reply starts with its
/// drafter or a step: rounds that read a prompt are not decode.
pub fn to(p: Part) Part {
    if (!on or cur == .off and p != .draft and p != .step) return .off;
    const t = clock();
    if (since != 0) sum.ns[@backingInt(cur)] += t -| since;
    since = t;
    defer cur = p;
    return cur;
}

/// to, for work that also runs outside a round (a drafter's own waits stay the drafter's).
pub fn in(p: Part) Part {
    return if (on and (cur == .launch or cur == .ngrams)) to(p) else cur;
}

/// A round of the loop is over: what follows is nobody's part, unless the reply ended in it.
pub fn loop() void {
    if (on and cur != .off) _ = to(.rest);
}

/// A round ended with `kept` of `rows` rows; p: the counts of all rounds so far.
pub fn round(rows: usize, kept: usize, drafted: usize, p: ?*const Counts) void {
    if (!on) return;
    var d: [3]u64 = @splat(0); // of this one
    if (p) |x| for (&d, &counted, [_]u64{ x.slots, x.gpu_uses, x.distinct }) |*v, *w0, now| {
        v.* = now -| w0.*;
        w0.* = now;
    };
    _ = to(cur);
    const w = sum.wall();
    sum.rounds += 1;
    sum.rows += rows;
    sum.kept += kept;
    sum.drafted += drafted;
    sum.pairs += d[0];
    sum.hits += d[1];
    sum.read += d[2];
    const at = for (starts, 0..) |to_, i| {
        if (sum.rounds <= to_) break i;
    } else unreachable;
    for ([_]*Sizes{ &sum.by[@min(rows, most_rows)], &sum.age[at] }) |b| {
        b.n += 1;
        b.ns += w - seen;
        b.kept += kept;
        b.pairs += d[0];
        b.hits += d[1];
        b.read += d[2];
    }
    seen = w;
}

/// The reply is over: its line, and the sums from zero.
pub fn report() void {
    if (!on) return;
    _ = to(.off);
    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    if (sum.rounds > 0) {
        line(&sum, &w) catch {};
        std.debug.print("{s}\n", .{w.buffered()});
    }
    sum = .{};
    seen = 0;
    long_drafts = 0;
    long_picks = 0;
    fill_bytes = 0;
    fill_wait = 0;
}

fn line(s: *const Sum, w: *std.Io.Writer) !void {
    const n: f64 = @floatFromInt(s.rounds);
    const per = struct {
        fn f(v: u64, of: f64) f64 {
            return @as(f64, @floatFromInt(v)) / of;
        }
    }.f;
    const all = per(s.wall(), n * 1e6);
    try w.print("round prof: {d} rounds of {d:.2} rows, {d:.2} kept, {d:.2} ms each, {d:.1} tok/s; host ms:", .{ s.rounds, per(s.rows, n), per(s.kept, n), all, 1000 * per(s.kept, n) / @max(all, 1e-9) });
    for (std.enums.values(Part), s.ns) |p, v| if (p != .off) try w.print(" {t} {d:.2}", .{ p, per(v, n * 1e6) });
    if (s.jobs > 0) try w.print("; card ms: work {d:.2} gate {d:.2} idle {d:.2}, {d:.0} jobs", .{ s.work_ms / n, s.gate_ms / n, s.idle_ms / n, per(s.jobs, n) });
    try w.print("; experts: {d:.0} pairs, {d:.1}% in VRAM, {d:.0} read by the CPU; ms by rows:", .{ per(s.pairs, n), 100 * per(s.hits, @floatFromInt(@max(s.pairs, 1))), per(s.read, n) });
    for (s.by, 0..) |b, i| if (b.n > 0) {
        const m: f64 = @floatFromInt(b.n);
        try w.print(" {d}:{d:.2}x{d} ({d:.2} kept, {d:.0} read)", .{ i, per(b.ns, m * 1e6), b.n, per(b.kept, m), per(b.read, m) });
    };
    if (long_drafts > 0) try w.print("; past 2048 tokens {d} of {d} drafts read the target's picks", .{ long_picks, long_drafts });
    try w.print("; fills: {d:.1} MB a round, {d:.2} ms waited", .{ per(fill_bytes, n * 1e6), per(fill_wait, n * 1e6) });
    try w.writeAll("; first 4, to 16, then:");
    for (s.age) |b| if (b.n > 0) {
        const m: f64 = @floatFromInt(b.n);
        try w.print(" {d:.2}ms x{d} {d:.2} kept {d:.1}%", .{ per(b.ns, m * 1e6), b.n, per(b.kept, m), 100 * per(b.hits, @floatFromInt(@max(b.pairs, 1))) });
    };
}

/// The reply's DSpine2 drafts past the positions it reads at most, and those that had the target's picks.
var long_drafts: u64 = 0;
var long_picks: u64 = 0;
pub fn longDraft(picked: bool) void {
    long_drafts += 1;
    long_picks += @intFromBool(picked);
}

/// Experts sent to the VRAM cache in the reply, and the host's waits until the last ones had left its buffer.
var fill_bytes: u64 = 0;
var fill_wait: u64 = 0;
pub fn filled(bytes: usize, wait_ns: u64) void {
    fill_bytes += bytes;
    fill_wait += wait_ns;
}

// The card's jobs of one round, in stream order.
const Job = struct { a: hal.Event, b: hal.Event, gate: bool };
var jobs: std.ArrayList(Job) = .empty;
var used: usize = 0;
var open = false;
var inside = false; // between a round's first job and its last
/// The next job only waits for the CPU (xround.zig).
pub var gate = false;

/// A round's first job is next.
pub fn jobsBegin() void {
    inside = card and cur != .off;
    used = 0;
}

/// Around a job's launch.
pub fn jobBegin(s: hal.Stream) void {
    if (!inside) return;
    if (used == jobs.items.len) jobs.append(std.heap.c_allocator, .{ .a = B.createTimedEvent(), .b = B.createTimedEvent(), .gate = false }) catch return;
    B.recordEvent(jobs.items[used].a, s) catch return;
    open = true;
}

pub fn jobEnd(s: hal.Stream) void {
    if (!open) return;
    open = false;
    B.recordEvent(jobs.items[used].b, s) catch return;
    jobs.items[used].gate = gate;
    gate = false;
    used += 1;
}

/// The round is over: its jobs added up.
pub fn jobsDone(s: hal.Stream) void {
    if (!inside) return;
    inside = false;
    if (used == 0) return;
    B.syncStream(s) catch return;
    defer used = 0;
    for (jobs.items[0..used], 0..) |j, i| {
        const ms = B.elapsedMs(j.a, j.b);
        if (j.gate) sum.gate_ms += ms else sum.work_ms += ms;
        if (i > 0) sum.idle_ms += B.elapsedMs(jobs.items[i - 1].b, j.a);
    }
    sum.jobs += used;
}

test "the host's parts add up to the time between, and a reply starts from zero" {
    const T = struct {
        var t: u64 = 1000;
        fn f() u64 {
            return t;
        }
    };
    const saved = .{ on, card, clock, sum, cur, since, seen, counted };
    defer on, card, clock, sum, cur, since, seen, counted = saved;
    on = true;
    card = false;
    clock = T.f;
    sum, cur, since, seen, counted = .{ .{}, .off, 0, 0, .{ 80, 100, 60 } };
    T.t += 50; // before the reply: nobody's
    _ = to(.draft);
    T.t += 3_000_000;
    try std.testing.expectEqual(Part.draft, in(.card)); // the drafter's wait is the drafter's
    _ = to(.launch);
    T.t += 1_000_000;
    const was = in(.card);
    T.t += 6_000_000;
    _ = to(was);
    T.t += 500_000;
    try std.testing.expectEqual(Part.launch, to(.sample));
    T.t += 500_000;
    round(6, 4, 5, &.{ .slots = 2000, .gpu_uses = 1000, .distinct = 700 });
    try std.testing.expectEqual(@as(u64, 11_000_000), sum.wall());
    try std.testing.expectEqual(@as(u64, 1_500_000), sum.ns[@backingInt(Part.launch)]);
    try std.testing.expectEqual(@as(u64, 6_000_000), sum.ns[@backingInt(Part.card)]);
    try std.testing.expectEqual(@as(u64, 11_000_000), sum.by[6].ns);
    try std.testing.expectEqual(@as(u64, 1), sum.age[0].n);
    try std.testing.expectEqual(@as(u64, 0), sum.age[1].n);
    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    filled(3_000_000, 0);
    filled(0, 250_000);
    defer fill_bytes = 0;
    defer fill_wait = 0;
    longDraft(true);
    longDraft(false);
    defer long_drafts = 0;
    defer long_picks = 0;
    try line(&sum, &w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "; fills: 3.0 MB a round, 0.25 ms waited; first 4") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "; past 2048 tokens 1 of 2 drafts read the target's picks") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "experts: 1920 pairs, 46.9% in VRAM, 640 read by the CPU") != null);
    try std.testing.expect(std.mem.startsWith(u8, w.buffered(), "round prof: 1 rounds of 6.00 rows, 4.00 kept, 11.00 ms each, 363.6 tok/s; host ms: draft 3.00 launch 1.50 card 6.00 "));
    _ = to(.off);
    _ = to(.card); // a prompt read as a round
    T.t += 9_000_000;
    _ = to(.draft);
    try std.testing.expectEqual(@as(u64, 11_000_000), sum.wall());
}
