//! A request's images -> the session's image list: each image is decoded, cut into patches
//! and encoded, and its one <|image_pad|> in the prompt becomes one pad per merged patch.
//! Two steps: `plan` (decode and resize: cheap, and where a bad image is refused) and
//! `run` (the encoder: slow on the CPU).
const std = @import("std");
const vision = @import("vision.zig");
const image = @import("image.zig");
const Image = @import("../chats/session.zig").Image;
const Pool = @import("../hardware/cpu/pool.zig").Pool;
const Gpu = @import("../hardware/gpu.zig").Gpu;
const Hook = @import("../models/qwen4/state.zig").Hook;

pub const Out = struct {
    ids: []u32,
    images: []Image,
    store: [][]f32, // the encoder outputs the images point into
    slow: bool = false, // encoded on the CPU though there is a GPU

    pub fn deinit(o: *Out, a: std.mem.Allocator) void {
        for (o.store) |s| a.free(s);
        a.free(o.store);
        a.free(o.images);
        a.free(o.ids);
    }
};

pub const Opts = struct {
    pool: ?*Pool = null,
    gpu: ?*Gpu = null,
    hook: ?Hook = null,
    /// Null: the model's limit where the GPU tower can take the pictures, else image.cpu_max_pixels.
    max_pixels: ?usize = null,
    resident: ?*const @import("vision_gpu.zig").Resident = null,
    /// Tokens the pictures may take together (with no max_pixels): past it all go down a step.
    room: ?usize = null,
    /// The pictures of a chat that is still held: they keep their size, and are not encoded again.
    /// Another size is another prompt from the picture on, and all of it would be read again.
    held: ?Held = null,
    cache: ?*Cache = null,
    log: bool = false, // a line per encode: path, size, time
};

/// Asked for a prompt's pictures in order, by the hash of their bytes.
pub const Held = struct { ctx: *anyopaque, f: *const fn (ctx: *anyopaque, i: usize, hash: u64) ?Kept };

/// A picture as a chat has it: merged patches, and the encoder's output for them.
pub const Kept = struct { h: usize, w: usize, emb: []const f32 };

/// The last few encoded images (a chat resends its images every turn), by bytes and budget.
pub const Cache = struct {
    a: std.mem.Allocator,
    ents: [8]?Ent = @splat(null),
    next: usize = 0,

    const Ent = struct { key: u64, h: usize, w: usize, emb: []f32 };

    pub fn deinit(c: *Cache) void {
        for (c.ents) |e| if (e) |x| c.a.free(x.emb);
    }

    fn get(c: *const Cache, key: u64) ?Ent {
        for (c.ents) |e| if (e) |x| if (x.key == key) return x;
        return null;
    }

    fn put(c: *Cache, key: u64, h: usize, w: usize, emb: []const f32) void {
        const copy = c.a.dupe(f32, emb) catch return;
        if (c.ents[c.next]) |old| c.a.free(old.emb);
        c.ents[c.next] = .{ .key = key, .h = h, .w = w, .emb = copy };
        c.next = (c.next + 1) % c.ents.len;
    }
};

const One = struct {
    hash: u64, // of the bytes (the session's image identity)
    key: u64 = 0, // bytes and size (the cache's)
    raw: []u8 = &.{}, // the bytes, until they are cut
    src: [2]usize = .{ 0, 0 }, // height and width as it came
    kept: ?Kept = null, // as its chat has it (Opts.held)
    made: bool = false, // in the cache at its full size
    gh: usize = 0, // in patches
    gw: usize = 0,
    patches: []f32 = &.{}, // empty when cached
    emb: []f32 = &.{}, // the cached encoding (run takes it)

    /// At most `px` pixels; whether that made it smaller.
    fn shrink(o: *One, patch: usize, px: usize) !bool {
        const t = try image.smartResize(o.src[0], o.src[1], @max(px, image.min_pixels));
        if (t[0] / patch * (t[1] / patch) >= o.gh * o.gw) return false;
        o.gh = t[0] / patch;
        o.gw = t[1] / patch;
        o.kept = null;
        return true;
    }

    fn setKey(o: *One) void {
        o.key = std.hash.Wyhash.hash(@as(u64, o.gh) << 32 | o.gw, o.raw);
    }

    fn free(o: One, a: std.mem.Allocator) void {
        a.free(o.raw);
        a.free(o.patches);
        a.free(o.emb);
    }
};

/// Why pictures are smaller than the model could take them.
pub const Small = enum { no, vram, room };

pub const Plan = struct {
    ones: []One,
    small: Small = .no,

    pub fn deinit(p: *Plan, a: std.mem.Allocator) void {
        for (p.ones) |o| o.free(a);
        a.free(p.ones);
    }

    /// Patches the encoder still has to run (0: all cached).
    pub fn work(p: Plan) usize {
        var n: usize = 0;
        for (p.ones) |o| n += o.patches.len;
        return n;
    }
};

/// Tokens of the context kept for the reply when the images are fitted (`Opts.room` is the
/// context less the text and this).
pub const reply_reserve = 1024;

/// Most tokens a picture has when they do not all fit whole. Few steps, not a share of the room: a
/// chat's text grows with every turn, and each new size would have every picture encoded and read again.
const steps = [_]usize{ 2048, 1024, 512, 256, 128, 64 };

/// Decode and resize each image; `ids` holds one `pad` per image.
pub fn plan(a: std.mem.Allocator, v: *const vision.Vision, ids: []const u32, pad: u32, images_b64: []const []const u8, o: Opts) !Plan {
    var n_pads: usize = 0;
    for (ids) |t| n_pads += @intFromBool(t == pad);
    if (n_pads != images_b64.len) return error.InvalidImage;
    const ones = try a.alloc(One, images_b64.len);
    var done: usize = 0;
    errdefer {
        for (ones[0..done]) |x| x.free(a);
        a.free(ones);
    }
    for (ones, images_b64) |*one, b64| {
        const raw = try decodeBase64(a, b64);
        one.* = .{ .hash = std.hash.Wyhash.hash(0, raw), .raw = raw };
        done += 1;
        one.src = try image.size(raw);
    }
    const small = try sizes(v, ones, o);
    for (ones) |*one| {
        one.setKey();
        if (one.kept) |k| {
            one.emb = try a.dupe(f32, k.emb);
        } else if (o.cache) |c| if (c.get(one.key)) |e| {
            one.emb = try a.dupe(f32, e.emb);
        };
        if (one.emb.len == 0) {
            const rgb = try image.decode(one.raw);
            defer rgb.deinit();
            var px: std.ArrayList(f32) = .empty;
            errdefer px.deinit(a);
            _ = try image.patchesAt(a, rgb.pixels, rgb.h, rgb.w, one.gh * v.c.patch, one.gw * v.c.patch, &px);
            one.patches = try px.toOwnedSlice(a);
        }
        a.free(one.raw);
        one.raw = &.{};
    }
    return .{ .ones = ones, .small = small };
}

/// Each picture's size: the chat's, else its own up to what the model (or the CPU) takes; all a step
/// down while they do not fit the room.
fn sizes(v: *const vision.Vision, ones: []One, o: Opts) !Small {
    const P = v.c.patch;
    const tok = v.c.merge * v.c.merge; // patches a token
    var most: usize = 0; // patches of the largest whose size is still open
    for (ones, 0..) |*one, i| {
        if (o.max_pixels == null) if (o.held) |x| if (x.f(x.ctx, i, one.hash)) |k| {
            one.gh = k.h * v.c.merge;
            one.gw = k.w * v.c.merge;
            one.kept = k;
            continue;
        };
        const t = try image.smartResize(one.src[0], one.src[1], std.math.clamp(o.max_pixels orelse image.max_pixels, image.min_pixels, image.max_pixels));
        one.gh = t[0] / P;
        one.gw = t[1] / P;
        one.setKey();
        one.made = if (o.cache) |c| c.get(one.key) != null else false;
        if (!one.made) most = @max(most, one.gh * one.gw);
    }
    var small: Small = .no;
    if (o.max_pixels == null and most * P * P > image.cpu_max_pixels) {
        const gpu = if (o.gpu) |g| @import("vision_gpu.zig").room(v, g, most, o.resident != null) else false;
        if (!gpu) for (ones) |*one| {
            if (one.kept == null and !one.made and try one.shrink(P, image.cpu_max_pixels) and o.gpu != null) small = .vram;
        };
    }
    const room = o.room orelse return small;
    if (o.max_pixels == null) for (steps) |s| {
        if (tokensOf(ones, tok) <= room) break;
        for (ones) |*one| {
            if (one.gh * one.gw > s * tok and try one.shrink(P, s * tok * P * P)) small = .room;
        }
    };
    // past the context whatever is done: refused before any pixel is held
    if (tokensOf(ones, tok) > room +| reply_reserve) return error.ContextTooLong;
    return small;
}

fn tokensOf(ones: []const One, tok: usize) usize {
    var n: usize = 0;
    for (ones) |x| n += x.gh * x.gw / tok;
    return n;
}

/// Image tokens the plan's images become.
pub fn tokens(p: Plan, v: *const vision.Vision) usize {
    var n: usize = 0;
    for (p.ones) |x| n += x.gh * x.gw / (v.c.merge * v.c.merge);
    return n;
}

/// Encode the planned images and expand each pad.
pub fn run(a: std.mem.Allocator, v: *const vision.Vision, p: *Plan, ids: []const u32, pad: u32, o: Opts) !Out {
    var out_ids: std.ArrayList(u32) = .empty;
    errdefer out_ids.deinit(a);
    const imgs = try a.alloc(Image, p.ones.len);
    errdefer a.free(imgs);
    const store = try a.alloc([]f32, p.ones.len);
    var stored: usize = 0;
    errdefer {
        for (store[0..stored]) |s| a.free(s);
        a.free(store);
    }
    var slow = false;
    // the images not cached, encoded as one batch
    const m = v.c.merge;
    const todo = try a.alloc(vision.Img, p.ones.len);
    defer a.free(todo);
    var nt: usize = 0;
    for (p.ones, store) |*one, *s| {
        if (one.patches.len == 0) {
            s.* = one.emb;
            one.emb = &.{};
        } else {
            s.* = try a.alloc(f32, one.gh / m * (one.gw / m) * v.c.out);
            todo[nt] = .{ .patches = one.patches, .gh = one.gh, .gw = one.gw, .out = s.* };
            nt += 1;
        }
        stored += 1;
    }
    if (nt > 0) {
        const t0 = Gpu.now();
        const path = try v.encodeMany(a, .{ .pool = o.pool, .gpu = o.gpu, .hook = o.hook, .resident = o.resident }, todo[0..nt]);
        const ms = (Gpu.now() - t0) / 1_000_000;
        slow = path == .cpu and o.gpu != null;
        if (o.log) for (todo[0..nt]) |im| std.debug.print("zn: image {d}x{d} patches ({d} tokens) encoded on the {s} in {d} ms{s}\n", .{ im.gh, im.gw, im.gh * im.gw / (m * m), @tagName(path), ms, if (nt > 1) " (one batch)" else "" });
        for (p.ones, store) |one, s| if (one.patches.len > 0) if (o.cache) |c| c.put(one.key, one.gh / m, one.gw / m, s);
    }
    var k: usize = 0;
    for (ids) |t| {
        if (t != pad) {
            try out_ids.append(a, t);
            continue;
        }
        const one = &p.ones[k];
        const h = one.gh / m;
        const w = one.gw / m;
        imgs[k] = .{ .start = out_ids.items.len, .h = h, .w = w, .emb = store[k], .hash = one.hash };
        try out_ids.appendNTimes(a, pad, h * w);
        k += 1;
    }
    return .{ .ids = try out_ids.toOwnedSlice(a), .images = imgs, .store = store, .slow = slow };
}

/// plan and run in one, at the default budget.
pub fn prepare(a: std.mem.Allocator, v: *const vision.Vision, pool: ?*Pool, ids: []const u32, pad: u32, images_b64: []const []const u8) !Out {
    var p = try plan(a, v, ids, pad, images_b64, .{});
    defer p.deinit(a);
    return run(a, v, &p, ids, pad, .{ .pool = pool });
}

/// Standard base64, whitespace (line breaks in pasted data) ignored.
fn decodeBase64(a: std.mem.Allocator, s: []const u8) ![]u8 {
    var clean: std.ArrayList(u8) = .empty;
    defer clean.deinit(a);
    for (s) |ch| if (!std.ascii.isWhitespace(ch)) try clean.append(a, ch);
    const dec = std.base64.standard.Decoder;
    const n = dec.calcSizeForSlice(clean.items) catch return error.InvalidImage;
    const out = try a.alloc(u8, n);
    errdefer a.free(out);
    dec.decode(out, clean.items) catch return error.InvalidImage;
    return out;
}

test "base64 with line breaks decodes; junk is refused" {
    const a = std.testing.allocator;
    const got = try decodeBase64(a, "aGVs\nbG8=");
    defer a.free(got);
    try std.testing.expectEqualStrings("hello", got);
    try std.testing.expectError(error.InvalidImage, decodeBase64(a, "!!!"));
}
