//! The same tokens fed to the card in the ways serve may take (prompt chunks, the experts' CPU
//! share, rounds of n rows, steps), and what of the state and the logits differs after. Fed the same
//! way they are the same bits; repeat_test.zig (tiny model) and `zn bench step repeat` (the real
//! shapes) show which ways are not.
const std = @import("std");
const Gpu = @import("../../hardware/gpu.zig").Gpu;
const model_zig = @import("../../models/qwen4/model.zig");
const Model = model_zig.Model;
const State = model_zig.State;
const devstep = @import("devstep.zig");
const verify_dev = @import("../../speculative_decoding/checking/verify_dev.zig");
const xpf = @import("../../prompt_processing/experts/xpf.zig");
const xround = @import("../../experts/choosing/xround.zig");
const Pool = @import("../../hardware/cpu/pool.zig").Pool;

pub const Way = struct {
    name: []const u8 = "",
    chunk: usize = 4096, // the prompt's; 1: a step a token
    x: ?xpf.Opts = null, // the prompt's experts (null: as the environment says)
    rounds: []const [2]usize = &.{}, // rows, kept; over and over; {0, 1}: a step; none: steps
    n: usize = 0, // tokens after the prompt
    tree: bool = false, // each round beside a second branch of other tokens, not kept (rows <= 8)
    attn: bool = true, // attention on the card
    cache: bool = true,
    route: bool = true, // rounds route on the card
};

/// The state by part (host rows, the card's recurrent states), after everything.
pub const Parts = struct {
    a: std.mem.Allocator,
    list: std.ArrayList(Part) = .empty,

    pub const Part = struct { layer: usize, what: enum { ngrams, gdn_conv, gdn_state, keys, values, groups, streams }, b: []u8 };

    pub fn deinit(p: *Parts) void {
        for (p.list.items) |x| p.a.free(x.b);
        p.list.deinit(p.a);
    }

    fn add(p: *Parts, layer: usize, what: @FieldType(Part, "what"), b: []const u8) !void {
        const copy = try p.a.dupe(u8, b);
        errdefer p.a.free(copy);
        try p.list.append(p.a, .{ .layer = layer, .what = what, .b = copy });
    }

    fn take(p: *Parts, st: *State, d: *devstep.Dev) !void {
        try d.plePull(st);
        for (st.layers, d.gdn, 0..) |*ls, g, li| {
            if (ls.ple) |*x| try p.add(li, .ngrams, std.mem.sliceAsBytes(x.ring));
            if (g) |x| {
                const n = ls.gdn.?.s.len;
                const buf = try p.a.alloc(f32, n + ls.gdn.?.hist.len);
                defer p.a.free(buf);
                try d.gpu.get(buf[0..n], x.s);
                try d.gpu.get(buf[n..], x.hist);
                try p.add(li, .gdn_conv, std.mem.sliceAsBytes(buf[n..]));
                try p.add(li, .gdn_state, std.mem.sliceAsBytes(buf[0..n]));
            }
            if (ls.attn) |*x| for ([_]*const @TypeOf(x.k){ &x.k, &x.v, &x.groups }, [_]@FieldType(Part, "what"){ .keys, .values, .groups }) |rows, what| {
                var all: std.ArrayList(u8) = .empty;
                defer all.deinit(p.a);
                for (0..rows.len) |t| try all.appendSlice(p.a, rows.row(t));
                try p.add(li, what, all.items);
            };
        }
    }

    /// The parts that differ, in layer order: "layer 2 keys 14/4096", bytes.
    pub fn diff(p: *const Parts, q: *const Parts, out: *std.Io.Writer) !void {
        var none = true;
        for (p.list.items, q.list.items) |x, y| {
            if (x.b.len != y.b.len) {
                try out.print(" [layer {d} {t}: {d} against {d} bytes]", .{ x.layer, x.what, x.b.len, y.b.len });
                none = false;
                continue;
            }
            var n: usize = 0;
            var first: usize = 0;
            for (x.b, y.b, 0..) |s, t, i| if (s != t) {
                if (n == 0) first = i;
                n += 1;
            };
            if (n == 0) continue;
            none = false;
            try out.print(" [layer {d} {t} {d}/{d} from {d}]", .{ x.layer, x.what, n, x.b.len, first });
        }
        if (none) try out.writeAll(" the same state");
    }
};

/// toks[0..np] as the prompt, w.n more after it: their logits into `out` ([n][V]), the state into `parts`.
pub fn feed(gpa: std.mem.Allocator, m: *const Model, gpu: *Gpu, pool: ?*Pool, toks: []const u32, np: usize, w: Way, out: ?[]f32, parts: ?*Parts) !void {
    const V = m.cfg.vocab_size;
    const saved = .{ devstep.gpu_attn, xround.on, xpf.Opts.override, @import("../../prompt_processing/prefill_dev.zig").pin };
    defer devstep.gpu_attn, xround.on, xpf.Opts.override, @import("../../prompt_processing/prefill_dev.zig").pin = saved;
    devstep.gpu_attn = w.attn;
    xround.on = w.route;
    if (w.x) |o| xpf.Opts.override = o;
    @import("../../prompt_processing/prefill_dev.zig").pin = w.chunk;
    const d = try devstep.Dev.init(gpa, gpu, m);
    defer d.deinit();
    if (!w.cache) if (d.xc) |x| {
        x.deinit();
        d.xc = null;
    };
    var st = try State.init(gpa, m);
    defer st.deinit();
    st.pool = pool;
    st.gpu = gpu;
    st.trunk = d;
    st.prefill_chunk = w.chunk;
    if (w.chunk == 1) {
        try d.push(&st);
        st.dev = d;
        for (toks[0..np]) |t| _ = try m.step(&st, t, false);
    } else {
        _ = try m.prefill(&st, toks[0..np], false, null);
        try d.push(&st);
        st.dev = d;
    }
    const lg = try gpa.alloc(f32, 16 * V);
    defer gpa.free(lg);
    var at: usize = 0;
    var r: usize = 0;
    while (at < w.n) : (r += 1) {
        var rows, var kept = if (w.rounds.len == 0) .{ @as(usize, 0), @as(usize, 1) } else w.rounds[r % w.rounds.len];
        if (rows > 16 and d.ad == null) rows, kept = .{ 0, 1 }; // (a step makes the mirror a long round asks for)
        kept = @min(kept, w.n - at); // (the same length whatever the rounds)
        const t = toks[np + at ..];
        if (rows == 0) {
            const y = (try m.step(&st, t[0], true)).?;
            if (out) |o| @memcpy(o[at * V ..][0..V], y);
        } else {
            if (rows > 16) { // as over copied text (decode.walkLong)
                if (verify_dev.longRows(m, &st, d, rows) < rows) return error.RoundTooLong;
                try verify_dev.runLong(m, &st, d, t[0..rows]);
            } else if (w.tree) {
                var both: [16]u32 = undefined;
                @memcpy(both[0..rows], t[0..rows]);
                for (both[rows..][0..rows], 0..) |*x, i| x.* = if (i == 0) t[0] else @intCast((t[i] + 7) % V);
                try verify_dev.run(m, &st, d, both[0 .. 2 * rows], &.{ rows, rows }, lg[0 .. 2 * rows * V], null);
            } else try verify_dev.run(m, &st, d, t[0..rows], &.{rows}, lg[0 .. rows * V], null);
            var i: usize = 0;
            while (i < kept) : (i += 16) {
                const k = @min(16, kept - i);
                if (rows > 16) try verify_dev.head(m, d, i, k, lg[0 .. k * V]);
                if (out) |o| for (0..k) |q| @memcpy(o[(at + i + q) * V ..][0..V], lg[q * V ..][0..V]);
            }
            try verify_dev.keep(m, &st, d, 0, t[0..rows], kept);
        }
        at += kept;
    }
    if (parts) |p| try p.take(&st, d);
    if (gpu.failed) return error.GpuFailed;
}

/// Two sets of rows of logits: "same bits", or how many floats differ, from which row, how far.
pub fn logits(a_: []const f32, b_: []const f32, V: usize, out: *std.Io.Writer) !void {
    var first: ?usize = null;
    var n: usize = 0;
    var worst: f64 = 0;
    var top: usize = 0;
    for (0..a_.len / V) |i| {
        const a = a_[i * V ..][0..V];
        const b = b_[i * V ..][0..V];
        for (a, b) |p, q| if (@as(u32, @bitCast(p)) != @as(u32, @bitCast(q))) {
            n += 1;
            if (first == null) first = i;
            worst = @max(worst, @abs(p - q) / (1 + @abs(p)));
        };
        top += @intFromBool(std.mem.findMax(f32, a) != std.mem.findMax(f32, b));
    }
    if (first) |f| try out.print("{d:.1}% of the floats differ, from row {d}, by {e:.1} at most; {d} other top tokens", .{ 100 * @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(a_.len)), f, worst, top }) else try out.writeAll("the same bits");
}
