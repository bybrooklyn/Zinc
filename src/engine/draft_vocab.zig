//! The MTP head's draft vocabulary: drafts are the argmax over a fixed subset (32K of 248K
//! tokens, an eighth of the lm_head's reads); verification still sees every token, so output
//! is unchanged. Chosen by count over text, then by id (BPE ids follow merge order, roughly
//! frequency); the tokenizer's added tokens always. Side file `<head>.vocab`: "ZDV1", u32 n,
//! then n u32 ids, ascending, little-endian.
const std = @import("std");

pub const default_n = 32768;

/// Each id's count in `tokens`.
pub fn count(a: std.mem.Allocator, vocab: usize, tokens: []const u32) ![]u32 {
    const c = try a.alloc(u32, vocab);
    @memset(c, 0);
    for (tokens) |t| if (t < vocab) {
        c[t] +|= 1;
    };
    return c;
}

/// n ids (at most vocab): `always`, then by count (most first), ties and the rest by id.
pub fn build(a: std.mem.Allocator, vocab: usize, n_want: usize, counts: ?[]const u32, always: []const u32) ![]u32 {
    const n = @min(n_want, vocab);
    const order = try a.alloc(u32, vocab);
    defer a.free(order);
    for (order, 0..) |*o, i| o.* = @intCast(i);
    const Ctx = struct {
        c: ?[]const u32,
        fn less(ctx: @This(), x: u32, y: u32) bool {
            if (ctx.c) |c| if (c[x] != c[y]) return c[x] > c[y];
            return x < y;
        }
    };
    if (counts != null) std.sort.pdq(u32, order, Ctx{ .c = counts }, Ctx.less);
    var pick = try std.DynamicBitSet.initEmpty(a, vocab);
    defer pick.deinit();
    var k: usize = 0;
    for (always) |t| if (t < vocab and k < n and !pick.isSet(t)) {
        pick.set(t);
        k += 1;
    };
    for (order) |t| {
        if (k == n) break;
        if (pick.isSet(t)) continue;
        pick.set(t);
        k += 1;
    }
    const out = try a.alloc(u32, n);
    var it = pick.iterator(.{});
    var i: usize = 0;
    while (it.next()) |t| : (i += 1) out[i] = @intCast(t);
    return out;
}

pub fn sidePath(a: std.mem.Allocator, head: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{s}.vocab", .{head});
}

pub fn save(io: std.Io, path: []const u8, ids: []const u32) !void {
    const tmp_path = try std.fmt.allocPrint(std.heap.page_allocator, "{s}.tmp", .{path});
    defer std.heap.page_allocator.free(tmp_path);
    const f = try std.Io.Dir.cwd().createFile(io, tmp_path, .{ .truncate = true });
    {
        defer f.close(io);
        var buf: [1 << 14]u8 = undefined;
        var w = f.writer(io, &buf);
        try w.interface.writeAll("ZDV1");
        try w.interface.writeInt(u32, @intCast(ids.len), .little);
        for (ids) |t| try w.interface.writeInt(u32, t, .little);
        try w.interface.flush();
    }
    try std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), path, io);
}

/// The ids in `path`, or null if there is no such file.
pub fn load(io: std.Io, a: std.mem.Allocator, path: []const u8, vocab: usize) !?[]u32 {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(4 * vocab + 8)) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return e,
    };
    defer a.free(bytes);
    if (bytes.len < 8 or !std.mem.eql(u8, bytes[0..4], "ZDV1")) return error.BadDraftVocab;
    const n = std.mem.readInt(u32, bytes[4..8], .little);
    if (n == 0 or bytes.len != 8 + 4 * @as(usize, n)) return error.BadDraftVocab;
    const ids = try a.alloc(u32, n);
    errdefer a.free(ids);
    for (ids, 0..) |*t, i| {
        t.* = std.mem.readInt(u32, bytes[8 + 4 * i ..][0..4], .little);
        if (t.* >= vocab or (i > 0 and t.* <= ids[i - 1])) return error.BadDraftVocab;
    }
    return ids;
}

/// Position of each id in `ids` (or null): maps targets into the subset.
pub fn index(a: std.mem.Allocator, vocab: usize, ids: []const u32) ![]?u32 {
    const m = try a.alloc(?u32, vocab);
    @memset(m, null);
    for (ids, 0..) |t, i| m[t] = @intCast(i);
    return m;
}

const tt = std.testing;

test "draft vocab: added tokens, then by count, then by id; saved and loaded" {
    const a = tt.allocator;
    const counts = try count(a, 10, &.{ 7, 7, 7, 3, 3, 9 });
    defer a.free(counts);
    const ids = try build(a, 10, 5, counts, &.{8});
    defer a.free(ids);
    try tt.expectEqualSlices(u32, &.{ 0, 3, 7, 8, 9 }, ids);
    const plain = try build(a, 10, 3, null, &.{9});
    defer a.free(plain);
    try tt.expectEqualSlices(u32, &.{ 0, 1, 9 }, plain);
    const all = try build(a, 4, 99, null, &.{});
    defer a.free(all);
    try tt.expectEqual(4, all.len);

    var tmp = tt.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ tt.TmpDir.parent_dir_path, tmp.sub_path });
    defer a.free(dir);
    const h = try std.fmt.allocPrint(a, "{s}/h", .{dir});
    defer a.free(h);
    const p = try sidePath(a, h);
    defer a.free(p);
    try save(tt.io, p, ids);
    const back = (try load(tt.io, a, p, 10)).?;
    defer a.free(back);
    try tt.expectEqualSlices(u32, ids, back);
    try tt.expectError(error.BadDraftVocab, load(tt.io, a, p, 9));
    try tt.expectEqual(null, try load(tt.io, a, "/nonexistent/zz.vocab", 10));
}

test "draft vocab: build keeps the smallest ids on ties; always clamps to n and skips junk" {
    const a = tt.allocator;
    const counts = [_]u32{ 5, 5, 5, 0, 9 };
    const ids = try build(a, 5, 3, &counts, &.{ 4, 4, 999, 2 });
    defer a.free(ids);
    try tt.expectEqualSlices(u32, &.{ 0, 2, 4 }, ids); // always {4,2}, then the lowest tied id 0 of the 5s
    const none = try build(a, 5, 0, null, &.{1});
    defer a.free(none);
    try tt.expectEqual(@as(usize, 0), none.len);
    const empty_vocab = try build(a, 0, 5, null, &.{});
    defer a.free(empty_vocab);
    try tt.expectEqual(@as(usize, 0), empty_vocab.len);
}

test "draft vocab: load refuses short, unsorted and trailing files; index maps ids to positions" {
    const a = tt.allocator;
    var tmp = tt.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ tt.TmpDir.parent_dir_path, tmp.sub_path });
    defer a.free(dir);
    const p = try std.fmt.allocPrint(a, "{s}/v", .{dir});
    defer a.free(p);
    const put = struct {
        fn f(io: std.Io, path: []const u8, magic: []const u8, ids: []const u32, extra: usize) !void {
            const b = try std.heap.page_allocator.alloc(u8, 8 + 4 * ids.len + extra);
            defer std.heap.page_allocator.free(b);
            @memcpy(b[0..4], magic);
            std.mem.writeInt(u32, b[4..8], @intCast(ids.len), .little);
            for (ids, 0..) |t, i| std.mem.writeInt(u32, b[8 + 4 * i ..][0..4], t, .little);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = b });
        }
    }.f;
    const cwd = std.Io.Dir.cwd();
    try put(tt.io, p, "ZDV1", &.{ 1, 3 }, 0);
    const back = (try load(tt.io, a, p, 4)).?;
    defer a.free(back);
    try tt.expectEqualSlices(u32, &.{ 1, 3 }, back);
    try put(tt.io, p, "ZDV1", &.{ 3, 1 }, 0);
    try tt.expectError(error.BadDraftVocab, load(tt.io, a, p, 4)); // not ascending
    try put(tt.io, p, "ZDV1", &.{ 1, 1 }, 0);
    try tt.expectError(error.BadDraftVocab, load(tt.io, a, p, 4)); // duplicate
    try put(tt.io, p, "ZDV1", &.{ 1, 4 }, 0);
    try tt.expectError(error.BadDraftVocab, load(tt.io, a, p, 4)); // id == vocab
    try put(tt.io, p, "ZZZZ", &.{ 1, 3 }, 0);
    try tt.expectError(error.BadDraftVocab, load(tt.io, a, p, 4)); // bad magic
    try put(tt.io, p, "ZDV1", &.{ 1, 3 }, 4);
    try tt.expectError(error.BadDraftVocab, load(tt.io, a, p, 4)); // trailing bytes
    try cwd.writeFile(tt.io, .{ .sub_path = p, .data = "ZDV" });
    try tt.expectError(error.BadDraftVocab, load(tt.io, a, p, 4)); // truncated header
    try put(tt.io, p, "ZDV1", &.{}, 0);
    try tt.expectError(error.BadDraftVocab, load(tt.io, a, p, 4)); // n == 0
    const m = try index(a, 5, &.{ 1, 3 });
    defer a.free(m);
    try tt.expectEqual(@as(?u32, null), m[0]);
    try tt.expectEqual(@as(?u32, 0), m[1]);
    try tt.expectEqual(@as(?u32, 1), m[3]);
    try tt.expectEqual(@as(?u32, null), m[4]);
}

test "draft vocab: count saturates instead of wrapping" {
    const a = tt.allocator;
    const c = try count(a, 3, &.{ 0, 9, 0, 2 });
    defer a.free(c);
    try tt.expectEqualSlices(u32, &.{ 2, 0, 1 }, c); // id 9 is out of range, skipped
}
