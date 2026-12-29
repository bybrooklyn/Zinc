//! ZINC_DEV_ROUND_BENCH=FILE with `zn gen` on a Mac whose GPU writes, to measure: what a round of 1, 2 and 3 rows
//! costs there. The words are given (a ZINC_TOP_OUT file), so every draft is right and no drafter is needed: after
//! the prompt and 60 single words the sizes come by turns; ZINC_DEV_ROUND_SIZE=N: all have N rows (1 to 4), and with
//! ZINC_METAL_PROF a round has a line, the table at the end and (=2) its kernels, as a written token has. ZINC_DEV_ROUND_BITS=FILE2: if it is not there, all words
//! go one by one and what each row's logits hash to is written; if it is, every row of the rounds is compared.
const std = @import("std");
const engine = @import("../../../engine/models/qwen4/model.zig");
const hal = @import("../../../engine/hardware/hal.zig");
const verify_dev = @import("../../../engine/speculative_decoding/checking/verify_dev.zig");
const xpaged = @import("../../../engine/experts/loading/mac/xpaged.zig");
const os = @import("../../../operating_systems/os.zig");
const prof = @import("../../../engine/hardware/apple/metal_prof.zig");
const now = engine.Gpu.now;

const sizes = [_]usize{ 1, 2, 3, 1, 3, 2 };
const most = 4;
const ramp = 60; // words one by one before: the experts are wired by then
/// ms and counts of a round.
const Round = struct { n: usize, ms: f64, keep: f64 = 0, cut: bool = false, missing: f64 = 0, read: f64 = 0, wiring: f64 = 0, wired: f64 = 0, free: f64 = 0 };

pub fn run(gpa: std.mem.Allocator, m: *const engine.Model, st: *engine.State, ids: []const u32, words: []const u32, bits: ?[:0]const u8, out: *std.Io.Writer) !void {
    const d = st.dev orelse return error.NoGpuTrunk;
    try begin(m, st, ids);
    const was = verify_dev.metal_rounds;
    verify_dev.metal_rounds = true;
    defer verify_dev.metal_rounds = was;
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const V = m.cfg.vocab_size;
    const lg = try a.alloc(f32, most * V);
    const want: ?[]const u64 = if (bits) |p| try load(a, p) else null;
    const hashes = try a.alloc(u64, words.len);
    const ones = bits != null and want == null;
    const only: ?usize = if (std.c.getenv("ZINC_DEV_ROUND_SIZE")) |v| @max(1, @min(most, std.fmt.parseInt(usize, std.mem.span(v), 10) catch 1)) else null;
    var ramped = false;
    var rs: std.ArrayList(Round) = .empty;
    var at: usize = 0;
    var i: usize = 0;
    while (at + most <= words.len) {
        const n = if (ones or at < ramp) 1 else only orelse sizes[i % sizes.len];
        if (at >= ramp and !ramped) prof.fresh();
        ramped = at >= ramp;
        const toks = words[at..][0..n];
        const c0 = counts(d);
        const t0 = now();
        if (n == 1) @memcpy(lg[0..V], (try m.step(st, toks[0], true)).?) else try profiled(m, st, d, toks, lg[0 .. n * V]);
        const t1 = now();
        const cut = n >= 3 and i % 4 == 0;
        const kept = if (cut) n - 1 else n;
        if (n > 1) try verify_dev.keep(m, st, d, 0, toks, kept);
        const t2 = now();
        const c1 = counts(d);
        for (0..kept) |j| hashes[at + j] = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(lg[j * V ..][0..V]));
        if (at >= ramp or ones) {
            try rs.append(a, .{ .n = n, .ms = ms(t1 - t0), .keep = ms(t2 - t1), .cut = cut, .missing = @floatFromInt(c1[0] - c0[0]), .read = ms(c1[1] - c0[1]), .wiring = ms(c1[2] - c0[2]), .wired = gb(xpaged.wired.load(.monotonic)), .free = if (os.macMem()) |x| gb(x.avail) else 0 });
            i += 1;
        }
        at += kept;
    }
    for (rs.items) |r| std.debug.print("round {d}: {d:.1} ms, kept in {d:.1}{s}, missing {d:.0} read in {d:.1}, wiring {d:.1}; {d:.1} GB wired, {d:.1} free\n", .{ r.n, r.ms, r.keep, if (r.cut) " (cut)" else "", r.missing, r.read, r.wiring, r.wired, r.free });
    try out.print("\nrounds on the GPU after {d} tokens, the words given ({d}); ms\n rows  rounds    mean  middle  middle without reads and wiring  missing  read in  wiring  kept in  cut back in   a word (middle)\n", .{ ids.len, words.len });
    for (1..most + 1) |n| {
        var all: std.ArrayList(f64) = .empty;
        var own: std.ArrayList(f64) = .empty;
        var k: std.ArrayList(f64) = .empty;
        var cut: std.ArrayList(f64) = .empty;
        var s: Round = .{ .n = 0, .ms = 0 };
        for (rs.items) |r| if (r.n == n) {
            try all.append(a, r.ms);
            try own.append(a, r.ms - r.read - r.wiring);
            try (if (r.cut) &cut else &k).append(a, r.keep);
            s.ms += r.ms;
            s.missing += r.missing;
            s.read += r.read;
            s.wiring += r.wiring;
        };
        if (all.items.len == 0) continue;
        const c: f64 = @floatFromInt(all.items.len);
        const mid = median(all.items);
        try out.print("{d: >5} {d: >7} {d: >7.1} {d: >7.1} {d: >32.1} {d: >8.1} {d: >8.1} {d: >7.1} {d: >8.1} {d: >12.1} {d: >17.1}\n", .{ n, all.items.len, s.ms / c, mid, median(own.items), s.missing / c, s.read / c, s.wiring / c, median(k.items), median(cut.items), (mid + median(k.items)) / @as(f64, @floatFromInt(n)) });
    }
    prof.report();
    var top: f64 = 0;
    var low: f64 = std.math.inf(f64);
    for (rs.items) |r| {
        top = @max(top, r.wired);
        low = @min(low, r.free);
    }
    if (os.macMem()) |x| try out.print("wired with the trunk: {d:.1} GB at most; free: {d:.1} GB at least; pressure now {d}\n", .{ top, low, x.pressure });
    if (ones) {
        try save(bits.?, hashes[0..at]);
        try out.print("the bits of {d} words written one by one are in {s}\n", .{ at, bits.? });
    } else if (want) |w| {
        const k = @min(w.len, at);
        var other: usize = 0;
        var first: ?usize = null;
        for (w[0..k], hashes[0..k], 0..) |x, y, j| if (x != y) {
            other += 1;
            if (first == null) first = j;
        };
        try out.print("rows with the bits of a step: {d} of {d}", .{ k - other, k });
        if (first) |f| try out.print(", the first other one is word {d}", .{f + 1});
        try out.writeAll("\n");
    }
    try out.flush();
}

/// A round, in the profile as a step is.
fn profiled(m: *const engine.Model, st: *engine.State, d: anytype, toks: []const u32, lg: []f32) !void {
    prof.begin();
    const e0 = st.step_prof.moe;
    const p0 = st.step_prof.ple;
    defer prof.end(st.step_prof.moe - e0, st.step_prof.ple - p0, d.gpu);
    try verify_dev.run(m, st, d, toks, &.{toks.len}, lg, null);
}

/// The first number of each line.
pub fn load(a: std.mem.Allocator, path: [:0]const u8) !?[]u64 {
    const f = std.c.fopen(path.ptr, "rb") orelse return null;
    defer _ = std.c.fclose(f);
    var r: std.ArrayList(u64) = .empty;
    var v: ?u64 = null;
    var first = true;
    while (true) {
        var c: [1]u8 = undefined;
        const end = std.c.fread(&c, 1, 1, f) != 1;
        if (end or c[0] == '\n') {
            if (v) |x| try r.append(a, x);
            if (end) return r.items;
            v = null;
            first = true;
            continue;
        }
        first = first and std.ascii.isDigit(c[0]);
        if (first) v = (v orelse 0) *% 10 +% (c[0] - '0');
    }
}

fn save(path: [:0]const u8, v: []const u64) !void {
    const f = std.c.fopen(path.ptr, "wb") orelse return error.CannotWrite;
    defer _ = std.c.fclose(f);
    for (v) |x| {
        var b: [32]u8 = undefined;
        const s = std.fmt.bufPrint(&b, "{d}\n", .{x}) catch unreachable;
        if (std.c.fwrite(s.ptr, 1, s.len, f) != s.len) return error.CannotWrite;
    }
}

/// The prompt on the processor, and the state on the GPU, as a session does.
pub fn begin(m: *const engine.Model, st: *engine.State, ids: []const u32) !void {
    const d = st.dev orelse return error.NoGpuTrunk;
    st.dev = null;
    defer st.dev = d;
    _ = try m.prefill(st, ids, true, null);
    try d.push(st);
}

/// Missing experts read, ns of it, ns of wiring, since the start.
pub fn counts(d: anytype) [3]u64 {
    if (comptime !hal.metal) return @splat(0);
    const x = d.xs orelse return @splat(0);
    return .{ x.missed, x.read_ns, x.wire_ns };
}

pub fn gb(bytes: u64) f64 {
    return @as(f64, @floatFromInt(bytes)) / (1 << 30);
}

pub fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

pub fn median(v: []f64) f64 {
    if (v.len == 0) return 0;
    std.mem.sort(f64, v, {}, std.sort.asc(f64));
    return v[v.len / 2];
}

test "rounds of given words on the GPU have a step's bits, and their times are printed" {
    if (comptime !hal.metal) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const dt = @import("../../../engine/text_generation/one_step/determinism_test.zig");
    dt.Wide.real_heads = true;
    defer dt.Wide.real_heads = false;
    var w: dt.Wide = undefined;
    try w.init();
    defer w.deinit();
    const m = &w.model;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: [128]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&b, ".zig-cache/tmp/{s}/bits", .{tmp.sub_path}, 0);
    var ids: [20]u32 = undefined;
    for (&ids, 0..) |*t, i| t.* = @intCast(7 + i * 13 % 290);
    var words: [ramp + 20]u32 = undefined;
    for (&words, 0..) |*t, i| t.* = @intCast(9 + i * 31 % 290);
    for (0..2) |pass| {
        const gpu = engine.Gpu.init(gpa, 0) catch return error.SkipZigTest;
        defer gpu.deinit();
        _ = try engine.offload.upload(gpu, m, .{ .q8 = false, .reserve = 0 });
        const d = try engine.devstep.Dev.init(gpa, gpu, m);
        defer d.deinit();
        var st = try engine.State.init(gpa, m);
        defer st.deinit();
        st.gpu = gpu;
        st.trunk = d;
        st.dev = d;
        defer st.dev = null;
        var o: std.Io.Writer.Allocating = .init(gpa);
        defer o.deinit();
        try run(gpa, m, &st, &ids, &words, path, &o.writer);
        const s = o.written();
        try std.testing.expect(std.mem.find(u8, s, if (pass == 0) "written one by one" else "rows with the bits of a step: ") != null);
        try std.testing.expect(std.mem.find(u8, s, "the first other one") == null);
    }
}
