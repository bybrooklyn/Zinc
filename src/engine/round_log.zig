//! ZINC_HOST_ROUNDS=1: gen lists each round of a reply (rows, ms, experts read, drafts and what became of them), to replay a
//! choice of depth on it. With a fixed loop's time beside each round: the clock of the core the rounds are run from.
const std = @import("std");
const Gpu = @import("gpu.zig").Gpu;

pub const Round = struct { rows: usize, ms: f64, reads: i64, draft_ms: f64, proposed: usize, checked: usize, accepted: usize, loop_us: f64 = 0, conf: [4]f32 = @splat(-1) };

/// The longest time the CPU waited for the GPU in a round: for which layer (its end: null), how many pieces of the
/// filler (metal_fill.h) ended meanwhile, and all waits of the round together.
pub const Wait = struct { ms: f64 = 0, layer: ?usize = null, pieces: u64 = 0, all: f64 = 0 };

var list: [1024]Round = undefined;
var waits: [1024]Wait = undefined;
var wait: Wait = .{};
pub var n: usize = 0;
var on: ?bool = null;

pub fn wanted() bool {
    if (on == null) on = if (std.c.getenv("ZINC_HOST_ROUNDS")) |v| v[0] != 0 and v[0] != '0' else false;
    return on.?;
}

/// A wait of the round that runs.
pub fn waited(ns: u64, layer: ?usize, pieces: u64) void {
    const ms = @as(f64, @floatFromInt(ns)) / 1e6;
    const all = wait.all + ms;
    if (ms > wait.ms) wait = .{ .ms = ms, .layer = layer, .pieces = pieces };
    wait.all = all;
}

pub fn add(r: Round) void {
    defer wait = .{};
    if (n == list.len) return;
    waits[n] = wait;
    list[n] = r;
    list[n].loop_us = loop();
    n += 1;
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
    for (list[0..n], waits[0..n]) |r, w| {
        try out.print("round {d} {d:.2} {d} {d:.2} {d} {d} {d} {d:.1}", .{ r.rows, r.ms, r.reads, r.draft_ms, r.proposed, r.checked, r.accepted, r.loop_us });
        for (r.conf) |c| if (c >= 0) try out.print(" {d:.3}", .{c});
        try out.writeAll("\n");
        if (w.all == 0) continue;
        try out.print("wait {d:.2} ms ", .{w.ms});
        if (w.layer) |l| try out.print("layer {d}", .{l}) else try out.writeAll("end");
        try out.print(", {d} pieces, all {d:.2}\n", .{ w.pieces, w.all });
    }
}

test "the rounds come out as they went in" {
    defer n = 0;
    n = 0;
    add(.{ .rows = 2, .ms = 81.5, .reads = 7, .draft_ms = 2.5, .proposed = 2, .checked = 1, .accepted = 1, .conf = .{ 0.9, 0.25, -1, -1 } });
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try print(&w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "round 2 81.50 7 2.50 2 1 1 ") != null);
    try std.testing.expect(std.mem.endsWith(u8, w.buffered(), " 0.900 0.250\n"));
    // the longest wait of each round, and only of that one
    waited(2_000_000, 0, 1);
    waited(30_000_000, 7, 4);
    waited(1_000_000, null, 0);
    add(.{ .rows = 1, .ms = 50, .reads = 0, .draft_ms = 0, .proposed = 0, .checked = 0, .accepted = 0 });
    add(.{ .rows = 1, .ms = 50, .reads = 0, .draft_ms = 0, .proposed = 0, .checked = 0, .accepted = 0 });
    w = .fixed(&buf);
    try print(&w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "wait 30.00 ms layer 7, 4 pieces, all 33.00\n") != null);
    try std.testing.expectEqual(1, std.mem.count(u8, w.buffered(), "wait "));
}
