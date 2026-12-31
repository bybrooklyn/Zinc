//! Every kernel table this CPU runs against the scalar oracles, bit for bit.
const debug_env = @import("debug_env");
const std = @import("std");
const t = std.testing;
const kern = @import("kern.zig");
const xmat = @import("../../experts/loading/xmat.zig");
const Kind = xmat.Kind;

fn same(want: []const f32, got: []const f32) !void {
    try t.expectEqualSlices(u32, @ptrCast(want), @ptrCast(got));
}

test "activation quantization: every table gives the scalar bytes" {
    var prng = std.Random.DefaultPrng.init(31);
    const rnd = prng.random();
    var buf: [5]*const kern.Table = undefined;
    for ([_]usize{ 128, 200, 512, 2048 }) |cols| {
        var x: [2048]f32 = undefined;
        for (x[0..cols]) |*v| v.* = rnd.floatNorm(f32) * 3;
        x[5] = 0.5 * 127.0 / 127.0; // halves round away from zero
        @memset(x[64..128], 0); // an all-zero group
        const na = 2 * ((cols + 127) / 128);
        var aq0: [2048]i8 = undefined;
        var s0: [32]i32 = undefined;
        var c0: [32]f32 = undefined;
        kern.scalar.act(&x, cols, &aq0, &s0, &c0);
        for (kern.available(&buf)) |k| {
            var aq: [2048]i8 = undefined;
            var s: [32]i32 = undefined;
            var c: [32]f32 = undefined;
            k.act(&x, cols, &aq, &s, &c);
            try t.expectEqualSlices(i8, aq0[0 .. na * 64], aq[0 .. na * 64]);
            try t.expectEqualSlices(i32, s0[0..na], s[0..na]);
            try t.expectEqualSlices(u32, @ptrCast(c0[0..na]), @ptrCast(c[0..na]));
        }
    }
}

fn gemv(k: *const kern.Table, m: *const xmat.XMat, aq: [*]const i8, s: [*]const i32, c: [*]const f32, y: [*]f32) void {
    switch (m.kind) {
        .bp2 => k.bp2(&m.asBp2(), aq, s, c, y),
        .bp3 => k.bp3(&m.asBp3(), aq, s, c, y),
        .q4 => k.q4(&m.asQ4(), aq, s, c, y),
        .q8 => k.q8(&m.asQ8(), aq, s, c, y),
        .tcq3 => k.tcq3(&m.asTcq(), aq, s, c, y),
        .tcq4 => k.tcq4(&m.asTcq4(), aq, s, c, y),
        .tcq3r => k.tcq3r(&m.asTcq3r(), aq, s, c, y),
        .q6, .q8s => @panic("kern_test: q6 and q8s have no table kernel (xmat.gemvSplit)"),
    }
}

fn gemm(k: *const kern.Table, m: *const xmat.XMat, n: usize, aq: [*]const [*]const i8, s: [*]const [*]const i32, c: [*]const [*]const f32, y: [*]const [*]f32) bool {
    switch (m.kind) {
        .bp2 => (k.mm_bp2 orelse return false)(&m.asBp2(), n, aq, s, c, y),
        .bp3 => (k.mm_bp3 orelse return false)(&m.asBp3(), n, aq, s, c, y),
        .q4 => (k.mm_q4 orelse return false)(&m.asQ4(), n, aq, s, c, y),
        .q8 => (k.mm_q8 orelse return false)(&m.asQ8(), n, aq, s, c, y),
        .tcq3 => (k.mm_tcq3 orelse return false)(&m.asTcq(), n, aq, s, c, y),
        .tcq4 => (k.mm_tcq4 orelse return false)(&m.asTcq4(), n, aq, s, c, y),
        .tcq3r => (k.mm_tcq3r orelse return false)(&m.asTcq3r(), n, aq, s, c, y),
        .q6, .q8s => @panic("kern_test: q6 and q8s have no table kernel (xmat.gemvSplit)"),
    }
    return true;
}

test "gemv and gemm of every table and format equal the oracle bit for bit" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(32);
    const rnd = prng.random();
    const T = 10; // past one AVX2 pass of 8
    const max_cols = 4096 + 128; // one past the batched kernels' 32 groups
    const aq = try a.alignedAlloc(i8, .@"64", T * max_cols);
    const na = max_cols / 64;
    const sum = try a.alloc(i32, T * na);
    const sc = try a.alloc(f32, T * na);
    var ap: [T][*]const i8 = undefined;
    var sp: [T][*]const i32 = undefined;
    var cp: [T][*]const f32 = undefined;
    const x = try a.alloc(f32, max_cols);
    for (0..T) |i| {
        for (x) |*v| v.* = rnd.floatNorm(f32);
        x[i * 7] = 40; // outliers: groups' scales differ
        kern.scalar.act(x.ptr, max_cols, aq[i * max_cols ..].ptr, sum[i * na ..].ptr, sc[i * na ..].ptr);
        ap[i] = aq[i * max_cols ..].ptr;
        sp[i] = sum[i * na ..].ptr;
        cp[i] = sc[i * na ..].ptr;
    }
    var buf: [5]*const kern.Table = undefined;
    const tables = kern.available(&buf);
    for ([_][2]usize{ .{ 37, 256 }, .{ 16, 2048 }, .{ 24, max_cols } }) |shape| {
        const rows, const cols = shape;
        for (Kind.all ++ [_]Kind{ .tcq3, .tcq4, .tcq3r }) |kd| {
            const nrt = (rows + 7) / 8;
            const ng = cols / 128;
            const data = try a.alignedAlloc(u8, .@"64", nrt * ng * kd.tileBytes() + 64); // BP3 reads past
            rnd.bytes(data);
            const scl = try a.alloc(u16, nrt * ng * 8);
            for (scl) |*s| s.* = @bitCast(@as(f16, @floatCast((rnd.float(f32) - 0.3) * 0.03))); // tcq3r: any start state
            var m = xmat.XMat.init(kd, rows, cols, data.ptr, scl.ptr);
            var table: xmat.TcqTable = undefined;
            rnd.bytes(&table);
            if (kd == .tcq3) m.table = &table;
            var want: [T][64]f32 = undefined;
            for (0..T) |i| gemv(&kern.scalar, &m, ap[i], sp[i], cp[i], &want[i]);
            for (tables) |k| {
                var got: [T][64]f32 = undefined;
                var yp: [T][*]f32 = undefined;
                for (0..T) |i| {
                    gemv(k, &m, ap[i], sp[i], cp[i], &got[i]);
                    same(want[i][0..rows], got[i][0..rows]) catch |e| {
                        std.debug.print("gemv {s} {s} {d}x{d}\n", .{ @tagName(k.isa), @tagName(kd), rows, cols });
                        return e;
                    };
                }
                for ([_]usize{ 1, 2, 3, 5, 8, 9, T }) |n| {
                    @memset(std.mem.sliceAsBytes(&got), 0xff);
                    for (0..n) |i| yp[i] = &got[i];
                    if (!gemm(k, &m, n, &ap, &sp, &cp, &yp)) break;
                    for (0..n) |i| same(want[i][0..rows], got[i][0..rows]) catch |e| {
                        std.debug.print("gemm {s} {s} {d}x{d} n {d}\n", .{ @tagName(k.isa), @tagName(kd), rows, cols, n });
                        return e;
                    };
                }
            }
        }
    }
}

// Negative control for the oracle above: flip one packed weight bit and assert every
// table's output changes; a kernel that ignored that byte would pass an oracle-vs-table check
// on corrupted data while being wrong on real weights.
test "negative control: flipping one packed weight bit breaks the oracle comparison" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0xc0ffee);
    const rnd = prng.random();
    const rows, const cols = .{ 13, 256 };
    const aq = try a.alignedAlloc(i8, .@"64", cols);
    for (aq) |*v| v.* = rnd.intRangeAtMost(i8, -127, 127);
    const sum = try a.alloc(i32, cols / 64);
    const sc = try a.alloc(f32, cols / 64);
    for (sum, sc, 0..) |*s, *c, g| {
        s.* = 0;
        for (aq[g * 64 ..][0..64]) |v| s.* += v;
        c.* = 0.02;
    }
    var buf: [5]*const kern.Table = undefined;
    const tables = kern.available(&buf);
    for (Kind.all ++ [_]Kind{ .tcq3, .tcq4, .tcq3r }) |kd| {
        const nrt = (rows + 7) / 8;
        const ng = cols / 128;
        const data = try a.alignedAlloc(u8, .@"64", nrt * ng * kd.tileBytes() + 64); // BP3 reads past
        rnd.bytes(data);
        const scl = try a.alloc(u16, nrt * ng * 8);
        for (scl) |*s| s.* = @bitCast(@as(f16, @floatCast((rnd.float(f32) - 0.3) * 0.03)));
        var m = xmat.XMat.init(kd, rows, cols, data.ptr, scl.ptr);
        var table: xmat.TcqTable = undefined;
        rnd.bytes(&table);
        if (kd == .tcq3) m.table = &table;
        var clean: [64]f32 = undefined;
        var dirty: [64]f32 = undefined;
        gemv(&kern.scalar, &m, aq.ptr, sum.ptr, sc.ptr, &clean);
        // one bit in the packed data (tile 0, byte 7: a weight of row 0..7, group 0); a
        // kernel that ignored that byte still matches the oracle on corrupted data, so the
        // check that must fail is corrupted output vs the clean oracle output.
        // every table must see it: one that ignored the byte is what the control is for
        data[7] ^= 0x01;
        for (tables) |k| {
            gemv(k, &m, aq.ptr, sum.ptr, sc.ptr, &dirty);
            const u: []const u32 = @ptrCast(clean[0..rows]);
            const v: []const u32 = @ptrCast(dirty[0..rows]);
            if (std.mem.eql(u32, u, v)) {
                std.debug.print("negative control {s} {s}: flipping packed byte 7 changed nothing\n", .{ @tagName(k.isa), @tagName(kd) });
                return error.TestUnexpectedResult;
            }
        }
        data[7] ^= 0x01; // restore: every table must again match the clean oracle
        for (tables) |k| {
            gemv(k, &m, aq.ptr, sum.ptr, sc.ptr, &dirty);
            try same(clean[0..rows], dirty[0..rows]);
        }
    }
}

// (audit HIGH) simulated AVX2-only set (avx512f/bw/vnni/gfni/vbmi cleared) picks avx2_table; full set picks x86.
test "audit-isa: AVX2-only picks avx2_table" {
    if (@import("builtin").cpu.arch != .x86_64) return @import("../../../tests/testkit.zig").skip("x86 only", .{});
    var f = @import("builtin").cpu.features;
    for ([_]std.Target.x86.Feature{ .avx512f, .avx512bw, .avx512vnni, .gfni, .avx512vbmi }) |feat| f.removeFeature(@backingInt(feat));
    try t.expect(kern.x86.pickForTest(f).?.isa == .avx2);
    var g = @import("builtin").cpu.features;
    for ([_]std.Target.x86.Feature{ .avx512f, .avx512bw, .avx512vnni, .gfni, .f16c, .avx2 }) |feat| g.addFeature(@backingInt(feat));
    try t.expect(kern.x86.pickForTest(g).?.isa == .x86);
}

fn avx2Table() ?*const kern.Table {
    var buf: [5]*const kern.Table = undefined;
    for (kern.available(&buf)) |k| if (k.isa == .avx2) return k;
    return null;
}

test "audit-bp3: AVX2 BP2/BP3 gemv at the last tile reads no past-end byte" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // Windows: no mmap guard page
    if (@import("builtin").cpu.arch != .x86_64) return;
    const k = avx2Table() orelse return;
    // 2 row tiles x 2 groups, planes exactly tile-sized (no slack), guard page after
    for ([_]Kind{ .bp2, .bp3 }) |kd| {
        const ps = std.heap.pageSize();
        const len = 4 * kd.tileBytes();
        const body = (len + ps - 1) / ps * ps;
        const m = try std.posix.mmap(null, body + ps, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        defer std.posix.munmap(m);
        if (std.c.mprotect(@ptrCast(@alignCast(m.ptr + body)), ps, .{}) != 0) return error.Mprotect;
        const planes = m[body - len .. body];
        var prng = std.Random.DefaultPrng.init(7);
        prng.random().bytes(planes);
        var scl: [32]u16 = undefined;
        for (&scl) |*s| s.* = @bitCast(@as(f16, 0.03));
        const mat = xmat.XMat.init(kd, 13, 256, planes.ptr, &scl);
        var aq: [256]i8 = undefined;
        for (&aq, 0..) |*v, i| v.* = @intCast(@as(i32, @intCast(i % 255)) - 127);
        const sum = [4]i32{ 1, -2, 3, 0 };
        const sc = [4]f32{ 1, 0.5, 0.25, 2 };
        var want: [16]f32 = undefined;
        var got: [16]f32 = undefined;
        gemv(&kern.scalar, &mat, &aq, &sum, &sc, &want);
        gemv(k, &mat, &aq, &sum, &sc, &got);
        try same(want[0..13], got[0..13]);
    }
}

// (CPU audit 12-11) the table kernels' hard inputs: alternating +-127, all +127 and all
// -127 with every code at its top, partial last tiles; nothing is written past the rows.
test "bp2, bp3 and q4 of every table: extreme inputs and partial tiles equal the oracle, nothing past the rows" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(33);
    const rnd = prng.random();
    var buf: [5]*const kern.Table = undefined;
    const tables = kern.available(&buf);
    const guard: u32 = 0x7fc0dead; // a NaN no kernel writes
    for ([_][2]usize{ .{ 13, 128 }, .{ 37, 256 }, .{ 61, 2048 } }) |shape| {
        const rows, const cols = shape;
        const na = cols / 64;
        const aq = try a.alignedAlloc(i8, .@"64", cols);
        const sum = try a.alloc(i32, na);
        const sc = try a.alloc(f32, na);
        for (0..4) |case| {
            for (aq, 0..) |*v, i| v.* = switch (case) {
                0 => if (i % 2 == 0) 127 else -127,
                1 => 127,
                2 => -127,
                else => rnd.intRangeAtMost(i8, -127, 127),
            };
            for (sum, sc, 0..) |*s, *c, g| {
                s.* = 0;
                for (aq[g * 64 ..][0..64]) |v| s.* += v;
                c.* = 0.01 + 0.001 * @as(f32, @floatFromInt(g));
            }
            for ([_]Kind{ .bp2, .bp3, .q4 }) |kd| {
                const nrt = (rows + 7) / 8;
                const data = try a.alignedAlloc(u8, .@"64", nrt * (cols / 128) * kd.tileBytes() + 64);
                if (case == 1 or case == 2) @memset(data, 0xff) else rnd.bytes(data);
                const scl = try a.alloc(u16, nrt * (cols / 128) * 8);
                for (scl) |*s| s.* = @bitCast(@as(f16, @floatCast((rnd.float(f32) - 0.3) * 0.03)));
                const m = xmat.XMat.init(kd, rows, cols, data.ptr, scl.ptr);
                var want: [72]f32 = undefined;
                gemv(&kern.scalar, &m, aq.ptr, sum.ptr, sc.ptr, &want);
                for (tables) |k| {
                    var got: [72]u32 = @splat(guard);
                    gemv(k, &m, aq.ptr, sum.ptr, sc.ptr, @ptrCast(&got));
                    same(want[0..rows], @ptrCast(got[0..rows])) catch |e| {
                        std.debug.print("{s} {s} {d}x{d} case {d}\n", .{ @tagName(k.isa), @tagName(kd), rows, cols, case });
                        return e;
                    };
                    for (got[rows..]) |g| try t.expectEqual(guard, g);
                    // two tokens at once: the batched kernels' epi16 sums at their largest
                    var two: [2][72]u32 = @splat(@splat(guard));
                    const n2: [2][*]f32 = .{ @ptrCast(&two[0]), @ptrCast(&two[1]) };
                    if (!gemm(k, &m, 2, &.{ aq.ptr, aq.ptr }, &.{ sum.ptr, sum.ptr }, &.{ sc.ptr, sc.ptr }, &n2)) continue;
                    for (&two) |*g2| {
                        same(want[0..rows], @ptrCast(g2[0..rows])) catch |e| {
                            std.debug.print("gemm {s} {s} {d}x{d} case {d}\n", .{ @tagName(k.isa), @tagName(kd), rows, cols, case });
                            return e;
                        };
                        for (g2[rows..]) |g| try t.expectEqual(guard, g);
                    }
                }
            }
        }
    }
}

test "AVX2 BP3 with per-row zero points equals the oracle" {
    if (@import("builtin").cpu.arch != .x86_64 or !kern.x86.avx2_ok) return;
    const bp3 = @import("../../../model_files/quantization/formats/bp3.zig");
    var prng = std.Random.DefaultPrng.init(34);
    const rnd = prng.random();
    const rows = 21;
    const cols = 384;
    const nrt = (rows + 7) / 8;
    var planes: [nrt * 3 * 384]u8 = undefined;
    rnd.bytes(&planes);
    var scl: [nrt * 3 * 8]u16 = undefined;
    var zer: [nrt * 3 * 8]u16 = undefined;
    for (&scl, &zer) |*s, *z| {
        s.* = @bitCast(@as(f16, @floatCast(rnd.float(f32) * 0.02)));
        z.* = @bitCast(@as(f16, @floatFromInt(rnd.uintLessThan(u8, 8))));
    }
    var aq: [cols]i8 = undefined;
    for (&aq) |*v| v.* = rnd.intRangeAtMost(i8, -127, 127);
    var sum: [cols / 64]i32 = undefined;
    var sc: [cols / 64]f32 = undefined;
    for (&sum, &sc, 0..) |*s, *c, g| {
        s.* = 0;
        for (aq[g * 64 ..][0..64]) |v| s.* += v;
        c.* = 0.02;
    }
    const m: bp3.Bp3Matrix = .{ .rows = rows, .cols = cols, .n_groups = 3, .n_row_tiles = nrt, .planes = &planes, .scales_f16 = &scl, .zeros_f16 = &zer };
    var want: [rows]f32 = undefined;
    var got: [rows]f32 = undefined;
    bp3.quarry_gemv_bp3_oracle(&m, &aq, &sum, &sc, &want);
    kern.x86.quarry_gemv_bp3_avx2(&m, &aq, &sum, &sc, &got);
    try same(&want, &got);
}

test "the active table is one this CPU has" {
    var buf: [5]*const kern.Table = undefined;
    const all = kern.available(&buf);
    try t.expect(all[all.len - 1].isa == .scalar);
    if (debug_env.kernList()) for (all) |x| std.debug.print("kern: {s}\n", .{@tagName(x.isa)});
    const k = kern.active();
    for (all) |x| {
        if (x == k) return;
    }
    return error.TestUnexpectedResult;
}

test "the zen5 table is not offered when targeting Windows (its .S files are dropped there)" {
    const win = @import("builtin").os.tag == .windows;
    try t.expect(kern.x86.zen5Offered() == (!win and kern.x86.zen5));
    if (win) try t.expect(!kern.x86.zen5);
    var buf: [5]*const kern.Table = undefined;
    for (kern.available(&buf)) |x| if (x.isa == .zen5) try t.expect(kern.x86.zen5Offered());
}

// Rows 1..9 (one tile) and 31..33 (the 32-row fast-path boundary) for every kind: the
// masked tail stores must hit exactly rows and nothing past, bit for bit vs the oracle.
test "every table: rows 1..9 and 31..33 equal the oracle, nothing past the rows" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(41);
    const rnd = prng.random();
    var buf: [5]*const kern.Table = undefined;
    const tables = kern.available(&buf);
    const cols = 256;
    const aq = try a.alignedAlloc(i8, .@"64", cols);
    for (aq, 0..) |*v, i| v.* = if (i % 2 == 0) 127 else -127;
    const sum = try a.alloc(i32, cols / 64);
    const sc = try a.alloc(f32, cols / 64);
    for (sum, sc, 0..) |*s, *c, g| {
        s.* = 0;
        for (aq[g * 64 ..][0..64]) |v| s.* += v;
        c.* = 0.01 + 0.001 * @as(f32, @floatFromInt(g));
    }
    const guard: u32 = 0x7fc0dead;
    for ([_]usize{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 31, 32, 33 }) |rows| {
        for (Kind.all ++ [_]Kind{.tcq3}) |kd| {
            const nrt = (rows + 7) / 8;
            const ng = cols / 128;
            const data = try a.alignedAlloc(u8, .@"64", nrt * ng * kd.tileBytes() + 64);
            rnd.bytes(data);
            const scl = try a.alloc(u16, nrt * ng * 8);
            for (scl) |*s| s.* = @bitCast(@as(f16, @floatCast((rnd.float(f32) - 0.3) * 0.03)));
            var m = xmat.XMat.init(kd, rows, cols, data.ptr, scl.ptr);
            var table: xmat.TcqTable = undefined;
            rnd.bytes(&table);
            if (kd == .tcq3) m.table = &table;
            var want: [40]f32 = undefined;
            gemv(&kern.scalar, &m, aq.ptr, sum.ptr, sc.ptr, &want);
            for (tables) |k| {
                var got: [40]u32 = @splat(guard);
                gemv(k, &m, aq.ptr, sum.ptr, sc.ptr, @ptrCast(&got));
                same(want[0..rows], @ptrCast(got[0..rows])) catch |e| {
                    std.debug.print("rows-tail {s} {s} rows {d}\n", .{ @tagName(k.isa), @tagName(kd), rows });
                    return e;
                };
                for (got[rows..]) |g| try t.expectEqual(guard, g);
            }
        }
    }
}

test "every table: zero groups gives +0 rows, zero rows writes nothing" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(42);
    const rnd = prng.random();
    var buf: [5]*const kern.Table = undefined;
    const tables = kern.available(&buf);
    const aq = try a.alignedAlloc(i8, .@"64", 256);
    for (aq, 0..) |*v, i| v.* = @intCast(@as(i32, @intCast(i % 255)) - 127);
    const sum = [4]i32{ 3, -4, 5, -6 };
    const sc = [4]f32{ 0.5, 0.25, 2, 1 };
    const guard: u32 = 0x7fc0dead;
    for (Kind.all ++ [_]Kind{.tcq3}) |kd| {
        var table: xmat.TcqTable = undefined;
        rnd.bytes(&table);
        // n_groups = 0: no group contributes, every row is +0.0 whatever the bytes/scales
        for ([_]usize{ 1, 5, 8, 13 }) |rows| {
            const data = try a.alignedAlloc(u8, .@"64", 64);
            rnd.bytes(data);
            const scl = try a.alloc(u16, 8);
            for (scl) |*s| s.* = @bitCast(@as(f16, @floatCast(rnd.float(f32) * 0.03)));
            var m = xmat.XMat.init(kd, rows, 0, data.ptr, scl.ptr);
            if (kd == .tcq3) m.table = &table;
            var want: [16]f32 = undefined;
            gemv(&kern.scalar, &m, aq.ptr, &sum, &sc, &want);
            for (tables) |k| {
                var got: [16]u32 = @splat(guard);
                gemv(k, &m, aq.ptr, &sum, &sc, @ptrCast(&got));
                try same(want[0..rows], @ptrCast(got[0..rows]));
                for (got[0..rows]) |g| try t.expectEqual(@as(u32, 0), g);
                for (got[rows..]) |g| try t.expectEqual(guard, g);
            }
            // batched form of the same empty matrix (where the table has one)
            var ap = [2][*]const i8{ aq.ptr, aq.ptr };
            var sp = [2][*]const i32{ &sum, &sum };
            var cp = [2][*]const f32{ &sc, &sc };
            for (tables) |k| {
                var g0: [16]u32 = @splat(guard);
                var g1: [16]u32 = @splat(guard);
                var yp = [2][*]f32{ @ptrCast(&g0), @ptrCast(&g1) };
                if (!gemm(k, &m, 2, &ap, &sp, &cp, &yp)) continue;
                for (g0[0..rows]) |g| try t.expectEqual(@as(u32, 0), g);
                for (g1[0..rows]) |g| try t.expectEqual(@as(u32, 0), g);
                for (g0[rows..]) |g| try t.expectEqual(guard, g);
                for (g1[rows..]) |g| try t.expectEqual(guard, g);
            }
            _ = &ap;
        }
        // rows = 0 (n_row_tiles = 0): not one float written, every table
        const data = try a.alignedAlloc(u8, .@"64", 64);
        const scl = try a.alloc(u16, 16);
        var m = xmat.XMat.init(kd, 0, 256, data.ptr, scl.ptr);
        if (kd == .tcq3) m.table = &table;
        for (tables) |k| {
            var got: [8]u32 = @splat(guard);
            gemv(k, &m, aq.ptr, &sum, &sc, @ptrCast(&got));
            for (got) |g| try t.expectEqual(guard, g);
        }
    }
}

test "every table: zero activations quantize and gemv to +0 rows" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(43);
    const rnd = prng.random();
    var buf: [5]*const kern.Table = undefined;
    const tables = kern.available(&buf);
    const rows, const cols = .{ 13, 256 };
    const x = try a.alloc(f32, cols);
    @memset(x, 0);
    const aq = try a.alignedAlloc(i8, .@"64", cols);
    const sum = try a.alloc(i32, cols / 64);
    const sc = try a.alloc(f32, cols / 64);
    kern.scalar.act(x.ptr, cols, aq.ptr, sum.ptr, sc.ptr);
    for (aq) |v| try t.expectEqual(@as(i8, 0), v);
    for (sum) |v| try t.expectEqual(@as(i32, 0), v);
    for (sc) |v| try t.expectEqual(@as(u32, 0), @as(u32, @bitCast(v)));
    const guard: u32 = 0x7fc0dead;
    for (Kind.all ++ [_]Kind{.tcq3}) |kd| {
        const nrt = (rows + 7) / 8;
        const ng = cols / 128;
        const data = try a.alignedAlloc(u8, .@"64", nrt * ng * kd.tileBytes() + 64);
        rnd.bytes(data);
        const scl = try a.alloc(u16, nrt * ng * 8);
        for (scl) |*s| s.* = @bitCast(@as(f16, @floatCast(rnd.float(f32) * 0.03))); // >= 0 scales
        var m = xmat.XMat.init(kd, rows, cols, data.ptr, scl.ptr);
        var table: xmat.TcqTable = undefined;
        rnd.bytes(&table);
        if (kd == .tcq3) m.table = &table;
        for (tables) |k| {
            var got: [16]u32 = @splat(guard);
            gemv(k, &m, aq.ptr, sum.ptr, sc.ptr, @ptrCast(&got));
            for (got[0..rows]) |g| try t.expectEqual(@as(u32, 0), g);
            for (got[rows..]) |g| try t.expectEqual(guard, g);
        }
    }
}

// Every code at its top (0xff bytes: Q8 255, Q4 nibble 15, BP/Tcq max state) against
// activations at +-127: the dpbusd corner the random tests only approach.
test "every table: all-max and all-min codes at +-127 activations equal the oracle" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(44);
    const rnd = prng.random();
    var buf: [5]*const kern.Table = undefined;
    const tables = kern.available(&buf);
    const rows, const cols = .{ 13, 256 };
    const aq = try a.alignedAlloc(i8, .@"64", cols);
    const sum = try a.alloc(i32, cols / 64);
    const sc = try a.alloc(f32, cols / 64);
    const guard: u32 = 0x7fc0dead;
    for (0..4) |case| {
        const aval: i8 = if (case % 2 == 0) 127 else -127;
        @memset(aq, aval);
        for (sum, sc, 0..) |*s, *c, g| {
            s.* = @as(i32, aval) * 64;
            c.* = 0.01 + 0.001 * @as(f32, @floatFromInt(g));
        }
        for (Kind.all ++ [_]Kind{.tcq3}) |kd| {
            const nrt = (rows + 7) / 8;
            const ng = cols / 128;
            const data = try a.alignedAlloc(u8, .@"64", nrt * ng * kd.tileBytes() + 64);
            @memset(data, if (case < 2) @as(u8, 0xff) else 0);
            const scl = try a.alloc(u16, nrt * ng * 8);
            for (scl) |*s| s.* = @bitCast(@as(f16, @floatCast(rnd.float(f32) * 0.03)));
            var m = xmat.XMat.init(kd, rows, cols, data.ptr, scl.ptr);
            var table: xmat.TcqTable = undefined;
            rnd.bytes(&table);
            if (kd == .tcq3) m.table = &table;
            var want: [16]f32 = undefined;
            gemv(&kern.scalar, &m, aq.ptr, sum.ptr, sc.ptr, &want);
            for (tables) |k| {
                var got: [16]u32 = @splat(guard);
                gemv(k, &m, aq.ptr, sum.ptr, sc.ptr, @ptrCast(&got));
                same(want[0..rows], @ptrCast(got[0..rows])) catch |e| {
                    std.debug.print("extremes {s} {s} case {d}\n", .{ @tagName(k.isa), @tagName(kd), case });
                    return e;
                };
                for (got[rows..]) |g| try t.expectEqual(guard, g);
            }
        }
    }
}

test "activation quantization: odd cols 0,1,17,63,65,129,255,1025 bit-exact every table" {
    var prng = std.Random.DefaultPrng.init(45);
    const rnd = prng.random();
    var buf: [5]*const kern.Table = undefined;
    const tables = kern.available(&buf);
    var x: [2048]f32 = undefined;
    for (&x) |*v| v.* = rnd.floatNorm(f32) * 3;
    for ([_]usize{ 0, 1, 17, 63, 65, 129, 255, 1025 }) |cols| {
        if (cols > 0) {
            x[0] = 37.5;
            x[cols - 1] = -37.5;
        }
        const na = 2 * ((cols + 127) / 128);
        var aq0: [2048]i8 = undefined;
        var s0: [32]i32 = undefined;
        var c0: [32]f32 = undefined;
        kern.scalar.act(&x, cols, &aq0, &s0, &c0);
        for (tables) |k| {
            var aq: [2048]i8 = @splat(0x55);
            var s: [32]i32 = @splat(999);
            var c: [32]f32 = @splat(std.math.nan(f32));
            k.act(&x, cols, &aq, &s, &c);
            try t.expectEqualSlices(i8, aq0[0 .. na * 64], aq[0 .. na * 64]);
            try t.expectEqualSlices(i32, s0[0..na], s[0..na]);
            try t.expectEqualSlices(u32, @ptrCast(c0[0..na]), @ptrCast(c[0..na]));
            if (cols == 0) { // nothing written at all
                try t.expectEqual(@as(i8, 0x55), aq[0]);
                try t.expectEqual(@as(i32, 999), s[0]);
            }
        }
    }
}

test "every table: gemm with nt=0 writes nothing" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(46);
    const rnd = prng.random();
    var buf: [5]*const kern.Table = undefined;
    const tables = kern.available(&buf);
    const rows, const cols = .{ 13, 256 };
    const aq = try a.alignedAlloc(i8, .@"64", cols);
    for (aq) |*v| v.* = rnd.intRangeAtMost(i8, -127, 127);
    const sum = [4]i32{ 1, -2, 3, 0 };
    const sc = [4]f32{ 1, 0.5, 0.25, 2 };
    const guard: u32 = 0x7fc0dead;
    var ap = [1][*]const i8{aq.ptr};
    var sp = [1][*]const i32{&sum};
    var cp = [1][*]const f32{&sc};
    for (Kind.all ++ [_]Kind{.tcq3}) |kd| {
        const nrt = (rows + 7) / 8;
        const ng = cols / 128;
        const data = try a.alignedAlloc(u8, .@"64", nrt * ng * kd.tileBytes() + 64);
        rnd.bytes(data);
        const scl = try a.alloc(u16, nrt * ng * 8);
        for (scl) |*s| s.* = @bitCast(@as(f16, 0.03));
        var m = xmat.XMat.init(kd, rows, cols, data.ptr, scl.ptr);
        var table: xmat.TcqTable = undefined;
        rnd.bytes(&table);
        if (kd == .tcq3) m.table = &table;
        for (tables) |k| {
            var got: [32]u32 = @splat(guard);
            var yp = [1][*]f32{@ptrCast(&got)};
            if (!gemm(k, &m, 0, &ap, &sp, &cp, &yp)) continue;
            for (got) |g| try t.expectEqual(guard, g);
        }
    }
    _ = &ap;
}

// (audit-isa) one AVX-512 feature short must not pick the x86 table; neither set falls
// back to it (its gemvs are the oracles there) rather than to no table at all.
test "audit-isa: partial AVX-512 picks avx2, neither set falls back to the x86 table" {
    if (@import("builtin").cpu.arch != .x86_64) return @import("../../../tests/testkit.zig").skip("x86 only", .{});
    var f = @import("builtin").cpu.features;
    for ([_]std.Target.x86.Feature{ .avx2, .f16c, .ssse3 }) |feat| f.addFeature(@backingInt(feat));
    f.removeFeature(@backingInt(std.Target.x86.Feature.gfni));
    try t.expect(kern.x86.pickForTest(f).?.isa == .avx2);
    var g = @import("builtin").cpu.features;
    for ([_]std.Target.x86.Feature{ .avx2, .f16c, .ssse3 }) |feat| g.addFeature(@backingInt(feat));
    g.removeFeature(@backingInt(std.Target.x86.Feature.avx512f));
    try t.expect(kern.x86.pickForTest(g).?.isa == .avx2);
    var h = @import("builtin").cpu.features;
    for ([_]std.Target.x86.Feature{ .avx512f, .avx512bw, .avx512vnni, .gfni, .avx512vbmi, .avx2, .f16c, .ssse3 }) |feat| h.removeFeature(@backingInt(feat));
    try t.expect(kern.x86.pickForTest(h).?.isa == .x86);
}

test "AVX2 bp2/bp3 gemv past the LUT size falls back to the oracle" {
    // gemv_avx2.c: n_groups > LUT_MAX_NG (64) routes to the oracle. 65 groups is the
    // smallest such matrix; the LUT path would overflow its stack tables instead.
    if (@import("builtin").cpu.arch != .x86_64 or !kern.x86.avx2_ok) return;
    const bp2 = @import("../../../model_files/quantization/formats/bp2.zig");
    var prng = std.Random.DefaultPrng.init(65);
    const rnd = prng.random();
    const rows, const cols = .{ 17, 65 * 128 };
    const ng: usize = 65;
    const nrt = (rows + 7) / 8;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const aq = try a.alignedAlloc(i8, .@"64", cols);
    for (aq) |*v| v.* = rnd.intRangeAtMost(i8, -127, 127);
    const sum = try a.alloc(i32, cols / 64);
    const sc = try a.alloc(f32, cols / 64);
    for (sum, sc, 0..) |*s, *c, g| {
        s.* = 0;
        for (aq[g * 64 ..][0..64]) |v| s.* += v;
        c.* = 0.013;
    }
    const data = try a.alignedAlloc(u8, .@"64", nrt * ng * bp2.tile_bytes + 64);
    rnd.bytes(data);
    const scl = try a.alloc(u16, nrt * ng * 8);
    for (scl) |*s| s.* = @bitCast(@as(f16, @floatCast((rnd.float(f32) - 0.3) * 0.03)));
    const bp3 = @import("../../../model_files/quantization/formats/bp3.zig");
    var want: [17]f32 = undefined;
    var got: [17]f32 = undefined;
    const m3: bp3.Bp3Matrix = .{ .rows = rows, .cols = cols, .n_groups = ng, .n_row_tiles = nrt, .planes = data.ptr, .scales_f16 = scl.ptr, .zeros_f16 = null };
    bp3.quarry_gemv_bp3_oracle(&m3, aq.ptr, sum.ptr, sc.ptr, &want);
    kern.x86.quarry_gemv_bp3_avx2(&m3, aq.ptr, sum.ptr, sc.ptr, &got);
    try same(&want, &got);
    const m2: bp2.Bp2Matrix = .{ .rows = rows, .cols = cols, .n_groups = ng, .n_row_tiles = nrt, .ternary = false, .planes = data.ptr, .scales_f16 = scl.ptr, .zeros_f16 = null };
    const bp2g_avx2 = struct {
        extern "c" fn zinc_gemv_bp2g_avx2(*const bp2.Bp2Matrix, [*]const i8, [*]const i32, [*]const f32, [*]f32) void;
    }.zinc_gemv_bp2g_avx2;
    xmat.zinc_gemv_bp2g_oracle(&m2, aq.ptr, sum.ptr, sc.ptr, &want);
    bp2g_avx2(&m2, aq.ptr, sum.ptr, sc.ptr, &got);
    try same(&want, &got);
}
