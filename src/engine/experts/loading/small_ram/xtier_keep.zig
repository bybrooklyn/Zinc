//! Which experts written tokens used, over chats and restarts (~/.zinc/cache/xtier-VARIANT.bin), for the
//! tier of file pages: it starts with the usual ones instead of whatever the first prompt touches,
//! where nearly every expert is used once or twice (replay of 3.7 GiB: 69 for 101 reads a token in
//! the first 64). Serve only (it sets the variant): a bench starts from nothing.
const std = @import("std");
const xtier = @import("xtier.zig");
const xfreq = @import("../../vram_cache/xfreq.zig");
const xpaged = @import("../mac/xpaged.zig");
const os = @import("../../../../operating_systems/os.zig");
const Tiers = xtier.Tiers;

const magic = "ZXT1";
/// Uses over which these counts halve, in half-lives of the tier's own.
pub const slow = 32;
/// Not worth a write before so many uses an expert, on average.
const least = 1;
const every_ns: u64 = 120 * std.time.ns_per_s;

var saved_ns: u64 = 0;

/// ZINC_WARM_WRITE=K (docs/32; 1 on a Mac, else 0): what written tokens used has a say beside a prompt that is read, K times the
/// prompt's own, so that a long read does not put those experts out of the tier. Tests set `warm_test`.
pub var warm_test: ?f32 = null;
var warm_env: ?f32 = null;
fn warm() f32 {
    if (warm_test) |k| return k;
    if (warm_env == null) warm_env = if (std.c.getenv("ZINC_WARM_WRITE")) |v| std.fmt.parseFloat(f32, std.mem.span(v)) catch 0 else if (@import("builtin").os.tag == .macos) 1 else 0;
    return warm_env.?;
}

/// For fold(): what each use in t.long adds to its expert's score, beside a prompt's `say` in all.
pub fn writeSay(t: *const Tiers, say: f32) f32 {
    const k = warm();
    if (!(k > 0 and say > 0)) return 0;
    var sum: f64 = 0;
    for (t.long) |v| sum += v;
    return if (sum > 0) @floatCast(k * say / sum) else 0;
}

/// `t` counts for the file from now on, and starts from what the last sessions left there.
pub fn start(t: *Tiers) void {
    if (t.paged == null or t.long.len > 0) return;
    const gpa = std.heap.page_allocator;
    const long = gpa.alloc(f32, t.score.len) catch return;
    @memset(long, 0);
    saved_ns = os.monoNs();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (xfreq.file(&buf, "xtier")) |p| {
        const io = std.Io.Threaded.global_single_threaded.io();
        if (std.Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(64 << 20))) |b| {
            defer gpa.free(b);
            _ = decode(b, t, long);
        } else |_| {}
    }
    adopt(t, long);
    // in the tier at once, and in memory while the user is still typing
    const p = t.paged.?;
    xpaged.tick(t, p, true);
    const a = t.ahead orelse return;
    a.fillFrom(a.gpa.dupe(u32, hottest(t, long) orelse return) catch return);
}

/// The tier's experts, the most used first (the caller frees nothing: valid until the next call).
fn hottest(t: *const Tiers, long: []const f32) ?[]const u32 {
    const S = struct {
        var buf: [16384]u32 = undefined;
        fn more(l: []const f32, x: u32, y: u32) bool {
            return l[x] > l[y];
        }
    };
    if (long.len > S.buf.len) return null;
    var n: usize = 0;
    for (t.hot, 0..) |*h, i| if (@atomicLoad(bool, h, .monotonic)) {
        S.buf[n] = @intCast(i);
        n += 1;
    };
    std.mem.sort(u32, S.buf[0..n], long, S.more);
    return S.buf[0..n];
}

/// t.long = long (t's from now on), and the tier's scores from it: as much as 32 tokens' uses, so
/// that a text of another kind, which has other experts, soon has its own way.
fn adopt(t: *Tiers, long: []f32) void {
    var sum: f64 = 0;
    for (long) |v| sum += v;
    while (!t.mu.tryLock()) std.Thread.yield() catch {};
    t.long = long;
    t.mu.unlock();
    if (sum <= 0) return;
    const gpa = std.heap.page_allocator;
    const prior = gpa.alloc(f32, long.len) catch return;
    defer gpa.free(prior);
    const f: f32 = @floatCast(@as(f64, @floatFromInt(long.len)) / sum);
    for (prior, long) |*p, v| p.* = v * f;
    t.seed(prior);
}

/// The driver's, now and then: a server that is killed keeps most of it too.
pub fn tick(t: *Tiers) void {
    if (t.long.len == 0 or os.monoNs() -| saved_ns < every_ns) return;
    save(t);
}

/// At the end, and from tick (no step may need t.mu for it: they do not take it).
pub fn save(t: *Tiers) void {
    if (t.long.len == 0) return;
    saved_ns = os.monoNs();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const p = xfreq.file(&buf, "xtier") orelse return;
    const b = blk: {
        while (!t.mu.tryLock()) std.Thread.yield() catch {};
        defer t.mu.unlock();
        t.fold();
        break :blk (encode(std.heap.page_allocator, t) catch return) orelse return;
    };
    defer std.heap.page_allocator.free(b);
    const io = std.Io.Threaded.global_single_threaded.io();
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = b }) catch {};
}

/// Header (magic, u16 layers, u16 experts), then [layers][experts] f32; null: next to nothing counted.
fn encode(gpa: std.mem.Allocator, t: *const Tiers) !?[]u8 {
    var sum: f64 = 0;
    for (t.long) |v| sum += v;
    if (sum < least * @as(f64, @floatFromInt(t.long.len))) return null;
    const b = try gpa.alloc(u8, 8 + 4 * t.long.len);
    @memcpy(b[0..4], magic);
    std.mem.writeInt(u16, b[4..6], @intCast(t.layers.len), .little);
    std.mem.writeInt(u16, b[6..8], @intCast(t.layers[0].gu.len), .little);
    for (t.long, 0..) |v, i| std.mem.writeInt(u32, b[8 + 4 * i ..][0..4], @bitCast(v), .little);
    return b;
}

fn decode(b: []const u8, t: *const Tiers, out: []f32) bool {
    if (b.len != 8 + 4 * out.len or !std.mem.eql(u8, b[0..4], magic)) return false;
    if (std.mem.readInt(u16, b[4..6], .little) != t.layers.len or std.mem.readInt(u16, b[6..8], .little) != t.layers[0].gu.len) return false;
    for (0..out.len) |i| { // every value sane first: a bad file gives none of them
        const v: f32 = @bitCast(std.mem.readInt(u32, b[8 + 4 * i ..][0..4], .little));
        if (!std.math.isFinite(v) or v < 0) return false;
    }
    for (out, 0..) |*v, i| v.* = @bitCast(std.mem.readInt(u32, b[8 + 4 * i ..][0..4], .little));
    return true;
}

test "kept counts: what written tokens used fills the tier of the next start, a prompt's do not count, a broken file gives nothing" {
    const testing = std.testing;
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const Fix = @import("xtier_round_test.zig").Fix;
    var saved: []u8 = undefined;
    defer testing.allocator.free(saved);
    for (0..2) |round| {
        var f: Fix = undefined;
        try f.init();
        defer f.deinit();
        const t = f.t;
        try xpaged.Paged.attach(t, testing.allocator, 0);
        const ne = t.layers[0].gu.len;
        const long = try std.heap.page_allocator.alloc(f32, t.score.len);
        @memset(long, 0);
        if (round == 0) {
            adopt(t, long);
            try testing.expect(try encode(testing.allocator, t) == null); // nothing yet
            for (0..40) |_| t.note(t.layers[1], &.{ 2, 5 });
            for (0..200) |_| t.notePrefill(t.layers[0], 1, 1);
            for (0..t.score.len) |i| t.note(t.layers[i / ne], &.{@intCast(i % ne)});
            t.fold();
            saved = (try encode(testing.allocator, t)).?;
            continue;
        }
        try testing.expect(!decode(saved[0 .. saved.len - 1], t, long));
        std.mem.writeInt(u32, saved[8..12], @bitCast(std.math.nan(f32)), .little);
        try testing.expect(!decode(saved, t, long));
        try testing.expectEqual(@as(f32, 0), long[ne + 2]);
        std.mem.writeInt(u32, saved[8..12], @bitCast(@as(f32, 1)), .little);
        try testing.expect(decode(saved, t, long));
        adopt(t, long);
        t.setBudget(2 * t.expert_bytes[0]);
        try testing.expect(t.hot[ne + 2] and t.hot[ne + 5] and !t.hot[1]);
    }
}
