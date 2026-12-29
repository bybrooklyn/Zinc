//! Conversations on disk (docs/29): `<dir>/<id>.jsonl`, one record a line, appended with
//! fsync; `<dir>/index.json` (atomic rewrite) lists them with titles, previews and search
//! text. Records: {"t":"conv",id,created,title} first, {"t":"msg",msg:{id,role,...}} adds a
//! message or replaces the one with its id, {"t":"drop",id}, {"t":"title",title}, and the
//! compaction pair {"t":"compact",rec} and {"t":"uncompact",id,hold_until?}. The terminal adds
//! {"t":"place",folder,by}: where the chat works, and who began it; {"t":"from",id,row}: it was
//! shortened from that one, which went over into it from that message on. A torn
//! or bad line is skipped. The index is a cache that only `list` keeps: it rebuilds the entries
//! whose file size changed. (Each message used to renew its entry, out of the whole conversation.)
//! A terminal chat gives what it adds to a thread of its own (`Store.pen`).
const std = @import("std");
const private = @import("../../operating_systems/private.zig");
const libc = @import("../../operating_systems/pc.zig").c;
const js = @import("../api/formats/json_fast.zig");
const Pen = @import("../../operating_systems/pen.zig").Pen;
const turn_lock = @import("../../operating_systems/turn_lock.zig");
const Value = std.json.Value;

/// Who began a chat in a terminal: the user, a script of theirs (zinc -p), or another agent over MCP.
/// It is the user's once they go on with it.
pub const By = enum { user, script, agent };

pub const Conv = struct {
    arena: std.heap.ArenaAllocator,
    id: []const u8,
    title: []const u8 = "",
    created: i64 = 0,
    updated: i64 = 0,
    /// Objects: id, role, content, reasoning?, tools?, attachments?, stats?, settings?, time.
    msgs: std.ArrayList(Value) = .empty,
    /// Compaction records in order, rewound ones removed (compact.zig). The messages are never changed by one.
    compactions: std.ArrayList(Value) = .empty,
    hold_until: usize = 0,
    folder: []const u8 = "", // a terminal chat's; "": not known
    by: By = .user,
    from: From = .{},

    pub const From = struct { id: []const u8 = "", row: usize = 0 };

    pub fn deinit(c: *Conv) void {
        c.arena.deinit();
    }
    pub fn a(c: *Conv) std.mem.Allocator {
        return c.arena.allocator();
    }
};

pub const Entry = struct {
    id: []const u8,
    title: []const u8,
    created: i64 = 0,
    updated: i64,
    messages: usize,
    preview: []const u8,
    /// Lowercased message text (capped) for search; not sent to clients.
    text: []const u8 = "",
    bytes: u64 = 0,
    folder: []const u8 = "",
    by: By = .user,
};

const text_cap = 32 << 10;

/// A persistence step that must not fail silently: one `zn serve:` line when it starts
/// failing (a full disk), none while it keeps failing, re-armed by its next success.
pub const Fail = struct {
    on: std.atomic.Value(bool) = .init(false),

    /// True when this call printed the line.
    pub fn check(f: *Fail, what: []const u8, r: anytype) bool {
        if (r) |_| {
            f.on.store(false, .monotonic);
        } else |e| if (!f.on.swap(true, .monotonic)) {
            std.debug.print("zn serve: cannot save {s}: {s}\n", .{ what, @errorName(e) });
            return true;
        }
        return false;
    }
};

var index_fail: Fail = .{};

pub const Store = struct {
    io: std.Io,
    dir: []const u8,
    lock: std.Io.Mutex = .init,
    /// Each write waits until the drive has it. A terminal chat must not stand still for that
    /// on a busy drive: it writes without, and calls `settle` after.
    sync: bool = true,
    settling: std.atomic.Value(bool) = .init(false),
    /// Not even the write itself is waited for: what is added goes through here, and whoever reads waits.
    pen: ?*Pen = null,
    born: ?i64 = null, // when a new conversation starts, for tests: the prompt has the time in it

    /// `<home>/<data dir>/conversations`.
    pub fn defaultDir(a: std.mem.Allocator, io: std.Io, home: []const u8) ![]u8 {
        return std.fmt.allocPrint(a, "{s}/{s}/conversations", .{ home, @import("../../config.zig").dataDirName(io, home) });
    }

    fn path(s: *Store, buf: []u8, id: []const u8, ext: []const u8) ![]const u8 {
        if (!validId(id)) return error.BadId;
        return std.fmt.bufPrint(buf, "{s}/{s}{s}", .{ s.dir, id, ext });
    }

    /// A new conversation; returns its id (allocated with `a`).
    pub fn create(s: *Store, a: std.mem.Allocator, title: []const u8) ![]u8 {
        const id = try newId(a, s.io, 'c');
        errdefer a.free(id);
        const line = try std.json.Stringify.valueAlloc(a, .{ .t = "conv", .id = id, .created = s.born orelse nowMs(), .title = title }, .{});
        defer a.free(line);
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        private.dirPath(s.io, s.dir) catch {};
        try s.appendRaw(id, line);
        return id;
    }

    /// The conversation `id` once more from its beginning, where that could not be written.
    pub fn createAgain(s: *Store, a: std.mem.Allocator, id: []const u8, title: []const u8) !void {
        s.rest();
        var pb: [1024]u8 = undefined;
        if (std.Io.Dir.cwd().access(s.io, try s.path(&pb, id, ".jsonl"), .{})) |_| return else |_| {}
        const line = try std.json.Stringify.valueAlloc(a, .{ .t = "conv", .id = id, .created = s.born orelse nowMs(), .title = title }, .{});
        defer a.free(line);
        private.dirPath(s.io, s.dir) catch {};
        try s.appendRaw(id, line);
    }

    /// Until what was added is written.
    pub fn rest(s: *Store) void {
        if (s.pen) |p| p.rest();
    }

    /// What could not be written since this was last asked.
    pub fn fault(s: *Store) ?anyerror {
        return if (s.pen) |p| p.fault() else null;
    }

    /// Bring what was written of `id` to the drive, on a thread of its own; one at a time.
    pub fn settle(s: *Store, id: []const u8) void {
        if (s.pen) |p| {
            var pb: [1024]u8 = undefined;
            return p.giveLast(bring, s.path(&pb, id, ".jsonl") catch return);
        }
        if (s.sync or s.settling.swap(true, .acq_rel)) return;
        const W = struct {
            fn run(st: *Store, p: [1024]u8, n: usize) void {
                defer st.settling.store(false, .release);
                bring(undefined, st.io, p[0..n], "") catch {};
            }
        };
        var pb: [1024]u8 = undefined;
        const p = s.path(&pb, id, ".jsonl") catch return s.settling.store(false, .release);
        const t = std.Thread.spawn(.{}, W.run, .{ s, pb, p.len }) catch return s.settling.store(false, .release);
        t.detach();
    }

    fn bring(_: std.mem.Allocator, io: std.Io, name: []const u8, _: []const u8) !void {
        const f = try std.Io.Dir.cwd().openFile(io, name, .{ .mode = .read_write });
        defer f.close(io);
        try f.sync(io);
    }

    /// Append one record (a JSON object without newline).
    fn appendRaw(s: *Store, id: []const u8, line: []const u8) !void {
        var pb: [1024]u8 = undefined;
        const p = try s.path(&pb, id, ".jsonl");
        if (s.pen) |x| return x.give(begin, p, line);
        try put(s.io, p, line, s.sync);
    }

    fn begin(_: std.mem.Allocator, io: std.Io, name: []const u8, line: []const u8) !void {
        try put(io, name, line, false);
    }

    fn more(_: std.mem.Allocator, io: std.Io, name: []const u8, line: []const u8) !void {
        std.Io.Dir.cwd().access(io, name, .{}) catch return error.NotFound;
        try put(io, name, line, false);
    }

    fn put(io: std.Io, name: []const u8, line: []const u8, sync: bool) !void {
        const f = try std.Io.Dir.cwd().createFile(io, name, .{ .truncate = false, .read = true, .permissions = private.file_perm });
        defer f.close(io);
        try addLine(io, f, line);
        if (sync) try f.sync(io); // (nobody waits for our turn meanwhile)
    }

    fn addLine(io: std.Io, f: std.Io.File, line: []const u8) !void {
        // another process on this conversation (zinc beside serve) must not take the same end
        // offset; this lock is per open file, and the length is read after it
        const locked = turn_lock.take(io, f);
        defer if (locked) turn_lock.drop(io, f);
        var end = try f.length(io);
        if (end > 0) { // after a torn line: start a fresh one
            var last: [1]u8 = undefined;
            if ((try f.readPositionalAll(io, &last, end - 1)) == 1 and last[0] != '\n') {
                try f.writePositionalAll(io, "\n", end);
                end += 1;
            }
        }
        try f.writePositionalAll(io, line, end);
        try f.writePositionalAll(io, "\n", end + line.len);
    }

    /// Append a record.
    pub fn append(s: *Store, a: std.mem.Allocator, id: []const u8, record: anytype) !void {
        const line = try std.json.Stringify.valueAlloc(a, record, .{ .emit_null_optional_fields = false });
        defer a.free(line);
        try s.appendLine(id, line);
    }

    fn appendLine(s: *Store, id: []const u8, line: []const u8) !void {
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        var pb: [1024]u8 = undefined;
        const p = try s.path(&pb, id, ".jsonl");
        if (s.pen) |x| return x.give(more, p, line);
        std.Io.Dir.cwd().access(s.io, p, .{}) catch return error.NotFound;
        try s.appendRaw(id, line);
    }

    /// Compare-and-set under the store lock: error.Stale unless the active compaction
    /// id still equals rec.base and rec.through is present.
    pub fn putCompaction(s: *Store, a: std.mem.Allocator, id: []const u8, rec: Value) !void {
        if (rec != .object) return error.Stale;
        const base = str(rec.object, "base") orelse return error.Stale;
        const through = str(rec.object, "through") orelse return error.Stale;
        if (through.len == 0) return error.Stale;
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        var pb: [1024]u8 = undefined;
        s.rest();
        std.Io.Dir.cwd().access(s.io, try s.path(&pb, id, ".jsonl"), .{}) catch return error.NotFound;
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        var cur = try s.loadLocked(arena.allocator(), id);
        defer cur.deinit();
        const act = @import("compact.zig").active(cur.msgs.items, cur.compactions.items);
        const cur_base = if (act) |x| str(x.rec.object, "id") orelse "" else "";
        if (!std.mem.eql(u8, cur_base, base)) return error.Stale;
        var found = false;
        for (cur.msgs.items) |m| {
            if (std.mem.eql(u8, str(m.object, "id") orelse "", through)) found = true;
        }
        if (!found) return error.Stale;
        const line = try std.json.Stringify.valueAlloc(a, .{ .t = "compact", .rec = rec }, .{});
        defer a.free(line);
        try s.appendRaw(id, line);
    }
    pub fn rewindCompaction(s: *Store, a: std.mem.Allocator, id: []const u8, comp_id: []const u8) !void {
        return s.append(a, id, .{ .t = "uncompact", .id = comp_id });
    }
    pub fn rewindCompactionHold(s: *Store, a: std.mem.Allocator, id: []const u8, comp_id: []const u8, hold_until: usize) !void {
        return s.append(a, id, .{ .t = "uncompact", .id = comp_id, .hold_until = hold_until });
    }

    /// Add a message, or replace the one with the same id.
    pub fn putMsg(s: *Store, a: std.mem.Allocator, id: []const u8, msg: Value) !void {
        var line: std.Io.Writer.Allocating = .init(a);
        defer line.deinit();
        line.writer.writeAll("{\"t\":\"msg\",\"msg\":") catch return error.OutOfMemory;
        js.value(&line.writer, msg) catch return error.OutOfMemory;
        line.writer.writeByte('}') catch return error.OutOfMemory;
        try s.appendLine(id, line.written());
    }
    pub fn dropMsg(s: *Store, a: std.mem.Allocator, id: []const u8, msg_id: []const u8) !void {
        return s.append(a, id, .{ .t = "drop", .id = msg_id });
    }
    pub fn place(s: *Store, a: std.mem.Allocator, id: []const u8, folder: []const u8, by: By) !void {
        return s.append(a, id, .{ .t = "place", .folder = folder, .by = by });
    }
    pub fn rename(s: *Store, a: std.mem.Allocator, id: []const u8, title: []const u8) !void {
        return s.append(a, id, .{ .t = "title", .title = title });
    }

    pub fn load(s: *Store, a: std.mem.Allocator, id: []const u8) !Conv {
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        return s.loadLocked(a, id);
    }

    fn loadLocked(s: *Store, gpa: std.mem.Allocator, id: []const u8) !Conv {
        var pb: [1024]u8 = undefined;
        const p = try s.path(&pb, id, ".jsonl");
        var c: Conv = .{ .arena = .init(gpa), .id = undefined };
        errdefer c.deinit();
        const a = c.a();
        c.id = try a.dupe(u8, id);
        s.rest();
        const data = std.Io.Dir.cwd().readFileAlloc(s.io, p, gpa, .limited(1 << 30)) catch |e| return if (e == error.FileNotFound) error.NotFound else e;
        defer gpa.free(data); // (what is read out of it is copied)
        try replay(&c, data);
        if (std.Io.Dir.cwd().statFile(s.io, p, .{})) |st| {
            c.updated = @max(c.created, @as(i64, @intCast(@divTrunc(st.mtime.nanoseconds, std.time.ns_per_ms))));
        } else |_| {}
        return c;
    }

    /// Write the whole conversation at once (import, `zn chat`): temp file, then rename.
    pub fn rewrite(s: *Store, c: *Conv) !void {
        const a = c.a();
        var out: std.Io.Writer.Allocating = .init(a);
        try out.writer.print("{f}\n", .{std.json.fmt(.{ .t = "conv", .id = c.id, .created = c.created, .title = c.title }, .{})});
        for (c.msgs.items) |m| try out.writer.print("{f}\n", .{std.json.fmt(.{ .t = "msg", .msg = m }, .{})});
        for (c.compactions.items) |r| try out.writer.print("{f}\n", .{std.json.fmt(.{ .t = "compact", .rec = r }, .{})});
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        s.rest();
        private.dirPath(s.io, s.dir) catch {};
        var pb: [1024]u8 = undefined;
        try s.atomicWrite(try s.path(&pb, c.id, ".jsonl"), out.written());
        var fresh = try s.loadLocked(a, c.id); // (it may be as long as before: `list` would not see the change)
        defer fresh.deinit();
        try s.indexPut(a, &fresh);
    }

    fn atomicWrite(s: *Store, p: []const u8, data: []const u8) !void {
        var tb: [1100]u8 = undefined;
        var rnd: [4]u8 = undefined;
        s.io.random(&rnd);
        const tmp = try std.fmt.bufPrint(&tb, "{s}.{x}.tmp", .{ p, std.mem.readInt(u32, &rnd, .little) });
        const f = try std.Io.Dir.cwd().createFile(s.io, tmp, .{ .permissions = private.file_perm });
        errdefer std.Io.Dir.cwd().deleteFile(s.io, tmp) catch {};
        {
            defer f.close(s.io);
            try f.writePositionalAll(s.io, data, 0);
            if (s.sync) try f.sync(s.io); // (the list is made again from the conversations if it is lost)
        }
        try std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), p, s.io);
    }

    pub fn delete(s: *Store, a: std.mem.Allocator, id: []const u8) !void {
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        var pb: [1024]u8 = undefined;
        s.rest();
        std.Io.Dir.cwd().deleteFile(s.io, try s.path(&pb, id, ".jsonl")) catch |e| return if (e == error.FileNotFound) error.NotFound else e;
        for ([_][]const u8{ ".sent", ".live", ".left", ".redo" }) |x| std.Io.Dir.cwd().deleteFile(s.io, try s.path(&pb, id, x)) catch {}; // what the terminal keeps beside it
        for (0..32) |n| { // pictures of a line that was not sent (app/terminal_chat/typing/attach.zig)
            var b: [24]u8 = undefined;
            std.Io.Dir.cwd().deleteFile(s.io, try s.path(&pb, id, try std.fmt.bufPrint(&b, ".clip-{d}.png", .{n}))) catch {};
        }
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var idx = try s.readIndex(arena.allocator());
        for (idx.items, 0..) |e, i| if (std.mem.eql(u8, e.id, id)) {
            _ = idx.orderedRemove(i);
            break;
        };
        try s.writeIndex(arena.allocator(), idx.items);
    }

    /// Newest first; `q` (case-insensitive) matches titles and message text.
    /// Everything is allocated with `a` (an arena).
    pub fn list(s: *Store, a: std.mem.Allocator, q: []const u8) ![]Entry {
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        s.rest();
        var idx = try s.readIndex(a);
        var changed = false;
        // the files are the truth: add missing or changed ones, drop entries without a file
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        if (std.Io.Dir.cwd().openDir(s.io, s.dir, .{ .iterate = true })) |d| {
            defer d.close(s.io);
            var it = d.iterate();
            while (try it.next(s.io)) |e| {
                if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".jsonl")) continue;
                const id = try a.dupe(u8, e.name[0 .. e.name.len - 6]);
                if (!validId(id)) continue;
                try seen.put(a, id, {});
                const st = d.statFile(s.io, e.name, .{}) catch continue;
                const at = for (idx.items, 0..) |x, i| (if (std.mem.eql(u8, x.id, id)) break i) else null;
                if (at != null and idx.items[at.?].bytes == st.size) continue;
                var c = s.loadLocked(a, id) catch continue;
                const ent = try entryOf(a, &c, st.size);
                if (at) |i| idx.items[i] = ent else try idx.append(a, ent);
                changed = true;
            }
        } else |e| if (e != error.FileNotFound) return e; // a transient failure must not prune the index
        var i: usize = 0;
        while (i < idx.items.len) {
            if (seen.contains(idx.items[i].id)) i += 1 else {
                _ = idx.orderedRemove(i);
                changed = true;
            }
        }
        if (changed) _ = index_fail.check("the conversation index", s.writeIndex(a, idx.items));
        std.mem.sort(Entry, idx.items, {}, struct {
            fn lt(_: void, x: Entry, y: Entry) bool {
                return x.updated > y.updated;
            }
        }.lt);
        if (q.len == 0) return idx.items;
        const ql = try std.ascii.allocLowerString(a, q);
        var out: std.ArrayList(Entry) = .empty;
        for (idx.items) |e| {
            const tl = try std.ascii.allocLowerString(a, e.title);
            if (std.mem.indexOf(u8, tl, ql) != null or std.mem.indexOf(u8, e.text, ql) != null) try out.append(a, e);
        }
        return out.items;
    }

    fn readIndex(s: *Store, a: std.mem.Allocator) !std.ArrayList(Entry) {
        var pb: [1024]u8 = undefined;
        const p = try std.fmt.bufPrint(&pb, "{s}/index.json", .{s.dir});
        const data = std.Io.Dir.cwd().readFileAlloc(s.io, p, a, .limited(1 << 30)) catch return .empty;
        const items = std.json.parseFromSliceLeaky([]Entry, a, data, .{ .ignore_unknown_fields = true }) catch return .empty;
        return .fromOwnedSlice(items);
    }

    fn writeIndex(s: *Store, a: std.mem.Allocator, items: []const Entry) !void {
        var pb: [1024]u8 = undefined;
        const p = try std.fmt.bufPrint(&pb, "{s}/index.json", .{s.dir});
        const data = try std.json.Stringify.valueAlloc(a, items, .{});
        defer a.free(data);
        try s.atomicWrite(p, data);
    }

    fn indexPut(s: *Store, gpa: std.mem.Allocator, c: *Conv) !void {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var pb: [1024]u8 = undefined;
        const st = try std.Io.Dir.cwd().statFile(s.io, try s.path(&pb, c.id, ".jsonl"), .{});
        var idx = try s.readIndex(a);
        const ent = try entryOf(a, c, st.size);
        const at = for (idx.items, 0..) |e, i| (if (std.mem.eql(u8, e.id, c.id)) break i) else null;
        if (at) |i| idx.items[i] = ent else try idx.append(a, ent);
        try s.writeIndex(a, idx.items);
    }
};

/// Apply the records in `data` to `c`; nothing of `c` points into it.
pub fn replay(c: *Conv, data: []const u8) !void {
    const a = c.a();
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
        const v = js.parse(a, line) catch |e| if (e == error.OutOfMemory) return e else continue; // torn or bad
        if (v != .object) continue;
        const o = v.object;
        const t = str(o, "t") orelse continue;
        if (std.mem.eql(u8, t, "conv")) {
            c.title = str(o, "title") orelse "";
            c.created = int(o, "created");
            c.updated = c.created;
        } else if (std.mem.eql(u8, t, "title")) {
            c.title = str(o, "title") orelse c.title;
        } else if (std.mem.eql(u8, t, "msg")) {
            const m = o.get("msg") orelse continue;
            if (m != .object) continue;
            const mid = str(m.object, "id") orelse continue;
            if (indexOf(c, mid)) |i| c.msgs.items[i] = m else try c.msgs.append(a, m);
            c.updated = @max(c.updated, int(m.object, "time"));
        } else if (std.mem.eql(u8, t, "place") or std.mem.eql(u8, t, "mcp")) {
            c.folder = str(o, "folder") orelse c.folder;
            c.by = if (t[0] == 'm') .agent else std.meta.stringToEnum(By, str(o, "by") orelse "") orelse .user;
        } else if (std.mem.eql(u8, t, "from")) {
            c.from = .{ .id = str(o, "id") orelse "", .row = @intCast(std.math.clamp(int(o, "row"), 0, 1 << 32)) };
        } else if (std.mem.eql(u8, t, "compact")) {
            const r = o.get("rec") orelse continue;
            if (r == .object) try c.compactions.append(a, r);
        } else if (std.mem.eql(u8, t, "uncompact")) {
            const want = str(o, "id") orelse continue;
            for (c.compactions.items, 0..) |r, i| if (std.mem.eql(u8, str(r.object, "id") orelse "", want)) {
                _ = c.compactions.orderedRemove(i);
                break;
            };
            if (o.get("hold_until")) |h| {
                if (h == .integer and h.integer > 0) c.hold_until = @max(c.hold_until, @as(usize, @intCast(h.integer)));
            }
        } else if (std.mem.eql(u8, t, "drop")) {
            if (indexOf(c, str(o, "id") orelse continue)) |i| _ = c.msgs.orderedRemove(i);
        }
    }
}

pub fn indexOf(c: *const Conv, msg_id: []const u8) ?usize {
    for (c.msgs.items, 0..) |m, i| if (std.mem.eql(u8, str(m.object, "id") orelse "", msg_id)) return i;
    return null;
}

fn entryOf(a: std.mem.Allocator, c: *Conv, bytes: u64) !Entry {
    var text: std.ArrayList(u8) = .empty;
    var preview: []const u8 = "";
    for (c.msgs.items) |m| {
        const t = str(m.object, "content") orelse "";
        if (preview.len == 0 and t.len > 0) preview = t[0..utf8Cut(t, 120)];
        const room = text_cap -| text.items.len;
        if (room == 0) break;
        const part = t[0..utf8Cut(t, room)];
        try text.ensureUnusedCapacity(a, part.len + 1);
        for (part) |ch| text.appendAssumeCapacity(std.ascii.toLower(ch));
        text.appendAssumeCapacity('\n');
    }
    return .{ .id = try a.dupe(u8, c.id), .title = try a.dupe(u8, c.title), .created = c.created, .updated = c.updated, .messages = c.msgs.items.len, .preview = try a.dupe(u8, preview), .text = text.items, .bytes = bytes, .folder = try a.dupe(u8, c.folder), .by = c.by };
}

/// The longest prefix of `s` within `n` bytes that does not split a character.
pub fn utf8Cut(s: []const u8, n: usize) usize {
    if (s.len <= n) return s.len;
    var i = n;
    while (i > 0 and s[i] & 0xc0 == 0x80) i -= 1;
    return i;
}

pub fn str(o: std.json.ObjectMap, k: []const u8) ?[]const u8 {
    const v = o.get(k) orelse return null;
    return if (v == .string) v.string else null;
}

fn int(o: std.json.ObjectMap, k: []const u8) i64 {
    const v = o.get(k) orelse return 0;
    return if (v == .integer) v.integer else 0;
}

/// 1-64 of [A-Za-z0-9_-]: safe as a file name.
pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return false;
    return true;
}

/// `prefix` + milliseconds + random, in hex.
pub fn newId(a: std.mem.Allocator, io: std.Io, prefix: u8) ![]u8 {
    var r: [8]u8 = undefined;
    io.random(&r);
    return std.fmt.allocPrint(a, "{c}{x}{x:0>16}", .{ prefix, nowMs(), std.mem.readInt(u64, &r, .little) });
}

pub fn nowMs() i64 {
    var ts: libc.timespec = undefined;
    _ = libc.clock_gettime(.REALTIME, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

/// A message object (strings copied into `a`).
pub fn message(a: std.mem.Allocator, id: []const u8, role: []const u8, content: []const u8) !Value {
    var o: std.json.ObjectMap = .empty;
    try o.put(a, "id", .{ .string = try a.dupe(u8, id) });
    try o.put(a, "role", .{ .string = try a.dupe(u8, role) });
    try o.put(a, "content", .{ .string = try a.dupe(u8, content) });
    try o.put(a, "time", .{ .integer = nowMs() });
    return .{ .object = o };
}

test "store: create, messages, replace, drop, rename, search, torn line, delete" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = .{ .io = io, .dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/conv", .{tmp.sub_path}) };
    const id = try s.create(a, "");
    try std.testing.expect(validId(id));
    try s.putMsg(a, id, try message(a, "m1", "user", "Hello Zebra"));
    var m2 = try message(a, "m2", "assistant", "partial");
    try s.putMsg(a, id, m2);
    try m2.object.put(a, "content", .{ .string = "done reply" });
    try m2.object.put(a, "tools", try std.json.parseFromSliceLeaky(Value, a, "[{\"id\":\"t1\",\"name\":\"web_search\"}]", .{}));
    try s.putMsg(a, id, m2);
    try s.putMsg(a, id, try message(a, "m3", "user", "gone"));
    try s.dropMsg(a, id, "m3");
    try s.rename(a, id, "Zoo talk");
    var c = try s.load(gpa, id);
    defer c.deinit();
    try std.testing.expectEqual(@as(usize, 2), c.msgs.items.len);
    try std.testing.expectEqualStrings("done reply", str(c.msgs.items[1].object, "content").?);
    try std.testing.expect(c.msgs.items[1].object.get("tools").? == .array);
    try std.testing.expectEqualStrings("Zoo talk", c.title);

    const id2 = try s.create(a, "other");
    try std.testing.expectEqual(@as(usize, 2), (try s.list(a, "")).len);
    try std.testing.expectEqual(@as(usize, 2), (try s.readIndex(a)).items.len); // one entry each
    const hits = try s.list(a, "zebra");
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    try std.testing.expectEqualStrings(id, hits[0].id);
    try std.testing.expectEqualStrings("Hello Zebra", hits[0].preview);
    try std.testing.expectEqual(@as(usize, 1), (try s.list(a, "OTHER")).len);

    // a torn last line is dropped, and the next append still lands on its own line
    const p = try std.fmt.allocPrint(a, "{s}/{s}.jsonl", .{ s.dir, id });
    const f = try std.Io.Dir.cwd().openFile(io, p, .{ .mode = .read_write });
    try f.writePositionalAll(io, "{\"t\":\"msg\",\"msg\":{\"id\":\"m9\",\"ro", try f.length(io));
    f.close(io);
    var torn = try s.load(gpa, id);
    torn.deinit();
    try s.putMsg(a, id, try message(a, "m4", "user", "after"));
    var c2 = try s.load(gpa, id);
    defer c2.deinit();
    try std.testing.expectEqual(@as(usize, 3), c2.msgs.items.len);
    // the index is a cache: lost, it is rebuilt from the files
    try std.Io.Dir.cwd().deleteFile(io, try std.fmt.allocPrint(a, "{s}/index.json", .{s.dir}));
    try std.testing.expectEqual(@as(usize, 1), (try s.list(a, "after")).len);

    try s.delete(a, id2);
    try std.testing.expectEqual(@as(usize, 1), (try s.list(a, "")).len);
    try std.testing.expectError(error.NotFound, s.load(gpa, id2));
    try std.testing.expectError(error.BadId, s.load(gpa, "../etc"));
}

test "store: a new transcript is 0600 in a new 0700 directory, index and rewrite too (#121)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = .{ .io = io, .dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/conv", .{tmp.sub_path}) };
    const id = try s.create(a, "t");
    var c = try s.load(a, id);
    try s.rewrite(&c);
    const d = try std.Io.Dir.cwd().statFile(io, s.dir, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), d.permissions.toMode() & 0o777);
    const p = try std.fmt.allocPrint(a, "{s}/{s}.jsonl", .{ s.dir, id });
    const st = try std.Io.Dir.cwd().statFile(io, p, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), st.permissions.toMode() & 0o777);
    const ix = try std.Io.Dir.cwd().statFile(io, try std.fmt.allocPrint(a, "{s}/index.json", .{s.dir}), .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), ix.permissions.toMode() & 0o777);
}

test "Fail: one line per run of failures, re-armed by a success (#146)" {
    var f: Fail = .{};
    const bad: anyerror!void = error.NoSpaceLeft;
    const good: anyerror!void = {};
    try std.testing.expect(f.check("x", bad));
    try std.testing.expect(!f.check("x", bad));
    try std.testing.expect(!f.check("x", good));
    try std.testing.expect(f.check("x", bad));
}

test "store: two stores appending to one conversation lose no record (#238)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/conv", .{tmp.sub_path});
    try private.dirPath(io, dir);
    const W = struct {
        fn run(d: []const u8, tag: u8) void {
            var st: Store = .{ .io = std.testing.io, .dir = d }; // its own in-process lock: a second process
            var line: [3000]u8 = undefined;
            for (0..60) |i| {
                const n = std.fmt.bufPrint(&line, "{{\"w\":\"{c}\",\"i\":{d},\"pad\":\"", .{ tag, i }) catch return;
                @memset(line[n.len .. line.len - 2], 'x');
                line[line.len - 2] = '"';
                line[line.len - 1] = '}';
                st.appendRaw("c1", &line) catch return;
            }
        }
    };
    const t1 = try std.Thread.spawn(.{}, W.run, .{ dir, 'a' });
    const t2 = try std.Thread.spawn(.{}, W.run, .{ dir, 'b' });
    t1.join();
    t2.join();
    const text = try std.Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/c1.jsonl", .{dir}), a, .limited(1 << 20));
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        if (l.len == 0) continue;
        try std.testing.expect(l[0] == '{' and l[l.len - 1] == '}' and l.len == 3000);
        n += 1;
    }
    try std.testing.expectEqual(@as(usize, 120), n);
}

test "a store that does not wait for the drive writes the same, and settles after" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    var s: Store = .{ .io = io, .dir = dir, .sync = false };
    const id = try s.create(gpa, "a chat");
    defer gpa.free(id);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try s.putMsg(arena.allocator(), id, try message(arena.allocator(), "m1", "user", "hello"));
    s.settle(id);
    while (s.settling.load(.acquire)) std.Thread.yield() catch {};
    var c = try s.load(gpa, id);
    defer c.deinit();
    try std.testing.expectEqual(@as(usize, 1), c.msgs.items.len);
}

test {
    _ = @import("conv_store_test.zig");
}

test "store: validId bounds and utf8Cut never splits a character" {
    try std.testing.expectEqual(@as(usize, 0), utf8Cut("abc", 0));
    try std.testing.expectEqual(@as(usize, 0), utf8Cut("", 0));
    try std.testing.expectEqual(@as(usize, 3), utf8Cut("abc", 99));
    try std.testing.expectEqual(@as(usize, 2), utf8Cut("abc", 2));
    const e = "a\u{00e9}z"; // a + 2-byte é + z
    try std.testing.expectEqual(@as(usize, 1), utf8Cut(e, 2));
    try std.testing.expectEqual(@as(usize, 3), utf8Cut(e, 3));
    try std.testing.expectEqual(@as(usize, 4), utf8Cut(e, 4));
    try std.testing.expect(validId("a"));
    try std.testing.expect(validId("-_9Zz"));
    var long: [64]u8 = @splat('a');
    try std.testing.expect(validId(&long)); // exactly 64 is in
    var v65: [65]u8 = @splat('a');
    try std.testing.expect(!validId(&v65));
    try std.testing.expect(!validId(""));
    for ([_][]const u8{ "../x", "a/b", "a.b", "a\\b", "a b", "a\x00b" }) |bad|
        try std.testing.expect(!validId(bad));
}

test "store: replay skips junk, replaces in place, uncompact keeps the largest hold" {
    const gpa = std.testing.allocator;
    var c: Conv = .{ .arena = .init(gpa), .id = "x" };
    defer c.deinit();
    const a = c.a();
    try replay(&c, "{\"t\":\"conv\",\"id\":\"x\",\"created\":10,\"title\":\"First\"}\n" ++
        "garbage line\n[1,2]\n{\"no_t\":1}\n{\"t\":\"bogus\",\"title\":\"Nope\"}\n" ++
        "{\"t\":\"msg\",\"msg\":{\"role\":\"user\",\"content\":\"no id\"}}\n" ++
        "{\"t\":\"msg\",\"msg\":{\"id\":\"m1\",\"role\":\"user\",\"content\":\"one\",\"time\":20}}\n" ++
        "{\"t\":\"msg\",\"msg\":{\"id\":\"m2\",\"role\":\"user\",\"content\":\"two\"}}\n" ++
        "{\"t\":\"msg\",\"msg\":{\"id\":\"m1\",\"role\":\"user\",\"content\":\"uno\",\"time\":30}}\n" ++
        "{\"t\":\"drop\",\"id\":\"ghost\"}\n" ++
        "{\"t\":\"compact\",\"rec\":{\"id\":\"k1\",\"through\":\"m1\"}}\n" ++
        "{\"t\":\"compact\",\"rec\":{\"id\":\"k2\",\"through\":\"m2\"}}\n" ++
        "{\"t\":\"uncompact\",\"id\":\"k1\",\"hold_until\":5000}\n" ++
        "{\"t\":\"uncompact\",\"id\":\"k2\",\"hold_until\":3000}\n" ++
        "{\"t\":\"uncompact\",\"id\":\"k2\",\"hold_until\":-7}\n" ++
        "{\"t\":\"title\"}\n");
    _ = a;
    try std.testing.expectEqualStrings("First", c.title); // title record without a title keeps it
    try std.testing.expectEqual(@as(i64, 10), c.created);
    try std.testing.expectEqual(@as(i64, 30), c.updated);
    try std.testing.expectEqual(@as(usize, 2), c.msgs.items.len);
    try std.testing.expectEqualStrings("uno", str(c.msgs.items[0].object, "content").?); // replaced, order kept
    try std.testing.expectEqualStrings("two", str(c.msgs.items[1].object, "content").?);
    try std.testing.expectEqual(@as(usize, 5000), c.hold_until); // max, never lowered
    try std.testing.expectEqual(@as(usize, 0), c.compactions.items.len);
}

test "store: putCompaction is a compare-and-set on the active compaction" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = .{ .io = io, .dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/conv", .{tmp.sub_path}) };
    try std.testing.expectError(error.NotFound, s.putMsg(a, "missing1", try message(a, "m1", "user", "x")));
    try std.testing.expectError(error.NotFound, s.delete(a, "missing1"));
    const id = try s.create(a, "t");
    try s.putMsg(a, id, try message(a, "m1", "user", "one"));
    try s.putMsg(a, id, try message(a, "m2", "user", "two"));
    const rec = struct {
        fn v(al: std.mem.Allocator, json: []const u8) !Value {
            return std.json.parseFromSliceLeaky(Value, al, json, .{});
        }
    };
    // every malformed shape is Stale, before any file access
    try std.testing.expectError(error.Stale, s.putCompaction(a, id, .{ .string = "x" }));
    try std.testing.expectError(error.Stale, s.putCompaction(a, id, try rec.v(a, "{\"through\":\"m1\"}")));
    try std.testing.expectError(error.Stale, s.putCompaction(a, id, try rec.v(a, "{\"base\":\"\"}")));
    try std.testing.expectError(error.Stale, s.putCompaction(a, id, try rec.v(a, "{\"base\":\"\",\"through\":\"\"}")));
    // through must name a stored message
    try std.testing.expectError(error.Stale, s.putCompaction(a, id, try rec.v(a, "{\"id\":\"k1\",\"base\":\"\",\"through\":\"ghost\"}")));
    try s.putCompaction(a, id, try rec.v(a, "{\"id\":\"k1\",\"base\":\"\",\"through\":\"m1\"}"));
    var c = try s.load(gpa, id);
    defer c.deinit();
    try std.testing.expectEqual(@as(usize, 1), c.compactions.items.len); // survived the round trip
    // base "" is stale now that k1 is active; k1 as base goes through
    try std.testing.expectError(error.Stale, s.putCompaction(a, id, try rec.v(a, "{\"id\":\"k2\",\"base\":\"\",\"through\":\"m2\"}")));
    try s.putCompaction(a, id, try rec.v(a, "{\"id\":\"k2\",\"base\":\"k1\",\"through\":\"m2\"}"));
    // rewinding k2 (keeping a hold) re-exposes k1, so base k1 is live again
    try s.rewindCompactionHold(a, id, "k2", 9000);
    var d = try s.load(gpa, id);
    defer d.deinit();
    try std.testing.expectEqual(@as(usize, 9000), d.hold_until);
    try std.testing.expectEqual(@as(usize, 1), d.compactions.items.len);
    try std.testing.expectEqualStrings("k1", str(d.compactions.items[0].object, "id").?);
}
