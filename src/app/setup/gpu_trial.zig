//! The first start with a Vulkan card, a driver or a zn that were not together before: a child
//! process builds every kernel with the driver and multiplies matrices on the card, and holds the
//! results against the processor's. A driver that crashes in its compiler (AMD's did on Windows, on
//! cooperative matrices), hangs or counts wrong then ends the child and not the chat: zn goes on
//! without cooperative matrices, or on the processor, and says so. The answer is kept, so the next
//! start does not ask. ZINC_GPU_CHECK=0 leaves it out.
const std = @import("std");
const hal = @import("../../engine/hardware/hal.zig");
const vk = @import("../../engine/hardware/vulkan/vk_facts.zig");
const engine = @import("../../engine/models/qwen4/model.zig");
const config = @import("../../config.zig");
const os = @import("../../operating_systems/os.zig");
const pc = @import("../../operating_systems/pc.zig");
const Mat = @import("../../engine/hardware/cpu/mat.zig").Mat;

pub const Verdict = enum { good, no_matrices, bad };

const no_coop = "ZINC_VK_NO_COOP";
/// A slow chip with a cold cache builds for half a minute; a job that hangs ends after ZINC_GPU_TIMEOUT_S.
const limit_s = 180;

/// Before the card `ordinal` (hal.auto_ordinal: zn's pick) is opened. False: it is not to be used.
pub fn passes(gpa: std.mem.Allocator, io: std.Io, ordinal: c_int, out: *std.Io.Writer) !bool {
    if (hal.metal or @import("builtin").is_test or pc.c.getenv("ZINC_GPU_CHECK") != null) return true;
    if (hal.Backend.deviceCount() <= 0 or !hal.vulkan()) return true;
    const f = vk.of(hal.vulkanOrdinal(ordinal) orelse return true) orelse return true;
    if (f.vendor == 0x10de) return true; // (NVIDIA's runs through CUDA; its Vulkan is for tests)
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const key = try keyOf(a, &f);
    const path = try pathOf(a, io);
    const old = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 << 10)) catch "";
    if (@import("../../operating_systems/host.zig").embedded) return embedded(kept(old, key), ordinal != hal.auto_ordinal, out);
    const v = kept(old, key) orelse blk: {
        try out.writeAll("zn: first start with this graphics card and driver: trying them out (some seconds, only once)\n");
        try out.flush();
        const v = verdict(Child{ .a = a, .io = io, .ordinal = hal.vulkanOrdinal(ordinal).? });
        keep(a, io, path, old, key, v) catch {}; // (asked again next time, then)
        break :blk v;
    };
    if (v == .no_matrices) _ = pc.setenv(no_coop, "1", 1);
    if (text(v)) |s| try out.print("zn: {s}\n", .{s});
    return v != .bad;
}

/// A library starts no child of its host and sets no variable: only the kept answer counts. An
/// untried card is used when it was asked for by number.
extern var zn_vk_plain: c_int;
fn embedded(v: ?Verdict, asked: bool, out: *std.Io.Writer) !bool {
    const got = v orelse {
        if (!asked) try out.writeAll("this graphics card and driver were not tried yet: using the processor (run `zn gen` once, or name the card by its number)\n");
        return asked;
    };
    if (got == .no_matrices) zn_vk_plain = 1;
    if (text(got)) |s| try out.print("{s}\n", .{s});
    return got != .bad or asked;
}

/// The answer kept for this card (zn doctor); null: it was not tried yet.
pub fn known(gpa: std.mem.Allocator, io: std.Io, f: *const vk.Facts) ?Verdict {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const old = std.Io.Dir.cwd().readFileAlloc(io, pathOf(a, io) catch return null, a, .limited(64 << 10)) catch return null;
    return kept(old, keyOf(a, f) catch return null);
}

fn pathOf(a: std.mem.Allocator, io: std.Io) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}/{s}/cache/gpu-check", .{ config.homeDir(), config.dataDirName(io, config.homeDir()) });
}

/// What the user is told; null: all is well.
pub fn text(v: Verdict) ?[]const u8 {
    return switch (v) {
        .good => null,
        .no_matrices => "this graphics driver fails on the fast matrix kernels (cooperative matrices), so zn runs without them: long prompts are read more slowly. A newer driver may help; zn tries it again when the driver or zn changes",
        .bad => "this graphics driver fails on zn's kernels, so everything runs on the processor, much slower. Update the driver; zn tries it again when the driver or zn changes (ZINC_GPU_CHECK=0 uses the card all the same)",
    };
}

/// `try_` runs the child: true if it came back with "all right".
fn verdict(c: anytype) Verdict {
    if (c.run(false)) return .good;
    if (c.run(true)) return .no_matrices;
    return .bad;
}

const Child = struct {
    a: std.mem.Allocator,
    io: std.Io,
    ordinal: c_int,

    fn run(c: Child, plain: bool) bool {
        var env = @import("../../operating_systems/child.zig").environ(c.a) catch return true;
        if (plain) env.put(no_coop, "1") catch return true;
        env.put("ZINC_GPU", "vulkan") catch return true;
        var eb: [std.fs.max_path_bytes]u8 = undefined;
        const exe = os.selfExe(&eb) orelse return true; // (cannot ask: as before)
        const n = std.fmt.allocPrint(c.a, "{d}", .{c.ordinal}) catch return true;
        const r = std.process.run(c.a, c.io, .{
            .argv = &.{ exe, "__gpu-trial", n },
            .environ_map = &env,
            .stdout_limit = .limited(64 << 10),
            .stderr_limit = .limited(256 << 10),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(limit_s), .clock = .awake } },
        }) catch |e| return switch (e) {
            error.FileNotFound, error.AccessDenied, error.OutOfMemory => true, // it did not start: nothing is known
            else => false,
        };
        return r.term == .exited and r.term.exited == 0;
    }
};

/// The card, its driver and this zn: one of them new is a new question.
fn keyOf(a: std.mem.Allocator, f: *const vk.Facts) ![]const u8 {
    var nb: [128]u8 = undefined;
    var db: [512]u8 = undefined;
    const s = try std.fmt.allocPrint(a, "{s}, {s}, {x}, zn {s}", .{ vk.niceName(&nb, f.rawName()), vk.driverText(&db, f), f.driver_version, @import("build_info").commit });
    for (s) |*c| if (c.* < ' ') {
        c.* = ' ';
    };
    return s;
}

/// The file: a line a card, "verdict<tab>key".
fn kept(old: []const u8, key: []const u8) ?Verdict {
    var it = std.mem.splitScalar(u8, old, '\n');
    while (it.next()) |l| {
        const tab = std.mem.indexOfScalar(u8, l, '\t') orelse continue;
        if (std.mem.eql(u8, l[tab + 1 ..], key)) return std.meta.stringToEnum(Verdict, l[0..tab]);
    }
    return null;
}

fn with(a: std.mem.Allocator, old: []const u8, key: []const u8, v: Verdict) ![]const u8 {
    var s = try std.fmt.allocPrint(a, "{t}\t{s}\n", .{ v, key });
    var it = std.mem.tokenizeScalar(u8, old, '\n');
    var n: usize = 0;
    while (it.next()) |l| {
        const tab = std.mem.indexOfScalar(u8, l, '\t') orelse continue;
        if (n == 7 or std.mem.eql(u8, l[tab + 1 ..], key)) continue;
        n += 1;
        s = try std.fmt.allocPrint(a, "{s}{s}\n", .{ s, l });
    }
    return s;
}

fn keep(a: std.mem.Allocator, io: std.Io, path: []const u8, old: []const u8, key: []const u8, v: Verdict) !void {
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = try with(a, old, key, v) });
}

/// `zn __gpu-trial ORDINAL`: 0 all right, 1 no card, 2 a kernel does not build, 3 a wrong result.
/// What failed goes to stderr (doctor and the check script show it).
pub fn child(gpa: std.mem.Allocator, arg: []const u8) u8 {
    if (comptime hal.metal) return 1;
    const V = @import("../../engine/hardware/vulkan/vulkan.zig").Backend;
    hal.prefer = .vulkan;
    const gpu = engine.Gpu.init(gpa, std.fmt.parseInt(c_int, arg, 10) catch hal.auto_ordinal) catch return 1;
    defer gpu.deinit();
    const t0 = engine.Gpu.now();
    var n: usize = 0;
    for (@import("../../engine/hardware/vulkan/kernels.zig").list) |k| {
        var b: [96]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&b, "{s}", .{k.name}, 0) catch continue;
        const f = V.getFunc(gpu.mod, name) catch continue; // (cooperative matrices where there are none)
        if (!V.build(f)) {
            std.debug.print("kernel {s} does not build\n", .{k.name});
            return 2;
        }
        n += 1;
    }
    const ms = (engine.Gpu.now() - t0) / std.time.ns_per_ms;
    const worst = products(gpa, gpu) catch |e| {
        std.debug.print("a matrix product failed: {t}\n", .{e});
        return 3;
    };
    std.debug.print("{d} kernels built in {d} ms, matrix products off by {d:.4} at most\n", .{ n, ms, worst });
    return if (worst < 0.05) 0 else 3; // (8-bit weights and inputs: about 0.01)
}

/// A step's and a prompt's product with int8 weights, against the processor's floats: the larger
/// relative error.
fn products(gpa: std.mem.Allocator, gpu: *engine.Gpu) !f32 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = 2048;
    const cols = 1024;
    const nt = 64; // (from here on the cooperative-matrix kernels take it)
    gpu.act8 = true;
    var prng = std.Random.DefaultPrng.init(7);
    const rnd = prng.random();
    const w = try a.alloc(f32, rows * cols);
    const raw = try a.alloc(u16, rows * cols);
    for (w, raw) |*v, *r| {
        r.* = @import("../../model_files/packages/safetensors.zig").f32ToBf16(rnd.floatNorm(f32));
        v.* = @bitCast(@as(u32, r.*) << 16);
    }
    const m: Mat = .{ .enc = .bf16, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(raw) };
    try gpu.uploadQ8G(m, 6, false);
    const x = try a.alloc(f32, nt * cols);
    for (x) |*v| v.* = rnd.floatNorm(f32);
    const y = try a.alloc(f32, nt * rows);
    const dx = try gpu.allocF32(nt * cols);
    defer gpu.freeDev(dx);
    const dy = try gpu.allocF32(nt * rows);
    defer gpu.freeDev(dy);
    var worst: f32 = 0;
    for ([_]usize{ 1, nt }) |k| {
        try gpu.put(dx, x[0 .. k * cols]);
        if (k == 1) {
            try gpu.quantX(dx, cols);
            try gpu.mvDev(m, dx, dy);
        } else try gpu.mmDev(m, k, dx, dy);
        try gpu.get(y[0 .. k * rows], dy);
        worst = @max(worst, off(w, x[0 .. k * cols], y[0 .. k * rows], rows, cols));
    }
    return worst;
}

/// |y - w x| / |w x|; not a number counts as all wrong.
fn off(w: []const f32, x: []const f32, y: []const f32, rows: usize, cols: usize) f32 {
    var d: f64 = 0;
    var s: f64 = 0;
    for (0..y.len / rows) |k| for (0..rows) |r| {
        var v: f32 = 0;
        for (w[r * cols ..][0..cols], x[k * cols ..][0..cols]) |p, q| v += p * q;
        const e = y[k * rows + r] - v;
        d += e * e;
        s += v * v;
    };
    const r: f32 = @floatCast(@sqrt(d / s));
    return if (std.math.isFinite(r)) r else 1;
}

const t = std.testing;

test "a driver that fails with cooperative matrices runs without them; one that fails then too is not used" {
    const Fake = struct {
        good: bool,
        plain: bool,
        fn run(c: @This(), plain: bool) bool {
            return if (plain) c.plain else c.good;
        }
    };
    try t.expectEqual(Verdict.good, verdict(Fake{ .good = true, .plain = false }));
    try t.expectEqual(Verdict.no_matrices, verdict(Fake{ .good = false, .plain = true }));
    try t.expectEqual(Verdict.bad, verdict(Fake{ .good = false, .plain = false }));
    try t.expect(text(.good) == null and std.mem.indexOf(u8, text(.bad).?, "processor") != null);
}

test "the answer is kept for a card, its driver and this zn; another driver asks again" {
    if (comptime hal.metal) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f = vk.seen.rx6950();
    const k1 = try keyOf(a, &f);
    const one = try with(a, "", k1, .no_matrices);
    try t.expectEqual(Verdict.no_matrices, kept(one, k1).?);
    f.driver_version += 1;
    const k2 = try keyOf(a, &f);
    try t.expect(kept(one, k2) == null);
    var s = try with(a, one, k2, .good);
    try t.expect(kept(s, k1).? == .no_matrices and kept(s, k2).? == .good);
    s = try with(a, s, k1, .good); // asked again: the new answer, once
    try t.expect(kept(s, k1).? == .good and std.mem.count(u8, s, "\n") == 2);
    for (0..20) |i| s = try with(a, s, try std.fmt.allocPrint(a, "card {d}", .{i}), .good);
    try t.expectEqual(@as(usize, 8), std.mem.count(u8, s, "\n"));
    try t.expect(kept("junk\nnew-word\tcard", "card") == null);
}

test "a wrong or missing result is seen" {
    const w = [_]f32{ 1, 2, 3, 4 };
    const x = [_]f32{ 1, 1 };
    try t.expectEqual(@as(f32, 0), off(&w, &x, &.{ 3, 7 }, 2, 2));
    try t.expect(off(&w, &x, &.{ 7, 3 }, 2, 2) > 0.05);
    try t.expectEqual(@as(f32, 1), off(&w, &x, &.{ std.math.nan(f32), 7 }, 2, 2));
}

test "on the GPU: the card's own check passes" {
    if (comptime hal.metal) return error.SkipZigTest;
    if (!@import("../../tests/testkit.zig").gpuAllowed()) return error.SkipZigTest;
    const gpu = engine.Gpu.init(t.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    try t.expect(try products(t.allocator, gpu) < 0.05);
}
