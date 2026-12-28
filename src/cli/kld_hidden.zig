//! Exact KL over the whole vocabulary without the reference's logits on disk:
//! `--texts DIR --save-hidden OUT` keeps the hidden numbers that go into lm_head for every
//! scored position (4 bytes x hidden size, not x vocabulary) and one copy of the BF16
//! lm_head; `--ref-hidden OUT` multiplies the two again and compares.
//! DIR/NAME.from (optional): the index of the first token that is scored as a target (the
//! first answer token; all before it is context). Without it every position is scored.
//! The texts go through the model a layer at a time (walk.zig), each a sequence of its own.
//! OUT/NAME-000.hid: Header, the text's token ids, then [hidden]f32 for each position
//! t = first .. tokens - 2 (the numbers read after token t, which predict token t + 1).
const std = @import("std");
const debug_env = @import("debug_env");
const engine = @import("../engine/model.zig");
const mat = @import("../engine/mat.zig");
const matmat = @import("../engine/matmat.zig");
const bpe = @import("../tok/bpe.zig");
const prefill = @import("../engine/prefill.zig");
const Walk = @import("../engine/walk.zig").Walk;
const ngram = @import("../eval/ngram.zig");
const kld = @import("kld.zig");
const calib = @import("setup_steps.zig").calib_text;
const shutdown = @import("../sys/shutdown.zig");
const Pool = @import("../engine/pool.zig").Pool;

const Sha = std.crypto.hash.sha2.Sha256;
/// Bits of the reference's trunk, experts, PLE rows and KV cache: BF16, or it is not one.
const bf16_all = [4]u8{ 16, 16, 16, 16 };
const lm_name = "lm_head.bin";

pub const Header = extern struct {
    magic: [4]u8 = "Q4ZH".*,
    version: u32 = 1,
    fingerprint: u64,
    lm_hash: u64,
    hidden: u32,
    vocab: u32,
    tokens: u32, // in this window
    first: u32, // the first scored position
    precision: [4]u8 = bf16_all,
    reserved: u32 = 0,
    text_sha: [32]u8, // of the whole text file
    body_hash: u64, // of everything after the header

    fn rows(h: Header) usize {
        return h.tokens - 1 - h.first;
    }
    fn bytes(h: Header) usize {
        return @sizeOf(Header) + @as(usize, h.tokens) * 4 + h.rows() * @as(usize, h.hidden) * 4;
    }
};

pub const LmHeader = extern struct {
    magic: [4]u8 = "Q4ZW".*,
    version: u32 = 1,
    rows: u32,
    cols: u32,
    fingerprint: u64,
    hash: u64,
};

fn hashOf(b: []const u8) u64 {
    return std.hash.Wyhash.hash(0, b);
}

pub const Window = struct { h: Header, ids: []align(1) const u32, rows: []align(1) const f32 };

/// A whole, undamaged .hid file, or error.BadRef.
pub fn parse(file: []const u8) error{BadRef}!Window {
    if (file.len < @sizeOf(Header)) return error.BadRef;
    const h = std.mem.bytesToValue(Header, file[0..@sizeOf(Header)]);
    if (!std.mem.eql(u8, &h.magic, "Q4ZH") or h.version != 1 or !std.mem.eql(u8, &h.precision, &bf16_all)) return error.BadRef;
    if (h.tokens < 2 or h.first >= h.tokens - 1 or h.hidden == 0 or h.hidden > 1 << 16 or h.tokens > 1 << 24) return error.BadRef;
    if (file.len != h.bytes() or hashOf(file[@sizeOf(Header)..]) != h.body_hash) return error.BadRef;
    const at = @sizeOf(Header) + @as(usize, h.tokens) * 4;
    const ids = std.mem.bytesAsSlice(u32, file[@sizeOf(Header)..at]);
    for (ids) |id| if (id >= h.vocab) return error.BadRef;
    return .{ .h = h, .ids = ids, .rows = std.mem.bytesAsSlice(f32, file[at..]) };
}

/// Write `parts` to `path` through `path`.new: a stop leaves no half file under the name.
fn writeWhole(io: std.Io, a: std.mem.Allocator, path: []const u8, parts: []const []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const tmp = try std.fmt.allocPrint(a, "{s}.new", .{path});
    const f = try cwd.createFile(io, tmp, .{ .truncate = true });
    var open = true;
    errdefer {
        if (open) f.close(io);
        cwd.deleteFile(io, tmp) catch {};
    }
    var buf: [1 << 16]u8 = undefined;
    var fw: std.Io.File.Writer = .init(f, io, &buf);
    for (parts) |p| try fw.interface.writeAll(p);
    try fw.interface.flush();
    try f.sync(io);
    f.close(io);
    open = false;
    try cwd.rename(tmp, cwd, path, io);
}

fn reset(model: *const engine.Model, st: *engine.State) !void {
    st.reset(model);
    if (st.dev) |d| try d.push(st);
}

fn sorted(io: std.Io, a: std.mem.Allocator, dir: []const u8, ext: []const u8) ![]const []const u8 {
    var d = try std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true });
    defer d.close(io);
    var l: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (try it.next(io)) |e| if (std.mem.endsWith(u8, e.name, ext)) try l.append(a, try a.dupe(u8, e.name));
    std.mem.sort([]const u8, l.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    return l.items;
}

fn stop(out: *std.Io.Writer, comptime fmt: []const u8, args: anytype) !u8 {
    try out.print("zn kld: " ++ fmt ++ "\n", args);
    try out.flush();
    return 4;
}

/// Tokens of a text that go through a layer at once.
const chunk_tokens = 2048;

/// A text still to be run.
const Todo = struct { path: []const u8, dom: []const u8, ids: []const u32, h: Header };

/// Why this is not the BF16 reference, or null; prints what runs in which precision.
fn notBf16(model: *const engine.Model, st: *const engine.State, out: *std.Io.Writer) !?[]const u8 {
    var mats: std.ArrayList(mat.Mat) = .empty;
    defer mats.deinit(st.allocator);
    try mats.appendSlice(st.allocator, &.{ model.embed, model.lm_head, model.mixer.down, model.mixer.up });
    for (model.layers) |*l| {
        for ([_]*const @import("../engine/hyper.zig").Hyper{ &l.attn_hc, &l.mlp_hc }) |h| try mats.appendSlice(st.allocator, &.{ h.down, h.up, h.inject.? });
        if (l.gdn) |g| try mats.appendSlice(st.allocator, &.{ g.qkv, g.z, g.a, g.b, g.out });
        if (l.attn) |x| try mats.appendSlice(st.allocator, &.{ x.q, x.k, x.v, x.o, x.idx });
        if (l.ple) |p| try mats.appendSlice(st.allocator, &.{ p.key, p.value });
        try mats.appendSlice(st.allocator, &.{ l.moe.router, l.moe.sh_gate, l.moe.sh_up, l.moe.sh_down, l.moe.sh_scale, l.moe.gate_up, l.moe.down });
    }
    var on_card: usize = 0;
    for (mats.items) |m| {
        if (m.enc != .bf16) return "a matrix is not stored as BF16";
        if (st.gpu) |g| {
            if (g.find(m) == null) continue;
            if (g.quantized(m)) return "a matrix on the card is quantized (ZINC_GPU_WEIGHTS, ZINC_TRUNK_*)";
            on_card += 1;
        }
    }
    if (model.qch != null) return "a correction head is attached";
    if (st.kv_codec != .bf16) return "the K/V cache is not BF16";
    if (engine.moe_mod.routeBiasEps() != 0) return "ZINC_ROUTE_BIAS is set";
    try out.print("zn kld: layer by layer: {d} trunk matrices BF16 on the card, none quantized; experts BF16 on the {s}; PLE rows BF16; K/V BF16; sums in f32\n", .{ on_card, if (st.gpu != null) "card" else "processor" });
    try out.flush();
    return null;
}

/// Every text through one layer, then the next (walk.zig), so that the BF16 experts are
/// read once for all of them; then the last mix, and one file a text.
fn walkTexts(io: std.Io, a: std.mem.Allocator, model: *const engine.Model, st: *engine.State, dev: ?*engine.devstep.Dev, todo: []const Todo, out: *std.Io.Writer) !u8 {
    const c = &model.cfg;
    const H = c.hidden_size;
    var ids: std.ArrayList(u32) = .empty;
    const bounds = try a.alloc(usize, todo.len);
    var window: usize = 0;
    for (todo, bounds) |t, *b| {
        try ids.appendSlice(a, t.ids);
        b.* = ids.items.len;
        window = @max(window, t.ids.len);
    }
    const old = .{ st.dev, st.bf16_experts };
    st.dev = null; // the walk takes the device by itself
    st.bf16_experts = true;
    st.card_experts = st.gpu != null;
    defer {
        st.dev = old[0];
        st.bf16_experts = old[1];
        st.card_experts = false;
    }
    if (try notBf16(model, st, out)) |why| return stop(out, "not a reference: {s}", .{why});
    var walk = try Walk.init(st.allocator, model, st, ids.items, window, chunk_tokens);
    defer walk.deinit();
    walk.bounds = bounds;
    walk.dev = dev;
    const t0 = std.Io.Timestamp.now(io, .awake);
    for (model.layers, 0..) |*l, li| {
        try shutdown.check();
        const experts = [_]mat.Mat{ l.moe.gate_up, l.moe.down };
        if (st.gpu) |g| {
            // (not through the trunk cache, which would keep every layer's experts on disk)
            const cache = g.cache;
            g.cache = null;
            defer g.cache = cache;
            for (experts) |m| {
                m.willNeed();
                try g.upload(m);
                if (g.quantized(m)) return stop(out, "not a reference: experts were quantized on upload", .{});
            }
        }
        defer if (st.gpu) |g| for (experts) |m| {
            g.drop(m);
            m.dontNeed();
        };
        try walk.layer(li);
        if (st.gpu) |g| if (g.failed) return stop(out, "a card call failed", .{});
        const s = @as(f64, @floatFromInt(t0.durationTo(.now(io, .awake)).nanoseconds)) / 1e9;
        try out.print("\rlayer {d}/{d}, {d:.0} s   ", .{ li + 1, model.layers.len, s });
        try out.flush();
    }
    try out.writeByte('\n');
    var at: usize = 0;
    for (todo) |t| {
        var h = t.h;
        const rows = try st.allocator.alloc(f32, h.rows() * H);
        defer st.allocator.free(rows);
        var p: usize = 0;
        while (p < t.ids.len) {
            const k = @min(walk.per, t.ids.len - p);
            try walk.loadStreams(k, at + p);
            prefill.pre(c, st, &model.mixer, &walk.ch, k, false);
            for (0..k) |i| {
                const pos = p + i;
                if (pos < h.first or pos >= t.ids.len - 1) continue;
                @memcpy(rows[(pos - h.first) * H ..][0..H], walk.ch.xs[i * H ..][0..H]);
            }
            p += k;
        }
        at += t.ids.len;
        for (rows) |v| if (!std.math.isFinite(v)) return stop(out, "{s}: a position gave no finite hidden numbers", .{t.dom});
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(std.mem.sliceAsBytes(t.ids));
        hasher.update(std.mem.sliceAsBytes(rows));
        h.body_hash = hasher.final();
        try writeWhole(io, a, t.path, &.{ std.mem.asBytes(&h), std.mem.sliceAsBytes(t.ids), std.mem.sliceAsBytes(rows) });
        try out.print("{s}: {d} tokens, {d} scored\n", .{ t.dom, t.ids.len, h.rows() });
    }
    try out.flush();
    return 0;
}

pub fn save(io: std.Io, a: std.mem.Allocator, model: *const engine.Model, st: *engine.State, dev: ?*engine.devstep.Dev, tok: *const bpe.Tokenizer, in_dir: []const u8, out_dir: []const u8, fp: u64, tokens: usize, out: *std.Io.Writer) !u8 {
    const cwd = std.Io.Dir.cwd();
    const lm = model.lm_head;
    if (lm.enc != .bf16) return stop(out, "the reference needs a BF16 lm_head", .{});
    try cwd.createDirPath(io, out_dir);
    const lm_h: LmHeader = .{ .rows = @intCast(lm.rows), .cols = @intCast(lm.cols), .fingerprint = fp, .hash = hashOf(lm.data) };
    const lm_path = try std.fs.path.join(a, &.{ out_dir, lm_name });
    if (cwd.statFile(io, lm_path, .{})) |s| {
        const f = try cwd.openFile(io, lm_path, .{});
        defer f.close(io);
        var head: LmHeader = undefined;
        if (s.size != @sizeOf(LmHeader) + lm.data.len or try f.readPositionalAll(io, std.mem.asBytes(&head), 0) != @sizeOf(LmHeader) or !std.meta.eql(head, lm_h))
            return stop(out, "{s} is of another model", .{lm_path});
    } else |_| try writeWhole(io, a, lm_path, &.{ std.mem.asBytes(&lm_h), lm.data });

    var set = try ngram.Set.init(a, calib);
    defer set.deinit(a);
    const names = try sorted(io, a, in_dir, ".txt");
    if (names.len == 0) return stop(out, "no *.txt in {s}", .{in_dir});
    var todo: std.ArrayList(Todo) = .empty;
    var positions: usize = 0;
    for (names) |name| {
        const dom = name[0 .. name.len - 4];
        const text = try cwd.readFileAlloc(io, try std.fs.path.join(a, &.{ in_dir, name }), a, .limited(64 << 20));
        const hits = set.count(text);
        if (hits > 0) return stop(out, "{s} shares {d} 13-grams with the built-in calibration text: not a held-out text", .{ name, hits });
        const all = try tok.encode(a, text);
        const n = @min(all.len, tokens);
        if (n < 2) return stop(out, "{s}: under 2 tokens", .{name});
        var from: usize = 1;
        const from_path = try std.fmt.allocPrint(a, "{s}/{s}.from", .{ in_dir, dom });
        if (cwd.readFileAlloc(io, from_path, a, .limited(64))) |s| {
            from = std.fmt.parseInt(usize, std.mem.trim(u8, s, " \n"), 10) catch 0;
            if (from == 0 or from >= n) return stop(out, "{s}: not a token index inside the text ({d} tokens)", .{ from_path, n });
        } else |e| if (e != error.FileNotFound) return e;
        var sha: [32]u8 = undefined;
        Sha.hash(text, &sha, .{});
        const ids = all[0..n];
        var h: Header = .{ .fingerprint = fp, .lm_hash = lm_h.hash, .hidden = @intCast(model.cfg.hidden_size), .vocab = @intCast(model.cfg.vocab_size), .tokens = @intCast(n), .first = @intCast(from - 1), .text_sha = sha, .body_hash = 0 };
        positions += h.rows();
        const path = try std.fmt.allocPrint(a, "{s}/{s}-000.hid", .{ out_dir, dom });
        if (cwd.readFileAlloc(io, path, st.allocator, .limited(1 << 30))) |old| {
            defer st.allocator.free(old);
            const got = parse(old) catch return stop(out, "{s} is damaged: delete it", .{path});
            h.body_hash = got.h.body_hash;
            if (!std.meta.eql(h, got.h) or !std.mem.eql(u8, std.mem.sliceAsBytes(got.ids), std.mem.sliceAsBytes(ids)))
                return stop(out, "{s} is of another text, model or setting", .{path});
        } else |e| {
            if (e != error.FileNotFound) return e;
            try todo.append(a, .{ .path = path, .dom = dom, .ids = ids, .h = h });
        }
    }
    if (todo.items.len > 0) {
        const rc = try walkTexts(io, a, model, st, dev, todo.items, out);
        if (rc != 0) return rc;
    }
    try out.print("saved {s}: {d} texts, {d} scored positions\n", .{ out_dir, names.len, positions });
    try out.flush();
    return 0;
}

/// One text's sums: what the intervals draw from, and what --json keeps for a paired run.
pub const Text = struct {
    name: []const u8,
    sha: []const u8 = "", // of the text file, hex
    positions: usize = 0,
    kl_sum: f64 = 0,
    top1: usize = 0,
};

/// "chat-07" is of subject "chat"; a name with no number at its end is its own.
pub fn subjectOf(name: []const u8) []const u8 {
    const dash = std.mem.lastIndexOfScalar(u8, name, '-') orelse return name;
    for (name[dash + 1 ..]) |c| if (!std.ascii.isDigit(c)) return name;
    return name[0..dash];
}

const draws = 10_000;

/// Mean a position of sum[i] over n[i] positions of text i, with its 95% interval from a
/// bootstrap that draws whole texts, within each group of `strata`.
pub fn interval(a: std.mem.Allocator, sum: []const f64, n: []const usize, strata: []const []const usize) ![3]f64 {
    var s: f64 = 0;
    var c: usize = 0;
    for (strata) |g| for (g) |i| {
        s += sum[i];
        c += n[i];
    };
    const d = try a.alloc(f64, draws);
    defer a.free(d);
    var prng = std.Random.DefaultPrng.init(20261224);
    const r = prng.random();
    for (d) |*v| {
        var x: f64 = 0;
        var y: usize = 0;
        for (strata) |g| for (0..g.len) |_| {
            const i = g[r.uintLessThan(usize, g.len)];
            x += sum[i];
            y += n[i];
        };
        v.* = x / @as(f64, @floatFromInt(y));
    }
    std.mem.sort(f64, d, {}, std.sort.asc(f64));
    return .{ s / @as(f64, @floatFromInt(c)), d[draws / 40], d[draws - draws / 40 - 1] };
}

/// Per subject and over all: KL (of `sum`), with intervals over texts.
fn table(a: std.mem.Allocator, texts: []const Text, sum: []const f64, sign: bool, out: *std.Io.Writer) !void {
    var names: std.ArrayList([]const u8) = .empty;
    var groups: std.ArrayList(std.ArrayList(usize)) = .empty;
    const n = try a.alloc(usize, texts.len);
    for (texts, 0..) |t, i| {
        n[i] = t.positions;
        const s = subjectOf(t.name);
        const g = for (names.items, 0..) |x, k| {
            if (std.mem.eql(u8, x, s)) break k;
        } else blk: {
            try names.append(a, s);
            try groups.append(a, .empty);
            break :blk names.items.len - 1;
        };
        try groups.items[g].append(a, i);
    }
    var pooled = false; // a subject of one text has no spread of its own
    var all: std.ArrayList(usize) = .empty;
    const strata = try a.alloc([]const usize, groups.items.len);
    for (groups.items, strata) |g, *s| {
        s.* = g.items;
        pooled = pooled or g.items.len < 2;
        try all.appendSlice(a, g.items);
    }
    for (names.items, strata, 0..) |name, g, k| {
        const v = try interval(a, sum, n, strata[k .. k + 1]);
        try line(out, name, g.len, positionsOf(n, g), v, g.len > 1, sign);
    }
    const whole = [_][]const usize{all.items};
    const v = try interval(a, sum, n, if (pooled) &whole else strata);
    try line(out, "ALL", texts.len, positionsOf(n, all.items), v, texts.len > 1, sign);
}

fn positionsOf(n: []const usize, g: []const usize) usize {
    var s: usize = 0;
    for (g) |i| s += n[i];
    return s;
}

fn line(out: *std.Io.Writer, name: []const u8, texts: usize, positions: usize, v: [3]f64, has: bool, sign: bool) !void {
    try out.print("  {s:<10} {d:>3} texts {d:>6} pos  {s} {d:.5}", .{ name, texts, positions, if (sign) "KL B-A" else "KL", v[0] });
    if (has) try out.print(" [{d:.5}, {d:.5}]", .{ v[1], v[2] });
    try out.writeByte('\n');
}

const Report = struct { positions: usize, kl: f64, top1: f64, ppl_ref: f64, ppl: f64, texts: []const Text };

/// Positions multiplied by lm_head at once: it is read from memory once for them all.
const batch = 64;

pub fn compare(io: std.Io, a: std.mem.Allocator, model: *const engine.Model, st: *engine.State, pool: *Pool, lm_file: []const u8, ref_dir: []const u8, fp: u64, json: ?[]const u8, baseline: ?[]const u8, res: *kld.Result, out: *std.Io.Writer) !u8 {
    const cwd = std.Io.Dir.cwd();
    const V = model.cfg.vocab_size;
    const H = model.cfg.hidden_size;
    if (lm_file.len < @sizeOf(LmHeader)) return stop(out, "{s}/{s} is too short", .{ ref_dir, lm_name });
    const lm_h = std.mem.bytesToValue(LmHeader, lm_file[0..@sizeOf(LmHeader)]);
    const data = lm_file[@sizeOf(LmHeader)..];
    if (!std.mem.eql(u8, &lm_h.magic, "Q4ZW") or lm_h.version != 1 or lm_h.rows != V or lm_h.cols != H or lm_h.fingerprint != fp or
        data.len != V * H * 2 or hashOf(data) != lm_h.hash or (model.lm_head.enc == .bf16 and hashOf(model.lm_head.data) != lm_h.hash))
        return stop(out, "{s}/{s} is damaged or of another model", .{ ref_dir, lm_name });
    const lm: mat.Mat = .{ .enc = .bf16, .rows = V, .cols = H, .data = data };

    const files = try sorted(io, a, ref_dir, ".hid");
    if (files.len == 0) return stop(out, "no *.hid in {s}", .{ref_dir});
    const gpa = st.allocator;
    const x = try gpa.alloc(f32, batch * H);
    defer gpa.free(x);
    const got = try gpa.alloc(f32, batch * V);
    defer gpa.free(got);
    const want = try gpa.alloc(f32, batch * V);
    defer gpa.free(want);
    var texts: std.ArrayList(Text) = .empty;
    for (files, 0..) |name, fi| {
        const stem = name[0 .. name.len - 4];
        const dash = std.mem.lastIndexOfScalar(u8, stem, '-') orelse return stop(out, "{s}: not a window's name", .{name});
        const file = try cwd.readFileAlloc(io, try std.fs.path.join(a, &.{ ref_dir, name }), gpa, .limited(1 << 30));
        defer gpa.free(file);
        const w = parse(file) catch return stop(out, "{s} is damaged or not BF16 hidden numbers", .{name});
        if (w.h.fingerprint != fp or w.h.vocab != V or w.h.hidden != H or w.h.lm_hash != lm_h.hash) return stop(out, "{s} is of another model", .{name});
        const sha = try a.dupe(u8, &std.fmt.bytesToHex(w.h.text_sha, .lower));
        if (texts.items.len == 0 or !std.mem.eql(u8, texts.items[texts.items.len - 1].name, stem[0..dash]))
            try texts.append(a, .{ .name = try a.dupe(u8, stem[0..dash]), .sha = sha });
        const text = &texts.items[texts.items.len - 1];
        if (!std.mem.eql(u8, text.sha, sha)) return stop(out, "{s}: the windows are of different texts", .{name});

        try reset(model, st);
        const first: usize = w.h.first;
        var k: usize = 0;
        for (0..w.h.tokens - 1) |t| {
            try shutdown.check();
            const logits = (try model.step(st, w.ids[t], true)).?;
            if (t < first) continue;
            @memcpy(got[k * V ..][0..V], logits);
            @memcpy(std.mem.sliceAsBytes(x[k * H ..][0..H]), std.mem.sliceAsBytes(w.rows[(t - first) * H ..][0..H]));
            k += 1;
            if (k < batch and t + 2 < w.h.tokens) continue;
            matmat.run(pool, .{ .m = lm }, k, x[0 .. k * H], want[0 .. k * V]);
            for (0..k) |i| {
                const at = t + 1 - k + i;
                const p = want[i * V ..][0..V];
                const q = got[i * V ..][0..V];
                const next = w.ids[at + 1];
                const same = res.rep.top1_same;
                try res.addAt(gpa, p, q, next, at);
                const v = res.rep.kls.items[res.rep.kls.items.len - 1];
                text.positions += 1;
                text.kl_sum += v;
                text.top1 += res.rep.top1_same - same;
                if (debug_env.kldPos()) std.debug.print("kpos {d} {d} {d} {d:.5} {d:.3} {d:.3}\n", .{ at, w.ids[at], next, v, engine.kld.nll(p, next), engine.kld.nll(q, next) });
            }
            k = 0;
        }
        try out.print("\r{d}/{d} windows   ", .{ fi + 1, files.len });
        try out.flush();
    }
    if (res.nonfinite > 0) return stop(out, "{d} positions gave logits that are not finite", .{res.nonfinite});

    try out.writeAll("\nexact KL over the whole vocabulary\n");
    // (the sort in print is of res's own list; the texts keep their sums)
    try res.rep.print(out);
    const s = res.summary();
    try out.print("top-5 holds the reference's top token {d:.2}%, top-5 overlap {d:.2}%\n", .{ 100 * s.top5, 100 * s.top5_overlap });
    try out.writeAll("a text:\n");
    for (texts.items) |t| {
        const n: f64 = @floatFromInt(t.positions);
        try out.print("  {s:<12} {d:>6} pos  KL {d:.5}  same top token {d:.1}%\n", .{ t.name, t.positions, t.kl_sum / n, 100 * @as(f64, @floatFromInt(t.top1)) / n });
    }
    const sums = try a.alloc(f64, texts.items.len);
    for (texts.items, sums) |t, *v| v.* = t.kl_sum;
    try out.writeAll("a subject (95% intervals: bootstrap over texts, not positions):\n");
    try table(a, texts.items, sums, false, out);
    if (json) |p| try cwd.writeFile(io, .{ .sub_path = p, .data = try std.json.Stringify.valueAlloc(a, Report{ .positions = s.positions, .kl = s.kl_mean, .top1 = s.top1, .ppl_ref = s.ppl_ref, .ppl = s.ppl_got, .texts = texts.items }, .{}) });
    if (baseline) |p| {
        const body = try cwd.readFileAlloc(io, p, a, .limited(16 << 20));
        const b = try std.json.parseFromSliceLeaky(Report, a, body, .{ .ignore_unknown_fields = true });
        if (b.texts.len != texts.items.len) return stop(out, "{s} has {d} texts, this run {d}: not comparable", .{ p, b.texts.len, texts.items.len });
        for (texts.items, b.texts, sums) |t, o, *v| {
            if (!std.mem.eql(u8, t.name, o.name) or !std.mem.eql(u8, t.sha, o.sha) or t.positions != o.positions) return stop(out, "{s}: text {s} differs, not comparable", .{ p, t.name });
            v.* = t.kl_sum - o.kl_sum;
        }
        try out.print("paired: this run (B) minus {s} (A) on the same positions:\n", .{p});
        try table(a, texts.items, sums, true, out);
    }
    try out.flush();
    return 0;
}

test "a .hid file is read back whole, and refused when cut, changed or not BF16" {
    const ids = [_]u32{ 1, 2, 3, 0 };
    const rows = [_]f32{ 1, 2, 3, 4 }; // first 1: positions 1 and 2, hidden 2
    var buf: [@sizeOf(Header) + 4 * 4 + 4 * 4]u8 = undefined;
    var h: Header = .{ .fingerprint = 7, .lm_hash = 8, .hidden = 2, .vocab = 4, .tokens = 4, .first = 1, .text_sha = @splat(9), .body_hash = 0 };
    @memcpy(buf[@sizeOf(Header)..][0..16], std.mem.sliceAsBytes(&ids));
    @memcpy(buf[@sizeOf(Header) + 16 ..], std.mem.sliceAsBytes(&rows));
    h.body_hash = hashOf(buf[@sizeOf(Header)..]);
    @memcpy(buf[0..@sizeOf(Header)], std.mem.asBytes(&h));
    const w = try parse(&buf);
    try std.testing.expectEqual(@as(u32, 1), w.h.first);
    try std.testing.expectEqual(@as(u32, 3), w.ids[2]);
    try std.testing.expectEqual(@as(f32, 4), w.rows[3]);
    try std.testing.expectError(error.BadRef, parse(buf[0 .. buf.len - 4]));
    for ([_]usize{ 0, @offsetOf(Header, "version"), @offsetOf(Header, "precision"), buf.len - 1 }) |at| {
        var bad = buf;
        bad[at] ^= 1;
        try std.testing.expectError(error.BadRef, parse(&bad));
    }
    try std.testing.expectEqualStrings("chat", subjectOf("chat-07"));
    try std.testing.expectEqualStrings("sens", subjectOf("sens"));
    try std.testing.expectEqualStrings("my-text", subjectOf("my-text"));
}

test "KL from recomputed scores is the direct calculation over the whole vocabulary" {
    const a = std.testing.allocator;
    const pool = try Pool.create(a, std.testing.io, 2);
    defer pool.destroy();
    const V = 37;
    const H = 24;
    const n = 3;
    var prng = std.Random.DefaultPrng.init(5);
    const r = prng.random();
    var w: [V * H]u16 = undefined;
    // (BF16 is the top half of the f32)
    var wf: [V * H]f32 = undefined;
    for (&w, &wf) |*b, *f| {
        const bits: u32 = @bitCast(r.floatNorm(f32) * 0.3);
        b.* = @intCast(bits >> 16);
        f.* = @bitCast(bits & 0xffff0000);
    }
    var x: [n * H]f32 = undefined;
    for (&x) |*v| v.* = r.floatNorm(f32);
    var want: [n * V]f32 = undefined;
    matmat.run(pool, .{ .m = .{ .enc = .bf16, .rows = V, .cols = H, .data = std.mem.sliceAsBytes(&w) } }, n, &x, &want);
    var sum: [n]f64 = @splat(0);
    for (0..n) |t| {
        var got: [V]f32 = undefined;
        var p: [V]f64 = undefined;
        var q: [V]f64 = undefined;
        var zp: f64 = 0;
        var zq: f64 = 0;
        for (0..V) |i| {
            var dot: f64 = 0;
            for (0..H) |j| dot += @as(f64, wf[i * H + j]) * x[t * H + j];
            try std.testing.expectApproxEqAbs(dot, want[t * V + i], 1e-4);
            got[i] = @floatCast(dot + 0.2 * r.floatNorm(f32));
            p[i] = @exp(dot);
            q[i] = @exp(@as(f64, got[i]));
            zp += p[i];
            zq += q[i];
        }
        var direct: f64 = 0;
        for (p, q) |pi, qi| direct += pi / zp * @log((pi / zp) / (qi / zq));
        try std.testing.expectApproxEqRel(direct, engine.kld.kl(want[t * V ..][0..V], &got), 1e-4);
        sum[t] = direct;
    }
    // every text alike: the interval is the mean itself; a position counts once
    const v = try interval(a, &.{ 2, 2 }, &.{ 4, 4 }, &.{&.{ 0, 1 }});
    try std.testing.expectEqual([3]f64{ 0.5, 0.5, 0.5 }, v);
}
