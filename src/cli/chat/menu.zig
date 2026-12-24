//! What shows under the line as you type: the commands after a "/", a command's values,
//! the project's files after an "@". The nearest match comes first; a lone "/" shows the
//! commands used most.
const std = @import("std");
const cmds = @import("commands.zig");
const files = @import("files.zig");
const Editor = @import("editor.zig").Editor;

pub const Row = struct { name: []const u8, note: []const u8 = "", on: bool = false };

pub const shown = 8;

pub const Menu = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    skills: []const cmds.Named = &.{}, // skills.zig: fixed for the chat
    kind: enum { none, command, value, file } = .none,
    hits: std.ArrayList(Hit) = .empty,
    sel: usize = 0,
    /// the word the hits are for, and where it begins in the line
    word: std.ArrayList(u8) = .empty,
    from: usize = 0,
    shut: bool = false, // Esc, until the word changes
    listing: []const u8 = "", // the project's files, read when an "@" begins
    window: [shown + 1]Row = undefined,
    where: [40]u8 = undefined, // "1-8 of 31"

    const Hit = struct { name: []const u8, note: []const u8 = "", arg: cmds.Arg = .none, score: i32 = 0, at: usize = 0 };

    pub fn deinit(m: *Menu) void {
        m.hits.deinit(m.gpa);
        m.word.deinit(m.gpa);
        m.gpa.free(m.listing);
    }

    pub fn open(m: *const Menu) bool {
        return m.hits.items.len > 0 and !m.shut;
    }

    /// The hits for what stands before the cursor.
    pub fn follow(m: *Menu, line: []const u8, cur: usize) void {
        const was = m.kind;
        m.kind = .none;
        var word: []const u8 = "";
        const head = line[0..@min(cur, line.len)];
        if (head.len > 0 and line[0] == '/' and std.mem.indexOfAny(u8, line, "\n") == null) {
            if (std.mem.indexOfScalar(u8, head, ' ')) |sp| {
                if (cmds.values(head[0..sp]).len > 0 and std.mem.indexOfScalarPos(u8, line, sp + 1, ' ') == null) {
                    m.kind = .value;
                    m.from = sp + 1;
                }
            } else if (std.mem.indexOfAny(u8, line[1..], "/ ") == null) { // "/home/me" is no command
                m.kind = .command;
                m.from = 0;
            }
        } else if (files.atWord(line, cur)) |aw| {
            m.kind = .file;
            m.from = aw.start + 1;
        }
        if (m.kind == .none) {
            m.hits.clearRetainingCapacity();
            m.shut = false;
            return;
        }
        word = head[m.from..];
        if (was == m.kind and std.mem.eql(u8, word, m.word.items)) return;
        if (m.kind == .file and was != .file) m.read();
        m.shut = false;
        m.sel = 0;
        m.word.clearRetainingCapacity();
        m.word.appendSlice(m.gpa, word) catch {};
        m.find(line, word) catch {};
    }

    fn read(m: *Menu) void {
        m.gpa.free(m.listing);
        m.listing = files.gitFiles(m.io, m.gpa, ".") orelse files.listDir(m.io, m.gpa, ".") catch "";
    }

    fn find(m: *Menu, line: []const u8, word: []const u8) !void {
        m.hits.clearRetainingCapacity();
        switch (m.kind) {
            .none => {},
            .command => {
                // (as good a match: the more used first)
                for (cmds.list[0..4]) |c| try m.command(c.name, c.desc, c.arg, word);
                next: for (cmds.tasks) |c| {
                    for (m.skills) |k| if (std.mem.eql(u8, k.name, c.name)) continue :next; // the user's own goes before
                    try m.command(c.name, c.desc, .optional, word);
                }
                for (cmds.list[4..]) |c| try m.command(c.name, c.desc, c.arg, word);
                for (m.skills) |c| try m.command(c.name, c.desc, c.arg, word);
            },
            .value => for (cmds.values(line[0 .. m.from - 1])) |v| if (score(v.name, word)) |s|
                try m.hits.append(m.gpa, .{ .name = v.name, .note = v.note, .score = s, .at = m.hits.items.len }),
            .file => {
                var it = std.mem.tokenizeAny(u8, m.listing, "\r\n");
                while (it.next()) |p| {
                    if (files.odd(p)) continue;
                    const base = std.fs.path.basename(p);
                    const s = @max(if (score(base, word)) |x| x + 50 else -1, score(p, word) orelse -1);
                    if (s >= 0) try m.hits.append(m.gpa, .{ .name = p, .score = if (made(p)) s - 1000 else s, .at = m.hits.items.len });
                }
            },
        }
        std.mem.sort(Hit, m.hits.items, {}, struct {
            fn less(_: void, a: Hit, b: Hit) bool {
                return if (a.score != b.score) a.score > b.score else a.at < b.at;
            }
        }.less);
        if (m.hits.items.len > 200) m.hits.shrinkRetainingCapacity(200);
        // the word is whole already: nothing left to choose
        if (m.kind != .command and m.hits.items.len > 0 and std.mem.eql(u8, m.hits.items[0].name, word)) m.hits.clearRetainingCapacity();
    }

    fn command(m: *Menu, name: []const u8, desc: []const u8, arg: cmds.Arg, word: []const u8) !void {
        const s = score(name[1..], word[1..]) orelse inWords(desc, word[1..]) orelse return;
        try m.hits.append(m.gpa, .{ .name = name, .note = desc, .arg = arg, .score = @divTrunc(s, 100), .at = m.hits.items.len });
    }

    pub fn move(m: *Menu, by: isize) void {
        const n: isize = @intCast(m.hits.items.len);
        if (n > 0) m.sel = @intCast(@mod(@as(isize, @intCast(m.sel)) + by, n));
    }

    /// The wheel over it: as `move`, but it stops at the ends.
    pub fn turn(m: *Menu, by: isize) void {
        if (m.hits.items.len > 0) m.sel = @intCast(std.math.clamp(@as(isize, @intCast(m.sel)) + by, 0, @as(isize, @intCast(m.hits.items.len - 1))));
    }

    /// The rows in view, the chosen one marked.
    pub fn rows(m: *Menu) []const Row {
        if (!m.open()) return &.{};
        const n = @min(m.hits.items.len, shown);
        const first = @min(m.sel -| (n - 1), m.hits.items.len - n);
        for (m.window[0..n], m.hits.items[first..][0..n], first..) |*r, h, i| r.* = .{ .name = h.name, .note = h.note, .on = i == m.sel };
        if (m.hits.items.len <= shown) return m.window[0..n];
        m.window[n] = .{ .name = "", .note = std.fmt.bufPrint(&m.where, "{d}-{d} of {d}", .{ first + 1, first + n, m.hits.items.len }) catch "" };
        return m.window[0 .. n + 1];
    }

    /// The row of `rows` that was clicked becomes the chosen one. False: it is none of them.
    pub fn choose(m: *Menu, row: usize) bool {
        const n = @min(m.hits.items.len, shown);
        if (!m.open() or row >= n) return false;
        m.sel = @min(m.sel -| (n - 1), m.hits.items.len - n) + row;
        return true;
    }

    /// Put the chosen one into the line. True: the line is a whole command, to be run.
    pub fn take(m: *Menu, ed: *Editor) !bool {
        const h = m.hits.items[m.sel];
        const line = ed.line();
        const end = @min(ed.cur, line.len);
        const more = h.arg == .needed or m.kind == .file;
        const space = more and (end == line.len or line[end] != ' ');
        const s = try std.fmt.allocPrint(m.gpa, "{s}{s}{s}{s}", .{ line[0..m.from], h.name, if (space) " " else "", line[end..] });
        defer m.gpa.free(s);
        const cur = m.from + h.name.len + @intFromBool(more);
        try ed.setLine(s);
        ed.cur = @min(cur, s.len);
        m.hits.clearRetainingCapacity();
        return !more;
    }
};

/// What a tool makes again: named only when nothing else fits.
fn made(path: []const u8) bool {
    if (std.mem.endsWith(u8, path, ".pyc")) return true;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |x| for ([_][]const u8{ "__pycache__", "node_modules", ".venv", ".zig-cache" }) |d| if (std.mem.eql(u8, x, d)) return true;
    return false;
}

/// How well `name` answers `q`, higher is better; null: not at all. First its start, then a
/// word's start in it, then anywhere, then the letters in order.
fn score(name: []const u8, q: []const u8) ?i32 {
    if (q.len == 0) return 0;
    const len: i32 = @intCast(@min(name.len, 200));
    if (std.ascii.startsWithIgnoreCase(name, q)) return 1000 - len;
    if (std.ascii.findIgnoreCase(name, q)) |i|
        return (if (std.mem.indexOfScalar(u8, "/_-. ", name[i - 1]) != null) @as(i32, 800) else 600) - len;
    if (q.len < 2) return null;
    var k: usize = 0;
    var gaps: i32 = 0;
    for (name) |c| {
        if (k < q.len and std.ascii.toLower(c) == std.ascii.toLower(q[k])) k += 1 else if (k > 0 and k < q.len) gaps += 1;
    }
    return if (k == q.len) @max(300 - 4 * gaps - @divTrunc(len, 4), 1) else null;
}

fn inWords(desc: []const u8, q: []const u8) ?i32 {
    if (q.len < 3) return null;
    const i = std.ascii.findIgnoreCase(desc, q) orelse return null;
    return if (i == 0 or desc[i - 1] == ' ') 100 else null;
}

const T = struct {
    fn names(m: *Menu, line: []const u8, buf: *[256]u8) []const u8 {
        m.follow(line, line.len);
        var n: usize = 0;
        for (m.rows()) |r| {
            const s = std.fmt.bufPrint(buf[n..], "{s}{s} ", .{ if (r.on) ">" else "", r.name }) catch break;
            n += s.len;
        }
        return std.mem.trimEnd(u8, buf[0..n], " ");
    }
};

test "a slash shows the common commands, letters the nearest, values after a command" {
    const a = std.testing.allocator;
    var m: Menu = .{ .gpa = a, .io = std.testing.io };
    defer m.deinit();
    var b: [256]u8 = undefined;
    try std.testing.expect(std.mem.startsWith(u8, T.names(&m, "/", &b), ">/plan /undo "));
    try std.testing.expectEqual(@as(usize, shown + 1), m.rows().len); // and where in the list they are
    try std.testing.expect(std.mem.startsWith(u8, T.names(&m, "/th", &b), ">/think"));
    try std.testing.expect(std.mem.startsWith(u8, T.names(&m, "/hsty", &b), ">/history")); // letters in order
    try std.testing.expect(std.mem.indexOf(u8, T.names(&m, "/picture", &b), "/image") != null); // by what it does
    try std.testing.expectEqualStrings(">high hide xhigh", T.names(&m, "/think hi", &b));
    for ([_][]const u8{ "", "hello", "//x", "/home/me/a.py", "/zzzz", "/think high", "a /x" }) |l| try std.testing.expectEqualStrings("", T.names(&m, l, &b));
}

test "the arrows choose, Esc shuts, and the chosen one lands in the line" {
    const a = std.testing.allocator;
    var hist = @import("history.zig").History.init(a, 4);
    defer hist.deinit();
    var ed = Editor.init(a, &hist);
    defer ed.deinit();
    var m: Menu = .{ .gpa = a, .io = std.testing.io };
    defer m.deinit();
    try ed.setLine("/");
    m.follow(ed.line(), ed.cur);
    m.move(1);
    m.follow(ed.line(), ed.cur); // nothing typed: the choice stays
    try std.testing.expect(m.choose(3) and std.mem.eql(u8, m.rows()[3].name, "/clear") and m.rows()[3].on and !m.choose(shown));
    try std.testing.expect(m.choose(1));
    m.turn(-3);
    try std.testing.expectEqual(@as(usize, 0), m.sel);
    m.turn(1);
    try std.testing.expect(try m.take(&ed));
    try std.testing.expectEqualStrings("/undo", ed.line());
    try ed.setLine("/ima");
    m.follow(ed.line(), ed.cur);
    try std.testing.expect(!try m.take(&ed)); // it wants a path
    try std.testing.expectEqualStrings("/image ", ed.line());
    m.follow("/ima", 0); // the cursor before the slash
    try std.testing.expect(!m.open());
    try ed.setLine("/s");
    m.follow(ed.line(), ed.cur);
    m.shut = true;
    m.follow(ed.line(), ed.cur);
    try std.testing.expect(!m.open());
    try ed.setLine("/st");
    m.follow(ed.line(), ed.cur);
    try std.testing.expect(m.open());
    m.move(-1);
    try std.testing.expect(m.sel == m.hits.items.len - 1);
}

test "files: the name counts more than the folders, and the rest of the line stays" {
    const a = std.testing.allocator;
    var hist = @import("history.zig").History.init(a, 4);
    defer hist.deinit();
    var ed = Editor.init(a, &hist);
    defer ed.deinit();
    var m: Menu = .{ .gpa = a, .io = std.testing.io };
    defer m.deinit();
    m.kind = .file; // the listing below, not this folder's
    m.listing = try a.dupe(u8, "src/dock/old.zig\nsrc/cli/chat/dock.zig\nREADME.md\n");
    const l = "look at @dock please";
    try ed.setLine(l);
    ed.cur = "look at @dock".len;
    m.follow(ed.line(), ed.cur);
    try std.testing.expectEqualStrings("src/cli/chat/dock.zig", m.rows()[0].name);
    try std.testing.expect(!try m.take(&ed));
    try std.testing.expectEqualStrings("look at @src/cli/chat/dock.zig please", ed.line());
    try std.testing.expectEqual("look at @src/cli/chat/dock.zig ".len, ed.cur);
}
