//! Reading a prompt: where it is cut, where points are saved, and whether it fits.
const std = @import("std");
pub const Snapshot = @import("../snapshot.zig").Snapshot;
const disk_cache = @import("../disk_cache.zig");
pub const prefill = @import("../../prompt_processing/prefill.zig");
const prefix_cache = @import("../prefix_cache.zig");
const pf_cut = @import("../../prompt_processing/pf_cut.zig");
const kv_room = @import("../../kv_cache/kv_room.zig");
const session_zig = @import("../session.zig");
const caller = @import("../../tenant.zig");
const Session = session_zig.Session;
pub const lcp = Session.lcp;
pub const Inside = Session.Inside;
const long_read = Session.long_read;
const Warmed = Session.Warmed;

/// Prefill prompt[start..], leaving prefix-cache entries at its marks and every
/// `every` tokens on the way.
pub fn prefillMarked(self: *Session, prompt: []const u32, start: usize, part: usize, sink: ?prefill.Sink) !?[]const f32 {
    var at = start;
    const fixed = self.marks(prompt, start, part);
    const img: ?usize = if (self.images.len > 0) self.images[0].start else null;
    var in: Inside = .{ .ss = self, .prompt = prompt, .img = img, .fixed = fixed };
    self.st.pf_want = in.want();
    defer self.st.pf_want = null;
    while (true) {
        const mk = self.nextCut(prompt, at, fixed, img);
        if (mk == 0) break;
        const t0 = self.generationNow();
        _ = try self.model.prefillFed(&self.st, prompt[at..mk], false, self.output, sink);
        if (self.prefixes) |pc| pc.cost.noteTps(mk - at, self.generationNow() - t0);
        self.share(prompt, if (isFixed(fixed, mk)) .marked else .periodic);
        at = mk;
    }
    return self.model.prefillFed(&self.st, prompt[at..], true, self.output, sink);
}

/// Whether cadence points are saved without cutting the prompt: each must end an index
/// group, and the state be in the codec entries are kept in (share).
pub fn savesInside(self: *const Session) bool {
    const pc = self.prefixes orelse return false;
    const g = self.model.cfg.idx_group;
    if (pc.every == 0 or pc.every % g != 0 or pc.wide_every % g != 0 or self.st.kv_codec != self.kv_base) return false;
    return true;
}

/// The next mark past `from` a prefill has to stop at (0: none): `fixed`'s, and of the
/// cadence's those that end a slice (all, where they cannot be saved on the way).
pub fn nextCut(self: *const Session, prompt: []const u32, from: usize, fixed: [3]usize, img: ?usize) usize {
    if (!self.savesInside()) return self.nextMark(prompt, from, fixed, img);
    var best = self.prefixes.?.nextEnd(from, prompt.len, img);
    for (fixed) |m| if (m > from and !onTheWay(m, prompt.len) and (best == 0 or m < best)) {
        best = m;
    };
    return best;
}

/// Whether a mark needs no cut: between the blocks the cadence's points stand between too, and with
/// no end so short behind it that its tokens would be summed one by one (pf_cut.zig).
pub fn onTheWay(m: usize, end: usize) bool {
    return m % pf_cut.block == 0 and end - m > pf_cut.short;
}

pub fn isFixed(fixed: [3]usize, at: usize) bool {
    return std.mem.indexOfScalar(usize, &fixed, at) != null;
}

/// The next place past `from` where prefill leaves a prefix-cache entry (0: none): the
/// first of `fixed` (marks) and the cache's periodic ones; `img`: the first image's start.
pub fn nextMark(self: *const Session, prompt: []const u32, from: usize, fixed: [3]usize, img: ?usize) usize {
    var best: usize = 0;
    for (fixed) |m| if (m > from and (best == 0 or m < best)) {
        best = m;
    };
    if (self.prefixes) |pc| {
        const p = pc.nextPeriodic(from, prompt.len, img);
        if (p > 0 and (best == 0 or p < best)) best = p;
    }
    return best;
}

/// How much of `prompt` this state's last prompt or history shares (before reuse).
pub fn near(self: *const Session, prompt: []const u32) usize {
    if (self.tenant != caller.current) return 0;
    return @max(lcp(self.history.items, prompt), lcp(self.snap_tokens.items, prompt));
}

/// Where prompt[from..] leaves prefix-cache entries, ascending (0: unused): the system
/// turns' ends (turn) and `part`, where it parts from another conversation.
pub fn marks(self: *const Session, prompt: []const u32, from: usize, part: usize) [3]usize {
    const pc = self.prefixes orelse return @splat(0);
    const tm = if (self.turn) |t| prefix_cache.turnMarks(prompt, t) else [2]usize{ 0, 0 };
    var m = [3]usize{ part, tm[0], tm[1] };
    // a long prompt is not cut where it parts: the few tokens behind would stream every expert once
    // more. The point stands up to a block or two before, and is saved on the way.
    if (prompt.len - @min(from, prompt.len) >= long_read and self.savesInside() and part < prompt.len) {
        m[0] = part - part % pf_cut.block;
        if (!onTheWay(m[0], prompt.len)) m[0] -|= pf_cut.block;
    }
    for (&m) |*x| {
        const img = self.images.len > 0 and self.images[0].start < x.*;
        if (x.* <= from or x.* < pc.min_len or x.* >= prompt.len or img) x.* = 0;
    }
    std.mem.sort(usize, &m, {}, std.sort.asc(usize));
    return m;
}

/// File the state as the end of prompt[0..pos] (not one kv_room switched to NVFP4).
pub fn share(self: *Session, prompt: []const u32, kind: prefix_cache.Kind) void {
    if (self.st.kv_codec != self.kv_base) return;
    const pc = self.prefixes.?;
    self.say(pc, prompt, self.st.pos);
    defer pc.aside, pc.base, pc.tenant = .{ false, false, 0 };
    pc.putKind(&self.st, prompt[0..self.st.pos], kind) catch {};
}

/// Tell the cache what prompt[0..pos] is, put next: the end of the system text, or of no use to
/// another chat (past it, in one that nobody goes on with).
pub fn say(self: *const Session, pc: *prefix_cache.Cache, prompt: []const u32, pos: usize) void {
    const ends = if (self.turn) |t| prefix_cache.bases(prompt, t) else [2]usize{ 0, 0 };
    // (the folder's own part of it, when it is quicker read again than worth a file of 125 MB)
    const short = ends[1] > 0 and ends[0] - ends[1] < 80;
    pc.base = pos > 0 and (pos == ends[1] or (pos == ends[0] and !short));
    pc.aside = self.aside != .no and pos > ends[0];
    pc.tenant = self.tenant;
}

/// Prefill `prefix[start..]` for warm(), switching to NVFP4 first if BF16 would
/// not fit and the prefix is past nvfp4_after (kv_room's check): warm prefills
/// long system prefixes that must not grow BF16 either.
pub fn roomForWarm(self: *Session, prefix_len: usize, start: usize) !void {
    _ = start;
    const total = @min(self.max_context, prefix_len);
    if (try kv_room.check(self.model, &self.st, total) == .keep) return;
    if (self.startNvfp4()) return;
    if (self.snap) |*sn| sn.release();
    self.snap_tokens.clearRetainingCapacity();
    kv_room.toNvfp4(&self.st, self.model) catch |e| {
        self.forget();
        return e;
    };
}

/// The state at the end of `prefix` as the shared prefix cache's pinned entry, for the
/// chats that start with it (serve's system prompt and tools): held there already, read
/// back from the spill store (a restart), or prefilled once; this session is left at its
/// end. A stop (SIGINT/SIGTERM) ends the prefill at its next chunk.
pub fn warm(self: *Session, prefix: []const u32) !Warmed {
    const pc = self.prefixes orelse return error.NoPrefixCache;
    if (prefix.len < pc.min_len) return error.PrefixTooShort; // the cache would not keep it
    if (pc.pin(prefix)) return .held;
    self.images = &.{};
    self.forget();
    // a saved state that ends at `prefix` matches a prompt one token longer: the next turn
    const probe = if (self.turn) |t| try std.mem.concat(self.gpa, u32, &.{ prefix, &.{t} }) else try self.gpa.dupe(u32, prefix);
    defer self.gpa.free(probe);
    const start = (try self.reuse(probe)).start; // the spill store, or the template's turn shared
    const how: Warmed = if (start == prefix.len and self.reuse_src == .disk) .disk else .prefilled;
    if (start < prefix.len) {
        try self.roomForWarm(prefix.len, start);
        const hook = self.st.chunk_hook;
        defer self.st.chunk_hook = hook;
        self.st.chunk_hook = .{ .ctx = self, .f = stopped, .stop = stopped };
        _ = try self.model.prefillFed(&self.st, prefix[start..], false, self.output, null);
    }
    self.history.shrinkRetainingCapacity(start);
    try self.history.appendSlice(self.gpa, prefix[start..]);
    self.share(prefix, .pinned);
    if (!pc.pin(prefix)) return error.NotKept; // larger than the whole budget
    return how;
}

pub fn stopped(_: *anyopaque) anyerror!void {
    if (@import("../../../operating_systems/shutdown.zig").requested()) return error.ShuttingDown;
}

/// Held in 4 bits though chats start in more (kv_room.zig: memory was short).
pub fn in4(self: *const Session) bool {
    return self.st.kv_codec == .nvfp4 and self.kv_base != .nvfp4;
}

/// Start in NVFP4 before the first token (kv_room chose it: BF16 or int8 would not fit
/// and the request is past nvfp4_after). kv_base (a new conversation) is untouched.
pub fn startNvfp4(self: *Session) bool {
    if (self.st.pos != 0 or self.st.kv_codec == .nvfp4 or self.st.kv_f32) return false;
    if (self.model.cfg.head_dim % @import("../../kv_cache/nvfp4.zig").blk != 0) return false;
    self.st.kv_codec = .nvfp4;
    return true;
}

/// Room in RAM for the prompt's and the reply's KV (after reuse, before prefill): keep
/// the codec, re-encode or start NVFP4 (decided from this request's length), or
/// error.ContextTooLargeForMemory with kv_room.last_fit the prompt that would fit.
/// Returns the reply tokens granted: max_tokens, cut to the context and to what fits in
/// RAM now (the reply then ends with finish "length"). Refused for the reply's horizon
/// alone, a request is admitted with that cut while min(max_tokens, replyFloor()) fits,
/// in its codec as it is: the cut never switches it to NVFP4.
pub fn room(self: *Session, prompt_len: usize, max_tokens: usize) !usize {
    const total = @min(self.max_context, prompt_len +| @min(max_tokens, kv_room.reply_horizon));
    const floor = @min(max_tokens, kv_room.replyFloor());
    var reach: usize = undefined;
    if (kv_room.check(self.model, &self.st, total)) |c| {
        // counted before a switch, as check() counted it (the BF16 rows it frees)
        reach = kv_room.reach(self.model, &self.st, total, c);
        // a context set to the RAM budget's fit clamps `total` to it, so the check
        // passes whatever the reply's room: the same floor applies (RAM binds, not --ctx)
        if (reach < prompt_len +| floor) return refuseFor(reach, floor);
        if (c != .keep) try self.toNvfp4Now();
    } else |e| {
        if (e != error.ContextTooLargeForMemory) return e;
        reach = kv_room.reach(self.model, &self.st, total, .keep);
        if (reach < prompt_len +| floor) return refuseFor(reach, floor);
        if (try kv_room.check(self.model, &self.st, reach) != .keep) return e;
    }
    self.granted = @min(max_tokens, self.max_context -| prompt_len, reach - prompt_len);
    return self.granted.?;
}

/// Refused for memory: kv_room.last_fit is the prompt that fits with a short reply.
pub fn refuseFor(fit: usize, floor: usize) error{ContextTooLargeForMemory} {
    kv_room.last_fit = fit -| floor;
    return error.ContextTooLargeForMemory;
}

/// max_tokens as the last admission granted it (room's cut to the context and to RAM).
pub fn replyCap(self: *const Session, max_tokens: usize) usize {
    return @min(max_tokens, self.granted orelse max_tokens);
}

/// kv_room chose NVFP4: start in it, or re-encode the held BF16 KV.
pub fn toNvfp4Now(self: *Session) !void {
    if (self.startNvfp4()) return; // empty state: nothing to re-encode
    // the snapshot shares the BF16 pages: drop it so they go back
    if (self.snap) |*sn| sn.release();
    self.snap_tokens.clearRetainingCapacity();
    // it converts layer by layer: failed half way, the KV is neither codec's
    kv_room.toNvfp4(&self.st, self.model) catch |e| {
        self.forget();
        return e;
    };
}

/// After prefilling prompt[start..]: the history, the end-of-prompt snapshot and, after
/// real work, the disk cache.
pub fn endPrompt(self: *Session, prompt: []const u32, start: usize) !void {
    try self.history.appendSlice(self.gpa, prompt[start..]);
    if (self.mid_reply) return;
    if (self.snap == null) self.snap = try Snapshot.init(self.gpa, &self.st);
    try self.snap.?.save(&self.st);
    self.snap_tokens.clearRetainingCapacity();
    try self.snap_tokens.appendSlice(self.gpa, prompt);
    self.unfile();
    // only after real work: a routine turn that added a little should not rewrite 300 MB
    if (self.disk) |d| if (self.tenant == 0 and prompt.len - start >= 1024) {
        if (d.saver) |sv| sv.offer(&self.st, prompt, d.dir, d.variant) else disk_cache.save(d.io, self.gpa, d.dir, &self.st, prompt, d.variant) catch {};
    };
}
