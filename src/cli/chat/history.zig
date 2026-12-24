//! Input history, capped; in its file one entry a line (newlines and backslashes escaped), after
//! the folder it was typed in: `\@/home/me/site\ fix the slugs`. A chat has what was typed in its
//! folder before what was typed elsewhere.
const std = @import("std");

pub const History = struct {
    gpa: std.mem.Allocator,
    items: std.ArrayList([]u8) = .empty,
    cap: usize,
    io: std.Io = undefined,
    path: []const u8 = "", // "": it is kept nowhere
    folder: []const u8 = "", // "": all are alike

    const max_entry = 256 << 10; // a longer one is only there while the chat runs
    const max_read = 64 << 20;
    const long_file = 8 << 20;

    pub fn init(gpa: std.mem.Allocator, cap: usize) History {
        return .{ .gpa = gpa, .cap = @max(cap, 1) };
    }

    pub fn deinit(h: *History) void {
        for (h.items.items) |s| h.gpa.free(s);
        h.items.deinit(h.gpa);
    }

    /// Skips blanks and a repeat of the last entry; drops the oldest past the cap. In the file it
    /// stands at once.
    pub fn add(h: *History, s: []const u8) !void {
        if (try h.put(s)) h.write(s) catch {}; // (a full disk is no reason to lose the message)
    }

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

    fn write(h: *History, s: []const u8) !void {
        if (h.path.len == 0 or s.len > max_entry) return;
        var out: std.Io.Writer.Allocating = .init(h.gpa);
        defer out.deinit();
        const f = try locked(h.io, h.path);
        defer f.close(h.io);
        const end = try f.length(h.io);
        var last: [1]u8 = .{'\n'};
        if (end > 0) _ = try f.readPositionalAll(h.io, &last, end - 1);
        if (last[0] != '\n') try out.writer.writeByte('\n'); // (a chat was killed while it wrote)
        if (h.folder.len > 0) {
            try out.writer.writeAll("\\@");
            try encode(&out.writer, h.folder);
            try out.writer.writeAll("\\ ");
        }
        try encode(&out.writer, s);
        try out.writer.writeByte('\n');
        try f.writePositionalAll(h.io, out.written(), end);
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
        const private = @import("../../sys/private.zig");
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
        try x.add("from x");
        try y.add("from\ny");
        try x.add("x again");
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
    var again = History.init(a, 100);
    defer again.deinit();
    again.open(io, path);
    try std.testing.expectEqual(@as(usize, 1 + 19 + 1 + 1), again.items.items.len); // the small ones, and the last of the big
    try std.testing.expectEqualStrings("old", again.items.items[0]);
    try std.testing.expectEqualStrings("cut", again.items.items[20]);
    try std.testing.expectEqualStrings("new", again.items.items[21]);
}
