//! ZINC_HOST_ROUNDS=1: gen lists each round of a reply (rows, ms, experts read, drafts and what became of them), to replay a
//! choice of depth on it. With a fixed loop's time beside each round: the clock of the core the rounds are run from.
const std = @import("std");
const Gpu = @import("gpu.zig").Gpu;

pub const Round = struct { rows: usize, ms: f64, reads: i64, draft_ms: f64, proposed: usize, checked: usize, accepted: usize, loop_us: f64 = 0, conf: [4]f32 = @splat(-1) };

var list: [1024]Round = undefined;
pub var n: usize = 0;
var on: ?bool = null;

pub fn wanted() bool {
    if (on == null) on = if (std.c.getenv("ZINC_HOST_ROUNDS")) |v| v[0] != 0 and v[0] != '0' else false;
    return on.?;
}

pub fn add(r: Round) void {
    if (n == list.len) return;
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
    for (list[0..n]) |r| {
        try out.print("round {d} {d:.2} {d} {d:.2} {d} {d} {d} {d:.1}", .{ r.rows, r.ms, r.reads, r.draft_ms, r.proposed, r.checked, r.accepted, r.loop_us });
        for (r.conf) |c| if (c >= 0) try out.print(" {d:.3}", .{c});
        try out.writeAll("\n");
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
}
