//! `zn vision-check --model DIR --ref DIR [--grid GHxGW] [--gpu]`: the vision tower on the frame
//! from dev_tools/golden/vision_ref.py, compared with transformers' output (--gpu: on GPU 0).
const std = @import("std");
const engine = @import("../../../engine/models/qwen4/model.zig");
const vision = engine.vision;

pub fn run(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer) !u8 {
    var model_dir: ?[]const u8 = null;
    var ref_dir: ?[]const u8 = null;
    var gh: usize = 8;
    var gw: usize = 12;
    var use_gpu = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--gpu")) {
            use_gpu = true;
            continue;
        }
        if (i + 1 >= args.len) return badFlag(out, args[i]);
        const v = args[i + 1];
        if (std.mem.eql(u8, args[i], "--model")) model_dir = v else if (std.mem.eql(u8, args[i], "--ref")) ref_dir = v else if (std.mem.eql(u8, args[i], "--grid")) {
            var it = std.mem.splitScalar(u8, v, 'x');
            gh = std.fmt.parseInt(usize, it.first(), 10) catch return badGrid(out, v);
            gw = std.fmt.parseInt(usize, it.next() orelse "", 10) catch return badGrid(out, v);
        } else return badFlag(out, args[i]);
        i += 1;
    }
    const md = model_dir orelse return usage(out);
    const rd = ref_dir orelse return usage(out);

    const cfg_raw = try std.Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(arena, "{s}/config.json", .{md}), arena, .limited(1 << 20));
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, cfg_raw, .{});
    const vc = vision.VConfig.parse(root) orelse {
        try out.writeAll("zn vision-check: the model has no vision_config\n");
        return 1;
    };
    const frame = try readF32(io, arena, try std.fmt.allocPrint(arena, "{s}/frame.bin", .{rd}));
    const want = try readF32(io, arena, try std.fmt.allocPrint(arena, "{s}/out.bin", .{rd}));
    const n = std.math.mul(usize, gh, gw) catch std.math.maxInt(usize);
    if (frame.len != n *| vc.patchDim() or want.len != n / 4 *| vc.out) {
        try out.print("zn vision-check: ref sizes do not match a {d}x{d} grid\n", .{ gh, gw });
        return 1;
    }
    var ckpt = try engine.Checkpoint.openDir(io, gpa, md);
    defer ckpt.deinit();
    const v = try vision.Vision.init(arena, &ckpt, vc);
    const got = try arena.alloc(f32, want.len);
    const pool = try engine.Pool.create(gpa, io, @max(1, (std.Thread.getCpuCount() catch 2) / 2));
    defer pool.destroy();
    const gpu: ?*engine.Gpu = if (use_gpu) try engine.Gpu.init(gpa, 0) else null;
    defer if (gpu) |g| g.deinit();
    const t0 = engine.Gpu.now();
    if (gpu) |g| {
        if (!try engine.vision_gpu.encode(&v, arena, g, .{ .pool = pool }, &.{.{ .patches = frame, .gh = gh, .gw = gw, .out = got }})) {
            try out.writeAll("zn vision-check: the GPU tower did not run (see above)\n");
            return 1;
        }
    } else try v.encode(arena, pool, frame, gh, gw, got);
    const ms = @as(f64, @floatFromInt(engine.Gpu.now() - t0)) / 1e6;
    var worst: f32 = 0;
    var norm: f32 = 0;
    var dot: f64 = 0;
    var nw: f64 = 0;
    var ng: f64 = 0;
    for (want, got) |w, g| {
        worst = @max(worst, @abs(w - g));
        norm = @max(norm, @abs(w));
        dot += w * g;
        nw += w * w;
        ng += g * g;
    }
    const cosine = dot / @sqrt(nw * ng);
    try out.print("vision ({s}) {d}x{d} patches in {d:.0} ms: max |diff| {d:.5} (|ref| max {d:.3}), cosine {d:.6}\n", .{ if (gpu != null) "gpu" else "cpu", gh, gw, ms, worst, norm, cosine });
    try out.flush();
    return if (cosine > 0.999) 0 else 1;
}

fn readF32(io: std.Io, a: std.mem.Allocator, path: []const u8) ![]f32 {
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 30));
    const f = try a.alloc(f32, raw.len / 4);
    @memcpy(std.mem.sliceAsBytes(f), raw[0 .. f.len * 4]);
    return f;
}

fn usage(out: *std.Io.Writer) !u8 {
    try out.writeAll("usage: zn vision-check --model DIR --ref DIR [--grid GHxGW] [--gpu]\n");
    try out.flush();
    return 1;
}

fn badGrid(out: *std.Io.Writer, v: []const u8) !u8 {
    try out.print("zn vision-check: --grid wants GHxGW, for example 16x16, not '{s}'\n", .{v});
    return 1;
}

fn badFlag(out: *std.Io.Writer, flag: []const u8) !u8 {
    return @import("../cli_io.zig").badFlag(out, "vision-check", flag, "usage: zn vision-check --model DIR --ref DIR [--grid GHxGW] [--gpu]\n");
}

test "vision-check: a huge grid cannot wrap gh*gw into a small patch count" {
    const io = std.testing.io;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    // a model dir whose config.json has a vision_config, and a ref dir with tiny files:
    // the size check must refuse the wrapped sizes, naming the grid
    try tmp.dir.createDirPath(io, "model");
    try tmp.dir.createDirPath(io, "ref");
    try tmp.dir.writeFile(io, .{ .sub_path = "model/config.json", .data = "{\"vision_config\":{}}" });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.parent_dir.realPath(io, &pb)];
    const root = try std.fmt.allocPrint(aa, "{s}/{s}", .{ base, tmp.sub_path });
    defer aa.free(root);
    const md = try std.fmt.allocPrint(aa, "{s}/model", .{root});
    const rd = try std.fmt.allocPrint(aa, "{s}/ref", .{root});
    // one-element ref files: with a wrapping gh*gw they would pass the size check and
    // the tower would read out of bounds (crash) instead of refusing cleanly
    try tmp.dir.writeFile(io, .{ .sub_path = "ref/frame.bin", .data = &.{ 0, 0, 0, 0 } });
    try tmp.dir.writeFile(io, .{ .sub_path = "ref/out.bin", .data = &.{ 0, 0, 0, 0 } });
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    // gh*gw overflows usize on 64-bit (2^32 * 2^32 = 2^64); on 32-bit targets use a
    // still-huge grid that overflows there instead
    const grid = if (@sizeOf(usize) == 8) "4294967296x4294967296" else "65536x65536";
    const code = try run(io, std.testing.allocator, aa, &.{ "--model", md, "--ref", rd, "--grid", grid }, &out.writer);
    try t.expectEqual(@as(u8, 1), code);
    try t.expect(std.mem.indexOf(u8, out.written(), "ref sizes do not match") != null);
}

test "vision-check: half a grid is refused with a message" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "8", "x8", "axb" }) |g| {
        var out: std.Io.Writer.Allocating = .init(arena.allocator());
        try std.testing.expectEqual(@as(u8, 1), try run(std.testing.io, std.testing.allocator, arena.allocator(), &.{ "--grid", g }, &out.writer));
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "--grid wants GHxGW") != null);
    }
}
