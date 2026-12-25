//! How a long prompt is cut into slices. Each slice's chunk copies every expert to the card once,
//! and from some 2,300 tokens on (PCIe 4) that copy hides behind the kernels: 5,000 tokens as
//! 4,096 + 904 pay for the kernels of one slice and the copy of the other, as 2,560 + 2,440 for
//! the kernels alone. The same tokens, the same restart points (pf_marks.zig), no more VRAM.
//! It pays where the last slice would have some 100 to 1,900 tokens (3070 Ti): a longer one hides
//! its own copy, a shorter one runs its experts on the CPU for less. The floats are another
//! chunk size's: a short last slice shares its experts with the CPU, an even one does not.
//! ZINC_PF_EVEN=1.
const std = @import("std");

/// A cut at a multiple of it leaves the trunk's floats as they are (`zn bench step repeat`).
const step = 512;
/// What must be saved, in full slices: the model is no better than that.
const gain = 0.1;

/// The first of `rest` tokens' slices when as few of them as can (`most` tokens each) are made
/// about even; 0 when the slices the caller has, `now` ms, are as good. cost.ms(n): a slice of n.
pub fn even(rest: usize, most: usize, now: f64, cost: anytype) usize {
    if (rest <= most) return 0;
    const k = (rest + most - 1) / most;
    const mean = (rest + k - 1) / k;
    var best: usize = 0;
    var ms = now - gain * cost.ms(most);
    for ([_]usize{ std.mem.alignForward(usize, mean, step), std.mem.alignBackward(usize, mean, step) }) |n| {
        const all = (k - 1) * n;
        if (n == 0 or n > most or rest <= all or rest - all > most) continue;
        const t = @as(f64, @floatFromInt(k - 1)) * cost.ms(n) + cost.ms(rest - all);
        if (t < ms) {
            best = n;
            ms = t - gain * cost.ms(most);
        }
    }
    return best;
}

/// A slice as measured on a 3070 Ti: the copy (0.68 s) or the kernels (0.29 ms a token).
const Card = struct {
    copy: f64 = 680,
    fn ms(c: Card, n: usize) f64 {
        return @max(c.copy, 0.29 * @as(f64, @floatFromInt(n)));
    }
    /// Slices of `most`, then what is left.
    fn cut(c: Card, rest: usize, most: usize) f64 {
        return @as(f64, @floatFromInt(rest / most)) * c.ms(most) + if (rest % most > 0) c.ms(rest % most) else 0;
    }
};

test "a short last slice is evened out, where the copy hides behind the kernels" {
    const c: Card = .{};
    const f = struct {
        fn f(card: Card, rest: usize) usize {
            return even(rest, 4096, card.cut(rest, 4096), card);
        }
    }.f;
    try std.testing.expectEqual(@as(usize, 0), f(c, 900)); // one slice
    try std.testing.expectEqual(@as(usize, 0), f(c, 4096));
    try std.testing.expectEqual(@as(usize, 2560), f(c, 5020));
    try std.testing.expectEqual(@as(usize, 3072), f(c, 8400)); // three
    try std.testing.expectEqual(@as(usize, 3584), f(c, 13648)); // four
    try std.testing.expectEqual(@as(usize, 3072), f(c, 5900));
    try std.testing.expectEqual(@as(usize, 0), f(c, 6100)); // the last one is long enough
    try std.testing.expectEqual(@as(usize, 0), f(c, 8192));
    // a link at half the speed: more kernels under each copy win, the full slice stays
    try std.testing.expectEqual(@as(usize, 0), f(.{ .copy = 1360 }, 5020));
    // every slice fits, whatever the length
    for (4097..20000) |rest| {
        const n = f(c, rest);
        if (n == 0) continue;
        try std.testing.expect(n % step == 0 and n <= 4096);
        const k = (rest + 4095) / 4096;
        try std.testing.expect(rest - (k - 1) * n <= 4096 and rest > (k - 1) * n);
    }
}
