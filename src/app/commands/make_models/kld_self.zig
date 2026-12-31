//! One build against itself over one text, where there is no reference to be had (a package on a Mac):
//! ZINC_KLD_SELF=write saves the logits of every 8th position after reading the text as a prompt,
//! =read compares this run's with them. For ways of computing that need not give the same bits.
//! =ref asks which of the two lies nearer the original: --save is then a directory of BF16 reference
//! windows (kld_topk.zig), each read without and with the Neural Engine.
const std = @import("std");
const Model = @import("../../../engine/models/qwen4/model.zig").Model;
const State = @import("../../../engine/models/qwen4/model.zig").State;
const Checkpoint = @import("../../../engine/models/qwen4/model.zig").Checkpoint;
const kld = @import("../../../model_files/quantization/measuring/kld.zig");
const hyper = @import("../../../engine/models/qwen4/hyper.zig");
const prefill = @import("../../../engine/prompt_processing/prefill.zig");
const ane = @import("../../../engine/ane.zig");
const topk = @import("../../../tests/speed/quality/kld_topk.zig");

pub const Mode = enum { write, read, ref };
const every = 8;
const piece = 1024; // (ZINC_PREFILL_CHUNK decides otherwise)

pub fn mode() ?Mode {
    const v = std.c.getenv("ZINC_KLD_SELF") orelse return null;
    return std.meta.stringToEnum(Mode, std.mem.span(v));
}

pub fn run(io: std.Io, gpa: std.mem.Allocator, ckpt: *Checkpoint, m: *const Model, st: *State, ids: []const u32, path: []const u8, how: Mode, out: *std.Io.Writer) !u8 {
    const c = &m.cfg;
    const H = c.hidden_size;
    const H4 = H * c.hc_count;
    const V = m.lm_head.rows;
    if (how == .ref) return nearer(io, gpa, m, st, path, out);
    const streams = try gpa.alloc(f32, ids.len * H4);
    defer gpa.free(streams);
    try prefill.run(m, st, ids, piece, null, streams, null);

    var ref: []const u8 = &.{};
    var file: std.Io.File = undefined;
    var buf: [1 << 16]u8 = undefined;
    var writer: std.Io.File.Writer = undefined;
    const rows = (ids.len - 1) / every;
    switch (how) {
        .ref => unreachable,
        .write => {
            file = try std.Io.Dir.cwd().createFile(io, path, .{});
            writer = file.writer(io, &buf);
        },
        .read => {
            ref = try ckpt.mapFile(io, path);
            if (ref.len != rows * V * @sizeOf(f32)) {
                try out.print("zn kld: '{s}' was written for another text, length or model\n", .{path});
                try out.flush();
                return 1;
            }
        },
    }
    defer if (how == .write) file.close(io);

    var report: kld.Report = .{};
    defer report.deinit(gpa);
    var worst: f64 = -1;
    var worst_at: usize = 0;
    const own = st.streams;
    defer st.streams = own;
    for (0..rows) |i| {
        const t = i * every + every - 1;
        st.streams = streams[t * H4 ..][0..H4];
        hyper.pre(c, st, &m.mixer, st.x[0..H], null);
        const got = m.headLogits(st, null);
        switch (how) {
            .ref => unreachable,
            .write => try writer.interface.writeAll(std.mem.sliceAsBytes(got)),
            .read => {
                const want: []const f32 = @alignCast(std.mem.bytesAsSlice(f32, ref[i * V * 4 ..][0 .. V * 4]));
                const v = try report.addKl(gpa, want, got, ids[t + 1]);
                if (v > worst) {
                    worst = v;
                    worst_at = t;
                }
            },
        }
    }
    if (how == .write) {
        try writer.interface.flush();
        try out.print("zn kld: {d} positions of {d} tokens written\n", .{ rows, ids.len });
    } else {
        try report.print(out);
        try out.print("worst at token {d}\n", .{worst_at});
    }
    try out.flush();
    return 0;
}

const kinds_max = 8;

/// One arm's positions, of one kind or of all.
const Arm = struct {
    kls: std.ArrayList(f64) = .empty,
    same: usize = 0,

    fn mean(a: *const Arm) f64 {
        var s: f64 = 0;
        for (a.kls.items) |v| s += v;
        return s / @as(f64, @floatFromInt(@max(1, a.kls.items.len)));
    }
    fn p99(a: *Arm) f64 {
        if (a.kls.items.len == 0) return 0;
        std.mem.sort(f64, a.kls.items, {}, std.sort.asc(f64));
        return a.kls.items[(a.kls.items.len * 99) / 100];
    }
    fn top(a: *const Arm) f64 {
        return 100.0 * @as(f64, @floatFromInt(a.same)) / @as(f64, @floatFromInt(@max(1, a.kls.items.len)));
    }
};

/// A: the processor. B: the Neural Engine. C: the processor with float activations where B uses the engine.
const arms = 3;
const arm_names = "ABC";

/// The arms over the same windows.
const Pair = struct {
    name: []const u8 = "",
    arm: [arms]Arm = @splat(.{}),
    windows: usize = 0,

    fn print(p: *Pair, out: *std.Io.Writer) !void {
        const a = p.arm[0].mean();
        try out.print("{s}: {d} windows, KL to the original A {d:.5} B {d:.5} C {d:.5}, B-A {d:.5}, C-A {d:.5}; p99 {d:.4} {d:.4} {d:.4}; top token {d:.2} {d:.2} {d:.2} %\n", .{
            p.name,         p.windows,      a,              p.arm[1].mean(), p.arm[2].mean(), p.arm[1].mean() - a, p.arm[2].mean() - a,
            p.arm[0].p99(), p.arm[1].p99(), p.arm[2].p99(), p.arm[0].top(),  p.arm[1].top(),  p.arm[2].top(),
        });
    }
};

/// DOMAIN-NNN.topk in the order of the numbers, so a run cut short still has every kind.
fn byNumber(_: void, a: []const u8, b: []const u8) bool {
    const ta = a[std.mem.lastIndexOfScalar(u8, a, '-').?..];
    const tb = b[std.mem.lastIndexOfScalar(u8, b, '-').?..];
    return switch (std.mem.order(u8, ta, tb)) {
        .lt => true,
        .gt => false,
        .eq => std.mem.lessThan(u8, a, b),
    };
}

fn nearer(io: std.Io, gpa: std.mem.Allocator, m: *const Model, st: *State, dir: []const u8, out: *std.Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const c = &m.cfg;
    const H = c.hidden_size;
    const H4 = H * c.hc_count;
    var d = try std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true });
    defer d.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (try it.next(io)) |e| if (std.mem.endsWith(u8, e.name, ".topk") and std.mem.indexOfScalar(u8, e.name, '-') != null) try names.append(a, try a.dupe(u8, e.name));
    std.mem.sort([]const u8, names.items, {}, byNumber);

    const budget: i96 = if (std.c.getenv("ZINC_KLD_SECONDS")) |v| std.fmt.parseInt(u32, std.mem.span(v), 10) catch 420 else 420;
    const fp = @import("../../../engine/experts/loading/file/xfile.zig").fingerprint(m);
    var kinds: [kinds_max]Pair = @splat(.{});
    var n_kinds: usize = 0;
    var all: Pair = .{ .name = "all" };
    var rest: Pair = .{ .name = "all but tools" };
    const own = st.streams;
    defer st.streams = own;
    defer ane.float_instead = false;
    const start = std.Io.Timestamp.now(io, .awake).nanoseconds;
    var longest: i96 = 0;
    const before = ane.calls;
    for (names.items) |name| {
        const t0 = std.Io.Timestamp.now(io, .awake).nanoseconds;
        if (t0 - start + longest > budget * std.time.ns_per_s) break;
        const ref = try d.readFileAlloc(io, name, a, .limited(1 << 26));
        const h = topk.header(ref) orelse return error.BadRef;
        if (h.vocab != c.vocab_size or h.fingerprint != fp) {
            try out.print("zn kld: {s} is another model's reference (fingerprint {x}, this model {x})\n", .{ name, h.fingerprint, fp });
            try out.flush();
            return 1;
        }
        const n: usize = h.tokens;
        const ids = try a.alloc(u32, n);
        @memcpy(std.mem.sliceAsBytes(ids), ref[@sizeOf(topk.Header)..][0 .. n * 4]);
        const base = @sizeOf(topk.Header) + n * 4;
        const streams = try gpa.alloc(f32, n * H4);
        defer gpa.free(streams);
        const kind = name[0..std.mem.lastIndexOfScalar(u8, name, '-').?];
        const window = name[0 .. name.len - ".topk".len];
        const g = for (kinds[0..n_kinds]) |*p| {
            if (std.mem.eql(u8, p.name, kind)) break p;
        } else blk: {
            if (n_kinds == kinds_max) return error.BadRef;
            kinds[n_kinds].name = try a.dupe(u8, kind);
            n_kinds += 1;
            break :blk &kinds[n_kinds - 1];
        };
        const into: []const *Pair = if (std.mem.eql(u8, kind, "tools")) &.{ g, &all } else &.{ g, &all, &rest };
        var sum: [arms]f64 = @splat(0);
        for (0..arms) |arm| {
            ane.set(arm != 0);
            ane.float_instead = arm == 2;
            st.streams = own;
            st.reset(m);
            try prefill.run(m, st, ids, piece, null, streams, null);
            if (arm != 0 and !ane.on()) {
                try out.print("zn kld: the Neural Engine failed, nothing to compare\n", .{});
                try out.flush();
                return 1;
            }
            for (0..n - 1) |t| {
                st.streams = streams[t * H4 ..][0..H4];
                hyper.pre(c, st, &m.mixer, st.x[0..H], null);
                const got = m.headLogits(st, null);
                const p = topk.position(ref[base + t * topk.recBytes(h.k) ..][0..topk.recBytes(h.k)], h.k, got, ids[t + 1]);
                sum[arm] += p.kl;
                for (into) |pair| {
                    try pair.arm[arm].kls.append(a, p.kl);
                    pair.arm[arm].same += @intFromBool(p.top1);
                }
                // (for the figures over several runs)
                try out.print("kpos {s} {c} {d} {d:.6} {d}\n", .{ window, arm_names[arm], t, p.kl, @intFromBool(p.top1) });
            }
        }
        for (into) |pair| pair.windows += 1;
        const nf: f64 = @floatFromInt(n - 1);
        const took = std.Io.Timestamp.now(io, .awake).nanoseconds - t0;
        longest = @max(longest, took);
        try out.print("{s}: A {d:.5} B {d:.5} C {d:.5} ({d} s)\n", .{ name, sum[0] / nf, sum[1] / nf, sum[2] / nf, @divTrunc(took, std.time.ns_per_s) });
        try out.flush();
    }
    if (all.windows == 0 or ane.calls == before) {
        try out.print("zn kld: no window read, or no call of the Neural Engine\n", .{});
        try out.flush();
        return 1;
    }
    for (kinds[0..n_kinds]) |*p| try p.print(out);
    try all.print(out);
    if (rest.windows > 0) try rest.print(out);
    try out.print("ANE calls {d}\n", .{ane.calls - before});
    try out.flush();
    return 0;
}
