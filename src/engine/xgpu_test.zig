//! A part of the experts on the GPU of a Mac (or -Dmetal-sim): the bits the CPU gives beside the GPU, from the
//! mapped file's pages while experts come and go, and memory is short or given back.
const std = @import("std");
const testing = std.testing;
const mz = @import("model.zig");
const xtier = @import("xtier.zig");
const xpaged = @import("xpaged.zig");
const xwrap = @import("xwrap.zig");
const offload = @import("offload.zig");
const hal = @import("../gpu/hal.zig");
const Gpu = @import("gpu.zig").Gpu;
const Dev = @import("devstep.zig").Dev;
const xgpu = @import("xgpu.zig");
const check = @import("xgpu_check.zig");
const stop = @import("xgpu_stop_test.zig");
const reads = @import("xgpu_read.zig");
extern "c" fn zinc_sim_wired() i64;

const ntok = 20;
const Way = enum { cpu_beside, file, rests, taken, mapped };
const Seen = struct { logits: [ntok][]f32, layers: u64 = 0, missed: u64 = 0, computed: u64 = 0 };

fn run(a: std.mem.Allocator, way: Way) !Seen {
    var s: stop.Filed = undefined;
    try s.init();
    defer s.deinit();
    const m = &s.f.model;
    const gpu = Gpu.init(testing.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    xwrap.room_test = 0; // (not whole layers in place)
    defer xwrap.room_test = null;
    _ = try offload.upload(gpu, m, .{ .reserve = 0 });
    var st = try mz.State.init(testing.allocator, m);
    defer st.deinit();
    const d = try Dev.init(testing.allocator, gpu, m);
    defer d.deinit();
    st.gpu = gpu;
    try d.push(&st);
    st.dev = d;
    defer st.dev = null;
    xtier.current = s.f.t;
    defer xtier.current = null; // (before Dev.deinit)
    xgpu.on_test = way != .cpu_beside;
    defer xgpu.on_test = null;
    var r: Seen = .{ .logits = undefined };
    var id: u32 = 7;
    for (&r.logits, 0..) |*out, t| {
        const lg = (try m.step(&st, id, true)).?;
        out.* = try a.dupe(f32, lg);
        id = @intCast(std.mem.indexOfMax(f32, lg));
        for (0..s.f.t.hot.len) |i| { // experts come and go
            const hot = i % 5 != t % 5 and i % 2 == 0;
            if (s.f.t.hot[i] != hot) _ = xpaged.apply(s.f.t, s.f.t.paged.?, i, hot);
        }
        if (way == .taken) xgpu.no_pages = t % 4 < 2; // (nothing is wired in those steps, all is read)
        if (way == .file and t == 9) d.dropXpf(); // a long idle time
        if (way == .rests) try restAt(d.xs.?, t);
        if (way == .mapped and t == 4) try wiredBeside(d, m);
    }
    if (d.xs) |x| {
        r.layers = x.layers_run;
        r.missed = x.missed;
        r.computed = x.computed;
        try testing.expectEqual(way == .taken, x.gone > 0);
        try testing.expectEqual(x.sent, x.served);
        x.deinit();
        d.xs = null;
    }
    return r;
}

/// A prompt nears its end: other threads map the experts, the driver's wires them, before any step.
fn wiredBeside(d: *Dev, m: *const mz.Model) !void {
    const x = d.xs.?;
    xgpu.idle_ns = 0;
    xgpu.rest();
    try testing.expect(x.resting and x.bytes == 0);
    xgpu.soon(d, m);
    var tries: usize = 0;
    while (x.bytes == 0 and tries < 5000) : (tries += 1) {
        xgpu.rest();
        try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
    }
    try testing.expect(!x.resting and x.bytes > 0);
}

/// After word t: the seconds pass, or memory is short for a while.
fn restAt(x: *xgpu.XGpu, t: usize) !void {
    const was = xgpu.idle_ns;
    defer xgpu.idle_ns = was;
    switch (t) {
        3 => { // a step was a moment ago
            xgpu.rest();
            try testing.expect(!x.resting and x.bytes > 0);
            try testing.expectEqual(x.bytes, xpaged.wired.load(.monotonic));
        },
        4 => {
            xgpu.idle_ns = 0;
            xgpu.rest();
            try testing.expect(x.resting and x.rests == 1);
        },
        5 => try testing.expect(!x.resting and x.bytes > 0), // the word after it had them again
        8 => { // short: at once, and while words are written, too
            xgpu.short_test = true;
            x.looked = 0;
            xgpu.rest();
            try testing.expect(x.resting and x.rests == 2);
        },
        10 => {
            try testing.expect(x.resting and x.rests == 2);
            xgpu.short_test = false;
            x.looked = 0;
        },
        11 => { // enough again, but not for long yet
            try testing.expect(x.resting);
            xgpu.calm_ns = 0;
            x.looked = 0;
        },
        12 => try testing.expect(!x.resting),
        else => {},
    }
    if (x.resting) {
        try testing.expectEqual(@as(u64, 0), xpaged.wired.load(.monotonic));
        if (comptime stop.sim) try testing.expectEqual(@as(i64, 0), zinc_sim_wired());
    } else if (comptime stop.sim) if (t > 1) try testing.expect(zinc_sim_wired() > 0);
}

test "Metal: part of the experts on the GPU, the missing ones read meanwhile: the bits of the CPU beside it" {
    if (comptime !hal.metal) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calm = xgpu.calm_ns;
    defer {
        xgpu.calm_ns = calm;
        xgpu.short_test = null;
    }
    const want = try run(a, .cpu_beside);
    try testing.expectEqual(@as(u64, 0), want.layers);
    defer if (comptime stop.sim) stop.zinc_sim_async(false);
    // (the last ones with the GPU ahead of the CPU, as on a Mac; before, a launch has run when it returns)
    defer xgpu.calm_asked = true;
    defer xgpu.map_first = true;
    const idle = xgpu.idle_ns;
    defer xgpu.idle_ns = idle;
    defer xgpu.no_pages = false;
    for ([_]Way{ .file, .rests, .file, .rests, .file, .taken, .mapped }, 0..) |way, i| {
        xgpu.map_first = way == .mapped;
        xgpu.idle_ns = idle;
        xgpu.calm_asked = i != 0 and i != 4;
        if (comptime stop.sim) stop.zinc_sim_async(i >= 2);
        xgpu.calm_ns = calm;
        check.left = if (i == 0) ntok else 0; // (each layer's stages against the processor's)
        const got = try run(a, way);
        for (want.logits, got.logits) |w, g| try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(w), std.mem.sliceAsBytes(g));
        try testing.expect(got.layers > 0 and got.missed > 0);
        if (way == .file) try testing.expect(got.missed < got.layers * 3); // (some were there)
    }
    try testing.expect(check.layers > ntok);
    if (comptime stop.sim) try testing.expect(stop.zinc_sim_together() > 0); // (in reverse: what is marked as needing nobody does not)
    try testing.expectEqual(@as([check.stages]u64, @splat(0)), check.wrong);
}

test "Metal: experts on the GPU read in small pieces, or computed by the processor where they lie: the same bits" {
    if (comptime !hal.metal) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    xgpu.map_first = false;
    defer xgpu.map_first = true;
    defer reads.way_test = null;
    defer reads.odd_gone = false;
    reads.way_test = .{};
    const want = try run(arena.allocator(), .cpu_beside);
    for ([_]reads.Way{ .{}, .{ .piece = 16 << 10, .threads = 8 }, .{ .here = true }, .{ .piece = 16 << 10, .here = true } }, 0..) |way, i| {
        reads.way_test = way;
        reads.odd_gone = i == 3; // (some read, some computed)
        const got = try run(arena.allocator(), .file);
        for (want.logits, got.logits) |w, g| try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(w), std.mem.sliceAsBytes(g));
        try testing.expect(got.missed > 0 and (got.computed > 0) == way.here);
        if (i == 3) try testing.expect(got.computed < got.missed);
    }
}

test "Metal: rounds of several rows with part of the experts on the GPU give the bits of steps, cut back or not" {
    try rowsAsSteps(.{ 2, 3, 1, 4, 5, 2 }); // (5: more than fit together)
}

test "Metal: the long rounds of ZINC_COPY_ROWS on the GPU, up to 16 rows, give the bits of steps" {
    xgpu.rows_test = 16;
    defer xgpu.rows_test = null;
    const verify_dev = @import("verify_dev.zig");
    verify_dev.metal_rounds = true; // (past the PLE ring's frames)
    defer verify_dev.metal_rounds = false;
    try rowsAsSteps(.{ 16, 3, 9, 1, 13, 5 });
}

fn rowsAsSteps(sizes: [6]usize) !void {
    if (comptime !hal.metal) return error.SkipZigTest;
    const verify_dev = @import("verify_dev.zig");
    const gdn_round = @import("gdn_round.zig");
    gdn_round.snap = true; // (the small model's heads have no kernel for the other way; round_metal_test.zig has it)
    defer gdn_round.snap = null;
    xgpu.on_test = true;
    defer xgpu.on_test = null;
    xgpu.map_first = false;
    defer xgpu.map_first = true;
    xwrap.room_test = 0;
    defer xwrap.room_test = null;
    defer if (comptime stop.sim) stop.zinc_sim_async(false);
    const gpa = testing.allocator;
    var toks: [96]u32 = undefined;
    for (&toks, 0..) |*t, i| t.* = @intCast(7 + i * 37 % 290);
    var want: ?[]f32 = null; // [toks][V], of single steps
    defer if (want) |w| gpa.free(w);
    defer reads.way_test = null;
    for ([_][3]bool{ .{ false, false, false }, .{ false, true, false }, .{ true, false, false }, .{ true, true, false }, .{ true, true, true } }) |v| {
        const ahead, const rounds, const here = v;
        reads.way_test = .{ .here = here, .piece = if (here) 16 << 10 else 0 };
        if (rounds or ahead) if (comptime stop.sim) stop.zinc_sim_async(ahead);
        var s: stop.Filed = undefined;
        try s.init();
        defer s.deinit();
        const m = &s.f.model;
        const V = m.cfg.vocab_size;
        const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
        defer gpu.deinit();
        _ = try offload.upload(gpu, m, .{ .reserve = 0 });
        var st = try mz.State.init(gpa, m);
        defer st.deinit();
        const d = try Dev.init(gpa, gpu, m);
        defer d.deinit();
        st.gpu = gpu;
        try d.push(&st);
        st.dev = d;
        defer st.dev = null;
        xtier.current = s.f.t;
        defer xtier.current = null;
        const rows = try gpa.alloc(f32, 16 * V);
        defer gpa.free(rows);
        if (want == null) want = try gpa.alloc(f32, toks.len * V);
        var at: usize = 0;
        var r: usize = 0;
        while (at + @as(usize, if (rounds) 16 else 1) <= toks.len) : (r += 1) { // (steps: all of want)
            for (0..s.f.t.hot.len) |i| { // experts come and go
                const hot = i % 5 != r % 5 and i % 2 == 0;
                if (s.f.t.hot[i] != hot) _ = xpaged.apply(s.f.t, s.f.t.paged.?, i, hot);
            }
            const n = if (rounds) sizes[r % 6] else 1;
            // (long ones cut far back too, past the PLE ring's frames)
            const kept = if (r % 4 == 1) n - 1 else if (r % 4 == 2 and n > 5) n / 2 else n;
            if (n == 1) {
                const lg = (try m.step(&st, toks[at], true)).?;
                if (rounds) try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(want.?[at * V ..][0..V]), std.mem.sliceAsBytes(lg)) else @memcpy(want.?[at * V ..][0..V], lg);
            } else {
                try verify_dev.run(m, &st, d, toks[at..][0..n], &.{n}, rows, null);
                try verify_dev.keep(m, &st, d, 0, toks[at..][0..n], kept);
                try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(want.?[at * V ..][0 .. n * V]), std.mem.sliceAsBytes(rows[0 .. n * V]));
            }
            at += @max(kept, 1);
        }
        const x = d.xs.?;
        try testing.expect(x.layers_run >= r * m.layers.len / 2 and x.missed > 0 and x.bytes > 0);
        try testing.expect((x.computed > 0) == here);
        try testing.expect(!gpu.failed);
        try testing.expectEqual(x.sent, x.served);
        x.deinit();
        d.xs = null;
    }
}

/// A Mac on which others and the trunk hold 4 GB; every expert wired comes on top.
const Small = struct {
    const xroom = @import("xroom.zig");
    var one: u64 = 0; // an expert's bytes
    var room: u64 = 0; // so many of them fit
    var over: u64 = 0; // the most held when it was asked
    var late: ?u64 = null; // its count of ours stays at this
    fn mac(held: u64) xroom.Mac {
        over = @max(over, held);
        const base: u64 = 4_000_000_000;
        return .{ .total = 100 * (base + room * one) / xroom.usual_wired, .wired = base + (late orelse held), .free = 1 << 40 };
    }
};

test "Metal: experts on the GPU are wired up to the cap of the whole Mac and not past it, and go at once when others need more" {
    if (comptime !hal.metal) return error.SkipZigTest;
    const first = xgpu.map_first;
    xgpu.map_first = false;
    defer xgpu.map_first = first;
    xgpu.on_test = true;
    defer xgpu.on_test = null;
    xwrap.room_test = 0;
    defer xwrap.room_test = null;
    defer xgpu.mac_test = null;
    const settle = xgpu.settle_ns;
    xgpu.settle_ns = 0; // (this Mac counts at once)
    defer xgpu.settle_ns = settle;
    const gpa = testing.allocator;
    var s: stop.Filed = undefined;
    try s.init();
    defer s.deinit();
    const m = &s.f.model;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    _ = try offload.upload(gpu, m, .{ .reserve = 0 });
    var st = try mz.State.init(gpa, m);
    defer st.deinit();
    const d = try Dev.init(gpa, gpu, m);
    defer d.deinit();
    st.gpu = gpu;
    try d.push(&st);
    st.dev = d;
    defer st.dev = null;
    xtier.current = s.f.t;
    defer xtier.current = null;
    defer if (d.xs) |x| {
        x.deinit();
        d.xs = null;
    };
    for (0..s.f.t.hot.len) |i| if (!s.f.t.hot[i]) {
        _ = xpaged.apply(s.f.t, s.f.t.paged.?, i, true);
    };
    for (s.f.t.expert_bytes) |b| Small.one = @max(Small.one, b);
    Small.room = 5;
    xgpu.mac_test = Small.mac;
    for (0..8) |t| _ = (try m.step(&st, @intCast(7 + t), true)).?;
    const x = d.xs.?;
    try testing.expect(x.bytes > 3 * Small.one and x.bytes <= 5 * Small.one);
    try testing.expect(x.missed > 0); // (the others were read, not left out)
    try testing.expect(Small.over <= 5 * Small.one); // at no moment more
    Small.room = 2; // another program wires memory
    _ = (try m.step(&st, 20, true)).?;
    try testing.expect(x.bytes <= 2 * Small.one);
    // a count that follows late: what is too much goes once, not again at every step
    Small.room = 5;
    for (0..8) |t| _ = (try m.step(&st, @intCast(30 + t), true)).?;
    const held = x.bytes;
    try testing.expect(held > 3 * Small.one);
    xgpu.settle_ns = 100 * std.time.ns_per_s;
    Small.late = held;
    defer Small.late = null;
    Small.room = held / Small.one - 1;
    for (0..4) |t| _ = (try m.step(&st, @intCast(50 + t), true)).?;
    try testing.expect(x.bytes < held and x.bytes + 2 * Small.one >= held);
    Small.late = null;
    xgpu.settle_ns = 0;
    Small.room = 0;
    _ = (try m.step(&st, 21, true)).?;
    try testing.expectEqual(0, x.bytes);
}
