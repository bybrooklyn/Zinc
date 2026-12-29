//! The Zen 5 .S kernels against their C oracles bit for bit: odd rows, odd tile counts,
//! 1-66 tokens, > 32 groups, zero points, weights and scales ending at a guard page.
const std = @import("std");
const builtin = @import("builtin");
const t = std.testing;
const q4 = @import("../../../model_files/quantization/formats/q4.zig");
const bp3 = @import("../../../model_files/quantization/formats/bp3.zig");
const bp2 = @import("../../../model_files/quantization/formats/bp2.zig");
const xmat = @import("../../experts/loading/xmat.zig");
const kern = @import("kern.zig");

/// n Ts ending where a PROT_NONE page starts
fn guarded(comptime T: type, n: usize) ![]T {
    const ps = std.heap.pageSize();
    const len = n * @sizeOf(T);
    const body = (len + ps - 1) / ps * ps;
    const m = try std.posix.mmap(null, body + ps, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    if (std.c.mprotect(@ptrCast(@alignCast(m.ptr + body)), ps, .{}) != 0) return error.Mprotect;
    return @alignCast(std.mem.bytesAsSlice(T, m[body - len .. body]));
}

const N = 66; // past the chunks (1024 / groups tokens, 64 at most) and the 4-token block

const Fmt = enum { q4, bp3, bp2 };

test "Zen 5 Q4 gemv, Q4 / BP3 / BP2 gemm equal the C bit for bit" {
    if (builtin.cpu.arch != .x86_64 or !kern.x86.zen5) return @import("../../../tests/testkit.zig").skip("needs an AVX-512 VL+VBMI+VNNI+GFNI+BMI2 build", .{});
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(33);
    const rnd = prng.random();
    const shapes = [_][2]usize{ .{ 1, 128 }, .{ 8, 128 }, .{ 13, 384 }, .{ 37, 512 }, .{ 41, 256 }, .{ 64, 4096 }, .{ 24, 4224 }, .{ 72, 640 }, .{ 17, 128 }, .{ 19, 2560 } };
    for ([_]Fmt{ .q4, .bp3, .bp2 }) |f| for (shapes, 0..) |sh, si| {
        const rows, const cols = sh;
        const ng = cols / 128;
        const nrt = (rows + 7) / 8;
        // production slack: BP3 reads 4 bytes past, Q4 none
        const data = try guarded(u8, switch (f) {
            .q4 => nrt * ng * q4.tile_bytes,
            .bp3 => nrt * ng * bp3.tile_bytes + 4,
            .bp2 => nrt * ng * bp2.tile_bytes,
        });
        const scl = try guarded(u16, nrt * ng * 8);
        rnd.bytes(data);
        for (scl) |*s| s.* = @bitCast(@as(f16, @floatCast((rnd.float(f32) - 0.3) * 0.03)));
        var zer: ?[*]u16 = null;
        if (si == 2) { // zero points: the C path
            const z = try a.alloc(u16, scl.len);
            for (z) |*v| v.* = @bitCast(@as(f16, @floatCast(rnd.float(f32) * 7)));
            zer = z.ptr;
        }
        const m4: q4.Q4Matrix = .{ .rows = rows, .cols = cols, .n_groups = ng, .n_row_tiles = nrt, .nibbles = data.ptr, .scales_f16 = scl.ptr, .zeros_f16 = zer };
        const m3: bp3.Bp3Matrix = .{ .rows = rows, .cols = cols, .n_groups = ng, .n_row_tiles = nrt, .planes = data.ptr, .scales_f16 = scl.ptr, .zeros_f16 = zer };
        const m2: bp2.Bp2Matrix = .{ .rows = rows, .cols = cols, .n_groups = ng, .n_row_tiles = nrt, .ternary = si % 2 == 1, .planes = data.ptr, .scales_f16 = scl.ptr, .zeros_f16 = zer }; // per-64 BP2 ignores ternary
        var ap: [N][*]const i8 = undefined;
        var sp: [N][*]const i32 = undefined;
        var cp: [N][*]const f32 = undefined;
        var want: [N][]f32 = undefined;
        var got: [N][]f32 = undefined;
        var yp: [N][*]f32 = undefined;
        const x = try a.alloc(f32, cols);
        for (0..N) |i| {
            for (x) |*v| v.* = rnd.floatNorm(f32);
            x[(i * 13) % cols] = 40;
            const aq = try a.alignedAlloc(i8, .@"64", cols);
            const sum = try a.alloc(i32, cols / 64);
            const sc = try a.alloc(f32, cols / 64);
            kern.scalar.act(x.ptr, cols, aq.ptr, sum.ptr, sc.ptr);
            ap[i], sp[i], cp[i] = .{ aq.ptr, sum.ptr, sc.ptr };
            want[i] = try a.alloc(f32, rows);
            got[i] = try a.alloc(f32, rows + 1);
            yp[i] = got[i].ptr;
            var o: [72]f32 = undefined;
            if (f == .bp3) {
                bp3.quarry_gemv_bp3_avx512(&m3, ap[i], sp[i], cp[i], want[i].ptr);
                bp3.quarry_gemv_bp3_oracle(&m3, ap[i], sp[i], cp[i], &o);
            } else if (f == .bp2) { // per-64 BP2 ignores zero points
                kern.x86.zinc_gemv_bp2g_avx512(&m2, ap[i], sp[i], cp[i], want[i].ptr);
                xmat.zinc_gemv_bp2g_oracle(&m2, ap[i], sp[i], cp[i], &o);
            } else {
                q4.zinc_gemv_q4_avx512(&m4, ap[i], sp[i], cp[i], want[i].ptr);
                q4.zinc_gemv_q4_oracle(&m4, ap[i], sp[i], cp[i], &o);
                @memset(got[i], std.math.nan(f32));
                kern.x86.zinc_gemv_q4_zen5(&m4, ap[i], sp[i], cp[i], got[i].ptr);
                try t.expectEqualSlices(u32, @ptrCast(want[i]), @ptrCast(got[i][0..rows]));
                try t.expect(std.math.isNan(got[i][rows]));
            }
            try t.expectEqualSlices(u32, @ptrCast(o[0..rows]), @ptrCast(want[i]));
        }
        for (1..N + 1) |n| {
            for (got[0..n]) |g| @memset(g, std.math.nan(f32));
            switch (f) {
                .q4 => kern.x86.zinc_gemm_q4_zen5(&m4, n, &ap, &sp, &cp, &yp),
                .bp3 => kern.x86.zinc_gemm_bp3_zen5(&m3, n, &ap, &sp, &cp, &yp),
                .bp2 => kern.x86.zinc_gemm_bp2_zen5(&m2, n, &ap, &sp, &cp, &yp),
            }
            for (0..n) |i| {
                t.expectEqualSlices(u32, @ptrCast(want[i]), @ptrCast(got[i][0..rows])) catch |e| {
                    std.debug.print("gemm zen5 {t} {d}x{d} n {d} token {d}\n", .{ f, rows, cols, n, i });
                    return e;
                };
                try t.expect(std.math.isNan(got[i][rows]));
            }
        }
    };
}

// gemv_bp3_zen5.S's zero-point (tail) path: the fast loop is skipped whole when zeros
// are present, including rows past 32 and partial tiles; Zen5_test's shapes put zeros
// only on one 13-row shape.
test "Zen 5 BP3 gemv with zero points equals the oracle, incl. past 32 rows" {
    if (builtin.cpu.arch != .x86_64 or !kern.x86.zen5) return @import("../../../tests/testkit.zig").skip("needs an AVX-512 VL+VBMI+VNNI+GFNI+BMI2 build", .{});
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(51);
    const rnd = prng.random();
    for ([_][2]usize{ .{ 13, 256 }, .{ 37, 256 }, .{ 40, 384 }, .{ 1, 128 }, .{ 72, 640 } }) |sh| {
        const rows, const cols = sh;
        const ng = cols / 128;
        const nrt = (rows + 7) / 8;
        const data = try guarded(u8, nrt * ng * bp3.tile_bytes + 4);
        const scl = try guarded(u16, nrt * ng * 8);
        const zer = try guarded(u16, nrt * ng * 8);
        rnd.bytes(data);
        for (scl) |*s| s.* = @bitCast(@as(f16, @floatCast((rnd.float(f32) - 0.3) * 0.03)));
        for (zer) |*z| z.* = @bitCast(@as(f16, @floatCast(rnd.float(f32) * 7)));
        const m3: bp3.Bp3Matrix = .{ .rows = rows, .cols = cols, .n_groups = ng, .n_row_tiles = nrt, .planes = data.ptr, .scales_f16 = scl.ptr, .zeros_f16 = zer.ptr };
        const aq = try a.alignedAlloc(i8, .@"64", cols);
        const sum = try a.alloc(i32, cols / 64);
        const sc = try a.alloc(f32, cols / 64);
        for (aq) |*v| v.* = rnd.intRangeAtMost(i8, -127, 127);
        for (sum, sc, 0..) |*s, *c, g| {
            s.* = 0;
            for (aq[g * 64 ..][0..64]) |v| s.* += v;
            c.* = 0.02;
        }
        var want: [72]f32 = undefined;
        bp3.quarry_gemv_bp3_oracle(&m3, aq.ptr, sum.ptr, sc.ptr, &want);
        var got: [73]u32 = @splat(0x7fc0dead);
        bp3.quarry_gemv_bp3_zen5_asm(&m3, aq.ptr, sum.ptr, sc.ptr, @ptrCast(&got));
        try t.expectEqualSlices(u32, @ptrCast(want[0..rows]), got[0..rows]);
        try t.expectEqual(@as(u32, 0x7fc0dead), got[rows]);
    }
}

// gemv_bp3_zen5.S's .Lzero_out: n_groups = 0 writes +0 to every row; rows = 0 writes
// nothing. The C oracle agrees (acc stays +0 per half).
test "Zen 5 BP3 gemv: zero groups gives +0 rows, zero rows writes nothing" {
    if (builtin.cpu.arch != .x86_64 or !kern.x86.zen5) return @import("../../../tests/testkit.zig").skip("needs an AVX-512 VL+VBMI+VNNI+GFNI+BMI2 build", .{});
    var scl: [8]u16 = @splat(@bitCast(@as(f16, 0.03)));
    var zer: [8]u16 = @splat(@bitCast(@as(f16, 3.5)));
    var planes: [64]u8 = @splat(0xff);
    const aq: [128]i8 = @splat(127);
    const sum = [2]i32{ 5, -7 };
    const sc = [2]f32{ 0.5, 0.25 };
    const guard: u32 = 0x7fc0dead;
    for ([_]?[*]u16{ null, &zer }) |z| {
        const m3: bp3.Bp3Matrix = .{ .rows = 13, .cols = 0, .n_groups = 0, .n_row_tiles = 2, .planes = &planes, .scales_f16 = &scl, .zeros_f16 = z };
        var got: [16]u32 = @splat(guard);
        bp3.quarry_gemv_bp3_zen5_asm(&m3, &aq, &sum, &sc, @ptrCast(&got));
        for (got[0..13]) |g| try t.expectEqual(@as(u32, 0), g);
        for (got[13..]) |g| try t.expectEqual(guard, g);
        const m0: bp3.Bp3Matrix = .{ .rows = 0, .cols = 128, .n_groups = 1, .n_row_tiles = 0, .planes = &planes, .scales_f16 = &scl, .zeros_f16 = z };
        var got0: [4]u32 = @splat(guard);
        bp3.quarry_gemv_bp3_zen5_asm(&m0, &aq, &sum, &sc, @ptrCast(&got0));
        for (got0) |g| try t.expectEqual(guard, g);
    }
}

// gemv_bp2_zen5.S's .Lzero_out (its per-128 form, reached via bp2.gemvBest): zero
// groups writes +0 rows, zero rows nothing, in both ternary modes.
test "Zen 5 BP2 gemv (per-128): zero groups gives +0 rows, zero rows writes nothing" {
    if (builtin.cpu.arch != .x86_64 or !kern.x86.zen5) return @import("../../../tests/testkit.zig").skip("needs an AVX-512 VL+VBMI+VNNI+GFNI+BMI2 build", .{});
    var scl: [8]u16 = @splat(@bitCast(@as(f16, 0.03)));
    var planes: [256]u8 = @splat(0xff);
    const aq: [256]i8 = @splat(127);
    const sum = [2]i32{ 5, -7 };
    const guard: u32 = 0x7fc0dead;
    for ([_]bool{ false, true }) |ternary| {
        const m2: bp2.Bp2Matrix = .{ .rows = 13, .cols = 0, .n_groups = 0, .n_row_tiles = 2, .ternary = ternary, .planes = &planes, .scales_f16 = &scl, .zeros_f16 = null };
        var got: [16]u32 = @splat(guard);
        bp2.quarry_gemv_bp2_zen5_asm(&m2, &aq, &sum, 0.02, @ptrCast(&got));
        for (got[0..13]) |g| try t.expectEqual(@as(u32, 0), g);
        for (got[13..]) |g| try t.expectEqual(guard, g);
        const m0: bp2.Bp2Matrix = .{ .rows = 0, .cols = 128, .n_groups = 1, .n_row_tiles = 0, .ternary = ternary, .planes = &planes, .scales_f16 = &scl, .zeros_f16 = null };
        var got0: [4]u32 = @splat(guard);
        bp2.quarry_gemv_bp2_zen5_asm(&m0, &aq, &sum, 0.02, @ptrCast(&got0));
        for (got0) |g| try t.expectEqual(guard, g);
    }
}

// gemm_zen5.S's fallback (`jmp C` when ng > 32 or zeros, for Q4/BP3) and BP2's
// ng > 32 fallback to zinc_gemm_bp2g: >32-group shapes must still equal the oracle,
// and zero-pointed Q4/BP3 too. Full-range n (1..66) was already pinned for ng <= 32.
test "Zen 5 gemm: 33 groups and zero points fall back to the C bit for bit" {
    if (builtin.cpu.arch != .x86_64 or !kern.x86.zen5) return @import("../../../tests/testkit.zig").skip("needs an AVX-512 VL+VBMI+VNNI+GFNI+BMI2 build", .{});
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(52);
    const rnd = prng.random();
    for ([_]Fmt{ .q4, .bp3, .bp2 }) |f| for ([_]bool{ false, true }) |with_z| {
        if (f == .bp2 and with_z) continue; // per-64 BP2 has no zero points
        const rows, const cols = .{ 13, 4224 }; // 33 groups
        const ng = cols / 128;
        const nrt = (rows + 7) / 8;
        const data = try a.alignedAlloc(u8, .@"64", nrt * ng * (switch (f) {
            .q4 => q4.tile_bytes,
            .bp3 => bp3.tile_bytes,
            .bp2 => bp2.tile_bytes,
        }) + 64);
        rnd.bytes(data);
        const scl = try a.alloc(u16, nrt * ng * 8);
        for (scl) |*s| s.* = @bitCast(@as(f16, @floatCast((rnd.float(f32) - 0.3) * 0.03)));
        var zer: ?[*]u16 = null;
        if (with_z) {
            const z = try a.alloc(u16, scl.len);
            for (z) |*v| v.* = @bitCast(@as(f16, @floatCast(rnd.float(f32) * 7)));
            zer = z.ptr;
        }
        const m4: q4.Q4Matrix = .{ .rows = rows, .cols = cols, .n_groups = ng, .n_row_tiles = nrt, .nibbles = data.ptr, .scales_f16 = scl.ptr, .zeros_f16 = zer };
        const m3: bp3.Bp3Matrix = .{ .rows = rows, .cols = cols, .n_groups = ng, .n_row_tiles = nrt, .planes = data.ptr, .scales_f16 = scl.ptr, .zeros_f16 = zer };
        const m2: bp2.Bp2Matrix = .{ .rows = rows, .cols = cols, .n_groups = ng, .n_row_tiles = nrt, .ternary = false, .planes = data.ptr, .scales_f16 = scl.ptr, .zeros_f16 = null };
        const T = 3;
        var ap: [T][*]const i8 = undefined;
        var sp: [T][*]const i32 = undefined;
        var cp: [T][*]const f32 = undefined;
        var want: [T][16]f32 = undefined;
        var got: [T][17]u32 = @splat(@as([17]u32, @splat(@as(u32, 0x7fc0dead))));
        var yp: [T][*]f32 = undefined;
        const x = try a.alloc(f32, cols);
        for (0..T) |i| {
            for (x) |*v| v.* = rnd.floatNorm(f32);
            const aq = try a.alignedAlloc(i8, .@"64", cols);
            const sum = try a.alloc(i32, cols / 64);
            const sc = try a.alloc(f32, cols / 64);
            kern.scalar.act(x.ptr, cols, aq.ptr, sum.ptr, sc.ptr);
            ap[i], sp[i], cp[i] = .{ aq.ptr, sum.ptr, sc.ptr };
            yp[i] = @ptrCast(&got[i]);
            switch (f) {
                .q4 => q4.zinc_gemv_q4_oracle(&m4, aq.ptr, sum.ptr, sc.ptr, &want[i]),
                .bp3 => bp3.quarry_gemv_bp3_oracle(&m3, aq.ptr, sum.ptr, sc.ptr, &want[i]),
                .bp2 => xmat.zinc_gemv_bp2g_oracle(&m2, aq.ptr, sum.ptr, sc.ptr, &want[i]),
            }
        }
        switch (f) {
            .q4 => kern.x86.zinc_gemm_q4_zen5(&m4, T, &ap, &sp, &cp, &yp),
            .bp3 => kern.x86.zinc_gemm_bp3_zen5(&m3, T, &ap, &sp, &cp, &yp),
            .bp2 => kern.x86.zinc_gemm_bp2_zen5(&m2, T, &ap, &sp, &cp, &yp),
        }
        for (0..T) |i| {
            t.expectEqualSlices(u32, @ptrCast(want[i][0..rows]), got[i][0..rows]) catch |e| {
                std.debug.print("zen5 gemm fallback {t} zp {}", .{ f, with_z });
                return e;
            };
            try t.expectEqual(@as(u32, 0x7fc0dead), got[i][rows]);
        }
    };
}
