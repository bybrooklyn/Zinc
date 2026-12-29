//! What a Vulkan device says about itself (vulkan_facts.c), and what people want to know of it:
//! the name on the box, the driver in words, whether it has memory of its own.
const std = @import("std");

pub const max_heaps = 16;

/// vulkan_facts.c VkFacts
pub const Facts = extern struct {
    name: [256]u8 = @splat(0),
    driver: [256]u8 = @splat(0),
    info: [256]u8 = @splat(0),
    vendor: u32 = 0,
    device: u32 = 0,
    type: u32 = 0, // VkPhysicalDeviceType
    driver_id: u32 = 0, // VkDriverId
    driver_version: u32 = 0,
    api: u32 = 0,
    n_heaps: u32 = 0,
    has_budget: u32 = 0,
    size: [max_heaps]u64 = @splat(0),
    budget: [max_heaps]u64 = @splat(0),
    usage: [max_heaps]u64 = @splat(0),
    local: [max_heaps]u32 = @splat(0),
    visible: [max_heaps]u32 = @splat(0),
    max_alloc: u64 = 0, // the largest allocation it states

    pub fn rawName(f: *const Facts) []const u8 {
        return std.mem.sliceTo(&f.name, 0);
    }
    pub fn amd(f: *const Facts) bool {
        return f.vendor == 0x1002;
    }
    /// A chip whose memory is the PC's RAM.
    pub fn sharesRam(f: *const Facts) bool {
        return f.type == 1;
    }
    pub fn maker(f: *const Facts) Driver {
        return switch (f.driver_id) {
            1 => .amd_own,
            2 => .amdvlk,
            3 => .radv,
            else => .other,
        };
    }
    /// 26.3 of "Mesa 26.3.2-arch3.2"; null for other drivers.
    pub fn mesa(f: *const Facts) ?[2]u32 {
        const s = std.mem.sliceTo(&f.info, 0);
        const i = std.mem.indexOf(u8, s, "Mesa ") orelse return null;
        var it = std.mem.tokenizeAny(u8, s[i + 5 ..], ".- (");
        const a = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
        return .{ a, std.fmt.parseInt(u32, it.next() orelse "0", 10) catch 0 };
    }
    /// Memory that counts and what is free of it (vulkan_facts.c count_mem).
    pub fn memory(f: *const Facts) struct { free: u64, total: u64 } {
        if (comptime @import("../hal.zig").metal) return .{ .free = 0, .total = 0 }; // (no Vulkan in that program)
        var free: u64 = 0;
        var total: u64 = 0;
        zinc_vk_count(f, &free, &total);
        return .{ .free = free, .total = total };
    }
    /// Of the card's own memory, what the CPU can map: all of it with resizable BAR.
    pub fn mapped(f: *const Facts) u64 {
        var n: u64 = 0;
        for (0..f.n_heaps) |i| if (f.visible[i] != 0) {
            n += f.size[i];
        };
        return n;
    }
};

pub const Driver = enum { radv, amdvlk, amd_own, other };

extern "c" fn zinc_vk_count(f: *const Facts, free: *u64, total: *u64) void;
extern "c" fn zinc_vk_facts_size() usize;
extern "c" fn zinc_vk_facts(ordinal: c_int, out: *Facts) bool;
extern "c" fn zinc_vk_trouble(old: *Facts) c_int;
extern "c" fn zinc_vk_buffer_types(f: *const Facts, flags: [*]const u32, heaps: [*]const u32, n: u32, bytes: u64, out: *[8]u32) c_int;

/// Device `ordinal`'s facts (-1: the one in use).
pub fn of(ordinal: c_int) ?Facts {
    var f: Facts = undefined;
    return if (zinc_vk_facts(ordinal, &f)) f else null;
}

/// Why Vulkan has no device.
pub const Trouble = enum(c_int) { none, no_loader, no_driver, too_old };
pub fn trouble(old: *Facts) Trouble {
    return @fromBackingInt(@intCast(zinc_vk_trouble(old)));
}

/// The name a person knows, from a driver's: "AMD Radeon RX 7800 XT" of "AMD Radeon RX 7800 XT
/// (RADV NAVI32)", "AMD Radeon 780M" of "AMD Ryzen 7 7840U w/ Radeon 780M Graphics (RADV PHOENIX)",
/// "AMD Radeon in the Ryzen 7 9700X" of a processor's own name.
pub fn niceName(buf: *[128]u8, raw: []const u8) []const u8 {
    var tmp: [256]u8 = undefined;
    var n: usize = 0;
    const chip = if (std.mem.indexOf(u8, raw, "(RADV ")) |i| raw[i + 6 .. std.mem.indexOfScalarPos(u8, raw, i, ')') orelse raw.len] else "";
    const cut = if (chip.len > 0) raw[0..std.mem.indexOf(u8, raw, "(RADV ").?] else raw;
    var i: usize = 0;
    while (i < cut.len and n < tmp.len) { // without the marks
        const mark = for ([_][]const u8{ "(TM)", "(R)", "(tm)", "\u{2122}", "\u{ae}" }) |m| {
            if (std.mem.startsWith(u8, cut[i..], m)) break m.len;
        } else 0;
        if (mark > 0) {
            i += mark;
            continue;
        }
        tmp[n] = cut[i];
        n += 1;
        i += 1;
    }
    var s = std.mem.trim(u8, tmp[0..n], " ");
    var w: std.Io.Writer = .fixed(buf);
    const amd = std.ascii.startsWithIgnoreCase(s, "AMD") or std.ascii.startsWithIgnoreCase(s, "Radeon") or chip.len > 0;
    if (!amd) {
        w.writeAll(s[0..@min(s.len, buf.len)]) catch {};
        return w.buffered();
    }
    if (std.mem.lastIndexOf(u8, s, "Radeon")) |at| {
        s = s[at..];
        if (std.mem.endsWith(u8, s, " Graphics")) s = s[0 .. s.len - 9];
        w.print("AMD {s}", .{s}) catch {};
        if (std.mem.eql(u8, s, "Radeon") and chip.len > 0) w.print(" ({s})", .{chip}) catch {};
    } else if (std.ascii.findIgnoreCase(s, "ryzen")) |at| {
        s = s[at..];
        for ([_][]const u8{ "-Core", " with ", " w/" }) |end| if (std.mem.indexOf(u8, s, end)) |e| {
            s = s[0..e];
            if (end[0] == '-') s = s[0 .. std.mem.lastIndexOfScalar(u8, s, ' ') orelse s.len]; // the "8" of "8-Core"
        };
        w.print("AMD Radeon in the {s}", .{s}) catch {};
    } else w.print("AMD Radeon ({s})", .{if (chip.len > 0) chip else s}) catch {};
    return w.buffered();
}

/// The driver in words: "RADV, Mesa 26.3.2", "AMDVLK 2025.Q2.1", "AMD's driver 26.1.1".
pub fn driverText(buf: []u8, f: *const Facts) []const u8 {
    const info = std.mem.sliceTo(&f.info, 0);
    const short = std.mem.trim(u8, info[0 .. std.mem.indexOfAny(u8, info, "(-") orelse info.len], " ");
    return switch (f.maker()) {
        .radv => std.fmt.bufPrint(buf, "RADV, {s}", .{short}),
        .amdvlk => std.fmt.bufPrint(buf, "AMDVLK {s}", .{short}),
        .amd_own => std.fmt.bufPrint(buf, "AMD's driver {s}", .{short}),
        .other => std.fmt.bufPrint(buf, "{s} {s}", .{ std.mem.sliceTo(&f.driver, 0), info }),
    } catch short;
}

const t = std.testing;
const GiB: u64 = 1 << 30;

test "a card's name as people know it" {
    var b: [128]u8 = undefined;
    for ([_][2][]const u8{
        .{ "AMD Radeon RX 7800 XT (RADV NAVI32)", "AMD Radeon RX 7800 XT" },
        .{ "AMD Radeon RX 6950 XT", "AMD Radeon RX 6950 XT" },
        .{ "AMD Radeon 780M Graphics", "AMD Radeon 780M" },
        .{ "AMD Ryzen 7 7840U w/ Radeon 780M Graphics (RADV PHOENIX)", "AMD Radeon 780M" },
        .{ "AMD RYZEN AI MAX+ 395 w/ Radeon 8060S (RADV STRIX_HALO)", "AMD Radeon 8060S" },
        .{ "AMD Radeon(TM) 8060S Graphics", "AMD Radeon 8060S" },
        .{ "AMD Ryzen 7 9700X 8-Core Processor (RADV RAPHAEL_MENDOCINO)", "AMD Radeon in the Ryzen 7 9700X" },
        .{ "AMD Radeon Graphics (RADV RENOIR)", "AMD Radeon (RENOIR)" },
        .{ "AMD Unknown (RADV NAVI48)", "AMD Radeon (NAVI48)" },
        .{ "NVIDIA GeForce RTX 3070 Ti", "NVIDIA GeForce RTX 3070 Ti" },
        .{ "Intel(R) Arc(TM) A770 Graphics (DG2)", "Intel Arc A770 Graphics (DG2)" },
    }) |x| try t.expectEqualStrings(x[1], niceName(&b, x[0]));
}

test "a very long name does not overflow" {
    var b: [128]u8 = undefined;
    const long: [255]u8 = @splat('x');
    try t.expect(niceName(&b, &long).len <= 128);
    try t.expect(niceName(&b, "AMD Radeon " ++ long[0..200]).len <= 128);
}

/// Heaps as {size, budget, the GPU's own, mapped by the CPU}, in GiB.
pub fn made(name: []const u8, shares: bool, driver_id: u32, info: []const u8, heaps: []const struct { f64, f64, bool, bool }) Facts {
    var f: Facts = .{ .vendor = 0x1002, .type = if (shares) 1 else 2, .driver_id = driver_id, .api = (1 << 22) | (4 << 12), .has_budget = 1, .n_heaps = @intCast(heaps.len) };
    @memcpy(f.name[0..name.len], name);
    @memcpy(f.info[0..info.len], info);
    for (heaps, 0..) |h, i| {
        f.size[i] = @intFromFloat(h[0] * GiB);
        f.budget[i] = @intFromFloat(h[1] * GiB);
        f.local[i] = @intFromBool(h[2]);
        f.visible[i] = @intFromBool(h[3]);
    }
    return f;
}

/// What cards answered on other people's PCs (their vulkaninfo, posted in public): heap sizes and
/// budgets are theirs; which heap the CPU maps is given only where they said so.
pub const seen = struct {
    /// Windows, BIOS set to 96 GB for the chip (llama.cpp issue 16832). The shared heap was left out
    /// there: its 16 are ours.
    pub fn strix96() Facts {
        return made("AMD Radeon(TM) 8060S Graphics", true, 1, "", &.{ .{ 32, 30.4, true, false }, .{ 16, 15.2, false, false }, .{ 64, 60.8, true, true } });
    }
    /// Linux, 96 GB of RAM (the same issue).
    pub fn r780m() Facts {
        return made("AMD Radeon 780M Graphics", true, 2, "2025.Q2.1 (LLPC)", &.{ .{ 29.30, 27.84, false, false }, .{ 58.61, 55.68, true, true } });
    }
    /// Windows without resizable BAR (llama.cpp issue 30888).
    pub fn rx6950() Facts {
        return made("AMD Radeon RX 6950 XT", false, 1, "", &.{ .{ 15.73, 14.9, true, false }, .{ 15.92, 15.1, false, false }, .{ 0.25, 0.23, true, true } });
    }
    /// RADV, a BAR of 8 GiB of 32 (RustingStrata issue 419).
    pub fn mi50() Facts {
        return made("AMD Instinct MI50 (RADV VEGA20)", false, 3, "Mesa 26.2.8", &.{ .{ 24, 24, true, false }, .{ 3.88, 3.88, false, false }, .{ 8, 8, true, true } });
    }
    /// The chip beside an RTX 3070 Ti in the PC this is written on, 30 GB of RAM.
    pub fn r610m() Facts {
        return made("AMD Ryzen 7 9700X 8-Core Processor (RADV RAPHAEL_MENDOCINO)", true, 3, "Mesa 26.3.2-arch3.2", &.{ .{ 5.23, 5.22, false, false }, .{ 10.47, 10.44, true, true } });
    }
};

fn gib(x: u64) f64 {
    return @as(f64, @floatFromInt(x)) / GiB;
}

test "memory that counts, on heaps real cards reported" {
    if (comptime @import("../hal.zig").metal) return error.SkipZigTest; // (no Vulkan in that program)
    try t.expectEqual(@sizeOf(Facts), zinc_vk_facts_size());
    // both parts of what the BIOS gives the chip, and the RAM it shares (the largest alone: 64)
    try t.expectApproxEqAbs(@as(f64, 112), gib(seen.strix96().memory().total), 0.01);
    try t.expectApproxEqAbs(@as(f64, 106.4), gib(seen.strix96().memory().free), 0.01);
    try t.expectApproxEqAbs(@as(f64, 87.91), gib(seen.r780m().memory().total), 0.01);
    try t.expectApproxEqAbs(@as(f64, 15.7), gib(seen.r610m().memory().total), 0.01);
    // a card: its own memory, neither the 256 MB window nor the PC's
    try t.expectApproxEqAbs(@as(f64, 15.73), gib(seen.rx6950().memory().total), 0.01);
    try t.expectApproxEqAbs(@as(f64, 32), gib(seen.mi50().memory().total), 0.01);
    try t.expectApproxEqAbs(@as(f64, 0.25), gib(seen.rx6950().mapped()), 0.01);
    // what others use is not free
    var f = seen.rx6950();
    f.usage[0] = 3 * GiB;
    try t.expectApproxEqAbs(@as(f64, 11.9), gib(f.memory().free), 0.01);
    f.usage[0] = 20 * GiB; // over budget: nothing free, no wrap
    try t.expectEqual(@as(u64, 0), f.memory().free);
}

test "a card with only a small heap of its own still counts it" {
    if (comptime @import("../hal.zig").metal) return error.SkipZigTest; // (no Vulkan in that program)
    const f = made("AMD Radeon", false, 3, "Mesa 26.1", &.{ .{ 0.5, 0.5, true, true }, .{ 8, 8, false, false } });
    try t.expectApproxEqAbs(@as(f64, 0.5), gib(f.memory().total), 0.01);
}

test "buffers go to the card's memory first, then to its second heap, and to shared RAM only on a chip" {
    if (comptime @import("../hal.zig").metal) return error.SkipZigTest; // (no Vulkan in that program)
    // types as AMD's drivers list them: local; host; local and mapped; host, cached; an uncached kind for debugging
    const flags = [_]u32{ 1, 6, 7, 14, 0xc7 };
    var o: [8]u32 = undefined;
    const mi = seen.mi50();
    const hm = [_]u32{ 0, 1, 2, 1, 2 };
    try t.expectEqual(@as(c_int, 2), zinc_vk_buffer_types(&mi, &flags, &hm, 5, GiB, &o));
    try t.expectEqualSlices(u32, &.{ 0, 2 }, o[0..2]);
    var full = mi;
    full.usage[0] = 24 * GiB; // the first heap is full: the second one comes first
    try t.expectEqual(@as(c_int, 2), zinc_vk_buffer_types(&full, &flags, &hm, 5, GiB, &o));
    try t.expectEqualSlices(u32, &.{ 2, 0 }, o[0..2]);
    // no resizable BAR: never the window
    const rx = seen.rx6950();
    try t.expectEqual(@as(c_int, 1), zinc_vk_buffer_types(&rx, &flags, &hm, 5, 1 << 20, &o));
    try t.expectEqual(@as(u32, 0), o[0]);
    // a chip that shares the RAM: the host's part after its own, not the cached kind
    var chip = seen.r610m();
    const hc = [_]u32{ 1, 0, 1, 0, 1 };
    try t.expectEqual(@as(c_int, 3), zinc_vk_buffer_types(&chip, &flags, &hc, 5, GiB, &o));
    try t.expectEqualSlices(u32, &.{ 0, 2, 1 }, o[0..3]);
    chip.usage[1] = 10 * GiB;
    try t.expectEqual(@as(c_int, 3), zinc_vk_buffer_types(&chip, &flags, &hc, 5, GiB, &o));
    try t.expectEqualSlices(u32, &.{ 1, 0, 2 }, o[0..3]);
}

test "the driver in words, and Mesa's version" {
    var b: [128]u8 = undefined;
    try t.expectEqualStrings("RADV, Mesa 26.3.2", driverText(&b, &seen.r610m()));
    try t.expectEqualStrings("AMDVLK 2025.Q2.1", driverText(&b, &seen.r780m()));
    try t.expectEqual([2]u32{ 26, 3 }, seen.r610m().mesa().?);
    try t.expectEqual(@as(?[2]u32, null), seen.rx6950().mesa());
}
