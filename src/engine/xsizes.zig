//! The VRAM expert cache's slots for a file with experts of two sizes (tcq3r beside tcq4): every slab of the pool holds slots
//! of one size, so no slot carries another format's padding. One size for both would leave 24 % of a tcq3r expert's slot
//! empty: with a quarter of the experts at 4 bits and 4 GiB of slots, 84 % of a session's expert uses are served from VRAM with
//! one size and 88 % with two (counts of a real session, best fixed choice).
//! Here: how many slabs and slots each size gets (split), and which entries move when that changes (place).
const std = @import("std");
const Slots = @import("xslots.zig").Slots;

/// Bytes of a slot of each class, and slots a slab. A slab need not be a multiple of unit (the real sizes' is not), so
/// its first slot starts at the next number: every slot lies wholly in its slab, and number * unit / slab names it.
pub const Shape = struct {
    bytes: [2]usize,
    per: [2]usize,
    unit: usize, // slot numbers count these from the pool's start

    pub fn of(small: usize, large: usize, slab: usize) ?Shape {
        const unit = std.math.gcd(small, large);
        const room = slab -| (unit - std.math.gcd(slab, unit)); // less the most a slab's start is rounded up
        const s: Shape = .{ .bytes = .{ small, large }, .per = .{ room / small, room / large }, .unit = unit };
        return if (s.per[1] == 0 or s.unit % 16 != 0) null else s;
    }

    /// Slot k of slab b, as a slot number.
    pub fn number(s: Shape, slab: usize, b: usize, k: usize, c: u1) u32 {
        const first = std.math.divCeil(usize, b * slab, s.unit) catch unreachable;
        return @intCast(first + k * s.bytes[c] / s.unit);
    }
};

/// Slabs for the larger size (the rest take the smaller) and each layer's slots of both. on[l]: the layer has slots at all.
pub const Split = struct { large: usize, q: [2][]usize };

/// The best use of `slabs` slabs by the experts' counts now: the slabs by uses a byte, then each class's slots to its most
/// used experts of all layers, at least `least` for a layer that has such experts. Without counts, by the classes' bytes.
pub fn split(a: std.mem.Allocator, s: *const Slots, sh: Shape, slabs: usize, on: []const bool, least: usize) !Split {
    const L = s.layers;
    const E = s.experts;
    const It = struct { i: u32, v: f32 };
    var lists: [2]std.ArrayList(It) = .{ .empty, .empty };
    var have: [2][]usize = undefined; // a layer's experts of each class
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
    var got = [2]usize{ 0, 0 };
    for (0..slabs) |_| {
        var gain: [2]f64 = .{ 0, 0 };
        var bare: [2]f64 = .{ 0, 0 };
        for (0..2) |c| {
            const n = lists[c].items.len;
            const from = @min(n, got[c] * sh.per[c]);
            const to = @min(n, from + sh.per[c]);
            for (lists[c].items[from..to]) |x| gain[c] += x.v;
            bare[c] = if (n == 0) 0 else 1 - @as(f64, @floatFromInt(from)) / @as(f64, @floatFromInt(n));
        }
        got[if (gain[1] > gain[0] or (gain[1] == gain[0] and bare[1] > bare[0])) 1 else 0] += 1;
    }
    var out: Split = .{ .large = got[1], .q = undefined };
    for (0..2) |c| {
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
pub fn worth(a: std.mem.Allocator, s: *const Slots, q: [2][]const usize) !f64 {
    const buf = try a.alloc(f32, s.experts);
    var sum: f64 = 0;
    for (0..s.layers) |l| for (0..2) |c| {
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

/// Where the new slots lie, given each slab's class now (slabs [0, n), 0 or 1; `large` of them must be 1). from[sl] is the
/// slot number an entry has now, or null (empty). phys gets every slot's number; the moves are in an order that never
/// overwrites an entry still to be moved; lost lists slots whose entry has nowhere to wait and is given up.
pub fn place(a: std.mem.Allocator, sh: Shape, slab: usize, classes: []u8, large: usize, class_of: []const u8, from: []const ?u32, phys: []u32) !struct { moves: []Move, lost: []u32 } {
    // slabs change class as few times as it takes: the last ones of the class that has too many
    var ones: usize = 0;
    for (classes) |c| ones += c;
    const fixed = try a.alloc(bool, classes.len); // keeps its class, so its entries stay
    @memset(fixed, true);
    var b = classes.len;
    while (ones != large) {
        b -= 1;
        const c: u8 = if (ones > large) 1 else 0;
        if (classes[b] != c) continue;
        classes[b] = 1 - c;
        fixed[b] = false;
        if (c == 1) ones -= 1 else ones += 1;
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
        c: u1,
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
    var old = [2]Free{ .{ .c = 0, .want = true }, .{ .c = 1, .want = true } };
    var new = [2]Free{ .{ .c = 0, .want = false }, .{ .c = 1, .want = false } };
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
    const sh = Shape.of(768, 1024, 4096).?; // 5 or 4 a slab
    try t.expectEqual(@as(usize, 256), sh.unit);
    const on = [_]bool{ true, true, false };
    const none = try split(a, &s, sh, 6, &on, 1);
    try t.expect(none.large >= 1 and none.large <= 2 and none.q[0][2] == 0 and none.q[1][2] == 0);
    var n: [2]usize = .{ 0, 0 };
    for (0..2) |c| for (none.q[c]) |v| {
        n[c] += v;
    };
    try t.expect(n[1] == @min(8, none.large * 4) and n[0] == (6 - none.large) * 5);
    // the small ones of layer 1 take all the uses
    for (0..E) |e| if (s.classOf(E + e) == 0) {
        for (0..10) |_| _ = s.lookup(1, e);
    };
    const hot = try split(a, &s, sh, 3, &on, 1);
    try t.expect(hot.large == 0 and hot.q[0][1] == 12 and hot.q[0][0] >= 1);
    try t.expect(try worth(a, &s, hot.q) > 0);
    try t.expect(Shape.of(768, 1024, 1000) == null); // no slot of the larger size in a slab
}

test "place: entries keep their slab's class or move once, into space no entry still waits in" {
    // a slab of whole units, and one that is not (as the real sizes': 64 MiB over 48 KiB)
    for ([_]usize{ 4096, 4000 }) |slab| try placeRounds(slab);
}

fn placeRounds(slab: usize) !void {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sh = Shape.of(768, 1024, slab).?;
    for (0..6) |b| for (0..2) |c| for (0..sh.per[c]) |k| { // every slot wholly in its slab
        const at = @as(usize, sh.number(slab, b, k, @intCast(c))) * sh.unit;
        try t.expect(at >= b * slab and at + sh.bytes[c] <= (b + 1) * slab);
    };
    var prng = std.Random.DefaultPrng.init(9);
    const rnd = prng.random();
    for (0..300) |_| {
        const was = rnd.intRangeAtMost(usize, 1, 6);
        const now = rnd.intRangeAtMost(usize, 1, 6);
        var classes: [6]u8 = undefined;
        for (&classes) |*c| c.* = rnd.int(u1);
        // a pool of `was` slabs, some slots full: mem names the entry at every slot number
        var mem: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        var ents: std.ArrayList(struct { n: u32, c: u8 }) = .empty;
        for (0..was) |b| for (0..sh.per[classes[b]]) |k| if (rnd.boolean()) {
            const n = sh.number(slab, b, k, @intCast(classes[b]));
            try mem.put(a, n, @intCast(ents.items.len));
            try ents.append(a, .{ .n = n, .c = classes[b] });
        };
        for (classes[@min(was, now)..]) |*c| c.* = 0; // slabs mapped anew
        const large = rnd.intRangeAtMost(usize, 0, now);
        const q = [2]usize{ (now - large) * sh.per[0], large * sh.per[1] };
        const total = q[0] + q[1];
        const cl = try a.alloc(u8, total);
        const from = try a.alloc(?u32, total);
        const who = try a.alloc(?u32, total);
        @memset(from, null);
        @memset(who, null);
        for (cl, 0..) |*c, sl| c.* = @intFromBool(sl >= q[0]);
        var at = [2]usize{ 0, q[0] };
        for (ents.items, 0..) |e, i| if (at[e.c] < (if (e.c == 0) q[0] else total)) {
            from[at[e.c]] = e.n;
            who[at[e.c]] = @intCast(i);
            at[e.c] += 1;
        };
        const phys = try a.alloc(u32, total);
        const r = try place(a, sh, slab, classes[0..now], large, cl, from, phys);
        var ones: usize = 0;
        for (classes[0..now]) |c| ones += c;
        try t.expectEqual(large, ones);
        for (r.moves) |m| { // as the copies run
            const x = mem.get(m.from).?;
            try t.expectEqual(who[m.slot].?, x); // not overwritten yet
            const c = cl[m.slot];
            for (0..sh.bytes[c] / sh.unit) |d| _ = mem.remove(m.to + @as(u32, @intCast(d)));
            try mem.put(a, m.to, x);
        }
        var seen = try std.DynamicBitSetUnmanaged.initEmpty(a, now * slab / sh.unit);
        for (phys, cl, who, 0..) |p, c, w, sl| {
            const b = @as(usize, p) * sh.unit / slab;
            try t.expect(b < now and classes[b] == c);
            for (0..sh.bytes[c] / sh.unit) |d| { // no two slots overlap
                try t.expect(!seen.isSet(p + d));
                seen.set(p + d);
            }
            if (w) |x| if (std.mem.indexOfScalar(u32, r.lost, @intCast(sl)) == null) try t.expectEqual(x, mem.get(p).?);
        }
    }
}
