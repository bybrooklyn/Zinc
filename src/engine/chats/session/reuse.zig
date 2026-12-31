//! What of a new prompt is there already: in the slot, among the saved points, on disk.
const std = @import("std");
const disk_cache = @import("../disk_cache.zig");
const prefix_cache = @import("../prefix_cache.zig");
const ConvStore = @import("../conv_store.zig").Store;
const session_zig = @import("../session.zig");
const caller = @import("../../tenant.zig");
const Session = session_zig.Session;

/// The state filed is no longer the one held.
pub fn unfile(self: *Session) void {
    if (self.conv_saved > 0) if (self.conv) |cs| cs.hold(self, null);
    self.conv_saved = 0;
}

/// File the end-of-prompt state in `conv` unless it is there already (an idle,
/// evicted or shut-down conversation; the state must be on the host).
pub fn saveConv(self: *Session) void {
    if (!self.convPending()) return;
    const n = self.snap_tokens.items.len;
    // failed: not tried again for this state (cut short by a stop: still pending)
    self.conv.?.save(&self.snap.?, self.snap_tokens.items) catch |e| if (e == error.Interrupted) return;
    self.conv_saved = n;
    self.conv.?.hold(self, self.conv.?.entryOf(self.snap.?.codec, self.snap_tokens.items));
}

/// Whether saveConv has a state to file.
pub fn convPending(self: *const Session) bool {
    const cs = self.conv orelse return false;
    if (self.aside == .over or self.tenant != 0) return false;
    const sn = if (self.snap) |*x| x else return false;
    const n = self.snap_tokens.items.len;
    return n >= cs.min_tokens and n != self.conv_saved and n == sn.pos and sn.spans_len == 0 and !sn.kv_f32;
}

/// Restore from `conv` (or the prefix cache's spill store) if it holds more of `prompt`
/// than `have` tokens and reading it beats prefilling the difference.
/// wiped: a load failed after the state was forgotten (nothing in memory is left).
pub fn convRestore(self: *Session, prompt: []const u32, have: usize) enum { no, yes, wiped } {
    if (@import("../../text_generation/many_chats/exact.zig").on() or self.tenant != 0) return .no; // the files are the owner's
    const cost: prefix_cache.Cost = if (self.prefixes) |pc| pc.cost else .{};
    const spill = if (self.prefixes) |pc| pc.spill else null;
    var cs: *ConvStore = undefined;
    var codec = self.kv_base;
    var best: ?@import("../conv_store.zig").Entry = null;
    // any codec: kv_room may have switched the saved conversation to NVFP4, and the codec new
    // ones start in (--kv, the GPU) may have been another then
    for ([_]?*ConvStore{ self.conv, if (spill != null and spill != self.conv) spill else null }) |c| {
        const store = c orelse continue;
        for (std.enums.values(@TypeOf(codec))) |k| {
            best = store.matchPast(prompt, k, if (best) |b| b.n else have) orelse continue;
            codec = k;
            cs = store;
        }
    }
    const e = best orelse return .no;
    if (!cost.reloadWins(e.n - have, e.size) or (self.images.len > 0 and self.images[0].start < e.n)) return .no;
    const t0 = self.generationNow();
    self.forget();
    self.st.kv_codec = codec; // the file's (forget went back to kv_base)
    const n = cs.load(&self.st, prompt, e) orelse {
        self.forget(); // a file that failed halfway may have touched the state
        return .wiped;
    };
    self.history.appendSlice(self.gpa, prompt[0..n]) catch {
        self.forget();
        return .wiped;
    };
    self.restore_ns = self.generationNow() - t0;
    self.restored_tokens = n;
    self.conv_loads += 1;
    return .yes;
}

/// Whether the state's images match the prompt's images that start before `upto`.
pub fn imagesMatch(self: *const Session, upto: usize) bool {
    var n: usize = 0;
    for (self.images) |img| {
        if (img.start >= upto) break;
        if (n >= self.img_hashes.items.len or self.img_hashes.items[n] != img.hash or self.st.spans.items[n].start != img.start) return false;
        n += 1;
    }
    return n == self.st.spans.items.len or (n < self.st.spans.items.len and self.st.spans.items[n].start >= upto);
}

pub fn lcp(a: []const u32, b: []const u32) usize {
    const n = @min(a.len, b.len);
    for (0..n) |i| if (a[i] != b[i]) return i;
    return n;
}

pub fn extends(prefix: []const u32, prompt: []const u32) bool {
    return prefix.len > 0 and prefix.len < prompt.len and std.mem.eql(u32, prefix, prompt[0..prefix.len]);
}

/// Where `prompt` starts after reusing this state, its snapshot, the shared prefix
/// cache or the disk cache (the rest is to prefill); the prompt's new images go into
/// the state. kept: the state is the last one, or the snapshot's (not rebuilt).
pub fn reuse(self: *Session, prompt: []const u32) !struct { start: usize, kept: bool, hit: bool = false } {
    if (self.tenant != caller.current) { // another caller's tokens: none of them count
        self.forget();
        self.tenant = caller.current;
    }
    const images = self.images;
    var start: usize = 0;
    var kept = true;
    var src: prefix_cache.Source = .slot;
    var own = if ((extends(self.history.items, prompt) or (prompt.len > 0 and std.mem.eql(u32, self.history.items, prompt))) and self.imagesMatch(self.history.items.len)) self.history.items.len else 0;
    // not one a switched conversation left (kv_room): this one starts in its own codec
    const shared = if (self.prefixes) |pc| blk: {
        pc.tenant = self.tenant;
        defer pc.tenant = 0;
        break :blk if (pc.match(prompt, images)) |e| (if (e.snap.codec == self.kv_base) e else null) else null;
    } else null;
    var snap_len = if (self.snap != null and self.snap.?.intact() and (extends(self.snap_tokens.items, prompt) or (prompt.len > 0 and std.mem.eql(u32, self.snap_tokens.items, prompt)))) self.snap_tokens.items.len else 0;
    self.restored_tokens = 0;
    self.restore_ns = 0;
    self.reuse_src = null;
    const conv = self.convRestore(prompt, @max(own, snap_len, if (shared) |x| x.len else 0));
    if (conv == .wiped) { // only the shared prefixes and the disk cache are left
        own = 0;
        snap_len = 0;
    }
    if (conv == .yes) {
        start = self.history.items.len;
        kept = false;
        src = .disk;
    } else if (own > 0 and (shared == null or shared.?.len <= own)) {
        start = own;
    } else if (shared != null and shared.?.len > snap_len) {
        try shared.?.snap.restore(&self.st);
        self.img_hashes.clearRetainingCapacity();
        self.history.clearRetainingCapacity();
        try self.history.appendSlice(self.gpa, prompt[0..shared.?.len]);
        start = shared.?.len;
        kept = false;
        src = .shared;
        self.prefixes.?.hit(shared.?);
    } else if (snap_len > 0 and blk: {
        try self.snap.?.restore(&self.st);
        self.img_hashes.shrinkRetainingCapacity(self.st.spans.items.len);
        break :blk self.imagesMatch(self.snap_tokens.items.len);
    }) {
        start = self.snap_tokens.items.len;
        self.history.clearRetainingCapacity();
        try self.history.appendSlice(self.gpa, self.snap_tokens.items);
    } else {
        self.forget();
        kept = false;
        if (if (self.tenant == 0) self.disk else null) |d| {
            const hit = disk_cache.load(d.io, self.gpa, d.dir, &self.st, prompt, d.variant) catch null;
            // a cached state has no images: no use if the prompt has one inside it
            if (hit != null and (images.len == 0 or images[0].start >= hit.?)) {
                start = hit.?;
                try self.history.appendSlice(self.gpa, prompt[0..start]);
                self.disk_loads += 1;
                src = .disk;
            } else self.forget(); // a file that failed halfway may have touched the state
        }
    }
    if (start > 0) self.prefix_reuses += 1;
    self.reused_tokens = start;
    self.reuse_src = if (start == 0) null else src;
    if (self.prefixes) |pc| pc.noteReuse(src, start);
    // the new images go into the state at their places in the prompt
    for (images) |img| {
        if (img.start < start) continue;
        try self.st.addImage(img.start, img.h, img.w, img.emb);
        try self.img_hashes.append(self.gpa, img.hash);
    }
    // an exact retry: the state already holds every token, so the first token
    // comes from the head over its last hidden state (nothing new to feed).
    // hit is set by the callers that prefill; the serial path reads it here.
    return .{ .start = start, .kept = kept, .hit = start == prompt.len and prompt.len > 0 };
}
