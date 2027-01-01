//! Before a model starts on a Mac: the memory Zinc may take (engine/memory_planner/placement_mac.zig), or one plain
//! sentence on why it does not start. The budget then goes the way of `--ram N` (ram_budget.zig).
const std = @import("std");
const pm = @import("../../engine/memory_planner/placement_mac.zig");
const rb = @import("../../engine/memory_planner/ram_budget.zig");
const os = @import("../../operating_systems/os.zig");
const hal = @import("../../engine/hardware/hal.zig");
const mac_pick = @import("../../engine/hardware/apple/mac_pick.zig");

fn has(args: []const []const u8, word: []const u8) bool {
    for (args) |a| if (std.mem.eql(u8, a, word)) return true;
    return false;
}

/// Whether `cmd` loads the model into this process. A chat starts a server, which comes through here
/// itself: on small Macs too, as only the server keeps its instructions read on the disk, and a
/// processor takes a minute to read them.
fn loads(cmd: []const u8, args: []const []const u8) bool {
    if (std.mem.eql(u8, cmd, "bench")) return args.len > 0 and std.mem.eql(u8, args[0], "model");
    if (std.mem.eql(u8, cmd, "chat")) return has(args, "--local") or rb.request != null or rb.auto;
    return true;
}

/// Sets ram_budget's request for `cmd`, and its refusal. No line for a chat: it may go to a provider.
pub fn check(a: std.mem.Allocator, io: std.Io, cmd: []const u8, args: []const []const u8, out: *std.Io.Writer) !void {
    if (std.c.getenv("ZINC_NO_LITE")) |v| if (v[0] != 0 and v[0] != '0') return; // the user's own risk
    var m = os.macMem() orelse return;
    const wish = rb.request; // decide() overwrites it, and a second look must not take that for the user's
    var s = decide(cmd, args, m.total, m.avail, wish) orelse return;
    var looks: usize = 0;
    while (again(s, looks)) : (looks += 1) {
        std.Io.sleep(io, .fromMilliseconds(look_ms), .awake) catch return;
        m = os.macMem() orelse return;
        s = decide(cmd, args, m.total, m.avail, wish) orelse return;
    }
    if (s == .ok) {
        if (!std.mem.eql(u8, cmd, "chat") and !std.mem.eql(u8, cmd, "plan"))
            try out.print("zn: Zinc takes at most {d:.1} GB of this Mac's {d:.0}; macOS and your programs keep the rest\n", .{ gib(rb.request.?), gib(m.total) });
        if (hal.metal and !std.mem.eql(u8, cmd, "plan")) try side(a, io, args, m, out);
        return out.flush();
    }
    var w: std.Io.Writer.Allocating = .init(a);
    try pm.refuse(s, if (s == .busy) try biggest(a, io) else "", &w.writer);
    rb.says = w.written();
}

/// A model that just ended: macOS counts its memory as free a second or two later, so a refusal is looked at again.
const look_ms = 700;
fn again(s: pm.Start, looks: usize) bool {
    return s == .busy and looks < 4;
}

test "no room: looked at again for three seconds, and only then refused" {
    const t = std.testing;
    try t.expect(again(.{ .busy = .{ .free = 4, .need = 5 } }, 0));
    try t.expect(!again(.{ .busy = .{ .free = 4, .need = 5 } }, 4));
    try t.expect(!again(.{ .ok = 9 }, 0));
    try t.expect(!again(.{ .small = .{ .total = 4, .need = 5 } }, 0)); // (a small Mac stays small)
}

/// Whether the GPU writes the answers, and the line that says so. Who sets ZINC_METAL picks each part by hand.
fn side(a: std.mem.Allocator, io: std.Io, args: []const []const u8, m: os.MacMem, out: *std.Io.Writer) !void {
    const env = if (std.c.getenv("ZINC_GPU")) |v| std.mem.span(v) else "";
    if (std.c.getenv("ZINC_METAL") != null and env.len == 0) return;
    const saved = @import("../commands/server/running.zig").configStr(io, a, @import("../../config.zig").homeDir(), "mac_gpu") orelse "";
    var b: [128]u8 = undefined;
    const mac: mac_pick.Mac = .{ .chip = os.sysctlStr("machdep.cpu.brand_string", &b) orelse "", .total = m.total, .free = m.avail, .wired = m.wired, .pressure = m.pressure };
    const p = mac_pick.pick(mac, asked(args, env, saved));
    hal.mac_gpu = p.gpu;
    try mac_pick.say(p, mac, out);
}

/// What the user wants: --gpu, else ZINC_GPU, else "mac_gpu" in config.json.
fn asked(args: []const []const u8, env: []const u8, saved: []const u8) mac_pick.Ask {
    var i = args.len;
    while (i > 1) : (i -= 1) if (std.mem.eql(u8, args[i - 2], "--gpu")) {
        const v = args[i - 1];
        return if (std.mem.eql(u8, v, "off")) .processor else if (std.mem.eql(u8, v, "auto")) .auto else .gpu;
    };
    if (std.mem.eql(u8, env, "cpu")) return .processor;
    if (std.mem.eql(u8, env, "metal")) return .gpu;
    if (std.mem.eql(u8, saved, "off")) return .processor;
    return if (std.mem.eql(u8, saved, "on")) .gpu else .auto;
}

test "a Mac's side by hand: the flag goes before the variable, that before the config" {
    const t = std.testing;
    try t.expectEqual(.auto, asked(&.{}, "", ""));
    try t.expectEqual(.auto, asked(&.{ "--model", "x" }, "", "auto"));
    try t.expectEqual(.gpu, asked(&.{}, "", "on"));
    try t.expectEqual(.processor, asked(&.{}, "", "off"));
    try t.expectEqual(.processor, asked(&.{}, "cpu", "on"));
    try t.expectEqual(.gpu, asked(&.{}, "metal", "off"));
    try t.expectEqual(.processor, asked(&.{ "--gpu", "off" }, "metal", "on"));
    try t.expectEqual(.gpu, asked(&.{ "--port", "1", "--gpu", "0" }, "", "off"));
    try t.expectEqual(.auto, asked(&.{ "--gpu", "0", "--gpu", "auto" }, "", "off")); // the last one counts
    try t.expectEqual(.auto, asked(&.{"--gpu"}, "", "")); // (gpu_opt.zig refuses it)
}

/// The verdict on `asked_ram` (--ram, or null); sets the request (one byte where nothing would do, so
/// that the split refuses it).
fn decide(cmd: []const u8, args: []const []const u8, total: u64, avail: u64, asked_ram: ?u64) ?pm.Start {
    if (!loads(cmd, args)) return null;
    if (asked_ram == null and !rb.auto) rb.picked = true;
    const wish = asked_ram orelse if (rb.auto) avail else null;
    // a plan is for this Mac, not for what is open on it now
    const went = pm.start(total, if (std.mem.eql(u8, cmd, "plan")) total else avail, wish);
    // --force: other programs holding the memory now (busy) is the user's call to
    // override; a Mac too small for the minimum (small) still refuses, above.
    const s: pm.Start = if (rb.force_start and went == .busy) .{ .ok = pm.limit(total, wish) } else went;
    rb.request = if (s == .ok) s.ok else 1;
    return s;
}

/// "Firefox 3.1 GB, Slack 1.2 GB": what could be closed, each with all of its processes.
pub fn biggest(a: std.mem.Allocator, io: std.Io) ![]const u8 {
    const total = if (os.macMem()) |m| m.total else std.math.maxInt(u64);
    return named(a, @import("../../tests/speed/whole_model/perf_env.zig").topApps(a, io, 3), total);
}

/// Never more than the Mac has: what is swapped out counts too, and can add up past it.
fn named(a: std.mem.Allocator, top: []const @import("../../tests/speed/whole_model/perf_env.zig").Proc, total: u64) ![]const u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    for (top, 0..) |p, i| try w.writer.print("{s}{s} {d:.1} GB", .{ if (i > 0) ", " else "", p.name, gib(@min(p.rss_mib << 20, total)) });
    return w.written();
}

test "the biggest are named with no more than the Mac has" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const s = try named(ar.allocator(), &.{ .{ .name = "iPhone Simulator", .rss_mib = 40 << 10 }, .{ .name = "Zen", .rss_mib = 1536 } }, 16 << 30);
    try t.expectEqualStrings("iPhone Simulator 16.0 GB, Zen 1.5 GB", s);
}

extern fn zinc_app_of(path: [*:0]const u8, out: *[32]u8) bool;

test "a process counts for its app; a simulator's are one" {
    const t = std.testing;
    const sim = "iPhone Simulator";
    for ([_][2][:0]const u8{
        .{ "/Library/Developer/CoreSimulator/Volumes/iOS_1/Library/Developer/CoreSimulator/Profiles/Runtimes/iOS 18.0.simruntime/Contents/Resources/RuntimeRoot/Applications/MobileCal.app/MobileCal", sim },
        .{ "/Library/Developer/x/iOS.simruntime/Contents/Resources/RuntimeRoot/usr/libexec/backboardd", sim },
        .{ "/Users/a/Library/Developer/CoreSimulator/Devices/1/data/Containers/Bundle/Application/2/My.app/My", sim },
        .{ "/Applications/Xcode.app/Contents/Developer/Applications/Simulator.app/Contents/MacOS/Simulator", sim },
        .{ "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/Versions/A/XPCServices/SimRenderServer.xpc/Contents/MacOS/SimRenderServer", sim },
        .{ "/Applications/Xcode.app/Contents/Developer/Library/PrivateFrameworks/SimulatorKit.framework/Resources/SimMetalHost", sim },
        .{ "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)", "Google Chrome" },
        .{ "/Applications/Xcode.app/Contents/Developer/usr/bin/clang", "Xcode" },
    }) |c| {
        var out: [32]u8 = undefined;
        try t.expect(zinc_app_of(c[0], &out));
        try t.expectEqualStrings(c[1], std.mem.sliceTo(&out, 0));
    }
    var out: [32]u8 = undefined;
    try t.expect(!zinc_app_of("/usr/sbin/cfprefsd", &out));
    try t.expect(!zinc_app_of("/.app/x", &out));
}

fn gib(b: u64) f64 {
    return @as(f64, @floatFromInt(b)) / (1 << 30);
}

test "what a Mac starts: 8 GB nothing, 16 GB with room, 24 and 48 GB; a chat there leaves it to its server" {
    const t = std.testing;
    const G: u64 = 1 << 30;
    const saved = .{ rb.request, rb.picked, rb.auto, rb.force_start };
    defer rb.request, rb.picked, rb.auto, rb.force_start = saved;
    const Case = struct { cmd: []const u8, args: []const []const u8 = &.{}, total: u64, avail: u64, ask: ?u64 = null, want: ?u64, picked: bool = true, force: bool = false };
    for ([_]Case{
        .{ .cmd = "serve", .total = 8 * G, .avail = 6 * G, .want = 1 },
        .{ .cmd = "plan", .total = 8 * G, .avail = 6 * G, .want = 1 },
        .{ .cmd = "serve", .total = 16 * G, .avail = 10 * G, .want = 11 * G },
        .{ .cmd = "chat", .total = 16 * G, .avail = 10 * G, .want = null, .picked = false },
        .{ .cmd = "chat", .args = &.{"--local"}, .total = 16 * G, .avail = 10 * G, .want = 11 * G },
        .{ .cmd = "gen", .total = 16 * G, .avail = 10 * G, .ask = 14 * G, .want = 11 * G, .picked = false },
        .{ .cmd = "gen", .total = 16 * G, .avail = 10 * G, .ask = 6 * G, .want = 6 * G, .picked = false },
        .{ .cmd = "serve", .total = 16 * G, .avail = 4 * G, .want = 1 }, // others hold it
        .{ .cmd = "serve", .total = 16 * G, .avail = 4 * G, .want = 11 * G, .force = true }, // forced: busy is skipped
        .{ .cmd = "serve", .total = 8 * G, .avail = 6 * G, .want = 1, .force = true }, // forced: too small is kept
        .{ .cmd = "plan", .total = 16 * G, .avail = 4 * G, .want = 11 * G },
        .{ .cmd = "bench", .args = &.{"experts"}, .total = 8 * G, .avail = 6 * G, .want = null, .picked = false },
        .{ .cmd = "bench", .args = &.{"model"}, .total = 24 * G, .avail = 18 * G, .want = 19 * G },
        .{ .cmd = "serve", .total = 48 * G, .avail = 30 * G, .want = 43 * G },
        .{ .cmd = "chat", .total = 48 * G, .avail = 30 * G, .want = null, .picked = false },
        .{ .cmd = "chat", .args = &.{"--local"}, .total = 48 * G, .avail = 30 * G, .want = 43 * G },
    }) |c| {
        rb.request = c.ask;
        rb.picked = false;
        rb.auto = false;
        rb.force_start = c.force;
        _ = decide(c.cmd, c.args, c.total, c.avail, rb.request);
        try t.expectEqual(c.want, rb.request);
        try t.expectEqual(c.picked, rb.picked);
        // and the budget it sets is one the split takes, or refuses where it must
        if (rb.request) |n| try t.expectEqual(n > 1, if (rb.split(@import("../../engine/memory_planner/placement.zig").qwen4, n, 1 << 20, pm.params)) |_| true else |_| false);
    }
}

test "a second look that finds the memory starts with all of it, as the first would have" {
    const t = std.testing;
    const was = .{ rb.request, rb.picked, rb.auto, rb.force_start };
    defer {
        rb.request = was[0];
        rb.picked = was[1];
        rb.auto = was[2];
        rb.force_start = was[3];
    }
    rb.auto = false;
    rb.force_start = false;
    const G = 1 << 30;
    for ([_]?u64{ null, 9 * G }) |ram| {
        rb.request = ram;
        try t.expectEqual(pm.Start.ok, std.meta.activeTag(decide("gen", &.{}, 16 * G, 12 * G, ram).?));
        const first = rb.request.?;
        rb.request = ram;
        try t.expect(decide("gen", &.{}, 16 * G, 2 * G, ram).? == .busy); // the one before has just ended
        try t.expect(decide("gen", &.{}, 16 * G, 12 * G, ram).? == .ok);
        try t.expectEqual(first, rb.request.?); // (it was one byte)
    }
}

test "the refusal of a Mac is its one sentence, not the figures of --ram" {
    const t = std.testing;
    const saved = rb.says;
    defer rb.says = saved;
    rb.says = "zn: close some programs\n";
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try rb.refusal(@import("../../engine/memory_planner/placement.zig").qwen4, 1, pm.params, &w);
    try t.expectEqualStrings("zn: close some programs\n", w.buffered());
}
