//! Long drafts for text the model writes again (a file with one rename): once the last tokens
//! occur earlier, a place in that source is followed, and one round checks as many of the
//! tokens after it as pay. A new place costs nothing at first: the usual drafter goes on until
//! `holds` tokens came as the source has them, as most places only look alike (code full of
//! the same calls). Then the length has no table and no limit of its own: the chance that a
//! token holds comes from the run so far and from how often such runs broke before, and a
//! round's time is fitted to the rounds seen; the length with the most expected tokens a ms
//! wins, if it beats the usual drafter's rounds. Edits are learned: once the text runs on with
//! the source again, the tokens that changed are drafted changed at the next such spot.
//! A numbered listing in the chat is a source without its numbers too (spec_bare): its lines
//! are tokenized again, so the tokens are those the model writes.
const std = @import("std");
const Tokenizer = @import("../../tokenizer/bpe.zig").Tokenizer;
const Listing = @import("spec_bare.zig").Listing;

/// The first drafts need this many equal tokens; more after starts that failed.
const first_match = 12;
const most_match = 96;
/// Equal tokens that find the place again after an edit, at most `window` past the old one.
const near_match = 3;
const window = 64;
/// A start is trusted with a long round once it copied this many tokens.
const holds = 20;
/// Rows of the first long round at a place, about.
const short = 16;
/// A long round must promise this much more than the usual ones: they are sure, it is a guess.
const margin = 1.3;
/// Tokens a hash covers (first_match or fewer) and places tried for a start.
const key_len = 8;
const tries = 16;
/// Longest edit remembered, and how many.
const edit_len = 8;
const max_edits = 16;
/// A source position with this bit is in `bare`; `gap` ends a listing there.
const in_bare = 1 << 31;
const gap = std.math.maxInt(u32);
/// Fewer drafts than this are the usual drafter's.
pub const least = 10;
/// A short round is the source's if all its drafts together hold this often, at least.
const short_hold = 0.8;

pub const Copy = struct {
    gpa: std.mem.Allocator,
    toks: std.ArrayList(u32) = .empty, // the history as last seen
    heads: std.AutoHashMapUnmanaged(u64, u32) = .empty, // key_len tokens -> the last end
    prev: std.ArrayList(u32) = .empty, // [end] the end before it with the same hash
    tok: ?*const Tokenizer = null, // for numbered listings; null: they stay as they are
    listing: Listing = .{},
    bare: std.ArrayList(u32) = .empty, // listings without numbers, a gap after each
    bare_prev: std.ArrayList(u32) = .empty,
    at: ?Place = null, // where the next token is expected
    lost: ?struct { src: usize, out: usize, weak: bool } = null, // the last mismatch: in the source, in the history; of a start that did not hold
    run: f64 = 0, // tokens copied in a row
    went: f64 = 0, // tokens copied from trusted places before this run, and how often those broke off (decayed)
    broke: f64 = 0,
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
    use_n: f64 = 1,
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
        c.listing.deinit(c.gpa);
        c.bare.deinit(c.gpa);
        c.bare_prev.deinit(c.gpa);
    }

    /// Drafts for the tokens after history (the pending one its last), at most `most`, into
    /// out: how many (0: the usual drafter's turn).
    pub fn propose(c: *Copy, history: []const u32, most: usize, out: *std.ArrayList(u32)) !usize {
        out.clearRetainingCapacity();
        try c.follow(history);
        if (c.at == null) c.start();
        const first = c.at orelse return 0;
        if (c.fresh != null) return 0;
        var p = first;
        var hold: f64 = 1;
        var sum: f64 = 1;
        var best: f64 = margin * c.use_tok / c.use_ms;
        var n: usize = 0;
        while (out.items.len < most) {
            const x = c.expect(p, out.items) orelse break;
            if (x.edit) |e| hold *= c.edits[e].chance();
            const k: f64 = @floatFromInt(out.items.len);
            if (k + 1 > @max(short, c.run - short)) break; // (a place just found: a short round first, then twice what held)
            hold *= 1 - (1 + c.broke) / (1 + c.broke + c.went + c.run + k);
            if (hold < 0.02) break;
            try out.append(c.gpa, x.tok);
            sum += hold;
            const rate = sum / c.roundMs(out.items.len + 1);
            if (rate > best) {
                best = rate;
                n = out.items.len;
            }
            p = x.next;
        }
        if (n < least) n = 0;
        out.shrinkRetainingCapacity(n);
        return n;
    }

    /// Where no long round can be had (a Mac's GPU takes four rows; the processor; several chats):
    /// out filled from a place that held, as the drafts of a usual round. False: the usual
    /// drafter's turn.
    pub fn fill(c: *Copy, history: []const u32, out: []u32) !bool {
        try c.follow(history);
        if (c.at == null) c.start();
        var p = c.at orelse return false;
        if (c.fresh != null or out.len == 0) return false;
        var hold: f64 = 1;
        for (out, 0..) |*t, i| {
            const x = c.expect(p, out[0..i]) orelse return false;
            if (x.edit) |e| hold *= c.edits[e].chance();
            hold *= 1 - (1 + c.broke) / (1 + c.broke + c.went + c.run + @as(f64, @floatFromInt(i)));
            if (hold < short_hold) return false;
            t.* = x.tok;
            p = x.next;
        }
        return true;
    }

    /// A long round of `rows` took ns and kept `accepted` drafts. grew: it also made buffers.
    pub fn observe(c: *Copy, rows: usize, accepted: usize, ns: u64, grew: bool) void {
        c.rounds += 1;
        c.drafted += rows - 1;
        c.accepted += accepted;
        c.ns += ns;
        if (grew) return;
        const x: f64 = @floatFromInt(rows);
        const y = @as(f64, @floatFromInt(ns)) / 1e6;
        for ([_]*f64{ &c.cw, &c.cx, &c.cy, &c.cxx, &c.cxy }, [_]f64{ 1, x, y, x * x, x * y }) |s, v| s.* = 0.9 * s.* + v;
    }

    /// Another round of the chat alone: the tokens it gave, its time with the drafts.
    pub fn usual(c: *Copy, tokens: usize, ns: u64) void {
        c.use_n = 0.9 * c.use_n + 1;
        c.use_tok = 0.9 * c.use_tok + @as(f64, @floatFromInt(tokens));
        c.use_ms = 0.9 * c.use_ms + @as(f64, @floatFromInt(ns)) / 1e6;
    }

    /// ms of a round of n rows: a line through the rounds seen and two guessed ones, a usual
    /// round's time more for every 32 rows (one PC, 50 ms a round: 31 rows 110 ms, 80 rows 200).
    pub fn roundMs(c: *const Copy, n: usize) f64 {
        const w = 0.1;
        const usual_ms = c.use_ms / c.use_n;
        const gx = [_]f64{ 16, 256 };
        var s = [_]f64{ c.cw, c.cx, c.cy, c.cxx, c.cxy };
        for (gx) |x| {
            const y = usual_ms * (1 + x / 32);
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
            try c.append(&c.toks, &c.prev, 0, t);
            c.step(t);
            if (c.tok) |tok| c.list(tok, t) catch c.listing.reset(); // (no memory: no drafts from it)
        }
    }

    /// t's text to the listing finder; a listing that ended goes into `bare`.
    fn list(c: *Copy, tok: *const Tokenizer, t: u32) !void {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(c.gpa);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(c.gpa);
        try tok.appendDecodedToken(c.gpa, &text, t);
        try c.listing.feed(c.gpa, text.items, &out);
        if (out.items.len == 0) return;
        const ids = try tok.encodeOrdinary(c.gpa, out.items);
        defer c.gpa.free(ids);
        for (ids) |x| try c.append(&c.bare, &c.bare_prev, in_bare, x);
        try c.append(&c.bare, &c.bare_prev, in_bare, gap);
    }

    /// The tokens a source position counts in: the history or the listings.
    fn source(c: *const Copy, src: usize) []const u32 {
        return if (src & in_bare != 0) c.bare.items else c.toks.items;
    }

    fn reset(c: *Copy) void {
        c.toks.clearRetainingCapacity();
        c.prev.clearRetainingCapacity();
        c.heads.clearRetainingCapacity();
        c.listing.reset();
        c.bare.clearRetainingCapacity();
        c.bare_prev.clearRetainingCapacity();
        c.at = null;
        c.lost = null;
        c.fresh = null;
        c.n_edits = 0;
        c.need = first_match;
    }

    /// Both sources share the table of ends: `mark` tells them apart.
    fn append(c: *Copy, toks: *std.ArrayList(u32), prev: *std.ArrayList(u32), mark: u32, t: u32) !void {
        try toks.ensureUnusedCapacity(c.gpa, 1);
        try prev.ensureUnusedCapacity(c.gpa, 1);
        try c.heads.ensureUnusedCapacity(c.gpa, 1);
        toks.appendAssumeCapacity(t);
        var before: u32 = 0;
        const end = toks.items.len;
        if (end >= key_len) {
            const e = c.heads.getOrPutAssumeCapacity(std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(toks.items[end - key_len ..])));
            if (e.found_existing) before = e.value_ptr.*;
            e.value_ptr.* = mark | @as(u32, @intCast(end));
        }
        prev.appendAssumeCapacity(before);
    }

    const Next = struct { tok: u32, next: Place, edit: ?usize = null };

    /// The token expected at p and the place after it (edit: the one it starts). A source that
    /// reaches the history's end goes on in the drafts so far (text that repeats itself).
    fn expect(c: *const Copy, p: Place, drafts: []const u32) ?Next {
        const h = c.toks.items;
        const e = p.e orelse c.editAt(p.src) orelse {
            const tok = if (p.src & in_bare != 0) blk: {
                const i = p.src - in_bare;
                if (i >= c.bare.items.len or c.bare.items[i] == gap) return null;
                break :blk c.bare.items[i];
            } else if (p.src < h.len) h[p.src] else if (p.src < h.len + drafts.len) drafts[p.src - h.len] else return null;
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
        const h = c.source(src);
        const at = src & ~@as(usize, in_bare);
        for (c.edits[0..c.n_edits], 0..) |*x, i| {
            if (x.dead() or at + x.n_old > h.len) continue;
            if (!std.mem.eql(u32, x.old[0..x.n_old], h[at..][0..x.n_old])) continue;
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
            if (p.off == 0 and c.source(p.src)[p.src & ~@as(usize, in_bare)] == t) { // as it was: the edit was not for here
                c.at = .{ .src = p.src + 1 };
                return;
            }
        }
        const weak = c.fresh != null;
        if (weak) c.need = @min(most_match, 2 * c.need);
        if (!weak) {
            c.went = 0.8 * (c.went + c.run);
            c.broke = 0.8 * (c.broke + 1);
        }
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
        const from = c.source(l.src);
        const mark = l.src & in_bare;
        const src = l.src - mark;
        var q = src + near_match;
        while (q <= @min(src + window, if (mark != 0) from.len else l.out)) : (q += 1) {
            if (!std.mem.eql(u32, from[q - near_match .. q], tail)) continue;
            c.lost = null;
            const old = from[src .. q - near_match];
            const new = h[l.out .. i + 1 - near_match];
            if (@max(old.len, new.len) > edit_len) { // more than an edit: a start again
                if (l.weak) return;
                c.fresh = 0;
            }
            c.at = .{ .src = mark | q };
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
            const from = c.source(q);
            const end = q & ~@as(usize, in_bare);
            var n: usize = 0;
            while (n < end and n < h.len and n < 4 * most_match and from[end - 1 - n] == h[h.len - 1 - n]) n += 1;
            if (n > best) {
                best = n;
                c.at = .{ .src = q };
            }
            q = if (q & in_bare != 0) c.bare_prev.items[end - 1] else c.prev.items[end - 1];
        }
        if (c.at == null) return;
        c.lost = null;
        c.run = @floatFromInt(best);
        c.fresh = if (best < first_match + holds) best - first_match else null; // (a long match has shown it already)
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
    const same = try play(&c, &src, &src); // word for word: 200 rounds of 6
    try testing.expect(same.rounds <= 18 and same.longest >= 200); // (the first three are the usual drafter's: the place is new)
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

test "short rounds take the source's tokens once a place held, and only then" {
    var prng = std.Random.DefaultPrng.init(11);
    var src: [200]u32 = undefined;
    for (&src) |*x| x.* = 100 + prng.random().uintLessThan(u32, 5000);
    var c = Copy.init(testing.allocator);
    defer c.deinit();
    var h: std.ArrayList(u32) = .empty;
    defer h.deinit(testing.allocator);
    try h.appendSlice(testing.allocator, &src);
    var out: [3]u32 = undefined;
    try h.appendSlice(testing.allocator, src[0..first_match]);
    try testing.expect(!try c.fill(h.items, &out)); // a place just found
    try h.appendSlice(testing.allocator, src[first_match..][0..holds]);
    try testing.expect(try c.fill(h.items, &out));
    try testing.expectEqualSlices(u32, src[first_match + holds ..][0..3], &out);
    try h.append(testing.allocator, 7); // off the source
    try testing.expect(!try c.fill(h.items, &out));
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
    for (0..60) |_| c.usual(6, 40 * std.time.ns_per_ms);
    try testing.expectApproxEqAbs(40 * 3, c.roundMs(64), 0.5);
    for (0..40) |i| c.observe(20 + 10 * (i % 10), 0, (30 + 2 * (20 + 10 * (i % 10))) * std.time.ns_per_ms, false);
    try testing.expectApproxEqAbs(158, c.roundMs(64), 12);
}

test "copied text: code that only looks like the source is left to the usual drafter" {
    // the answer calls what the source calls, in runs of 14 equal tokens, then goes its own way
    var prng = std.Random.DefaultPrng.init(9);
    const rnd = prng.random();
    var src: [1600]u32 = undefined;
    for (&src) |*x| x.* = 100 + rnd.uintLessThan(u32, 5000);
    var want: [900]u32 = undefined;
    var at: usize = 0;
    for (&want, 0..) |*x, i| {
        if (i % 30 == 0) at = rnd.uintLessThan(usize, src.len - 20);
        x.* = if (i % 30 < 14) src[at + i % 30] else 100 + rnd.uintLessThan(u32, 5000);
    }
    var c = Copy.init(testing.allocator);
    defer c.deinit();
    try testing.expectEqual(@as(usize, 0), (try play(&c, &src, &want)).long);
    // runs of 40: the places hold long enough to be tried, with short rounds
    for (&want, 0..) |*x, i| {
        if (i % 60 == 0) at = rnd.uintLessThan(usize, src.len - 50);
        x.* = if (i % 60 < 40) src[at + i % 60] else 100 + rnd.uintLessThan(u32, 5000);
    }
    const tried = try play(&c, &src, &want);
    try testing.expect(tried.longest <= 2 * short);
}

test "copied text: a numbered listing is copied without its numbers" {
    const a = testing.allocator;
    var vocab: [256]u8 = undefined;
    var pieces: [256][]const u8 = undefined;
    for (&vocab, &pieces, 0..) |*b, *p, i| {
        b.* = @intCast(i);
        p.* = b[0..1];
    }
    // (a tab is one token with the letter after it, as in the model's vocabulary)
    const all = pieces ++ [_][]const u8{"\tv"};
    var tok = try Tokenizer.init(a, &all, &.{.{ '\t', 'v', 256 }}, &.{});
    defer tok.deinit();
    for ([_][]const u8{ "{d: >6}\t", "{d}: ", "{d}|" }, [_][]const u8{ "\n", "\r\n", "\n" }) |fmt, eol| {
        var listed: std.ArrayList(u8) = .empty;
        defer listed.deinit(a);
        var plain: std.ArrayList(u8) = .empty;
        defer plain.deinit(a);
        var prng = std.Random.DefaultPrng.init(3);
        const rnd = prng.random();
        try listed.appendSlice(a, "read:\n");
        for (1..61) |i| {
            var line: [40]u8 = undefined;
            const s = try std.fmt.bufPrint(&line, "var x{d} = {d};{s}", .{ rnd.uintLessThan(u32, 100000), rnd.uintLessThan(u32, 100000), eol });
            switch (fmt[fmt.len - 1]) {
                '\t' => try listed.print(a, "{d: >6}\t{s}", .{ i, s }),
                ' ' => try listed.print(a, "{d}: {s}", .{ i, s }),
                else => try listed.print(a, "{d}|{s}", .{ i, s }),
            }
            try plain.appendSlice(a, s);
        }
        try listed.appendSlice(a, "end\nwrite it:\n");
        const prompt = try tok.encodeOrdinary(a, listed.items);
        defer a.free(prompt);
        const want = try tok.encodeOrdinary(a, plain.items);
        defer a.free(want);
        var without = Copy.init(a);
        defer without.deinit();
        const before = try play(&without, prompt, want);
        var with = Copy.init(a);
        defer with.deinit();
        with.tok = &tok;
        const after = try play(&with, prompt, want);
        // without the listing's lines no round runs past a line
        try testing.expect(before.longest < 40);
        try testing.expect(after.longest >= 200 and after.rounds * 2 < before.rounds);
        // to the listing's end: nothing is drafted from past it
        var out: std.ArrayList(u32) = .empty;
        defer out.deinit(a);
        var h: std.ArrayList(u32) = .empty;
        defer h.deinit(a);
        try h.appendSlice(a, prompt);
        try h.appendSlice(a, want);
        const n = try with.propose(h.items, 100, &out);
        for (out.items[0..n]) |t| try testing.expect(t != gap);
    }
}
