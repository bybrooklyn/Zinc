//! States at the end of prompt prefixes that conversations share (an agent's system prompt
//! and tool list), for every slot: a new conversation whose prompt starts with one restores
//! it instead of prefilling it. GDN state is a copy at that position; KV pages are forks
//! (refcounted, engine/kv_cache/pages.zig), counted once however many entries share them. Past the
//! byte budget, entries never restored go first, then the least recently used; a worthwhile
//! one is written to disk first (conv_store) and read back on a hit when that beats prefill.
//! A pinned entry (serve's warmed system prompt, engine/prompt_processing/warm_prompt.zig) is never dropped.
const std = @import("std");
const State = @import("../models/qwen4/state.zig").State;
const Snapshot = @import("snapshot.zig").Snapshot;
const Image = @import("session.zig").Image;
const conv_store = @import("conv_store.zig");
const mem = @import("../memory_planner/mem.zig");
const Saver = @import("disk_saver.zig").Saver;
const caller = @import("../tenant.zig");
const refs = @import("../kv_cache/pages.zig").refs;

pub const Entry = struct {
    tokens: []u32,
    hash: u64,
    snap: Snapshot,
    bytes: usize,
    used: u64,
    len: usize,
    tenant: u64 = 0, // whose (tenant.zig)
    uses: u64 = 0, // restores
    kind: Kind = .marked,
    /// Left by a chat that nobody goes on with (Session.aside): never written to disk.
    aside: bool = false,
    /// The end of a chat's system text: new chats start from it.
    base: bool = false,
    /// The idle release has dealt with its file.
    filed: bool = false,

    /// Eviction order, lowest first: unrestored periodic (and what a chat nobody goes on with
    /// left), unrestored marked, restored; pinned never (null).
    fn rank(e: *const Entry) ?u8 {
        return if (e.kind == .pinned) null else if (e.uses > 0) 2 else if (e.kind == .periodic or e.aside) 0 else 1;
    }
};

/// periodic: left by prefill's own cadence; marked: at a system turn's end or where
/// conversations part; pinned: serve's warmed prefix, kept until another is pinned.
pub const Kind = enum { periodic, marked, pinned };

/// Where a chat prompt's shareable prefixes end (0: none): after its leading system turns but the
/// last (the tools; and a text that is the same in every folder, where one of the chat's own follows
/// it: zinc's, the web page's) and after all of them, each at the next turn's <|im_start|> (`turn`).
/// Turns are told apart by their role's first token; data never holds control tokens.
pub fn turnMarks(prompt: []const u32, turn: u32) [2]usize {
    var m: [2]usize = @splat(0);
    if (prompt.len < 2 or prompt[0] != turn) return m;
    var i: usize = 1;
    while (std.mem.indexOfScalarPos(u32, prompt, i, turn)) |at| {
        m = .{ if (m[1] == 0) at else m[1], at };
        if (at + 1 >= prompt.len or prompt[at + 1] != prompt[1]) break;
        i = at + 1;
    }
    return m;
}

/// The ends of a system text that new chats start from (0: none): of all of it, and of what is the
/// same in every folder, which is more than the tools (they stand in the first turn).
pub fn bases(prompt: []const u32, turn: u32) [2]usize {
    const m = turnMarks(prompt, turn);
    const tools = std.mem.indexOfScalarPos(u32, prompt, @min(1, prompt.len), turn) orelse 0;
    return .{ m[1], if (m[0] > tools) m[0] else 0 };
}

/// Whether these are a system text and nothing of a chat (it is the first turn, always there).
pub fn systemOnly(tokens: []const u32, turn: u32) bool {
    if (tokens.len < 2 or tokens[0] != turn) return false;
    var i: usize = 1;
    while (std.mem.indexOfScalarPos(u32, tokens, i, turn)) |at| : (i = at + 1)
        if (at + 1 < tokens.len and tokens[at + 1] != tokens[1]) return false;
    return true;
}

/// Where the turn starts that a person wrote last (0: none). The first turn after the system text is
/// theirs, so it shows their role's token; the tools and the model have others.
pub fn lastSaid(chat: []const u32, turn: u32) usize {
    const first = turnMarks(chat, turn)[1];
    if (first == 0 or first + 1 >= chat.len) return 0;
    return std.mem.lastIndexOf(u32, chat, &.{ turn, chat[first + 1] }) orelse 0;
}

/// What a reload from disk costs against prefilling again (both measured as they happen).
pub const Cost = struct {
    tps: f64 = 1500, // prefill tokens/s
    disk_bps: f64 = 1.5e9, // bytes/s, NVMe

    /// Whether reading `bytes` beats prefilling `tokens` (with a margin: reads stall the lane).
    pub fn reloadWins(c: Cost, tokens: usize, bytes: u64) bool {
        if (tokens < 16) return false;
        const redo = @as(f64, @floatFromInt(tokens)) / c.tps;
        const read = @as(f64, @floatFromInt(bytes)) / c.disk_bps;
        return redo > 1.25 * read;
    }

    pub fn noteTps(c: *Cost, tokens: usize, ns: u64) void {
        if (tokens < 256 or ns == 0) return;
        const x = @as(f64, @floatFromInt(tokens)) * 1e9 / @as(f64, @floatFromInt(ns));
        c.tps = 0.8 * c.tps + 0.2 * x;
    }

    pub fn noteDisk(c: *Cost, bytes: u64, ns: u64) void {
        if (bytes < (1 << 20) or ns == 0) return;
        const x = @as(f64, @floatFromInt(bytes)) * 1e9 / @as(f64, @floatFromInt(ns));
        c.disk_bps = 0.8 * c.disk_bps + 0.2 * x;
    }
};

/// The end of a system text goes to the disk as soon as it is read (serve, on a Mac's processor).
pub var base_at_once = false;

/// Where a reused prefix came from.
pub const Source = enum { slot, shared, disk };

const fnv = 0x100000001b3;

/// A token prefix's key: FNV-1a over its tokens (extendable one token at a time).
pub fn hashOf(tokens: []const u32) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (tokens) |t| h = (h ^ (t +% 1)) *% fnv;
    return h;
}

const Key = struct { hash: u64, len: usize, tenant: u64 };

pub const Cache = struct {
    gpa: std.mem.Allocator,
    entries: std.ArrayList(*Entry) = .empty,
    by_key: std.AutoHashMapUnmanaged(Key, *Entry) = .empty,
    lens: std.ArrayList(usize) = .empty, // distinct entry lengths, ascending
    /// KV page -> (entries holding it, bytes): shared pages count once.
    pages: std.AutoHashMapUnmanaged(usize, Held) = .empty,
    budget: usize,
    /// Shorter prefixes are not worth a snapshot: a fork costs the recurrent state's copy
    /// (tens of MB, ~10 ms) against ~64 tokens of prefill.
    min_len: usize = 64,
    /// Prefill leaves an entry every `every` tokens (absolute positions: the same prefix
    /// leaves the same ones in every conversation); 0: none.
    every: usize = 1024,
    /// Past `wide_from` tokens, every `wide_every` instead (absolute too, so a hit still
    /// chunks like a miss): each mark ends a prefill slice that streams every expert once,
    /// and a long prompt's slices grow to 4096 tokens anyway (chunkPlan). 0: `every` throughout.
    wide_from: usize = 8192,
    wide_every: usize = 4096,
    /// Whose the next put, match or claim is (tenant.zig).
    tenant: u64 = 0,
    clock: u64 = 0,
    held: usize = 0,
    copies: usize = 0, // held's copied state; the rest KV pages (the ledger's notes, mem.zig)
    hits: u64 = 0,
    puts: u64 = 0,
    evictions: u64 = 0,
    rejected: u64 = 0, // states larger than the whole budget
    /// Evicted entries worth reading back go to a file here (engine/chats/conv_store.zig).
    /// The write runs on `saver`'s helper when set (scheduler/serve); otherwise it is
    /// synchronous on the caller's thread (tests, ZINC_SERIAL).
    spill: ?*conv_store.Store = null,
    /// Off-thread spill writer (engine/chats/disk_saver.zig): spillOut only forks the entry
    /// there; null in tests and ZINC_SERIAL (synchronous, as before).
    saver: ?*Saver = null,
    /// What the chats in the scheduler's slots say of an entry (null: every entry is worth its file).
    chats: ?struct {
        ctx: *anyopaque,
        /// Its chat is held whole, and filed itself when it goes: of its points only the last is worth keeping.
        held: *const fn (ctx: *anyopaque, e: *const Entry) bool,
        /// The idle release writes it.
        idle: *const fn (ctx: *anyopaque, e: *const Entry) bool,
    } = null,
    /// Cost figures learned from finished spills, off-thread (a finished spill notes
    /// its bytes and time here on the helper thread).
    spill_cost: @import("disk_saver.zig").CostSink = .{},
    cost: Cost = .{},
    /// What is put now comes from such a chat (Entry.aside).
    aside: bool = false,
    /// What is put now is the end of a system text (Entry.base).
    base: bool = false,
    spilled: u64 = 0,
    reuse_hits: [3]u64 = @splat(0), // by Source
    reuse_tokens: [3]u64 = @splat(0),
    misses: u64 = 0,
    /// Somebody calls trim when a chat leaves its slot (the scheduler): points of chats longer than the budget.
    live_points: bool = false,

    /// n: entries that hold the page. all: n before freeable counts it down (0: it does not).
    const Held = struct { n: u32, bytes: usize, all: u32 = 0 };

    /// The newest points of a chat that thinning leaves alone.
    const newest = 32;

    /// What the entries keep from being freed: their copies, and the pages that nobody else holds. The rest is
    /// a chat's that sits in its slot: a point of it costs its copies alone, however long the chat is.
    pub fn kept(c: *const Cache) usize {
        var n = c.copies;
        var it = c.pages.iterator();
        while (it.next()) |g| if (c.alone(g.key_ptr.*, g.value_ptr.n)) {
            n += g.value_ptr.bytes;
        };
        return n;
    }

    /// (Where nobody calls trim every page counts: a chat's become the entries' alone unseen.)
    fn alone(c: *const Cache, page: usize, holders: u32) bool {
        return !c.live_points or refs(@ptrFromInt(page)) <= holders;
    }

    /// Whether no slot goes on over e: its last pages are the entries' alone.
    fn left(c: *const Cache, e: *const Entry) bool {
        for (e.snap.layers) |l| if (l.kv) |kv| for (kv) |r| if (r.pages.getLastOrNull()) |p| {
            if (c.alone(@intFromPtr(p), c.pages.get(@intFromPtr(p)).?.n)) return true;
        };
        return false;
    }

    /// A chat left its slot, so its pages are the entries' own now: back under the budget. Its points
    /// that would not fit without it go first and unwritten (the slot files the chat itself).
    pub fn trim(c: *Cache) void {
        while (c.kept() > c.budget) {
            var at: ?usize = null;
            for (c.entries.items, 0..) |e, i| if (e.kind != .pinned and e.bytes > c.budget and c.left(e) and (at == null or e.len > c.entries.items[at.?].len)) {
                at = i;
            };
            if (at) |i| {
                c.evictions += 1;
                c.remove(i);
            } else if (!c.evict(null, true)) return;
        }
    }

    pub fn init(gpa: std.mem.Allocator, budget: usize) Cache {
        return .{ .gpa = gpa, .budget = budget };
    }

    pub fn deinit(c: *Cache) void {
        mem.prefix_states.resize(c.copies, 0);
        mem.prefix_kv.resize(c.held - c.copies, 0);
        for (c.entries.items) |e| c.drop(e);
        c.entries.deinit(c.gpa);
        c.by_key.deinit(c.gpa);
        c.lens.deinit(c.gpa);
        c.pages.deinit(c.gpa);
    }

    fn drop(c: *Cache, e: *Entry) void {
        e.snap.deinit();
        c.gpa.free(e.tokens);
        c.gpa.destroy(e);
    }

    /// The longest entry that is a proper prefix of `prompt` with no image inside it: one
    /// pass of the prompt's prefix hashes against the entries' keys.
    pub fn match(c: *Cache, prompt: []const u32, images: []const Image) ?*Entry {
        var best: ?*Entry = null;
        var h: u64 = 0xcbf29ce484222325;
        var at: usize = 0;
        for (c.lens.items) |n| {
            if (n >= prompt.len) break;
            if (images.len > 0 and images[0].start < n) break;
            for (prompt[at..n]) |t| h = (h ^ (t +% 1)) *% fnv;
            at = n;
            const e = c.by_key.get(.{ .hash = h, .len = n, .tenant = c.tenant }) orelse continue;
            if (std.mem.eql(u32, e.tokens, prompt[0..n])) best = e;
        }
        if (best) |e| {
            c.clock += 1;
            e.used = c.clock;
        }
        return best;
    }

    /// The next place past `from` where prefill leaves an entry of its own accord (0: none):
    /// a multiple of `every` up to `wide_from`, of `wide_every` past it, short of `end` and
    /// not past the first image (at `img`).
    pub fn nextPeriodic(c: *const Cache, from: usize, end: usize, img: ?usize) usize {
        if (c.every == 0) return 0;
        var n = (from / c.every + 1) * c.every;
        if (c.wide_from > 0 and c.wide_every > c.every and n > c.wide_from)
            n = (@max(from, c.wide_from) / c.wide_every + 1) * c.wide_every;
        if (n >= end or n < c.min_len or (img != null and img.? < n)) return 0;
        return n;
    }

    /// The next of nextPeriodic's points that ends a prefill slice too (0: none): multiples of
    /// `wide_every`. The rest are saved inside a chunk (pf_marks.zig). A run resumed at any point
    /// then reads the same slices as a cold one from the next end on. (Not the last point: its
    /// short tail took a chunk of its own, 12-22: 0.45 s of an 8K prompt's 3.3. Nor where slices
    /// run on from here are fewer: a chat's ~1,000-token turn across 4096 took 1.3 s, not 0.8.)
    pub fn nextEnd(c: *const Cache, from: usize, end: usize, img: ?usize) usize {
        if (end <= from) return 0;
        const w = @max(1, c.wide_every);
        if ((end - from + w - 1) / w < (end + w - 1) / w - from / w) return 0;
        var n = c.nextPeriodic(from, end, img);
        while (n > 0 and c.wide_every > c.every and n % c.wide_every != 0) n = c.nextPeriodic(n, end, img);
        return n;
    }

    /// Its figures as a JSON field, for /health. Read without a lock.
    pub fn json(c: *const Cache, alloc: std.mem.Allocator) ![]u8 {
        const r = c.reuse_hits;
        const t = c.reuse_tokens;
        return std.fmt.allocPrint(alloc, "\"prefix_cache\":{{\"entries\":{d},\"bytes\":{d},\"budget\":{d},\"hits\":{d},\"puts\":{d},\"evictions\":{d},\"too_large\":{d},\"spilled\":{d},\"misses\":{d},\"every\":{d},\"wide_from\":{d},\"wide_every\":{d},\"min_len\":{d},\"reuse\":{{\"slot\":{{\"hits\":{d},\"tokens\":{d}}},\"shared\":{{\"hits\":{d},\"tokens\":{d}}},\"disk\":{{\"hits\":{d},\"tokens\":{d}}}}}}}", .{ c.entries.items.len, c.held, c.budget, c.hits, c.puts, c.evictions, c.rejected, c.spilled, c.misses, c.every, c.wide_from, c.wide_every, c.min_len, r[0], t[0], r[1], t[1], r[2], t[2] });
    }

    /// A request reused `tokens` of its prompt from `src` (0 tokens: it reused nothing).
    pub fn noteReuse(c: *Cache, src: Source, tokens: usize) void {
        if (tokens == 0) {
            c.misses += 1;
            return;
        }
        c.reuse_hits[@backingInt(src)] += 1;
        c.reuse_tokens[@backingInt(src)] += tokens;
    }

    /// e was restored.
    pub fn hit(c: *Cache, e: *Entry) void {
        c.hits += 1;
        e.uses += 1;
    }

    /// Keep st's state as the end of `tokens` (st.pos == tokens.len), unless held already.
    pub fn put(c: *Cache, st: *State, tokens: []const u32) !void {
        return c.putKind(st, tokens, .marked);
    }

    /// put as `kind`: periodic entries go first when room is short and are not made at all
    /// when four would not fit; a pinned one replaces the last pinned (pin).
    pub fn putKind(c: *Cache, st: *State, tokens: []const u32, kind: Kind) !void {
        std.debug.assert(st.pos == tokens.len);
        if (c.known(tokens, kind)) return;
        // weighed before the fork: a refused one costs no copy of the recurrent state
        const bytes = bytesFor(st);
        try c.weigh(bytes, c.addedBy(st), copiesOf(st), kind);
        var snap = try Snapshot.init(c.gpa, st);
        snap.save(st) catch |e| {
            snap.deinit();
            return e;
        };
        std.debug.assert(bytesOf(&snap) == bytes);
        try c.insert(snap, tokens, kind);
        c.keepBase(tokens);
    }

    /// Written at once, not only at a stop, where reading a system text takes a minute.
    fn keepBase(c: *Cache, tokens: []const u32) void {
        if (!base_at_once or !c.base) return;
        if (c.find(tokens)) |e| c.spillOut(e, false);
    }

    /// putKind of a snapshot made already (a point inside a prefill chunk): taken, kept or not.
    pub fn adopt(c: *Cache, made: Snapshot, tokens: []const u32, kind: Kind) !void {
        var snap = made;
        std.debug.assert(snap.pos == tokens.len);
        if (c.known(tokens, kind)) return snap.deinit();
        c.weigh(bytesOf(&snap), c.addedBySnap(&snap), snap.copy_bytes, kind) catch |e| {
            snap.deinit();
            return e;
        };
        try c.insert(snap, tokens, kind);
        c.keepBase(tokens);
    }

    /// Nothing to put: too short, or held already (its kind raised if this one outranks it).
    fn known(c: *Cache, tokens: []const u32, kind: Kind) bool {
        if (tokens.len < c.min_len) return true;
        if (kind == .pinned and c.pin(tokens)) return true;
        c.clock += 1;
        const e = c.by_key.get(.{ .hash = hashOf(tokens), .len = tokens.len, .tenant = c.tenant }) orelse return false;
        if (!std.mem.eql(u32, e.tokens, tokens)) return false;
        e.used = c.clock;
        if (!c.aside) e.aside = false; // another chat has the same start
        if (c.base) e.base = true;
        if (kind == .marked and e.kind == .periodic) e.kind = .marked; // a turn end outranks the cadence put that came first
        return true;
    }

    /// Refuses what the budget has no place for: `bytes` in all, `added` past the pages other
    /// entries hold. A cadence point may add a quarter of the budget at most; one of a chat too long for
    /// the budget is kept while the chat holds its pages (trim), for its `copies`.
    fn weigh(c: *Cache, bytes: usize, added: usize, copies: usize, kind: Kind) !void {
        if (bytes <= c.budget and (kind != .periodic or added * 4 <= c.budget)) return;
        if (c.live_points and kind == .periodic and copies * 4 <= c.budget) return;
        c.rejected += 1;
        return error.TooLarge;
    }

    /// What an entry of `st` would add to `held`: its copies, and the KV pages no entry has.
    fn addedBy(c: *const Cache, st: *State) usize {
        var n: usize = 0;
        for (st.layers) |*ls| {
            if (ls.gdn) |g| n += std.mem.sliceAsBytes(g.s).len + std.mem.sliceAsBytes(g.hist).len;
            if (ls.attn) |*as| {
                n += std.mem.sliceAsBytes(as.tail).len;
                for (as.tables()) |r| n += c.newPages(r);
            }
            if (ls.ple) |p| n += std.mem.sliceAsBytes(p.hist).len + std.mem.sliceAsBytes(p.ring).len;
        }
        return n;
    }

    fn addedBySnap(c: *const Cache, s: *const Snapshot) usize {
        var n = s.copy_bytes;
        for (s.layers) |*l| if (l.kv) |*kv| for (kv) |*r| {
            n += c.newPages(r);
        };
        return n;
    }

    fn newPages(c: *const Cache, r: anytype) usize {
        var n: usize = 0;
        for (r.pages.items) |p| if (!c.pages.contains(@intFromPtr(p))) {
            n += r.pageBytes();
        };
        return n;
    }

    /// Takes snap, on an error too.
    fn insert(c: *Cache, made: Snapshot, tokens: []const u32, kind: Kind) !void {
        var snap = made;
        errdefer snap.deinit();
        const h = hashOf(tokens);
        const e = try c.gpa.create(Entry);
        errdefer c.gpa.destroy(e);
        const own = try c.gpa.dupe(u32, tokens);
        errdefer c.gpa.free(own);
        e.* = .{ .tokens = own, .hash = h, .snap = snap, .bytes = bytesOf(&snap), .used = c.clock, .len = tokens.len, .kind = kind, .aside = c.aside, .base = c.base, .tenant = c.tenant };
        try c.pages.ensureUnusedCapacity(c.gpa, @intCast(pageCount(&e.snap)));
        try c.addLen(tokens.len); // before anything is published: an entry match cannot reach is not kept
        try c.by_key.put(c.gpa, .{ .hash = h, .len = tokens.len, .tenant = e.tenant }, e);
        errdefer _ = c.by_key.remove(.{ .hash = h, .len = tokens.len, .tenant = e.tenant });
        try c.entries.append(c.gpa, e);
        c.puts += 1;
        c.account(e, 1);
        if (kind == .pinned) _ = c.pin(tokens);
        if (kind == .periodic and e.bytes * 4 > c.budget) return c.fitLarge(e);
        while (c.kept() > c.budget and c.evict(e, true)) {} // put pressure: prune on spill
    }

    /// A cadence point of a long prompt: most of its pages are the points' before it. It takes
    /// room from other cadence points alone, and goes itself where all of theirs is not enough:
    /// one long prompt must not push out system prompts or what was restored.
    fn fitLarge(c: *Cache, e: *Entry) void {
        if (c.held <= c.budget) return;
        var now = c.kept();
        var copies: usize = 0; // of the points that may go: mostly enough, and freeable looks at each one's every page
        for (c.entries.items) |x| if (x != e and x.rank() == @as(?u8, 0)) {
            copies += x.snap.copy_bytes;
        };
        if (now > c.budget and now - copies > c.budget and now - c.freeable(e) > c.budget) {
            c.rejected += 1;
            return c.remove(std.mem.indexOfScalar(*Entry, c.entries.items, e).?);
        }
        while (now > c.budget) {
            const at = c.crowded(e) orelse c.lowest(e) orelse return;
            now -= c.entries.items[at].snap.copy_bytes;
            c.removeAt(at, true);
            if (now > c.budget) now = c.kept(); // with the pages that went too
        }
    }

    /// Of e's chat, past its newest points, the one whose neighbours lie closest together (null: none): without
    /// it the way back grows least, so what is left of a long chat stands at even distances.
    fn crowded(c: *const Cache, e: *const Entry) ?usize {
        var before: [512]usize = undefined; // its points, by length
        var n: usize = 0;
        for (c.entries.items, 0..) |x, i| {
            if (x == e or x.rank() != @as(?u8, 0) or x.len >= e.len or n == before.len or !std.mem.eql(u32, x.tokens, e.tokens[0..x.len])) continue;
            var k = n;
            while (k > 0 and c.entries.items[before[k - 1]].len > x.len) : (k -= 1) before[k] = before[k - 1];
            before[k] = i;
            n += 1;
        }
        if (n <= newest) return null;
        var at: ?usize = null;
        var least: usize = std.math.maxInt(usize);
        for (0..n - newest) |k| {
            const from = if (k == 0) 0 else c.entries.items[before[k - 1]].len;
            const gap = c.entries.items[before[k + 1]].len - from;
            if (gap < least) at, least = .{ before[k], gap };
        }
        return at;
    }

    /// What dropping every unrestored cadence point but `keep` would take off `kept`.
    fn freeable(c: *Cache, keep: *const Entry) usize {
        var n: usize = 0;
        for ([_]bool{ true, false }) |down| for (c.entries.items) |x| { // the counts down, then back
            if (x == keep or x.rank() != @as(?u8, 0)) continue;
            if (down) n += x.snap.copy_bytes;
            for (x.snap.layers) |l| if (l.kv) |kv| for (kv) |r| for (r.pages.items) |p| {
                const g = c.pages.getPtr(@intFromPtr(p)).?;
                if (down) {
                    if (g.all == 0) g.all = g.n;
                    g.n -= 1;
                    if (g.n == 0 and c.alone(@intFromPtr(p), g.all)) n += g.bytes;
                } else {
                    g.n += 1;
                    if (g.n == g.all) g.all = 0;
                }
            };
        };
        return n;
    }

    /// The entry ending exactly at the end of `tokens`, if held (marked used).
    pub fn find(c: *Cache, tokens: []const u32) ?*Entry {
        const e = c.by_key.get(.{ .hash = hashOf(tokens), .len = tokens.len, .tenant = c.tenant }) orelse return null;
        if (!std.mem.eql(u32, e.tokens, tokens)) return null;
        c.clock += 1;
        e.used = c.clock;
        return e;
    }

    /// Make the entry for `tokens` the pinned one (the last pinned goes back to marked);
    /// false: none held.
    pub fn pin(c: *Cache, tokens: []const u32) bool {
        const e = c.find(tokens) orelse return false;
        for (c.entries.items) |x| if (x.kind == .pinned) {
            x.kind = .marked;
        };
        e.kind = .pinned;
        return true;
    }

    /// What new chats start with to the spill store, kept in memory (serve's stop: a restart reads it
    /// back): the pinned entry, and the ends of the system text used last (zinc's own is another than
    /// the pinned one; its first part is the same in every folder).
    pub fn spillPinned(c: *Cache) void {
        var last: ?*Entry = null;
        for (c.entries.items) |e| if (e.kind == .pinned) c.spillOut(e, false) else if (e.base and (last == null or e.used > last.?.used)) {
            last = e;
        };
        const l = last orelse return;
        for (c.entries.items) |e| if (e.base and e.kind != .pinned and e.len <= l.len and std.mem.eql(u32, e.tokens, l.tokens[0..e.len])) c.spillOut(e, false);
    }

    /// Chat `chat` goes on over these: what `prompt` starts with is its now.
    pub fn claim(c: *Cache, prompt: []const u32, chat: u32) void {
        if (chat == 0) return;
        for (c.entries.items) |e| if (e.tenant == c.tenant and e.len <= prompt.len and e.snap.chat != chat and std.mem.eql(u32, e.tokens, prompt[0..e.len])) {
            e.snap.chat = chat;
        };
    }

    /// Drop the entries that `gone` names, unwritten; how many.
    pub fn forget(c: *Cache, ctx: anytype, comptime gone: fn (@TypeOf(ctx), *Entry) bool) usize {
        var n: usize = 0;
        var i = c.entries.items.len;
        while (i > 0) {
            i -= 1;
            const e = c.entries.items[i];
            if (e.kind == .pinned or !gone(ctx, e)) continue;
            c.remove(i);
            n += 1;
        }
        return n;
    }

    fn addLen(c: *Cache, n: usize) !void {
        const at = std.sort.lowerBound(usize, c.lens.items, n, struct {
            fn f(k: usize, x: usize) std.math.Order {
                return std.math.order(k, x);
            }
        }.f);
        if (at < c.lens.items.len and c.lens.items[at] == n) return;
        try c.lens.insert(c.gpa, at, n);
    }

    fn lenGone(c: *Cache, n: usize) void {
        for (c.entries.items) |e| if (e.len == n) return;
        if (std.mem.indexOfScalar(usize, c.lens.items, n)) |i| _ = c.lens.orderedRemove(i);
    }

    /// Drop one entry other than `keep`: never restored first (periodic ones before the
    /// marked), then least recently used; never the pinned one. A worthwhile one goes to
    /// disk on its way out. `prune` (a budget eviction under serving load, not an explicit
    /// shrink/release): its spill prunes shorter files of the same tokens, so they do
    /// not accumulate one per cadence step (serve-soak). false: nothing left to drop.
    fn evict(c: *Cache, keep: ?*Entry, prune: bool) bool {
        c.removeAt(c.lowest(keep) orelse return false, prune);
        return true;
    }

    /// The entry evict takes (null: none to drop): by order, then the one not used for longest.
    fn lowest(c: *const Cache, keep: ?*Entry) ?usize {
        var at: ?usize = null;
        var best: u8 = 0;
        for (c.entries.items, 0..) |e, i| if (e != keep) {
            const o = c.order(e) orelse continue;
            if (at == null or o < best or (o == best and e.used < c.entries.items[at.?].used)) at, best = .{ i, o };
        };
        return at;
    }

    /// rank, and within the lowest the last point of a chat that is held after the others: the same
    /// text with another ending goes on from it.
    fn order(c: *const Cache, e: *const Entry) ?u8 {
        const r = e.rank() orelse return null;
        return 2 * r + @intFromBool(r == 0 and c.lastHeld(e));
    }

    /// Whether e is the longest point of a chat that sits in its slot or is being read.
    fn lastHeld(c: *const Cache, e: *const Entry) bool {
        const h = c.chats orelse return false;
        return h.held(h.ctx, e) and !c.extended(e);
    }

    /// Entry `at` out: to disk if worth it, its pages and copies freed. A cadence point whose
    /// tokens a held entry extends is not written in a routine eviction: that one's spill
    /// would only prune the file again. Nor is a point of a chat that sits in its slot while a
    /// longer one of it is here: the last one is, or a new ending would have the whole text read again.
    fn removeAt(c: *Cache, at: usize, prune: bool) void {
        const e = c.entries.items[at];
        const covered = prune and c.extended(e) and (e.kind == .periodic or if (c.chats) |h| h.held(h.ctx, e) else false);
        if (!covered) c.spillOut(e, prune);
        c.evictions += 1;
        c.remove(at);
    }

    pub fn extended(c: *const Cache, e: *const Entry) bool {
        for (c.entries.items) |x| if (x.tenant == e.tenant and x.len > e.len and std.mem.eql(u32, x.tokens[0..e.len], e.tokens)) return true;
        return false;
    }

    /// Entry `at` freed.
    fn remove(c: *Cache, at: usize) void {
        const e = c.entries.swapRemove(at);
        _ = c.by_key.remove(.{ .hash = e.hash, .len = e.len, .tenant = e.tenant });
        c.account(e, -1);
        const n = e.len;
        c.drop(e);
        c.lenGone(n);
    }

    /// evict, among the entries that alone hold some KV page (dropping one frees that page;
    /// pages a live state shares stay): room for a request (engine/text_generation/many_chats/kv_share.zig). false: none.
    pub fn evictFreeing(c: *Cache) bool {
        var at: ?usize = null;
        for (c.entries.items, 0..) |e, i| {
            const r = e.rank() orelse continue;
            if (!soleHolder(&e.snap)) continue;
            const b = if (at) |j| c.entries.items[j] else e;
            const br = b.rank().?;
            if (at == null or r < br or (r == br and e.used < b.used)) at = i;
        }
        c.removeAt(at orelse return false, true); // room for a request: a routine eviction
        return true;
    }

    fn spillOut(c: *Cache, e: *Entry, prune_shorter: bool) void {
        const s = c.spill orelse return;
        if (e.tenant != 0 or (e.aside and e.uses == 0)) return; // the files are the owner's
        if (!c.cost.reloadWins(e.len, e.bytes)) return;
        if (c.saver) |sv| {
            // off the caller's thread: clone the snapshot (KV forked, copies copied)
            // and queue it; the helper writes. A full queue drops the spill (the entry
            // still goes; a later hit re-writes it). A stopped saver refuses: that is
            // serve's stop, where no helper runs any more and the pinned spill must
            // still land, so fall through to the synchronous write below.
            if (!sv.isStopped()) {
                const queued = sv.offerSpill(&e.snap, e.tokens, e.bytes, prune_shorter);
                if (queued) c.spilled += 1;
                return;
            }
        }
        const t0 = std.Io.Timestamp.now(s.io, .awake).nanoseconds;
        const wrote = (if (prune_shorter) s.saveSpillWrote(&e.snap, e.tokens) else s.saveKeepWrote(&e.snap, e.tokens)) catch return;
        const dt: u64 = @intCast(@max(1, std.Io.Timestamp.now(s.io, .awake).nanoseconds - t0));
        if (wrote) c.cost.noteDisk(e.bytes, dt); // a touch is no disk figure
        c.spilled += 1;
    }

    /// The idle release: every entry but the pinned one goes. To disk only the few that `chats` asks for: each
    /// file is a whole state, and one for every point was eight times the chat's own (12-24). With a saver
    /// as many as its queue takes now: the rest at a later sweep, before anything is dropped.
    pub fn releaseIdle(c: *Cache) void {
        for (c.entries.items) |e| {
            if (e.filed or e.kind == .pinned) continue;
            if (if (c.chats) |h| h.idle(h.ctx, e) else true) {
                if (c.saver) |sv| if (!sv.takes(e.bytes)) return;
                c.spillOut(e, false);
            }
            e.filed = true;
        }
        while (c.lowest(null)) |at| {
            c.evictions += 1;
            c.remove(at);
        }
        for (c.entries.items) |e| e.filed = false;
    }

    /// Free memory down to `budget` bytes (the governor, lite mode, idle release), spilling
    /// what is worth reading back; the pinned entry stays.
    pub fn shrinkTo(c: *Cache, budget: usize) void {
        c.budget = budget;
        while (c.kept() > c.budget and c.evict(null, false)) {}
    }

    /// held: the copies plus every KV page, each once.
    fn account(c: *Cache, e: *Entry, dir: i2) void {
        const was = .{ c.copies, c.held - c.copies };
        defer {
            mem.prefix_states.resize(was[0], c.copies);
            mem.prefix_kv.resize(was[1], c.held - c.copies);
        }
        if (dir > 0) c.copies += e.snap.copy_bytes else c.copies -= e.snap.copy_bytes;
        if (dir > 0) c.held += e.snap.copy_bytes else c.held -= e.snap.copy_bytes;
        for (e.snap.layers) |l| if (l.kv) |kv| for (kv) |r| for (r.pages.items) |p| {
            const k = @intFromPtr(p);
            if (dir > 0) {
                const g = c.pages.getOrPutAssumeCapacity(k);
                if (!g.found_existing) {
                    g.value_ptr.* = .{ .n = 0, .bytes = r.pageBytes() };
                    c.held += r.pageBytes();
                }
                g.value_ptr.n += 1;
            } else if (c.pages.getPtr(k)) |g| {
                g.n -= 1;
                if (g.n == 0) {
                    c.held -= g.bytes;
                    _ = c.pages.remove(k);
                }
            }
        };
    }
};

fn pageCount(s: *const Snapshot) usize {
    var n: usize = 0;
    for (s.layers) |l| if (l.kv) |kv| for (kv) |r| {
        n += r.pages.items.len;
    };
    return n;
}

/// Whether s alone holds one of its KV pages.
fn soleHolder(s: *const Snapshot) bool {
    for (s.layers) |l| if (l.kv) |kv| for (kv) |r| for (r.pages.items) |p| {
        if (refs(p) == 1) return true;
    };
    return false;
}

/// The bytes of `st` that a snapshot copies.
fn copiesOf(st: *State) usize {
    var n = bytesFor(st);
    for (st.layers) |*ls| if (ls.attn) |*as| for (as.tables()) |r| {
        n -= r.heldBytes();
    };
    return n;
}

/// bytesOf a snapshot of `st`, without making it.
fn bytesFor(st: *State) usize {
    // x/streams ride in a snapshot's arena but are not counted either way: the
    // entry's bytes are asserted equal to this estimate
    var n: usize = 0;
    for (st.layers) |*ls| {
        if (ls.gdn) |g| n += std.mem.sliceAsBytes(g.s).len + std.mem.sliceAsBytes(g.hist).len;
        if (ls.attn) |*as| {
            n += std.mem.sliceAsBytes(as.tail).len;
            for (as.tables()) |r| n += r.heldBytes();
        }
        if (ls.ple) |p| n += std.mem.sliceAsBytes(p.hist).len + std.mem.sliceAsBytes(p.ring).len;
    }
    return n;
}

/// Copied state plus every KV page held (shared ones too: they stay pinned).
pub fn bytesOf(s: *const Snapshot) usize {
    var n = s.copy_bytes;
    for (s.layers) |l| if (l.kv) |kv| for (kv) |r| {
        n += r.heldBytes();
    };
    return n;
}

const testdata = @import("../../tests/testdata.zig");
const model_zig = @import("../models/qwen4/model.zig");

test {
    _ = @import("prefix_cache_test.zig");
}
