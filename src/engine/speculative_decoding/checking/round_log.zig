//! ZINC_HOST_ROUNDS=1: gen lists each round of a reply (rows, ms, experts read, drafts and what became of them), to replay a
//! choice of depth on it. With a fixed loop's time beside each round: the clock of the core the rounds are run from.
const std = @import("std");
const Gpu = @import("../../hardware/gpu.zig").Gpu;

pub const Round = struct { rows: usize, ms: f64, reads: i64, draft_ms: f64, proposed: usize, checked: usize, accepted: usize, loop_us: f64 = 0, conf: [4]f32 = @splat(-1) };

/// The longest time the CPU waited for the GPU in a round: for which layer (its end: null), how many pieces of the
/// filler (metal_fill.h) ended meanwhile, and all waits of the round together.
pub const Wait = struct { ms: f64 = 0, layer: ?usize = null, pieces: u64 = 0, all: f64 = 0 };

/// What else a round's time went to: all of it and the longest piece, ms.
/// From copying on, of reads (xgpu_read.zig): layers that only copied and layers that waited for the drive, until a
/// second thread was there, from the last task to the end; experts copied, from the drive, and computed in place (all
/// and the most of a layer); what the threads worked on each, together; and looking what is in memory.
pub const Part = enum { sync, late, ran, gap, buffer, reads, wiring, ngrams, sending, copying, driving, waking, ending, copied, driven, here, copy_work, drive_work, here_work, looking };
const Parts = std.EnumArray(Part, [2]f64);
const no_parts: Parts = .initFill(.{ 0, 0 });

var parts: [1024]Parts = undefined;
var part: Parts = no_parts;
var list: [1024]Round = undefined;
var waits: [1024]Wait = undefined;
var wait: Wait = .{};
pub var n: usize = 0;
var on: ?bool = null;

pub fn wanted() bool {
    if (on == null) {
        on = if (std.c.getenv("ZINC_HOST_ROUNDS")) |v| v[0] != 0 and v[0] != '0' else false;
        if (on.?) @import("../../../operating_systems/dio.zig").on_ping = pinged;
    }
    return on.?;
}

/// What other threads did, and when: each with its time and length, to lay beside the rounds.
pub const Event = struct { what: enum { ping, sweep, look, wait, gone }, at: u64, ns: u64 };
var events: [4096]Event = undefined;
var n_events: std.atomic.Value(usize) = .init(0);
/// Page faults from the drive in a round, MB of experts wired at its end, and how often they had been cut by then.
const Held = struct { faults: u32 = 0, mb: u64 = 0, back: u32 = 0 };
var holds: [1024]Held = undefined;
var hold: Held = .{};
var ended: [1024]u64 = undefined; // when each round was over

pub fn held(faults: u32, mb: u64, back: u32) void {
    hold = .{ .faults = hold.faults +| faults, .mb = mb, .back = back };
}

fn pinged(t0: u64) void {
    event(.ping, t0);
}

/// Any thread; `t0` from clock().
pub fn event(what: @FieldType(Event, "what"), t0: u64) void {
    if (t0 == 0) return;
    const i = n_events.fetchAdd(1, .monotonic);
    if (i < events.len) events[i] = .{ .what = what, .at = t0, .ns = Gpu.now() -| t0 };
}

/// Time of the round that runs.
pub fn spent(p: Part, ms: f64, longest: f64) void {
    const x = part.getPtr(p);
    x.* = .{ x[0] + ms, @max(x[1], longest) };
}
/// When a part begins (0: nobody asks).
pub fn clock() u64 {
    return if (wanted()) Gpu.now() else 0;
}
pub fn since(p: Part, t0: u64) void {
    if (t0 == 0) return;
    const ms = @as(f64, @floatFromInt(Gpu.now() -| t0)) / 1e6;
    spent(p, ms, ms);
}

/// Of metal_prof.syncs. late, ran: of the longest wait; gap, buffer: the longest, and in place of the longest piece
/// the number of the command buffer.
pub fn sync(s: [9]f64) void {
    spent(.sync, s[0], s[1]);
    spent(.late, s[2], s[8]); // (and how many command buffers there were)
    spent(.ran, s[3], s[3]);
    spent(.gap, s[4], s[5]);
    spent(.buffer, s[6], s[7]);
}

/// A wait of the round that runs.
pub fn waited(ns: u64, layer: ?usize, pieces: u64) void {
    const ms = @as(f64, @floatFromInt(ns)) / 1e6;
    const all = wait.all + ms;
    if (ms > wait.ms) wait = .{ .ms = ms, .layer = layer, .pieces = pieces };
    wait.all = all;
}

/// metal_prof.facts at the first round and at the 20th (the last ones: at the end).
var facts: [2][10]u64 = @splat(@splat(0));
pub var ask_facts: ?*const fn () [10]u64 = null;

fn printFacts(out: *std.Io.Writer, when: []const u8, f: [10]u64) !void {
    try out.print("wired set at {s}: recommended {d} MB, device {d} MB; stays {d} MB in {d}, rests {d} MB in {d}; {d} commits; on the queue {d:.0} and {d:.0} ms, asked for {d:.0}\n", .{ when, f[0] >> 20, f[1] >> 20, f[2] >> 20, f[3], f[4] >> 20, f[5], f[6], from(ended[0], f[7]), from(ended[0], f[8]), from(ended[0], f[9]) });
}

pub fn add(r: Round) void {
    if (ask_facts) |f| if (n == 0 or n == 20) {
        facts[@intFromBool(n == 20)] = f();
    };
    defer wait = .{};
    defer part = no_parts;
    defer hold = .{};
    if (n == list.len) return;
    waits[n] = wait;
    parts[n] = part;
    holds[n] = hold;
    ended[n] = Gpu.now();
    list[n] = r;
    list[n].loop_us = loop();
    n += 1;
}

fn from(first: u64, at: u64) f64 {
    return (@as(f64, @floatFromInt(at)) - @as(f64, @floatFromInt(first))) / 1e6;
}

/// About 50 us of work that touches no memory.
fn loop() f64 {
    const t0 = Gpu.now();
    var x: u64 = t0 | 1;
    for (0..50_000) |_| x = x *% 0x9E3779B97F4A7C15 +% 1;
    std.mem.doNotOptimizeAway(x);
    return @as(f64, @floatFromInt(Gpu.now() - t0)) / 1e3;
}

pub fn print(out: *std.Io.Writer) !void {
    if (n == 0) return;
    try out.writeAll("round log: rows ms reads draft_ms proposed checked accepted loop_us conf\n");
    const first = ended[0]; // (all times are from the end of the first round on)
    for (list[0..n], waits[0..n], parts[0..n], ended[0..n], holds[0..n]) |r, w, *p, at, h| {
        try out.print("round {d} {d:.2} {d} {d:.2} {d} {d} {d} {d:.1}", .{ r.rows, r.ms, r.reads, r.draft_ms, r.proposed, r.checked, r.accepted, r.loop_us });
        for (r.conf) |c| if (c >= 0) try out.print(" {d:.3}", .{c});
        try out.writeAll("\n");
        if (w.all == 0) continue;
        try out.print("wait {d:.2} ms ", .{w.ms});
        if (w.layer) |l| try out.print("layer {d}", .{l}) else try out.writeAll("end");
        try out.print(", {d} pieces, all {d:.2}\n", .{ w.pieces, w.all });
        try out.print("parts at {d:.1} (all, longest):", .{from(first, at)});
        for (std.enums.values(Part)) |k| try out.print(" {t} {d:.2} {d:.2}", .{ k, p.get(k)[0], p.get(k)[1] });
        try out.print(" faults {d} wired {d} back {d}\n", .{ h.faults, h.mb, h.back });
    }
    if (ask_facts) |f| {
        try printFacts(out, "the first round", facts[0]);
        try printFacts(out, "the 20th", facts[1]);
        try printFacts(out, "the end", f());
    }
    for (events[0..@min(n_events.load(.monotonic), events.len)]) |e|
        try out.print("event {t} {d:.1} {d:.2}\n", .{ e.what, from(first, e.at), @as(f64, @floatFromInt(e.ns)) / 1e6 });
}

test "the rounds come out as they went in" {
    defer n = 0;
    n = 0;
    n_events.store(0, .monotonic);
    add(.{ .rows = 2, .ms = 81.5, .reads = 7, .draft_ms = 2.5, .proposed = 2, .checked = 1, .accepted = 1, .conf = .{ 0.9, 0.25, -1, -1 } });
    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try print(&w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "round 2 81.50 7 2.50 2 1 1 ") != null);
    try std.testing.expect(std.mem.endsWith(u8, w.buffered(), " 0.900 0.250\n"));
    // the longest wait of each round, and only of that one
    waited(2_000_000, 0, 1);
    waited(30_000_000, 7, 4);
    waited(1_000_000, null, 0);
    spent(.reads, 3, 2);
    spent(.reads, 1, 1);
    add(.{ .rows = 1, .ms = 50, .reads = 0, .draft_ms = 0, .proposed = 0, .checked = 0, .accepted = 0 });
    add(.{ .rows = 1, .ms = 50, .reads = 0, .draft_ms = 0, .proposed = 0, .checked = 0, .accepted = 0 });
    event(.ping, 0); // (nobody asked)
    event(.sweep, Gpu.now());
    w = .fixed(&buf);
    try print(&w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "wait 30.00 ms layer 7, 4 pieces, all 33.00\n") != null);
    try std.testing.expectEqual(1, std.mem.count(u8, w.buffered(), "wait "));
    try std.testing.expectEqual(1, std.mem.count(u8, w.buffered(), "event "));
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), " (all, longest): sync 0.00 0.00 late 0.00 0.00 ran 0.00 0.00 gap 0.00 0.00 buffer 0.00 0.00 reads 4.00 2.00 wiring") != null);
}
