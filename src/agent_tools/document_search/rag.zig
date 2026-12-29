//! Cited folder and ZIP text RAG: line-numbered chunking, safe budget-bounded indexing,
//! and BM25 or cached hybrid BM25 + dense cosine retrieval returning exact `path:start-end` citations.
const std = @import("std");
const zipr = @import("zipr.zig");
const files = @import("../files/files.zig");
const extract = @import("extract.zig");
const beneath = @import("../files/beneath.zig");
const embed = @import("embed.zig");

pub const Mode = enum { bm25, hybrid };

pub const Chunk = struct {
    path: []const u8,
    start_line: usize,
    end_line: usize,
    text: []const u8,
    score: f32 = 0,

    pub fn citation(self: Chunk, a: std.mem.Allocator) ![]u8 {
        if (self.start_line == self.end_line) return std.fmt.allocPrint(a, "{s}:{d}", .{ self.path, self.start_line });
        return std.fmt.allocPrint(a, "{s}:{d}-{d}", .{ self.path, self.start_line, self.end_line });
    }
};

pub const Opts = struct {
    chunk_bytes: usize = 1200,
    max_files: usize = 2000,
    max_entries_tried: usize = 4000,
    max_file_bytes: usize = 4 << 20,
    max_total_bytes: usize = 32 << 20,
    max_depth: usize = 16,
};

pub const SearchResult = struct {
    hits: []Chunk,
    mode: Mode,
};

pub const Budget = struct {
    files_seen: usize = 0,
    entries_tried: usize = 0,
    bytes_seen: usize = 0,
    truncated: bool = false,

    pub fn exhausted(self: Budget, opts: Opts) bool {
        return self.files_seen >= opts.max_files or
            self.entries_tried >= opts.max_entries_tried or
            self.bytes_seen >= opts.max_total_bytes;
    }

    pub fn remaining(self: Budget, opts: Opts) usize {
        if (self.exhausted(opts)) return 0;
        return @min(opts.max_file_bytes, opts.max_total_bytes - self.bytes_seen);
    }

    /// Remaining total bytes for a container (e.g. `.zip`) that may exceed a single file's cap.
    pub fn remainingTotal(self: Budget, opts: Opts) usize {
        if (self.exhausted(opts)) return 0;
        return opts.max_total_bytes - self.bytes_seen;
    }
};

/// Split `text` into line-aligned chunks with exact 1-based inclusive `[start_line, end_line]`.
pub fn chunkLines(a: std.mem.Allocator, path: []const u8, text: []const u8, size: usize, out: *std.ArrayList(Chunk)) !void {
    const step = @max(size, 64);
    var start: usize = 0;
    var line: usize = 1;
    while (start < text.len) {
        var end = @min(text.len, start + step);
        if (end < text.len) {
            if (std.mem.lastIndexOfScalar(u8, text[start..end], '\n')) |nl| {
                if (nl > step / 3) end = start + nl + 1;
            }
            // a hard cut must not split a UTF-8 character (invalid bytes: keep the cut)
            if (end == start + step) {
                var back: usize = 0;
                while (back < 3 and end - back > start + 1 and text[end - back] & 0xC0 == 0x80) back += 1;
                if (text[end - back] & 0xC0 != 0x80) end -= back;
            }
        }
        const slice = text[start..end];
        const nl_total = std.mem.count(u8, slice, "\n");
        if (std.mem.trim(u8, slice, " \t\r\n").len > 0) {
            const trimmed_tail = std.mem.trimEnd(u8, slice, "\n");
            const span_nl = std.mem.count(u8, trimmed_tail, "\n");
            const lead = std.mem.count(u8, slice[0 .. slice.len - std.mem.trimStart(u8, slice, " \t\r\n").len], "\n");
            try out.append(a, .{
                .path = path,
                .start_line = line + lead,
                .end_line = line + span_nl,
                .text = slice,
            });
        }
        line += nl_total;
        start = end;
    }
}

/// Index all text/document entries in an in-memory `.zip` archive with zip-bomb and traversal guards.
pub fn indexZip(a: std.mem.Allocator, io: ?std.Io, zip_bytes: []const u8, prefix: []const u8, opts: Opts, out: *std.ArrayList(Chunk)) !void {
    var budget: Budget = .{};
    try indexZipBudget(a, io, zip_bytes, prefix, opts, &budget, out);
}

pub fn indexZipBudget(a: std.mem.Allocator, io: ?std.Io, zip_bytes: []const u8, prefix: []const u8, opts: Opts, budget: *Budget, out: *std.ArrayList(Chunk)) !void {
    const z = try zipr.Zip.open(a, zip_bytes);
    const bytes_before = budget.bytes_seen;
    for (z.entries) |e| {
        if (budget.exhausted(opts)) {
            budget.truncated = true;
            break;
        }
        budget.entries_tried += 1;
        if (e.name.len == 0 or e.name[e.name.len - 1] == '/') continue;
        const clean = files.cleanPath(a, e.name) catch continue;
        if (shouldSkipPath(clean) or isBinaryExt(clean)) continue;

        const room = budget.remaining(opts);
        if (room == 0) {
            budget.truncated = true;
            break;
        }

        // scratch arena per entry so failed/oversized inflates do not accumulate in `a`
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const sa = scratch.allocator();

        const raw = z.read(sa, e, room) catch |re| {
            // an over-limit entry did `room` bytes of work; a corrupt one is charged its packed size, but
            // never next to nothing: many entries can point at one small stream that inflates far
            budget.bytes_seen +|= if (re == error.TooLarge) room else @min(room, @max(e.csize, room / 64, 1));
            budget.truncated = true;
            continue;
        };
        budget.files_seen += 1;

        var too_large = false;
        const text = extractTextSafe(sa, io, clean, raw, room, &too_large) orelse {
            budget.bytes_seen +|= if (too_large) room else raw.len;
            if (too_large) budget.truncated = true;
            continue;
        };
        budget.bytes_seen +|= @max(raw.len, text.len);
        const kept = try a.dupe(u8, text);
        const disp = if (prefix.len > 0) try std.fmt.allocPrint(a, "{s}/{s}", .{ prefix, clean }) else clean;
        try chunkLines(a, disp, kept, opts.chunk_bytes, out);
    }
    // an empty or binary-only zip still consumes its compressed size so it cannot bypass the budget
    if (budget.bytes_seen == bytes_before and zip_bytes.len > 0) {
        budget.bytes_seen +|= @min(zip_bytes.len, budget.remainingTotal(opts));
    }
}

/// Safely index a local directory tree: never follows symlinks and confines reads via `beneath`.
pub fn indexDir(a: std.mem.Allocator, io: std.Io, root_path: []const u8, skip_paths: []const []const u8, opts: Opts, out: *std.ArrayList(Chunk)) !void {
    var budget: Budget = .{};
    return indexDirSubBudget(a, io, root_path, "", skip_paths, opts, &budget, out);
}

pub fn indexDirSubBudget(a: std.mem.Allocator, io: std.Io, root_path: []const u8, subdir: []const u8, skip_paths: []const []const u8, opts: Opts, budget: *Budget, out: *std.ArrayList(Chunk)) !void {
    var root = try std.Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true });
    defer root.close(io);
    if (subdir.len == 0) {
        return walkDir(a, io, root, root, "", 0, skip_paths, opts, budget, out);
    }
    const clean = try files.cleanPath(a, subdir);
    if (!isSafeSubdir(clean)) return error.BadPath;
    var cur = root;
    var owned = false;
    defer if (owned) cur.close(io);
    var it = std.mem.splitScalar(u8, clean, '/');
    while (it.next()) |seg| {
        if (seg.len == 0) continue;
        const next = try cur.openDir(io, seg, .{ .iterate = true, .follow_symlinks = false });
        if (owned) cur.close(io);
        cur = next;
        owned = true;
    }
    try walkDir(a, io, root, cur, clean, 0, skip_paths, opts, budget, out);
}

/// Reject drive letters, NTFS alternate data streams, and Windows reserved device names.
pub fn isSafeSubdir(clean: []const u8) bool {
    if (std.mem.indexOfScalar(u8, clean, ':') != null) return false;
    var it = std.mem.splitScalar(u8, clean, '/');
    while (it.next()) |seg| {
        if (seg.len == 0) continue;
        const stem = std.mem.sliceTo(seg, '.');
        if (isReservedWinName(stem)) return false;
    }
    return true;
}

fn isReservedWinName(s: []const u8) bool {
    const names = [_][]const u8{
        "CON",  "PRN",  "AUX",  "NUL",
        "COM1", "COM2", "COM3", "COM4",
        "COM5", "COM6", "COM7", "COM8",
        "COM9", "LPT1", "LPT2", "LPT3",
        "LPT4", "LPT5", "LPT6", "LPT7",
        "LPT8", "LPT9",
    };
    for (names) |n| if (std.ascii.eqlIgnoreCase(s, n)) return true;
    return false;
}

fn walkDir(
    a: std.mem.Allocator,
    io: std.Io,
    root: std.Io.Dir,
    cur: std.Io.Dir,
    rel_prefix: []const u8,
    depth: usize,
    skip_paths: []const []const u8,
    opts: Opts,
    budget: *Budget,
    out: *std.ArrayList(Chunk),
) !void {
    if (depth > opts.max_depth) {
        budget.truncated = true;
        return;
    }
    if (budget.exhausted(opts)) {
        budget.truncated = true;
        return;
    }
    var it = cur.iterate();
    while (try it.next(io)) |entry| {
        if (budget.exhausted(opts)) {
            budget.truncated = true;
            break;
        }
        budget.entries_tried += 1;
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        var kind = entry.kind;
        if (kind == .unknown) {
            // filesystems that return DT_UNKNOWN (e.g. some NFS/FUSE mounts): stat without following symlinks
            const st = cur.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
            kind = st.kind;
        }
        if (kind == .directory) {
            if (shouldSkipDir(entry.name)) continue;
            const sub_rel = if (rel_prefix.len > 0) try std.fmt.allocPrint(a, "{s}/{s}", .{ rel_prefix, entry.name }) else try a.dupe(u8, entry.name);
            var sub = cur.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch continue;
            defer sub.close(io);
            try walkDir(a, io, root, sub, sub_rel, depth + 1, skip_paths, opts, budget, out);
            continue;
        }
        if (kind != .file) continue;

        const rel = if (rel_prefix.len > 0) try std.fmt.allocPrint(a, "{s}/{s}", .{ rel_prefix, entry.name }) else try a.dupe(u8, entry.name);
        if (inList(skip_paths, rel)) continue;

        if (std.ascii.endsWithIgnoreCase(entry.name, ".zip")) {
            const zip_room = budget.remainingTotal(opts);
            if (zip_room == 0) {
                budget.truncated = true;
                break;
            }
            var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer scratch.deinit();
            const raw = readBeneath(scratch.allocator(), io, root, rel, zip_room) catch {
                budget.bytes_seen +|= zip_room;
                budget.truncated = true;
                continue;
            };
            indexZipBudget(a, io, raw, rel, opts, budget, out) catch {
                budget.bytes_seen +|= raw.len;
            };
            continue;
        }
        if (isBinaryExt(entry.name)) continue;

        const room = budget.remaining(opts);
        if (room == 0) {
            budget.truncated = true;
            break;
        }

        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const sa = scratch.allocator();

        const raw = readBeneath(sa, io, root, rel, room) catch {
            budget.bytes_seen +|= room;
            budget.truncated = true;
            continue;
        };
        budget.files_seen += 1;

        var too_large = false;
        const text = extractTextSafe(sa, io, rel, raw, room, &too_large) orelse {
            budget.bytes_seen +|= if (too_large) room else raw.len;
            if (too_large) budget.truncated = true;
            continue;
        };
        budget.bytes_seen +|= @max(raw.len, text.len);
        const kept = try a.dupe(u8, text);
        try chunkLines(a, rel, kept, opts.chunk_bytes, out);
    }
}

fn readBeneath(a: std.mem.Allocator, io: std.Io, root: std.Io.Dir, rel: []const u8, limit: usize) ![]u8 {
    const f = try beneath.openRead(io, root, rel);
    defer f.close(io);
    var buf: [4096]u8 = undefined;
    var r = f.reader(io, &buf);
    return r.interface.allocRemaining(a, .limited(limit)) catch |e| switch (e) {
        error.StreamTooLong => error.TooLarge,
        else => e,
    };
}

fn extractTextSafe(a: std.mem.Allocator, io: ?std.Io, name: []const u8, raw: []const u8, room: usize, too_large: *bool) ?[]const u8 {
    if (raw.len == 0) return null;
    const is_docx = std.ascii.endsWithIgnoreCase(name, ".docx");
    const is_pdf = std.ascii.endsWithIgnoreCase(name, ".pdf") or std.mem.startsWith(u8, raw, "%PDF");
    if (!is_docx and !is_pdf and std.mem.indexOfScalar(u8, raw[0..@min(raw.len, 8192)], 0) != null) return null;
    const text = extract.textLimited(a, io, name, raw, null, room) catch |e| {
        if (e == error.TooLarge) too_large.* = true;
        return null;
    };
    if (text.len == 0) return null;
    if (text.len > room) {
        too_large.* = true;
        return null;
    }
    return text;
}

fn inList(list: []const []const u8, item: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, item)) return true;
    return false;
}

fn shouldSkipDir(name: []const u8) bool {
    const skip = [_][]const u8{ ".git", "node_modules", ".zig-cache", "zig-out", "target", "__pycache__", "__MACOSX" };
    for (skip) |s| if (std.mem.eql(u8, name, s)) return true;
    return false;
}

fn shouldSkipPath(rel: []const u8) bool {
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |seg| {
        if (seg.len > 0 and (seg[0] == '.' or shouldSkipDir(seg))) return true;
    }
    return false;
}

fn isBinaryExt(name: []const u8) bool {
    const exts = [_][]const u8{
        ".png", ".jpg", ".jpeg",  ".gif",         ".webp", ".ico",  ".bmp",   ".svg",
        ".mp3", ".mp4", ".wav",   ".ogg",         ".mov",  ".avi",  ".mkv",   ".o",
        ".a",   ".so",  ".dylib", ".dll",         ".exe",  ".wasm", ".class", ".pyc",
        ".spv", ".ptx", ".cubin", ".safetensors", ".gguf", ".bin",  ".zir",   ".tar",
        ".gz",  ".xz",  ".bz2",   ".zst",         ".7z",
    };
    for (exts) |ext| if (std.ascii.endsWithIgnoreCase(name, ext)) return true;
    return false;
}

const max_query_terms: usize = 64;

fn isWordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c >= 0x80;
}

/// Extract up to `max_query_terms` unique lowercased query terms and their index map.
fn queryTerms(a: std.mem.Allocator, s: []const u8, map: *std.StringHashMapUnmanaged(usize)) !usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < s.len and count < max_query_terms) {
        while (i < s.len and !isWordByte(s[i])) i += 1;
        const b = i;
        while (i < s.len and isWordByte(s[i])) i += 1;
        if (i == b) break;
        const low = try std.ascii.allocLowerString(a, s[b..i]);
        const gop = try map.getOrPut(a, low);
        if (!gop.found_existing) {
            gop.value_ptr.* = count;
            count += 1;
        }
    }
    return count;
}

// Bounded, thread-safe embedding cache keyed by (model ptr, content hash, dim) so repeated
// hybrid RAG queries over a repo or ZIP avoid re-embedding unchanged chunks.
const cache_cap: usize = 512;
const max_cached_dim: usize = 1024;
const CacheEntry = struct {
    used: bool = false,
    key: u64 = 0,
    dim: u16 = 0,
    vec: [max_cached_dim]f32 = undefined,
};
var emb_cache_lock: std.atomic.Mutex = .unlocked;
var emb_cache: ?*[cache_cap]CacheEntry = null; // 2 MB, from the first chunk on
var emb_cache_next: usize = 0;

fn cacheKey(model: *const embed.Model, text: []const u8) u64 {
    var h = std.hash.Wyhash.init(@intFromPtr(model));
    h.update(text);
    return h.final();
}

fn embedChunkCached(a: std.mem.Allocator, model: *const embed.Model, text: []const u8) ![]f32 {
    const dim = model.cfg.hidden_size;
    if (dim <= max_cached_dim) {
        const key = cacheKey(model, text);
        while (!emb_cache_lock.tryLock()) std.atomic.spinLoopHint();
        if (emb_cache) |all| for (all) |*e| {
            if (e.used and e.key == key and e.dim == dim) {
                const copy = a.alloc(f32, dim) catch {
                    emb_cache_lock.unlock();
                    return error.OutOfMemory;
                };
                @memcpy(copy, e.vec[0..dim]);
                emb_cache_lock.unlock();
                return copy;
            }
        };
        emb_cache_lock.unlock();

        const res = try model.embedText(a, text, null);
        while (!emb_cache_lock.tryLock()) std.atomic.spinLoopHint();
        defer emb_cache_lock.unlock();
        if (emb_cache == null) {
            const all = std.heap.page_allocator.create([cache_cap]CacheEntry) catch return res.vec; // only not kept
            for (all) |*e| e.used = false;
            emb_cache = all;
        }
        const slot = &emb_cache.?[emb_cache_next % cache_cap];
        emb_cache_next +%= 1;
        slot.used = true;
        slot.key = key;
        slot.dim = @intCast(dim);
        @memcpy(slot.vec[0..dim], res.vec);
        return res.vec;
    }
    return (try model.embedText(a, text, null)).vec;
}

/// Rank `list` for `query`, returning up to `k` hits. Uses BM25 always and upgrades to
/// cached hybrid BM25 + dense cosine (RRF) when `embed_model` is provided.
pub fn search(a: std.mem.Allocator, list: []Chunk, query: []const u8, k: usize, embed_model: ?*const embed.Model) !SearchResult {
    return searchCtl(a, list, query, k, embed_model, .{});
}

/// Limits for the dense half: a taken gate, a passed deadline or a cancel gives plain BM25.
pub const Ctl = struct {
    io: ?std.Io = null,
    cancel: ?*const std.atomic.Value(bool) = null,
    budget_ns: i64 = 30 * std.time.ns_per_s,

    fn stop(self: Ctl, t0: ?i64) bool {
        if (self.cancel) |c| if (c.load(.acquire)) return true;
        const t = t0 orelse return false;
        return nowNs(self.io.?) - t >= self.budget_ns;
    }
};

fn nowNs(io: std.Io) i64 {
    return @intCast(@min(std.Io.Clock.awake.now(io).nanoseconds, std.math.maxInt(i64)));
}

fn bm25Only(list: []Chunk, bm_scores: []const f32, k: usize) SearchResult {
    for (list, bm_scores) |*c, s| c.score = s;
    std.mem.sort(Chunk, list, {}, struct {
        fn gt(_: void, x: Chunk, y: Chunk) bool {
            return x.score > y.score;
        }
    }.gt);
    var m: usize = 0;
    while (m < @min(k, list.len) and list[m].score > 0) m += 1;
    return .{ .hits = list[0..m], .mode = .bm25 };
}

pub fn searchCtl(a: std.mem.Allocator, list: []Chunk, query: []const u8, k: usize, embed_model: ?*const embed.Model, ctl: Ctl) !SearchResult {
    if (list.len == 0 or k == 0) return .{ .hits = &.{}, .mode = .bm25 };
    var q_map: std.StringHashMapUnmanaged(usize) = .empty;
    const nq = try queryTerms(a, query, &q_map);

    const bm_scores = try a.alloc(f32, list.len);
    @memset(bm_scores, 0);
    if (nq > 0) {
        // single streaming pass per chunk with stack lowercasing avoids per-word heap allocations
        // and keeps BM25 O(corpus_bytes) regardless of query length
        const doc_lens = try a.alloc(usize, list.len);
        const df = try a.alloc(u32, nq);
        @memset(df, 0);
        const tfs = try a.alloc(u32, list.len * nq);
        @memset(tfs, 0);

        var total: usize = 0;
        var low_buf: [128]u8 = undefined;
        for (list, 0..) |c, ci| {
            const row_tf = tfs[ci * nq ..][0..nq];
            var dl: usize = 0;
            var i: usize = 0;
            while (i < c.text.len) {
                while (i < c.text.len and !isWordByte(c.text[i])) i += 1;
                const b = i;
                while (i < c.text.len and isWordByte(c.text[i])) i += 1;
                if (i == b) break;
                dl += 1;
                const w = c.text[b..i];
                const ti_opt: ?usize = if (w.len <= low_buf.len) blk: {
                    for (w, 0..) |ch, wi| low_buf[wi] = std.ascii.toLower(ch);
                    break :blk q_map.get(low_buf[0..w.len]);
                } else blk: {
                    const tmp = try std.ascii.allocLowerString(a, w);
                    break :blk q_map.get(tmp);
                };
                if (ti_opt) |ti| {
                    if (row_tf[ti] == 0) df[ti] += 1;
                    row_tf[ti] +|= 1;
                }
            }
            doc_lens[ci] = dl;
            total += dl;
        }
        const avg = @as(f32, @floatFromInt(total)) / @as(f32, @floatFromInt(list.len));
        const n: f32 = @floatFromInt(list.len);
        for (0..nq) |ti| {
            if (df[ti] == 0) continue;
            const df_f: f32 = @floatFromInt(df[ti]);
            const idf = @log(1 + (n - df_f + 0.5) / (df_f + 0.5));
            for (0..list.len) |ci| {
                const tf_u = tfs[ci * nq + ti];
                if (tf_u == 0) continue;
                const tf: f32 = @floatFromInt(tf_u);
                const len: f32 = @floatFromInt(doc_lens[ci]);
                bm_scores[ci] += idf * tf * 2.2 / (tf + 1.2 * (0.25 + 0.75 * len / @max(avg, 1)));
            }
        }
    }

    if (embed_model == null) return bm25Only(list, bm_scores, k);
    // one embedding job at a time; a busy gate or a cancelled caller gets BM25
    if (ctl.stop(null) or !embed.tryAcquire()) return bm25Only(list, bm_scores, k);
    defer embed.release();
    const t0: ?i64 = if (ctl.io) |io| nowNs(io) else null;

    const model = embed_model.?;
    const q_emb = try model.embedText(a, query, null);

    const order = try a.alloc(usize, list.len);
    for (order, 0..) |*o, i| o.* = i;
    std.mem.sort(usize, order, bm_scores, struct {
        fn gt(sc: []const f32, x: usize, y: usize) bool {
            return sc[x] > sc[y];
        }
    }.gt);

    // Embed up to 256 chunks (with cache): top BM25 hits plus evenly strided chunks across
    // the full corpus so pure semantic queries with zero lexical overlap still reach later files.
    const dense_cap: usize = @min(list.len, 256);
    var cand_list: std.ArrayList(usize) = .empty;
    var seen = try a.alloc(bool, list.len);
    @memset(seen, false);
    const bm_take = @min(list.len, 64);
    for (order[0..bm_take]) |idx| {
        if (bm_scores[idx] <= 0) break;
        seen[idx] = true;
        try cand_list.append(a, idx);
    }
    if (cand_list.items.len < dense_cap) {
        const need = dense_cap - cand_list.items.len;
        const stride = @max(1, list.len / need);
        var pos: usize = 0;
        while (pos < list.len and cand_list.items.len < dense_cap) : (pos += stride) {
            if (!seen[pos]) {
                seen[pos] = true;
                try cand_list.append(a, pos);
            }
        }
        pos = 0;
        while (pos < list.len and cand_list.items.len < dense_cap) : (pos += 1) {
            if (!seen[pos]) {
                seen[pos] = true;
                try cand_list.append(a, pos);
            }
        }
    }
    const cands = cand_list.items;

    const dense_scores = try a.alloc(f32, cands.len);
    const dense_order = try a.alloc(usize, cands.len);
    for (cands, 0..) |idx, ci| {
        if (ctl.stop(t0)) return bm25Only(list, bm_scores, k);
        const ce = try embedChunkCached(a, model, list[idx].text);
        dense_scores[ci] = embed.cosine(q_emb.vec, ce);
        dense_order[ci] = ci;
    }
    std.mem.sort(usize, dense_order, dense_scores, struct {
        fn gt(sc: []const f32, x: usize, y: usize) bool {
            return sc[x] > sc[y];
        }
    }.gt);

    const dense_rank = try a.alloc(usize, cands.len);
    for (dense_order, 0..) |ci, rank| dense_rank[ci] = rank;

    const bm_rank_of = try a.alloc(usize, list.len);
    for (order, 0..) |idx, r| bm_rank_of[idx] = r;

    for (list) |*c| c.score = 0;
    const rrf_k: f32 = 60.0;
    var dense_used = false;
    for (cands, 0..) |idx, ci| {
        const bm = bm_scores[idx];
        const ds = dense_scores[ci];
        var combined: f32 = 0;
        if (bm > 0) combined += 1.0 / (rrf_k + @as(f32, @floatFromInt(bm_rank_of[idx] + 1)));
        if (ds > 0.05) {
            dense_used = true;
            combined += (1.0 / (rrf_k + @as(f32, @floatFromInt(dense_rank[ci] + 1)))) * (0.5 + 0.5 * @min(ds, 1.0));
        }
        list[idx].score = combined;
    }

    std.mem.sort(Chunk, list, {}, struct {
        fn gt(_: void, x: Chunk, y: Chunk) bool {
            return x.score > y.score;
        }
    }.gt);
    var m: usize = 0;
    while (m < @min(k, list.len) and list[m].score > 0) m += 1;
    return .{ .hits = list[0..m], .mode = if (dense_used) .hybrid else .bm25 };
}

/// Build a valid uncompressed (stored, method 0) ZIP archive in memory (for tests).
pub fn buildTestZip(a: std.mem.Allocator, entries: []const struct { name: []const u8, body: []const u8 }) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var cd: std.ArrayList(u8) = .empty;
    for (entries) |e| {
        const off: u32 = @intCast(out.items.len);
        const crc = std.hash.Crc32.hash(e.body);
        const sz: u32 = @intCast(e.body.len);
        const nlen: u16 = @intCast(e.name.len);

        // local file header
        try out.appendSlice(a, "PK\x03\x04");
        try appendU16(a, &out, 20);
        try appendU16(a, &out, 0);
        try appendU16(a, &out, 0); // stored
        try appendU16(a, &out, 0);
        try appendU16(a, &out, 0);
        try appendU32(a, &out, crc);
        try appendU32(a, &out, sz);
        try appendU32(a, &out, sz);
        try appendU16(a, &out, nlen);
        try appendU16(a, &out, 0);
        try out.appendSlice(a, e.name);
        try out.appendSlice(a, e.body);

        // central directory entry
        try cd.appendSlice(a, "PK\x01\x02");
        try appendU16(a, &cd, 20);
        try appendU16(a, &cd, 20);
        try appendU16(a, &cd, 0);
        try appendU16(a, &cd, 0);
        try appendU16(a, &cd, 0);
        try appendU16(a, &cd, 0);
        try appendU32(a, &cd, crc);
        try appendU32(a, &cd, sz);
        try appendU32(a, &cd, sz);
        try appendU16(a, &cd, nlen);
        try appendU16(a, &cd, 0);
        try appendU16(a, &cd, 0);
        try appendU16(a, &cd, 0);
        try appendU16(a, &cd, 0);
        try appendU32(a, &cd, 0);
        try appendU32(a, &cd, off);
        try cd.appendSlice(a, e.name);
    }
    const cd_off: u32 = @intCast(out.items.len);
    const cd_sz: u32 = @intCast(cd.items.len);
    try out.appendSlice(a, cd.items);
    // end of central directory
    try out.appendSlice(a, "PK\x05\x06");
    try appendU16(a, &out, 0);
    try appendU16(a, &out, 0);
    try appendU16(a, &out, @intCast(entries.len));
    try appendU16(a, &out, @intCast(entries.len));
    try appendU32(a, &out, cd_sz);
    try appendU32(a, &out, cd_off);
    try appendU16(a, &out, 0);
    return out.items;
}

fn appendU16(a: std.mem.Allocator, list: *std.ArrayList(u8), v: u16) !void {
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, v, .little);
    try list.appendSlice(a, &b);
}

fn appendU32(a: std.mem.Allocator, list: *std.ArrayList(u8), v: u32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .little);
    try list.appendSlice(a, &b);
}

test {
    _ = @import("rag_test.zig");
}
