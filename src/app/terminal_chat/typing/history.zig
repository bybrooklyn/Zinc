//! Input history, capped; in its file one entry a line (newlines and backslashes escaped), after
//! the folder it was typed in: `\@/home/me/site\ fix the slugs`. A chat has what was typed in its
//! folder before what was typed elsewhere. A thread of its own writes the file: a write can wait for
//! the drive, 8 s beside a large copy on btrfs (2026-12-24), and until then Enter waited with it,
//! on the thread that draws and reads the keys.
const std = @import("std");

pub const History = struct {
    gpa: std.mem.Allocator,
    items: std.ArrayList([]u8) = .empty,
    cap: usize,
    io: std.Io = undefined,
    path: []const u8 = "", // "": it is kept nowhere
    folder: []const u8 = "", // "": all are alike
    pen: ?*Pen = null,

    const max_entry = 256 << 10; // a longer one is only there while the chat runs
    const max_read = 64 << 20;
    const long_file = 8 << 20;

    pub fn init(gpa: std.mem.Allocator, cap: usize) History {
        return .{ .gpa = gpa, .cap = @max(cap, 1) };
    }

    /// What was added is in the file when this is over.
    pub fn deinit(h: *History) void {
        if (h.pen) |p| p.end();
        for (h.items.items) |s| h.gpa.free(s);
        h.items.deinit(h.gpa);
    }

    /// Skips blanks and a repeat of the last entry; drops the oldest past the cap. Never waits for
    /// the file.
    pub fn add(h: *History, s: []const u8) !void {
        if (!try h.put(s) or h.path.len == 0 or s.len > max_entry) return;
        const l = h.row(s) catch return;
        if (h.pen == null) h.pen = Pen.start(h.gpa, h.io, h.path) catch null;
        if (h.pen) |p| return p.give(l);
        defer h.gpa.free(l);
        append(h.gpa, h.io, h.path, l) catch {}; // (a full disk is no reason to lose the message)
    }

    /// The thread that writes, in the order in which they were given.
    const Pen = struct {
        gpa: std.mem.Allocator,
        io: std.Io,
        path: []const u8,
        mu: std.Io.Mutex = .init, // never held while it writes
        cond: std.Io.Condition = .init,
        todo: std.ArrayList([]u8) = .empty,
        over: bool = false,
        th: std.Thread = undefined,

        fn start(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !*Pen {
            const p = try gpa.create(Pen);
            errdefer gpa.destroy(p);
            p.* = .{ .gpa = gpa, .io = io, .path = path };
            p.th = try std.Thread.spawn(.{}, run, .{p});
            return p;
        }

        fn give(p: *Pen, l: []u8) void {
            p.mu.lockUncancelable(p.io);
            defer p.mu.unlock(p.io);
            p.todo.append(p.gpa, l) catch return p.gpa.free(l);
            p.cond.signal(p.io);
        }

        fn run(p: *Pen) void {
            while (true) {
                p.mu.lockUncancelable(p.io);
                while (p.todo.items.len == 0 and !p.over) p.cond.waitUncancelable(p.io, &p.mu);
                var all = p.todo;
                p.todo = .empty;
                p.mu.unlock(p.io);
                defer all.deinit(p.gpa);
                if (all.items.len == 0) return;
                for (all.items) |l| {
                    append(p.gpa, p.io, p.path, l) catch {};
                    p.gpa.free(l);
                }
            }
        }

        fn end(p: *Pen) void {
            p.mu.lockUncancelable(p.io);
            p.over = true;
            p.cond.signal(p.io);
            p.mu.unlock(p.io);
            p.th.join();
            p.gpa.destroy(p);
        }
    };

    fn put(h: *History, s: []const u8) !bool {
        if (std.mem.trim(u8, s, " \t\n").len == 0) return false;
        if (h.items.items.len > 0 and std.mem.eql(u8, h.items.getLast(), s)) return false;
        const d = try h.gpa.dupe(u8, s);
        errdefer h.gpa.free(d);
        try h.items.append(h.gpa, d);
        while (h.items.items.len > h.cap) h.gpa.free(h.items.orderedRemove(0));
        return true;
    }

    fn encode(w: *std.Io.Writer, s: []const u8) !void {
        for (s) |c| switch (c) {
            '\n' => try w.writeAll("\\n"),
            '\\' => try w.writeAll("\\\\"),
            else => try w.writeByte(c),
        };
    }

    /// `s` up to an escaped `end` (null: all of it), and how much of it that is.
    fn plain(o: *std.ArrayList(u8), gpa: std.mem.Allocator, s: []const u8, end: ?u8) !usize {
        o.clearRetainingCapacity();
        var i: usize = 0;
        while (i < s.len) : (i += 1) {
            if (s[i] == '\\' and i + 1 < s.len) {
                i += 1;
                if (end == s[i]) return i + 1;
                try o.append(gpa, if (s[i] == 'n') '\n' else s[i]);
            } else try o.append(gpa, s[i]);
        }
        return s.len;
    }

    /// The entries of other folders, then this one's: Up meets those first.
    fn decode(h: *History, data: []const u8) !void {
        var tmp: std.ArrayList(u8) = .empty;
        defer tmp.deinit(h.gpa);
        for ([_]bool{ false, true }) |mine| {
            var it = std.mem.splitScalar(u8, data, '\n');
            while (it.next()) |l| {
                var from: usize = 0;
                if (std.mem.startsWith(u8, l, "\\@")) from = 2 + try plain(&tmp, h.gpa, l[2..], ' ');
                if (mine != (from > 0 and std.mem.eql(u8, tmp.items, h.folder))) continue;
                _ = try plain(&tmp, h.gpa, l[from..], null);
                _ = try h.put(tmp.items);
            }
        }
    }

    /// What the file at `path` holds, and from now on each message goes there too. Several chats
    /// add to it side by side, and one that is killed has lost nothing.
    pub fn open(h: *History, io: std.Io, path: []const u8) void {
        h.read(io, path) catch {};
        h.io = io;
        h.path = path;
    }

    /// The entry as it stands in the file.
    fn row(h: *const History, s: []const u8) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(h.gpa);
        errdefer out.deinit();
        if (h.folder.len > 0) {
            try out.writer.writeAll("\\@");
            try encode(&out.writer, h.folder);
            try out.writer.writeAll("\\ ");
        }
        try encode(&out.writer, s);
        try out.writer.writeByte('\n');
        return out.toOwnedSlice();
    }

    fn append(gpa: std.mem.Allocator, io: std.Io, path: []const u8, l: []const u8) !void {
        const f = try locked(io, path);
        defer f.close(io);
        const end = try f.length(io);
        var last: [1]u8 = .{'\n'};
        if (end > 0) _ = try f.readPositionalAll(io, &last, end - 1);
        if (last[0] == '\n') return f.writePositionalAll(io, l, end);
        const whole = try std.mem.concat(gpa, u8, &.{ "\n", l }); // (a chat was killed while it wrote)
        defer gpa.free(whole);
        try f.writePositionalAll(io, whole, end);
    }

    /// (tests) Until the file has all of it.
    fn settle(h: *History) void {
        if (h.pen) |p| p.end();
        h.pen = null;
    }

    fn read(h: *History, io: std.Io, path: []const u8) !void {
        const f = try locked(io, path);
        defer f.close(io);
        const all = try f.length(io);
        const from = all -| max_read;
        const buf = try h.gpa.alloc(u8, @intCast(all - from));
        defer h.gpa.free(buf);
        var s: []const u8 = buf[0..try f.readPositionalAll(io, buf, from)];
        if (from > 0) s = s[if (std.mem.indexOfScalar(u8, s, '\n')) |n| n + 1 else s.len..];
        try h.decode(s);
        if (std.mem.count(u8, s, "\n") > 2 * h.cap or all > long_file) try h.trim(io, f, s);
    }

    /// The file has grown too long: its newest entries stay, of the big ones only the last few.
    fn trim(h: *History, io: std.Io, f: std.Io.File, s: []const u8) !void {
        var keep: std.ArrayList([]const u8) = .empty;
        defer keep.deinit(h.gpa);
        var it = std.mem.splitBackwardsScalar(u8, std.mem.trimEnd(u8, s, "\n"), '\n');
        var n: usize = 0;
        while (it.next()) |l| : (n += 1) {
            if (n == h.cap) break;
            if (l.len <= 16 << 10 or n < 20) try keep.append(h.gpa, l);
        }
        std.mem.reverse([]const u8, keep.items);
        var out: std.Io.Writer.Allocating = .init(h.gpa);
        defer out.deinit();
        for (keep.items) |l| try out.writer.print("{s}\n", .{l});
        try f.writePositionalAll(io, out.written(), 0);
        try f.setLength(io, out.written().len);
    }

    /// Open for this chat alone; it is only ever held for one read or write.
    fn locked(io: std.Io, path: []const u8) !std.Io.File {
        const private = @import("../../../operating_systems/private.zig");
        if (std.fs.path.dirname(path)) |d| private.dirPath(io, d) catch {};
        var o: std.Io.Dir.CreateFileOptions = .{ .read = true, .truncate = false, .permissions = private.file_perm, .lock = .exclusive };
        return std.Io.Dir.cwd().createFile(io, path, o) catch |e| {
            if (e != error.FileLocksUnsupported) return e; // (not every drive has them)
            o.lock = .none;
            return std.Io.Dir.cwd().createFile(io, path, o);
        };
    }
};

test "history: newlines, the cap, and no entry twice in a row" {
    const a = std.testing.allocator;
    var h = History.init(a, 2);
    defer h.deinit();
    for ([_][]const u8{ "one", "two\nlines \\ here", "two\nlines \\ here", " \n", "three" }) |s| try h.add(s);
    try std.testing.expectEqual(@as(usize, 2), h.items.items.len);
    try std.testing.expectEqualStrings("two\nlines \\ here", h.items.items[0]);
    try std.testing.expectEqualStrings("three", h.items.items[1]);
}

test "history: this folder's messages are the nearest, the others come after them" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const dir = try t.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const path = try std.fs.path.join(a, &.{ dir, "h" });
    defer a.free(path);
    try t.dir.writeFile(io, .{ .sub_path = "h", .data = "from before\n" }); // (written by an older version)
    for ([_][2][]const u8{ .{ "/a b", "one" }, .{ "/x\\y", "\\@two\\ \n2" }, .{ "/a b", "three" }, .{ "", "four" }, .{ "/x\\y", "five" } }) |x| {
        var h = History.init(a, 10);
        defer h.deinit();
        h.folder = x[0];
        h.open(io, path);
        try h.add(x[1]);
    }
    for ([_][2][]const u8{
        .{ "/a b", "from before|\\@two\\ \n2|four|five|one|three" },
        .{ "/x\\y", "from before|one|three|four|\\@two\\ \n2|five" },
        .{ "/new", "from before|one|\\@two\\ \n2|three|four|five" },
    }) |x| {
        var h = History.init(a, 10);
        defer h.deinit();
        h.folder = x[0];
        h.open(io, path);
        const all = try std.mem.join(a, "|", h.items.items);
        defer a.free(all);
        try std.testing.expectEqualStrings(x[1], all);
    }
}

test "history: two chats at once keep each other's messages, and a killed one its own" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const dir = try t.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const path = try std.fs.path.join(a, &.{ dir, "new", "h" });
    defer a.free(path);
    const T = struct {
        fn all(p: []const u8, cap: usize) ![]const u8 {
            var h = History.init(a, cap);
            defer h.deinit();
            h.open(io, p);
            return std.mem.join(a, "|", h.items.items);
        }
        fn expect(want: []const u8, p: []const u8, cap: usize) !void {
            const got = try all(p, cap);
            defer a.free(got);
            try std.testing.expectEqualStrings(want, got);
        }
    };
    {
        var x = History.init(a, 10);
        defer x.deinit();
        var y = History.init(a, 10);
        defer y.deinit();
        x.open(io, path);
        y.open(io, path);
        for ([_]*History{ &x, &y, &x }, [_][]const u8{ "from x", "from\ny", "x again" }) |h, s| {
            try h.add(s);
            h.settle();
        }
        try T.expect("from x|from\ny|x again", path, 10); // while both run
    }
    try T.expect("from x|from\ny|x again", path, 10);
    if (@import("builtin").os.tag != .windows) try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), (try t.dir.statFile(io, "new/h", .{})).permissions.toMode() & 0o777);
    // killed in the middle of a line, and much longer than what is read by itself
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(a);
    try big.appendSlice(a, "old\n");
    for (0..60) |i| {
        try big.print(a, "{d}", .{i});
        try big.appendNTimes(a, 'x', 150_000);
        try big.append(a, '\n');
    }
    try big.appendSlice(a, "cut");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = big.items });
    var z = History.init(a, 100);
    defer z.deinit();
    z.open(io, path);
    try std.testing.expectEqual(@as(usize, 62), z.items.items.len);
    try z.add("new");
    z.settle();
    var again = History.init(a, 100);
    defer again.deinit();
    again.open(io, path);
    try std.testing.expectEqual(@as(usize, 1 + 19 + 1 + 1), again.items.items.len); // the small ones, and the last of the big
    try std.testing.expectEqualStrings("old", again.items.items[0]);
    try std.testing.expectEqualStrings("cut", again.items.items[20]);
    try std.testing.expectEqualStrings("new", again.items.items[21]);
}

test "history: a file that is held up holds nobody up, and has all of it in order at the end" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const dir = try t.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const path = try std.fs.path.join(a, &.{ dir, "h" });
    defer a.free(path);
    var h = History.init(a, 100);
    h.open(io, path);
    const held = try History.locked(io, path);
    var want: std.Io.Writer.Allocating = .init(a);
    defer want.deinit();
    const t0 = std.Io.Timestamp.now(io, .awake).nanoseconds;
    for (0..20) |i| {
        var b: [16]u8 = undefined;
        const s = try std.fmt.bufPrint(&b, "line {d}", .{i});
        try h.add(s);
        try want.writer.print("{s}\n", .{s});
    }
    try std.testing.expect(std.Io.Timestamp.now(io, .awake).nanoseconds - t0 < 100 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(u64, 0), try held.length(io));
    held.close(io);
    h.deinit();
    const got = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 16));
    defer a.free(got);
    try std.testing.expectEqualStrings(want.written(), got);
}
