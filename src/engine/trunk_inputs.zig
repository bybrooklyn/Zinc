//! `zn sensitivity --inputs DIR`: what each trunk matrix is multiplied with on real text, for quantizers that round by
//! the error at the output. A file of f16 rows for each distinct input: <layer>.<name>.f16, or head.f16 (the lm_head's).
//! Runs on the CPU with the experts file, windows of `window` tokens, each a sequence of its own, a layer at a time over all
//! of them (walk.zig): a layer's experts are read once, so it needs little RAM.
const std = @import("std");
const engine = @import("model.zig");
const load = @import("../cli/load.zig");
const bpe = @import("../tok/bpe.zig");
const Mat = @import("mat.zig").Mat;
const State = engine.State;
const hyper = @import("hyper.zig");
const Hyper = hyper.Hyper;
const Walk = @import("walk.zig").Walk;

const usage =
    \\usage: zn sensitivity --inputs DIR --model DIR --text FILE [--text FILE ...] [--experts FILE]
    \\  [--tokens 2048] [--window 512] [--threads 8] [--layers 1,3,12] [--hyper 0|1]
    \\  Writes the inputs of the trunk's matrices as f16 rows. --tokens: from each text. --hyper 1: the hyper-connections' too.
    \\
;

/// The matrices with an input of their own; the others share one (a, b and z have qkv's, k, v and idx have q's, up has gate's).
const Tap = struct { ptr: [*]const u8, cols: usize, file: std.Io.File, at: u64 = 0 };

const Taps = struct {
    io: std.Io,
    list: std.ArrayList(Tap) = .empty,
    half: std.ArrayList(f16) = .empty,
    gpa: std.mem.Allocator,
    failed: ?anyerror = null,

    fn add(t: *Taps, dir: std.Io.Dir, m: Mat, comptime fmt: []const u8, args: anytype) !void {
        var b: [64]u8 = undefined;
        const f = try dir.createFile(t.io, try std.fmt.bufPrint(&b, fmt ++ ".f16", args), .{});
        errdefer f.close(t.io);
        try t.list.append(t.gpa, .{ .ptr = m.data.ptr, .cols = m.cols, .file = f });
    }

    fn put(t: *Taps, tap: *Tap, x: []const f32) !void {
        try t.half.resize(t.gpa, x.len);
        for (t.half.items, x) |*h, v| h.* = @floatCast(v);
        const bytes = std.mem.sliceAsBytes(t.half.items);
        try tap.file.writePositionalAll(t.io, bytes, tap.at);
        tap.at += bytes.len;
    }

    fn project(ctx: *anyopaque, _: *const State, m: Mat, n: usize, x: []const f32, _: []f32) bool {
        const t: *Taps = @ptrCast(@alignCast(ctx));
        for (t.list.items) |*tap| if (tap.ptr == m.data.ptr) {
            t.put(tap, x[0 .. n * m.cols]) catch |e| {
                t.failed = e;
            };
            break;
        };
        return false; // the multiply itself goes its usual way
    }

    fn lookup(_: *anyopaque, _: Mat, _: usize, _: []f32) void {}

    fn deinit(t: *Taps) void {
        for (t.list.items) |tap| tap.file.close(t.io);
        t.list.deinit(t.gpa);
        t.half.deinit(t.gpa);
    }
};

fn wanted(list: ?[]const u8, li: usize) bool {
    var it = std.mem.splitScalar(u8, list orelse return true, ',');
    while (it.next()) |s| if ((std.fmt.parseInt(usize, s, 10) catch continue) == li) return true;
    return false;
}

pub fn run(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer) !u8 {
    var dir_path: ?[]const u8 = null;
    var model_dir: ?[]const u8 = null;
    var experts: ?[]const u8 = null;
    var layers: ?[]const u8 = null;
    var texts: std.ArrayList([]const u8) = .empty;
    var tokens: usize = 2048;
    var window: usize = 512;
    var threads: usize = 8;
    var hyper_too = false;
    if (args.len % 2 != 0) return bad(out);
    var i: usize = 0;
    while (i < args.len) : (i += 2) {
        const f, const v = .{ args[i], args[i + 1] };
        if (std.mem.eql(u8, f, "--inputs")) {
            dir_path = v;
        } else if (std.mem.eql(u8, f, "--model")) {
            model_dir = v;
        } else if (std.mem.eql(u8, f, "--experts")) {
            experts = v;
        } else if (std.mem.eql(u8, f, "--layers")) {
            layers = v;
        } else if (std.mem.eql(u8, f, "--text")) {
            try texts.append(arena, v);
        } else {
            const n = std.fmt.parseInt(usize, v, 10) catch return bad(out);
            if (std.mem.eql(u8, f, "--tokens")) tokens = n else if (std.mem.eql(u8, f, "--window")) window = n else if (std.mem.eql(u8, f, "--threads")) threads = n else if (std.mem.eql(u8, f, "--hyper") and n < 2) hyper_too = n == 1 else return bad(out);
        }
    }
    if (dir_path == null or model_dir == null or texts.items.len == 0 or window < 2 or tokens < window or threads == 0) return bad(out);

    var ckpt = try load.open(io, gpa, model_dir.?);
    defer ckpt.deinit();
    var model = try load.model(io, gpa, arena, model_dir.?, &ckpt, out);
    defer model.deinit();
    _ = try load.useExperts(io, arena, &ckpt, &model, experts, out);
    const tokenizer = load.readFirst(io, arena, model_dir.?, &.{ "tokenizer.json", "tokenizer-compat/tokenizer.json" }) orelse return error.MissingTokenizer;
    var tok = try bpe.Tokenizer.loadHuggingFaceJson(arena, tokenizer);

    try std.Io.Dir.cwd().createDirPath(io, dir_path.?);
    const dir = try std.Io.Dir.cwd().openDir(io, dir_path.?, .{});
    defer dir.close(io);
    var taps: Taps = .{ .io = io, .gpa = gpa };
    defer taps.deinit();
    try taps.add(dir, model.lm_head, "head", .{});
    for (model.layers, 0..) |*l, li| if (wanted(layers, li)) {
        if (hyper_too) for ([_]*const Hyper{ &l.attn_hc, &l.mlp_hc }, [_][]const u8{ "hca", "hcm" }) |h, name| {
            try taps.add(dir, h.down, "{d}.{s}_down", .{ li, name });
            try taps.add(dir, h.up, "{d}.{s}_up", .{ li, name });
        };
        if (l.gdn) |g| {
            try taps.add(dir, g.qkv, "{d}.gdn_in", .{li});
            try taps.add(dir, g.out, "{d}.gdn_out", .{li});
        }
        if (l.attn) |a| {
            try taps.add(dir, a.q, "{d}.attn_in", .{li});
            try taps.add(dir, a.o, "{d}.attn_out", .{li});
        }
        try taps.add(dir, l.moe.sh_gate, "{d}.sh_in", .{li});
        try taps.add(dir, l.moe.sh_down, "{d}.sh_down", .{li});
    };

    var st = try State.init(gpa, &model);
    defer st.deinit();
    st.prefetch = true;
    const pool = try engine.Pool.create(gpa, io, threads);
    defer pool.destroy();
    st.pool = pool;
    st.weight_probe = .{ .ctx = &taps, .project = Taps.project, .lookup = Taps.lookup };
    var ids: std.ArrayList(u32) = .empty;
    for (texts.items) |path| {
        const got = try tok.encode(arena, try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 << 20)));
        const n = @min(tokens, got.len) / window * window;
        try ids.appendSlice(arena, got[0..n]);
        try out.print("{s}: {d} tokens\n", .{ std.fs.path.basename(path), n });
    }
    if (ids.items.len == 0) return bad(out);
    var walk = try Walk.init(gpa, &model, &st, ids.items, window, @min(window, 128));
    defer walk.deinit();
    for (0..model.layers.len) |li| {
        try @import("../sys/shutdown.zig").check();
        try walk.layer(li);
        if (taps.failed) |e| return e;
        try out.print("layer {d}\n", .{li});
        try out.flush();
    }
    // the head's input: the final mix, as headLogits gets it
    const H = model.cfg.hidden_size;
    const saved = st.streams;
    defer st.streams = saved;
    for (0..ids.items.len) |t| {
        st.streams = walk.streams[t * walk.streamsDim() ..][0..walk.streamsDim()];
        hyper.pre(&model.cfg, &st, &model.mixer, st.x[0..H], null);
        try taps.put(&taps.list.items[0], st.x[0..H]);
    }
    for (taps.list.items) |tap| if (tap.at == 0) {
        try out.writeAll("a matrix was never multiplied through the probe: its file is empty\n");
        return 1;
    };
    return 0;
}

fn bad(out: *std.Io.Writer) !u8 {
    try out.writeAll(usage);
    try out.flush();
    return 1;
}

test "trunk inputs of the tiny model: a row a token for each matrix" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "config.json", .data = engine.testdata.config });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "model.safetensors", .data = engine.testdata.model });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "tokenizer.json", .data =
        \\{"model":{"type":"BPE","vocab":{"a":231,"b":101,"c":88,"d":175,"e":303,"f":257,"g":283,"h":173},"merges":[]}}
    });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "text.txt", .data = "abcdefghabcdefgh" });
    const dir = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path });
    const P = struct {
        fn f(al: std.mem.Allocator, d: []const u8, n: []const u8) ![]const u8 {
            return std.fs.path.join(al, &.{ d, n });
        }
    }.f;
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try t.expectEqual(0, try run(t.io, t.allocator, a, &.{ "--inputs", try P(a, dir, "in"), "--model", dir, "--experts", "none", "--text", try P(a, dir, "text.txt"), "--tokens", "16", "--window", "8", "--threads", "2", "--hyper", "1" }, &out.writer));
    var ckpt = try load.open(t.io, t.allocator, dir);
    defer ckpt.deinit();
    const head = ckpt.get("lm_head.weight").?;
    const got = try tmp.dir.statFile(t.io, "in/head.f16", .{});
    try t.expectEqual(16 * 2 * head.shape[1], got.size);
    // the last row times the head is what the model says after the last window
    var model = try engine.Model.init(t.allocator, &ckpt, engine.testdata.config);
    defer model.deinit();
    var st = try State.init(t.allocator, &model);
    defer st.deinit();
    const ids = [_]u32{ 231, 101, 88, 175, 303, 257, 283, 173 };
    const want = (try model.prefill(&st, &ids, true, null)).?;
    const rows = try tmp.dir.readFileAlloc(t.io, "in/head.f16", a, .limited(1 << 20));
    const H = head.shape[1];
    const x = try a.alloc(f32, H);
    for (x, 0..) |*v, i| v.* = @as(f16, @bitCast(std.mem.readInt(u16, rows[rows.len - 2 * H + 2 * i ..][0..2], .little)));
    const y = try a.alloc(f32, head.shape[0]);
    st.matvec(model.lm_head, x, y);
    for (want, y) |w, g| try t.expectApproxEqAbs(w, g, 2e-2 * (1 + @abs(w)));
}
