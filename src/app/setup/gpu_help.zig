//! What stands between a person with an AMD card and Zinc on it, and the fix, for `zn doctor`,
//! `zn devices` and `zn setup`: no Vulkan loader, no driver, no right to open the card, a driver
//! Zinc is not tested on, too little of the RAM for a chip that shares it.
const std = @import("std");
const builtin = @import("builtin");
const vk = @import("../../engine/hardware/vulkan/vk_facts.zig");
const placement = @import("../../engine/memory_planner/placement.zig");
const GiB: u64 = 1 << 30;

pub const Family = enum { arch, debian, fedora, suse, other };
pub const Nodes = enum { none, denied, ok };

/// What this PC says of itself, without asking a driver.
pub const Host = struct {
    linux: bool = builtin.os.tag == .linux,
    family: Family = .other,
    amd: bool = false, // an AMD graphics chip on the PCI bus
    nvidia: bool = false, // and one of NVIDIA's
    nodes: Nodes = .none, // /dev/dri/renderD*
    ram: u64 = 0,
    carved: u64 = 0, // the BIOS's share for the chip (mem_info_vram_total)

    /// From /sys, /dev and /etc under `root` ("" on a real PC).
    pub fn read(io: std.Io, root: []const u8, ram: u64) Host {
        var h: Host = .{ .ram = ram };
        if (builtin.os.tag != .linux) return h;
        h.linux = true;
        var b: [4096]u8 = undefined;
        if (slurp(io, root, "/etc/os-release", &b)) |s| h.family = familyOf(s);
        var pb: [256]u8 = undefined;
        var dir = std.Io.Dir.cwd().openDir(io, std.fmt.bufPrint(&pb, "{s}/sys/bus/pci/devices", .{root}) catch return h, .{ .iterate = true }) catch return h;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |e| {
            var nb: [512]u8 = undefined;
            const at = std.fmt.bufPrint(&nb, "/sys/bus/pci/devices/{s}", .{e.name}) catch continue;
            if (!std.mem.startsWith(u8, field(io, root, at, "class", &b), "0x03")) continue;
            const vendor = field(io, root, at, "vendor", &b);
            h.nvidia = h.nvidia or std.mem.eql(u8, vendor, "0x10de");
            if (!std.mem.eql(u8, vendor, "0x1002")) continue;
            h.amd = true;
            h.carved = @max(h.carved, std.fmt.parseInt(u64, field(io, root, at, "mem_info_vram_total", &b), 10) catch 0);
        }
        var i: u32 = 128;
        while (i < 136 and h.nodes != .ok) : (i += 1) {
            const p = std.fmt.bufPrint(&pb, "{s}/dev/dri/renderD{d}", .{ root, i }) catch break;
            std.Io.Dir.cwd().access(io, p, .{}) catch continue;
            h.nodes = if (std.Io.Dir.cwd().access(io, p, .{ .read = true, .write = true })) |_| .ok else |_| .denied;
        }
        return h;
    }
};

fn slurp(io: std.Io, root: []const u8, path: []const u8, b: []u8) ?[]const u8 {
    var pb: [1024]u8 = undefined;
    return std.Io.Dir.cwd().readFile(io, std.fmt.bufPrint(&pb, "{s}{s}", .{ root, path }) catch return null, b) catch null;
}

fn field(io: std.Io, root: []const u8, dir: []const u8, name: []const u8, b: []u8) []const u8 {
    var pb: [512]u8 = undefined;
    return std.mem.trim(u8, slurp(io, root, std.fmt.bufPrint(&pb, "{s}/{s}", .{ dir, name }) catch return "", b) orelse "", " \n");
}

/// ID and ID_LIKE of /etc/os-release.
fn familyOf(s: []const u8) Family {
    var f: Family = .other;
    var lines = std.mem.splitScalar(u8, s, '\n');
    while (lines.next()) |l| {
        const v = if (std.mem.startsWith(u8, l, "ID=")) l[3..] else if (std.mem.startsWith(u8, l, "ID_LIKE=")) l[8..] else continue;
        var it = std.mem.tokenizeAny(u8, v, " \"'");
        while (it.next()) |w| {
            if (std.mem.eql(u8, w, "arch")) f = .arch;
            if (std.mem.eql(u8, w, "debian") or std.mem.eql(u8, w, "ubuntu")) f = .debian;
            if (std.mem.eql(u8, w, "fedora") or std.mem.eql(u8, w, "rhel")) f = .fedora;
            if (std.mem.startsWith(u8, w, "opensuse") or std.mem.eql(u8, w, "suse")) f = .suse;
        }
    }
    return f;
}

/// The command that installs the loader and Mesa's AMD driver.
fn install(f: Family) []const u8 {
    return switch (f) {
        .arch => "sudo pacman -S vulkan-icd-loader vulkan-radeon",
        .debian => "sudo apt install libvulkan1 mesa-vulkan-drivers",
        .fedora => "sudo dnf install vulkan-loader mesa-vulkan-drivers",
        .suse => "sudo zypper install libvulkan1 libvulkan_radeon",
        .other => "install the Vulkan loader (libvulkan.so.1) and Mesa's Vulkan driver for AMD with your package manager",
    };
}

const windows_driver = "install AMD's driver (AMD Software: Adrenalin Edition) from https://www.amd.com/support";

pub const Line = struct {
    what: []const u8,
    fix: []const u8 = "",
    warn: bool = true,
};

/// Why an AMD card in this PC is not found. Null: there is no sign of one.
pub fn noCard(buf: []u8, h: Host, why: vk.Trouble, old: *const vk.Facts) ?Line {
    var w: std.Io.Writer = .fixed(buf);
    if (why == .too_old) {
        var nb: [128]u8 = undefined;
        w.print("{s}: its driver has Vulkan {d}.{d}, Zinc needs 1.2", .{ vk.niceName(&nb, old.rawName()), old.api >> 22, old.api >> 12 & 0x3ff }) catch {};
        return .{ .what = w.buffered(), .fix = if (h.linux) "a newer Mesa: update the system" else windows_driver };
    }
    if (!h.linux) return switch (why) {
        .none => null,
        else => .{ .what = "no Vulkan driver, so an AMD or Intel card cannot be used", .fix = windows_driver ++ " (Intel: from intel.com)" },
    };
    if (!h.amd or h.nvidia) return null; // (beside an NVIDIA card it is most often the processor's own)
    if (h.nodes == .none) return .{ .what = "an AMD card is in this PC, but Linux has no driver running for it (/dev/dri/renderD128 is missing)", .fix = "start Linux without \"nomodeset\" and with the firmware installed (linux-firmware); in a container, pass /dev/dri in" };
    if (h.nodes == .denied) return .{ .what = "an AMD card is in this PC, but this user may not open it (/dev/dri/renderD128)", .fix = "sudo usermod -aG render,video $USER   then log out and in again" };
    return switch (why) {
        .no_loader => .{ .what = "an AMD card is in this PC, but the Vulkan loader is missing (libvulkan.so.1)", .fix = install(h.family) },
        else => .{ .what = "an AMD card is in this PC, but no Vulkan driver for it is installed", .fix = install(h.family) },
    };
}

/// VRAM all of Qwen4 wants at the working context: then no expert is read by the processor.
pub fn wholeModel() u64 {
    const z = placement.qwen4;
    return z.trunk[0] + placement.headroom + placement.mirrorCap(placement.mirror_first, z.mirror_align) * z.mirror_tok + z.slot * z.layers * z.experts;
}

/// What a card that works would work better with (at most 3 lines).
pub fn advise(buf: []u8, h: Host, f: *const vk.Facts, out: *[3]Line) []Line {
    var n: usize = 0;
    var w: std.Io.Writer = .fixed(buf);
    if (h.linux and f.amd()) switch (f.maker()) {
        .amdvlk, .amd_own => {
            out[n] = .{ .what = if (f.maker() == .amdvlk) "this card runs on AMDVLK, which AMD ended in September 2025; Zinc is tested on Mesa's driver (RADV)" else "this card runs on AMD's pro driver; Zinc is tested on Mesa's driver (RADV)", .fix = install(h.family) };
            n += 1;
        },
        .radv => if (f.mesa()) |m| if (m[0] < 23 or (m[0] == 23 and m[1] < 3)) {
            const at = w.end;
            w.print("Mesa {d}.{d} is old: from 23.3 on it uses the matrix units of an RX 7000 or newer", .{ m[0], m[1] }) catch {};
            out[n] = .{ .what = w.buffered()[at..], .fix = "update the system" };
            n += 1;
        },
        .other => {},
    };
    if (!f.sharesRam() or !f.amd()) return out[0..n];
    // a chip in the processor: how much of the RAM it may use decides how much of the model it holds
    const may = f.memory().total;
    const need = wholeModel();
    const room = 8 * GiB; // for the system, the chats and what else is open
    if (may < need and h.ram >= need + room) {
        const gib = std.math.divCeil(u64, need + 2 * GiB, GiB) catch unreachable;
        const at = w.end;
        w.print("it may use {d:.1} GiB of the RAM; with {d} GiB it holds the whole model", .{ g(may), gib }) catch {};
        const mid = w.end;
        if (h.linux) {
            w.print("echo \"options ttm pages_limit={d}\" | sudo tee /etc/modprobe.d/ttm.conf   then {s}, and restart", .{ gib * 262144, switch (h.family) {
                .arch => "sudo mkinitcpio -P",
                .debian => "sudo update-initramfs -u",
                .fedora, .suse => "sudo dracut -f",
                .other => "rebuild the initramfs",
            } }) catch {};
        } else w.writeAll("give the chip more memory in the BIOS (UMA frame buffer), or in AMD Software under Performance, Tuning, Variable Graphics Memory") catch {};
        out[n] = .{ .what = w.buffered()[at..mid], .fix = w.buffered()[mid..] };
        n += 1;
    }
    if (h.linux and h.carved >= 4 * GiB and n < out.len) {
        const at = w.end;
        w.print("the BIOS keeps {d:.0} GiB for the chip alone; no other program can use them", .{g(h.carved)}) catch {};
        out[n] = .{ .what = w.buffered()[at..], .fix = "set it to the smallest value in the BIOS (UMA frame buffer, 0.5 GB); on Linux the chip takes RAM as it needs it", .warn = false };
        n += 1;
    }
    return out[0..n];
}

fn g(x: u64) f64 {
    return @as(f64, @floatFromInt(x)) / GiB;
}

const t = std.testing;

test "an AMD card that is not found: the first thing missing, with its fix" {
    var b: [512]u8 = undefined;
    const none: vk.Facts = .{};
    const pc: Host = .{ .linux = true, .family = .debian, .amd = true, .nodes = .ok };
    try t.expectEqual(@as(?Line, null), noCard(&b, .{ .linux = true }, .no_loader, &none)); // no AMD card here
    try t.expectEqual(@as(?Line, null), noCard(&b, .{ .linux = true, .amd = true, .nvidia = true, .nodes = .ok }, .no_driver, &none)); // the processor's own, and the card is NVIDIA's
    try t.expect(std.mem.indexOf(u8, noCard(&b, pc, .no_loader, &none).?.what, "libvulkan.so.1") != null);
    try t.expectEqualStrings("sudo apt install libvulkan1 mesa-vulkan-drivers", noCard(&b, pc, .no_driver, &none).?.fix);
    var x = pc;
    x.nodes = .denied; // before the driver: with one, too, nothing would be found
    try t.expect(std.mem.indexOf(u8, noCard(&b, x, .no_driver, &none).?.fix, "render,video") != null);
    x.nodes = .none;
    try t.expect(std.mem.indexOf(u8, noCard(&b, x, .no_driver, &none).?.fix, "nomodeset") != null);
    try t.expect(std.mem.indexOf(u8, noCard(&b, .{ .linux = false }, .no_driver, &none).?.fix, "Adrenalin") != null);
    var old = vk.made("AMD RADV POLARIS10", false, 3, "Mesa 19.2.8", &.{.{ 8, 8, true, true }});
    old.api = (1 << 22) | (1 << 12);
    try t.expectEqualStrings("AMD Radeon (AMD RADV POLARIS10): its driver has Vulkan 1.1, Zinc needs 1.2", noCard(&b, pc, .too_old, &old).?.what);
}

test "advice for a card that works: the driver, and nothing for a good one" {
    if (comptime @import("../../engine/hardware/hal.zig").metal) return error.SkipZigTest; // (no Vulkan in that program)
    var b: [1024]u8 = undefined;
    var ls: [3]Line = undefined;
    const pc: Host = .{ .linux = true, .family = .arch, .amd = true, .nodes = .ok, .ram = 32 * GiB };
    const good = vk.made("AMD Radeon RX 7800 XT (RADV NAVI32)", false, 3, "Mesa 26.3.2", &.{.{ 16, 15, true, true }});
    try t.expectEqual(@as(usize, 0), advise(&b, pc, &good, &ls).len);
    const old = vk.made("AMD Radeon RX 7800 XT (RADV NAVI32)", false, 3, "Mesa 23.2.1-1ubuntu3", &.{.{ 16, 15, true, true }});
    try t.expect(std.mem.indexOf(u8, advise(&b, pc, &old, &ls)[0].what, "Mesa 23.2 is old") != null);
    const vlk = vk.made("AMD Radeon RX 7800 XT", false, 2, "2025.Q2.1 (LLPC)", &.{.{ 16, 15, true, true }});
    try t.expectEqualStrings("sudo pacman -S vulkan-icd-loader vulkan-radeon", advise(&b, pc, &vlk, &ls)[0].fix);
    // on Windows AMD's own driver is the right one
    const win = vk.seen.rx6950();
    try t.expectEqual(@as(usize, 0), advise(&b, .{ .linux = false, .ram = 32 * GiB }, &win, &ls).len);
}

test "a chip that shares the RAM: more of it where the whole model would fit, a big carve-out is told" {
    if (comptime @import("../../engine/hardware/hal.zig").metal) return error.SkipZigTest; // (no Vulkan in that program)
    var b: [1024]u8 = undefined;
    var ls: [3]Line = undefined;
    const need = wholeModel();
    try t.expect(need > 16 * GiB and need < 17 * GiB);
    // 32 GB with the usual half: 16 GiB, a little short
    const chip = vk.made("AMD Radeon 780M Graphics (RADV PHOENIX)", true, 3, "Mesa 26.1.0", &.{ .{ 5.2, 5.2, false, false }, .{ 10.4, 10.4, true, true } });
    var pc: Host = .{ .linux = true, .family = .fedora, .amd = true, .nodes = .ok, .ram = 31 * GiB, .carved = GiB / 2 };
    const l = advise(&b, pc, &chip, &ls);
    try t.expectEqual(@as(usize, 1), l.len);
    try t.expectEqualStrings("it may use 15.6 GiB of the RAM; with 19 GiB it holds the whole model", l[0].what);
    try t.expect(std.mem.indexOf(u8, l[0].fix, "pages_limit=4980736\"") != null and std.mem.indexOf(u8, l[0].fix, "dracut") != null);
    // 16 GB: the model would leave the system nothing, so no such advice
    pc.ram = 15 * GiB;
    try t.expectEqual(@as(usize, 0), advise(&b, pc, &chip, &ls).len);
    // 128 GB with 96 in the BIOS: enough for the model, but taken from everything else
    pc.ram = 31 * GiB;
    pc.carved = 96 * GiB;
    const big = vk.made("Radeon 8060S Graphics (RADV STRIX_HALO)", true, 3, "Mesa 26.1.0", &.{ .{ 37, 37, false, false }, .{ 74, 74, true, true } });
    const m = advise(&b, pc, &big, &ls);
    try t.expect(m.len == 1 and !m[0].warn and std.mem.startsWith(u8, m[0].what, "the BIOS keeps 96 GiB"));
}

test "the PC's own files: an AMD chip on the bus, its carve-out, the distribution, a node nobody may open" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][2][]const u8{
        .{ "etc/os-release", "NAME=\"CachyOS Linux\"\nID=cachyos\nID_LIKE=arch\n" },
        .{ "sys/bus/pci/devices/0000:01:00.0/class", "0x030000\n" },
        .{ "sys/bus/pci/devices/0000:01:00.0/vendor", "0x10de\n" },
        .{ "sys/bus/pci/devices/0000:79:00.0/class", "0x038000\n" },
        .{ "sys/bus/pci/devices/0000:79:00.0/vendor", "0x1002\n" },
        .{ "sys/bus/pci/devices/0000:79:00.0/mem_info_vram_total", "536870912\n" },
        .{ "sys/bus/pci/devices/0000:7a:00.0/class", "0x0c0330\n" }, // a USB controller of AMD's
        .{ "sys/bus/pci/devices/0000:7a:00.0/vendor", "0x1022\n" },
    }) |f| {
        try tmp.dir.createDirPath(io, std.fs.path.dirname(f[0]).?);
        try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    }
    var rb: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const h: Host = .read(io, root, 32 * GiB);
    try t.expect(h.amd and h.family == .arch and h.nodes == .none and h.carved == GiB / 2);
    try tmp.dir.createDirPath(io, "dev/dri");
    try tmp.dir.writeFile(io, .{ .sub_path = "dev/dri/renderD129", .data = "" });
    try t.expectEqual(Nodes.ok, Host.read(io, root, 0).nodes);
}
