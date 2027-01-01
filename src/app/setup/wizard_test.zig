//! Tests of wizard.zig.
const std = @import("std");
const config = @import("../../config.zig");
const pool = @import("../../engine/hardware/pool.zig");
const setup = @import("setup.zig");
const wizard = @import("wizard.zig");
const Telemetry = wizard.Telemetry;
const DeviceMode = wizard.DeviceMode;
const max_gpus = wizard.max_gpus;
const schema_version = wizard.schema_version;
const SavedConfig = wizard.SavedConfig;
const parseOrdinals = wizard.parseOrdinals;
const parseConfig = wizard.parseConfig;
const formatConfig = wizard.formatConfig;
const configProblem = wizard.configProblem;
const startupProblem = wizard.startupProblem;
const mergeOld = wizard.mergeOld;
const mergeJson = wizard.mergeJson;
const parseChoice = wizard.parseChoice;
const badSetupArg = wizard.badSetupArg;
const driverOrdinals = wizard.driverOrdinals;

test {
    _ = @import("gpu_saved.zig");
    // tests of CLI files root.zig does not export
    _ = setup;
    _ = @import("setup_steps.zig");
    _ = @import("../commands/server/load.zig");
}

test "configProblem names the path and is null for a good or missing config" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var hb: [512]u8 = undefined;
    const home = hb[0..try tmp.dir.realPath(io, &hb)];
    var mb: [1024]u8 = undefined;
    try std.testing.expect(configProblem(io, home, &mb) == null);
    const dir = config.dataDirName(io, home); // "zinc" on Windows (home is %LOCALAPPDATA%)
    var fb: [64]u8 = undefined;
    const file = try std.fmt.bufPrint(&fb, "{s}/config.json", .{dir});
    try tmp.dir.createDirPath(io, dir);
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "{\"version\": 2}" });
    try std.testing.expect(configProblem(io, home, &mb) == null);
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "{\"version\": 99}" });
    const m = configProblem(io, home, &mb) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, m, file) != null and std.mem.indexOf(u8, m, "newer zn") != null);
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "{,}" });
    try std.testing.expect(configProblem(io, home, &mb) != null);
    // at startup the same damage is said with its path, and that defaults hold (audit)
    const sm = startupProblem(io, home, &mb) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, sm, file) != null and std.mem.indexOf(u8, sm, "not valid JSON") != null and std.mem.indexOf(u8, sm, "defaults") != null);
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "{\"version\": 2}" });
    try std.testing.expect(startupProblem(io, home, &mb) == null);
    try tmp.dir.deleteFile(io, file);
    try std.testing.expect(startupProblem(io, home, &mb) == null);
}

test "save: a config we cannot read or from a newer zinc is refused, not replaced" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const new = "{\"version\": 2, \"host\": \"127.0.0.1\"}";
    try std.testing.expectError(error.BadConfig, mergeOld(a, "{\"host\": \"0.0.0.0\",}", new));
    try std.testing.expectError(error.BadConfig, mergeOld(a, "[1]", new));
    try std.testing.expectError(error.NewerConfig, mergeOld(a, "{\"version\": 99, \"api_key\": \"k\"}", new));
    try std.testing.expectEqualStrings(new, try mergeOld(a, " \n", new));
    const m = try mergeOld(a, "{\"api_key\": \"k\", \"version\": 1}", new);
    try std.testing.expect(std.mem.indexOf(u8, m, "api_key") != null);
}

test "wizard picks become the driver's numbers, with whose they are; a card without a driver is refused" {
    const dev = struct {
        fn of(v: pool.Vendor, o: u32) pool.GpuDevice {
            return .{ .vendor = v, .ordinal = o, .name = @splat(0), .vram_total = 0, .vram_free = 0 };
        }
    }.of;
    var gpus = [_]pool.GpuDevice{ dev(.nvidia_cuda, 0), dev(.nvidia_cuda, 2), dev(.amd_rocm, 0), dev(.vulkan, 1) };
    @memcpy(gpus[3].name[0..13], "AMD RX 7800XT");
    var c = parseChoice("1", 3).?;
    try std.testing.expect(driverOrdinals(&c, &gpus));
    try std.testing.expectEqual(@as(c_int, 2), c.gpu_ordinal);
    var r = parseChoice("2", 3).?;
    try std.testing.expect(!driverOrdinals(&r, &gpus));
    var v = parseChoice("3", 4).?;
    try std.testing.expect(driverOrdinals(&v, &gpus));
    try std.testing.expect(v.gpu_ordinal == 1 and v.gpu_api == .vulkan);
    try std.testing.expectEqualStrings("AMD RX 7800XT", v.gpuName());
    var buf: [2048]u8 = undefined;
    const back = parseConfig(try formatConfig(&buf, v));
    try std.testing.expect(back.gpu_ordinal == 1 and back.gpu_api == .vulkan);
    try std.testing.expectEqualStrings("AMD RX 7800XT", back.gpuName());
    var both = parseChoice("0,3", 4).?; // two drivers at once: no
    try std.testing.expect(!driverOrdinals(&both, &gpus));
    // "choose for me" forgets the card
    var auto = v;
    auto.n_ordinals = 0;
    try std.testing.expect(std.mem.indexOf(u8, try formatConfig(&buf, auto), "\"gpu_name\": null") != null);
}

test "config: current format round trip" {
    var cfg = parseChoice("2,0", 3).?;
    cfg.ascii_only = true;
    cfg.ctx = 131072;
    var buf: [512]u8 = undefined;
    const back = parseConfig(try formatConfig(&buf, cfg));
    try std.testing.expectEqual(@as(u8, schema_version), back.version);
    try std.testing.expectEqual(DeviceMode.multi_gpu, back.mode);
    try std.testing.expectEqualSlices(c_int, &.{ 2, 0 }, back.gpus());
    try std.testing.expectEqual(@as(c_int, 2), back.gpu_ordinal);
    try std.testing.expect(back.ascii_only and !back.cpu_only);
    try std.testing.expectEqual(@as(usize, 131072), back.ctx);
    cfg.host = .{ 0, 0, 0, 0 };
    cfg.tailscale = true;
    cfg.tailscale_owner = false;
    cfg.telemetry = .on;
    cfg.telemetry_asked = true;
    try std.testing.expect(cfg.setExperts("/x/\"e\".q4x"));
    cfg.mtp = .off;
    cfg.ram_mib = 24576;
    const more = parseConfig(try formatConfig(&buf, cfg));
    try std.testing.expectEqual([4]u8{ 0, 0, 0, 0 }, more.host);
    try std.testing.expect(more.tailscale and !more.tailscale_owner and back.tailscale_owner and more.mtp == .off and more.ram_mib == 24576 and more.vram_mib == 0);
    try std.testing.expect(more.vram_keep_mib == null and more.expert_cache_max_mib == null);
    cfg.vram_keep_mib = 3072;
    cfg.expert_cache_max_mib = 0; // no VRAM expert cache at all: a value, not unset
    const knobs = parseConfig(try formatConfig(&buf, cfg));
    try std.testing.expect(knobs.vram_keep_mib.? == 3072 and knobs.expert_cache_max_mib.? == 0);
    try std.testing.expectEqualStrings("/x/\"e\".q4x", more.experts());
    try std.testing.expectEqual(Telemetry.on, more.telemetry);
    try std.testing.expect(more.telemetry_asked);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const m = try mergeJson(arena.allocator(), "{\"other\": 1, \"ctx\": 5}", "{\"ctx\": 7}");
    try std.testing.expect(std.mem.indexOf(u8, m, "\"other\": 1") != null and std.mem.indexOf(u8, m, "\"ctx\": 7") != null);
    const all = parseConfig(try formatConfig(&buf, parseChoice("a", 2).?));
    try std.testing.expectEqual(DeviceMode.multi_gpu, all.mode);
    try std.testing.expectEqual(@as(usize, 0), all.gpus().len);
    try std.testing.expect(parseConfig(try formatConfig(&buf, parseChoice("c", 2).?)).cpu_only);
}

test "config: old string format still reads" {
    const one = parseConfig("{\n  \"device_mode\": \"single_gpu\",\n  \"gpu_ordinals\": \"1\",\n  \"ascii_only\": true,\n  \"ctx\": 32768\n}\n");
    try std.testing.expectEqual(@as(u8, 0), one.version);
    try std.testing.expectEqual(@as(c_int, 1), one.gpu_ordinal);
    try std.testing.expect(one.ascii_only);
    try std.testing.expectEqual(@as(usize, 32768), one.ctx);
    const all = parseConfig("{\"device_mode\": \"multi_gpu\", \"gpu_ordinals\": \"all\", \"ascii_only\": false, \"ctx\": 0}");
    try std.testing.expectEqual(DeviceMode.multi_gpu, all.mode);
    try std.testing.expectEqual(@as(usize, 0), all.gpus().len);
    const cpu = parseConfig("{\"device_mode\": \"cpu\", \"gpu_ordinals\": \"\", \"ascii_only\": false, \"ctx\": 0}");
    try std.testing.expect(cpu.cpu_only);
    // stray text the old wizard saved as-is: ignored, not device 0 by accident of parsing
    const junk = parseConfig("{\"device_mode\": \"single_gpu\", \"gpu_ordinals\": \"x\", \"ctx\": -5}");
    try std.testing.expectEqual(@as(usize, 0), junk.gpus().len);
    try std.testing.expectEqual(@as(usize, 0), junk.ctx);
}

test "config: bad files and answers" {
    try std.testing.expectEqual(DeviceMode.auto, parseConfig("not json").mode);
    try std.testing.expectEqual(DeviceMode.auto, parseConfig("[1,2]").mode);
    try std.testing.expect(!parseConfig("{\"version\": 3, \"device_mode\": \"cpu\"}").cpu_only);
    try std.testing.expect(!parseConfig("{\"version\": -1, \"device_mode\": \"cpu\"}").cpu_only);
    // a "cpu" string elsewhere no longer means CPU-only
    try std.testing.expect(!parseConfig("{\"device_mode\": \"single_gpu\", \"note\": \"cpu\"}").cpu_only);
    try std.testing.expectEqual(@as(usize, 0), parseConfig("{\"gpu_ordinals\": [0, -1]}").gpus().len);
    try std.testing.expectEqual(@as(usize, 0), parseConfig("{\"gpu_ordinals\": [99999999999]}").gpus().len);
    try std.testing.expect(parseChoice("2", 2) == null);
    try std.testing.expect(parseChoice("x", 2) == null);
    try std.testing.expect(parseChoice("0,0", 2) == null);
    try std.testing.expect(parseChoice("1\"}", 2) == null);
    try std.testing.expectEqual(@as(c_int, 1), parseChoice("1", 2).?.gpu_ordinal);
}

test "setup/wizard/devices: an unknown flag names the flag, shows usage, exits nonzero" {
    const testing = std.testing;
    for ([_][]const u8{ "setup", "wizard", "devices" }) |cmd| {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        const code = try badSetupArg(cmd, &.{"--bogus"}, &out.writer);
        try testing.expectEqual(@as(usize, @backingInt(@import("../../config.zig").ExitCode.usage)), code.?);
        var mb: [64]u8 = undefined;
        const want = try std.fmt.bufPrint(&mb, "zn {s}: unknown flag '--bogus'\n", .{cmd});
        try testing.expect(std.mem.indexOf(u8, out.written(), want) != null);
        try testing.expect(std.mem.indexOf(u8, out.written(), "usage: zn ") != null);
    }
    // known flags still pass (including the internal --web handover)
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expect(try badSetupArg("setup", &.{ "--yes", "--web", "--port", "9090" }, &out.writer) == null);
    // --port without --web is a usage error
    var out2: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out2.deinit();
    const c2 = try badSetupArg("setup", &.{ "--port", "9000" }, &out2.writer);
    try testing.expectEqual(@as(usize, @backingInt(@import("../../config.zig").ExitCode.usage)), c2.?);
}

test "config: ordinal limits, spaced choices and the experts cap" {
    const testing = std.testing;
    var cfg: SavedConfig = .{};
    try testing.expect(parseOrdinals(&cfg, " 1 , 2 "));
    try testing.expectEqualSlices(c_int, &.{ 1, 2 }, cfg.gpus());
    for ([_][]const u8{ "1,1", "-1", "99999999999999999999", "1,", ",1", "1,,2" }) |bad| {
        try testing.expect(!parseOrdinals(&cfg, bad));
        try testing.expectEqual(@as(usize, 0), cfg.gpus().len);
    }
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    for (0..max_gpus) |i| try aw.writer.print("{s}{d}", .{ if (i > 0) "," else "", i });
    try testing.expect(parseOrdinals(&cfg, aw.written()));
    try testing.expectEqual(@as(usize, max_gpus), cfg.gpus().len);
    try aw.writer.print(",{d}", .{max_gpus});
    try testing.expect(!parseOrdinals(&cfg, aw.written()));
    try testing.expectEqual(@as(usize, 0), cfg.gpus().len);
    try testing.expectEqual(DeviceMode.multi_gpu, parseChoice(" 0 , 1 ", 2).?.mode);
    try testing.expect(parseChoice("", 0).?.cpu_only);
    try testing.expectEqual(DeviceMode.single_gpu, parseChoice("", 1).?.mode);
    try testing.expect(parseChoice("c", 0).?.cpu_only);
    var full: [256]u8 = @splat('x');
    try testing.expect(cfg.setExperts(&full));
    try testing.expectEqual(@as(usize, 256), cfg.experts().len);
    var over: [257]u8 = @splat('y');
    try testing.expect(!cfg.setExperts(&over));
    try testing.expectEqual(@as(usize, 256), cfg.experts().len);
    try testing.expect(cfg.setExperts(""));
    try testing.expectEqual(@as(usize, 0), cfg.experts().len);
}

test "config: version gate and bad field types keep defaults, not neighbours" {
    const testing = std.testing;
    const v1 = parseConfig("{\"version\": 1, \"device_mode\": \"cpu\", \"ctx\": 64}");
    try testing.expectEqual(@as(u8, 1), v1.version);
    try testing.expect(v1.cpu_only);
    try testing.expectEqual(@as(usize, 64), v1.ctx);
    for ([_][]const u8{
        "{\"version\": 0, \"device_mode\": \"cpu\", \"ctx\": 64}",
        "{\"version\": \"2\", \"device_mode\": \"cpu\", \"ctx\": 64}",
    }) |raw| {
        const c = parseConfig(raw);
        try testing.expectEqual(DeviceMode.auto, c.mode);
        try testing.expect(!c.cpu_only and c.ctx == 0);
    }
    const odd = parseConfig("{\"device_mode\": \"bogus\", \"ctx\": 9, \"ram_mib\": -1, \"vram_mib\": -2, \"vram_keep_mib\": -3, \"expert_cache_max_mib\": 5, \"gpu_ordinals\": [1, 1], \"host\": \"999.1.1.1\"}");
    try testing.expectEqual(DeviceMode.auto, odd.mode);
    try testing.expectEqual(@as(usize, 9), odd.ctx);
    try testing.expect(odd.ram_mib == 0 and odd.vram_mib == 0);
    try testing.expect(odd.vram_keep_mib == null and odd.expert_cache_max_mib.? == 5);
    try testing.expectEqual(@as(usize, 0), odd.gpus().len);
    try testing.expectEqual(@as(c_int, 0), odd.gpu_ordinal);
    try testing.expectEqual([4]u8{ 127, 0, 0, 1 }, odd.host);
    try testing.expectEqual(@as(usize, 0), parseConfig("{\"ctx\": 1.5}").ctx);
    var tiny: [8]u8 = undefined;
    try testing.expectError(error.WriteFailed, formatConfig(&tiny, .{}));
}

test "setup args: --port needs --web and a value fitting u16" {
    const testing = std.testing;
    const usage_code = @as(usize, @backingInt(@import("../../config.zig").ExitCode.usage));
    for ([_]struct { args: []const []const u8 }{
        .{ .args = &.{"--port"} },
        .{ .args = &.{ "--web", "--port" } },
        .{ .args = &.{ "--web", "--port", "abc" } },
        .{ .args = &.{ "--web", "--port", "65536" } },
        .{ .args = &.{ "--web", "--port", "9090", "extra" } },
    }) |c| {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try testing.expectEqual(usage_code, (try badSetupArg("setup", c.args, &out.writer)).?);
    }
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expect(try badSetupArg("setup", &.{ "--yes", "--list", "--web", "--port", "0" }, &out.writer) == null);
    try testing.expect(try badSetupArg("setup", &.{ "--port", "9090", "--web" }, &out.writer) == null);
}
