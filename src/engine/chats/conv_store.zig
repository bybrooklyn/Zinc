//! Saved conversations (~/.zinc/cache/conv): each idle, evicted or shut-down conversation's
//! end-of-prompt state in one file named by a hash of its tokens and their count, so any
//! later prompt that extends it (another client, a restart) restores it instead of
//! prefilling. Files past the byte budget go oldest first; a hit refreshes its mtime.
const std = @import("std");
const conv_file = @import("conv_file.zig");
const State = @import("../models/qwen4/state.zig").State;
const KvCodec = @import("../models/qwen4/state.zig").KvCodec;
const Snapshot = @import("snapshot.zig").Snapshot;
const shutdown = @import("../../operating_systems/shutdown.zig");

pub const auto_min: u64 = 1 << 29;
pub const auto_max: u64 = 20 << 30;

/// The default budget: a tenth of the filesystem's free space, within 0.5 and 20 GiB (a chat takes about 130 MB).
pub fn autoBudget(free: u64) u64 {
    return std.math.clamp(free / 10, auto_min, auto_max);
}

/// Free bytes on the filesystem holding `path` (tests swap it).
pub var freeBytes: *const fn (path: []const u8) u64 = realFree;

fn realFree(path: []const u8) u64 {
    const fs = @import("../../app/setup/fsinfo.zig");
    return if (fs.stat(fs.existing(path))) |s| s.free else auto_max * 10;
}

/// A file: its tokens' hash and count. n 0: a long prompt's state (disk_cache.zig), one directory up.
pub const Entry = struct { hash: u64, n: u64, size: u64 = 0, mtime: i96 = 0 };

pub const Store = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    dir: []const u8,
    variant: u64,
    budget: u64,
    /// Shorter conversations are cheap to prefill again (each file has ~60 MB of fixed state).
    min_tokens: usize = 2048,
    /// Starts a turn (<|im_start|>). Known: of the shorter files that a chat's new one covers, these stay: of
    /// its system text (new chats start from it: all, and the part for every folder), and the last before what a
    /// person wrote last (they edit it).
    turn: ?u32 = null,
    /// The budget follows the disk (autoBudget), looked at again at each save.
    auto: bool = false,
    lock: std.atomic.Mutex = .unlocked, // one budget pass at a time; guards open
    /// The files of the chats that are open: the budget never takes them.
    open: [32]?Open = @splat(null),
    saves: std.atomic.Value(u64) = .init(0),
    loads: std.atomic.Value(u64) = .init(0),

    const Open = struct { who: *const anyopaque, e: Entry };

    /// `who` (a slot's session) has the state of the file `e`; null: no longer.
    pub fn hold(self: *Store, who: *const anyopaque, e: ?Entry) void {
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
        defer self.lock.unlock();
        for (&self.open) |*x| if (x.* != null and x.*.?.who == who) {
            x.* = null;
        };
        const f = e orelse return;
        for (&self.open) |*x| if (x.* == null) {
            x.* = .{ .who = who, .e = f };
            return;
        };
    }

    pub fn entryOf(self: *const Store, codec: KvCodec, tokens: []const u32) Entry {
        return .{ .hash = keyHash(self.seed(codec), tokens), .n = tokens.len };
    }

    /// Delete the files of the states that `m` says are a deleted chat's; how many. One that another chat's
    /// file or `others` (what the server holds of them) goes on from stays, as that one's: it has nothing past
    /// what the two share.
    pub fn forget(self: *Store, m: anytype, others: []const Held) !usize {
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
        defer self.lock.unlock();
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const F = struct { path: []const u8, tokens: []const u32 };
        var mine: std.ArrayList(F) = .empty;
        var theirs: std.ArrayList(Held) = .empty;
        try theirs.appendSlice(a, others);
        const conv = std.mem.eql(u8, std.fs.path.basename(self.dir), "conv");
        for ([_]?[]const u8{ self.dir, if (conv) std.fs.path.dirname(self.dir) else null }, [_][]const u8{ ".conv", ".state" }) |dir, ext| {
            var d = std.Io.Dir.cwd().openDir(self.io, dir orelse continue, .{ .iterate = true }) catch continue;
            defer d.close(self.io);
            var it = d.iterate();
            while (try it.next(self.io)) |f| {
                if (!std.mem.endsWith(u8, f.name, ext)) continue;
                const p = try std.fs.path.join(a, &.{ dir.?, f.name });
                const x = conv_file.peek(self.io, a, p) orelse continue;
                if (m.is(x.chat, x.tokens)) try mine.append(a, .{ .path = p, .tokens = x.tokens }) else try theirs.append(a, .{ .chat = x.chat, .tokens = x.tokens });
            }
        }
        var n: usize = 0;
        for (mine.items) |f| {
            if (m.keeps(f.tokens)) continue;
            if (heir(theirs.items, f.tokens)) |chat| {
                conv_file.mark(self.io, f.path, chat);
                continue;
            }
            std.Io.Dir.cwd().deleteFile(self.io, f.path) catch continue;
            n += 1;
        }
        return n;
    }

    /// Keep the budget now: at serve's start, and after a long prompt's state was written.
    pub fn trim(self: *Store) void {
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
        defer self.lock.unlock();
        if (self.auto) self.budget = autoBudget(freeBytes(self.dir));
        self.prune(&.{}, null, .bf16, false) catch {};
    }

    /// Tests: called after each finished save, on the thread that wrote it, with the
    /// file's bytes and the save's wall time (like disk_cache.on_save).
    pub var on_save: ?*const fn (bytes: u64, ns: u64) void = null;

    /// The directory is made uncompressed (chattr +m) so restores read at disk speed.
    pub fn init(io: std.Io, gpa: std.mem.Allocator, dir: []const u8, variant: u64, budget: u64) Store {
        std.Io.Dir.cwd().createDirPath(io, dir) catch {};
        noCompress(io, dir);
        return .{ .io = io, .gpa = gpa, .dir = dir, .variant = variant, .budget = budget };
    }

    /// A store whose budget is autoBudget of its disk's free space.
    pub fn initAuto(io: std.Io, gpa: std.mem.Allocator, dir: []const u8, variant: u64) Store {
        var s = init(io, gpa, dir, variant, autoBudget(freeBytes(dir)));
        s.auto = true;
        return s;
    }

    pub fn seed(self: *const Store, codec: KvCodec) u64 {
        return self.variant ^ (@as(u64, @backingInt(codec)) +% 0x9E37_79B9_7F4A_7C15);
    }

    /// The longest saved conversation `prompt` extends (with a token left to feed).
    pub fn match(self: *const Store, prompt: []const u32, codec: KvCodec) ?Entry {
        return self.matchPast(prompt, codec, 0);
    }

    /// match for one of more than `have` tokens (the others are not looked at).
    pub fn matchPast(self: *const Store, prompt: []const u32, codec: KvCodec, have: u64) ?Entry {
        var d = std.Io.Dir.cwd().openDir(self.io, self.dir, .{ .iterate = true }) catch return null;
        defer d.close(self.io);
        var best: ?Entry = null;
        var buf: [64]u8 = undefined;
        var it = d.iterate();
        while (it.next(self.io) catch null) |e| {
            const x = parseName(e.name) orelse continue;
            if (x.n >= prompt.len or x.n <= (if (best) |b| b.n else have)) continue;
            if (keyHash(self.seed(codec), prompt[0..@intCast(x.n)]) == x.hash) best = x;
        }
        if (best) |*b| if (d.statFile(self.io, nameOf(&buf, b.*), .{})) |st| {
            b.size = st.size;
        } else |_| {};
        return best;
    }

    /// Restore `st` (freshly reset) from the file `e`: tokens covered, null if it is no use.
    pub fn load(self: *Store, st: *State, prompt: []const u32, e: Entry) ?usize {
        var buf: [64]u8 = undefined;
        const p = std.fmt.allocPrint(self.gpa, "{s}/{s}", .{ self.dir, nameOf(&buf, e) }) catch return null;
        defer self.gpa.free(p);
        // names carry the variant and codec: a file that fails to load is damaged
        const n = (conv_file.load(self.io, self.gpa, p, st, prompt, self.variant) catch |err| {
            if (err == error.BadState) std.Io.Dir.cwd().deleteFile(self.io, p) catch {}; // not a transient read or stat error
            return null;
        }) orelse return null;
        touch(self.io, p);
        _ = self.loads.fetchAdd(1, .monotonic);
        return n;
    }

    /// Save `snap` (the state after `tokens`); the files it extends go, then the budget is kept.
    pub fn save(self: *Store, snap: *const Snapshot, tokens: []const u32) !void {
        if (tokens.len < self.min_tokens) return;
        _ = try self.saveWith(snap, tokens, true);
    }

    /// save for the prefix cache's evicted entries: any length (the caller weighed it), and
    /// the shorter files of the same tokens stay (an edit resumes from them).
    pub fn saveKeep(self: *Store, snap: *const Snapshot, tokens: []const u32) !void {
        _ = try self.saveWith(snap, tokens, false);
    }

    /// saveKeep, saying whether it wrote (false: the file was there, only touched).
    pub fn saveKeepWrote(self: *Store, snap: *const Snapshot, tokens: []const u32) !bool {
        return self.saveWith(snap, tokens, false);
    }

    /// A routine prefix-cache spill (an eviction under serving load, not an explicit
    /// shrink/idle release): prune shorter files of the same tokens, as `save` does.
    /// Periodic spills at growing lengths would otherwise leave one file per cadence
    /// step forever (serve-soak: +0.3 files/turn until the byte budget thrashes).
    pub fn saveSpillWrote(self: *Store, snap: *const Snapshot, tokens: []const u32) !bool {
        return self.saveWith(snap, tokens, true);
    }

    fn saveWith(self: *Store, snap: *const Snapshot, tokens: []const u32, prune_shorter: bool) !bool {
        const t0 = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
        const e = self.entryOf(snap.codec, tokens);
        var buf: [64]u8 = undefined;
        const final = try std.fmt.allocPrint(self.gpa, "{s}/{s}", .{ self.dir, nameOf(&buf, e) });
        defer self.gpa.free(final);
        if (!prune_shorter) { // held already: refresh it
            if (std.Io.Dir.cwd().statFile(self.io, final, .{})) |_| {
                touch(self.io, final);
                return false;
            } else |_| {}
        }
        var r: [8]u8 = undefined;
        self.io.random(&r);
        const tmp = try std.fmt.allocPrint(self.gpa, "{s}.{x}.tmp", .{ final, std.mem.readInt(u64, &r, .little) });
        defer self.gpa.free(tmp);
        const cwd = std.Io.Dir.cwd();
        shutdown.temp(tmp); // a forced exit deletes it too
        defer shutdown.temp(null);
        const size = conv_file.save(self.io, self.gpa, tmp, snap, tokens, self.variant) catch |err| {
            cwd.deleteFile(self.io, tmp) catch {};
            return err;
        };
        cwd.rename(tmp, cwd, final, self.io) catch |err| {
            cwd.deleteFile(self.io, tmp) catch {};
            return err;
        };
        _ = self.saves.fetchAdd(1, .monotonic);
        if (on_save) |f| f(size, @intCast(@max(0, std.Io.Timestamp.now(self.io, .awake).nanoseconds - t0)));
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
        defer self.lock.unlock();
        if (self.auto) self.budget = autoBudget(freeBytes(self.dir)); // a filling disk lowers it
        self.prune(tokens, e, snap.codec, prune_shorter) catch {};
        return true;
    }

    /// `keep`: just written, the state after `tokens` (null: none was).
    fn prune(self: *Store, tokens: []const u32, keep: ?Entry, codec: KvCodec, prune_shorter: bool) !void {
        var d = try std.Io.Dir.cwd().openDir(self.io, self.dir, .{ .iterate = true });
        defer d.close(self.io);
        var list: std.ArrayList(Entry) = .empty;
        defer list.deinit(self.gpa);
        var it = d.iterate();
        var buf: [64]u8 = undefined;
        const pc = @import("prefix_cache.zig");
        const base = if (self.turn) |t| pc.bases(tokens, t) else [2]usize{ 0, 0 };
        const said = if (self.turn) |t| pc.lastSaid(tokens, t) else 0;
        var last: ?Entry = null;
        while (try it.next(self.io)) |f| {
            const st = d.statFile(self.io, f.name, .{}) catch continue;
            var x = parseName(f.name) orelse {
                // a save that never finished (a crash): gone after an hour
                const age = std.Io.Timestamp.now(self.io, .real).nanoseconds - st.mtime.nanoseconds;
                if (std.mem.endsWith(u8, f.name, ".tmp") and age > std.time.ns_per_hour) d.deleteFile(self.io, f.name) catch {};
                continue;
            };
            x.size = st.size;
            x.mtime = st.mtime.nanoseconds;
            // a shorter state of this conversation: the new file covers it
            if (prune_shorter and x.n < tokens.len and x.n != base[0] and x.n != base[1] and keyHash(self.seed(codec), tokens[0..@intCast(x.n)]) == x.hash) {
                const was = last;
                if (x.n <= said and (was == null or x.n > was.?.n)) {
                    last = x;
                    x = was orelse continue;
                }
                d.deleteFile(self.io, nameOf(&buf, x)) catch {};
                continue;
            }
            try list.append(self.gpa, x);
        }
        if (last) |x| try list.append(self.gpa, x);
        var up = if (std.mem.eql(u8, std.fs.path.basename(self.dir), "conv")) std.Io.Dir.cwd().openDir(self.io, std.fs.path.dirname(self.dir) orelse ".", .{ .iterate = true }) catch null else null;
        defer if (up) |*u| u.close(self.io);
        if (up) |u| try states(self.io, self.gpa, u, &list);
        var safe: [32]Entry = undefined;
        var n: usize = 0;
        for (self.open) |o| if (o) |x| {
            safe[n] = x.e;
            n += 1;
        };
        const gone = try victims(self.gpa, list.items, self.budget, keep, safe[0..n]);
        defer self.gpa.free(gone);
        for (gone) |x| (if (x.n == 0) up.? else d).deleteFile(self.io, nameOf(&buf, x)) catch {};
    }
};

/// The long prompts' states in `d`.
fn states(io: std.Io, a: std.mem.Allocator, d: std.Io.Dir, list: *std.ArrayList(Entry)) !void {
    var it = d.iterate();
    while (try it.next(io)) |f| {
        if (f.name.len != 22 or !std.mem.endsWith(u8, f.name, ".state")) continue;
        const hash = std.fmt.parseInt(u64, f.name[0..16], 16) catch continue;
        const st = d.statFile(io, f.name, .{}) catch continue;
        try list.append(a, .{ .hash = hash, .n = 0, .size = st.size, .mtime = st.mtime.nanoseconds });
    }
}

fn same(x: Entry, y: Entry) bool {
    return x.hash == y.hash and x.n == y.n;
}

/// Oldest first, the files to delete so the rest fit `budget`. Never `keep` (just saved; null: the
/// one used last), nor those of `open` chats, also where they alone are more than the budget.
pub fn victims(a: std.mem.Allocator, files: []Entry, budget: u64, keep: ?Entry, open: []const Entry) ![]Entry {
    std.mem.sort(Entry, files, {}, struct {
        fn older(_: void, x: Entry, y: Entry) bool {
            return x.mtime < y.mtime;
        }
    }.older);
    const last = keep orelse if (files.len > 0) files[files.len - 1] else return &.{};
    var total: u64 = 0;
    for (files) |f| total += f.size;
    var out: std.ArrayList(Entry) = .empty;
    errdefer out.deinit(a);
    for (files) |f| {
        if (total <= budget) break;
        if (same(f, last) or for (open) |o| {
            if (same(f, o)) break true;
        } else false) continue;
        try out.append(a, f);
        total -= f.size;
    }
    return out.toOwnedSlice(a);
}

/// Something kept of a chat: its mark, its tokens.
pub const Held = struct { chat: u32, tokens: []const u32 };

/// The mark of one that goes on from `start`; null: none does.
pub fn heir(list: []const Held, start: []const u32) ?u32 {
    return for (list) |x| {
        if (std.mem.startsWith(u32, x.tokens, start)) break x.chat;
    } else null;
}

/// A chat's mark in what is kept of it, never 0.
pub fn chatKey(id: []const u8) u32 {
    return @as(u32, @truncate(std.hash.Wyhash.hash(0, id))) | 1;
}

pub fn keyHash(seed: u64, tokens: []const u32) u64 {
    return std.hash.Wyhash.hash(seed, std.mem.sliceAsBytes(tokens));
}

pub fn nameOf(buf: *[64]u8, e: Entry) []const u8 {
    return (if (e.n == 0) std.fmt.bufPrint(buf, "{x:0>16}.state", .{e.hash}) else std.fmt.bufPrint(buf, "{x:0>16}-{d}.conv", .{ e.hash, e.n })) catch unreachable;
}

pub fn parseName(name: []const u8) ?Entry {
    if (!std.mem.endsWith(u8, name, ".conv") or name.len < 23 or name[16] != '-') return null;
    const hash = std.fmt.parseInt(u64, name[0..16], 16) catch return null;
    const n = std.fmt.parseInt(u64, name[17 .. name.len - 5], 10) catch return null;
    return .{ .hash = hash, .n = n };
}

pub fn touch(io: std.Io, path: []const u8) void {
    const f = std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write }) catch return;
    defer f.close(io);
    f.setTimestampsNow(io) catch {};
}

/// chattr +m (btrfs: no compression for files made here); a no-op elsewhere.
fn noCompress(io: std.Io, dir: []const u8) void {
    if (@import("builtin").os.tag != .linux) return; // raw Linux syscalls below
    const linux = std.os.linux;
    var d = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return; // not O_PATH: ioctl needs a real fd
    defer d.close(io);
    var flags: c_long = 0;
    if (linux.errno(linux.ioctl(d.handle, 0x80086601, @intFromPtr(&flags))) != .SUCCESS) return; // FS_IOC_GETFLAGS
    flags |= 0x400; // FS_NOCOMP_FL
    _ = linux.ioctl(d.handle, 0x40086602, @intFromPtr(&flags)); // FS_IOC_SETFLAGS
}
