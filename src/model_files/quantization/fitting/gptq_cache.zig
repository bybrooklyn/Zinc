//! `zn quant --gptq --walk-cache DIR`: what the walk hands the Hessian hooks, one file a
//! layer (walk-<key>-<layer>.bin), so a later run over the same model, text and trunk
//! settings skips the walk. The rows are stored unrotated and uncapped, so another
//! --alloc, rotation seed or cap reuses them. About 24 KiB a token a layer.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const Model = @import("../../../engine/models/qwen4/model.zig").Model;
const Collect = @import("../../../engine/models/qwen4/state.zig").Collect;
const xfile = @import("../../../engine/experts/loading/file/xfile.zig");

/// A record: {tag, expert, n}, then tokens' n x H inputs, or an expert's n slots and
/// n x I activations (its inputs are rows slot / k of the tokens record before it).
const tokens_tag: u32 = 0;
const expert_tag: u32 = 1;

pub const Cache = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    key: u64,
    H: usize,
    I: usize,
    k: usize,
    buf: std.ArrayList(u8) = .empty,
    /// The hooks a recorded call goes on to (null: a layer resumed from its checkpoint).
    inner: ?Collect = null,
    failed: bool = false,

    /// `walk_key`: the walk's shape; the model, the ids and the trunk settings are added.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, m: *const Model, ids: []const u32, walk_key: []const u64) !Cache {
        try std.Io.Dir.cwd().createDirPath(io, dir);
        var h = std.hash.Wyhash.init(0x3a1c);
        h.update(std.mem.asBytes(&xfile.fingerprint(m)));
        h.update(std.mem.sliceAsBytes(ids));
        h.update(std.mem.sliceAsBytes(walk_key));
        for ([_][*:0]const u8{ "ZINC_TRUNK_Q6", "ZINC_TRUNK_Q4", "ZINC_GPU_EXACT" }) |name| {
            h.update(std.mem.span(name));
            if (libc.getenv(name)) |v| h.update(std.mem.span(v));
        }
        return .{ .gpa = gpa, .io = io, .dir = dir, .key = h.final(), .H = m.cfg.hidden_size, .I = m.cfg.moe_inter, .k = m.cfg.top_k };
    }

    pub fn deinit(c: *Cache) void {
        c.buf.deinit(c.gpa);
    }

    fn path(c: *const Cache, b: []u8, li: usize, ext: []const u8) ![]const u8 {
        return std.fmt.bufPrint(b, "{s}/walk-{x:0>16}-{d}.{s}", .{ c.dir, c.key, li, ext });
    }

    /// Every layer is there: the walk is not needed.
    pub fn has(c: *const Cache, layers: usize) bool {
        var b: [std.fs.max_path_bytes]u8 = undefined;
        for (0..layers) |li| {
            const p = c.path(&b, li, "bin") catch return false;
            std.Io.Dir.cwd().access(c.io, p, .{}) catch return false;
        }
        return true;
    }

    pub fn hook(c: *Cache) Collect {
        return .{ .ctx = c, .tokens = tokens, .expert = expert };
    }

    fn put(c: *Cache, head: [3]u32, a: []const u8, b: []const u8) void {
        for ([_][]const u8{ std.mem.sliceAsBytes(&head), a, b }) |s| c.buf.appendSlice(c.gpa, s) catch {
            c.failed = true;
        };
    }

    fn tokens(ctx: *anyopaque, x: []const f32) void {
        const c: *Cache = @ptrCast(@alignCast(ctx));
        c.put(.{ tokens_tag, 0, @intCast(x.len / c.H) }, std.mem.sliceAsBytes(x), &.{});
        if (c.inner) |h| h.tokens(h.ctx, x);
    }

    fn expert(ctx: *anyopaque, e: usize, slots: []const u32, xs: []const f32, act: []const f32) void {
        const c: *Cache = @ptrCast(@alignCast(ctx));
        c.put(.{ expert_tag, @intCast(e), @intCast(slots.len) }, std.mem.sliceAsBytes(slots), std.mem.sliceAsBytes(act));
        if (c.inner) |h| h.expert(h.ctx, e, slots, xs, act);
    }

    /// Layer li's recorded calls into its file (complete or absent), and the buffer empty.
    pub fn save(c: *Cache, li: usize) !void {
        if (c.failed) return error.OutOfMemory;
        var b: [std.fs.max_path_bytes]u8 = undefined;
        var fb: [std.fs.max_path_bytes]u8 = undefined;
        const tmp = try c.path(&b, li, "tmp");
        const cwd = std.Io.Dir.cwd();
        errdefer cwd.deleteFile(c.io, tmp) catch {};
        try cwd.writeFile(c.io, .{ .sub_path = tmp, .data = c.buf.items });
        try cwd.rename(tmp, cwd, try c.path(&fb, li, "bin"), c.io);
        c.buf.clearRetainingCapacity();
    }

    /// Layer li's calls again, into `out`.
    pub fn replay(c: *Cache, li: usize, out: Collect) !void {
        var b: [std.fs.max_path_bytes]u8 = undefined;
        const data = try std.Io.Dir.cwd().readFileAllocOptions(c.io, try c.path(&b, li, "bin"), c.gpa, .unlimited, .of(u32), null);
        defer c.gpa.free(data);
        if (data.len % 4 != 0) return error.BadWalkCache;
        const words = std.mem.bytesAsSlice(u32, data);
        var xs: std.ArrayList(f32) = .empty;
        defer xs.deinit(c.gpa);
        var x: []const f32 = &.{};
        var at: usize = 0;
        while (at < words.len) {
            if (words.len - at < 3) return error.BadWalkCache;
            const tag = words[at];
            const e = words[at + 1];
            const n: usize = words[at + 2];
            at += 3;
            const len = if (tag == tokens_tag) n * c.H else n * (1 + c.I);
            if (len > words.len - at) return error.BadWalkCache;
            if (tag == tokens_tag) {
                x = @ptrCast(words[at..][0..len]);
                out.tokens(out.ctx, x);
            } else {
                const slots = words[at..][0..n];
                const act: []const f32 = @ptrCast(words[at + n ..][0 .. n * c.I]);
                try xs.resize(c.gpa, n * c.H);
                for (slots, 0..) |slot, j| {
                    if ((slot / c.k + 1) * c.H > x.len) return error.BadWalkCache;
                    @memcpy(xs.items[j * c.H ..][0..c.H], x[slot / c.k * c.H ..][0..c.H]);
                }
                out.expert(out.ctx, e, slots, xs.items, act);
            }
            at += len;
        }
    }
};
