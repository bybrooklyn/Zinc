//! `zn serve` as a user starts it: nothing set but the model and the port. The tests in the
//! library's binary turn some of that off (GPU attention, pinned threads, tuned kernels, the
//! caches of trunk and expert counts), and the other tests here say `--gpu off --threads 1`.
//! With a card this one runs the GPU's path with all of it, without one the CPU's.
const std = @import("std");
const zinc = @import("zinc");
const zn_exe = @import("zn_exe").zn_exe;
const t = std.testing;

const Out = struct { text: []const u8, log: []const u8, gpu: bool };

/// One start in `root`, two rounds of a chat: the second goes on from the first.
fn once(a: std.mem.Allocator, root: []const u8, dir: []const u8, port: u16, n: usize) !Out {
    const io = t.io;
    var m = std.process.Environ.Map.init(a);
    try m.put("HOME", try std.fmt.allocPrint(a, "{s}/home", .{root}));
    try m.put("PATH", "/usr/bin:/bin");
    // (a card that is hidden from the tests stays hidden; nothing else of the environment goes along)
    for ([_][:0]const u8{ "CUDA_VISIBLE_DEVICES", "VK_DRIVER_FILES", "VK_ICD_FILENAMES", "ZINC_GPU", "ZINC_PTX" }) |k| if (std.c.getenv(k)) |v| try m.put(k, std.mem.span(v));
    try zinc.child.mark(&m);
    const path = try std.fmt.allocPrint(a, "{s}/serve{d}.log", .{ root, n });
    const log = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer log.close(io);
    var c = try std.process.spawn(io, .{ .argv = &.{ zn_exe, "serve", "--model", dir, "--port", try std.fmt.allocPrint(a, "{d}", .{port}) }, .environ_map = &m, .stdin = .ignore, .stdout = .{ .file = log }, .stderr = .{ .file = log } });
    var up = true;
    defer if (up) c.kill(io);
    errdefer std.debug.print("serve{d}.log:\n{s}\n", .{ n, read(a, path) });
    var i: usize = 0;
    while (zinc.running.probe(a, port) == null) : (i += 1) {
        if (i > 600) return error.ServerDidNotStart;
        try std.Io.sleep(io, .fromMilliseconds(100), .awake);
    }
    const health = try zinc.hclient.fetch(a, "GET", port, "/health", null, "", 10);
    var text: std.ArrayList(u8) = .empty;
    const long: [900]u8 = @splat('x'); // past the size where a prompt goes to the card in one piece
    const ask = try std.fmt.allocPrint(a, "{{\"role\":\"user\",\"content\":\"one {s} two\"}}", .{long});
    const msgs = [_][]const u8{ ask, try std.fmt.allocPrint(a, "{s},{{\"role\":\"assistant\",\"content\":\"ok\"}},{{\"role\":\"user\",\"content\":\"three\"}}", .{ask}) };
    for (msgs) |l| {
        const body = try std.fmt.allocPrint(a, "{{\"temperature\":0,\"reasoning_effort\":\"none\",\"max_tokens\":24,\"messages\":[{s}]}}", .{l});
        const r = try zinc.hclient.fetch(a, "POST", port, "/v1/chat/completions", null, body, 120);
        if (r.status != 200) {
            std.debug.print("{d}: {s}\n", .{ r.status, r.body });
            return error.NoAnswer;
        }
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, r.body, .{});
        const said = v.object.get("choices").?.array.items[0].object.get("message").?.object;
        for ([_][]const u8{ "reasoning_content", "content" }) |k| if (said.get(k)) |x| if (x == .string) try text.print(a, "{s}|", .{x.string});
        if (v.object.get("usage").?.object.get("completion_tokens").?.integer < 1) return error.NoAnswer;
    }
    // (stopped as Ctrl+C does it: the caches are written on the way out)
    const libc = zinc.libc;
    _ = libc.kill(c.id.?, libc.SIG.INT);
    const term = try c.wait(io);
    up = false;
    if (term != .exited or term.exited != 0) return error.BadEnd;
    return .{ .text = text.items, .log = read(a, path), .gpu = std.mem.indexOf(u8, health.body, "\"gpu\":\"ok\"") != null };
}

fn read(a: std.mem.Allocator, path: []const u8) []const u8 {
    return std.Io.Dir.cwd().readFileAlloc(t.io, path, a, .limited(1 << 20)) catch "";
}

test "zn serve with nothing set answers, and the same again from the caches it left" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // (no SIGINT to send)
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(t.io, &buf)];
    try tmp.dir.createDirPath(t.io, "home/.zinc");
    const e2e = @import("e2e_test.zig");
    const dir = try e2e.modelDir(t.io, a, root);
    const port = try e2e.freePort();
    const first = try once(a, root, dir, port, 1);
    const second = try once(a, root, dir, port, 2);
    errdefer std.debug.print("first: {s}\nserve1.log:\n{s}\nsecond: {s}\nserve2.log:\n{s}\n", .{ first.text, first.log, second.text, second.log });
    try t.expectEqualStrings(first.text, second.text);
    try t.expectEqual(first.gpu, second.gpu);
    if (!first.gpu) return;
    // what only runs outside of the tests' own binary did run
    try t.expect(std.mem.indexOf(u8, first.log, "kernels: ") != null);
    try tmp.dir.access(t.io, "home/.zinc/cache", .{});
}
