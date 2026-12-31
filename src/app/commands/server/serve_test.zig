//! Tests of serve.zig.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const engine = @import("../../../engine/models/qwen4/model.zig");
const config = @import("../../../config.zig");
const hal = @import("../../../engine/hardware/hal.zig");
const vram_knobs = @import("vram_knobs.zig");
const serve_zig = @import("serve.zig");
const defaultUiDir = serve_zig.defaultUiDir;
const badFlag = serve_zig.badFlag;
const run = serve_zig.run;
const unlinkIfOurs = serve_zig.unlinkIfOurs;
const restartArgv = serve_zig.restartArgv;
const mirrorBorrow = serve_zig.mirrorBorrow;

test "switch variables: =0 and empty are off; --ctx 0 is refused" {
    try std.testing.expect(!config.onValue(null) and !config.onValue("0") and !config.onValue(""));
    try std.testing.expect(config.onValue("1"));
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    try std.testing.expectEqual(@as(u8, 1), try run(std.testing.io, std.testing.allocator, ar.allocator(), &.{ "--ctx", "0" }, &out.writer, &out.writer));
}

test "a pid file naming another server is left alone" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "p", .data = "2147483000\n" });
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&pb, ".zig-cache/tmp/{s}/p", .{tmp.sub_path}, 0);
    unlinkIfOurs(io, path);
    try tmp.dir.access(io, "p", .{});
    var mine: [32]u8 = undefined;
    try tmp.dir.writeFile(io, .{ .sub_path = "p", .data = try std.fmt.bufPrint(&mine, "{d}\n", .{libc.getpid()}) });
    unlinkIfOurs(io, path);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "p", .{}));
}

test "restart drops the flags the admin page owns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const argv = try restartArgv(arena.allocator(), "zn\x00serve\x00--ctx\x0032768\x00--port\x009000\x00--host\x000.0.0.0\x00--mtp\x00x\x00--host=1.2.3.4\x00--ctx=9\x00", false);
    try std.testing.expectEqual(@as(usize, 4), argv.len);
    try std.testing.expectEqualStrings("--port", std.mem.span(argv[2].?));
    try std.testing.expectEqualStrings("9000", std.mem.span(argv[3].?));
    // for a lost card nothing changes
    const every = try restartArgv(arena.allocator(), "zn\x00serve\x00--ctx\x0032768\x00--host=1.2.3.4\x00", true);
    try std.testing.expectEqual(@as(usize, 5), every.len);
    try std.testing.expectEqualStrings("--host=1.2.3.4", std.mem.span(every[4].?));
}

test {
    _ = vram_knobs;
    _ = @import("serve_stop_test.zig");
    _ = @import("serve_cancel_test.zig");
    _ = @import("../../setup/gpu_back.zig");
    _ = @import("serve_conv_test.zig");
    _ = @import("serve_prefix_test.zig");
}

test "mirror borrowing: on where serve's adapter lends, =0 off, =1 on anywhere" {
    const c_env = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    const prev = std.c.getenv("ZINC_MIRROR_BORROW");
    var prev_buf: [9]u8 = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    const prev_s: ?[]const u8 = if (prev) |p| std.mem.span(p)[0..@min(8, std.mem.span(p).len)] else null;
    if (prev_s) |s| @memcpy(prev_buf[0..s.len], s);
    defer _ = blk: {
        if (prev_s != null) break :blk c_env.setenv("ZINC_MIRROR_BORROW", @as([*:0]const u8, @ptrCast(&prev_buf)), 1) else break :blk c_env.unsetenv("ZINC_MIRROR_BORROW");
    };
    _ = c_env.setenv("ZINC_MIRROR_BORROW", "0", 1);
    try std.testing.expect(!mirrorBorrow());
    _ = c_env.setenv("ZINC_MIRROR_BORROW", "1", 1);
    try std.testing.expect(mirrorBorrow());
    _ = c_env.unsetenv("ZINC_MIRROR_BORROW");
    try std.testing.expect(!mirrorBorrow()); // gen, chat: nothing would take the room back
    engine.placement.want.lends = true;
    defer engine.placement.want.lends = false;
    try std.testing.expectEqual(!hal.metal and !hal.hip and !hal.vulkan(), mirrorBorrow());
    _ = c_env.setenv("ZINC_MIRROR_BORROW", "0", 1);
    try std.testing.expect(!mirrorBorrow());
}

test "serve takes the shared-card VRAM flags (a bad value is named)" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    var out: std.Io.Writer.Allocating = .init(ar.allocator());
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(ar.allocator());
    defer err.deinit();
    // known flags with good values: the next one is the unknown
    try std.testing.expectEqual(@as(u8, 1), try run(std.testing.io, std.testing.allocator, ar.allocator(), &.{ "--vram-keep", "3G", "--expert-cache-max", "1024", "--bogus" }, &out.writer, &err.writer));
    try std.testing.expect(std.mem.indexOf(u8, err.written(), "unknown flag '--bogus'") != null);
    err.clearRetainingCapacity();
    _ = try run(std.testing.io, std.testing.allocator, ar.allocator(), &.{ "--vram-keep", "lots" }, &out.writer, &err.writer);
    try std.testing.expect(std.mem.indexOf(u8, err.written(), "--vram-keep") != null);
}

test "a bad flag is named, not a silent exit" {
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try std.testing.expectEqual(@as(u8, 2), badFlag(&w, "--prot", 2));
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "--prot") != null);
}

test "the default UI directory follows the data directory" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    // Windows: always %LOCALAPPDATA%/zinc (config.dataDirName), no dot and no legacy .q4z
    if (@import("builtin").os.tag == .windows) return std.testing.expect(std.mem.endsWith(u8, try defaultUiDir(io, a, home), "/zinc/ui"));
    try std.testing.expect(std.mem.endsWith(u8, try defaultUiDir(io, a, home), "/.zinc/ui"));
    try tmp.dir.createDirPath(io, ".q4z");
    try std.testing.expect(std.mem.endsWith(u8, try defaultUiDir(io, a, home), "/.q4z/ui"));
    try tmp.dir.createDirPath(io, ".zinc");
    try std.testing.expect(std.mem.endsWith(u8, try defaultUiDir(io, a, home), "/.zinc/ui"));
}

test "serve: an unknown flag names the flag, shows usage, exits nonzero" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    var out: std.Io.Writer.Allocating = .init(ar.allocator());
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(ar.allocator());
    defer err.deinit();
    const code = try run(std.testing.io, std.testing.allocator, ar.allocator(), &.{"--bogus"}, &out.writer, &err.writer);
    try std.testing.expectEqual(@as(u8, 1), code);
    try std.testing.expect(std.mem.indexOf(u8, err.written(), "zn serve: unknown flag '--bogus'\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, err.written(), "zn serve --help") != null);
}
