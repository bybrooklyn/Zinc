//! How many drafts a round checks on the processor, with the experts as pages of the model's file. The head always makes
//! three; spec_pick keeps as many as pay, by the head's own confidence and by what a round of each size costs here. A guard
//! compares drafting with plain steps and stops it for a while when it was slower.
const std = @import("std");

pub const HostDepth = struct {
    /// Times one row's: a round of 1 to 4 rows that reads nothing from the drive, measured on an M4. The kernels take two rows
    /// at a time, a third alone costs as much as a pair, so rounds of three rows are poor.
    const sizes = [_]f64{ 1, 1.35, 1.71, 1.79 };
    const first_row_ms = 55.5;
    /// The same where the Mac's GPU runs the rounds (metal_drafts.zig), on that M4.
    const gpu_sizes = [_]f64{ 1, 1.28, 1.45, 1.65 };
    const gpu_first_row_ms = 46;
    /// There one round in seven is held up, by 30 ms and more, whatever its size: no price of its rows.
    const held_up_ms = 15;
    /// An expert from the drive (measured in short and in long chats: 0.58 and 0.9).
    pub const read_ms = 0.7;
    pub const drafts = 3;
    const window = 64; // tokens the guard looks at
    const longest = 1024;

    on_gpu: bool = false,
    row_ms: f64 = first_row_ms, // one row on this machine now, by the rounds of all sizes
    plain_ms: f64 = 0, // by the rounds of one row alone, for the guard
    plain_n: u32 = 0,
    since_plain: u32 = 0,
    // drafting since the guard last looked
    tokens: f64 = 0,
    ms: f64 = 0,
    reads: f64 = 0,
    left: u32 = 0, // plain rounds still to go
    pause: u32 = window, // the next stop's length: four times as long each time in a row
    stops: u32 = 0,

    fn size(h: *const HostDepth, rows: usize) f64 {
        const s = if (h.on_gpu) &gpu_sizes else &sizes;
        if (rows <= s.len) return s[rows - 1];
        return s[s.len - 1] + 0.4 * @as(f64, @floatFromInt(rows - s.len));
    }

    /// Its rounds run on the GPU from now on.
    pub fn onGpu(h: *HostDepth) void {
        if (!h.on_gpu) h.* = .{ .on_gpu = true, .row_ms = gpu_first_row_ms };
    }

    /// Drafts to make for the next round.
    pub fn pick(h: *HostDepth, most: usize) usize {
        if (h.left == 0) h.look();
        if (h.left > 0) {
            h.left -= 1;
            if (h.left == 0) h.tokens, h.ms, h.reads = .{ 0, 0, 0 };
            return 0;
        }
        h.since_plain += 1;
        // the guard needs plain rounds: two after the first few of a reply, then one now and again
        if (h.since_plain > 3 and h.plain_n < 2 or h.since_plain > window) return 0;
        return @min(most, drafts);
    }

    /// A round took `ms` with its share of the drafts' time in `draft_ms`, and read `reads` experts.
    pub fn timed(h: *HostDepth, rows: usize, took_ms: f64, draft_ms: f64, reads: f64) void {
        const ms = if (h.on_gpu) @min(took_ms, h.base(rows) + read_ms * reads + held_up_ms) else took_ms;
        const own = ms - read_ms * reads;
        if (rows == 1 and own > 0) {
            h.plain_n +|= 1;
            h.since_plain = 0;
            h.plain_ms += @max(0.15, 1 / @as(f64, @floatFromInt(h.plain_n))) * (own - h.plain_ms);
        }
        // (a round that mostly waited for the drive says little about its rows)
        if (own > ms / 2) h.row_ms += 0.1 * (std.math.clamp(own / h.size(rows), h.row_ms / 2, 2 * h.row_ms) - h.row_ms);
        if (h.left > 0) return;
        h.tokens += 1;
        h.ms += ms + @min(draft_ms, 25); // (after a prompt or a stop the head reads what it missed: once, not a draft's price)
        h.reads += reads;
    }

    /// Whether the last tokens with drafts were slower than plain ones, once there are enough of them.
    fn look(h: *HostDepth) void {
        if (h.tokens < window or h.plain_n < 2) return;
        if (h.ms > h.tokens * h.plain_ms + read_ms * h.reads) {
            h.left = h.pause;
            h.pause = @min(4 * h.pause, longest);
            h.stops += 1;
        } else h.pause = window;
        h.tokens, h.ms, h.reads = .{ 0, 0, 0 };
    }

    /// Drafts of the round just timed that were taken.
    pub fn took(h: *HostDepth, n: usize) void {
        if (h.left == 0) h.tokens += @floatFromInt(n);
    }

    /// ms of a round of `rows` that reads nothing.
    pub fn base(h: *const HostDepth, rows: usize) f64 {
        return h.row_ms * h.size(rows);
    }
};

const t = std.testing;

/// `n` tokens on a machine whose rounds cost `sizes` times 55 ms, and `slow` times that with drafts; every draft taken with
/// chance p. Returns tokens a second.
fn reply(h: *HostDepth, slow: f64, p: f64, n: usize, seed: u64) f64 {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    var tokens: usize = 0;
    var all: f64 = 0;
    while (tokens < n) {
        const k = h.pick(3);
        var ok: usize = 0;
        while (ok < k and r.float(f64) < p) ok += 1;
        const draft: f64 = 2.6 * @as(f64, @floatFromInt(k));
        const ms = 55 * h.size(k + 1) * (if (k > 0) slow else 1) * (0.9 + 0.2 * r.float(f64)) + 0.7 * 8;
        h.timed(k + 1, ms, draft, 8);
        h.took(ok);
        tokens += ok + 1;
        all += ms + draft;
    }
    return 1000 * @as(f64, @floatFromInt(tokens)) / all;
}

test "drafts that pay go on, drafts that do not are stopped, for longer each time" {
    const plain = 1000.0 / (55.0 + 0.7 * 8);
    var good: HostDepth = .{};
    try t.expect(reply(&good, 1, 0.8, 600, 1) > 1.2 * plain);
    try t.expect(good.stops == 0);
    var bad: HostDepth = .{}; // none is taken: every round costs 1.8 plain ones
    try t.expect(reply(&bad, 1, 0, 3000, 2) > 0.88 * plain);
    try t.expect(bad.stops > 2 and bad.pause == HostDepth.longest);
    var dear: HostDepth = .{}; // a machine whose bigger rounds cost far more than the table says
    try t.expect(reply(&dear, 2.5, 0.7, 3000, 3) > 0.88 * plain);
    try t.expect(dear.stops > 0);
    _ = reply(&dear, 1, 0.9, 3000, 4); // and drafts again once they pay
    try t.expectEqual(HostDepth.window, dear.pause);
    try t.expect(dear.left == 0);
}

test "a slow machine's rounds are priced slower, all sizes alike; one read from the drive is not its rows' price" {
    var h: HostDepth = .{};
    for (0..60) |_| h.timed(4, 2 * 55.5 * 1.79 + 0.7 * 20, 8, 20);
    try t.expectApproxEqAbs(2 * 55.5 * 1.35, h.base(2), 2);
    const was = h.row_ms;
    h.timed(1, 300, 0, 400);
    try t.expectEqual(was, h.row_ms);
}

test "rounds on the GPU have prices of their own, kept when the next turn says so again" {
    var h: HostDepth = .{};
    const host = h.base(2) / h.base(1);
    h.onGpu();
    try t.expect(h.base(1) < HostDepth.first_row_ms and h.base(2) / h.base(1) < host);
    for (0..60) |_| h.timed(1, 90, 0, 0);
    const now = h.row_ms;
    h.onGpu();
    try t.expectEqual(now, h.row_ms);
}

test "on the GPU rounds that were held up neither stop the drafts nor raise the price for long; a slower machine does" {
    var h: HostDepth = .{};
    h.onGpu();
    for (0..400) |i| {
        const k = h.pick(3);
        const usual = 46 * h.size(k + 1);
        h.timed(k + 1, usual + @as(f64, if (i % 7 == 0) 80 else 0), 7, 0);
        h.took(if (k > 0) 1 else 0);
    }
    try t.expectEqual(0, h.stops);
    try t.expect(h.row_ms < 1.1 * 46);
    for (0..100) |_| h.timed(4, 2 * 46 * h.size(4), 7, 0);
    try t.expect(h.row_ms > 1.8 * 46);
}

test "the first draft's reading of the prompt does not stop drafting" {
    var h: HostDepth = .{};
    h.timed(1, 55, 0, 0);
    h.timed(1, 55, 0, 0);
    for (0..40) |i| {
        _ = h.pick(3);
        h.timed(4, 100, if (i == 0) 2000 else 8, 0);
        h.took(1);
    }
    try t.expect(h.tokens < 64 and h.stops == 0);
}
