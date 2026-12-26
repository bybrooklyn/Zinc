//! ZINC_GPU_PROF=1: time every kernel with CUDA events (graphs off; each run of launches
//! queued behind a short spin, so none waits on the host) and print totals per kernel and
//! grid width (the width tells matrices apart) when the GPU closes. ZINC_GPU_PROF=2: graphs
//! stay on and each graph segment is timed whole (waited on by a copy, or beside the CPU).
const debug_env = @import("debug_env");
const std = @import("std");
const hal = @import("../gpu/hal.zig");
const B = hal.Backend;

const a = std.heap.c_allocator;
pub var on = false;
pub var segs = false;
/// measure: host time by part, printed by gen a round (see tm_names).
pub var tm: [12]u64 = @splat(0);
pub const tm_names = [12][]const u8{ "round start", "PLE streams get", "PLE host", "PLE put", "segment launches", "flag waits", "count pairs", "CPU experts", "fills asked", "last download", "last sync", "fills landed" };
pub fn tick(i: usize, t0: u64) void {
    tm[i] += @import("gpu.zig").Gpu.now() - t0;
}
/// A spin is queued ahead of this run of launches (cleared at each segment's end).
pub var primed = false;
/// Prefix of the keys from here on (set by the drafter's parts).
pub var label: []const u8 = "";
var names: std.AutoHashMapUnmanaged(hal.Func, [*:0]const u8) = .empty;
const Tot = struct { ms: f64 = 0, n: u64 = 0 };
var tot: std.StringHashMapUnmanaged(Tot) = .empty;
const Rec = struct { key: []const u8, s: hal.Event, e: hal.Event };
var pend: std.ArrayList(Rec) = .empty;
var spare: std.ArrayList(hal.Event) = .empty;

pub fn init() void {
    const v = debug_env.gpuProf() orelse "";
    on = std.mem.eql(u8, v, "1");
    segs = std.mem.eql(u8, v, "2");
}

var next_shape: ?[2]usize = null;

/// The matrix of the next launch (matvecs share kernels, so their shape names them).
pub fn shape(rows: usize, cols: usize) void {
    next_shape = .{ rows, cols };
}

pub fn name(f: hal.Func, n: [*:0]const u8) void {
    names.put(a, f, n) catch {};
}

fn ev() hal.Event {
    return spare.pop() orelse B.createTimedEvent();
}

/// Around a launch: `before` returns a record to finish with `after`.
pub fn before(f: hal.Func, grid: [3]u32, s: hal.Stream) ?Rec {
    var buf: [96]u8 = undefined;
    const n = std.mem.span(names.get(f) orelse "?");
    defer next_shape = null;
    const k = (if (next_shape) |sh| std.fmt.bufPrint(&buf, "{s}{s} {d}x{d}", .{ label, n, sh[0], sh[1] }) else std.fmt.bufPrint(&buf, "{s}{s} x{d}", .{ label, n, grid[0] })) catch return null;
    const key = (tot.getKey(k)) orelse (a.dupe(u8, k) catch return null);
    const r: Rec = .{ .key = key, .s = ev(), .e = ev() };
    B.recordEvent(r.s, s) catch return null;
    return r;
}

/// Around a graph segment's launch (ZINC_GPU_PROF=2).
pub fn segBefore(s: hal.Stream) ?Rec {
    const r: Rec = .{ .key = "", .s = ev(), .e = ev() };
    B.recordEvent(r.s, s) catch return null;
    return r;
}

pub fn segAfter(r: ?Rec, waited: bool, s: hal.Stream) void {
    var rec = r orelse return;
    var buf: [96]u8 = undefined;
    const k = std.fmt.bufPrint(&buf, "{s}graph segment, {s}", .{ label, if (waited) "waited on" else "beside the CPU" }) catch return;
    rec.key = tot.getKey(k) orelse (a.dupe(u8, k) catch return);
    after(rec, s);
}

pub fn after(r: ?Rec, s: hal.Stream) void {
    const rec = r orelse return;
    B.recordEvent(rec.e, s) catch return;
    pend.append(a, rec) catch {};
}

/// After the stream synced: add up what finished.
pub fn collect() void {
    for (pend.items) |r| {
        const g = tot.getOrPut(a, r.key) catch continue;
        if (!g.found_existing) g.value_ptr.* = .{};
        g.value_ptr.ms += B.elapsedMs(r.s, r.e);
        g.value_ptr.n += 1;
        spare.appendSlice(a, &.{ r.s, r.e }) catch {};
    }
    pend.clearRetainingCapacity();
}

pub fn report() void {
    if (!(on or segs) or tot.count() == 0) return;
    collect();
    const Row = struct { k: []const u8, t: Tot };
    var rows: std.ArrayList(Row) = .empty;
    defer rows.deinit(a);
    var all: f64 = 0;
    var it = tot.iterator();
    while (it.next()) |kv| {
        rows.append(a, .{ .k = kv.key_ptr.*, .t = kv.value_ptr.* }) catch return;
        all += kv.value_ptr.ms;
    }
    std.mem.sort(Row, rows.items, {}, struct {
        fn lt(_: void, x: Row, y: Row) bool {
            return x.t.ms > y.t.ms;
        }
    }.lt);
    std.debug.print("GPU kernels: {d:.1} ms in all\n", .{all});
    for (rows.items[0..@min(1000, rows.items.len)]) |r| {
        std.debug.print("  {d:>8.1} ms {d:>4.1}% {d:>8} calls {d:>6.1} us  {s}\n", .{ r.t.ms, 100 * r.t.ms / all, r.t.n, 1000 * r.t.ms / @as(f64, @floatFromInt(r.t.n)), r.k });
    }
}

pub const Entry = struct { k: []const u8, t: Tot };

/// The totals so far, slowest first (caller frees).
pub fn entries(al: std.mem.Allocator) ![]Entry {
    var out = try al.alloc(Entry, tot.count());
    var it = tot.iterator();
    var i: usize = 0;
    while (it.next()) |kv| : (i += 1) out[i] = .{ .k = kv.key_ptr.*, .t = kv.value_ptr.* };
    std.mem.sort(Entry, out, {}, struct {
        fn lt(_: void, x: Entry, y: Entry) bool {
            return x.t.ms > y.t.ms;
        }
    }.lt);
    return out;
}

/// Forget the totals (keys stay allocated).
pub fn reset() void {
    var it = tot.valueIterator();
    while (it.next()) |v| v.* = .{};
}

const testing = std.testing;
const setenv = @import("../sys/pc.zig").setenv;
const unsetenv = struct {
    extern "c" fn unsetenv(name: [*:0]const u8) c_int;
}.unsetenv;

const ProfGuard = struct {
    saved_on: bool,
    saved_segs: bool,
    fn init() ProfGuard {
        return .{ .saved_on = on, .saved_segs = segs };
    }
    fn restore(self: ProfGuard) void {
        on = self.saved_on;
        segs = self.saved_segs;
    }
};

fn fakeFunc(tag: usize) hal.Func {
    return @ptrFromInt(0x7f000000 + tag);
}

test "prof init: ZINC_GPU_PROF 1/2 select the modes, anything else is off" {
    defer debug_env.resetForTest();
    const g = ProfGuard.init();
    defer g.restore();
    const saved = if (std.c.getenv("ZINC_GPU_PROF")) |v| try testing.allocator.dupeSentinel(u8, std.mem.span(v), 0) else null;
    defer {
        if (saved) |s| {
            _ = setenv("ZINC_GPU_PROF", s.ptr, 1);
            testing.allocator.free(s);
        } else _ = unsetenv("ZINC_GPU_PROF");
    }
    for ([_]struct { ?[:0]const u8, bool, bool }{ .{ "1", true, false }, .{ "2", false, true }, .{ null, false, false }, .{ "", false, false }, .{ "0", false, false }, .{ "3", false, false }, .{ "1 ", false, false } }) |case| {
        if (case[0]) |v| _ = setenv("ZINC_GPU_PROF", v.ptr, 1) else _ = unsetenv("ZINC_GPU_PROF");
        debug_env.resetForTest();
        init();
        try testing.expect(on == case[1] and segs == case[2]);
    }
}

test "prof before: the shape is consumed even when the start event cannot record" {
    // Without a device the record fails and before() gives null, but next_shape
    // must still be spent, or the shape would name the launch after next.
    shape(320, 48);
    _ = before(fakeFunc(11), .{ 64, 1, 1 }, null);
    try testing.expect(next_shape == null);
    shape(1, 2);
    _ = before(fakeFunc(12), .{ 7, 1, 1 }, null);
    try testing.expect(next_shape == null);
    // and with no shape set it stays null
    _ = before(fakeFunc(13), .{ 1, 1, 1 }, null);
    try testing.expect(next_shape == null);
}

test "prof nulls: after/segAfter/report/entries/reset on empty state are safe no-ops" {
    const g = ProfGuard.init();
    defer g.restore();
    // after(null) and segAfter(null) record nothing and must not queue a record
    const before_pend = pend.items.len;
    after(null, null);
    segAfter(null, true, null);
    segAfter(null, false, null);
    try testing.expectEqual(before_pend, pend.items.len);
    // entries on whatever totals exist is a sorted, caller-owned copy; reset zeroes it
    const rows = try entries(testing.allocator);
    defer testing.allocator.free(rows);
    if (rows.len > 1) for (1..rows.len) |i| try testing.expect(rows[i - 1].t.ms >= rows[i].t.ms);
    collect();
    report(); // on==false (or empty): prints nothing, must not crash
    reset();
    const rows2 = try entries(testing.allocator);
    defer testing.allocator.free(rows2);
    for (rows2) |r| try testing.expect(r.t.ms == 0 and r.t.n == 0);
    on = true;
    report(); // still no totals (or all zero): with zero total it prints a header only
    on = false;
}
