//! The choice of experts on the card against the processor's.
const std = @import("std");
const hal = @import("hal.zig");
const gpu_test = @import("gpu_test.zig");
pub const testing = gpu_test.testing;
const gpuOrSkip = gpu_test.gpuOrSkip;

test "prefill routes on the GPU only up to 32 experts a token (ad_route's room)" {
    const pd = @import("../prompt_processing/prefill_dev.zig");
    try testing.expect(pd.gpuRoutes(32) and !pd.gpuRoutes(33));
}

test "k_route_rows: every row's table and weights are the bytes n k_route launches write" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    if (hal.metal) return error.SkipZigTest; // k_route_rows has no Metal twin yet
    const max_n = 8;
    const E = 256;
    const k = 8;
    var prng = std.Random.DefaultPrng.init(0x51);
    const r = prng.random();
    const a = testing.allocator;
    const l = try a.alloc(f32, max_n * E);
    defer a.free(l);
    for (l, 0..) |*v, i| v.* = switch (i / E) {
        1 => 0.25, // a row of all-equal values
        2 => @floatFromInt((i % E) % 7), // many exact ties
        else => r.floatNorm(f32) * 2,
    };
    l[3 * E + 5] = l[3 * E + 11]; // an exact tie in a random row
    const dl = try gpu.allocF32(max_n * E);
    defer gpu.freeDev(dl);
    try gpu.put(dl, l);
    // one row's worth a launch into these, n rows at once into those
    const tab1 = try gpu.allocF32(max_n * (1 + k));
    defer gpu.freeDev(tab1);
    const w1 = try gpu.allocF32(max_n * k);
    defer gpu.freeDev(w1);
    const tab2 = try gpu.allocF32(max_n * (1 + k));
    defer gpu.freeDev(tab2);
    const w2 = try gpu.allocF32(max_n * k);
    defer gpu.freeDev(w2);
    const got1 = try a.alloc(f32, max_n * (1 + k));
    defer a.free(got1);
    const got2 = try a.alloc(f32, max_n * (1 + k));
    defer a.free(got2);
    const gw1 = try a.alloc(f32, max_n * k);
    defer a.free(gw1);
    const gw2 = try a.alloc(f32, max_n * k);
    defer a.free(gw2);
    for ([_]bool{ true, false }) |norm| {
        for (1..max_n + 1) |n| {
            for (0..n) |row| { // the old path: n launches, each at its row's place
                var pl = dl + row * E * 4;
                var Eu: u32 = E;
                var ku: u32 = k;
                var nu: u32 = @intFromBool(norm);
                var pt = tab1 + row * (1 + k) * 4;
                var pw = w1 + row * k * 4;
                var p = [_]?*anyopaque{ &pl, &Eu, &ku, &nu, &pt, &pw };
                try gpu.launch(try gpu.func("k_route"), .{ 1, 1, 1 }, .{ 32, 1, 1 }, 0, &p);
            }
            var pl = dl;
            var Eu: u32 = E;
            var ku: u32 = k;
            var nu: u32 = @intFromBool(norm);
            var pt = tab2;
            var pw = w2;
            var p = [_]?*anyopaque{ &pl, &Eu, &ku, &nu, &pt, &pw };
            try gpu.launch(try gpu.func("k_route_rows"), .{ @intCast(n), 1, 1 }, .{ 32, 1, 1 }, 0, &p);
            try gpu.get(got1, tab1);
            try gpu.get(got2, tab2);
            try gpu.get(gw1, w1);
            try gpu.get(gw2, w2);
            try testing.expectEqualSlices(u32, @ptrCast(got1[0 .. n * (1 + k)]), @ptrCast(got2[0 .. n * (1 + k)]));
            try testing.expectEqualSlices(u32, @ptrCast(gw1[0 .. n * k]), @ptrCast(gw2[0 .. n * k]));
        }
    }
    try testing.expect(!gpu.failed);
}

test "k_xroute_tab: round_x.tables' bytes for n rows (ties, zero weights, NaN, all-hit, all-miss); x only on a miss" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    if (hal.api != .cuda or hal.hip) return error.SkipZigTest; // k_xroute_tab is CUDA's, as in xround.begin
    const round_x = @import("../speculative_decoding/checking/round_x.zig");
    const moe = @import("../experts/choosing/moe.zig");
    const Config = @import("../models/qwen4/config.zig").Config;
    const mh = @import("../experts/vram_cache/xcache.zig").max_hits;
    const max_n = 5;
    const E = 256;
    const k = 8;
    const none: u32 = 0xffffffff;
    const Look = struct {
        m: []const u32,
        pub fn get(s: @This(), e: u32, w: f32) ?u32 {
            _ = w;
            return if (s.m[e] == none) null else s.m[e];
        }
    };
    var prng = std.Random.DefaultPrng.init(0x7a);
    const r = prng.random();
    const a = testing.allocator;
    const l = try a.alloc(f32, max_n * E);
    defer a.free(l);
    const map_h = try a.alloc(u32, E);
    defer a.free(map_h);
    const dl = try gpu.allocF32(max_n * E);
    defer gpu.freeDev(dl);
    const dmap = try gpu.allocF32(E);
    defer gpu.freeDev(dmap);
    const dtab = try gpu.allocF32(max_n * (1 + k));
    defer gpu.freeDev(dtab);
    const dw = try gpu.allocF32(max_n * k);
    defer gpu.freeDev(dw);
    const dT = try gpu.allocF32(max_n * (1 + mh));
    defer gpu.freeDev(dT);
    const dO = try gpu.allocF32(max_n * (1 + mh));
    defer gpu.freeDev(dO);
    const dW = try gpu.allocF32(max_n * mh);
    defer gpu.freeDev(dW);
    const H = 192;
    const dx = try gpu.allocF32(max_n * H);
    defer gpu.freeDev(dx);
    const xv = try a.alloc(f32, max_n * H);
    defer a.free(xv);
    for (xv) |*v| v.* = r.floatNorm(f32);
    try gpu.put(dx, xv);
    // the host's side, mapped: flag | pad | log [n k] pairs, weights | x
    var ring = try hal.Backend.allocHostRing((16 + 2 * max_n * k + max_n * H) * 4);
    defer hal.Backend.freeHostRing(&ring);
    const rw: [*]u32 = @ptrCast(@alignCast(ring.host_ptr.?));
    const hlog = rw[16..][0 .. 2 * max_n * k];
    const hx: []f32 = @ptrCast(rw[16 + 2 * max_n * k ..][0 .. max_n * H]);
    const dnm = try gpu.allocF32(1);
    defer gpu.freeDev(dnm);
    const h_tab = try a.alloc(f32, max_n * (1 + k));
    defer a.free(h_tab);
    const h_w = try a.alloc(f32, max_n * k);
    defer a.free(h_w);
    const g_T = try a.alloc(f32, max_n * (1 + mh));
    defer a.free(g_T);
    const g_O = try a.alloc(f32, max_n * (1 + mh));
    defer a.free(g_O);
    const g_W = try a.alloc(f32, max_n * mh);
    defer a.free(g_W);
    const g_n = try a.alloc(f32, 1);
    defer a.free(g_n);
    for ([_]bool{ true, false }) |norm| {
        var cfg: Config = undefined;
        cfg.norm_topk_prob = norm;
        for (1..max_n + 1) |n| for (0..3) |kind| {
            for (0..n) |row| {
                const v = l[row * E ..][0..E];
                switch ((row + n + kind) % 4) {
                    0 => for (v) |*x| {
                        x.* = r.floatNorm(f32) * 2;
                    },
                    1 => for (v, 0..) |*x, i| {
                        x.* = @floatFromInt(i % 7); // many exact ties
                    },
                    2 => for (v) |*x| {
                        x.* = -200; // all but one zero: their weights underflow to 0
                    },
                    else => for (v) |*x| {
                        x.* = r.floatNorm(f32);
                    },
                }
                if ((row + kind) % 4 == 3) v[r.uintLessThan(usize, E)] = std.math.nan(f32);
            }
            for (map_h, 0..) |*m, e| {
                m.* = switch (kind) {
                    0 => if (r.boolean()) r.uintLessThan(u32, 4096) else none,
                    1 => @as(u32, @intCast(e)) + 7,
                    else => none,
                };
            }
            try gpu.put(dl, l[0 .. n * E]);
            try gpu.put(dmap, @ptrCast(map_h));
            {
                var pl = dl;
                var Eu: u32 = E;
                var ku: u32 = k;
                var nu: u32 = @intFromBool(norm);
                var pt = dtab;
                var pw = dw;
                var p = [_]?*anyopaque{ &pl, &Eu, &ku, &nu, &pt, &pw };
                try gpu.launch(try gpu.func("k_route_rows"), .{ @intCast(n), 1, 1 }, .{ 32, 1, 1 }, 0, &p);
            }
            {
                var pt = dtab;
                var pw = dw;
                var nn: u32 = @intCast(n);
                var ku: u32 = k;
                var pm = dmap;
                var pT = dT;
                var pO = dO;
                var pW = dW;
                var pnm = dnm;
                var pp = ring.dev_ptr + 16 * 4;
                var px = dx;
                var phx = ring.dev_ptr + (16 + 2 * max_n * k) * 4;
                var Hu: u32 = H;
                var pf = ring.dev_ptr;
                rw[0] = 0;
                @memset(hx, 0);
                var p = [_]?*anyopaque{ &pt, &pw, &nn, &ku, &pm, &pT, &pO, &pW, &pnm, &pp, &px, &phx, &Hu, &pf };
                try gpu.launch(try gpu.func("k_xroute_tab"), .{ 1, 1, 1 }, .{ 1024, 1, 1 }, 0, &p);
            }
            try gpu.get(h_tab, dtab);
            try gpu.get(h_w, dw);
            try gpu.get(g_T, dT);
            try gpu.get(g_O, dO);
            try gpu.get(g_W, dW);
            try gpu.get(g_n, dnm);
            const tab: []const u32 = @ptrCast(h_tab);
            const sel = try a.alloc(u32, n * k);
            defer a.free(sel);
            const ow = try a.alloc(f32, n * k);
            defer a.free(ow);
            const hw = try a.alloc(f32, n * k);
            defer a.free(hw);
            for (0..n * k) |p| {
                sel[p] = tab[(p / k) * (1 + k) + 1 + p % k];
                hw[p] = h_w[p];
                ow[p] = h_w[p];
            }
            const hT = try a.alloc(u32, n * (1 + mh));
            defer a.free(hT);
            const hO = try a.alloc(u32, n * (1 + mh));
            defer a.free(hO);
            const hW = try a.alloc(f32, n * mh);
            defer a.free(hW);
            const hs = try a.alloc(u32, n * k);
            defer a.free(hs);
            const tb = round_x.tables(n, k, sel, hw, Look{ .m = map_h }, hT, hO, hW, hs);
            const gT: []const u32 = @ptrCast(g_T);
            const gO: []const u32 = @ptrCast(g_O);
            try testing.expectEqualSlices(u32, hT, gT[0 .. n * (1 + mh)]);
            try testing.expectEqualSlices(u32, hO, gO[0 .. n * (1 + mh)]);
            try testing.expectEqual(tb.nm, @as(u32, @bitCast(g_n[0])));
            // the flag, and x only when the CPU has a row to run
            try testing.expectEqual(@as(u32, if (tb.nm > 0) 2 else 1), rw[0]);
            for (hx, xv, 0..) |got, want, i| try testing.expectEqual(if (tb.nm > 0 and i < n * H) want else 0, got);
            var hits: u64 = 0;
            for (0..n) |row| {
                const cnt = hO[row * (1 + mh)];
                hits += hT[row * (1 + mh)];
                for (0..cnt) |o| try testing.expectEqual(@as(u32, @bitCast(hW[row * mh + o])), @as(u32, @bitCast(g_W[row * mh + o])));
            }
            try testing.expectEqual(tb.hits, hits);
            for (0..n * k) |p| {
                const e = sel[p];
                const routed: u32 = @intFromBool(ow[p] != 0);
                const hit: u32 = @intFromBool(routed == 1 and map_h[e] != none);
                try testing.expectEqual(e | routed << 16 | hit << 17, hlog[p]);
                try testing.expectEqual(@as(u32, @bitCast(ow[p])), hlog[n * k + p]);
            }
            // the same route as moe.route, bit for bit (NaN rows included)
            for (0..n) |row| {
                var sel2: [k]u32 = undefined;
                var w2: [k]f32 = undefined;
                moe.route(&cfg, l[row * E ..][0..E], &sel2, &w2);
                try testing.expectEqualSlices(u32, &sel2, sel[row * k ..][0..k]);
                // NaN payloads differ (host 0x7fc00000, GPU 0x7fffffff): both NaN, so equal here
                for (w2, ow[row * k ..][0..k]) |a1, b1| {
                    if (std.math.isNan(a1) and std.math.isNan(b1)) continue;
                    try testing.expectEqual(@as(u32, @bitCast(a1)), @as(u32, @bitCast(b1)));
                }
            }
        };
    }
    try testing.expect(!gpu.failed);
}

test "k_route_n: moe.route's experts and weights for every token, bit for bit" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    const moe = @import("../experts/choosing/moe.zig");
    const n = 300;
    const E = 256;
    const k = 8;
    var prng = std.Random.DefaultPrng.init(0x40);
    const r = prng.random();
    const a = testing.allocator;
    const l = try a.alloc(f32, n * E);
    defer a.free(l);
    for (l, 0..) |*v, i| v.* = if (i % 97 == 3) 0.5 else r.floatNorm(f32) * 2; // some ties
    const got = try a.alloc(f32, 2 * n * k);
    defer a.free(got);
    const dl = try gpu.allocF32(n * E);
    defer gpu.freeDev(dl);
    const dsw = try gpu.allocF32(2 * n * k);
    defer gpu.freeDev(dsw);
    try gpu.put(dl, l);
    for ([_]bool{ true, false }) |norm| {
        var c: @import("../models/qwen4/config.zig").Config = undefined;
        c.norm_topk_prob = norm;
        var pl = dl;
        var Eu: u32 = E;
        var ku: u32 = k;
        var nu: u32 = @intFromBool(norm);
        var ps = dsw;
        var pw = dsw + 4 * n * k;
        var p = [_]?*anyopaque{ &pl, &Eu, &ku, &nu, &ps, &pw };
        try gpu.launch(try gpu.func("k_route_n"), .{ n, 1, 1 }, .{ 32, 1, 1 }, 0, &p);
        try gpu.get(got, dsw);
        for (0..n) |t| {
            var sel: [k]u32 = undefined;
            var w: [k]f32 = undefined;
            moe.route(&c, l[t * E ..][0..E], &sel, &w);
            try testing.expectEqualSlices(u32, &sel, @ptrCast(got[t * k ..][0..k]));
            try testing.expectEqualSlices(f32, &w, got[n * k + t * k ..][0..k]);
        }
    }
    try testing.expect(!gpu.failed);
}

test "k_route_t: a round's rows routed into runOn's tables, moe.route's choice bit for bit" {
    const gpu = try gpuOrSkip();
    defer gpu.deinit();
    if (hal.vulkan()) return error.SkipZigTest; // (CUDA only)
    const moe = @import("../experts/choosing/moe.zig");
    const n = 16;
    const E = 256;
    const k = 8;
    const ts = 9; // [count | slots]: 1 + xcache.max_hits
    var prng = std.Random.DefaultPrng.init(0x41);
    const r = prng.random();
    var l: [n * E]f32 = undefined;
    for (&l, 0..) |*v, i| v.* = if (i % 97 == 3) 0.5 else r.floatNorm(f32) * 2;
    var got: [n * ts + n * k]f32 = undefined;
    const dl = try gpu.allocF32(n * E);
    defer gpu.freeDev(dl);
    const dt = try gpu.allocF32(got.len);
    defer gpu.freeDev(dt);
    try gpu.put(dl, &l);
    for ([_]bool{ true, false }) |norm| {
        var c: @import("../models/qwen4/config.zig").Config = undefined;
        c.norm_topk_prob = norm;
        var pl = dl;
        var Eu: u32 = E;
        var ku: u32 = k;
        var nu: u32 = @intFromBool(norm);
        var pt = dt;
        var pw = dt + 4 * n * ts;
        var tsu: u32 = ts;
        var wsu: u32 = k;
        var p = [_]?*anyopaque{ &pl, &Eu, &ku, &nu, &pt, &pw, &tsu, &wsu };
        try gpu.launch(try gpu.func("k_route_t"), .{ n, 1, 1 }, .{ 32, 1, 1 }, 0, &p);
        try gpu.get(&got, dt);
        const tab: []const u32 = @ptrCast(got[0 .. n * ts]);
        for (0..n) |t| {
            var sel: [k]u32 = undefined;
            var w: [k]f32 = undefined;
            moe.route(&c, l[t * E ..][0..E], &sel, &w);
            try testing.expectEqual(@as(u32, k), tab[t * ts]);
            try testing.expectEqualSlices(u32, &sel, tab[t * ts + 1 ..][0..k]);
            try testing.expectEqualSlices(f32, &w, got[n * ts + t * k ..][0..k]);
        }
    }
    try testing.expect(!gpu.failed);
}
