//! ZINC_TOP_OUT=FILE: one line a written token, its id and then the likeliest ids with their
//! logits, last the logarithm of the sum over all of them: "id a:12.5 b:12.25 ... z:13.1". Two engines that part in their text are compared by it: how far
//! the two words lay from each other there, and how far the engines are apart everywhere before.
//! ZINC_TOP_IN=FILE: the words of such a file (the first number of a line) are written whatever the model
//! would choose, so that two engines can be compared at every word of one text.
//! Drafted rounds note their rows too; the argmax then stays on the host, which reads whole rows.
//! ZINC_TOP_IN is for plain steps (--spec 0) only.
const std = @import("std");

pub const width = 64;
const Top = struct { id: u32, v: f32 };
var given: ?*std.c.FILE = null; // ZINC_TOP_IN, while it lasts
var begun = false; // the first line of a process starts the file anew

pub fn note(path: [:0]const u8, logits: []const f32, chosen: u32) void {
    const f = std.c.fopen(path.ptr, if (begun) "ab" else "wb") orelse return;
    defer _ = std.c.fclose(f);
    begun = true;
    var top: [width]Top = undefined;
    var buf: [width * 32 + 16]u8 = undefined;
    const s = line(&buf, pick(&top, logits), sum(logits), chosen);
    _ = std.c.fwrite(s.ptr, 1, s.len, f);
}

/// The next word of the file at `path`; null: it is over.
pub fn next(path: [:0]const u8) ?u32 {
    if (given == null) given = std.c.fopen(path.ptr, "rb") orelse return null;
    var id: ?u32 = null;
    var first = true; // (only the number that begins the line)
    while (true) {
        var c: [1]u8 = undefined;
        if (std.c.fread(&c, 1, 1, given.?) != 1 or c[0] == '\n') return id;
        first = first and std.ascii.isDigit(c[0]);
        if (first) id = (id orelse 0) *% 10 +% (c[0] - '0');
    }
}

/// log of the sum of exp over a row.
fn sum(logits: []const f32) f64 {
    var most: f32 = -std.math.inf(f32);
    for (logits) |v| most = @max(most, v);
    var s: f64 = 0;
    for (logits) |v| s += @exp(@as(f64, v) - most);
    return most + @log(s);
}

/// The likeliest ids, best first; equal ones in the order of their ids, as argmax takes them.
fn pick(top: *[width]Top, logits: []const f32) []const Top {
    var n: usize = 0;
    for (logits, 0..) |v, id| {
        if (n == width and !(v > top[n - 1].v)) continue;
        var i = if (n < width) n else n - 1;
        while (i > 0 and v > top[i - 1].v) : (i -= 1) top[i] = top[i - 1];
        top[i] = .{ .id = @intCast(id), .v = v };
        n = @min(n + 1, width);
    }
    return top[0..n];
}

fn line(buf: []u8, top: []const Top, all: f64, chosen: u32) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.print("{d}", .{chosen}) catch {};
    for (top) |t| w.print(" {d}:{d:.5}", .{ t.id, t.v }) catch break;
    w.print(" z:{d:.6}\n", .{all}) catch {};
    return w.buffered();
}

test "the likeliest ids of a row, best first, equal ones by their id" {
    var row: [140]f32 = undefined;
    for (&row, 0..) |*v, i| v.* = @floatFromInt(i * 3 % 140);
    row[3] = 139; // as much as another has
    var top: [width]Top = undefined;
    const got = pick(&top, &row);
    try std.testing.expectEqual(@as(usize, width), got.len);
    try std.testing.expectEqual(@as(u32, 3), got[0].id);
    try std.testing.expectEqual(@as(u32, 93), got[1].id);
    for (got[1..], got[0 .. got.len - 1]) |b, a| try std.testing.expect(a.v >= b.v);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("3 3:139.00000 93:139.00000 z:139.693147\n", line(&buf, got[0..2], sum(&.{ 139, 139, -1000 }), 3));
}

test "the words of such a file are given one by one, until it is over" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "t", .data = "53069 1:2.5 z:3\n7 7:1 z:1\n" });
    var b: [128]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&b, ".zig-cache/tmp/{s}/t", .{tmp.sub_path}, 0);
    for ([_]?u32{ 53069, 7, null, null }) |want| try std.testing.expectEqual(want, next(path));
}
