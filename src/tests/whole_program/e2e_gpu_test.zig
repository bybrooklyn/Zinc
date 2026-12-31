//! A GPU driver that never answers a new context (engine/hardware/init_watch.zig, app/setup/doctor_gpu.zig),
//! faked by ZINC_TEST_GPU_HANG: `zn doctor` still finishes with the GPU check failed, a
//! command that inits the GPU says so after the limit and goes on, a fast init says nothing.
const std = @import("std");
const zinc = @import("zinc");
const zn_exe = @import("zn_exe").zn_exe;
const t = std.testing;
const monoNs = zinc.sys_os.monoNs;

/// HOME in `root`, the GPU hidden (a fresh env does not inherit the runner's hiding), and
/// with `hang` (seconds) the fake hang and a 1 s limit; without, the default limit.
fn env(a: std.mem.Allocator, root: []const u8, hang: ?[]const u8) !std.process.Environ.Map {
    const home = try std.fmt.allocPrint(a, "{s}/home", .{root});
    try std.Io.Dir.cwd().createDirPath(t.io, home);
    var m = std.process.Environ.Map.init(a);
    try m.put("HOME", home);
    try m.put("PATH", "/usr/bin:/bin");
    try m.put("CUDA_VISIBLE_DEVICES", "");
    try m.put("VK_DRIVER_FILES", "/nonexistent");
    try m.put("VK_ICD_FILENAMES", "/nonexistent");
    if (hang) |h| {
        try m.put("ZINC_TEST_GPU_HANG", h);
        try m.put("ZINC_GPU_INIT_TIMEOUT", "1");
    }
    try zinc.child.mark(&m);
    return m;
}

/// /health of the server on `port`, null while it does not answer.
fn health(a: std.mem.Allocator, port: []const u8) ?[]const u8 {
    const r = std.process.run(a, t.io, .{ .argv = &.{ "curl", "-s", "-m", "3", std.fmt.allocPrint(a, "http://127.0.0.1:{s}/health", .{port}) catch return null } }) catch return null;
    return if (r.stdout.len > 0) r.stdout else null;
}

test "zn serve loses the graphics card: it starts itself again by itself, has the card and says so" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(t.io, &buf)];
    const dir = try std.fmt.allocPrint(a, "{s}/model", .{root});
    try std.Io.Dir.cwd().createDirPath(t.io, dir);
    inline for (.{ .{ "config.json", zinc.engine.testdata.config }, .{ "model.safetensors", zinc.engine.testdata.model }, .{ "tokenizer.json", zinc.engine.testdata.tokenizer } }) |f|
        try std.Io.Dir.cwd().writeFile(t.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, f[0] }), .data = f[1] });
    var m = try env(a, root, null);
    if (std.c.getenv("CUDA_VISIBLE_DEVICES")) |v| try m.put("CUDA_VISIBLE_DEVICES", std.mem.span(v)) else _ = m.swapRemove("CUDA_VISIBLE_DEVICES");
    try m.put("ZINC_TEST_GPU_GONE", "2");
    const port = try std.fmt.allocPrint(a, "{d}", .{20000 + @as(u32, @intCast(@mod(std.c.getpid(), 20000)))});
    const log = try std.Io.Dir.cwd().createFile(t.io, try std.fmt.allocPrint(a, "{s}/serve.log", .{root}), .{});
    defer log.close(t.io);
    var c = try std.process.spawn(t.io, .{ .argv = &.{ zn_exe, "serve", "--model", dir, "--port", port, "--threads", "1", "--sessions", "2", "--ctx", "4096" }, .environ_map = &m, .stdin = .ignore, .stdout = .{ .file = log }, .stderr = .{ .file = log } });
    defer c.kill(t.io);
    const t0 = monoNs();
    var waits = false;
    while (monoNs() - t0 < 90 * std.time.ns_per_s) {
        std.Io.sleep(t.io, .fromMilliseconds(250), .awake) catch {};
        const h = health(a, port) orelse continue;
        if (has(h, "\"gpu\":\"none\"") and !has(h, "started itself again")) return error.SkipZigTest; // no card here
        waits = waits or has(h, "starts itself again to use the card");
        if (has(h, "started itself again. It uses the card now.") and has(h, "\"gpu\":\"ok\"")) break;
    } else {
        std.debug.print("serve.log:\n{s}\n", .{std.Io.Dir.cwd().readFileAlloc(t.io, try std.fmt.allocPrint(a, "{s}/serve.log", .{root}), a, .limited(1 << 20)) catch ""});
        return error.NotBack;
    }
    try t.expect(waits);
}

const Run = struct { r: std.process.RunResult, secs: f64 };

fn zn(a: std.mem.Allocator, m: *const std.process.Environ.Map, argv: []const []const u8) !Run {
    const t0 = monoNs();
    const r = try std.process.run(a, t.io, .{ .argv = argv, .environ_map = m, .timeout = .{ .duration = .{ .raw = .fromSeconds(120), .clock = .awake } } });
    return .{ .r = r, .secs = @as(f64, @floatFromInt(monoNs() - t0)) / 1e9 };
}

fn has(s: []const u8, w: []const u8) bool {
    return std.mem.indexOf(u8, s, w) != null;
}

test "zn doctor with a GPU driver that never answers: GPU FAIL, the rest reported, it returns" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(t.io, &buf)];
    var m = try env(a, root, "600"); // both probe children block for 10 minutes
    // run reads stdout to its end: a stuck child holding it would hang this past 120 s
    const got = try zn(a, &m, &.{ zn_exe, "doctor" });
    const out = got.r.stdout;
    if (got.secs > 20 or !has(out, "Tools")) std.debug.print("zn doctor ({d:.1} s):\n{s}{s}\n", .{ got.secs, out, got.r.stderr });
    try t.expect(got.secs < 20); // 1 s for each driver + the rest of the report
    try t.expect(has(out, "FAIL GPU          the driver did not answer within 1 s (a new CUDA context is blocked)"));
    try t.expect(has(out, "FAIL Vulkan       the driver did not answer within 1 s (a new Vulkan device is blocked)"));
    try t.expect(has(out, "nvidia_uvm"));
    for ([_][]const u8{ "Machine", "RAM", "Storage", "Files", "Config", "Tools", "to fix before Zinc can run" }) |w| try t.expect(has(out, w));
    try t.expect(got.r.term == .exited and got.r.term.exited == 2);
}

test "zn doctor with a driver that answers: no stuck-driver lines" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(t.io, &buf)];
    var m = try env(a, root, null);
    const got = try zn(a, &m, &.{ zn_exe, "doctor" });
    const out = got.r.stdout;
    const none = has(out, "no CUDA or Vulkan GPU found") or has(out, "an AMD card is in this PC, but"); // (the second where that is the only card)
    if (!none) std.debug.print("zn doctor:\n{s}{s}\n", .{ out, got.r.stderr });
    try t.expect(none); // the children answered: the GPU is hidden
    try t.expect(!has(out, "did not answer") and !has(got.r.stderr, "has not answered"));
    try t.expect(got.secs < 20);
}

test "zn gen: a slow GPU init gets one stderr line after the limit and goes on; a fast one none" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(t.io, &buf)];
    const dir = try std.fmt.allocPrint(a, "{s}/model", .{root});
    try std.Io.Dir.cwd().createDirPath(t.io, dir);
    inline for (.{ .{ "config.json", zinc.engine.testdata.config }, .{ "model.safetensors", zinc.engine.testdata.model }, .{ "tokenizer.json", zinc.engine.testdata.tokenizer } }) |f|
        try std.Io.Dir.cwd().writeFile(t.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, f[0] }), .data = f[1] });
    const argv = [_][]const u8{ zn_exe, "gen", "--model", dir, "--prompt", "hi", "--max-tokens", "2", "--threads", "1", "--gpu", "auto" };
    const line = "zn: the GPU driver has not answered for 1 s (a new CUDA context is blocked).";
    var slow = try env(a, root, "3");
    const s = try zn(a, &slow, &argv);
    if (s.r.term != .exited or s.r.term.exited != 0 or std.mem.count(u8, s.r.stderr, line) != 1) std.debug.print("zn gen:\n{s}{s}\n", .{ s.r.stdout, s.r.stderr });
    try t.expect(s.r.term == .exited and s.r.term.exited == 0);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, s.r.stderr, line));
    try t.expect(s.secs >= 3); // it waited out the "driver", then ran (on the CPU: the GPU is hidden)
    var fast = try env(a, root, null);
    const f = try zn(a, &fast, &argv);
    try t.expect(f.r.term == .exited and f.r.term.exited == 0);
    try t.expect(!has(f.r.stderr, "has not answered") and !has(f.r.stdout, "has not answered"));
}
