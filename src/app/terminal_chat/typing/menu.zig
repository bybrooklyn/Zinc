//! What shows under the line as you type: the commands after a "/", a command's values,
//! the project's files after an "@". The nearest match comes first, then what this user runs most
//! (uses.zig); a lone "/" shows all of them so. What is left of the chosen name stands grey behind
//! the cursor (`ghost`). A command found by what its description says is only shown: Enter runs
//! what was named, and never something that changes the project on a guess (2026-12-24: /files
//! ran /undo, /style committed).
const std = @import("std");
const cmds = @import("../slash_commands/commands.zig");
const files = @import("files.zig");
const guess = @import("guess.zig");
const Uses = @import("uses.zig").Uses;
const offers = @import("offers.zig");
const skills_zig = @import("../extensions/skills.zig");
const Editor = @import("editor.zig").Editor;

pub const Row = struct { name: []const u8, note: []const u8 = "", on: bool = false };

pub const shown = 8;

pub const Menu = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    skills: []const cmds.Named = &.{}, // skills.zig: fixed for the chat
    jobs: bool = false, // there is one in the background
    uses: ?*Uses = null,
    kind: enum { none, command, skill, value, file, keys, hint } = .none, // skill: named within a message; hint: what one says of its arguments
    offers: offers.Offers = .{}, // what may come after a command
    chats: offers.Chats = .{},
    of: [40]u8 = undefined, // the command that a value is for
    of_n: usize = 0,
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
    const Hit = struct {
        name: []const u8,
        put: []const u8 = "",
        note: []const u8 = "",
        arg: cmds.Arg = .none,
        score: i32 = 0,
        uses: u32 = 0,
        at: usize = 0,
        how: How = .start,
        acts: bool = false,

        fn text(h: *const Hit) []const u8 {
            return if (h.put.len > 0) h.put else h.name;
        }
    };

    pub fn deinit(m: *Menu) void {
        m.hits.deinit(m.gpa);
        m.word.deinit(m.gpa);
        m.lister.end(m.io, m.gpa);
        m.gpa.free(m.listing);
        m.offers.deinit();
        m.chats.deinit(m.io);
    }

    pub fn open(m: *const Menu) bool {
        return m.hits.items.len > 0 and !m.shut;
    }

    /// The files, or the earlier chats, are not here yet, and there are none of before: only a row
    /// says so.
    pub fn waits(m: *const Menu) bool {
        if (m.shut) return false;
        return if (m.kind == .file) !m.known and m.lister.on != null else m.chatty() and !m.chats.known and m.chats.on != null;
    }

    /// It shows the earlier chats.
    fn chatty(m: *const Menu) bool {
        return m.kind == .value and past(m.of[0..m.of_n]);
    }

    fn past(name: []const u8) bool {
        return std.mem.eql(u8, name, "/resume") or std.mem.eql(u8, name, "/history");
    }

    /// Nothing in it can be chosen.
    pub fn read(m: *const Menu) bool {
        return m.kind == .keys or m.kind == .hint;
    }

    /// What may come after the command `name`; null: it takes nothing, or words of the user's own.
    fn after(m: *const Menu, name: []const u8) ?offers.List {
        if (past(name)) return if (m.chats.from != null) .{ .all = m.chats.all, .acts = true } else null;
        return m.offers.after(name);
    }

    /// Whether something shows once a space stands behind it.
    fn goesOn(m: *const Menu, name: []const u8) bool {
        if (m.hintOf(name) != null) return true;
        const l = m.after(name) orelse return false;
        return l.all.len > 0 or (past(name) and !m.chats.known);
    }

    fn hintOf(m: *const Menu, name: []const u8) ?cmds.Named {
        for (m.skills) |k| if (k.hint.len > 0 and std.mem.eql(u8, k.name, name)) return k;
        return null;
    }

    /// The hits for what stands before the cursor.
    pub fn follow(m: *Menu, line: []const u8, cur: usize) void {
        const was = m.kind;
        const chats = m.chatty();
        var other = false; // values of another command than before
        m.kind = .none;
        var word: []const u8 = "";
        const head = line[0..@min(cur, line.len)];
        if (head.len > 0 and line[0] == '/' and std.mem.indexOfAny(u8, line, "\n") == null) {
            if (std.mem.indexOfScalar(u8, head, ' ')) |sp| {
                const name = head[0..sp];
                m.from = sp + 1;
                if (head.len < line.len or sp > m.of.len) {
                    // in the middle of the line
                } else if (m.after(name) != null) {
                    m.kind = .value;
                    other = !std.mem.eql(u8, name, m.of[0..m.of_n]);
                } else if (line.len == sp + 1 and m.hintOf(name) != null) {
                    m.kind = .hint;
                }
                if (m.kind != .none) {
                    @memcpy(m.of[0..sp], name);
                    m.of_n = sp;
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
        if (m.kind == .none) if (slash(line, cur)) |at| {
            m.kind = .skill;
            m.from = at;
        };
        if (m.kind == .none) {
            m.hits.clearRetainingCapacity();
            m.shut = false;
            return;
        }
        word = head[m.from..];
        if (was == m.kind and !other and std.mem.eql(u8, word, m.word.items)) return;
        if (m.kind == .file and was != .file) m.lister.ask(m.io, m.gpa, m.flat);
        if (m.chatty() and !chats) m.chats.ask(m.io, m.gpa, m.offers.here);
        m.shut = false;
        m.sel = 0;
        m.moved = false;
        m.word.clearRetainingCapacity();
        m.word.appendSlice(m.gpa, word) catch {};
        m.find(word) catch {};
    }

    /// Takes in the files and chats that were asked for, once they are here. True: what shows is
    /// another.
    pub fn fill(m: *Menu) bool {
        var new = false;
        if (m.lister.take(m.io)) |x| {
            const old = m.listing;
            defer m.gpa.free(old);
            m.listing = x;
            m.known = true;
            if (m.kind == .file) { // (else the hits are of something else)
                m.anew();
                new = true;
            }
        }
        var old: ?std.heap.ArenaAllocator = null;
        if (m.chats.take(m.io, &old)) {
            if (m.chatty()) {
                m.anew();
                new = true;
            }
            if (old) |*x| x.deinit();
        }
        return new;
    }

    /// From the chat, at rest: what may come after a command by now.
    pub fn offer(m: *Menu, new: offers.Offers) void {
        var old = m.offers;
        m.offers = new;
        if (m.kind == .value) m.anew();
        old.deinit();
    }

    /// The hits for the same word, once there is more to choose from. What was chosen stays chosen; the
    /// names of before are still there.
    fn anew(m: *Menu) void {
        const chosen: ?Hit = if (m.moved and m.sel < m.hits.items.len) m.hits.items[m.sel] else null;
        m.find(m.word.items) catch {};
        m.sel = 0;
        m.moved = false;
        if (chosen) |c| for (m.hits.items, 0..) |h, i| if (std.mem.eql(u8, h.name, c.name) and std.mem.eql(u8, h.put, c.put)) {
            m.sel = i;
            m.moved = true;
        };
    }

    fn find(m: *Menu, word: []const u8) !void {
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
            .skill => for (m.skills) |c| if (std.ascii.startsWithIgnoreCase(c.name, word))
                try m.hits.append(m.gpa, .{ .name = c.name, .note = c.desc, .uses = if (m.uses) |u| u.of(c.name) else 0, .at = m.hits.items.len, .how = if (word.len > 1) .start else .words }),
            .hint => if (m.hintOf(m.of[0..m.of_n])) |k| try m.hits.append(m.gpa, .{ .name = k.hint, .note = k.desc, .how = .words }),
            .value => {
                const l = m.after(m.of[0..m.of_n]) orelse return;
                for (l.all) |*v| {
                    const s = @max(guess.alike(v.name, word) orelse -1, guess.alike(v.text(), word) orelse -1);
                    if (s < 0 or (word.len > 0 and s <= 300 and v.name.len > 20)) continue; // (a long title has the letters of any word in it)
                    const begun = word.len > 0 and std.ascii.startsWithIgnoreCase(v.text(), word);
                    try m.hits.append(m.gpa, .{ .name = v.name, .put = v.put, .note = v.note, .score = s, .at = m.hits.items.len, .acts = l.acts, .how = if (word.len == 0 or l.free) .words else if (begun) .start else .name });
                }
            },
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
        if (m.kind == .file and m.hits.items.len > 0 and std.mem.eql(u8, m.hits.items[0].name, word)) m.hits.clearRetainingCapacity();
        if (m.kind == .value or m.kind == .skill) for (m.hits.items) |h| if (std.ascii.eqlIgnoreCase(h.text(), word)) return m.hits.clearRetainingCapacity();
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
        const s = m.hits.items[m.sel].text();
        return if (std.ascii.startsWithIgnoreCase(s, w)) s[w.len..] else "";
    }

    /// Whether a row is chosen: by the user, or by what was typed. Else Enter is for the line as it is.
    pub fn marked(m: *const Menu) bool {
        return m.moved or (!m.read() and m.hits.items[0].how != .words);
    }

    /// Enter may run it at once: the user chose it, or began its name. Where other names begin so
    /// too, only what changes nothing.
    fn sure(m: *const Menu, h: Hit) bool {
        if (m.moved) return true;
        if (h.how != .start) return false;
        if (!h.acts or h.name.len == m.word.items.len) return true;
        var n: usize = 0;
        for (m.hits.items) |x| n += @intFromBool(x.how == .start);
        return n < 2;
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
        if (n == 0 or m.read()) return;
        const from: isize = if (m.marked()) @intCast(m.sel) else if (by > 0) -1 else 0;
        m.sel = @intCast(@mod(from + by, n));
        m.moved = true;
    }

    /// The wheel over it: as `move`, but it stops at the ends.
    pub fn turn(m: *Menu, by: isize) void {
        if (m.hits.items.len == 0 or m.read()) return;
        m.sel = @intCast(std.math.clamp(@as(isize, @intCast(m.sel)) + by, 0, @as(isize, @intCast(m.hits.items.len - 1))));
        m.moved = true;
    }

    /// The rows in view, the chosen one marked.
    pub fn rows(m: *Menu) []const Row {
        if (m.waits()) {
            m.window[0] = .{ .name = "", .note = if (m.kind == .file) "reading the files" else "reading the chats" };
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
        if (!m.open() or row >= n or m.read()) return false;
        m.sel = @min(m.sel -| (n - 1), m.hits.items.len - n) + row;
        m.moved = true;
        return true;
    }

    /// Put the chosen one into the line. True: the line is a whole command, and may be run.
    pub fn take(m: *Menu, ed: *Editor) !bool {
        return m.lay(ed, false);
    }

    /// The same for Tab, which runs nothing: where something can come after the command, that shows next.
    pub fn tab(m: *Menu, ed: *Editor) !void {
        _ = try m.lay(ed, true);
    }

    fn lay(m: *Menu, ed: *Editor, on: bool) !bool {
        if (m.read()) return false;
        const h = m.hits.items[m.sel];
        const line = ed.line();
        const end = @min(ed.cur, line.len);
        const more = h.arg == .needed or m.kind == .file or m.kind == .skill or (on and m.kind == .command and m.goesOn(h.name));
        const run = !more and m.sure(h);
        const space = more and (end == line.len or line[end] != ' ');
        const s = try std.fmt.allocPrint(m.gpa, "{s}{s}{s}{s}", .{ line[0..m.from], h.text(), if (space) " " else "", line[end..] });
        defer m.gpa.free(s);
        const cur = m.from + h.text().len + @intFromBool(more);
        try ed.setLine(s);
        ed.cur = @min(cur, s.len);
        m.hits.clearRetainingCapacity();
        return run;
    }
};

/// Where a name begins that the cursor stands behind: a "/" after a space, somewhere in a message. A
/// path is none, and neither is "and/or".
fn slash(line: []const u8, cur: usize) ?usize {
    if (cur > line.len or (cur < line.len and !skills_zig.space(line[cur]))) return null;
    var i = cur;
    while (i > 0) {
        i -= 1;
        if (line[i] == '/') return if (i > 0 and skills_zig.space(line[i - 1])) i else null;
        if (!skills_zig.letter(line[i])) return null;
    }
    return null;
}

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
    m.listing = try a.dupe(u8, "src/dock/old.zig\nsrc/app/terminal_chat/dock.zig\nREADME.md\n");
    const l = "look at @dock please";
    try ed.setLine(l);
    ed.cur = "look at @dock".len;
    m.follow(ed.line(), ed.cur);
    try std.testing.expectEqualStrings("src/app/terminal_chat/screen/dock.zig", m.rows()[0].name);
    try std.testing.expect(!try m.take(&ed));
    try std.testing.expectEqualStrings("look at @src/app/terminal_chat/screen/dock.zig please", ed.line());
    try std.testing.expectEqual("look at @src/app/terminal_chat/screen/dock.zig ".len, ed.cur);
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

test "what comes after a command shows under it: Tab goes on to it, and a word that begins one names it" {
    const a = std.testing.allocator;
    var hist = @import("history.zig").History.init(a, 4);
    defer hist.deinit();
    var ed = Editor.init(a, &hist);
    defer ed.deinit();
    const skills = [_]cmds.Named{ .{ .name = "/ticket", .desc = "work on one", .arg = .optional, .hint = "[number]" }, .{ .name = "/tidy", .desc = "a skill", .arg = .optional } };
    var m: Menu = .{ .gpa = a, .io = std.testing.io, .skills = &skills };
    defer m.deinit();
    var b: [256]u8 = undefined;
    const eq = std.testing.expectEqualStrings;
    const models = [_]cmds.Value{ .{ .name = "Qwen4", .put = "zinc", .note = "on this computer" }, .{ .name = "Claude Opus 5.6" }, .{ .name = "Claude Sonnet 5.6" }, .{ .name = "Claude Opus 5.6", .put = "x/opus" } };
    m.offers.models = &models;
    m.offers.files = &.{ .{ .name = "src/a.zig" }, .{ .name = "src/b.zig" } };
    try ed.setLine("/mo");
    m.follow(ed.line(), ed.cur);
    try m.tab(&ed);
    try eq("/model ", ed.line());
    try eq("Qwen4 Claude Opus 5.6 Claude Sonnet 5.6 Claude Opus 5.6", T.names(&m, ed.line(), &b));
    try std.testing.expect(!m.marked()); // Enter opens the screen, as it does without the space
    m.move(1);
    try std.testing.expect(try m.take(&ed));
    try eq("/model zinc", ed.line());
    // begun so far that only one can be meant, it runs; else it is written into the line
    for ([_]struct { []const u8, []const u8, bool, []const u8 }{ .{ "/model claude s", "/model Claude Sonnet 5.6", true, "onnet 5.6" }, .{ "/model claude", "/model Claude Opus 5.6", false, " Opus 5.6" }, .{ "/think hi", "/think high", true, "gh" } }) |x| {
        try ed.setLine(x[0]);
        m.follow(ed.line(), ed.cur);
        errdefer std.debug.print("{s}\n", .{x[0]});
        try eq(x[3], m.ghost());
        try std.testing.expect(m.marked());
        try std.testing.expectEqual(x[2], try m.take(&ed));
        try eq(x[1], ed.line());
        m.follow(ed.line(), ed.cur);
        try std.testing.expect(!m.open()); // all of it stands there
    }
    // a part of a path is an answer itself
    try eq("src/a.zig src/b.zig", T.names(&m, "/diff src", &b));
    try std.testing.expect(!m.marked() and m.ghost().len == 0);
    // what a skill says of its arguments is only to be read, until they are typed
    try eq("[number]", T.names(&m, "/ticket ", &b));
    m.move(1);
    try std.testing.expect(m.kind == .hint and !m.marked() and !m.choose(0) and std.mem.eql(u8, m.rows()[0].note, "work on one"));
    for ([_][]const u8{ "/ticket 1", "/tidy ", "/plan ", "/resume " }) |l| try eq("", T.names(&m, l, &b));
    try ed.setLine("/tick");
    m.follow(ed.line(), ed.cur);
    try m.tab(&ed);
    try eq("/ticket ", ed.line());
}
