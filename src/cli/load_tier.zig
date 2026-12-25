//! Expert residency tiers at load (serve, chat): file-mapped experts the plan cannot copy
//! whole keep their hottest part in RAM (engine/xtier.zig); copied ones get tiers too, so
//! idle and pause can give the copy back (gov/idle.zig). ZINC_XTIER=0: off.
const std = @import("std");
const engine = @import("../engine/model.zig");
const xtier = @import("../engine/xtier.zig");
const load = @import("load.zig");
const os = @import("../sys/os.zig");
const xpaged = @import("../engine/xpaged.zig");

pub fn setup(io: std.Io, m: *const engine.Model, bytes: []const u8, out: *std.Io.Writer) !void {
    // where macOS would have to swap a copy, the tier is the file's own pages (xpaged.zig)
    const paged = os.darwin or (os.linux and pagedAsked());
    if (!os.linux and !paged) return;
    if (xtier.current != null or engine.placement_shared.chip != null) return; // (the chip's part is in the same RAM)
    if (std.c.getenv("ZINC_XTIER")) |v| if (std.mem.eql(u8, std.mem.span(v), "0")) return;
    const layers = try std.heap.page_allocator.alloc(engine.bpx.Layer, m.layers.len);
    for (layers, m.layers) |*d, l| d.* = l.moe.bp orelse return;
    if (paged) {
        xtier.look.start(m);
        return filePages(io, layers, m.cfg.top_k, bytes, out);
    }
    const mapped = std.mem.eql(u8, load.experts_mode, "mapped");
    const copied = std.mem.eql(u8, load.experts_mode, "ram") and engine.warm.total_bytes == bytes.len; // in place
    if (!mapped and !copied) return;
    var budget: u64 = bytes.len;
    if (mapped) {
        var z = std.mem.zeroes(engine.placement.Sizes);
        z.experts_file = bytes.len;
        z.conv_tok = engine.placement.qwen4.conv_tok;
        z.conv_fixed = engine.placement.qwen4.conv_fixed;
        budget = if (engine.ram_budget.current) |b| b.experts else engine.placement.plan(z, null, load.availableRam(io), engine.placement.want.fromEnv()).experts_tier;
        if (budget == 0) return;
    }
    const t = try xtier.Tiers.create(std.heap.page_allocator, layers, bytes, budget, copied);
    t.willneed = willneedOn();
    // per-expert verdicts: probed lazily on an expert's first route (xtier.wnAllowed,
    // cached), not derived here: probing every piece cost ~1.5 s at a cold load
    // and ran even with WILLNEED off. One compressed shard still
    // mutes only its own experts.
    t.hyst = if (std.c.getenv("ZINC_XTIER_HYST")) |v| std.fmt.parseFloat(f32, std.mem.span(v)) catch 0 else xtier.hyst_default;
    xtier.current = t;
    if (mapped) {
        xtier.startDriver(2000);
        try out.print("zn: experts tiered: the hottest {d:.2} GiB of {d:.2} move into RAM as they are used, the rest read from the file{s}\n", .{ gib(budget), gib(bytes.len), if (t.willneed) " (read ahead when routed)" else "" });
    }
}

fn pagedAsked() bool {
    return if (std.c.getenv("ZINC_XTIER")) |v| std.mem.eql(u8, std.mem.span(v), "paged") else false;
}

/// The tier of a Mac: as many experts as the budget holds stay in memory as pages of the file.
fn filePages(io: std.Io, layers: []const engine.bpx.Layer, top_k: usize, bytes: []const u8, out: *std.Io.Writer) !void {
    const b = engine.ram_budget.current orelse return;
    if (!std.mem.eql(u8, load.experts_mode, "mapped")) return;
    const gpa = std.heap.page_allocator;
    const t = try xtier.Tiers.create(gpa, layers, bytes, b.experts, false);
    try xpaged.Paged.attach(t, gpa, b.experts);
    if (os.darwin) t.paged.?.room = xpaged.macRoom;
    t.willneed = willneedOn();
    const xahead = @import("../engine/xahead.zig");
    if (b.experts < bytes.len and xahead.onFromEnv()) t.ahead = xahead.Ahead.start(gpa, io, t);
    if (std.c.getenv("ZINC_XWINDOW")) |v| t.paged.?.cap = (std.fmt.parseInt(u64, std.mem.span(v), 10) catch t.paged.?.cap >> 20) << 20; // MB
    if (std.c.getenv("ZINC_XLOCK")) |v| { // GB
        const n = (std.fmt.parseInt(u64, std.mem.span(v), 10) catch 0) << 30;
        t.paged.?.lock = n > 0;
        t.paged.?.room = null;
        t.paged.?.share.store(@min(n, b.experts), .release);
    }
    // (nothing is copied, so a lead of one use is enough: with more, what a long prompt touched
    // stayed in for the next 200 words)
    t.hyst = 0;
    // in slots of our own, unless the file's pages are asked for (ZINC_XOWN=0)
    if (t.ahead != null and !t.paged.?.lock) if (if (std.c.getenv("ZINC_XOWN")) |v| v[0] != '0' else os.darwin) {
        const o = try @import("../engine/xown.zig").Own.attach(t, gpa, top_k);
        t.budget.store(0, .release);
        if (os.darwin) t.paged.?.own_room = xpaged.macOwnRoom;
        if (!os.darwin) while (o.budget(b.experts, true)) {};
    };
    t.half_uses /= 2; // 64 tokens: each text has experts of its own (3.5 GiB of them make up 90 % of a chat's uses)
    xtier.current = t;
    xtier.startDriver(2000);
    try out.print("zn: experts: up to {d:.2} GiB of {d:.2} stay in memory as pages of the model file, less when other programs need it{s}\n", .{ gib(@min(b.experts, bytes.len)), gib(bytes.len), if (b.experts < bytes.len) "; the rest is read when needed" else "" });
}

/// Route-time WILLNEED's master switch: ZINC_XTIER_WILLNEED=0 turns it off, any other
/// value on; unset, on (the per-expert verdicts in deriveWillneed gate each piece).
fn willneedOn() bool {
    if (std.c.getenv("ZINC_XTIER_WILLNEED")) |v| return !std.mem.eql(u8, std.mem.span(v), "0");
    return true;
}

fn gib(b: u64) f64 {
    return @as(f64, @floatFromInt(b)) / (1 << 30);
}

test "willneedOn: ZINC_XTIER_WILLNEED=0 is off, any other value on, unset on" {
    const t = std.testing;
    const env = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    var prev_buf: [512]u8 = undefined;
    const prev: ?[:0]const u8 = if (std.c.getenv("ZINC_XTIER_WILLNEED")) |p| std.fmt.bufPrintSentinel(&prev_buf, "{s}", .{std.mem.span(p)}, 0) catch null else null;
    defer _ = if (prev) |v| env.setenv("ZINC_XTIER_WILLNEED", v.ptr, 1) else env.unsetenv("ZINC_XTIER_WILLNEED");
    _ = env.unsetenv("ZINC_XTIER_WILLNEED");
    try t.expect(willneedOn());
    _ = env.setenv("ZINC_XTIER_WILLNEED", "0", 1);
    try t.expect(!willneedOn());
    _ = env.setenv("ZINC_XTIER_WILLNEED", "1", 1);
    try t.expect(willneedOn());
    _ = env.setenv("ZINC_XTIER_WILLNEED", "anything", 1);
    try t.expect(willneedOn());
    try t.expectEqual(@as(f64, 0), gib(0));
    try t.expectEqual(@as(f64, 1), gib(1 << 30));
    try t.expectEqual(@as(f64, 1.5), gib(3 << 29));
}
