//! The VRAM expert cache's slots for a file with experts of several sizes (tcq3r beside tcq4; bp2 and q6 too): every
//! slab of the pool holds slots of one size, so no slot carries another format's padding. One size for two would leave
//! 24 % of a tcq3r expert's slot empty: with a quarter of the experts at 4 bits and 4 GiB of slots, 84 % of a session's
//! expert uses are served from VRAM with one size and 88 % with two (counts of a real session, best fixed choice).
//! Here: how many slabs and slots each size gets (split), and which entries move when that changes (place).
const std = @import("std");
const Slots = @import("xslots.zig").Slots;
const N = @import("xslots.zig").max_classes;

/// Bytes of a slot of each class (smallest first; n of them), and slots a slab. A slab need not be a multiple of unit
/// (the real sizes' is not), so its first slot starts at the next number: every slot lies wholly in its slab, and
/// number * unit / slab names it.
pub const Shape = struct {
    n: usize,
    bytes: [N]usize = @splat(0),
    per: [N]usize = @splat(0),
    unit: usize, // slot numbers count these from the pool's start

    pub fn of(sizes: []const usize, slab: usize) ?Shape {
        if (sizes.len < 2 or sizes.len > N) return null;
        var unit: usize = 0;
        for (sizes) |b| unit = std.math.gcd(unit, b);
        if (unit == 0 or unit % 16 != 0) return null;
        const room = slab -| (unit - std.math.gcd(slab, unit)); // less the most a slab's start is rounded up
        var s: Shape = .{ .n = sizes.len, .unit = unit };
        for (sizes, 0..) |b, c| {
            if (room / b == 0) return null;
            s.bytes[c] = b;
            s.per[c] = room / b;
        }
        return s;
    }

    /// Slot k of slab b, as a slot number.
    pub fn number(s: Shape, slab: usize, b: usize, k: usize, c: usize) u32 {
        const first = std.math.divCeil(usize, b * slab, s.unit) catch unreachable;
        return @intCast(first + k * s.bytes[c] / s.unit);
    }
};

/// Slabs of each class and each layer's slots of it (zero past the shape's n). on[l]: the layer has slots at all.
pub const Split = struct { slabs: [N]usize, q: [N][]usize };

/// The best use of `slabs` slabs by the experts' counts now: the slabs by uses a byte, then each class's slots to its most
/// used experts of all layers, at least `least` for a layer that has such experts. Without counts, by the classes' bytes.
pub fn split(a: std.mem.Allocator, s: *const Slots, sh: Shape, slabs: usize, on: []const bool, least: usize) !Split {
    const L = s.layers;
    const E = s.experts;
    const It = struct { i: u32, v: f32 };
    var lists: [N]std.ArrayList(It) = @splat(.empty);
    var have: [N][]usize = undefined; // a layer's experts of each class
    for (&have) |*h| {
        h.* = try a.alloc(usize, L);
        @memset(h.*, 0);
    }
    for (0..L) |l| if (on[l]) for (0..E) |e| {
        const i = l * E + e;
        const c = s.classOf(i);
        have[c][l] += 1;
        try lists[c].append(a, .{ .i = @intCast(i), .v = s.score(i) });
    };
    for (&lists) |*l| std.mem.sort(It, l.items, {}, struct {
        fn f(_: void, x: It, y: It) bool {
            return x.v > y.v or (x.v == y.v and x.i < y.i);
        }
    }.f);
    // slab by slab to the class whose next slabful is used most (nothing used: whose experts are least covered)
    var got: [N]usize = @splat(0);
    for (0..slabs) |_| {
        var best: usize = 0;
        var gain: f64 = -1;
        var bare: f64 = -1;
        for (0..sh.n) |c| {
            const n = lists[c].items.len;
            const from = @min(n, got[c] * sh.per[c]);
            const to = @min(n, from + sh.per[c]);
            var g: f64 = 0;
            for (lists[c].items[from..to]) |x| g += x.v;
            const b: f64 = if (n == 0) 0 else 1 - @as(f64, @floatFromInt(from)) / @as(f64, @floatFromInt(n));
            if (g > gain or (g == gain and b > bare)) {
                best = c;
                gain = g;
                bare = b;
            }
        }
        got[best] += 1;
    }
    var out: Split = .{ .slabs = got, .q = undefined };
    for (0..N) |c| {
        const q = try a.alloc(usize, L);
        out.q[c] = q;
        var left = got[c] * sh.per[c];
        for (q, have[c]) |*v, h| {
            v.* = @min(least, h, left);
            left -= v.*;
        }
        // (a layer's own floor covers its first ones)
        const seen = try a.alloc(usize, L);
        @memset(seen, 0);
        for (lists[c].items) |x| {
            if (left == 0 or x.v <= 0) break;
            const l = x.i / E;
            seen[l] += 1;
            if (seen[l] <= q[l]) continue;
            q[l] += 1;
            left -= 1;
        }
        while (left > 0) { // unused experts: a slot a layer in turn
            const before = left;
            for (q, have[c]) |*v, h| if (left > 0 and v.* < h) {
                v.* += 1;
                left -= 1;
            };
            if (left == before) break; // every expert of the class has one
        }
    }
    return out;
}

/// The counts that a split's slots can hold: what another one must beat.
pub fn worth(a: std.mem.Allocator, s: *const Slots, q: [N][]const usize) !f64 {
    const buf = try a.alloc(f32, s.experts);
    var sum: f64 = 0;
    for (0..s.layers) |l| for (0..N) |c| {
        var n: usize = 0;
        for (0..s.experts) |e| if (s.classOf(l * s.experts + e) == c) {
            buf[n] = s.score(l * s.experts + e);
            n += 1;
        };
        std.mem.sort(f32, buf[0..n], {}, std.sort.desc(f32));
        for (buf[0..@min(n, q[c][l])]) |v| sum += v;
    };
    return sum;
}

pub const Move = struct { slot: u32, from: u32, to: u32 }; // slot (the new layout's), slot numbers

/// Where the new slots lie, given each slab's class now (slabs [0, n); want[c] of them must be c's). from[sl] is the
/// slot number an entry has now, or null (empty). phys gets every slot's number; the moves are in an order that never
/// overwrites an entry still to be moved; lost lists slots whose entry has nowhere to wait and is given up.
pub fn place(a: std.mem.Allocator, sh: Shape, slab: usize, classes: []u8, want: [N]usize, class_of: []const u8, from: []const ?u32, phys: []u32) !struct { moves: []Move, lost: []u32 } {
    // slabs change class as few times as it takes: the last ones of a class that has too many
    var have: [N]usize = @splat(0);
    for (classes) |c| have[c] += 1;
    const fixed = try a.alloc(bool, classes.len); // keeps its class, so its entries stay
    @memset(fixed, true);
    var b = classes.len;
    while (b > 0) {
        b -= 1;
        const c = classes[b];
        if (have[c] <= want[c]) continue;
        var d: u8 = 0;
        while (have[d] >= want[d]) d += 1;
        classes[b] = d;
        fixed[b] = false;
        have[c] -= 1;
        have[d] += 1;
    }
    var taken = try std.DynamicBitSetUnmanaged.initEmpty(a, classes.len * slab / sh.unit);
    const stays = try a.alloc(bool, phys.len);
    for (from, phys, stays) |f, *p, *st| {
        st.* = false;
        const n = f orelse continue;
        const at = @as(usize, n) * sh.unit / slab;
        if (at >= classes.len or !fixed[at]) continue;
        p.* = n;
        st.* = true;
        taken.set(n);
    }
    const Free = struct {
        b: usize = 0,
        k: usize = 0,
        c: usize,
        want: bool, // fixed slabs, or the others
        fn next(f: *@This(), shp: Shape, sb: usize, cl: []const u8, fx: []const bool, tk: *std.DynamicBitSetUnmanaged) ?u32 {
            while (f.b < cl.len) : ({
                f.b += 1;
                f.k = 0;
            }) {
                if (cl[f.b] != f.c or fx[f.b] != f.want) continue;
                while (f.k < shp.per[f.c]) {
                    const n = shp.number(sb, f.b, f.k, f.c);
                    f.k += 1;
                    if (tk.isSet(n)) continue;
                    tk.set(n);
                    return n;
                }
            }
            return null;
        }
    };
    var old: [N]Free = undefined;
    var new: [N]Free = undefined;
    for (&old, &new, 0..) |*o, *w, c| {
        o.* = .{ .c = c, .want = true };
        w.* = .{ .c = c, .want = false };
    }
    var moves: std.ArrayList(Move) = .empty;
    var late: std.ArrayList(Move) = .empty;
    var lost: std.ArrayList(u32) = .empty;
    for ([_]bool{ true, false }) |entries| for (from, phys, stays, class_of, 0..) |f, *p, st, c, sl| {
        if (st or (f != null) != entries) continue; // entries first: they need the slabs that keep their class
        if (old[c].next(sh, slab, classes, fixed, &taken)) |n| {
            p.* = n;
            if (f) |x| try moves.append(a, .{ .slot = @intCast(sl), .from = x, .to = n });
            continue;
        }
        p.* = new[c].next(sh, slab, classes, fixed, &taken) orelse return error.NoRoom;
        const x = f orelse continue;
        // into a slab that changes class: only from one that goes (past the end), or it might read what was just written
        if (@as(usize, x) * sh.unit / slab >= classes.len) try late.append(a, .{ .slot = @intCast(sl), .from = x, .to = p.* }) else try lost.append(a, @intCast(sl));
    };
    try moves.appendSlice(a, late.items);
    return .{ .moves = moves.items, .lost = lost.items };
}

const t = std.testing;

test "split: slabs go where the uses a byte are, floors hold, nothing used falls back to coverage" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const E = 16;
    var s = try Slots.init(a, E, &.{ 0, 0, 0 }, .{ .half = std.math.inf(f32) });
    var cls: [3 * E]u8 = undefined;
    for (&cls, 0..) |*c, i| c.* = @intFromBool(i % 4 == 0); // a quarter at the larger size
    s.cls = &cls;
    const sh = Shape.of(&.{ 768, 1024 }, 4096).?; // 5 or 4 a slab
    try t.expectEqual(@as(usize, 256), sh.unit);
    const on = [_]bool{ true, true, false };
    const none = try split(a, &s, sh, 6, &on, 1);
    try t.expect(none.slabs[1] >= 1 and none.slabs[1] <= 2 and none.q[0][2] == 0 and none.q[1][2] == 0);
    var n: [2]usize = .{ 0, 0 };
    for (0..2) |c| for (none.q[c]) |v| {
        n[c] += v;
    };
    try t.expect(n[1] == @min(8, none.slabs[1] * 4) and n[0] == (6 - none.slabs[1]) * 5);
    // the small ones of layer 1 take all the uses
    for (0..E) |e| if (s.classOf(E + e) == 0) {
        for (0..10) |_| _ = s.lookup(1, e);
    };
    const hot = try split(a, &s, sh, 3, &on, 1);
    try t.expect(hot.slabs[1] == 0 and hot.q[0][1] == 12 and hot.q[0][0] >= 1);
    try t.expect(try worth(a, &s, hot.q) > 0);
    try t.expect(Shape.of(&.{ 768, 1024 }, 1000) == null); // no slot of the larger size in a slab
}

test "place: entries keep their slab's class or move once, into space no entry still waits in" {
    // a slab of whole units, and one that is not (as the real sizes': 64 MiB over 48 KiB); 2, 3 and 4 classes
    for ([_][]const usize{ &.{ 768, 1024 }, &.{ 512, 768, 1024 }, &.{ 512, 768, 1024, 1536 } }) |sizes|
        for ([_]usize{ 4096, 4000 }) |slab| try placeRounds(sizes, slab);
}

fn placeRounds(sizes: []const usize, slab: usize) !void {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sh = Shape.of(sizes, slab).?;
    for (0..6) |b| for (0..sh.n) |c| for (0..sh.per[c]) |k| { // every slot wholly in its slab, on its unit
        const at = @as(usize, sh.number(slab, b, k, c)) * sh.unit;
        try t.expect(at >= b * slab and at + sh.bytes[c] <= (b + 1) * slab and at % 16 == 0);
    };
    var prng = std.Random.DefaultPrng.init(9);
    const rnd = prng.random();
    for (0..300) |_| {
        const was = rnd.intRangeAtMost(usize, 1, 6);
        const now = rnd.intRangeAtMost(usize, 1, 6);
        var classes: [6]u8 = undefined;
        for (&classes) |*c| c.* = rnd.uintLessThan(u8, @intCast(sh.n));
        // a pool of `was` slabs, some slots full: mem names the entry at every slot number
        var mem: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        var ents: std.ArrayList(struct { n: u32, c: u8 }) = .empty;
        for (0..was) |b| for (0..sh.per[classes[b]]) |k| if (rnd.boolean()) {
            const n = sh.number(slab, b, k, classes[b]);
            try mem.put(a, n, @intCast(ents.items.len));
            try ents.append(a, .{ .n = n, .c = classes[b] });
        };
        for (classes[@min(was, now)..]) |*c| c.* = 0; // slabs mapped anew
        var want: [N]usize = @splat(0);
        for (0..now) |_| want[rnd.uintLessThan(usize, sh.n)] += 1;
        var from_c: [N + 1]usize = @splat(0); // the class's first slot
        for (0..N) |c| from_c[c + 1] = from_c[c] + want[c] * sh.per[c];
        const total = from_c[N];
        const cl = try a.alloc(u8, total);
        const from = try a.alloc(?u32, total);
        const who = try a.alloc(?u32, total);
        @memset(from, null);
        @memset(who, null);
        for (0..N) |c| @memset(cl[from_c[c]..from_c[c + 1]], @intCast(c));
        var at = from_c;
        for (ents.items, 0..) |e, i| if (at[e.c] < from_c[@as(usize, e.c) + 1]) {
            from[at[e.c]] = e.n;
            who[at[e.c]] = @intCast(i);
            at[e.c] += 1;
        };
        const phys = try a.alloc(u32, total);
        const r = try place(a, sh, slab, classes[0..now], want, cl, from, phys);
        var got: [N]usize = @splat(0);
        for (classes[0..now]) |c| got[c] += 1;
        try t.expectEqual(want, got);
        for (r.moves) |m| { // as the copies run
            const x = mem.get(m.from).?;
            try t.expectEqual(who[m.slot].?, x); // not overwritten yet
            for (0..sh.bytes[cl[m.slot]] / sh.unit) |d| _ = mem.remove(m.to + @as(u32, @intCast(d)));
            try mem.put(a, m.to, x);
        }
        var seen = try std.DynamicBitSetUnmanaged.initEmpty(a, now * slab / sh.unit);
        for (phys, cl, who, 0..) |p, c, w, sl| {
            const b = @as(usize, p) * sh.unit / slab;
            try t.expect(b < now and classes[b] == c);
            try t.expect((@as(usize, p) * sh.unit + sh.bytes[c] - 1) / slab == b);
            for (0..sh.bytes[c] / sh.unit) |d| { // no two slots overlap
                try t.expect(!seen.isSet(p + d));
                seen.set(p + d);
            }
            if (w) |x| if (std.mem.indexOfScalar(u32, r.lost, @intCast(sl)) == null) try t.expectEqual(x, mem.get(p).?);
        }
    }
}
