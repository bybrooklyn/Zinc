//! The experts' kernels on the card against each other and the processor's.
const std = @import("std");
pub const Gpu = @import("../../hardware/gpu.zig").Gpu;
const hal = @import("../../hardware/hal.zig");
const xmat = @import("../../experts/loading/xmat.zig");
const parity_gpu_test = @import("parity_gpu_test.zig");
pub const testing = parity_gpu_test.testing;
const B = parity_gpu_test.B;

test "k_xe_group_rows matches CPU slot grouping across n = 1..16" {
    if (hal.metal) return error.SkipZigTest;
    const gpu = Gpu.init(testing.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    const fk = try gpu.func("k_xe_group_rows");
    const tstride: u32 = 9;
    var prng = std.Random.DefaultPrng.init(0x9001);
    const rnd = prng.random();
    const d_tab = try B.allocFor(.scratch, 16 * tstride * 4);
    defer B.free(d_tab);
    const d_grp = try B.allocFor(.scratch, (1 + 128 * 18) * 4);
    defer B.free(d_grp);
    var tab: [16 * tstride]u32 = undefined;
    var got: [1 + 128 * 18]u32 = undefined;
    var exp_sl: [128]u32 = undefined;
    var exp_cnt: [128]u32 = undefined;
    var exp_pair: [128][16]u32 = undefined;

    for (1..17) |n_rows| {
        @memset(&tab, 0);
        var ng: u32 = 0;
        for (0..n_rows) |r| {
            const c: u32 = if (r == 0) 8 else rnd.uintLessThan(u32, 9);
            tab[r * tstride] = c;
            for (0..c) |i| {
                // small pool of slots forces collisions and multi-row groups
                const sl: u32 = rnd.uintLessThan(u32, 6);
                tab[r * tstride + 1 + i] = sl;
                var found: u32 = ng;
                for (0..ng) |g| {
                    if (exp_sl[g] == sl and exp_cnt[g] < 16) {
                        found = @intCast(g);
                        break;
                    }
                }
                const pair: u32 = (@as(u32, @intCast(r)) << 4) | @as(u32, @intCast(i));
                if (found == ng) {
                    exp_sl[ng] = sl;
                    exp_cnt[ng] = 1;
                    exp_pair[ng][0] = pair;
                    ng += 1;
                } else {
                    exp_pair[found][exp_cnt[found]] = pair;
                    exp_cnt[found] += 1;
                }
            }
        }
        try B.upload(d_tab, std.mem.sliceAsBytes(&tab), gpu.stream);
        var pt = d_tab;
        var nu: u32 = @intCast(n_rows);
        var ts: u32 = tstride;
        var pg = d_grp;
        var pa = [_]?*anyopaque{ &pt, &nu, &ts, &pg };
        try gpu.launch(fk, .{ 1, 1, 1 }, .{ if (hal.vulkan()) 32 else 128, 1, 1 }, 0, &pa);
        try B.download(std.mem.sliceAsBytes(&got), d_grp, gpu.stream);
        try B.syncStream(gpu.stream);
        try testing.expectEqual(ng, got[0]);
        for (0..ng) |g| {
            const base = 1 + g * 18;
            try testing.expectEqual(exp_sl[g], got[base]);
            try testing.expectEqual(exp_cnt[g], got[base + 1]);
            for (0..exp_cnt[g]) |k| try testing.expectEqual(exp_pair[g][k], got[base + 2 + k]);
        }
    }
    try testing.expect(!gpu.failed);
}

test "k_xe_mv_grp equals per-row k_xe_mv bit for bit across all formats and L" {
    if (hal.metal) return error.SkipZigTest;
    const gpu = Gpu.init(testing.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    const f_mv = try gpu.func("k_xe_mv");
    const f_grp = try gpu.func("k_xe_group_rows");
    const f_mvg = try gpu.func("k_xe_mv_grp");

    const rows: u32 = 32;
    const cols: u32 = 256;
    const ng_c: u32 = cols / 128;
    const n_slots: u32 = 4;
    const n_rows: u32 = 6;
    const mh: u32 = 4;
    const tstride: u32 = 1 + mh;

    var prng = std.Random.DefaultPrng.init(0x7e42);
    const rnd = prng.random();
    const a = testing.allocator;

    const xq = try a.alloc(i8, n_rows * cols);
    defer a.free(xq);
    const xs = try a.alloc(f32, n_rows * (cols / 64));
    defer a.free(xs);
    for (xq) |*v| v.* = rnd.intRangeAtMost(i8, -127, 127);
    for (xs) |*v| v.* = rnd.float(f32) * 0.25 + 0.01;

    var tab: [n_rows * tstride]u32 = @splat(0);
    for (0..n_rows) |r| {
        tab[r * tstride] = mh;
        for (0..mh) |i| tab[r * tstride + 1 + i] = rnd.uintLessThan(u32, n_slots);
    }

    const d_xq = try B.allocFor(.scratch, xq.len);
    defer B.free(d_xq);
    const d_xs = try B.allocFor(.scratch, xs.len * 4);
    defer B.free(d_xs);
    const d_tab = try B.allocFor(.scratch, tab.len * 4);
    defer B.free(d_tab);
    const d_grp = try B.allocFor(.scratch, (1 + 128 * 18) * 4);
    defer B.free(d_grp);
    const d_out_ref = try B.allocFor(.scratch, n_rows * mh * rows * 4);
    defer B.free(d_out_ref);
    const d_out_grp = try B.allocFor(.scratch, n_rows * mh * rows * 4);
    defer B.free(d_out_grp);
    try B.upload(d_xq, std.mem.sliceAsBytes(xq), gpu.stream);
    try B.upload(d_xs, std.mem.sliceAsBytes(xs), gpu.stream);
    try B.upload(d_tab, std.mem.sliceAsBytes(&tab), gpu.stream);

    {
        var pt = d_tab;
        var nu: u32 = n_rows;
        var ts: u32 = tstride;
        var pg = d_grp;
        var pa = [_]?*anyopaque{ &pt, &nu, &ts, &pg };
        try gpu.launch(f_grp, .{ 1, 1, 1 }, .{ if (hal.vulkan()) 32 else 128, 1, 1 }, 0, &pa);
    }
    var ng_host: u32 = 0;
    try B.download(std.mem.asBytes(&ng_host), d_grp, gpu.stream);
    try B.syncStream(gpu.stream);

    const out_ref = try a.alloc(f32, n_rows * mh * rows);
    defer a.free(out_ref);
    const out_grp = try a.alloc(f32, n_rows * mh * rows);
    defer a.free(out_grp);

    for ([_]u32{ 2, 3, 4, 6, 8 }) |fmt| {
        if (fmt > 4 and (hal.hip or hal.api == .vulkan)) continue; // q6 and q8s: CUDA's kernels only (bpx.cudaOnly)
        const tb: u64 = fmt * 128;
        const mbytes: u64 = @as(u64, rows / 8) * ng_c * tb;
        const sbytes: u64 = @as(u64, rows) * ng_c * 2;
        const soff: u64 = std.mem.alignForward(u64, mbytes, 16);
        const slot_bytes: u64 = std.mem.alignForward(u64, soff + sbytes, 16);
        const pool_h = try a.alloc(u8, n_slots * slot_bytes);
        defer a.free(pool_h);
        for (0..n_slots) |sl| {
            const base = sl * slot_bytes;
            rnd.bytes(pool_h[base .. base + mbytes]);
            const sc: []u16 = @alignCast(std.mem.bytesAsSlice(u16, pool_h[base + soff .. base + soff + sbytes]));
            for (sc) |*v| v.* = @bitCast(@as(f16, @floatCast(rnd.float(f32) * 0.5 + 0.01)));
        }
        const d_pool = try B.allocFor(.scratch, pool_h.len);
        defer B.free(d_pool);
        try B.upload(d_pool, pool_h, gpu.stream);

        const zp: f32 = switch (fmt) {
            2 => 1.5,
            3 => 3.5,
            6 => 31.5,
            8 => 127.5,
            else => 7.5,
        };
        for ([_]u32{ 32, 16, 8, 4, 2 }) |L| {
            // reference: per-row k_xe_mv
            for (0..n_rows) |r| {
                var p_pool = d_pool;
                var p_slots = d_tab + (r * tstride + 1) * 4;
                var p_cnt = d_tab + r * tstride * 4;
                var sb = slot_bytes;
                var mo: u64 = 0;
                var so = soff;
                var pxq = d_xq + r * cols;
                var pxs = d_xs + r * (cols / 64) * 4;
                var xst: u64 = 0;
                var pout = d_out_ref + r * mh * rows * 4;
                var ru = rows;
                var cu = cols;
                var zpu = zp;
                var lu = L;
                var fu = fmt;
                var pa = [_]?*anyopaque{ &p_pool, &p_slots, &p_cnt, &sb, &mo, &so, &pxq, &pxs, &xst, &pout, &ru, &cu, &zpu, &lu, &fu };
                try gpu.launch(f_mv, .{ (rows + 31) / 32, mh, 1 }, .{ 256, 1, 1 }, 0, &pa);
            }
            // grouped: k_xe_mv_grp
            {
                var p_pool = d_pool;
                var p_grp = d_grp;
                var sb = slot_bytes;
                var mo: u64 = 0;
                var so = soff;
                var pxq = d_xq;
                var pxs = d_xs;
                var xrs: u64 = cols;
                var xhs: u64 = 0;
                var pout = d_out_grp;
                var ors: u32 = mh * rows;
                var ru = rows;
                var cu = cols;
                var zpu = zp;
                var lu = L;
                var fu = fmt;
                var pa = [_]?*anyopaque{ &p_pool, &p_grp, &sb, &mo, &so, &pxq, &pxs, &xrs, &xhs, &pout, &ors, &ru, &cu, &zpu, &lu, &fu };
                try gpu.launch(f_mvg, .{ (rows + 31) / 32, ng_host, 1 }, .{ 256, 1, 1 }, 0, &pa);
            }
            try B.download(std.mem.sliceAsBytes(out_ref), d_out_ref, gpu.stream);
            try B.download(std.mem.sliceAsBytes(out_grp), d_out_grp, gpu.stream);
            try B.syncStream(gpu.stream);
            try testing.expectEqualSlices(u32, @ptrCast(out_ref), @ptrCast(out_grp));
        }
    }
    try testing.expect(!gpu.failed);
}

test "k_xe_tp4 and k_xe_tp6 equal k_xe_mv_grp bit for bit (q4, q6; cols 256..2048; 1..16 rows on shared experts)" {
    if (hal.metal) return error.SkipZigTest;
    const gpu = Gpu.init(testing.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    if (hal.api == .vulkan) return error.SkipZigTest; // CUDA only: Vulkan runs k_xe_mv_grp
    const f_grp = try gpu.func("k_xe_group_rows");
    const f_mvg = try gpu.func("k_xe_mv_grp");
    const f_tp = [_]@TypeOf(f_mvg){ try gpu.func("k_xe_tp4"), try gpu.func("k_xe_tp6") };

    const n_slots: u32 = 5;
    const mh: u32 = 8;
    const tstride: u32 = 1 + mh;
    var prng = std.Random.DefaultPrng.init(0x7e43);
    const rnd = prng.random();
    const a = testing.allocator;

    for ([_]u32{ 1, 3, 5, 16 }) |n_rows| {
        for ([_]u32{ 256, 512, 1024, 2048 }) |cols| {
            for ([_]u32{ 32, 64, 2048 }) |rows| {
                const ng_c: u32 = cols / 128;
                const xq = try a.alloc(i8, n_rows * cols);
                defer a.free(xq);
                const xs = try a.alloc(f32, n_rows * (cols / 64));
                defer a.free(xs);
                for (xq) |*v| v.* = rnd.intRangeAtMost(i8, -127, 127);
                for (xs) |*v| v.* = rnd.float(f32) * 0.25 + 0.01;
                const tab = try a.alloc(u32, n_rows * tstride);
                defer a.free(tab);
                for (0..n_rows) |r| {
                    tab[r * tstride] = mh;
                    for (0..mh) |i| tab[r * tstride + 1 + i] = rnd.uintLessThan(u32, n_slots);
                }
                const d_xq = try B.allocFor(.scratch, xq.len);
                defer B.free(d_xq);
                const d_xs = try B.allocFor(.scratch, xs.len * 4);
                defer B.free(d_xs);
                const d_tab = try B.allocFor(.scratch, tab.len * 4);
                defer B.free(d_tab);
                const d_grp = try B.allocFor(.scratch, (1 + 128 * 18) * 4);
                defer B.free(d_grp);
                const out_n = n_rows * mh * rows;
                const d_ref = try B.allocFor(.scratch, out_n * 4);
                defer B.free(d_ref);
                const d_new = try B.allocFor(.scratch, out_n * 4);
                defer B.free(d_new);
                try B.upload(d_xq, std.mem.sliceAsBytes(xq), gpu.stream);
                try B.upload(d_xs, std.mem.sliceAsBytes(xs), gpu.stream);
                try B.upload(d_tab, std.mem.sliceAsBytes(tab), gpu.stream);
                {
                    var pt = d_tab;
                    var nu: u32 = n_rows;
                    var ts: u32 = tstride;
                    var pg = d_grp;
                    var pa = [_]?*anyopaque{ &pt, &nu, &ts, &pg };
                    try gpu.launch(f_grp, .{ 1, 1, 1 }, .{ if (hal.vulkan()) 32 else 128, 1, 1 }, 0, &pa);
                }
                var ng_host: u32 = 0;
                try B.download(std.mem.asBytes(&ng_host), d_grp, gpu.stream);
                try B.syncStream(gpu.stream);
                const out_ref = try a.alloc(f32, out_n);
                defer a.free(out_ref);
                const out_new = try a.alloc(f32, out_n);
                defer a.free(out_new);

                for ([_]u32{ 4, 6 }, 0..) |fmt, fi| {
                    if (fmt == 6 and cols > 512) continue;
                    const tb: u64 = fmt * 128;
                    const mbytes: u64 = @as(u64, rows / 8) * ng_c * tb;
                    const sbytes: u64 = @as(u64, rows) * ng_c * 2;
                    const soff: u64 = std.mem.alignForward(u64, mbytes, 16);
                    const slot_bytes: u64 = std.mem.alignForward(u64, soff + sbytes, 16);
                    const pool_h = try a.alloc(u8, n_slots * slot_bytes);
                    defer a.free(pool_h);
                    for (0..n_slots) |sl| {
                        const base = sl * slot_bytes;
                        rnd.bytes(pool_h[base .. base + mbytes]);
                        const sc: []u16 = @alignCast(std.mem.bytesAsSlice(u16, pool_h[base + soff .. base + soff + sbytes]));
                        for (sc) |*v| v.* = @bitCast(@as(f16, @floatCast(rnd.float(f32) * 0.5 + 0.01)));
                    }
                    const d_pool = try B.allocFor(.scratch, pool_h.len);
                    defer B.free(d_pool);
                    try B.upload(d_pool, pool_h, gpu.stream);
                    const zp: f32 = if (fmt == 6) 31.5 else 7.5;
                    for (0..2) |which| {
                        var p_pool = d_pool;
                        var p_grp = d_grp;
                        var sb = slot_bytes;
                        var mo: u64 = 0;
                        var so = soff;
                        var pxq = d_xq;
                        var pxs = d_xs;
                        var xrs: u64 = cols;
                        var xhs: u64 = 0;
                        var pout = if (which == 0) d_ref else d_new;
                        var ors: u32 = mh * rows;
                        var ru = rows;
                        var cu = cols;
                        var zpu = zp;
                        var lu: u32 = @min(32, std.math.ceilPowerOfTwoAssert(u32, cols / 64));
                        var fu = fmt;
                        const grid = [3]u32{ (rows + 31) / 32, ng_host, 1 };
                        if (which == 0) {
                            var pa = [_]?*anyopaque{ &p_pool, &p_grp, &sb, &mo, &so, &pxq, &pxs, &xrs, &xhs, &pout, &ors, &ru, &cu, &zpu, &lu, &fu };
                            try gpu.launch(f_mvg, grid, .{ 256, 1, 1 }, 0, &pa);
                        } else {
                            var pa = [_]?*anyopaque{ &p_pool, &p_grp, &sb, &mo, &so, &pxq, &pxs, &xrs, &xhs, &pout, &ors, &ru, &cu, &zpu };
                            try gpu.launch(f_tp[fi], grid, .{ 128, 1, 1 }, 0, &pa);
                        }
                    }
                    try B.download(std.mem.sliceAsBytes(out_ref), d_ref, gpu.stream);
                    try B.download(std.mem.sliceAsBytes(out_new), d_new, gpu.stream);
                    try B.syncStream(gpu.stream);
                    try testing.expectEqualSlices(u32, @ptrCast(out_ref), @ptrCast(out_new));
                }
            }
        }
    }
    try testing.expect(!gpu.failed);
}

test "k_xe_mv and k_xe_mv_grp equal xmat.gemvSplit bit for bit for q6 and q8s" {
    if (hal.metal) return error.SkipZigTest;
    const gpu = Gpu.init(testing.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    if (hal.hip or hal.api == .vulkan) return error.SkipZigTest; // q6 and q8s: CUDA's kernels only (bpx.cudaOnly)
    const f_mv = try gpu.func("k_xe_mv");
    const f_mvg = try gpu.func("k_xe_mv_grp");

    const rows: usize = 32;
    const cols: usize = 384; // three 128-col groups: six 64-col halves (not a power of two)
    const ng_c: usize = cols / 128;
    const nb: usize = cols / 64;
    const n_rows: usize = 4;
    const a = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x6a8c);
    const rnd = prng.random();

    const xq = try a.alloc(i8, n_rows * cols);
    defer a.free(xq);
    const xs = try a.alloc(f32, n_rows * nb);
    defer a.free(xs);
    const xsum = try a.alloc(i32, n_rows * nb);
    defer a.free(xsum);
    for (xq) |*v| v.* = rnd.intRangeAtMost(i8, -127, 127);
    for (xs) |*v| v.* = rnd.float(f32) * 0.25 + 0.01;
    for (xsum, 0..) |*s, i| {
        var acc: i32 = 0;
        for (xq[i * 64 ..][0..64]) |v| acc += v;
        s.* = acc;
    }

    // one slot, every row's one hit on it: a single group of n_rows entries
    var grp: [1 + 128 * 18]u32 = @splat(0);
    grp[0] = 1;
    grp[1] = 0;
    grp[2] = n_rows;
    for (0..n_rows) |r| grp[3 + r] = @as(u32, @intCast(r)) << 4;
    var slot_init = [2]u32{ 1, 0 }; // [count, slot] for k_xe_mv

    const d_xq = try B.allocFor(.scratch, xq.len);
    defer B.free(d_xq);
    const d_xs = try B.allocFor(.scratch, xs.len * 4);
    defer B.free(d_xs);
    const d_slot = try B.allocFor(.scratch, slot_init.len * 4);
    defer B.free(d_slot);
    const d_grp = try B.allocFor(.scratch, grp.len * 4);
    defer B.free(d_grp);
    const d_out = try B.allocFor(.scratch, n_rows * rows * 4);
    defer B.free(d_out);
    const d_out_grp = try B.allocFor(.scratch, n_rows * rows * 4);
    defer B.free(d_out_grp);
    const out_ref = try a.alloc(f32, n_rows * rows);
    defer a.free(out_ref);
    const out_grp = try a.alloc(f32, n_rows * rows);
    defer a.free(out_grp);
    try B.upload(d_xq, std.mem.sliceAsBytes(xq), gpu.stream);
    try B.upload(d_xs, std.mem.sliceAsBytes(xs), gpu.stream);
    try B.upload(d_slot, std.mem.sliceAsBytes(&slot_init), gpu.stream);
    try B.upload(d_grp, std.mem.sliceAsBytes(&grp), gpu.stream);

    for ([_]xmat.Kind{ .q6, .q8s }) |kind| {
        const fmt: u32 = kind.bits();
        const tb = kind.tileBytes();
        const mbytes = (rows / 8) * ng_c * tb;
        const sbytes = rows * ng_c * 2;
        const soff = std.mem.alignForward(usize, mbytes, 16);
        const slot_bytes = std.mem.alignForward(usize, soff + sbytes, 16);

        // random codes, packed tile by tile; random f16 scales
        const data = try a.alloc(u8, mbytes);
        defer a.free(data);
        const scales = try a.alloc(u16, rows * ng_c);
        defer a.free(scales);
        const top: u8 = @intCast(kind.levels() - 1);
        for (0..rows / 8) |rt| for (0..ng_c) |g| {
            var codes: [8][xmat.G]u8 = undefined;
            for (&codes) |*row| for (row) |*c| {
                c.* = rnd.intRangeAtMost(u8, 0, top);
            };
            xmat.pack(kind, &codes, data[(rt * ng_c + g) * tb ..][0..tb]);
        };
        for (scales) |*v| v.* = @bitCast(@as(f16, @floatCast(rnd.float(f32) * 0.5 + 0.01)));

        // reference: xmat.gemvSplit per activation row
        const xm = xmat.XMat.init(kind, rows, cols, data.ptr, scales.ptr);
        const y_ref = try a.alloc(f32, n_rows * rows);
        defer a.free(y_ref);
        for (0..n_rows) |r| xmat.gemvSplit(&xm, xq[r * cols ..].ptr, xsum[r * nb ..].ptr, xs[r * nb ..].ptr, y_ref[r * rows ..].ptr);

        // the slot pool: the tiles, then the scales at soff
        const pool_h = try a.alloc(u8, slot_bytes);
        defer a.free(pool_h);
        @memset(pool_h, 0);
        @memcpy(pool_h[0..mbytes], data);
        @memcpy(pool_h[soff..][0..sbytes], std.mem.sliceAsBytes(scales));
        const d_pool = try B.allocFor(.scratch, pool_h.len);
        defer B.free(d_pool);
        try B.upload(d_pool, pool_h, gpu.stream);

        const zp: f32 = kind.zp();
        for ([_]u32{ 32, 16, 8, 4, 2 }) |L| {
            for (0..n_rows) |r| {
                var p_pool = d_pool;
                var p_slots = d_slot + 4;
                var p_cnt = d_slot;
                var sb: u64 = slot_bytes;
                var mo: u64 = 0;
                var so: u64 = soff;
                var pxq = d_xq + r * cols;
                var pxs = d_xs + r * nb * 4;
                var xst: u64 = 0;
                var pout = d_out + r * rows * 4;
                var ru: u32 = rows;
                var cu: u32 = cols;
                var zpu = zp;
                var lu = L;
                var fu = fmt;
                var pa = [_]?*anyopaque{ &p_pool, &p_slots, &p_cnt, &sb, &mo, &so, &pxq, &pxs, &xst, &pout, &ru, &cu, &zpu, &lu, &fu };
                try gpu.launch(f_mv, .{ (rows + 31) / 32, 1, 1 }, .{ 256, 1, 1 }, 0, &pa);
            }
            {
                var p_pool = d_pool;
                var p_grp = d_grp;
                var sb: u64 = slot_bytes;
                var mo: u64 = 0;
                var so: u64 = soff;
                var pxq = d_xq;
                var pxs = d_xs;
                var xrs: u64 = cols;
                var xhs: u64 = 0;
                var pout = d_out_grp;
                var ors: u32 = rows;
                var ru: u32 = rows;
                var cu: u32 = cols;
                var zpu = zp;
                var lu = L;
                var fu = fmt;
                var pa = [_]?*anyopaque{ &p_pool, &p_grp, &sb, &mo, &so, &pxq, &pxs, &xrs, &xhs, &pout, &ors, &ru, &cu, &zpu, &lu, &fu };
                try gpu.launch(f_mvg, .{ (rows + 31) / 32, 1, 1 }, .{ 256, 1, 1 }, 0, &pa);
            }
            try B.download(std.mem.sliceAsBytes(out_ref), d_out, gpu.stream);
            try B.download(std.mem.sliceAsBytes(out_grp), d_out_grp, gpu.stream);
            try B.syncStream(gpu.stream);
            try testing.expectEqualSlices(u32, @ptrCast(y_ref), @ptrCast(out_ref));
            try testing.expectEqualSlices(u32, @ptrCast(y_ref), @ptrCast(out_grp));
        }
    }
    try testing.expect(!gpu.failed);
}

test "multi-row xe act, rot, and sum kernels match single-row twins bit for bit" {
    if (hal.metal) return error.SkipZigTest;
    const gpu = Gpu.init(testing.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();

    const n_rows: u32 = 5;
    const mh: u32 = 4;
    const tstride: u32 = 1 + mh;
    const I: u32 = 128;
    const H: u32 = 128;
    const seed: u32 = 0x12345678;
    var prng = std.Random.DefaultPrng.init(0x5151);
    const rnd = prng.random();
    const a = testing.allocator;

    var tab: [n_rows * tstride]u32 = @splat(0);
    for (0..n_rows) |r| tab[r * tstride] = @intCast((r % mh) + 1);

    const gu = try a.alloc(f32, n_rows * mh * 2 * I);
    defer a.free(gu);
    for (gu) |*v| v.* = rnd.floatNorm(f32) * 2.0;

    const x = try a.alloc(f32, n_rows * H);
    defer a.free(x);
    for (x) |*v| v.* = rnd.floatNorm(f32) * 2.0;

    const yk = try a.alloc(f32, n_rows * mh * H);
    defer a.free(yk);
    for (yk) |*v| v.* = rnd.floatNorm(f32);

    const wts = try a.alloc(f32, n_rows * mh);
    defer a.free(wts);
    for (wts) |*v| v.* = rnd.float(f32);

    const d_tab = try B.allocFor(.scratch, tab.len * 4);
    defer B.free(d_tab);
    const d_gu = try B.allocFor(.scratch, gu.len * 4);
    defer B.free(d_gu);
    const d_x = try B.allocFor(.scratch, x.len * 4);
    defer B.free(d_x);
    const d_yk = try B.allocFor(.scratch, yk.len * 4);
    defer B.free(d_yk);
    const d_wts = try B.allocFor(.scratch, wts.len * 4);
    defer B.free(d_wts);
    try B.upload(d_tab, std.mem.sliceAsBytes(&tab), gpu.stream);
    try B.upload(d_gu, std.mem.sliceAsBytes(gu), gpu.stream);
    try B.upload(d_x, std.mem.sliceAsBytes(x), gpu.stream);
    try B.upload(d_yk, std.mem.sliceAsBytes(yk), gpu.stream);
    try B.upload(d_wts, std.mem.sliceAsBytes(wts), gpu.stream);

    // 1. k_xe_rot_x_rows vs k_xe_rot_x
    {
        const d_q0 = try B.allocFor(.scratch, n_rows * H);
        defer B.free(d_q0);
        const d_s0 = try B.allocFor(.scratch, n_rows * (H / 64) * 4);
        defer B.free(d_s0);
        const d_q1 = try B.allocFor(.scratch, n_rows * H);
        defer B.free(d_q1);
        const d_s1 = try B.allocFor(.scratch, n_rows * (H / 64) * 4);
        defer B.free(d_s1);
        const f0 = try gpu.func("k_xe_rot_x");
        const f1 = try gpu.func("k_xe_rot_x_rows");
        for (0..n_rows) |r| {
            var px = d_x + r * H * 4;
            var pq = d_q0 + r * H;
            var ps = d_s0 + r * (H / 64) * 4;
            var nu = H;
            var sd = seed;
            var pa = [_]?*anyopaque{ &px, &pq, &ps, &nu, &sd };
            try gpu.launch(f0, .{ 1, 1, 1 }, .{ 256, 1, 1 }, 0, &pa);
        }
        {
            var px = d_x;
            var pq = d_q1;
            var ps = d_s1;
            var nu = H;
            var sd = seed;
            var pa = [_]?*anyopaque{ &px, &pq, &ps, &nu, &sd };
            try gpu.launch(f1, .{ n_rows, 1, 1 }, .{ 256, 1, 1 }, 0, &pa);
        }
        const q0 = try a.alloc(u8, n_rows * H);
        defer a.free(q0);
        const q1 = try a.alloc(u8, n_rows * H);
        defer a.free(q1);
        const s0 = try a.alloc(u32, n_rows * (H / 64));
        defer a.free(s0);
        const s1 = try a.alloc(u32, n_rows * (H / 64));
        defer a.free(s1);
        try B.download(q0, d_q0, gpu.stream);
        try B.download(q1, d_q1, gpu.stream);
        try B.download(std.mem.sliceAsBytes(s0), d_s0, gpu.stream);
        try B.download(std.mem.sliceAsBytes(s1), d_s1, gpu.stream);
        try B.syncStream(gpu.stream);
        try testing.expectEqualSlices(u8, q0, q1);
        try testing.expectEqualSlices(u32, s0, s1);
    }

    // 2. k_xe_act_rows & k_xe_act_rot_rows vs k_xe_act & k_xe_act_rot
    for ([_]bool{ false, true }) |rot| {
        const d_q0 = try B.allocFor(.scratch, n_rows * mh * I);
        defer B.free(d_q0);
        const d_s0 = try B.allocFor(.scratch, n_rows * mh * (I / 64) * 4);
        defer B.free(d_s0);
        const d_q1 = try B.allocFor(.scratch, n_rows * mh * I);
        defer B.free(d_q1);
        const d_s1 = try B.allocFor(.scratch, n_rows * mh * (I / 64) * 4);
        defer B.free(d_s1);
        const f0 = try gpu.func(if (rot) "k_xe_act_rot" else "k_xe_act");
        const f1 = try gpu.func(if (rot) "k_xe_act_rot_rows" else "k_xe_act_rows");
        for (0..n_rows) |r| {
            var pgu = d_gu + r * mh * 2 * I * 4;
            var pc = d_tab + r * tstride * 4;
            var pq = d_q0 + r * mh * I;
            var ps = d_s0 + r * mh * (I / 64) * 4;
            var iu = I;
            var sd = seed;
            if (rot) {
                var pa = [_]?*anyopaque{ &pgu, &pc, &pq, &ps, &iu, &sd };
                try gpu.launch(f0, .{ mh, 1, 1 }, .{ 256, 1, 1 }, 0, &pa);
            } else {
                var pa = [_]?*anyopaque{ &pgu, &pc, &pq, &ps, &iu };
                try gpu.launch(f0, .{ (I / 64 + 7) / 8, mh, 1 }, .{ 256, 1, 1 }, 0, &pa);
            }
        }
        {
            var pgu = d_gu;
            var pt = d_tab;
            var ts = tstride;
            var mhu = mh;
            var pq = d_q1;
            var ps = d_s1;
            var iu = I;
            var sd = seed;
            if (rot) {
                var pa = [_]?*anyopaque{ &pgu, &pt, &ts, &mhu, &pq, &ps, &iu, &sd };
                try gpu.launch(f1, .{ mh, n_rows, 1 }, .{ 256, 1, 1 }, 0, &pa);
            } else {
                var pa = [_]?*anyopaque{ &pgu, &pt, &ts, &mhu, &pq, &ps, &iu };
                try gpu.launch(f1, .{ (I / 64 + 7) / 8, mh, n_rows }, .{ 256, 1, 1 }, 0, &pa);
            }
        }
        const q0 = try a.alloc(u8, n_rows * mh * I);
        defer a.free(q0);
        const q1 = try a.alloc(u8, n_rows * mh * I);
        defer a.free(q1);
        const s0 = try a.alloc(u32, n_rows * mh * (I / 64));
        defer a.free(s0);
        const s1 = try a.alloc(u32, n_rows * mh * (I / 64));
        defer a.free(s1);
        try B.download(q0, d_q0, gpu.stream);
        try B.download(q1, d_q1, gpu.stream);
        try B.download(std.mem.sliceAsBytes(s0), d_s0, gpu.stream);
        try B.download(std.mem.sliceAsBytes(s1), d_s1, gpu.stream);
        try B.syncStream(gpu.stream);
        for (0..n_rows) |r| {
            const cnt = tab[r * tstride];
            for (0..cnt) |i| {
                const idx = r * mh + i;
                try testing.expectEqualSlices(u8, q0[idx * I ..][0..I], q1[idx * I ..][0..I]);
                try testing.expectEqualSlices(u32, s0[idx * (I / 64) ..][0 .. I / 64], s1[idx * (I / 64) ..][0 .. I / 64]);
            }
        }
    }

    // 3. k_xe_sum_routed_rows vs k_xe_sum
    {
        const d_y0 = try B.allocFor(.scratch, n_rows * H * 4);
        defer B.free(d_y0);
        const d_y1 = try B.allocFor(.scratch, n_rows * H * 4);
        defer B.free(d_y1);
        const f0 = try gpu.func("k_xe_sum");
        const f1 = try gpu.func("k_xe_sum_routed_rows");
        for (0..n_rows) |r| {
            var pyk = d_yk + r * mh * H * 4;
            var zero: hal.DevPtr = 0;
            var pw = d_wts + r * mh * 4;
            var pc = d_tab + r * tstride * 4;
            var py = d_y0 + r * H * 4;
            var hu = H;
            var pa = [_]?*anyopaque{ &pyk, &zero, &zero, &pw, &pc, &py, &hu };
            try gpu.launch(f0, .{ (H + 255) / 256, 1, 1 }, .{ 256, 1, 1 }, 0, &pa);
        }
        {
            var pyk = d_yk;
            var pt = d_tab;
            var ts = tstride;
            var pw = d_wts;
            var ws = mh;
            var py = d_y1;
            var hu = H;
            var mhu = mh;
            var pa = [_]?*anyopaque{ &pyk, &pt, &ts, &pw, &ws, &py, &hu, &mhu };
            try gpu.launch(f1, .{ (H + 255) / 256, n_rows, 1 }, .{ 256, 1, 1 }, 0, &pa);
        }
        const y0 = try a.alloc(u32, n_rows * H);
        defer a.free(y0);
        const y1 = try a.alloc(u32, n_rows * H);
        defer a.free(y1);
        try B.download(std.mem.sliceAsBytes(y0), d_y0, gpu.stream);
        try B.download(std.mem.sliceAsBytes(y1), d_y1, gpu.stream);
        try B.syncStream(gpu.stream);
        try testing.expectEqualSlices(u32, y0, y1);
    }
    try testing.expect(!gpu.failed);
}
