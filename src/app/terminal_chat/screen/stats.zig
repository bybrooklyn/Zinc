//! The line after a reply: the most detailed form that fits the width.
const debug_env = @import("debug_env");
const std = @import("std");
const Stats = @import("../turn.zig").Stats;
const text = @import("text.zig");
const wrap = @import("wrap.zig");

pub const count = @import("ui.zig").count;

/// A model's size as its maker says it: 400,000 is 400K and 1,000,000 is 1M, but 32,768 is 32K.
pub fn size(buf: []u8, n: usize) []const u8 {
    if (n >= 1_000_000 and n % 10_000 == 0) return std.fmt.bufPrint(buf, "{d}M", .{@as(f64, @floatFromInt(n)) / 1e6}) catch "";
    if (n >= 1000 and n % 1000 == 0) return std.fmt.bufPrint(buf, "{d}K", .{n / 1000}) catch "";
    return count(buf[0..16], n);
}

/// "  41.2 tok/s    142 tok  ttft  0.84 s  prompt    23 (+1.1K cached)  mtp  78%  ctx 85/32K":
/// numbers right-aligned; the most detailed form that fits the width.
pub fn line(buf: []u8, s: Stats, width: usize) []const u8 {
    var a: [16]u8 = undefined;
    var b: [16]u8 = undefined;
    var c: [16]u8 = undefined;
    const ctx = .{ count(&a, s.context), count(&b, s.limit) };
    const first = if (s.ttft_ns > 0) s.ttft_ns else s.prefill_ns;
    const ttft = @as(f64, @floatFromInt(first)) / 1e9;
    const flag = if (s.interrupted) "  stopped" else if (s.context_full) "  cut: context full" else if (s.truncated) "  cut" else if (s.answered_now) "  answered now" else if (s.think_cut) "  thinking capped" else "";
    const pct: u64 = if (s.drafted == 0) 0 else s.accepted * 100 / s.drafted;
    var tmp: [256]u8 = undefined;
    var mid: [256]u8 = undefined;
    const head = std.fmt.bufPrint(&mid, "{d: >6.1} tok/s  {d: >5} tok  ttft {d: >5.2} s", .{ s.tokPerS(), s.tokens, ttft }) catch return "";
    const tail = std.fmt.bufPrint(&tmp, "  ctx {s}/{s}{s}", .{ ctx[0], ctx[1], flag }) catch return "";
    var full: [256]u8 = undefined;
    var more: []const u8 = "";
    var more_buf: [96]u8 = undefined;
    if (s.prompt > 0) more = std.fmt.bufPrint(&more_buf, "  prompt {d: >5} (+{s} cached)", .{ s.prompt -| s.reused, count(&c, s.reused) }) catch "";
    var mtp_buf: [32]u8 = undefined;
    const mtp = if (s.drafted > 0) std.fmt.bufPrint(&mtp_buf, "  mtp {d: >3}%", .{pct}) catch "" else "";
    var f2: [256]u8 = undefined;
    var f3: [256]u8 = undefined;
    const forms = [_][]const u8{
        std.fmt.bufPrint(&full, "{s}{s}{s}{s}", .{ head, more, mtp, tail }) catch "",
        std.fmt.bufPrint(&f2, "{s}{s}{s}", .{ head, mtp, tail }) catch "",
        std.fmt.bufPrint(&f3, "{s}{s}", .{ head, tail }) catch "",
    };
    for (forms) |f| if (f.len > 0 and f.len <= buf.len and text.width(f) <= width) {
        @memcpy(buf[0..f.len], f);
        return buf[0..f.len];
    };
    const short = std.fmt.bufPrint(buf, "{d:.1} tok/s  {d} tok  ctx {s}/{s}{s}", .{ s.tokPerS(), s.tokens, ctx[0], ctx[1], flag }) catch return "";
    const t = wrap.truncate(&tmp, short, width);
    if (t.ptr != buf.ptr) @memcpy(buf[0..t.len], t);
    return buf[0..t.len];
}

/// The same for a provider's model, whose speed is no news: "142 tokens   92K of 1M   $0.47".
pub fn far(buf: []u8, s: Stats, bill: []const u8) []const u8 {
    var a: [16]u8 = undefined;
    var b: [16]u8 = undefined;
    var c: [48]u8 = undefined;
    var d: [80]u8 = undefined;
    const room = if (s.limit > 0) std.fmt.bufPrint(&c, " of {s}", .{size(&b, s.limit)}) catch "" else "";
    const flag = if (s.interrupted) "stopped" else if (s.context_full) "cut: context full" else if (s.truncated) "cut" else "";
    const more = std.fmt.bufPrint(&d, "{s}{s}{s}{s}", .{ if (bill.len > 0) text.sep else "", bill, if (flag.len > 0) text.sep else "", flag }) catch "";
    return std.fmt.bufPrint(buf, "{d} token{s}" ++ text.sep ++ "{s}{s}{s}", .{ s.tokens, if (s.tokens == 1) "" else "s", count(&a, s.context), room, more }) catch "";
}

/// How long the answers took, for /usage: the line under one is not always there.
pub const Times = struct {
    n: u32 = 0,
    last: i64 = 0, // ms
    all: i64 = 0,
    paid: f64 = 0, // dollars, for the last one

    pub fn add(t: *Times, ms: i64, paid: f64) void {
        t.* = .{ .n = t.n + 1, .last = ms, .all = t.all + ms, .paid = paid };
    }

    /// "2.3s for the last answer, 14m 05s for all 12"
    pub fn words(t: *const Times, buf: []u8) []const u8 {
        const took = @import("../who_answers/remote_info.zig").took;
        var a: [24]u8 = undefined;
        var b: [24]u8 = undefined;
        const last = took(&a, t.last);
        if (t.n < 2) return std.fmt.bufPrint(buf, "{s} for the last answer", .{last}) catch "";
        return std.fmt.bufPrint(buf, "{s} for the last answer, {s} for all {d} since Zinc was opened", .{ last, took(&b, t.all), t.n }) catch "";
    }
};

test "the times of the answers are kept, also of those that say nothing" {
    var b: [96]u8 = undefined;
    var t: Times = .{};
    t.add(2300, 0.09);
    try std.testing.expectEqualStrings("2.3s for the last answer", t.words(&b));
    t.add(86_000, 0);
    try std.testing.expectEqualStrings("1m 26s for the last answer, 1m 28s for all 2 since Zinc was opened", t.words(&b));
    try std.testing.expect(t.paid == 0);
}

/// Quicker than this nobody waited: the time is no news.
pub const long_ms = 15_000;

/// The last line of an exchange that took long: "took 1m 26s   $0.09"; "" for the others, and always how
/// it ended when that was not by itself. (A cut has a line of its own under it.) All times and prices are
/// in /usage. `cost`: "" where nothing is paid.
pub fn brief(buf: []u8, ms: i64, cost: []const u8, s: Stats) []const u8 {
    var a: [24]u8 = undefined;
    var b: [64]u8 = undefined;
    const long = if (ms < long_ms) "" else std.fmt.bufPrint(&b, "took {s}{s}{s}", .{ @import("../who_answers/remote_info.zig").took(&a, ms), if (cost.len > 0) text.sep else "", cost }) catch "";
    const flag = if (s.interrupted) "stopped" else if (s.context_full) "cut: the context is full" else if (!s.truncated and s.think_cut) "thinking cut short" else "";
    return std.fmt.bufPrint(buf, "{s}{s}{s}", .{ long, if (long.len > 0 and flag.len > 0) text.sep else "", flag }) catch "";
}

test "an exchange that took long ends with its time and its price, a quick one only with what went wrong" {
    var b: [96]u8 = undefined;
    try std.testing.expectEqualStrings("took 41s   $0.09", brief(&b, 41_000, "$0.09", .{}));
    try std.testing.expectEqualStrings("took 1m 26s", brief(&b, 86_000, "", .{}));
    try std.testing.expectEqualStrings("took 2m 26s   stopped", brief(&b, 146_000, "", .{ .interrupted = true }));
    for ([_]i64{ 0, 2300, 14_999 }) |ms| {
        try std.testing.expectEqualStrings("", brief(&b, ms, "$0.09", .{}));
        try std.testing.expectEqualStrings("stopped", brief(&b, ms, "$0.09", .{ .interrupted = true, .truncated = true }));
        try std.testing.expectEqualStrings("cut: the context is full", brief(&b, ms, "", .{ .context_full = true, .truncated = true }));
        try std.testing.expectEqualStrings("thinking cut short", brief(&b, ms, "", .{ .think_cut = true }));
        try std.testing.expectEqualStrings("", brief(&b, ms, "", .{ .truncated = true })); // ("Cut off after 200 tokens" follows)
    }
    try std.testing.expectEqualStrings("took 15s", brief(&b, 15_000, "", .{}));
}

test "token counts in K and M" {
    var b: [16]u8 = undefined;
    for ([_]struct { usize, []const u8 }{ .{ 400_000, "400K" }, .{ 1_000_000, "1M" }, .{ 1_050_000, "1.05M" }, .{ 32768, "32K" }, .{ 1 << 20, "1M" } }) |x| try std.testing.expectEqualStrings(x[1], size(&b, x[0]));
    try std.testing.expectEqualStrings("85", count(&b, 85));
    try std.testing.expectEqualStrings("1.5K", count(&b, 1536));
    try std.testing.expectEqualStrings("32K", count(&b, 32768));
    try std.testing.expectEqualStrings("4K", count(&b, 4096));
    try std.testing.expectEqualStrings("1M", count(&b, 1 << 20));
}

test "the stats line of a provider's model has tokens and money, and no speed" {
    var buf: [256]u8 = undefined;
    const s: Stats = .{ .tokens = 142, .context = 94_000, .limit = 1_000_000, .decode_ns = 1000 };
    try std.testing.expectEqualStrings("142 tokens" ++ text.sep ++ "92K of 1M" ++ text.sep ++ "$0.47", far(&buf, s, "$0.47"));
    try std.testing.expectEqualStrings("1 token" ++ text.sep ++ "10" ++ text.sep ++ "stopped", far(&buf, .{ .tokens = 1, .context = 10, .interrupted = true }, ""));
}

test "the stats line drops detail to fit" {
    var buf: [256]u8 = undefined;
    const s: Stats = .{ .tokens = 62, .prompt = 1123, .reused = 1100, .prefill_ns = 1_990_000_000, .ttft_ns = 2_100_000_000, .decode_ns = 2_541_666_667, .context = 85, .limit = 32768, .drafted = 40, .accepted = 31 };
    try std.testing.expectEqualStrings("  24.0 tok/s     62 tok  ttft  2.10 s  prompt    23 (+1.1K cached)  mtp  77%  ctx 85/32K", line(&buf, s, 100));
    try std.testing.expectEqualStrings("  24.0 tok/s     62 tok  ttft  2.10 s  mtp  77%  ctx 85/32K", line(&buf, s, 70));
    try std.testing.expectEqualStrings("  24.0 tok/s     62 tok  ttft  2.10 s  ctx 85/32K", line(&buf, .{ .tokens = 62, .prompt = 23, .prefill_ns = 2_100_000_000, .decode_ns = 2_541_666_667, .context = 85, .limit = 32768 }, 52));
    try std.testing.expect(text.width(line(&buf, s, 20)) <= 20);
}

test "flag precedence, saturating prompt, and tiny widths" {
    var buf: [256]u8 = undefined;
    const base: Stats = .{ .tokens = 10, .prompt = 40, .reused = 10, .decode_ns = 1_000_000_000, .context = 50, .limit = 4096 };
    // stopped beats context-full beats cut beats answered-now beats thinking-capped
    var s = base;
    s.interrupted = true;
    s.context_full = true;
    s.truncated = true;
    s.answered_now = true;
    s.think_cut = true;
    const all = line(&buf, s, 200);
    try std.testing.expect(std.mem.indexOf(u8, all, "stopped") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "cut") == null);
    s.interrupted = false;
    const full = line(&buf, s, 200);
    try std.testing.expect(std.mem.indexOf(u8, full, "cut: context full") != null);
    s.context_full = false;
    const cut = line(&buf, s, 200);
    try std.testing.expect(std.mem.endsWith(u8, cut, "cut"));
    s.truncated = false;
    try std.testing.expect(std.mem.endsWith(u8, line(&buf, s, 200), "answered now"));
    s.answered_now = false;
    try std.testing.expect(std.mem.endsWith(u8, line(&buf, s, 200), "thinking capped"));
    // reused past prompt saturates at 0 new tokens instead of underflowing
    var odd = base;
    odd.prompt = 5;
    odd.reused = 100;
    try std.testing.expect(std.mem.indexOf(u8, line(&buf, odd, 200), "prompt     0 (+100 cached)") != null);
    // zero and one-column widths
    try std.testing.expectEqualStrings("", line(&buf, base, 0));
    try std.testing.expect(text.width(line(&buf, base, 1)) <= 1);
    // count edges around the K boundaries
    var b: [16]u8 = undefined;
    try std.testing.expectEqualStrings("0", count(&b, 0));
    try std.testing.expectEqualStrings("1023", count(&b, 1023));
    try std.testing.expectEqualStrings("1K", count(&b, 1024));
    try std.testing.expectEqualStrings("10K", count(&b, 10 * 1024));
}

// ZINC_UI_DEMO=1: the stats line after replies (stderr, between markers).
test "demo: chat stats lines" {
    if (debug_env.uiDemo() == null) return;
    const rows = [_]Stats{
        .{ .tokens = 142, .prompt = 38, .prefill_ns = 590_000_000, .ttft_ns = 640_000_000, .decode_ns = 4_700_000_000, .context = 180, .limit = 1 << 20 },
        .{ .tokens = 311, .prompt = 18500, .reused = 17900, .prefill_ns = 9_100_000_000, .ttft_ns = 9_300_000_000, .decode_ns = 11_200_000_000, .context = 18811, .limit = 1 << 20, .drafted = 400, .accepted = 312 },
        .{ .tokens = 2048, .prompt = 412, .reused = 380, .prefill_ns = 6_100_000_000, .decode_ns = 79_000_000_000, .context = 2460, .limit = 2048, .truncated = true },
    };
    var buf: [256]u8 = undefined;
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    for (rows) |s| aw.writer.print("{s}\n", .{line(&buf, s, 120)}) catch {};
    @import("ui.zig").demo("AFTER", aw.written());
    aw.clearRetainingCapacity();
    for (rows) |s| aw.writer.print("\x1b[2m{s}\x1b[0m\n", .{line(&buf, s, 120)}) catch {};
    @import("ui.zig").demo("AFTER-ANSI", aw.written());
}
