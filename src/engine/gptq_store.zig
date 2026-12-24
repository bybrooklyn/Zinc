//! `zn quant --gptq --measurements DIR`: what GPTQ measured about every expert, one file a layer:
//! the summed Grams of gate_up's and down's inputs (lower triangles), the token counts, the layer
//! average and down's prior samples. They come from the original weights, so any bits, layout or
//! damping starts from them without a walk. Rows are in the rotated basis of the seed in the key.
//! About 2.3 GB a layer at any token count. A file is complete or absent, with a checksum.
//! Beside it x-<key>-<layer>.bin (Rows): every token's unrotated layer input as f16 [n x H], then its
//! experts u8 [n x k], then the checksum; and ids-<key>.bin, the tokens as u32. With the original
//! weights they give what a method needs beyond the sums. About 4 KiB a token a layer.
const std = @import("std");
const libc = @import("../sys/pc.zig").c;
const Model = @import("model.zig").Model;
const StreamH = @import("gptq_layer.zig").StreamH;
const xfile = @import("xfile.zig");
const prec = @import("gpu_prec.zig");
const Collect = @import("state.zig").Collect;

const Head = extern struct { magic: [8]u8 = "ZGPTQH01".*, key: u64, layer: u64, H: u64, I: u64, E: u64, tokens: u64, sample: u64 };

fn tri(n: usize) usize {
    return n * (n + 1) / 2;
}

pub const Store = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    key: u64,

    /// `shape`: the walk's (window, chunk, on the GPU or not), the cap and the rotation seed; the
    /// model, the tokens and the trunk settings are added.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, m: *const Model, ids: []const u32, shape: []const u64) !Store {
        try std.Io.Dir.cwd().createDirPath(io, dir);
        var h = std.hash.Wyhash.init(0x6d656173);
        h.update(std.mem.asBytes(&xfile.fingerprint(m)));
        h.update(std.mem.sliceAsBytes(ids));
        h.update(std.mem.sliceAsBytes(shape));
        for ([_][*:0]const u8{ "ZINC_TRUNK_Q6", "ZINC_TRUNK_Q4", "ZINC_GPU_EXACT" }) |name| {
            h.update(std.mem.span(name));
            if (libc.getenv(name)) |v| h.update(std.mem.span(v));
        }
        h.update(std.mem.asBytes(&prec.tag()));
        h.update(prec.exactList(prec.auto_exact));
        return .{ .gpa = gpa, .io = io, .dir = dir, .key = h.final() };
    }

    fn path(s: *const Store, b: []u8, li: usize, ext: []const u8) ![]const u8 {
        return std.fmt.bufPrint(b, "{s}/h-{x:0>16}-{d}.{s}", .{ s.dir, s.key, li, ext });
    }

    fn rowsPath(s: *const Store, b: []u8, li: usize, ext: []const u8) ![]const u8 {
        return std.fmt.bufPrint(b, "{s}/x-{x:0>16}-{d}.{s}", .{ s.dir, s.key, li, ext });
    }

    pub fn saveIds(s: *const Store, ids: []const u32) !void {
        var b: [std.fs.max_path_bytes]u8 = undefined;
        try std.Io.Dir.cwd().writeFile(s.io, .{ .sub_path = try std.fmt.bufPrint(&b, "{s}/ids-{x:0>16}.bin", .{ s.dir, s.key }), .data = std.mem.sliceAsBytes(ids) });
    }

    pub fn has(s: *const Store, li: usize) bool {
        var b: [std.fs.max_path_bytes]u8 = undefined;
        std.Io.Dir.cwd().access(s.io, s.path(&b, li, "bin") catch return false, .{}) catch return false;
        return true;
    }

    /// Layer li's flushed Grams into its file.
    pub fn save(s: *const Store, li: usize, sh: *const StreamH) !void {
        var b: [std.fs.max_path_bytes]u8 = undefined;
        var fb: [std.fs.max_path_bytes]u8 = undefined;
        const cwd = std.Io.Dir.cwd();
        const tmp = try s.path(&b, li, "tmp");
        errdefer cwd.deleteFile(s.io, tmp) catch {};
        const buf = try s.gpa.alloc(f32, tri(sh.H) + tri(sh.I));
        defer s.gpa.free(buf);
        {
            const f = try cwd.createFile(s.io, tmp, .{ .truncate = true });
            defer f.close(s.io);
            var w: Put = .{ .s = s, .f = f };
            const head: Head = .{ .key = s.key, .layer = li, .H = sh.H, .I = sh.I, .E = sh.E, .tokens = sh.iall_n, .sample = sh.sample.items.len };
            try w.put(std.mem.asBytes(&head));
            try w.put(std.mem.sliceAsBytes(sh.counts));
            pack(sh.iall, sh.H, buf[0..tri(sh.H)]);
            try w.put(std.mem.sliceAsBytes(buf[0..tri(sh.H)]));
            try w.put(std.mem.sliceAsBytes(sh.sample.items));
            for (0..sh.E) |e| {
                pack(sh.hgu[e * sh.H * sh.H ..], sh.H, buf[0..tri(sh.H)]);
                pack(sh.hdn[e * sh.I * sh.I ..], sh.I, buf[tri(sh.H)..]);
                try w.put(std.mem.sliceAsBytes(buf));
            }
            const sum = w.h.final();
            try f.writePositionalAll(s.io, std.mem.asBytes(&sum), w.at);
            try f.sync(s.io);
        }
        try cwd.rename(tmp, cwd, try s.path(&fb, li, "bin"), s.io);
    }

    /// Layer li's file into the cleared sh.
    pub fn load(s: *const Store, li: usize, sh: *StreamH) !void {
        var b: [std.fs.max_path_bytes]u8 = undefined;
        const f = try std.Io.Dir.cwd().openFile(s.io, try s.path(&b, li, "bin"), .{});
        defer f.close(s.io);
        const buf = try s.gpa.alloc(f32, tri(sh.H) + tri(sh.I));
        defer s.gpa.free(buf);
        var r: Get = .{ .s = s, .f = f };
        var head: Head = undefined;
        try r.get(std.mem.asBytes(&head));
        const want: Head = .{ .key = s.key, .layer = li, .H = sh.H, .I = sh.I, .E = sh.E, .tokens = head.tokens, .sample = head.sample };
        if (!std.mem.eql(u8, std.mem.asBytes(&head), std.mem.asBytes(&want)) or head.sample > 1 << 32) return error.BadMeasurements;
        try r.get(std.mem.sliceAsBytes(sh.counts));
        try r.get(std.mem.sliceAsBytes(buf[0..tri(sh.H)]));
        unpack(buf[0..tri(sh.H)], sh.H, sh.iall);
        sh.iall_n = head.tokens;
        try sh.sample.resize(s.gpa, head.sample);
        try r.get(std.mem.sliceAsBytes(sh.sample.items));
        for (0..sh.E) |e| {
            try r.get(std.mem.sliceAsBytes(buf));
            unpack(buf[0..tri(sh.H)], sh.H, sh.hgu[e * sh.H * sh.H ..]);
            unpack(buf[tri(sh.H)..], sh.I, sh.hdn[e * sh.I * sh.I ..]);
        }
        var sum: u64 = 0;
        if (try f.readPositionalAll(s.io, std.mem.asBytes(&sum), r.at) != 8 or sum != r.h.final()) return error.BadMeasurements;
    }
};

/// Records a layer's raw rows while the walk's calls go on to `inner`.
pub const Rows = struct {
    w: Put,
    inner: Collect,
    H: usize,
    k: usize,
    /// First token of the current chunk, and the end of the rows so far.
    base: usize = 0,
    n: usize = 0,
    half: std.ArrayList(f16) = .empty,
    routes: std.ArrayList(u8) = .empty,
    err: ?anyerror = null,

    pub fn init(s: *const Store, li: usize, m: *const Model, inner: Collect) !Rows {
        var b: [std.fs.max_path_bytes]u8 = undefined;
        const f = try std.Io.Dir.cwd().createFile(s.io, try s.rowsPath(&b, li, "tmp"), .{ .truncate = true });
        return .{ .w = .{ .s = s, .f = f }, .inner = inner, .H = m.cfg.hidden_size, .k = m.cfg.top_k };
    }

    pub fn deinit(r: *Rows) void {
        r.half.deinit(r.w.s.gpa);
        r.routes.deinit(r.w.s.gpa);
        r.w.f.close(r.w.s.io);
    }

    pub fn hook(r: *Rows) Collect {
        return .{ .ctx = r, .tokens = tokens, .expert = expert };
    }

    fn tokens(ctx: *anyopaque, x: []const f32) void {
        const r: *Rows = @ptrCast(@alignCast(ctx));
        r.add(x) catch |e| {
            r.err = e;
        };
        r.inner.tokens(r.inner.ctx, x);
    }

    fn add(r: *Rows, x: []const f32) !void {
        const gpa = r.w.s.gpa;
        try r.half.resize(gpa, x.len);
        for (x, r.half.items) |v, *o| {
            if (!(@abs(v) <= 65504)) return error.InputOutOfRange;
            o.* = @floatCast(v);
        }
        r.base = r.n;
        r.n += x.len / r.H;
        try r.routes.resize(gpa, r.n * r.k);
        try r.w.put(std.mem.sliceAsBytes(r.half.items));
    }

    fn expert(ctx: *anyopaque, e: usize, slots: []const u32, xs: []const f32, act: []const f32) void {
        const r: *Rows = @ptrCast(@alignCast(ctx));
        if (r.err == null) for (slots) |s| {
            r.routes.items[r.base * r.k + s] = @intCast(e);
        };
        r.inner.expert(r.inner.ctx, e, slots, xs, act);
    }

    /// The file complete under its name: call before the layer's `save`, whose file marks the layer done.
    pub fn finish(r: *Rows, li: usize) !void {
        if (r.err) |e| return e;
        const s = r.w.s;
        try r.w.put(r.routes.items);
        const sum = r.w.h.final();
        try r.w.f.writePositionalAll(s.io, std.mem.asBytes(&sum), r.w.at);
        try r.w.f.sync(s.io);
        var b: [std.fs.max_path_bytes]u8 = undefined;
        var fb: [std.fs.max_path_bytes]u8 = undefined;
        const cwd = std.Io.Dir.cwd();
        try cwd.rename(try s.rowsPath(&b, li, "tmp"), cwd, try s.rowsPath(&fb, li, "bin"), s.io);
    }
};

const Put = struct {
    s: *const Store,
    f: std.Io.File,
    at: u64 = 0,
    h: std.hash.Wyhash = .init(1),
    fn put(w: *Put, x: []const u8) !void {
        w.h.update(x);
        try w.f.writePositionalAll(w.s.io, x, w.at);
        w.at += x.len;
    }
};

const Get = struct {
    s: *const Store,
    f: std.Io.File,
    at: u64 = 0,
    h: std.hash.Wyhash = .init(1),
    fn get(r: *Get, x: []u8) !void {
        if (try r.f.readPositionalAll(r.s.io, x, r.at) != x.len) return error.BadMeasurements;
        r.h.update(x);
        r.at += x.len;
    }
};

fn pack(h: []const f32, d: usize, out: []f32) void {
    var at: usize = 0;
    for (0..d) |i| {
        @memcpy(out[at..][0 .. i + 1], h[i * d ..][0 .. i + 1]);
        at += i + 1;
    }
}

fn unpack(x: []const f32, d: usize, h: []f32) void {
    var at: usize = 0;
    for (0..d) |i| {
        @memcpy(h[i * d ..][0 .. i + 1], x[at..][0 .. i + 1]);
        at += i + 1;
    }
}

extern "c" fn zinc_tcq4_unpack(tile: [*]const u8, r: usize, out: [*]u8) void;

/// A packed 4-bit trellis file's layer li, read by the format's own definition: its relative output
/// error on these Grams, gate_up and down. It must equal what the quantizer reported for the layer.
pub fn check(s: *const Store, file: []const u8, m: *const Model, li: usize, sh: *const StreamH, r: ?@import("rot.zig").Rot) ![2]f64 {
    const E = sh.E;
    const f = try std.Io.Dir.cwd().openFile(s.io, file, .{});
    defer f.close(s.io);
    const P = [2]usize{ 2 * sh.I * sh.H / 2, sh.H * sh.I / 2 };
    const Q = [2]usize{ 2 * sh.I * sh.H / 64, sh.H * sh.I / 64 };
    var tot: [2][2]f64 = @splat(.{ 0, 0 });
    var base: u64 = 4096 + li * E * (P[0] + Q[0] + P[1] + Q[1]);
    for (0..2) |k| {
        const rows = if (k == 0) 2 * sh.I else sh.H;
        const d = if (k == 0) sh.H else sh.I;
        const tiles = try s.gpa.alloc(u8, P[k]);
        defer s.gpa.free(tiles);
        const sc = try s.gpa.alloc(f16, Q[k] / 2);
        defer s.gpa.free(sc);
        const w = try s.gpa.alloc(f32, 2 * rows * d);
        defer s.gpa.free(w);
        const sym = try s.gpa.alloc(f32, d * d);
        defer s.gpa.free(sym);
        const buf = try s.gpa.alloc(f32, 64 * d);
        defer s.gpa.free(buf);
        const moe = &m.layers[li].moe;
        for (0..E) |e| {
            if (try f.readPositionalAll(s.io, tiles, base + e * P[k]) != tiles.len) return error.BadFile;
            if (try f.readPositionalAll(s.io, std.mem.sliceAsBytes(sc), base + E * P[k] + e * Q[k]) != Q[k]) return error.BadFile;
            const mat = if (k == 0) moe.gate_up.rowsView(e * rows, rows) else moe.down.rowsView(e * rows, rows);
            for (0..rows) |i| mat.row(i, w[i * d ..][0..d]);
            if (r) |x| @import("rot.zig").rotateRows(if (k == 0) x.gu else x.dn, w[0 .. rows * d]);
            for (0..rows) |i| for (0..d / 128) |g| {
                const t = i / 8 * (d / 128) + g;
                var q: [128]u8 = undefined;
                zinc_tcq4_unpack(tiles.ptr + t * 512, i % 8, &q);
                const step: f32 = sc[t * 8 + i % 8];
                for (q, 0..) |v, j| w[rows * d + i * d + g * 128 + j] = w[i * d + g * 128 + j] - step * (@as(f32, @floatFromInt(v)) - 128);
            };
            const x = @import("gptq.zig").outErrH(rows, d, w[0 .. rows * d], w[rows * d ..], (if (k == 0) sh.hgu else sh.hdn)[e * d * d ..][0 .. d * d], sym, buf);
            tot[k][0] += x[0];
            tot[k][1] += x[1];
        }
        base += E * (P[k] + Q[k]);
    }
    return .{ tot[0][1] / tot[0][0], tot[1][1] / tot[1][0] };
}
