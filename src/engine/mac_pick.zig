//! Who computes the answers on a Mac, asked once when a model starts: its GPU, which is faster and wires up to 8 GB
//! that macOS then cannot give to other programs, or the processor. Only where that was measured, and only when so much
//! memory is free that the user's programs keep `stays_free`; docs/32, section 8.
const std = @import("std");
const xroom = @import("xroom.zig");

/// What less was free at worst while the GPU wrote with all it may wire (M4, 16 GB: 12.6 GB before, 3.6 at least).
const takes_most: u64 = 9_000_000_000;
/// And with 48 % wired, still well before the processor (12.3 GB before, 4.8 at least). With 9 GB free in all the two were level.
const takes_least: u64 = 7_500_000_000;
/// So much has to be free: the least, and what stays for the user's programs.
pub const free_needed: u64 = takes_least + xroom.stays_free;
/// What it takes of so much, as xroom.cap stops: with `stays_free` left up to the sure share, beyond it with more left.
fn takes(free: u64) u64 {
    const sure = @min(free -| xroom.stays_free, takes_least);
    return std.math.clamp(free -| xroom.stays_free_above, @max(sure, wires_least), takes_most);
}
/// What the GPU wires before many experts: the trunk 2.4 GB, a chat's K/V and buffers 1.1, 1.5 of experts.
const wires_least: u64 = 5_000_000_000;
/// What the GPU has to have room for beside what others wired, within xroom.usual_wired: that, and 1.7 GB more of
/// experts. With less it would copy most of them for each word, which was not measured.
const wants_wired: u64 = wires_least + 1_700_000_000;
/// The Macs it was measured on: this chip (not its Pro or Max), with this much memory.
const chip = "Apple M4";
const ram = [2]u64{ 15 << 30, 17 << 30 };

pub const Ask = enum { auto, gpu, processor };
pub const Mac = struct { chip: []const u8, total: u64, free: u64, wired: u64, pressure: c_int = 1 };
pub const Why = enum { asked, room, little_free, much_wired, pressed, chip, memory };
pub const Pick = struct { gpu: bool, why: Why };

pub fn pick(m: Mac, ask: Ask) Pick {
    return switch (ask) {
        .gpu => .{ .gpu = true, .why = .asked },
        .processor => .{ .gpu = false, .why = .asked },
        .auto => if (no(m)) |w| .{ .gpu = false, .why = w } else .{ .gpu = true, .why = .room },
    };
}

fn no(m: Mac) ?Why {
    if (!std.mem.eql(u8, m.chip, chip)) return .chip;
    if (m.total < ram[0] or m.total > ram[1]) return .memory;
    if (m.pressure >= 2) return .pressed;
    if (m.free < free_needed) return .little_free;
    if (m.wired + wants_wired > m.total / 100 * xroom.usual_wired) return .much_wired;
    return null;
}

/// The one line that says which and why.
pub fn say(p: Pick, m: Mac, out: *std.Io.Writer) !void {
    const free = gib(m.free);
    if (p.gpu) return if (p.why == .asked)
        out.print("zn: this Mac's GPU writes the answers, as asked; {d:.1} GB of memory is free, it takes up to {d:.1}\n", .{ free, gib(takes(m.free)) })
    else
        out.print("zn: this Mac's GPU writes the answers: {d:.1} GB of memory is free and it takes up to {d:.1} (--gpu off: the processor, slower)\n", .{ free, gib(takes(m.free)) });
    try out.writeAll("zn: this Mac's processor writes the answers");
    switch (p.why) {
        .asked, .room => try out.writeAll(", as asked"),
        .little_free => try out.print(": the GPU is faster but needs {d:.1} GB of free memory, and {d:.1} is free now", .{ gib(free_needed), free }),
        .much_wired => try out.print(": macOS and other programs hold {d:.1} GB that cannot be moved, too much beside the GPU", .{gib(m.wired)}),
        .pressed => try out.writeAll(": macOS says that memory is short, and the GPU needs more of it"),
        .chip => try out.writeAll(": the GPU was only tried on an M4 (--gpu 0 tries it)"),
        .memory => try out.writeAll(": the GPU was only tried on Macs with 16 GB (--gpu 0 tries it)"),
    }
    try out.writeAll("\n");
}

fn gib(b: u64) f64 {
    return @as(f64, @floatFromInt(b)) / (1 << 30);
}

const t = std.testing;
const air: Mac = .{ .chip = "Apple M4", .total = 16 << 30, .free = 12_300_000_000, .wired = 1_700_000_000 };

test "a Mac with room takes its GPU, one without takes the processor" {
    try t.expectEqual(Pick{ .gpu = true, .why = .room }, pick(air, .auto));
    var m = air;
    m.free = free_needed;
    try t.expect(pick(m, .auto).gpu); // just enough
    m.free -= 1;
    try t.expectEqual(Pick{ .gpu = false, .why = .little_free }, pick(m, .auto));
    m = air;
    m.wired = 3_300_000_000;
    try t.expectEqual(Pick{ .gpu = false, .why = .much_wired }, pick(m, .auto));
    m = air;
    m.pressure = 2;
    try t.expectEqual(Pick{ .gpu = false, .why = .pressed }, pick(m, .auto));
    m.pressure = 0; // (could not be read)
    try t.expect(pick(m, .auto).gpu);
}

test "where the GPU is chosen, enough stays free and the whole Mac wires less than 10 GB" {
    var free: u64 = 0;
    while (free < 16 << 30) : (free += 250_000_000) {
        var wired: u64 = 0;
        while (wired + free < 16 << 30) : (wired += 250_000_000) {
            var m = air;
            m.free = free;
            m.wired = wired;
            if (!pick(m, .auto).gpu) continue;
            try t.expect(m.free - takes(m.free) >= xroom.stays_free);
            try t.expect(takes(m.free) >= takes_least);
            // what the GPU wires ends at the cap, which leaves the user theirs and the GPU at least what it needs
            const held = xroom.cap(.{ .total = m.total, .wired = m.wired, .free = m.free }, 0, xroom.usual_wired);
            try t.expect(m.free - held >= xroom.stays_free and m.wired + held <= 10_000_000_000);
            try t.expect(held >= wires_least);
        }
    }
}

test "other chips and other sizes keep the processor, until asked" {
    for ([_][]const u8{ "Apple M1", "Apple M2 Max", "Apple M3 Pro", "Apple M4 Pro", "Apple M4 Max", "Apple M5", "Intel(R) Core(TM) i7", "" }) |c| {
        var m = air;
        m.chip = c;
        try t.expectEqual(Pick{ .gpu = false, .why = .chip }, pick(m, .auto));
        try t.expect(pick(m, .gpu).gpu);
    }
    try t.expectEqual(Pick{ .gpu = false, .why = .asked }, pick(air, .processor));
    for ([_]u64{ 8, 24, 48 }) |g| {
        var m = air;
        m.total = g << 30;
        try t.expectEqual(Pick{ .gpu = false, .why = .memory }, pick(m, .auto));
    }
}

test "one line says which and why" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try say(pick(air, .auto), air, &w);
    try t.expectEqualStrings("zn: this Mac's GPU writes the answers: 11.5 GB of memory is free and it takes up to 7.7 (--gpu off: the processor, slower)\n", w.buffered());
    var m = air;
    m.free = 8_000_000_000;
    w = .fixed(&buf);
    try say(pick(m, .auto), m, &w);
    try t.expectEqualStrings("zn: this Mac's processor writes the answers: the GPU is faster but needs 9.8 GB of free memory, and 7.5 is free now\n", w.buffered());
    for (std.enums.values(Why)) |why| for ([_]bool{ true, false }) |gpu| {
        w = .fixed(&buf);
        try say(.{ .gpu = gpu, .why = why }, m, &w);
        try t.expectEqual(1, std.mem.count(u8, w.buffered(), "\n"));
    };
}
