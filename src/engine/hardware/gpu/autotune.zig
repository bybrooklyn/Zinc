//! The fastest variant of each kernel on this card, timed once and kept.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const hal = @import("../hal.zig");
pub const Mat = @import("../cpu/mat.zig").Mat;
pub const spec = @import("../nvidia/mv_spec.zig");
const ktune = @import("../nvidia/ktune.zig");
const gpu_zig = @import("../gpu.zig");
const B = gpu_zig.B;
const warp_rows_min = gpu_zig.warp_rows_min;
const Gpu = gpu_zig.Gpu;
const Hit = Gpu.Hit;
const KtMv = Gpu.KtMv;
const KtGemm = Gpu.KtGemm;
pub const q8RowBytes = Gpu.q8RowBytes;
pub const func = Gpu.func;
const now = Gpu.now;

/// Whether mm_q8q8_tc beats mm_q8q8 on this card: each timed on one matrix (allocFor's zeros), best of
/// three after a warm-up (a card without tensor cores, once a start: a few ms).
pub fn tcFaster(self: *Gpu) !bool {
    const rows: u32 = 1024;
    const cols: u32 = 2048;
    const n: u32 = 128;
    const w = try self.allocFor(.scratch, rows * q8RowBytes(cols) / 4);
    defer self.freeDev(w);
    const x = try self.allocFor(.scratch, n * cols / 4 + n * cols / 64);
    defer self.freeDev(x);
    const y = try self.allocFor(.scratch, n * rows);
    defer self.freeDev(y);
    var ns: [2]u64 = @splat(std.math.maxInt(u64));
    for ([_][*:0]const u8{ "mm_q8q8", "mm_q8q8_tc" }, &ns, [_][2]u32{ .{ 32, 256 }, .{ 64, 128 } }) |name, *best, shape| {
        const k = try self.func(name);
        for (0..4) |r| {
            var pw = w;
            var pq = x;
            var ps = x + n * cols;
            var py = y;
            var a = [3]u32{ rows, cols, n };
            var pg = [_]?*anyopaque{ &pw, &pq, &ps, &py, &a[0], &a[1], &a[2] };
            try B.syncStream(self.stream);
            const t0 = now();
            try self.launch(k, .{ rows / 64, (n + shape[0] - 1) / shape[0], 1 }, .{ shape[1], 1, 1 }, 0, &pg);
            try B.syncStream(self.stream);
            if (r > 0) best.* = @min(best.*, now() - t0);
        }
    }
    const tensor = ns[1] <= ns[0];
    if (!@import("builtin").is_test) if (B.info()) |d| std.debug.print("zn: {s} (no tensor cores): prompts use the {s} kernels; timed {d} us tensor, {d} us dp4a (ZINC_TC=1 or 0 decides)\n", .{ d.nameSlice(), if (tensor) "tensor" else "dp4a", ns[1] / 1000, ns[0] / 1000 });
    return tensor;
}

/// zn tune's picks for this GPU, driver and PTX (none in tests).
pub fn loadTune(self: *Gpu) void {
    if (@import("builtin").is_test) return;
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const p = self.tunePath(&buf) catch return;
    const io = std.Io.Threaded.global_single_threaded.io();
    const text = std.Io.Dir.cwd().readFileAlloc(io, p, self.gpa, .limited(1 << 20)) catch return;
    defer self.gpa.free(text);
    self.spec.parse(self.gpa, text) catch {};
}

pub fn ktHeader(self: *Gpu) !ktune.Header {
    const d = B.info() orelse return error.NoGpu;
    const cc = try std.fmt.allocPrint(self.gpa, "{d}.{d}", .{ d.cc_major, d.cc_minor });
    const gpu = try self.gpa.dupe(u8, d.nameSlice());
    const drv = try self.gpa.dupe(u8, spec.driver());
    return .{ .gpu = gpu, .cc = cc, .driver = drv, .zn = @import("build_info").commit };
}

/// Autotune cache path: ~/.zinc/cache/tune/<gpu>-<cc>-<hash>.json (ktune key:
/// device name + cc + driver + zn version). Empty string: no cache (ZINC_TUNE=0).
pub fn ktunePath(self: *Gpu, buf: []u8) ![]u8 {
    if (self.kt_off) return buf[0..0];
    const home = @import("../../../config.zig").homeDir();
    const io = std.Io.Threaded.global_single_threaded.io();
    const d = B.info() orelse return error.NoGpu;
    var h = std.hash.Wyhash.init(0);
    h.update(d.nameSlice());
    h.update(&.{ @intCast(d.cc_major), @intCast(d.cc_minor) });
    h.update(spec.driver());
    h.update(@import("build_info").commit);
    h.update(self.src);
    if (self.mod80 != null) h.update(self.src80);
    if (self.mod120 != null) h.update(self.src120);
    var name: [64]u8 = undefined;
    var n: usize = 0;
    for (d.nameSlice()) |ch| {
        if (n == name.len) break;
        if (std.ascii.isAlphanumeric(ch)) {
            name[n] = std.ascii.toLower(ch);
            n += 1;
        }
    }
    return std.fmt.bufPrint(buf, "{s}/{s}/cache/tune/{s}-{d}.{d}-{x:0>16}.json", .{ home, @import("../../../config.zig").dataDirName(io, home), name[0..n], d.cc_major, d.cc_minor, h.final() });
}

pub fn ktInit(self: *Gpu) void {
    const off = if (libc.getenv("ZINC_TUNE")) |v| ktune.disabled(std.mem.span(v)) else false;
    self.kt_off = off or hal.metal or B.info() == null or std.mem.eql(u8, @import("../../../config.zig").homeDir(), "/nonexistent-home"); // no home at all: no cache
    if (@import("builtin").is_test) self.kt_off = true; // (the GPU test opts in explicitly)
    self.kt_deadline = now() + ktune.budget_ms * std.time.ns_per_ms;
    if (self.kt_off) return;
    self.ktLoad();
}

/// Load the cache; a stale or foreign file is dropped whole (the key changed).
pub fn ktLoad(self: *Gpu) void {
    const h = self.ktHeader() catch return;
    // h.gpu/cc/driver are owned by kt_file from here on (freed in deinit)
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const p = self.ktunePath(&buf) catch {
        self.gpa.free(h.gpu);
        self.gpa.free(h.cc);
        self.gpa.free(h.driver);
        return;
    };
    const io = std.Io.Threaded.global_single_threaded.io();
    const text = std.Io.Dir.cwd().readFileAlloc(io, p, self.gpa, .limited(16 << 20)) catch {
        self.kt_file = .{ .version = 1, .gpu = h.gpu, .cc = h.cc, .driver = h.driver, .zn = h.zn, .entries = &.{} };
        self.kt_loaded = true;
        return;
    };
    defer self.gpa.free(text);
    // parse into storage that lives as long as the Gpu (kt_arena, freed in deinit)
    self.kt_arena = std.heap.ArenaAllocator.init(self.gpa);
    const f = ktune.File.parse(self.kt_arena.?.allocator(), text) orelse {
        self.kt_file = .{ .version = 1, .gpu = h.gpu, .cc = h.cc, .driver = h.driver, .zn = h.zn, .entries = &.{} };
        self.kt_loaded = true;
        return;
    };
    // (entries point into kt_arena)
    if (!ktune.File.valid(f, h)) {
        self.kt_file = .{ .version = 1, .gpu = h.gpu, .cc = h.cc, .driver = h.driver, .zn = h.zn, .entries = &.{} };
        self.kt_loaded = true;
        return;
    }
    var entries: []ktune.Entry = self.gpa.alloc(ktune.Entry, f.entries.len) catch {
        self.kt_file = .{ .version = 1, .gpu = h.gpu, .cc = h.cc, .driver = h.driver, .zn = h.zn, .entries = &.{} };
        self.kt_loaded = true;
        return;
    };
    for (f.entries, 0..) |e, i| {
        entries[i] = .{ .kind = self.kt_arena.?.allocator().dupe(u8, e.kind) catch e.kind, .fmt = self.kt_arena.?.allocator().dupe(u8, e.fmt) catch e.fmt, .rows = e.rows, .cols = e.cols, .n = e.n, .choice = e.choice, .ns_per = e.ns_per };
    }
    self.kt_file = .{ .version = 1, .gpu = h.gpu, .cc = h.cc, .driver = h.driver, .zn = h.zn, .entries = entries };
    self.kt_loaded = true;
}

/// Write the cache back (only when a pick changed). Never fatal.
pub fn ktSave(self: *Gpu) void {
    if (self.kt_off or !self.kt_loaded or !self.kt_dirty) return;
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const p = self.ktunePath(&buf) catch return;
    const io = std.Io.Threaded.global_single_threaded.io();
    std.Io.Dir.cwd().createDirPath(io, std.Io.Dir.path.dirname(p).?) catch return;
    if (std.Io.Dir.cwd().createFileAtomic(io, p, .{ .replace = true })) |file0| {
        var file = file0;
        defer file.deinit(io);
        var wb: [8192]u8 = undefined;
        var w = file.file.writer(io, &wb);
        std.json.Stringify.value(self.kt_file, .{ .whitespace = .indent_2 }, &w.interface) catch return;
        w.interface.writeByte('\n') catch return;
        w.interface.flush() catch return;
        file.replace(io) catch return;
    } else |_| {}
}

pub fn ktNote(self: *Gpu, e: ktune.Entry) void {
    const entries = self.kt_file.entries;
    for (entries, 0..) |x, i| if (std.mem.eql(u8, x.kind, e.kind) and std.mem.eql(u8, x.fmt, e.fmt) and x.rows == e.rows and x.cols == e.cols and x.n == e.n) {
        var arr = @as([]ktune.Entry, @constCast(entries));
        arr[i] = e;
        self.kt_dirty = true;
        return;
    };
    const arr = self.gpa.alloc(ktune.Entry, entries.len + 1) catch return;
    @memcpy(arr[0..entries.len], entries);
    if (entries.len > 0) self.gpa.free(entries);
    arr[entries.len] = e;
    self.kt_file.entries = arr;
    self.kt_dirty = true;
}

/// `zn tune` (and tests): enable even under the test tier, fresh budget.
pub fn ktEnable(self: *Gpu) void {
    self.kt_off = false;
    self.kt_deadline = now() + ktune.budget_ms * std.time.ns_per_ms;
    if (!self.kt_loaded) self.ktLoad();
}

/// The cached or freshly tuned RW for a matvec shape at the default T, or null
/// (today's choice). Runs at most once per (fmt, rows, cols) per process.
pub fn ktMvPick(self: *Gpu, w: Hit, enc: Mat.Enc, rows_n: usize, cols_n: usize, x: hal.DevPtr) ?u16 {
    if (self.kt_off or hal.vulkan() or hal.metal or hal.hip) return null;
    const sf: ?spec.Fmt = if (w.q6 or w.q4) null else if (w.q8) (if (w.gl == 6 and !w.fact) .q8q8 else if (w.gl == 5) .q8g else null) else if (enc == .bf16) .bf16 else null;
    const fmt = sf orelse return null;
    const t = spec.default(fmt, rows_n, cols_n);
    if (t == 0) return null;
    const key: ktune.Key = .{ .kind = .mv, .fmt = @tagName(fmt), .rows = @intCast(rows_n), .cols = @intCast(cols_n) };
    if (self.kt_done.contains(key)) return null;
    if (self.kt_loaded) if (ktune.File.find(self.kt_file, key)) |e| {
        self.kt_done.put(self.gpa, key, {}) catch {};
        const rw: u16 = @intCast(@max(1, @min(4, e.choice)));
        return if (std.mem.indexOfScalar(u16, spec.rwChoices(fmt, cols_n, t), rw) != null) rw else null;
    };
    // first use: time the bit-identical RW choices on the real resident weights.
    // x == 0 (launchQ8's caller has no float x): never tune; the cached pick above
    // still applies, and tuning would quantize a null pointer inside ktTuneMv.
    // Inside an open graph segment: defer too; tuning syncs the stream, and a
    // sync during capture invalidates it (900/901), failing the whole step.
    if (x == 0 or self.mode != .direct) return null;
    self.kt_done.put(self.gpa, key, {}) catch return null;
    return self.ktTuneMv(w, fmt, rows_n, cols_n, t, x);
}

/// Times every RW choice for (fmt, rows, cols) at the default T on the resident
/// weights already in VRAM; the winner feeds the spec table's `ask` (and the
/// cache). A variant that errors or mismatches is dropped, never fatal.
pub fn ktTuneMv(self: *Gpu, w: Hit, fmt: spec.Fmt, rows_n: usize, cols_n: usize, t: u16, x: hal.DevPtr) ?u16 {
    if (self.mode != .direct) return null; // tuning syncs: never inside a segment
    if (now() >= self.kt_deadline) return null;
    const rws = spec.rwChoices(fmt, cols_n, t);
    if (rws.len < 2) return null;
    // suspend graph capture before quantX/get so trials never open a capture and sync inside it
    const graphs = self.graphs_on;
    self.graphs_on = false;
    defer self.graphs_on = graphs;
    var arena = std.heap.ArenaAllocator.init(self.gpa);
    defer arena.deinit();
    const aa = arena.allocator();
    // A slot this trial makes for x must not outlive it: mvHit takes the int8 path for any
    // x that has a slot, and the caller's x (the drafter's, say) changes with no quantX.
    const slots_before = self.n_xslots;
    defer if (self.n_xslots == slots_before + 1) {
        const sl = self.xslots[slots_before];
        B.free(sl.xq);
        B.free(sl.xs);
        self.n_xslots = slots_before;
    };
    var st: KtMv = .{ .gpu = self, .fmt = fmt, .w_dev = w.dev, .x = x, .rows = @intCast(rows_n), .cols = @intCast(cols_n), .y = 0, .xq = 0, .xs = 0, .ref = &.{} };
    st.y = self.allocFor(.scratch, rows_n) catch return null; // a trial's: the ledger's scratch
    defer self.freeDev(st.y);
    if (fmt == .q8q8) {
        if (self.xslot(x, cols_n)) |sl| {
            st.xq = sl.xq;
            st.xs = sl.xs;
        } else {
            self.quantX(x, cols_n) catch return null;
            if (self.xslot(x, cols_n)) |sl| {
                st.xq = sl.xq;
                st.xs = sl.xs;
            } else return null;
        }
    }
    st.ref = aa.alloc(f32, rows_n) catch return null;
    // the generic kernel at the default T: the reference every variant must match
    self.ktRunGeneric(w, fmt, rows_n, cols_n, x, &st) catch return null;
    self.get(st.ref, st.y) catch return null;
    var choices: [3]i64 = @splat(1);
    for (rws, 0..) |rw, i| choices[i] = rw;
    const r = ktune.tune(choices[0..rws.len], self.kt_deadline -| now(), ktune.monoNow, &st, KtMv.run, &st, KtMv.vfy, &st);
    if (r.timed == 0 and r.dropped == 0) return null;
    const win: u16 = @intCast(@max(1, @min(4, r.choice)));
    if (std.mem.indexOfScalar(u16, rws, win) == null) return null;
    self.ktNote(.{ .kind = "mv", .fmt = @tagName(fmt), .rows = @intCast(rows_n), .cols = @intCast(cols_n), .choice = win, .ns_per = r.ns_per });
    std.debug.print("zn tune: mv {s} {d}x{d}: RW {d} ({d} ns/run, {d} tried, {d} dropped)\n", .{ @tagName(fmt), rows_n, cols_n, win, r.ns_per, r.timed, r.dropped });
    return win;
}

pub fn ktRunGeneric(self: *Gpu, w: Hit, fmt: spec.Fmt, rows_n: usize, cols_n: usize, x: hal.DevPtr, st: *KtMv) !void {
    var pw = w.dev;
    var py = st.y;
    var rows: u32 = @intCast(rows_n);
    switch (fmt) {
        .q8q8 => {
            var pq = st.xq;
            var ps = st.xs;
            var cols_p: u32 = @intCast(cols_n);
            var p = [_]?*anyopaque{ &pw, &pq, &ps, &py, &rows, &cols_p };
            const f = if (rows_n >= warp_rows_min) (try self.act8Funcs())[1] else (try self.act8Funcs())[2];
            try B.launch(f, if (rows_n >= warp_rows_min) .{ (rows + 7) / 8, 1, 1 } else .{ rows, 1, 1 }, .{ 256, 1, 1 }, 0, self.stream, &p);
        },
        .q8g, .bf16 => {
            var px = x;
            var gl: u32 = w.gl;
            const f = self.funcs(w, .bf16)[if (rows_n >= warp_rows_min) 0 else 1];
            var cols_p: u32 = @intCast(cols_n);
            var p5 = [_]?*anyopaque{ &pw, &px, &py, &rows, &cols_p, &gl };
            const np: usize = if (fmt == .q8g) 6 else 5;
            try B.launch(f, if (rows_n >= warp_rows_min) .{ (rows + 7) / 8, 1, 1 } else .{ rows, 1, 1 }, .{ 256, 1, 1 }, 0, self.stream, p5[0..np]);
        },
        .q6q8, .q4q8 => unreachable,
    }
    try B.syncStream(self.stream);
}

/// The mm_q8q8_tc80 vs ...80s tile for (rows, cols, n): cached, or tuned on the
/// real weights (both tiles are bit-identical; the check runs here too).
pub fn ktGemm80(self: *Gpu, w: Hit, rows_n: usize, cols_n: usize, n: usize, bq: hal.DevPtr, bs: hal.DevPtr) u1 {
    const heuristic: u1 = if (self.mod120 != null) 1 else if (rows_n >= 1024) 0 else 1;
    if (self.kt_off or self.mod80 == null) return heuristic;
    const key: ktune.Key = .{ .kind = .gemm, .fmt = "q8q8", .rows = @intCast(rows_n), .cols = @intCast(cols_n), .n = @intCast(n) };
    if (self.gemm80s.get(key)) |v| return v;
    if (self.kt_done.contains(key)) return heuristic;
    self.kt_done.put(self.gpa, key, {}) catch return heuristic;
    if (self.kt_loaded) if (ktune.File.find(self.kt_file, key)) |e| {
        const v: u1 = @intCast(@as(u8, @intCast(@min(1, @max(0, e.choice)))));
        self.gemm80s.put(self.gpa, key, v) catch {};
        return v;
    };
    const v = self.ktTuneGemm80(heuristic, w, rows_n, cols_n, n, bq, bs);
    self.gemm80s.put(self.gpa, key, v) catch {};
    return v;
}

pub fn ensureGemm80(self: *Gpu) !?[2]hal.Func {
    if (self.k_gemm80) |k| return k;
    if (self.mod120 != null) {
        if (try self.func120("mm_q8q8_tc120")) |f0| if (try self.func120("mm_q8q8_tc120s")) |f1| {
            self.k_gemm80 = .{ f0, f1 };
            self.k_gemm80_smem = .{ 87040, 39168 };
            return self.k_gemm80;
        };
    }
    if (self.mod80 != null) {
        self.k_gemm80 = .{ (try self.func80("mm_q8q8_tc80")).?, (try self.func80("mm_q8q8_tc80s")).? };
        self.k_gemm80_smem = .{ 0, 0 };
        return self.k_gemm80;
    }
    return null;
}

pub fn ktTuneGemm80(self: *Gpu, heuristic: u1, w: Hit, rows_n: usize, cols_n: usize, n: usize, bq: hal.DevPtr, bs: hal.DevPtr) u1 {
    if (self.mode != .direct) return heuristic; // tuning syncs: never inside a segment
    if (now() >= self.kt_deadline) return heuristic;
    const k80 = (self.ensureGemm80() catch return heuristic) orelse return heuristic;
    const graphs = self.graphs_on;
    self.graphs_on = false;
    defer self.graphs_on = graphs;
    var arena = std.heap.ArenaAllocator.init(self.gpa);
    defer arena.deinit();
    const aa = arena.allocator();
    const ylen = n * rows_n;
    var st: KtGemm = .{ .gpu = self, .k = k80, .smem = self.k_gemm80_smem, .pw = w.dev, .pq = bq, .ps = bs, .py = 0, .rows = @intCast(rows_n), .cols = @intCast(cols_n), .nn = @intCast(n), .ref = aa.alloc(f32, ylen) catch return heuristic, .ylen = ylen };
    st.py = self.allocFor(.scratch, ylen) catch return heuristic;
    defer self.freeDev(st.py);
    KtGemm.impl(&st, heuristic) catch return heuristic;
    B.syncStream(self.stream) catch return heuristic;
    self.get(st.ref, st.py) catch return heuristic;
    const r = ktune.tune(&.{ 0, 1 }, self.kt_deadline -| now(), ktune.monoNow, &st, KtGemm.run, &st, KtGemm.vfy, &st);
    const win: u1 = @intCast(@as(u8, @intCast(@min(1, @max(0, r.choice)))));
    self.ktNote(.{ .kind = "gemm", .fmt = "q8q8", .rows = @intCast(rows_n), .cols = @intCast(cols_n), .n = @intCast(n), .choice = win, .ns_per = r.ns_per });
    std.debug.print("zn tune: gemm q8q8 {d}x{d} n={d}: tile {s} ({d} ns/run, {d} tried, {d} dropped)\n", .{ rows_n, cols_n, n, if (win == 0) "tc80" else "tc80s", r.ns_per, r.timed, r.dropped });
    return win;
}

/// `zn tune` (and the GPU test): tune every hot shape for the one descriptor now,
/// on fresh random weights already in VRAM. Returns the picks written.
pub fn ktTuneAll(self: *Gpu, d: *const @import("../../models/qwen4/descr.zig").Desc) !usize {
    // `zn tune` re-times on purpose: the cache is used by normal runs, not here
    self.kt_off = false;
    self.kt_deadline = now() + ktune.budget_ms * std.time.ns_per_ms * 4; // an explicit tune runs its shapes, bounded
    if (!self.kt_loaded) self.ktLoad();
    if (!self.kt_loaded) return error.NoHome; // (no cache file to tune into: HOME unset)
    self.kt_done.clearRetainingCapacity();
    self.spec.model = d;
    const counts_before = self.kt_file.entries.len;
    // matvec shapes: a fresh matrix per shape, the real input already in VRAM
    for (comptime @import("../../models/qwen4/descr.zig").all[0].shapes()) |s| {
        const rows = s.rows;
        const cols = s.cols;
        if (spec.default(.q8q8, rows, cols) == 0) continue;
        if (@as(usize, rows) * cols > (64 << 20)) continue; // (the lm_head: no room to hold it whole)
        const raw = try self.gpa.alloc(u16, @as(usize, rows) * cols);
        defer self.gpa.free(raw);
        var r = std.Random.DefaultPrng.init(@as(u64, rows) * 1000003 + cols);
        const rnd = r.random();
        for (raw) |*v| v.* = @import("../../../model_files/packages/safetensors.zig").f32ToBf16(rnd.floatNorm(f32) * 0.1);
        const m: Mat = .{ .enc = .bf16, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(raw) };
        try self.uploadQ8(m);
        const hit = self.findHit(m) orelse continue;
        const xh = try self.gpa.alloc(f32, cols);
        defer self.gpa.free(xh);
        for (xh) |*v| v.* = rnd.floatNorm(f32);
        const dx = try self.allocFor(.scratch, cols);
        defer self.freeDev(dx);
        try self.put(dx, xh);
        try self.quantX(dx, cols);
        _ = self.ktMvPick(hit, .bf16, rows, cols, dx);
        self.drop(m);
        self.dropSlots();
    }
    // GEMM tile: one prefill-ish shape (n = 64)
    {
        const rows: usize = 4096;
        const cols: usize = 2048;
        const n: usize = 64;
        const raw = try self.gpa.alloc(u16, rows * cols);
        defer self.gpa.free(raw);
        var r = std.Random.DefaultPrng.init(0x6e77);
        const rnd = r.random();
        for (raw) |*v| v.* = @import("../../../model_files/packages/safetensors.zig").f32ToBf16(rnd.floatNorm(f32) * 0.1);
        const m: Mat = .{ .enc = .bf16, .rows = rows, .cols = cols, .data = std.mem.sliceAsBytes(raw) };
        try self.uploadQ8(m);
        const hit = self.findHit(m) orelse return @intCast(self.kt_file.entries.len - counts_before);
        const xh = try self.gpa.alloc(f32, n * cols);
        defer self.gpa.free(xh);
        for (xh) |*v| v.* = rnd.floatNorm(f32);
        const dx = try self.allocFor(.scratch, n * cols);
        defer self.freeDev(dx);
        try self.put(dx, xh);
        try self.quantRows(dx, cols, n, false);
        _ = self.ktGemm80(hit, rows, cols, n, self.bq, self.bs);
        self.drop(m);
    }
    self.ktSave();
    return self.kt_file.entries.len - counts_before;
}

/// Where zn tune keeps this machine's picks.
pub fn tunePath(self: *const Gpu, buf: []u8) ![]u8 {
    const home = @import("../../../config.zig").homeDir();
    const io = std.Io.Threaded.global_single_threaded.io();
    const d = B.info() orelse return error.NoGpu;
    return spec.path(buf, home, @import("../../../config.zig").dataDirName(io, home), d.nameSlice(), self.src);
}

/// A specialized kernel for this shape, null for the generic one (spec.Table.pick).
pub fn specFor(self: *Gpu, fmt: spec.Fmt, rows: usize, cols: usize) !?spec.Pick {
    return self.spec.pick(self.gpa, .{ .fmt = fmt, .rows = @intCast(rows), .cols = @intCast(cols) }, self, func);
}

/// specFor's skinny twin (mms_: n rows of x, the same T and sums).
pub fn specMulti(self: *Gpu, fmt: spec.Fmt, rows: usize, cols: usize) !?spec.Pick {
    return self.spec.pick(self.gpa, .{ .fmt = fmt, .rows = @intCast(rows), .cols = @intCast(cols), .multi = true }, self, func);
}
