//! zn doctor about the server that runs now: what it says of its own card and fallbacks (/health),
//! and whether a whole picture fits beside what it holds.
const std = @import("std");
const whole = @import("../../engine/vision/vision_gpu.zig").whole_picture;

/// `h`: the server's /health; `free`: VRAM now (0: no card, or not known).
pub fn check(r: anytype, h: std.json.ObjectMap, free: u64) !void {
    const state = str(h, "gpu");
    if (std.mem.eql(u8, state, "retired")) {
        try r.line(.warn, "server", "it lost the graphics card ({s}) and runs on the CPU, much slower", .{str(h, "gpu_error")});
        try r.fix("zn stop, then zinc or zn serve; if it happens again, look at `journalctl -k` for the driver's own message (NVIDIA: Xid)", .{});
    } else if (std.mem.eql(u8, state, "ok")) {
        try r.line(.ok, "server", "it uses the graphics card", .{});
        if (free >= whole) {
            try r.line(.ok, "pictures", "{d} MiB of VRAM free: a picture at full detail fits ({d} MiB)", .{ free >> 20, whole >> 20 });
        } else if (free > 0) try r.line(.info, "pictures", "{d} MiB of VRAM free, a picture at full detail needs {d} MiB: the expert cache lends the rest for that time", .{ free >> 20, whole >> 20 });
    } else try r.line(.info, "server", "it runs on the CPU", .{});
    if (h.get("fallbacks")) |f| if (f == .array) for (f.array.items) |x| {
        const K = @import("../../server/api/status/fallbacks.zig").Kind;
        if (x == .string and !std.mem.eql(u8, x.string, K.gpu_lost.text())) try r.line(if (std.mem.eql(u8, x.string, K.gpu_back.text())) .info else .warn, "server", "{s}", .{x.string});
    };
}

fn str(h: std.json.ObjectMap, k: []const u8) []const u8 {
    const v = h.get(k) orelse return "";
    return if (v == .string) v.string else "";
}

test "doctor: the running server's card, room for a picture, and its fallbacks" {
    const t = std.testing;
    const Fake = struct {
        w: std.Io.Writer.Allocating,
        warns: usize = 0,
        fn line(f: *@This(), lv: @import("doctor_check.zig").Level, what: []const u8, comptime fmt: []const u8, args: anytype) !void {
            f.warns += @intFromBool(lv == .warn);
            try f.w.writer.print("{s}: " ++ fmt ++ "\n", .{what} ++ args);
        }
        fn fix(f: *@This(), comptime fmt: []const u8, args: anytype) !void {
            try f.w.writer.print(fmt ++ "\n", args);
        }
    };
    for ([_]struct { []const u8, u64, usize, []const u8 }{
        .{ "{\"gpu\":\"ok\",\"fallbacks\":[]}", 2 << 30, 0, "2048 MiB of VRAM free: a picture at full detail fits" },
        .{ "{\"gpu\":\"ok\"}", 300 << 20, 0, "the expert cache lends the rest" },
        .{ "{\"gpu\":\"retired\",\"gpu_error\":\"GpuSyncFailed\"}", 0, 1, "lost the graphics card (GpuSyncFailed)" },
        .{ "{\"gpu\":\"none\",\"fallbacks\":[\"Read with less detail.\"]}", 0, 1, "Read with less detail." },
    }) |c| {
        const v = try std.json.parseFromSlice(std.json.Value, t.allocator, c[0], .{});
        defer v.deinit();
        var f: Fake = .{ .w = .init(t.allocator) };
        defer f.w.deinit();
        try check(&f, v.value.object, c[1]);
        try t.expectEqual(c[2], f.warns);
        try t.expect(std.mem.indexOf(u8, f.w.written(), c[3]) != null);
    }
}
