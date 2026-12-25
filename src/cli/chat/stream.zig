//! The pace of a model's words. They come in bursts: a few tokens at once from a model that guesses
//! ahead, whole lines from some providers. The letters of a burst come up one after the other over the
//! time until the next one is likely to be there, so the text flows, and never much behind the model.
const std = @import("std");

/// So long at most, in ms, for one burst; the renderer holds back a word that has not ended besides.
const most = 90;
const least = 20;
const per_letter = 3; // a short one (a word of a slow model) takes no longer than it needs

pub const Stream = struct {
    last: i64 = 0, // when text came
    gaps: [4]i64 = @splat(0), // between the last bursts
    n: usize = 0,
    till: i64 = 0, // all that is there shows by then
    at: i64 = 0, // the last picture

    /// More text is there, `left` letters now that do not show yet.
    pub fn came(s: *Stream, now: i64, left: usize) void {
        const gap = now - s.last;
        s.last = now;
        if (now >= s.till) s.at = now; // (nothing was on its way)
        if (gap > 600) s.n = 0 else {
            s.gaps[s.n % s.gaps.len] = gap;
            s.n += 1;
        }
        var g: i64 = if (s.n == 0) 50 else 0;
        for (s.gaps[0..@min(s.n, s.gaps.len)]) |x| g = @max(g, x);
        s.till = now + std.math.clamp(@min(g + 6, @as(i64, @intCast(@min(left, 1000))) * per_letter), least, most);
    }

    /// How many of the `left` letters come up in the picture of now.
    pub fn due(s: *Stream, now: i64, left: usize) usize {
        const was = s.at;
        s.at = now;
        if (now >= s.till) return left;
        const all: usize = @intCast(@max(s.till - was, 1));
        const gone: usize = @intCast(std.math.clamp(now - was, 0, s.till - was));
        return (left * gone + all - 1) / all;
    }
};

test "stream: bursts come up as an even flow, never far behind, and all at once when they are late" {
    const T = struct {
        /// `size` letters every `gap` ms, a picture every 16: the most letters in one, and the longest that one waited.
        fn run(size: usize, gap: i64) [2]usize {
            var s: Stream = .{};
            var left: usize = 0;
            var big: usize = 0;
            var slow: i64 = 0;
            var came_at: i64 = 0;
            var now: i64 = 10_000;
            const from = now;
            while (now < from + 5000) : (now += 1) {
                if (@mod(now - from, gap) == 0) {
                    left += size;
                    s.came(now, left);
                    came_at = now;
                }
                if (@mod(now, 16) != 0 or left == 0) continue;
                const n = s.due(now, left);
                if (now > from + 1000) big = @max(big, n);
                left -= n;
                if (left == 0) slow = @max(slow, now - came_at);
            }
            return .{ big, @intCast(slow) };
        }
    };
    const guess = T.run(25, 50); // a model that guesses ahead
    try std.testing.expect(guess[0] <= 11 and guess[1] <= 75);
    const line = T.run(90, 300); // lines
    try std.testing.expect(line[0] <= 22 and line[1] <= 106);
    const slow = T.run(6, 133); // words, 15 tokens a second
    try std.testing.expect(slow[0] <= 6 and slow[1] <= 40);
    var s: Stream = .{};
    s.came(1000, 40);
    try std.testing.expect(s.due(1016, 40) < 40 and s.due(1100, 30) == 30);
}
