//! Who stands where in the layers of a graph (layout.zig).
const std = @import("std");
const Item = @import("layout.zig").Item;
const Part = @import("layout.zig").Part;
const Allocator = std.mem.Allocator;

/// Who stands beside whom: each at the middle of those it is joined to, some times down and up, and the
/// order with the fewest crossings is kept.
pub fn order(a: Allocator, items: []Item, parts: []const Part, rows: []std.ArrayList(usize)) !void {
    for (rows) |r| for (r.items, 0..) |i, k| {
        items[i].order = @floatFromInt(k);
    };
    const best = try a.alloc(f64, items.len);
    for (items, best) |x, *b| b.* = x.order;
    var fewest = crossings(items, parts);
    for (0..12) |round| {
        if (fewest == 0) break;
        const down = round % 2 == 0;
        for (0..rows.len) |k_| {
            const k = if (down) k_ else rows.len - 1 - k_;
            for (rows[k].items) |i| {
                var sum: f64 = 0;
                var n: f64 = 0;
                for (parts) |p| {
                    const me, const other = if (down) .{ p.low, p.up } else .{ p.up, p.low };
                    if (me != i) continue;
                    sum += items[other].order;
                    n += 1;
                }
                if (n > 0) items[i].order = sum / n;
            }
            std.mem.sort(usize, rows[k].items, @as([]const Item, items), struct {
                fn less(all: []const Item, x: usize, y: usize) bool {
                    return all[x].order < all[y].order;
                }
            }.less);
            for (rows[k].items, 0..) |i, j| items[i].order = @floatFromInt(j);
        }
        const now = crossings(items, parts);
        if (now < fewest) {
            fewest = now;
            for (items, best) |x, *b| b.* = x.order;
        }
    }
    for (items, best) |*x, b| x.order = b;
    for (rows) |*r| std.mem.sort(usize, r.items, @as([]const Item, items), struct {
        fn less(all: []const Item, x: usize, y: usize) bool {
            return all[x].order < all[y].order;
        }
    }.less);
}

fn crossings(items: []const Item, parts: []const Part) usize {
    var n: usize = 0;
    for (parts, 0..) |p, i| for (parts[i + 1 ..]) |q| {
        if (items[p.up].layer != items[q.up].layer) continue;
        const u = items[p.up].order - items[q.up].order;
        const l = items[p.low].order - items[q.low].order;
        n += @intFromBool(u * l < 0);
    };
    return n;
}

/// Each as near as it can be to the middle of those it is joined to, none over its neighbour.
pub fn set(a: Allocator, items: []Item, parts: []const Part, rows: []const std.ArrayList(usize), gap: usize) !void {
    for (rows) |r| {
        var x: f64 = 0;
        for (r.items) |i| {
            const w: f64 = @floatFromInt(items[i].want);
            x += @floatFromInt(items[i].lead);
            items[i].at = x + w / 2;
            x += w + @as(f64, @floatFromInt(gap));
        }
    }
    const wish = try a.alloc(f64, items.len);
    for (items) |*x| x.weight = if (x.node == null) 4 else 1; // a passing edge stays straight
    for (0..24) |round| {
        const which: enum { up, low, both } = if (round >= 18) .both else if (round % 2 == 0) .up else .low;
        for (0..rows.len) |k_| {
            const r = rows[if (round % 2 == 0) k_ else rows.len - 1 - k_].items;
            for (r) |i| {
                var sum: f64 = 0;
                var n: f64 = 0;
                for (parts) |p| {
                    if (p.low == i and which != .low) {
                        sum += items[p.up].at;
                        n += 1;
                    }
                    if (p.up == i and which != .up) {
                        sum += items[p.low].at;
                        n += 1;
                    }
                }
                wish[i] = if (n > 0) sum / n else items[i].at;
            }
            try spread(a, items, r, wish, gap);
        }
    }
    try straighten(a, items, parts, rows, wish, gap);
    var least: f64 = std.math.floatMax(f64);
    for (items) |x| least = @min(least, x.at - @as(f64, @floatFromInt(x.want / 2)));
    for (rows) |r| {
        var from: usize = 0;
        for (r.items) |i| {
            const x = &items[i];
            // (one that hangs on nothing stands right behind the one before it)
            const m: usize = if (alone(parts, i)) 0 else @intFromFloat(@max(0, @round(x.at - least)));
            from += x.lead;
            x.mid = @max(m, from + x.want / 2);
            from = x.mid - x.want / 2 + x.want + gap;
        }
    }
}

fn alone(parts: []const Part, i: usize) bool {
    for (parts) |p| if (p.up == i or p.low == i) return false;
    return true;
}

/// Where one alone follows one alone, right under it: a line without a bend.
fn straighten(a: Allocator, items: []Item, parts: []const Part, rows: []const std.ArrayList(usize), wish: []f64, gap: usize) !void {
    const into = try a.alloc(usize, items.len); // the edges that run with the layers
    const from = try a.alloc(usize, items.len);
    @memset(into, 0);
    @memset(from, 0);
    for (parts) |p| if (!p.back) {
        from[p.up] += 1;
        into[p.low] += 1;
    };
    const was = try a.alloc(f64, items.len);
    for (items, was) |x, *w| w.* = x.at;
    for (rows) |r| {
        for (r.items) |i| {
            var by: f64 = 0; // the others go along with what they hang on
            var n: f64 = 0;
            for (parts) |p| if (p.low == i) {
                by += items[p.up].at - was[p.up];
                n += 1;
            };
            wish[i] = items[i].at + if (n > 0) by / n else 0;
            items[i].weight = 1;
        }
        for (parts) |p| {
            const x = &items[p.up];
            const low = &items[p.low];
            if (low.layer != items[r.items[0]].layer) continue;
            if (p.back) {
                if (low.node == null) wish[p.low] = x.at + if (x.node == null) 0 else @as(f64, @floatFromInt(x.side - 2)) - @as(f64, @floatFromInt(x.off));
            } else if (from[p.up] == 1 and into[p.low] == 1) {
                wish[p.low] = x.at;
                low.weight = if (low.node == null) 100 else 10_000;
            }
        }
        try spread(a, items, r.items, wish, gap);
        for (r.items) |i| items[i].at = @round(items[i].at);
    }
}

/// The places nearest to the wishes that keep the distances (pool adjacent violators).
fn spread(a: Allocator, items: []Item, r: []const usize, wish: []const f64, gap: usize) !void {
    const Pool = struct { sum: f64, weight: f64, n: usize };
    var pools: std.ArrayList(Pool) = .empty;
    const off = try a.alloc(f64, r.len);
    var x: f64 = 0;
    for (r, 0..) |i, k| {
        if (k > 0) x += @as(f64, @floatFromInt(items[r[k - 1]].want + items[i].want)) / 2 + @as(f64, @floatFromInt(gap + items[i].lead));
        off[k] = x;
        const w = items[i].weight;
        try pools.append(a, .{ .sum = (wish[i] - x) * w, .weight = w, .n = 1 });
        while (pools.items.len > 1) {
            const p = pools.items[pools.items.len - 1];
            const q = &pools.items[pools.items.len - 2];
            if (q.sum / q.weight <= p.sum / p.weight) break;
            q.* = .{ .sum = q.sum + p.sum, .weight = q.weight + p.weight, .n = q.n + p.n };
            pools.items.len -= 1;
        }
    }
    var k: usize = 0;
    for (pools.items) |p| for (0..p.n) |_| {
        items[r[k]].at = p.sum / p.weight + off[k];
        k += 1;
    };
}
