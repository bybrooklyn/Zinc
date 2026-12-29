//! The byte-level BPE tokenizer: loads tokenizer.json, encodes and decodes.
const std = @import("std");
const ascii = @import("ascii.zig");
const pretok = @import("pretok.zig");
const ctl = @import("ctl.zig");

/// Exact GPT-2 / Qwen2-4 byte-to-Unicode table (256 bytes -> UTF-8 strings).
/// Maps space (0x20) -> 'Ġ' (U+0120), newline (0x0A) -> 'Ċ' (U+010A), etc.
const ByteUnicodeTable = struct {
    codepoints: [256]u21,

    fn init() ByteUnicodeTable {
        @setEvalBranchQuota(10000);
        var present: [256]bool = @splat(false);
        var cps: [256]u21 = @splat(0);
        var b: usize = 33;
        while (b <= 126) : (b += 1) {
            present[b] = true;
            cps[b] = @intCast(b);
        }
        b = 161;
        while (b <= 172) : (b += 1) {
            present[b] = true;
            cps[b] = @intCast(b);
        }
        b = 174;
        while (b <= 255) : (b += 1) {
            present[b] = true;
            cps[b] = @intCast(b);
        }
        var next_cp: u21 = 256;
        for (0..256) |i| {
            if (!present[i]) {
                cps[i] = next_cp;
                next_cp += 1;
            }
        }
        return .{ .codepoints = cps };
    }
};

pub const byte_unicode = ByteUnicodeTable.init();

pub const rev_table: [324]?u8 = blk: {
    @setEvalBranchQuota(10000);
    var t: [324]?u8 = @splat(null);
    for (byte_unicode.codepoints, 0..) |cp, i| t[cp] = @intCast(i);
    break :blk t;
};

pub fn unicodeToByte(cp: u21) ?u8 {
    return if (cp < rev_table.len) rev_table[cp] else null;
}

/// A merge's list position (its priority) and the token it makes.
pub const Merge = struct { rank: u32, id: u32 };

/// Pure-Zig byte-level BPE tokenizer supporting real Hugging Face Qwen4 `tokenizer.json`
/// (including GPT-2 byte-level unicode mapping Ġ/Ċ and exact special tokens).
pub const Tokenizer = struct {
    id_to_bytes: [][]u8,
    bytes_to_id: std.StringHashMap(u32),
    merges: std.AutoHashMap(u64, Merge), // (left << 32) | right -> its list position and merged id
    special_to_id: std.StringHashMap(u32),
    byte_level_unicode: bool = false,
    ignore_merges: bool = false,
    allocator: std.mem.Allocator,

    /// Whether `id` is one of ctl.tags as an added token: what a marked decode marks.
    /// By content, as appendDecodedToken tells added tokens.
    pub fn isCtl(self: *const Tokenizer, id: u32) bool {
        const raw = self.tokenBytes(id);
        for (ctl.tags) |t| if (std.mem.eql(u8, raw, t)) return self.special_to_id.contains(raw);
        return false;
    }

    pub fn init(alloc: std.mem.Allocator, vocab: []const []const u8, merge_pairs: []const [3]u32, specials: []const struct { []const u8, u32 }) !Tokenizer {
        const id_to_bytes = try alloc.alloc([]u8, vocab.len);
        errdefer alloc.free(id_to_bytes);
        var n_dup: usize = 0;
        errdefer for (id_to_bytes[0..n_dup]) |s| alloc.free(s);
        var bytes_to_id = std.StringHashMap(u32).init(alloc);
        errdefer bytes_to_id.deinit();

        for (vocab, 0..) |tok, i| {
            id_to_bytes[i] = try alloc.dupe(u8, tok);
            n_dup = i + 1;
            try bytes_to_id.put(id_to_bytes[i], @intCast(i));
        }

        var merges = std.AutoHashMap(u64, Merge).init(alloc);
        errdefer merges.deinit();
        for (merge_pairs, 0..) |mp, rank| {
            const key = (@as(u64, mp[0]) << 32) | @as(u64, mp[1]);
            try merges.put(key, .{ .rank = @intCast(rank), .id = mp[2] });
        }

        var special_to_id = std.StringHashMap(u32).init(alloc);
        errdefer {
            var it = special_to_id.keyIterator();
            while (it.next()) |k| alloc.free(k.*);
            special_to_id.deinit();
        }
        for (specials) |sp| {
            const k = try alloc.dupe(u8, sp[0]);
            errdefer alloc.free(k);
            try special_to_id.put(k, sp[1]);
        }

        const is_gpt2 = bytes_to_id.contains("\xC4\xA0"); // 'Ġ' (U+0120)
        return .{
            .id_to_bytes = id_to_bytes,
            .bytes_to_id = bytes_to_id,
            .merges = merges,
            .special_to_id = special_to_id,
            .byte_level_unicode = is_gpt2,
            .allocator = alloc,
        };
    }

    pub fn deinit(self: *Tokenizer) void {
        for (self.id_to_bytes) |s| self.allocator.free(s);
        self.allocator.free(self.id_to_bytes);
        self.bytes_to_id.deinit();
        self.merges.deinit();
        var it = self.special_to_id.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.special_to_id.deinit();
    }

    pub fn tokenBytes(self: *const Tokenizer, id: u32) []const u8 {
        if (id >= self.id_to_bytes.len) return "";
        return self.id_to_bytes[id];
    }

    /// Decode a single token's raw UTF-8 bytes into `out` (reversing GPT-2 Ġ/Ċ mapping if active).
    pub fn appendDecodedToken(self: *const Tokenizer, alloc: std.mem.Allocator, out: *std.ArrayList(u8), id: u32) !void {
        const raw = self.tokenBytes(id);
        if (!self.byte_level_unicode or self.special_to_id.contains(raw)) {
            try out.appendSlice(alloc, raw);
            return;
        }
        var i: usize = 0;
        while (i < raw.len) {
            const seq_len = std.unicode.utf8ByteSequenceLength(raw[i]) catch {
                try out.append(alloc, raw[i]);
                i += 1;
                continue;
            };
            if (i + seq_len > raw.len) {
                try out.appendSlice(alloc, raw[i..]);
                break;
            }
            const cp = std.unicode.utf8Decode(raw[i .. i + seq_len]) catch {
                try out.append(alloc, raw[i]);
                i += 1;
                continue;
            };
            if (unicodeToByte(cp)) |b| {
                try out.append(alloc, b);
            } else {
                try out.appendSlice(alloc, raw[i .. i + seq_len]);
            }
            i += seq_len;
        }
    }

    /// appendDecodedToken for the stream decoder: a control token's text comes after
    /// ctl.mark, and an ordinary token's 0xFF byte (which could start a forged mark) becomes
    /// U+FFFD, what the decoder makes of it anyway.
    pub fn appendDecodedTokenMarked(self: *const Tokenizer, alloc: std.mem.Allocator, out: *std.ArrayList(u8), id: u32) !void {
        if (self.isCtl(id)) {
            try out.appendSlice(alloc, ctl.mark);
            return self.appendDecodedToken(alloc, out, id);
        }
        const start = out.items.len;
        try self.appendDecodedToken(alloc, out, id);
        var i = start;
        while (std.mem.indexOfScalarPos(u8, out.items, i, 0xff)) |at| {
            try out.replaceRange(alloc, at, 1, "\u{fffd}");
            i = at + "\u{fffd}".len;
        }
    }

    /// Build an ascending list of model rows for ASCII output.
    pub fn asciiOutputIds(self: *const Tokenizer, alloc: std.mem.Allocator, vocab_size: usize, eos_id: u32) ![]u32 {
        if (eos_id >= vocab_size) return error.TokenOutOfRange;
        var ids: std.ArrayList(u32) = .empty;
        errdefer ids.deinit(alloc);
        var decoded: std.ArrayList(u8) = .empty;
        defer decoded.deinit(alloc);
        for (0..vocab_size) |i| {
            const id: u32 = @intCast(i);
            if (id == eos_id) {
                // Generation consumes EOS without emitting its text.
                try ids.append(alloc, id);
                continue;
            }
            const raw = self.tokenBytes(id);
            if (raw.len == 0) continue;
            const added = self.special_to_id.contains(raw);
            decoded.clearRetainingCapacity();
            try self.appendDecodedToken(alloc, &decoded, id);
            for (decoded.items) |byte| {
                if (added and byte <= 0x7f) continue;
                switch (byte) {
                    0x20...0x7e, '\n', '\r', '\t' => {},
                    else => break,
                }
            } else try ids.append(alloc, id);
        }
        return ids.toOwnedSlice(alloc);
    }

    pub fn encode(self: *const Tokenizer, alloc: std.mem.Allocator, text: []const u8) ![]u32 {
        return self.encodeRaw(alloc, text, false);
    }

    /// Filter ordinary text after finding control tokens in the original prompt.
    pub fn encodeAscii(self: *const Tokenizer, alloc: std.mem.Allocator, text: []const u8) ![]u32 {
        return self.encodeRaw(alloc, text, true);
    }

    fn encodeRaw(self: *const Tokenizer, alloc: std.mem.Allocator, text: []const u8, ascii_only: bool) ![]u32 {
        @setRuntimeSafety(true);
        var out: std.ArrayList(u32) = .empty;
        errdefer out.deinit(alloc);

        var pos: usize = 0;
        while (pos < text.len) {
            var matched_len: usize = 0;
            var matched_id: u32 = 0;
            var sit = self.special_to_id.iterator();
            while (sit.next()) |entry| {
                const sp = entry.key_ptr.*;
                if (sp.len > matched_len and std.mem.startsWith(u8, text[pos..], sp)) {
                    matched_len = sp.len;
                    matched_id = entry.value_ptr.*;
                }
            }
            if (matched_len > 0) {
                try out.append(alloc, matched_id);
                pos += matched_len;
                continue;
            }

            var end = pos + 1;
            while (end < text.len) : (end += 1) {
                var hits_sp = false;
                var sit2 = self.special_to_id.keyIterator();
                while (sit2.next()) |k| {
                    if (std.mem.startsWith(u8, text[end..], k.*)) {
                        hits_sp = true;
                        break;
                    }
                }
                if (hits_sp) break;
            }
            const chunk = text[pos..end];
            if (ascii_only) {
                const filtered = try ascii.filter(alloc, chunk);
                defer alloc.free(filtered);
                try self.encodeChunk(alloc, filtered, &out);
            } else {
                try self.encodeChunk(alloc, chunk, &out);
            }
            pos = end;
        }
        return out.toOwnedSlice(alloc);
    }

    /// Encode chat segments: control tokens are recognised only in `special` ones.
    pub fn encodeSegments(self: *const Tokenizer, alloc: std.mem.Allocator, segments: anytype) ![]u32 {
        var out: std.ArrayList(u32) = .empty;
        errdefer out.deinit(alloc);
        for (segments) |seg| {
            if (seg.special) {
                const ids = try self.encode(alloc, seg.text);
                defer alloc.free(ids);
                try out.appendSlice(alloc, ids);
            } else try self.encodeChunk(alloc, seg.text, &out);
        }
        return out.toOwnedSlice(alloc);
    }

    /// Ordinary text only (no special tokens), as one segment: the tokenization a
    /// streamed tool result's tail gets, and must match `encodeSegments` with a
    /// single non-special segment.
    pub fn encodeOrdinary(self: *const Tokenizer, alloc: std.mem.Allocator, text: []const u8) ![]u32 {
        var out: std.ArrayList(u32) = .empty;
        errdefer out.deinit(alloc);
        try self.encodeChunk(alloc, text, &out);
        return out.toOwnedSlice(alloc);
    }

    /// Ordinary text, stopped once `already + produced` passes `cap`: the returned
    /// ids are a prefix of the full encoding and `over` says the cap was hit, so a
    /// multi-MB segment costs at most ~8 KiB of BPE work past the cap, not its whole length.
    /// `at`: the bytes of `text` the ids stand for.
    pub fn encodeOrdinaryFrom(self: *const Tokenizer, alloc: std.mem.Allocator, text: []const u8, already: usize, cap: usize) !struct { ids: []u32, over: bool, at: usize } {
        @setRuntimeSafety(true);
        var out: std.ArrayList(u32) = .empty;
        errdefer out.deinit(alloc);
        var i: usize = 0;
        while (i < text.len) {
            const end = pretok.pieceEnd(text, i);
            // One pretok piece can be megabytes (a letter run): past the cap only
            // the token count matters. Encode a bounded front slice of it; more
            // symbols can only merge further, so if the slice alone passes the
            // cap the whole piece does too. Under the cap, encode exactly.
            if (end - i > 8192 and already + out.items.len + 8192 > cap) {
                const before = out.items.len;
                try self.bpePiece(alloc, text[i..][0..8192], &out);
                if (already + out.items.len > cap) return .{ .ids = try out.toOwnedSlice(alloc), .over = true, .at = i + 8192 };
                out.shrinkRetainingCapacity(before);
            }
            try self.bpePiece(alloc, text[i..end], &out);
            i = end;
            if (already + out.items.len > cap) return .{ .ids = try out.toOwnedSlice(alloc), .over = true, .at = i };
        }
        return .{ .ids = try out.toOwnedSlice(alloc), .over = false, .at = i };
    }

    /// The longest prefix of `text[from..]` no continuation can change, as tokens and
    /// the byte end they cover. Ordinary text tokenizes piece by piece (BPE never
    /// crosses a piece), so a piece's tokens are final once its end is forced by the
    /// byte after it; a piece reaching the end of `text` may still grow and stays
    /// uncommitted, as does everything after it. The caller appends more text and
    /// calls again with `from` at the returned end. Special tokens are never
    /// recognised here (the segment is ordinary, as in `encodeSegments`).
    pub fn encodeStable(self: *const Tokenizer, alloc: std.mem.Allocator, from: usize, text: []const u8) !struct { ids: []u32, end: usize } {
        @setRuntimeSafety(true);
        var end = from;
        var i = from;
        // a multi-byte character cut at the end is not a piece boundary yet
        var cut: usize = 0;
        for (1..@min(4, text.len + 1)) |k| {
            const len = std.unicode.utf8ByteSequenceLength(text[text.len - k]) catch continue;
            if (len > k) cut = k;
            break;
        }
        const limit = text.len - cut;
        while (i + 1 < text.len) {
            const e = pretok.pieceEnd(text, i);
            if (e <= i or e >= limit) break; // the last piece may grow with more text
            end = e;
            i = e;
        }
        if (end == from) return .{ .ids = &.{}, .end = from };
        var out: std.ArrayList(u32) = .empty;
        errdefer out.deinit(alloc);
        try self.encodeChunk(alloc, text[from..end], &out);
        return .{ .ids = try out.toOwnedSlice(alloc), .end = end };
    }

    /// Ordinary text: split into pieces, then BPE inside each piece.
    fn encodeChunk(self: *const Tokenizer, alloc: std.mem.Allocator, chunk: []const u8, out: *std.ArrayList(u32)) !void {
        @setRuntimeSafety(true);
        var i: usize = 0;
        while (i < chunk.len) {
            const end = pretok.pieceEnd(chunk, i);
            try self.bpePiece(alloc, chunk[i..end], out);
            i = end;
        }
    }

    /// Heap BPE: symbols in a doubly linked list, a min-heap of adjacent pairs keyed by
    /// (merged id = rank, left position); stale entries are skipped. Same result as the
    /// quadratic rescan loop (see bpeRef), in O(n log n).
    fn wholePieceId(self: *const Tokenizer, alloc: std.mem.Allocator, chunk: []const u8, scratch: *std.ArrayList(u8)) !?u32 {
        @setRuntimeSafety(true);
        if (self.byte_level_unicode) {
            scratch.clearRetainingCapacity();
            try scratch.ensureTotalCapacity(alloc, chunk.len * 2);
            var u8_buf: [4]u8 = undefined;
            for (chunk) |b| {
                const len = std.unicode.utf8Encode(byte_unicode.codepoints[b], &u8_buf) catch return null;
                try scratch.appendSlice(alloc, u8_buf[0..len]);
            }
            return self.bytes_to_id.get(scratch.items);
        }
        return self.bytes_to_id.get(chunk);
    }

    pub fn bpePiece(self: *const Tokenizer, alloc: std.mem.Allocator, chunk: []const u8, out: *std.ArrayList(u32)) !void {
        @setRuntimeSafety(true);
        if (self.ignore_merges) {
            var scratch: std.ArrayList(u8) = .empty;
            defer scratch.deinit(alloc);
            if (try self.wholePieceId(alloc, chunk, &scratch)) |id| {
                try out.append(alloc, id);
                return;
            }
        }
        var ids: std.ArrayList(u32) = .empty;
        defer ids.deinit(alloc);
        var u8_buf: [4]u8 = undefined;
        for (chunk) |b| {
            if (self.byte_level_unicode) {
                const len = std.unicode.utf8Encode(byte_unicode.codepoints[b], &u8_buf) catch continue;
                if (self.bytes_to_id.get(u8_buf[0..len])) |id| try ids.append(alloc, id);
            } else {
                const slice = [_]u8{b};
                if (self.bytes_to_id.get(&slice)) |id| try ids.append(alloc, id);
            }
        }
        const n = ids.items.len;
        if (n < 2) {
            try out.appendSlice(alloc, ids.items);
            return;
        }
        const Sym = struct { id: u32, prev: ?usize, next: ?usize };
        var syms = try alloc.alloc(Sym, n);
        defer alloc.free(syms);
        for (ids.items, 0..) |id, i| syms[i] = .{ .id = id, .prev = if (i > 0) i - 1 else null, .next = if (i + 1 < n) i + 1 else null };
        const Pair = struct { rank: u32, left: usize, right: usize, merged: u32 };
        const less = struct {
            fn f(_: void, x: Pair, y: Pair) std.math.Order {
                if (x.rank != y.rank) return std.math.order(x.rank, y.rank);
                return std.math.order(x.left, y.left);
            }
        }.f;
        var heap = std.PriorityQueue(Pair, void, less).initContext({});
        defer heap.deinit(alloc);
        var i: usize = 0;
        while (i + 1 < n) : (i += 1) {
            const key = (@as(u64, syms[i].id) << 32) | @as(u64, syms[i + 1].id);
            if (self.merges.get(key)) |m| try heap.push(alloc, .{ .rank = m.rank, .left = i, .right = i + 1, .merged = m.id });
        }
        while (heap.pop()) |pr| {
            const l = &syms[pr.left];
            const r = &syms[pr.right];
            if (l.next != pr.right or r.prev != pr.left) continue; // stale
            const cur = self.merges.get((@as(u64, l.id) << 32) | @as(u64, r.id)) orelse continue;
            if (cur.id != pr.merged or cur.rank != pr.rank) continue;
            l.id = pr.merged;
            const nxt = r.next;
            l.next = nxt;
            if (nxt) |x| syms[x].prev = pr.left;
            r.prev = pr.left; // dead right node keeps no stale links (defensive)
            if (l.prev) |p| {
                const key = (@as(u64, syms[p].id) << 32) | @as(u64, l.id);
                if (self.merges.get(key)) |m| try heap.push(alloc, .{ .rank = m.rank, .left = p, .right = pr.left, .merged = m.id });
            }
            if (nxt) |x| {
                const key = (@as(u64, l.id) << 32) | @as(u64, syms[x].id);
                if (self.merges.get(key)) |m| try heap.push(alloc, .{ .rank = m.rank, .left = pr.left, .right = x, .merged = m.id });
            }
        }
        var cur: ?usize = 0;
        while (cur) |c| : (cur = syms[c].next) try out.append(alloc, syms[c].id);
    }

    /// Yesterday's quadratic loop, kept as the test oracle for bpePiece.
    pub fn bpeRef(self: *const Tokenizer, alloc: std.mem.Allocator, chunk: []const u8, out: *std.ArrayList(u32)) !void {
        if (self.ignore_merges) {
            var scratch: std.ArrayList(u8) = .empty;
            defer scratch.deinit(alloc);
            if (try self.wholePieceId(alloc, chunk, &scratch)) |id| {
                try out.append(alloc, id);
                return;
            }
        }
        var ids: std.ArrayList(u32) = .empty;
        defer ids.deinit(alloc);
        var u8_buf: [4]u8 = undefined;
        for (chunk) |b| {
            if (self.byte_level_unicode) {
                const len = std.unicode.utf8Encode(byte_unicode.codepoints[b], &u8_buf) catch continue;
                if (self.bytes_to_id.get(u8_buf[0..len])) |id| try ids.append(alloc, id);
            } else {
                const slice = [_]u8{b};
                if (self.bytes_to_id.get(&slice)) |id| try ids.append(alloc, id);
            }
        }
        while (ids.items.len >= 2) {
            var best_idx: ?usize = null;
            var best_rank: u32 = std.math.maxInt(u32);
            var best_merged: u32 = 0;
            for (0..ids.items.len - 1) |j| {
                const key = (@as(u64, ids.items[j]) << 32) | @as(u64, ids.items[j + 1]);
                if (self.merges.get(key)) |m| {
                    if (m.rank < best_rank) {
                        best_rank = m.rank;
                        best_merged = m.id;
                        best_idx = j;
                    }
                }
            }
            const idx = best_idx orelse break;
            ids.items[idx] = best_merged;
            _ = ids.orderedRemove(idx + 1);
        }
        try out.appendSlice(alloc, ids.items);
    }

    pub fn decode(self: *const Tokenizer, alloc: std.mem.Allocator, ids: []const u32) ![]u8 {
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(alloc);
        for (ids) |id| try self.appendDecodedToken(alloc, &buf, id);
        return buf.toOwnedSlice(alloc);
    }

    /// The marked decode of `ids` (appendDecodedTokenMarked), for the stream decoder.
    pub fn decodeMarked(self: *const Tokenizer, alloc: std.mem.Allocator, ids: []const u32) ![]u8 {
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(alloc);
        for (ids) |id| try self.appendDecodedTokenMarked(alloc, &buf, id);
        return buf.toOwnedSlice(alloc);
    }

    /// Give `id` the string `s`. The old string is dropped from the reverse map first, so
    /// no key there points at freed memory.
    fn setToken(alloc: std.mem.Allocator, id_to_bytes: [][]u8, rev: *std.StringHashMap(u32), id: u32, s: []const u8) !void {
        @setRuntimeSafety(true);
        const old = id_to_bytes[id];
        if (std.mem.eql(u8, old, s) and old.len > 0) return;
        const new = try alloc.dupe(u8, s);
        if (rev.getEntry(old)) |e| {
            if (e.key_ptr.ptr == old.ptr) { // (a duplicate string's key is the first id's)
                const other = e.value_ptr.*;
                rev.removeByPtr(e.key_ptr);
                if (other != id) try rev.put(id_to_bytes[other], other); // the other id keeps it, under its own bytes
            }
        }
        alloc.free(old);
        id_to_bytes[id] = new;
    }

    /// Ids past this are a damaged file (Qwen's vocabulary is about 250k).
    pub const max_vocab = 1 << 22;

    fn tokenId(v: std.json.Value) error{InvalidTokenizerJson}!u32 {
        if (v != .integer or v.integer < 0 or v.integer >= max_vocab) return error.InvalidTokenizerJson;
        return @intCast(v.integer);
    }

    fn field(o: std.json.ObjectMap, name: []const u8, comptime tag: std.meta.Tag(std.json.Value)) !@FieldType(std.json.Value, @tagName(tag)) {
        const v = o.get(name) orelse return error.InvalidTokenizerJson;
        if (v != tag) return error.InvalidTokenizerJson;
        return @field(v, @tagName(tag));
    }

    /// Load directly from a Hugging Face `tokenizer.json` payload (zero external deps).
    pub fn loadHuggingFaceJson(alloc: std.mem.Allocator, json_bytes: []const u8) !Tokenizer {
        @setRuntimeSafety(true);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_bytes, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidTokenizerJson;

        const root = parsed.value.object;
        const model_obj = try field(root, "model", .object);
        const vocab_obj = try field(model_obj, "vocab", .object);
        const added: []const std.json.Value = if (root.get("added_tokens")) |at| switch (at) {
            .array => at.array.items,
            .null => &.{},
            else => return error.InvalidTokenizerJson,
        } else &.{};
        const merge_list: []const std.json.Value = if (model_obj.get("merges")) |m| switch (m) {
            .array => m.array.items,
            .null => &.{},
            else => return error.InvalidTokenizerJson,
        } else &.{};

        var max_id: usize = 0;
        for (vocab_obj.values()) |v| max_id = @max(max_id, try tokenId(v) + 1);
        for (added) |item| {
            if (item != .object) return error.InvalidTokenizerJson;
            _ = try field(item.object, "content", .string);
            max_id = @max(max_id, try tokenId(item.object.get("id") orelse .null) + 1);
        }

        const id_to_bytes = try alloc.alloc([]u8, max_id);
        @memset(id_to_bytes, &.{});
        var bytes_to_id = std.StringHashMap(u32).init(alloc);
        var special_to_id = std.StringHashMap(u32).init(alloc);
        var merges = std.AutoHashMap(u64, Merge).init(alloc);
        errdefer {
            var t: Tokenizer = .{ .id_to_bytes = id_to_bytes, .bytes_to_id = bytes_to_id, .merges = merges, .special_to_id = special_to_id, .allocator = alloc };
            t.deinit();
        }

        var vit2 = vocab_obj.iterator();
        while (vit2.next()) |kv| {
            const id = try tokenId(kv.value_ptr.*);
            try setToken(alloc, id_to_bytes, &bytes_to_id, id, kv.key_ptr.*);
            try bytes_to_id.put(id_to_bytes[id], id);
        }

        {
            for (added) |item| {
                const id = try tokenId(item.object.get("id").?);
                const content = item.object.get("content").?.string;
                try setToken(alloc, id_to_bytes, &bytes_to_id, id, content);
                const gop = try special_to_id.getOrPut(content);
                if (!gop.found_existing) {
                    gop.key_ptr.* = alloc.dupe(u8, content) catch |e| {
                        special_to_id.removeByPtr(gop.key_ptr);
                        return e;
                    };
                }
                gop.value_ptr.* = id;
            }
        }
        {
            var skipped: usize = 0; // merges naming a token the vocabulary lacks
            for (merge_list, 0..) |m, rank| {
                var left: []const u8 = undefined;
                var right: []const u8 = undefined;
                switch (m) {
                    .string => |pair| {
                        const sp = std.mem.indexOfScalar(u8, pair, ' ') orelse {
                            skipped += 1;
                            continue;
                        };
                        left = pair[0..sp];
                        right = pair[sp + 1 ..];
                    },
                    .array => |a| { // newer tokenizers write [left, right]
                        if (a.items.len != 2 or a.items[0] != .string or a.items[1] != .string) return error.InvalidTokenizerJson;
                        left = a.items[0].string;
                        right = a.items[1].string;
                    },
                    else => return error.InvalidTokenizerJson,
                }
                const lid = bytes_to_id.get(left) orelse {
                    skipped += 1;
                    continue;
                };
                const rid = bytes_to_id.get(right) orelse {
                    skipped += 1;
                    continue;
                };
                const combined = try std.mem.concat(alloc, u8, &.{ left, right });
                defer alloc.free(combined);
                const mid = bytes_to_id.get(combined) orelse {
                    skipped += 1;
                    continue;
                };
                try merges.put((@as(u64, lid) << 32) | @as(u64, rid), .{ .rank = @intCast(rank), .id = mid });
            }
            if (skipped > 0) std.log.warn("tokenizer.json: {d} of {d} merges skipped (a token is not in the vocabulary)", .{ skipped, merge_list.len });
        }

        const ignore_merges = if (model_obj.get("ignore_merges")) |v| switch (v) {
            .bool => |b| b,
            else => return error.InvalidTokenizerJson,
        } else false;
        const is_gpt2 = bytes_to_id.contains("\xC4\xA0"); // 'Ġ'
        return .{
            .id_to_bytes = id_to_bytes,
            .bytes_to_id = bytes_to_id,
            .merges = merges,
            .special_to_id = special_to_id,
            .byte_level_unicode = is_gpt2,
            .ignore_merges = ignore_merges,
            .allocator = alloc,
        };
    }
};

test {
    _ = @import("bpe_test.zig");
}
