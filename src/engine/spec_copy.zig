//! Long drafts for text the model writes again (a file with one rename): once the last tokens
//! occur earlier, a place in that source is followed, and one round checks as many of the
//! tokens after it as pay. The length has no table and no limit of its own: after A tokens
//! copied in a row, k more hold with a chance of about A / (A + k), and a round's time is
//! fitted to the rounds seen; the length with the most expected tokens a ms wins, if it beats
//! the usual drafter's rounds. Edits are learned: once the text runs on with the source again,
//! the tokens that changed are drafted changed at the next such spot.
const std = @import("std");

/// The first drafts need this many equal tokens; more after starts that failed.
const first_match = 12;
const most_match = 96;
/// Equal tokens that find the place again after an edit, at most `window` past the old one.
const near_match = 3;
const window = 64;
/// A start that copies fewer tokens than this did not pay for its round.
const holds = 20;
/// Tokens a hash covers (first_match or fewer) and places tried for a start.
const key_len = 8;
const tries = 16;
/// Longest edit remembered, and how many.
const edit_len = 8;
const max_edits = 16;
/// Fewer drafts than this are the usual drafter's.
pub const least = 10;

pub const Copy = struct {
    gpa: std.mem.Allocator,
    toks: std.ArrayList(u32) = .empty, // the history as last seen
    heads: std.AutoHashMapUnmanaged(u64, u32) = .empty, // key_len tokens -> the last end
    prev: std.ArrayList(u32) = .empty, // [end] the end before it with the same hash
    at: ?Place = null, // where the next token is expected
    lost: ?struct { src: usize, out: usize, weak: bool } = null, // the last mismatch: in the source, in the history; of a start that did not hold
    run: f64 = 0, // A
    fresh: ?usize = null, // tokens copied since a start, until `holds` of them
    need: usize = first_match,
    edits: [max_edits]Edit = undefined,
    n_edits: usize = 0,
    // rounds: ms by rows (decayed sums), and the usual drafter's tokens and ms
    cw: f64 = 0,
    cx: f64 = 0,
    cy: f64 = 0,
    cxx: f64 = 0,
    cxy: f64 = 0,
    // what the last long rounds were expected to copy and what they did (decayed sums): the chance
    // above is a guess, and text that only looks copied lost whole rounds of 90 rows to it
    hoped: f64 = 0,
    came: f64 = 0,
    hope: f64 = 0, // the round's just proposed
    use_tok: f64 = 5,
    use_ms: f64 = 20,
    // for the reports
    rounds: u64 = 0,
    drafted: u64 = 0,
    accepted: u64 = 0,
    ns: u64 = 0,

    /// In the source at src, or `off` tokens into edit `e`, which starts there.
    const Place = struct { src: usize, e: ?usize = null, off: usize = 0 };
    const Edit = struct {
        old: [edit_len]u32 = undefined,
        new: [edit_len]u32 = undefined,
        n_old: usize,
        n_new: usize,
        hits: u32 = 0,
        misses: u32 = 0,

        fn dead(x: *const Edit) bool {
            return x.misses > x.hits;
        }

        fn chance(x: *const Edit) f64 {
            return @as(f64, @floatFromInt(x.hits + 1)) / @as(f64, @floatFromInt(x.hits + x.misses + 2));
        }
    };

    pub fn init(gpa: std.mem.Allocator) Copy {
        return .{ .gpa = gpa };
    }

    pub fn deinit(c: *Copy) void {
        c.toks.deinit(c.gpa);
        c.prev.deinit(c.gpa);
        c.heads.deinit(c.gpa);
    }

    /// Drafts for the tokens after history (the pending one its last), at most `most`, into
    /// out: how many (0: the usual drafter's turn).
    pub fn propose(c: *Copy, history: []const u32, most: usize, out: *std.ArrayList(u32)) !usize {
        out.clearRetainingCapacity();
        try c.follow(history);
        if (c.at == null) c.start();
        const first = c.at orelse return 0;
        var p = first;
        var hold: f64 = 1;
        var sum: f64 = 1;
        var best: f64 = c.use_tok / c.use_ms;
        var n: usize = 0;
        const held = c.trust();
        c.hope = 0;
        while (out.items.len < most) {
            const x = c.expect(p, out.items) orelse break;
            if (x.edit) |e| hold *= c.edits[e].chance();
            const k: f64 = @floatFromInt(out.items.len);
            hold *= (c.run + k) / (c.run + k + 1);
            if (hold < 0.02) break;
            try out.append(c.gpa, x.tok);
            sum += hold;
            const rate = (1 + (sum - 1) * held) / c.roundMs(out.items.len + 1);
            if (rate > best) {
                best = rate;
                c.hope = sum - 1;
                n = out.items.len;
            }
            p = x.next;
        }
        if (n < least) n = 0;
        out.shrinkRetainingCapacity(n);
        return n;
    }

    /// Tokens copied for each one expected.
    fn trust(c: *const Copy) f64 {
        const w = 10;
        return @min(1.5, (c.came + w) / (c.hoped + w));
    }

    /// A long round of `rows` took ns and kept `accepted` drafts. grew: it also made buffers.
    pub fn observe(c: *Copy, rows: usize, accepted: usize, ns: u64, grew: bool) void {
        c.rounds += 1;
        c.drafted += rows - 1;
        c.accepted += accepted;
        c.ns += ns;
        c.hoped = 0.7 * c.hoped + c.hope;
        c.came = 0.7 * c.came + @as(f64, @floatFromInt(accepted));
        if (grew) return;
        const x: f64 = @floatFromInt(rows);
        const y = @as(f64, @floatFromInt(ns)) / 1e6;
        for ([_]*f64{ &c.cw, &c.cx, &c.cy, &c.cxx, &c.cxy }, [_]f64{ 1, x, y, x * x, x * y }) |s, v| s.* = 0.9 * s.* + v;
    }

    /// Another round of the chat alone: the tokens it gave, its time with the drafts.
    pub fn usual(c: *Copy, tokens: usize, ns: u64) void {
        c.hoped *= 0.98; // (what did not hold may hold later)
        c.came *= 0.98;
        c.use_tok = 0.9 * c.use_tok + @as(f64, @floatFromInt(tokens));
        c.use_ms = 0.9 * c.use_ms + @as(f64, @floatFromInt(ns)) / 1e6;
    }

    /// ms of a round of n rows: a line through the rounds seen and two guessed ones (18 +
    /// 0.65 n: a round of 8 is 17 ms without its drafts, more rows an estimate).
    pub fn roundMs(c: *const Copy, n: usize) f64 {
        const w = 0.3;
        const gx = [_]f64{ 16, 256 };
        var s = [_]f64{ c.cw, c.cx, c.cy, c.cxx, c.cxy };
        for (gx) |x| {
            const y = 18 + 0.65 * x;
            for (&s, [_]f64{ 1, x, y, x * x, x * y }) |*v, add| v.* += w * add;
        }
        const b = @max(0.02, (s[0] * s[4] - s[1] * s[2]) / (s[0] * s[3] - s[1] * s[1]));
        const a = @max(1, (s[2] - b * s[1]) / s[0]);
        return a + b * @as(f64, @floatFromInt(n));
    }

    /// The tokens history has past the ones seen, one at a time; another history starts over.
    fn follow(c: *Copy, history: []const u32) !void {
        const n = c.toks.items.len;
        if (history.len < n or !std.mem.eql(u32, history[0..n], c.toks.items)) c.reset();
        for (history[c.toks.items.len..]) |t| {
            try c.append(t);
            c.step(t);
        }
    }

    fn reset(c: *Copy) void {
        c.toks.clearRetainingCapacity();
        c.prev.clearRetainingCapacity();
        c.heads.clearRetainingCapacity();
        c.at = null;
        c.lost = null;
        c.fresh = null;
        c.n_edits = 0;
        c.need = first_match;
    }

    fn append(c: *Copy, t: u32) !void {
        try c.toks.ensureUnusedCapacity(c.gpa, 1);
        try c.prev.ensureUnusedCapacity(c.gpa, 1);
        try c.heads.ensureUnusedCapacity(c.gpa, 1);
        c.toks.appendAssumeCapacity(t);
        var before: u32 = 0;
        const end = c.toks.items.len;
        if (end >= key_len) {
            const e = c.heads.getOrPutAssumeCapacity(std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(c.toks.items[end - key_len ..])));
            if (e.found_existing) before = e.value_ptr.*;
            e.value_ptr.* = @intCast(end);
        }
        c.prev.appendAssumeCapacity(before);
    }

    const Next = struct { tok: u32, next: Place, edit: ?usize = null };

    /// The token expected at p and the place after it (edit: the one it starts). A source that
    /// reaches the history's end goes on in the drafts so far (text that repeats itself).
    fn expect(c: *const Copy, p: Place, drafts: []const u32) ?Next {
        const h = c.toks.items;
        const e = p.e orelse c.editAt(p.src) orelse {
            if (p.src >= h.len + drafts.len) return null;
            const tok = if (p.src < h.len) h[p.src] else drafts[p.src - h.len];
            return .{ .tok = tok, .next = .{ .src = p.src + 1 } };
        };
        const x = &c.edits[e];
        const done = p.off + 1 == x.n_new;
        return .{
            .tok = x.new[p.off],
            .next = if (done) .{ .src = p.src + x.n_old } else .{ .src = p.src, .e = e, .off = p.off + 1 },
            .edit = if (p.off == 0) e else null,
        };
    }

    /// The longest live edit whose old tokens are at src.
    fn editAt(c: *const Copy, src: usize) ?usize {
        var best: ?usize = null;
        for (c.edits[0..c.n_edits], 0..) |*x, i| {
            if (x.dead() or src + x.n_old > c.toks.items.len) continue;
            if (!std.mem.eql(u32, x.old[0..x.n_old], c.toks.items[src..][0..x.n_old])) continue;
            if (best == null or x.n_old > c.edits[best.?].n_old) best = i;
        }
        return best;
    }

    /// t came (the last of toks): along the source, off it, or back on it.
    fn step(c: *Copy, t: u32) void {
        const i = c.toks.items.len - 1;
        const p = c.at orelse return c.back(i);
        const x = c.expect(p, &.{}) orelse {
            c.at = null;
            return;
        };
        if (x.tok == t) {
            const e = p.e orelse x.edit;
            if (e != null and x.next.e == null) c.edits[e.?].hits += 1;
            c.run += 1;
            c.at = x.next;
            if (c.fresh) |n| {
                c.fresh = n + 1;
                if (n + 1 == holds) {
                    c.fresh = null;
                    c.need = @max(first_match, c.need / 2);
                }
            }
            return;
        }
        if (p.e orelse x.edit) |e| {
            c.edits[e].misses += 1;
            if (p.off == 0 and c.toks.items[p.src] == t) { // as it was: the edit was not for here
                c.at = .{ .src = p.src + 1 };
                return;
            }
        }
        const weak = c.fresh != null;
        if (weak) c.need = @min(most_match, 2 * c.need);
        c.fresh = null;
        c.run = @max(near_match, c.run / 2);
        c.at = null;
        c.lost = .{ .src = p.src, .out = i - p.off, .weak = weak };
    }

    /// Off the source, token i just in: the nearest place after the old one whose last tokens
    /// are the history's. What lies between is an edit.
    fn back(c: *Copy, i: usize) void {
        const l = c.lost orelse return;
        const h = c.toks.items;
        if (i - l.out > window) {
            c.lost = null;
            return;
        }
        if (i + 1 < l.out + near_match) return;
        const tail = h[i + 1 - near_match ..][0..near_match];
        var q = l.src + near_match;
        while (q <= @min(l.src + window, l.out)) : (q += 1) {
            if (!std.mem.eql(u32, h[q - near_match .. q], tail)) continue;
            c.lost = null;
            const old = h[l.src .. q - near_match];
            const new = h[l.out .. i + 1 - near_match];
            if (@max(old.len, new.len) > edit_len) { // more than an edit: a start again
                if (l.weak) return;
                c.fresh = 0;
            }
            c.at = .{ .src = q };
            return c.learn(old, new);
        }
    }

    fn learn(c: *Copy, old: []const u32, new: []const u32) void {
        if (old.len == 0 or new.len == 0 or old.len > edit_len or new.len > edit_len) return;
        for (c.edits[0..c.n_edits]) |*x| // (known: one that failed stays so)
            if (std.mem.eql(u32, x.old[0..x.n_old], old) and std.mem.eql(u32, x.new[0..x.n_new], new)) return;
        if (c.n_edits == max_edits) {
            std.mem.copyForwards(Edit, c.edits[0 .. max_edits - 1], c.edits[1..]);
            c.n_edits -= 1;
        }
        var x: Edit = .{ .n_old = old.len, .n_new = new.len };
        @memcpy(x.old[0..old.len], old);
        @memcpy(x.new[0..new.len], new);
        c.edits[c.n_edits] = x;
        c.n_edits += 1;
    }

    /// No place: the earlier one with the longest match of the last tokens, `need` at least.
    fn start(c: *Copy) void {
        const h = c.toks.items;
        if (h.len <= c.need) return;
        var best: usize = c.need - 1;
        var q: usize = c.prev.items[h.len - 1];
        for (0..tries) |_| {
            if (q == 0) break;
            var n: usize = 0;
            while (n < q and n < 4 * most_match and h[q - 1 - n] == h[h.len - 1 - n]) n += 1;
            if (n > best) {
                best = n;
                c.at = .{ .src = q };
            }
            q = c.prev.items[q - 1];
        }
        if (c.at == null) return;
        c.lost = null;
        c.run = @floatFromInt(best);
        c.fresh = 0;
    }
};

const testing = std.testing;

/// Rounds over `want` after `prompt`: long ones as proposed, else 6 tokens of a usual
/// drafter; the rounds they took.
fn play(c: *Copy, prompt: []const u32, want: []const u32) !struct { rounds: usize, long: usize, longest: usize } {
    var h: std.ArrayList(u32) = .empty;
    defer h.deinit(testing.allocator);
    var out: std.ArrayList(u32) = .empty;
    defer out.deinit(testing.allocator);
    try h.appendSlice(testing.allocator, prompt);
    var i: usize = 0;
    var r: usize = 0;
    var long: usize = 0;
    var longest: usize = 0;
    try h.append(testing.allocator, want[0]); // the pending token
    while (i + 1 < want.len) : (r += 1) {
        const left = want.len - i - 1;
        const n = try c.propose(h.items, left, &out);
        var ok: usize = 0;
        while (ok < n and out.items[ok] == want[i + 1 + ok]) ok += 1;
        const got = @min(left, if (n > 0) ok + 1 else 6);
        if (n > 0) {
            c.observe(n + 1, ok, @intFromFloat(1e6 * (18 + 0.65 * @as(f64, @floatFromInt(n + 1)))), false);
            long += 1;
            longest = @max(longest, ok);
        } else c.usual(got, 21 * std.time.ns_per_ms);
        try h.appendSlice(testing.allocator, want[i + 1 ..][0..got]);
        i += got;
    }
    return .{ .rounds = r, .long = long, .longest = longest };
}

test "copied text: rounds grow with what held, an edit is learned, new text keeps the usual drafter" {
    var prng = std.Random.DefaultPrng.init(5);
    const rnd = prng.random();
    // 1,200 tokens of text; token 7 in it every 50 becomes 8, 9
    var src: [1200]u32 = undefined;
    for (&src, 0..) |*x, i| x.* = if (i % 50 == 30) 7 else 100 + rnd.uintLessThan(u32, 5000);
    var want: std.ArrayList(u32) = .empty;
    defer want.deinit(testing.allocator);
    for (src) |x| try want.appendSlice(testing.allocator, if (x == 7) &.{ 8, 9 } else &.{x});
    var c = Copy.init(testing.allocator);
    defer c.deinit();
    const same = try play(&c, &src, &src); // word for word: ~200 rounds of 6
    try testing.expect(same.rounds <= 14 and same.longest >= 200);
    const edited = try play(&c, &src, want.items); // another history: it starts over
    try testing.expect(edited.rounds <= 24 and edited.longest >= 100); // well past one edit
    try testing.expectEqual(@as(usize, 1), c.n_edits);
    try testing.expect(c.edits[0].hits > 15 and c.edits[0].misses == 0);
    // text with short repeats only: no long round
    for (want.items, 0..) |*x, i| x.* = if (i % 40 < 9) @intCast(i % 40) else 100 + rnd.uintLessThan(u32, 5000);
    try testing.expectEqual(@as(usize, 0), (try play(&c, &src, want.items)).long);
    // starts that fail ask for longer matches
    for (want.items, 0..) |*x, i| x.* = if (i % 40 < 16) @intCast(i % 40) else 100 + rnd.uintLessThan(u32, 5000);
    try testing.expect((try play(&c, &src, want.items)).long <= 3);
}

test "long rounds that lose their rows get shorter and rare, and a real copy brings them back" {
    var c = Copy.init(testing.allocator);
    defer c.deinit();
    var out: std.ArrayList(u32) = .empty;
    defer out.deinit(testing.allocator);
    var h: [900]u32 = undefined;
    for (&h, 0..) |*x, i| x.* = 100 + @as(u32, @intCast(i % 600)); // 300 tokens written again so far
    const first = try c.propose(&h, 200, &out);
    try testing.expect(first > 100);
    for (0..3) |_| {
        _ = try c.propose(&h, 200, &out);
        c.observe(first + 1, 4, 250 * std.time.ns_per_ms, false);
    }
    try testing.expect(try c.propose(&h, 200, &out) == 0); // five tokens in 250 ms: the usual drafter's
    for (0..200) |_| c.usual(5, 40 * std.time.ns_per_ms);
    const again = try c.propose(&h, 200, &out); // later it is tried again,
    try testing.expect(again > 0);
    for (0..6) |_| {
        const n = try c.propose(&h, 200, &out);
        c.observe(n + 1, n, 60 * std.time.ns_per_ms, false);
    }
    try testing.expect(try c.propose(&h, 200, &out) > 100); // and is as long as before when it holds
}

test "text that repeats itself is drafted past the history's end" {
    var c = Copy.init(testing.allocator);
    defer c.deinit();
    var out: std.ArrayList(u32) = .empty;
    defer out.deinit(testing.allocator);
    var h: [60]u32 = undefined;
    for (&h, 0..) |*x, i| x.* = @intCast(i % 3);
    try testing.expectEqual(@as(usize, 40), try c.propose(&h, 40, &out));
    for (out.items, 60..) |x, i| try testing.expectEqual(@as(u32, @intCast(i % 3)), x);
}

test "round times: the guess at first, then the rounds seen" {
    var c = Copy.init(testing.allocator);
    defer c.deinit();
    try testing.expectApproxEqAbs(18 + 0.65 * 64.0, c.roundMs(64), 1e-6);
    for (0..40) |i| c.observe(20 + 10 * (i % 10), 0, (30 + 2 * (20 + 10 * (i % 10))) * std.time.ns_per_ms, false);
    try testing.expectApproxEqAbs(158, c.roundMs(64), 12);
}
