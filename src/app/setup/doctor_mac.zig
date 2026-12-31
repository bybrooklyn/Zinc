//! `zn doctor`'s machine section on macOS: the chip, the kernels it runs, unified memory,
//! the Metal device, and what of the memory Zinc may take (placement_mac.zig).
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
const os = @import("../../operating_systems/os.zig");
const kern = @import("../../engine/hardware/cpu/kern.zig");
const hal = @import("../../engine/hardware/hal.zig");
const pm = @import("../../engine/memory_planner/placement_mac.zig");
const qwen4 = @import("../../engine/memory_planner/placement.zig").qwen4;

fn gib(b: u64) f64 {
    return @as(f64, @floatFromInt(b)) / (1 << 30);
}

/// The draft head that a Mac writes faster with (small_head.zig), if it is not where Zinc looks.
pub fn head(r: anytype, io: std.Io, a: std.mem.Allocator, home: []const u8, model_dir: []const u8) !void {
    const small = @import("../commands/make_models/small_head.zig");
    const l = try small.lack(io, a, home, model_dir) orelse return;
    try r.line(.warn, "draft head", "{s}", .{small.lackLine(l)});
}

/// r: doctor.zig's Report (line, fix).
pub fn machine(r: anytype) !void {
    var buf: [128]u8 = undefined;
    const chip = os.sysctlStr("machdep.cpu.brand_string", &buf) orelse "unknown chip";
    const p = os.sysctlInt("hw.perflevel0.physicalcpu") orelse 0;
    const e = os.sysctlInt("hw.perflevel1.physicalcpu") orelse 0;
    try r.line(.info, "CPU", "{s}, {d} performance + {d} efficiency cores", .{ chip, p, e });
    const k = kern.active();
    try r.line(if (k.isa == .i8mm or k.isa == .dot) .ok else .warn, "kernels", "expert kernels: {s} (NEON{s})", .{ @tagName(k.isa), switch (k.isa) {
        .i8mm => " + SDOT + SMMLA",
        .dot => " + SDOT",
        else => " only: slower",
    } });
    const m = os.macMem() orelse {
        try r.line(.warn, "RAM", "unknown (sysctl failed)", .{});
        return;
    };
    const pressure = switch (m.pressure) {
        1 => "normal",
        2 => "warning",
        4 => "critical",
        else => "unknown",
    };
    try r.line(if (m.pressure > 1) .warn else .ok, "RAM", "{d:.1} GiB unified, {d:.1} GiB available, pressure {s}", .{ gib(m.total), gib(m.avail), pressure });
    if (m.swap_used > 1 << 30) try r.line(.warn, "swap", "{d:.1} GiB in use: close apps before a long run", .{gib(m.swap_used)});
    var ws: u64 = 0;
    if (hal.metal and hal.Backend.init(0)) {
        const d = hal.Backend.info().?;
        const lim = @import("../../engine/hardware/apple/metal.zig").Backend.limits();
        ws = d.vram_total;
        try r.line(.ok, "GPU", "{s} (Apple family {d}), Metal working set {d:.1} GiB, largest buffer {d:.1} GiB", .{ d.nameSlice(), d.cc_major, gib(ws), gib(lim.max_buffer) });
        const now = @import("../../engine/hardware/apple/mac_pick.zig").pick(.{ .chip = chip, .total = m.total, .free = m.avail, .wired = m.wired, .pressure = m.pressure }, .auto);
        try r.line(.info, "answers", "written by the {s} if a model started now (docs/32 says when; --gpu off, --gpu 0 or \"mac_gpu\" in config.json decide by hand; `zn metal-check` tests the GPU)", .{if (now.gpu) "GPU" else "processor"});
    } else try r.line(.warn, "GPU", "no Metal device: everything runs on the CPU", .{});
    const pl = pm.plan(qwen4, .{ .ram = m.total, .working_set = ws }, 1 << 20, null);
    if (!pl.fits) {
        try r.line(.warn, "model", "Qwen4 needs {d:.1} GiB beside the {d:.0} that macOS and your programs keep: it does not fit here", .{ gib(pl.b.total), gib(pl.keep) });
        try r.fix("Zinc works on this Mac with a provider's model: zinc, then /providers", .{});
        return;
    }
    try r.line(.ok, "model", "Zinc takes at most {d:.1} GiB: {d:.1} are pages of the model file ({d:.1} of {d:.1} GiB of experts, the trunk), {d:.1} its own", .{ gib(pl.b.total), gib(pl.clean()), gib(pl.b.experts), gib(pl.b.experts_file), gib(pl.dirty()) });
    switch (pm.start(m.total, m.avail, null)) {
        .busy => |x| try r.line(.warn, "now", "{d:.1} GiB free, {d:.1} needed to start: close some programs", .{ gib(x.free), gib(x.need) }),
        else => {},
    }
}
