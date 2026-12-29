//! Whole steps, launch by launch, against another machine's: `zn metal-check --record FILE` on the
//! simulator (-Dmetal-sim) writes down each launch with every byte it changed; `--play FILE` on a
//! Mac makes the same steps, waits after each launch and compares. The first launch whose inputs
//! were right and whose output is not is the fault. What was wrong is then put right from the
//! tape, so that one run finds the next fault, too.
const std = @import("std");
const metal = @import("metal.zig");
const hal = @import("../hal.zig");
const B = metal.Backend;

pub const Mode = enum { off, record, play };
pub var mode: Mode = .off;
pub var out: ?*std.Io.Writer = null; // play: where a difference is said
/// The tape: written by record, read by play.
pub var tape: std.ArrayList(u8) = .empty;
var at: usize = 0;
var n: usize = 0; // launches since the last mark
var where: [64]u8 = undefined;
var where_len: usize = 0;
var lost = false; // the two runs parted ways: nothing is compared until the next section
pub var launches: usize = 0;
pub var wrong: usize = 0;
var said: usize = 0;
var seen: [32]struct { name: [48]u8, len: usize, count: usize } = undefined; // the wrong kernels, once each
var n_seen: usize = 0;

const gpa = std.heap.page_allocator;
const most = 64 << 20; // bytes of a buffer looked at

extern "c" fn zinc_mtl_span(p: hal.DevPtr, before: *usize) usize;

fn put(b: []const u8) void {
    tape.appendSlice(gpa, b) catch @panic("tape: out of memory");
}
fn putInt(v: u64) void {
    put(std.mem.asBytes(&v));
}
fn get(len: usize) []const u8 {
    if (at + len > tape.items.len) {
        lost = true;
        return &.{};
    }
    defer at += len;
    return tape.items[at..][0..len];
}
fn getInt() u64 {
    const b = get(8);
    return if (b.len == 8) std.mem.readInt(u64, b[0..8], .little) else 0;
}

/// A section or a step begins. `section`: the runs meet again here.
pub fn mark(comptime fmt: []const u8, args: anytype, section: bool) void {
    if (mode == .off) return;
    where_len = if (std.fmt.bufPrint(&where, fmt, args)) |w| w.len else |_| where.len;
    n = 0;
    if (mode == .record) {
        put(if (section) "S" else "M");
        putInt(where_len);
        put(where[0..where_len]);
        return;
    }
    if (section) { // on to its place on the tape
        lost = false;
        while (at < tape.items.len) {
            if (tape.items[at] == 'S' and std.mem.startsWith(u8, tape.items[@min(at + 9, tape.items.len)..], where[0..where_len])) break;
            if (!skip()) break;
        }
    }
    if (lost) return;
    const k = get(1);
    const l = getInt();
    const kind: u8 = if (section) 'S' else 'M';
    if (lost or k[0] != kind or !std.mem.eql(u8, get(l), where[0..where_len])) part("a step", "something else");
}

fn part(here: []const u8, there: []const u8) void {
    lost = true;
    if (out) |o| {
        o.print("{s}, launch {d}: {s} here, {s} on the tape; the rest of this section is not compared\n", .{ where[0..where_len], n, here, there }) catch {};
        o.flush() catch {};
    }
}

/// One record passed over. False: the tape ends.
fn skip() bool {
    if (at >= tape.items.len) return false;
    const k = tape.items[at];
    at += 1;
    if (k == 'S' or k == 'M') {
        _ = get(getInt());
        return !lost;
    }
    _ = get(getInt()); // the name
    _ = get(8 * 7);
    const np = getInt();
    _ = get(np * 24);
    for (0..getInt()) |_| {
        _ = get(16);
        _ = get(getInt());
    }
    return !lost;
}

var funcs: std.ArrayList(struct { f: hal.Func, name: [48]u8, len: usize }) = .empty;

pub fn named(f: hal.Func, name: []const u8) void {
    var x: @TypeOf(funcs.items[0]) = .{ .f = f, .name = undefined, .len = @min(name.len, 48) };
    @memcpy(x.name[0..x.len], name[0..x.len]);
    funcs.append(gpa, x) catch @panic("tape");
}
/// The last kernel of that handle (a freed one's may come again).
pub fn nameOf(f: hal.Func) ?[]const u8 {
    var i = funcs.items.len;
    while (i > 0) : (i -= 1) if (funcs.items[i - 1].f == f) return funcs.items[i - 1].name[0..funcs.items[i - 1].len];
    return null;
}

const Span = struct { p: hal.DevPtr, len: usize, from: usize };

/// The buffers a launch is given, from each pointer to the buffer's end; one inside another once.
fn spans(f: hal.Func, params: []?*anyopaque, buf: *[24]Span, np: *usize) []Span {
    var sizes: [24]u8 = undefined;
    np.* = B.paramSizes(f, &sizes) orelse 0;
    for (0..np.*) |i| {
        buf[i] = .{ .p = 0, .len = 0, .from = 0 };
        if (sizes[i] != 8) continue;
        const v = @as(*align(1) const u64, @ptrCast(params[i].?)).*;
        var from: usize = 0;
        const len = zinc_mtl_span(v, &from);
        if (len > 0) buf[i] = .{ .p = v, .len = @min(len, most), .from = from };
    }
    return buf[0..np.*];
}

fn covered(s: []const Span, i: usize) bool {
    for (s, 0..) |o, j| if (j != i and o.len > 0 and o.p <= s[i].p and o.p + o.len >= s[i].p + s[i].len and (o.p != s[i].p or j < i)) return true;
    return false;
}

fn bytes(s: Span) []u8 {
    return @as([*]u8, @ptrFromInt(s.p))[0..s.len];
}

/// What stands at a pointer before the launch, so that a wrong input is told from a wrong kernel:
/// the sum of the magnitudes of its first 256 words as floats (what is not a number left out).
fn sum(s: Span) f32 {
    var t: f32 = 0;
    if (s.len == 0) return 0;
    const b = bytes(s);
    for (0..@min(256, b.len / 4)) |i| {
        const x: f32 = @bitCast(std.mem.readInt(u32, b[4 * i ..][0..4], .little));
        if (std.math.isFinite(x) and @abs(x) < 1e6) t += @abs(x);
    }
    return t;
}

pub fn launch(f: hal.Func, name: []const u8, grid: [3]u32, block: [3]u32, smem: u32, s: hal.Stream, params: []?*anyopaque) !void {
    launches += 1;
    n += 1;
    var sb: [24]Span = undefined;
    var np: usize = 0;
    const sp = spans(f, params, &sb, &np);
    const dims = [7]u64{ grid[0], grid[1], grid[2], block[0], block[1], block[2], smem };
    if (mode == .record) {
        var olds: [24][]u8 = @splat(&.{});
        defer for (olds) |o| gpa.free(o);
        put("L");
        putInt(name.len);
        put(name);
        for (dims) |d| putInt(d);
        putInt(np);
        for (sp, 0..) |x, i| {
            putInt(if (x.len > 0) x.from else if (params[i]) |p| @as(*align(1) const u32, @ptrCast(p)).* else 0);
            putInt(x.len);
            putInt(@as(u32, @bitCast(sum(x))));
            if (x.len > 0 and !covered(sp, i)) olds[i] = gpa.dupe(u8, bytes(x)) catch @panic("tape");
        }
        try B.launchNow(f, grid, block, smem, s, params);
        try B.syncStream(s);
        const at_n = tape.items.len;
        putInt(0);
        var changed: u64 = 0;
        for (sp, olds[0..sp.len], 0..) |x, o, i| {
            if (o.len == 0) continue;
            const b = bytes(x);
            const lo = std.mem.indexOfDiff(u8, o, b) orelse continue;
            var hi = b.len;
            while (o[hi - 1] == b[hi - 1]) hi -= 1;
            const from = lo & ~@as(usize, 15);
            changed += 1;
            putInt(i);
            putInt(from);
            putInt(hi - from);
            put(b[from..hi]);
        }
        std.mem.writeInt(u64, tape.items[at_n..][0..8], changed, .little);
        return;
    }
    if (lost) return B.launchNow(f, grid, block, smem, s, params);
    // play
    const k = get(1);
    const nm = get(getInt());
    if (lost or k[0] != 'L' or !std.mem.eql(u8, nm, name)) {
        part(name, if (k.len > 0 and k[0] == 'L') nm else "the end of the step");
        return B.launchNow(f, grid, block, smem, s, params);
    }
    var same = true;
    for (dims) |d| same = getInt() == d and same;
    const tn = getInt();
    var inputs: [24]struct { from: u64, len: u64, was: f32, is: f32 } = undefined;
    for (0..tn) |i| {
        const x = .{ getInt(), getInt(), getInt() };
        inputs[i] = .{ .from = x[0], .len = x[1], .was = @bitCast(@as(u32, @truncate(x[2]))), .is = if (i < np) sum(sp[i]) else 0 };
    }
    if (!same) if (out) |o| o.print("{s}, launch {d}, {s}: other sizes than on the tape\n", .{ where[0..where_len], n, name }) catch {};
    try B.syncStream(s);
    try B.launchNow(f, grid, block, smem, s, params);
    try B.syncStream(s);
    for (0..getInt()) |_| {
        const i: usize = @intCast(getInt());
        const from: usize = @intCast(getInt());
        const gold = get(getInt());
        if (lost or i >= np or from + gold.len > sp[i].len) return part("a shorter buffer", "a longer one");
        const is = bytes(sp[i])[from..][0..gold.len];
        const d = differs(typeOf(name, i), gold, is);
        if (d.bad == 0) continue;
        wrong += 1;
        const first = remember(name);
        if (out) |o| if (first and said < 24) {
            said += 1;
            o.print("WRONG {s}, launch {d}: {s}, grid {d}x{d}, group {d}, shared {d}: argument {d} ({s}, {d} from its buffer's start): {d} of {d} values, first at {d}: {e:.4} here, {e:.4} on the tape, off by {e:.1} at most\n", .{
                where[0..where_len], n, name, grid[0], grid[1], block[0], smem, i, @tagName(typeOf(name, i)), sp[i].from, d.bad, d.of, d.first + from / d.size, d.is, d.gold, d.worst,
            }) catch {};
            for (0..@min(tn, np)) |j| if (sp[j].len > 0) {
                const off = @abs(inputs[j].was - inputs[j].is) > 1e-3 * (1 + @abs(inputs[j].was));
                if (off or sp[j].p % 16 != 0) o.print("    argument {d}: {s}{s}, {d} bytes into its buffer (tape: {d})\n", .{ j, if (off) "WRONG BEFORE THE LAUNCH" else "right before the launch", if (sp[j].p % 16 != 0) ", not at a multiple of 16" else "", sp[j].from, inputs[j].from }) catch {};
            };
            o.flush() catch {};
        };
        // on from the right values, but not over what the tape never wrote
        for (0..gold.len / 4) |w| if (std.mem.readInt(u32, gold[4 * w ..][0..4], .little) != 0xFFFFFFFF) @memcpy(is[4 * w ..][0..4], gold[4 * w ..][0..4]);
    }
}

fn remember(name: []const u8) bool {
    for (seen[0..n_seen]) |*x| if (std.mem.eql(u8, x.name[0..x.len], name)) {
        x.count += 1;
        return x.count <= 2;
    };
    if (n_seen == seen.len) return false;
    seen[n_seen] = .{ .name = undefined, .len = @min(name.len, 48), .count = 1 };
    @memcpy(seen[n_seen].name[0..seen[n_seen].len], name[0..seen[n_seen].len]);
    n_seen += 1;
    return true;
}

/// One line: how much was compared, and which kernels were wrong how often.
pub fn summary(o: *std.Io.Writer) !void {
    try o.print("{d} launches compared, {d} wrong outputs", .{ launches, wrong });
    for (seen[0..n_seen]) |*x| try o.print("; {s} x{d}", .{ x.name[0..x.len], x.count });
    try o.writeAll("\n");
    try o.flush();
}

const Type = enum { f32, bf16, i8, u32, u8 };

/// The type of a kernel's argument i, from its signature.
fn typeOf(name: []const u8, i: usize) Type {
    var key: [96]u8 = undefined;
    const k = std.fmt.bufPrint(&key, "kernel void {s}(", .{name}) catch return .f32;
    var a = (std.mem.indexOf(u8, metal.source, k) orelse return .f32) + k.len;
    const end = std.mem.indexOfScalarPos(u8, metal.source, a, '{') orelse return .f32;
    var tag: [32]u8 = undefined;
    const b = std.mem.indexOfPos(u8, metal.source[0..end], a, std.fmt.bufPrint(&tag, "[[buffer({d})]]", .{i}) catch return .f32) orelse return .f32;
    if (std.mem.findScalarLast(u8, metal.source[a..b], ',')) |c| a += c + 1;
    const t = metal.source[a..b];
    if (std.mem.indexOf(u8, t, "float ") != null) return .f32;
    if (std.mem.indexOf(u8, t, "ushort ") != null) return .bf16;
    if (std.mem.indexOf(u8, t, "uchar ") != null) return .u8;
    if (std.mem.indexOf(u8, t, "char ") != null) return .i8;
    if (std.mem.indexOf(u8, t, "uint ") != null) return .u32;
    return .f32;
}

const Diff = struct { bad: usize = 0, of: usize = 0, first: usize = 0, is: f64 = 0, gold: f64 = 0, worst: f64 = 0, size: usize = 4 };

fn value(t: Type, b: []const u8, i: usize) f64 {
    return switch (t) {
        .f32 => @as(f32, @bitCast(std.mem.readInt(u32, b[4 * i ..][0..4], .little))),
        .bf16 => @as(f32, @bitCast(@as(u32, std.mem.readInt(u16, b[2 * i ..][0..2], .little)) << 16)),
        .u32 => @floatFromInt(std.mem.readInt(u32, b[4 * i ..][0..4], .little)),
        .i8 => @floatFromInt(@as(i8, @bitCast(b[i]))),
        .u8 => @floatFromInt(b[i]),
    };
}

/// Values further apart than rounding, exp's last bits and a tipped int8 code make them.
fn differs(t: Type, gold: []const u8, is: []const u8) Diff {
    const size: usize = switch (t) {
        .f32, .u32 => 4,
        .bf16 => 2,
        .i8, .u8 => 1,
    };
    var d: Diff = .{ .size = size, .of = gold.len / size };
    var big: f64 = 0;
    for (0..d.of) |i| {
        const g = value(t, gold, i);
        if (std.math.isFinite(g)) big = @max(big, @abs(g));
    }
    const tol: f64 = switch (t) {
        .f32 => 2e-4 * big + 1e-12,
        .bf16 => 1.6e-2 * big,
        .i8, .u8 => 1,
        .u32 => 0,
    };
    for (0..d.of) |i| {
        if (std.mem.allEqual(u8, gold[i * size ..][0..size], 0xFF) and t != .i8) continue; // (never written there)
        const g = value(t, gold, i);
        const x = value(t, is, i);
        const e = @abs(g - x);
        // words of a buffer that holds floats, too (attention's stage): apart by a float's last bits
        if (t == .u32 and g > 1 << 24 and e <= 256) continue;
        if (e <= tol or (std.math.isNan(g) and std.math.isNan(x))) continue;
        if (d.bad == 0) d.first, d.is, d.gold = .{ i, x, g };
        d.bad += 1;
        if (std.math.isFinite(e)) d.worst = @max(d.worst, e);
    }
    return d;
}

test "types come from the signature, and only real differences count" {
    const t = std.testing;
    try t.expectEqual(Type.f32, typeOf("k_add_rms_q", 6));
    try t.expectEqual(Type.i8, typeOf("k_add_rms_q", 7));
    try t.expectEqual(Type.u32, typeOf("k_route", 4));
    const a = [_]f32{ 1, 2, 3, @bitCast(@as(u32, 0xFFFFFFFF)) };
    var b = [_]f32{ 1.00001, 2, 3, 7 };
    try t.expectEqual(@as(usize, 0), differs(.f32, std.mem.sliceAsBytes(&a), std.mem.sliceAsBytes(&b)).bad);
    b[1] = 2.1;
    const d = differs(.f32, std.mem.sliceAsBytes(&a), std.mem.sliceAsBytes(&b));
    try t.expect(d.bad == 1 and d.first == 1);
}
