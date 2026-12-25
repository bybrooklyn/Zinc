//! What shows under the line as you type: the commands after a "/", a command's values,
//! the project's files after an "@". The nearest match comes first, then what this user runs most
//! (uses.zig); a lone "/" shows all of them so. What is left of the chosen name stands grey behind
//! the cursor (`ghost`). A command found by what its description says is only shown: Enter runs
//! what was named, and never something that changes the project on a guess (2026-12-24: /files
//! ran /undo, /style committed).
const std = @import("std");
const cmds = @import("commands.zig");
const files = @import("files.zig");
const guess = @import("guess.zig");
const Uses = @import("uses.zig").Uses;
const Editor = @import("editor.zig").Editor;

pub const Row = struct { name: []const u8, note: []const u8 = "", on: bool = false };

pub const shown = 8;

pub const Menu = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    skills: []const cmds.Named = &.{}, // skills.zig: fixed for the chat
    jobs: bool = false, // there is one in the background
    uses: ?*Uses = null,
    kind: enum { none, command, value, file, keys } = .none,
    hits: std.ArrayList(Hit) = .empty,
    sel: usize = 0,
    moved: bool = false, // the user chose the row: arrows, wheel or a click
    /// the word the hits are for, and where it begins in the line
    word: std.ArrayList(u8) = .empty,
    from: usize = 0,
    shut: bool = false, // Esc, until the word changes
    listing: []const u8 = "", // the project's files, read anew when an "@" begins; until they are here, those of before
    lister: files.Lister = .{},
    known: bool = false, // they were read once
    flat: bool = false, // in no project (ground.zig): only the names in this folder, nothing is walked through
    window: [cmds.keys.len + shown + 1]Row = undefined,
    where: [40]u8 = undefined, // "1-8 of 31"

    /// What of a command the word met: its description, letters of its name, or the name's start.
    const How = enum { words, name, start };
    const Hit = struct { name: []const u8, note: []const u8 = "", arg: cmds.Arg = .none, score: i32 = 0, uses: u32 = 0, at: usize = 0, how: How = .start, acts: bool = false };

    pub fn deinit(m: *Menu) void {
        m.hits.deinit(m.gpa);
        m.word.deinit(m.gpa);
        m.lister.end(m.io, m.gpa);
        m.gpa.free(m.listing);
    }

    pub fn open(m: *const Menu) bool {
        return m.hits.items.len > 0 and !m.shut;
    }

    /// The files are not here yet, and there are none of before: only a row says so.
    pub fn waits(m: *const Menu) bool {
        return m.kind == .file and !m.known and !m.shut and m.lister.on != null;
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
        } else if (std.mem.eql(u8, line, "?")) {
            m.kind = .keys;
            m.from = 0;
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
        if (m.kind == .file and was != .file) m.lister.ask(m.io, m.gpa, m.flat);
        m.shut = false;
        m.sel = 0;
        m.moved = false;
        m.word.clearRetainingCapacity();
        m.word.appendSlice(m.gpa, word) catch {};
        m.find(line, word) catch {};
    }

    /// Takes in the files that were asked for, once they are here. True: what shows is another.
    pub fn fill(m: *Menu) bool {
        const new = m.lister.take(m.io) orelse return false;
        const old = m.listing;
        defer m.gpa.free(old);
        m.listing = new;
        m.known = true;
        if (m.kind != .file) return false; // (the hits are of something else)
        const chosen: ?[]const u8 = if (m.moved and m.sel < m.hits.items.len) m.hits.items[m.sel].name else null;
        m.find("", m.word.items) catch {};
        m.sel = 0;
        m.moved = false;
        if (chosen) |c| for (m.hits.items, 0..) |h, i| if (std.mem.eql(u8, h.name, c)) {
            m.sel = i;
            m.moved = true;
        };
        return true;
    }

    fn find(m: *Menu, line: []const u8, word: []const u8) !void {
        m.hits.clearRetainingCapacity();
        switch (m.kind) {
            .none => {},
            .keys => for (cmds.keys) |k| try m.hits.append(m.gpa, .{ .name = k.name, .note = k.desc, .at = m.hits.items.len }),
            .command => {
                try m.commands(word, false);
                for (m.hits.items) |h| {
                    if (h.how != .words) break;
                } else try m.commands(word, true); // no name has it: it is typed with a slip
            },
            .value => for (cmds.values(line[0 .. m.from - 1])) |v| if (guess.score(v.name, word)) |s|
                try m.hits.append(m.gpa, .{ .name = v.name, .note = v.note, .score = s, .at = m.hits.items.len, .how = if (word.len == 0) .words else if (std.ascii.startsWithIgnoreCase(v.name, word)) .start else .name }),
            .file => {
                var it = std.mem.tokenizeAny(u8, m.listing, "\r\n");
                while (it.next()) |p| {
                    if (files.odd(p)) continue;
                    const base = std.fs.path.basename(p);
                    const s = @max(if (guess.alike(base, word)) |x| x + 50 else -1, guess.alike(p, word) orelse -1);
                    if (s >= 0) try m.hits.append(m.gpa, .{ .name = p, .score = if (made(p)) s - 1000 else s, .at = m.hits.items.len });
                }
            },
        }
        std.mem.sort(Hit, m.hits.items, {}, struct {
            fn less(_: void, a: Hit, b: Hit) bool {
                return if (a.score != b.score) a.score > b.score else if (a.uses != b.uses) a.uses > b.uses else a.at < b.at;
            }
        }.less);
        if (m.hits.items.len > 200) m.hits.shrinkRetainingCapacity(200);
        // the word is whole already: nothing left to choose
        if (m.kind != .command and m.hits.items.len > 0 and std.mem.eql(u8, m.hits.items[0].name, word)) m.hits.clearRetainingCapacity();
    }

    /// (The lists have what most people use first; that decides where nothing else does.)
    fn commands(m: *Menu, word: []const u8, loose: bool) !void {
        for (cmds.list[0..4]) |c| try m.command(c, word, loose);
        next: for (cmds.tasks) |c| {
            for (m.skills) |k| if (std.mem.eql(u8, k.name, c.name)) continue :next; // the user's own goes before
            try m.command(.{ .name = c.name, .desc = c.desc, .arg = .optional, .acts = true }, word, loose);
        }
        for (cmds.list[4..]) |c| if (m.jobs or word.len > 1 or !std.mem.eql(u8, c.name, cmds.jobs)) try m.command(c, word, loose);
        for (m.skills) |c| try m.command(.{ .name = c.name, .desc = c.desc, .arg = c.arg, .acts = true }, word, loose);
        for (cmds.rest) |c| if (loose or (word.len > 1 and std.ascii.startsWithIgnoreCase(c.name, word))) try m.command(c, word, loose);
    }

    /// `loose`: only what a slip explains, or letters of a name that is not shown before it is begun.
    fn command(m: *Menu, c: cmds.Named, word: []const u8, loose: bool) !void {
        const q = word[1..];
        const name = c.name[1..];
        const s = guess.score(name, q);
        var h: Hit = .{ .name = c.name, .note = c.desc, .arg = c.arg, .at = m.hits.items.len, .acts = c.acts, .uses = if (m.uses) |u| u.of(c.name) else 0, .how = .name };
        if (q.len == 0) {
            // all of them, by use alone
        } else if (std.ascii.eqlIgnoreCase(name, q)) {
            h.how = .start;
            h.score = 100;
        } else if (s) |x| {
            if (std.ascii.startsWithIgnoreCase(name, q)) h.how = .start;
            h.score = 2 + @divTrunc(x, 100); // (a start, a word's start, somewhere in it, letters in order)
        } else if (loose and guess.slip(name, q)) {
            h.score = 1;
        } else if (!loose and guess.inWords(c.desc, q)) {
            h.how = .words;
        } else return;
        if (loose) for (m.hits.items) |*x| if (std.mem.eql(u8, x.name, c.name)) { // (its description has it, too)
            h.at = x.at;
            x.* = h;
            return;
        };
        try m.hits.append(m.gpa, h);
    }

    /// The rest of the chosen name, once its beginning is typed: grey behind the cursor.
    pub fn ghost(m: *const Menu) []const u8 {
        const w = m.word.items;
        if (!m.open() or !(m.kind == .command or m.kind == .value) or w.len < 1 + @as(usize, @intFromBool(m.kind == .command)) or !m.marked()) return "";
        const s = m.hits.items[m.sel].name;
        return if (std.ascii.startsWithIgnoreCase(s, w)) s[w.len..] else "";
    }

    /// Whether a row is chosen: by the user, or by what was typed. Else Enter is for the line as it is.
    pub fn marked(m: *const Menu) bool {
        if (m.kind == .keys) return false; // only to be read
        return m.moved or m.hits.items[0].how != .words;
    }

    /// Enter may run it at once: the user chose it, or began its name. Where other names begin so
    /// too, only what changes nothing.
    fn sure(m: *const Menu, h: Hit) bool {
        if (m.moved) return true;
        if (h.how != .start) return false;
        if (m.kind != .command) return true;
        if (!h.acts or h.name.len == m.word.items.len) return true;
        return m.hits.items.len < 2 or m.hits.items[1].how != .start;
    }

    /// `line` is run now, and may begin with a command: it counts.
    pub fn ran(m: *Menu, line: []const u8) void {
        const u = m.uses orelse return;
        const name = line[0 .. std.mem.indexOfAny(u8, line, " \t\n") orelse line.len];
        for ([_][]const cmds.Named{ &cmds.list, &cmds.rest, m.skills }) |l| for (l) |c| if (std.mem.eql(u8, c.name, name)) return u.add(c.name);
        if (cmds.isTask(name)) u.add(name);
    }

    pub fn move(m: *Menu, by: isize) void {
        const n: isize = @intCast(m.hits.items.len);
        if (n == 0 or m.kind == .keys) return;
        const from: isize = if (m.marked()) @intCast(m.sel) else if (by > 0) -1 else 0;
        m.sel = @intCast(@mod(from + by, n));
        m.moved = true;
    }

    /// The wheel over it: as `move`, but it stops at the ends.
    pub fn turn(m: *Menu, by: isize) void {
        if (m.hits.items.len == 0 or m.kind == .keys) return;
        m.sel = @intCast(std.math.clamp(@as(isize, @intCast(m.sel)) + by, 0, @as(isize, @intCast(m.hits.items.len - 1))));
        m.moved = true;
    }

    /// The rows in view, the chosen one marked.
    pub fn rows(m: *Menu) []const Row {
        if (m.waits()) {
            m.window[0] = .{ .name = "", .note = "reading the files" };
            return m.window[0..1];
        }
        if (!m.open()) return &.{};
        const most = if (m.kind == .keys) cmds.keys.len else shown;
        const n = @min(m.hits.items.len, most);
        const first = @min(m.sel -| (n - 1), m.hits.items.len - n);
        for (m.window[0..n], m.hits.items[first..][0..n], first..) |*r, h, i| r.* = .{ .name = h.name, .note = h.note, .on = i == m.sel and m.marked() };
        if (m.hits.items.len <= most) return m.window[0..n];
        m.window[n] = .{ .name = "", .note = std.fmt.bufPrint(&m.where, "{d}-{d} of {d}", .{ first + 1, first + n, m.hits.items.len }) catch "" };
        return m.window[0 .. n + 1];
    }

    /// The row of `rows` that was clicked becomes the chosen one. False: it is none of them.
    pub fn choose(m: *Menu, row: usize) bool {
        const n = @min(m.hits.items.len, shown);
        if (!m.open() or row >= n or m.kind == .keys) return false;
        m.sel = @min(m.sel -| (n - 1), m.hits.items.len - n) + row;
        m.moved = true;
        return true;
    }

    /// Put the chosen one into the line. True: the line is a whole command, and may be run.
    pub fn take(m: *Menu, ed: *Editor) !bool {
        const h = m.hits.items[m.sel];
        const line = ed.line();
        const end = @min(ed.cur, line.len);
        const more = h.arg == .needed or m.kind == .file;
        const run = !more and m.sure(h);
        const space = more and (end == line.len or line[end] != ' ');
        const s = try std.fmt.allocPrint(m.gpa, "{s}{s}{s}{s}", .{ line[0..m.from], h.name, if (space) " " else "", line[end..] });
        defer m.gpa.free(s);
        const cur = m.from + h.name.len + @intFromBool(more);
        try ed.setLine(s);
        ed.cur = @min(cur, s.len);
        m.hits.clearRetainingCapacity();
        return run;
    }
};

/// What a tool makes again: named only when nothing else fits.
fn made(path: []const u8) bool {
    if (std.mem.endsWith(u8, path, ".pyc")) return true;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |x| for ([_][]const u8{ "__pycache__", "node_modules", ".venv", ".zig-cache", ".DS_Store" }) |d| if (std.mem.eql(u8, x, d)) return true;
    return false;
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
    try std.testing.expect(std.mem.startsWith(u8, T.names(&m, "/rsme", &b), ">/resume")); // letters in order
    try std.testing.expect(std.mem.startsWith(u8, T.names(&m, "/tokens", &b), "/usage")); // by what it does: shown, not chosen
    try std.testing.expect(std.mem.indexOf(u8, T.names(&m, "/", &b), cmds.jobs) == null and m.hits.items.len == cmds.list.len + cmds.tasks.len - 1);
    m.jobs = true; // one runs now
    _ = T.names(&m, "", &b);
    _ = T.names(&m, "/", &b);
    try std.testing.expectEqual(cmds.list.len + cmds.tasks.len, m.hits.items.len);
    try std.testing.expectEqualStrings(">/history", T.names(&m, "/histo", &b)); // another name: once it is begun
    try std.testing.expect(std.mem.startsWith(u8, T.names(&m, "?", &b), "Enter Shift+Enter ") and !m.marked() and m.rows().len == cmds.keys.len);
    try std.testing.expectEqualStrings(">high hide xhigh", T.names(&m, "/think hi", &b));
    for ([_][]const u8{ "", "hello", "//x", "/home/me/a.py", "/zzzz", "/think high", "a /x" }) |l| try std.testing.expectEqualStrings("", T.names(&m, l, &b));
    try std.testing.expect(std.mem.startsWith(u8, T.names(&m, "/think ", &b), "auto off ") and !m.marked()); // nothing is typed of it: Enter is for the line
    try std.testing.expectEqualStrings(">/think", T.names(&m, "/thnik", &b)); // a slip
    try std.testing.expectEqualStrings("", m.ghost());
    _ = T.names(&m, "/think xh", &b);
    try std.testing.expectEqualStrings("igh", m.ghost());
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
    try std.testing.expect(m.choose(3) and std.mem.eql(u8, m.rows()[3].name, "/resume") and m.rows()[3].on and !m.choose(shown));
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
    try ed.setLine("/co");
    m.follow(ed.line(), ed.cur);
    try std.testing.expect(m.open());
    m.move(-1);
    try std.testing.expect(m.sel == m.hits.items.len - 1);
}

test "Enter runs what was named: no command by its description, and none that changes something on a guess" {
    const a = std.testing.allocator;
    var hist = @import("history.zig").History.init(a, 4);
    defer hist.deinit();
    var ed = Editor.init(a, &hist);
    defer ed.deinit();
    const skills = [_]cmds.Named{.{ .name = "/contract", .desc = "a skill" }};
    var m: Menu = .{ .gpa = a, .io = std.testing.io, .skills = &skills };
    defer m.deinit();
    const Got = enum { none, line, run }; // nothing chosen; it lands in the line; it runs
    for ([_]struct { []const u8, Got, []const u8 }{
        .{ "/files", .none, "" }, .{ "/style", .none, "" }, .{ "/message", .none, "" }, .{ "/speed", .none, "" }, // in descriptions
        .{ "/undo", .run, "/undo" }, .{ "/un", .run, "/undo" }, .{ "/commit", .run, "/commit" }, .{ "/com", .line, "/commit" }, // (/compact begins so too)
        .{ "/co", .line, "/commit" }, .{ "/r", .run, "/resume" }, .{ "/red", .run, "/redo" }, .{ "/th", .run, "/think" }, .{ "/he", .run, "/help" }, // (a list to choose from changes nothing)
        .{ "/contr", .run, "/contract" }, .{ "/rsme", .line, "/resume" }, .{ "/d", .run, "/diff" }, .{ "/", .line, "/plan" }, // letters of the name
        .{ "/history", .run, "/history" }, .{ "/stats", .run, "/stats" }, .{ "/cost", .run, "/cost" }, .{ "/hist", .run, "/history" }, // other names
    }) |x| {
        try ed.setLine(x[0]);
        m.follow(ed.line(), ed.cur);
        errdefer std.debug.print("typed: {s}\n", .{x[0]});
        try std.testing.expect(m.open());
        try std.testing.expectEqual(x[1] != .none, m.marked());
        try std.testing.expectEqual(m.marked(), m.rows()[0].on);
        if (x[1] == .none) continue;
        try std.testing.expectEqual(x[1] == .run, try m.take(&ed));
        try std.testing.expectEqualStrings(x[2], ed.line());
        if (x[1] == .run) continue;
        m.follow(ed.line(), ed.cur); // it stands there in full now: Enter once more
        try std.testing.expect(m.marked() and try m.take(&ed));
        try std.testing.expectEqualStrings(x[2], ed.line());
    }
    try ed.setLine("/files"); // but the arrows choose any of them
    m.follow(ed.line(), ed.cur);
    m.move(1);
    try std.testing.expect(m.sel == 0 and m.rows()[0].on and try m.take(&ed));
    try std.testing.expectEqualStrings("/undo", ed.line());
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

test "files: a name with other letters than English ones is found, and the Finder's own files come last" {
    const a = std.testing.allocator;
    var m: Menu = .{ .gpa = a, .io = std.testing.io };
    defer m.deinit();
    m.kind = .file; // the listing below, not this folder's
    m.listing = try a.dupe(u8, ".DS_Store\ngrund.txt\ngröße.txt\nsrc/.DS_Store\nsrc/a.py\n");
    var b: [256]u8 = undefined;
    try std.testing.expectEqualStrings(">größe.txt", T.names(&m, "look at @grö", &b));
    a.free(m.listing);
    m.listing = try a.dupe(u8, "cafe\u{301}.md\ngrund.txt\n"); // as macOS names it
    try std.testing.expectEqualStrings(">cafe\u{301}.md", T.names(&m, "look at @café", &b));
    a.free(m.listing);
    m.listing = try a.dupe(u8, ".DS_Store\ngrund.txt\ngröße.txt\nsrc/.DS_Store\nsrc/a.py\n");
    try std.testing.expectEqualStrings(">grund.txt größe.txt src/a.py .DS_Store src/.DS_Store", T.names(&m, "look at @", &b));
}

const Held = struct { // the files, held up until `go`
    var go: std.atomic.Value(bool) = .init(true);
    var names: []const u8 = "";
    fn read(io: std.Io, gpa: std.mem.Allocator, _: bool) []u8 {
        while (!go.load(.acquire)) std.Io.sleep(io, .fromMilliseconds(1), .awake) catch return &.{}; // (cancelled)
        return gpa.dupe(u8, names) catch &.{};
    }
    fn come(m: *Menu, s: []const u8) !void {
        names = s;
        go.store(true, .release);
        for (0..5000) |_| if (m.lister.here.load(.acquire)) break else try std.Io.sleep(m.io, .fromMilliseconds(1), .awake);
        try std.testing.expect(m.fill() and !m.fill());
        go.store(false, .release);
    }
};

test "files: the list opens at once and fills in, those of before show until then, and what was chosen stays chosen" {
    const a = std.testing.allocator;
    var hist = @import("history.zig").History.init(a, 4);
    defer hist.deinit();
    var ed = Editor.init(a, &hist);
    defer ed.deinit();
    var m: Menu = .{ .gpa = a, .io = std.testing.io, .lister = .{ .read = Held.read } };
    defer m.deinit(); // (with one on its way that never comes)
    var b: [256]u8 = undefined;
    Held.go.store(false, .release);
    defer Held.go.store(true, .release);
    _ = T.names(&m, "@", &b);
    try std.testing.expect(m.waits() and !m.open() and !m.fill());
    try std.testing.expectEqualStrings("reading the files", m.rows()[0].note);
    _ = T.names(&m, "@do", &b); // typed on meanwhile
    try Held.come(&m, "README.md\nsrc/dock.zig\n");
    try std.testing.expect(!m.waits());
    try std.testing.expectEqualStrings("src/dock.zig", m.rows()[0].name);
    _ = T.names(&m, "", &b);
    try std.testing.expectEqualStrings(">README.md src/dock.zig", T.names(&m, "@", &b)); // of before, at once
    m.move(1);
    try Held.come(&m, "README.md\na.md\nsrc/dock.zig\n");
    try std.testing.expect(m.sel == 2 and m.moved);
    try ed.setLine("@");
    try std.testing.expect(!try m.take(&ed));
    try std.testing.expectEqualStrings("@src/dock.zig ", ed.line());
    // a menu of something else is left alone, and leaving does not wait for the files
    _ = T.names(&m, "", &b);
    _ = T.names(&m, "@", &b);
    try std.testing.expect(std.mem.startsWith(u8, T.names(&m, "/", &b), ">/plan /undo "));
    Held.names = "new.md\n";
    Held.go.store(true, .release);
    for (0..5000) |_| if (m.lister.here.load(.acquire)) break else try std.Io.sleep(m.io, .fromMilliseconds(1), .awake);
    try std.testing.expect(!m.fill() and std.mem.startsWith(u8, m.rows()[0].name, "/plan"));
    Held.go.store(false, .release);
    _ = T.names(&m, "", &b);
    try std.testing.expectEqualStrings(">new.md", T.names(&m, "@", &b));
}
