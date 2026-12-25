//! Before a model starts on a Mac: the memory Zinc may take (engine/placement_mac.zig), or one plain
//! sentence on why it does not start. The budget then goes the way of `--ram N` (ram_budget.zig).
const std = @import("std");
const pm = @import("../engine/placement_mac.zig");
const rb = @import("../engine/ram_budget.zig");
const os = @import("../sys/os.zig");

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
    const m = os.macMem() orelse return;
    const s = decide(cmd, args, m.total, m.avail) orelse return;
    if (s == .ok) {
        if (!std.mem.eql(u8, cmd, "chat") and !std.mem.eql(u8, cmd, "plan"))
            try out.print("zn: Zinc takes at most {d:.1} GB of this Mac's {d:.0}; macOS and your programs keep the rest\n", .{ gib(rb.request.?), gib(m.total) });
        return out.flush();
    }
    var w: std.Io.Writer.Allocating = .init(a);
    try pm.refuse(s, if (s == .busy) try biggest(a, io) else "", &w.writer);
    rb.says = w.written();
}

/// The verdict; sets the request (one byte where nothing would do, so that the split refuses it).
fn decide(cmd: []const u8, args: []const []const u8, total: u64, avail: u64) ?pm.Start {
    if (!loads(cmd, args)) return null;
    if (rb.request == null and !rb.auto) rb.picked = true;
    const wish = rb.request orelse if (rb.auto) avail else null;
    // a plan is for this Mac, not for what is open on it now
    const s = pm.start(total, if (std.mem.eql(u8, cmd, "plan")) total else avail, wish);
    rb.request = if (s == .ok) s.ok else 1;
    return s;
}

/// "Firefox 3.1 GB, Slack 1.2 GB": what could be closed, each with all of its processes.
pub fn biggest(a: std.mem.Allocator, io: std.Io) ![]const u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    for (@import("perf_env.zig").topApps(a, io, 3), 0..) |p, i| try w.writer.print("{s}{s} {d:.1} GB", .{ if (i > 0) ", " else "", p.name, @as(f64, @floatFromInt(p.rss_mib)) / 1024 });
    return w.written();
}

fn gib(b: u64) f64 {
    return @as(f64, @floatFromInt(b)) / (1 << 30);
}

test "what a Mac starts: 8 GB nothing, 16 GB with room, 24 and 48 GB; a chat there leaves it to its server" {
    const t = std.testing;
    const G: u64 = 1 << 30;
    const saved = .{ rb.request, rb.picked, rb.auto };
    defer rb.request, rb.picked, rb.auto = saved;
    const Case = struct { cmd: []const u8, args: []const []const u8 = &.{}, total: u64, avail: u64, ask: ?u64 = null, want: ?u64, picked: bool = true };
    for ([_]Case{
        .{ .cmd = "serve", .total = 8 * G, .avail = 6 * G, .want = 1 },
        .{ .cmd = "plan", .total = 8 * G, .avail = 6 * G, .want = 1 },
        .{ .cmd = "serve", .total = 16 * G, .avail = 10 * G, .want = 11 * G },
        .{ .cmd = "chat", .total = 16 * G, .avail = 10 * G, .want = null, .picked = false },
        .{ .cmd = "chat", .args = &.{"--local"}, .total = 16 * G, .avail = 10 * G, .want = 11 * G },
        .{ .cmd = "gen", .total = 16 * G, .avail = 10 * G, .ask = 14 * G, .want = 11 * G, .picked = false },
        .{ .cmd = "gen", .total = 16 * G, .avail = 10 * G, .ask = 6 * G, .want = 6 * G, .picked = false },
        .{ .cmd = "serve", .total = 16 * G, .avail = 4 * G, .want = 1 }, // others hold it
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
        _ = decide(c.cmd, c.args, c.total, c.avail);
        try t.expectEqual(c.want, rb.request);
        try t.expectEqual(c.picked, rb.picked);
        // and the budget it sets is one the split takes, or refuses where it must
        if (rb.request) |n| try t.expectEqual(n > 1, if (rb.split(@import("../engine/placement.zig").qwen4, n, 1 << 20, pm.params)) |_| true else |_| false);
    }
}

test "the refusal of a Mac is its one sentence, not the figures of --ram" {
    const t = std.testing;
    const saved = rb.says;
    defer rb.says = saved;
    rb.says = "zn: close some programs\n";
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try rb.refusal(@import("../engine/placement.zig").qwen4, 1, pm.params, &w);
    try t.expectEqualStrings("zn: close some programs\n", w.buffered());
}
