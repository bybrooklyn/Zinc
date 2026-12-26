//! ZINC_ROUND_LOG=FILE: a record for each round of a stream alone with an adapting drafter: what was
//! drafted and how sure the drafter was, what was verified and kept, the time, and which experts each
//! row used and whether they were in VRAM. Other rules for drafts and for the expert cache can then be
//! tried on it without the model. Off, a call is one branch.
//! A record, little endian: u32 magic, position, drafts made, rows verified, tokens kept, L, k; f32 ms of
//! the round, ms of the draft; the kept tokens, the drafts (u32), their confidences (f32); rows x L x k
//! u16 expert ids (bit 15: in VRAM, 0xffff: not seen).
//! ZINC_ROUND_LOG_TAPS=1: beside it FILE.taps, a record a round in the same order: u32 rows, layers and
//! width, the layer ids, then rows x layers x width BF16 states (taps.zig), for readings in mid round.
const std = @import("std");
const Log = @import("../engine/spec_route.zig").Log;
const Taps = @import("../engine/taps.zig").Taps;
const Gpu = @import("../engine/gpu.zig").Gpu;

pub const magic: u32 = 0x31474c52; // "RLG1"
var file: ?*std.c.FILE = null;
var tried = false;

pub const Round = struct { pos: usize, kept: []const u32, own: []const u32, conf: []const f32, rows: usize, ms: f64, draft_ms: f64, log: ?*const Log };

pub fn put(r: Round) void {
    if (!tried) {
        tried = true;
        if (std.c.getenv("ZINC_ROUND_LOG")) |p| file = std.c.fopen(p, "ab");
    }
    const f = file orelse return;
    write(f, r);
    if (r.pos % 16 == 0) _ = fflush(f);
}

/// The round's states as its layers left them; after put, before the next step.
pub fn states(gpa: std.mem.Allocator, gpu: *Gpu, t: *const Taps, rows: usize) !void {
    const f = tapFile() orelse return;
    const T = t.layers.len;
    const n = if (t.on_dev) rows else 0;
    out(f, std.mem.sliceAsBytes(&[_]u32{ @intCast(n), @intCast(T), @intCast(t.hidden) }));
    for (t.layers) |l| out(f, std.mem.sliceAsBytes(&[_]u32{@intCast(l)}));
    if (n == 0) return;
    const x = try gpa.alloc(f32, t.hidden);
    defer gpa.free(x);
    const b = try gpa.alloc(u16, t.hidden);
    defer gpa.free(b);
    for (0..n) |r| for (0..T) |k| {
        try gpu.get(x, t.devRow(k, r));
        for (b, x) |*o, v| o.* = @truncate((@as(u32, @bitCast(v)) +| 0x8000) >> 16);
        out(f, std.mem.sliceAsBytes(b));
    };
}

fn tapFile() ?*std.c.FILE {
    const s = struct {
        var f: ?*std.c.FILE = null;
        var tried_: bool = false;
    };
    if (!s.tried_) {
        s.tried_ = true;
        if (std.c.getenv("ZINC_ROUND_LOG_TAPS") != null) if (std.c.getenv("ZINC_ROUND_LOG")) |p| {
            var buf: [1024]u8 = undefined;
            s.f = std.c.fopen(std.fmt.bufPrintSentinel(&buf, "{s}.taps", .{std.mem.span(p)}, 0) catch return null, "ab");
        };
    }
    return s.f;
}

fn write(f: *std.c.FILE, r: Round) void {
    const g = r.log;
    const rows = if (g) |x| @min(x.rows, r.rows) else 0;
    const n = @min(r.own.len, r.conf.len);
    const head = [_]u32{ magic, @intCast(r.pos), @intCast(n), @intCast(rows), @intCast(r.kept.len), if (g) |x| @intCast(x.L) else 0, if (g) |x| @intCast(x.k) else 0, @bitCast(@as(f32, @floatCast(r.ms))), @bitCast(@as(f32, @floatCast(r.draft_ms))) };
    out(f, std.mem.sliceAsBytes(&head));
    out(f, std.mem.sliceAsBytes(r.kept));
    out(f, std.mem.sliceAsBytes(r.own[0..n]));
    out(f, std.mem.sliceAsBytes(r.conf[0..n]));
    if (g) |x| for (0..rows) |i| out(f, std.mem.sliceAsBytes(x.row(i)));
}

extern "c" fn fflush(f: *std.c.FILE) c_int;

fn out(f: *std.c.FILE, b: []const u8) void {
    _ = std.c.fwrite(b.ptr, 1, b.len, f);
}

test "round log: a record holds what the replay reads" {
    const gpa = std.testing.allocator;
    var g = try Log.init(gpa, 2, 8, 2, 4);
    defer g.deinit(gpa);
    g.begin(null);
    g.put(0, 2, &.{ 1, 2, 3, 4 }, 2);
    g.put(1, 2, &.{ 5, 6, 7, 0 }, 2);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, ".zig-cache/tmp/{s}/r", .{tmp.sub_path}, 0);
    const f = std.c.fopen(path, "wb") orelse return error.NoFile;
    write(f, .{ .pos = 9, .kept = &.{ 11, 12 }, .own = &.{ 12, 13, 14 }, .conf = &.{ 0.5, 0.25, 0.125 }, .rows = 2, .ms = 2, .draft_ms = 1, .log = &g });
    _ = std.c.fclose(f);
    var got: [512]u8 = undefined;
    const r = std.c.fopen(path, "rb") orelse return error.NoFile;
    defer _ = std.c.fclose(r);
    const n = std.c.fread(&got, 1, got.len, r);
    try std.testing.expectEqual(@as(usize, 9 * 4 + 2 * 4 + 3 * 4 + 3 * 4 + 2 * 2 * 2 * 2), n);
    try std.testing.expectEqual(@as(u32, 3), std.mem.readInt(u32, got[8..12], .little));
    try std.testing.expectEqual(@as(u16, 3), std.mem.readInt(u16, got[n - 8 ..][0..2], .little)); // row 1, layer 0
}
