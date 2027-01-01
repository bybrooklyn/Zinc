//! A right click opens one row at the mouse: Copy, Info, Open. Copy takes what is under it: what is
//! marked, a link, a file's path, the command of a line of work, a block of code, else the answer as it
//! was written. Info is one row with the few figures that are known, Open does what a click does. What
//! it is about is found when the row opens: text that comes meanwhile changes nothing in it.
const std = @import("std");
const screen = @import("../screen/screen.zig");
const theme = @import("../screen/theme.zig");
const text = @import("../screen/text.zig");
const texts = @import("../saved_chats/texts.zig");
const keys = @import("keys.zig");
const clip = @import("clip.zig");
const opens = @import("opens.zig");
const Screen = screen.Screen;
const Spot = screen.Spot;
const Allocator = std.mem.Allocator;

pub const Target = struct {
    copy: []const u8 = "",
    said: []const u8 = "Copied", // when it is copied
    info: []const u8 = "", // "": nothing is known
    open: enum { no, step, spot } = .no,
    id: u32 = 0,
};

const Word = enum { Copy, Info, Open };

pub const Row = struct {
    ar: ?std.heap.ArenaAllocator = null, // of what stands in it; null: it is not there
    on: ?*Screen = null, // the text it lies over
    of: Target = .{},
    spot: Spot = .{ .row = 0, .col = 0 },
    told: bool = false, // Info was taken: the figures stand in the words' place
    x: usize = 0, // its first cell in the window
    y: usize = 0,
    w: usize = 0,
    sel: usize = 0,

    pub fn there(r: *const Row) bool {
        return r.ar != null;
    }

    fn words(r: *const Row, b: *[3]Word) []const Word {
        b.* = .{ .Copy, .Info, .Open };
        var n: usize = 1;
        if (r.of.info.len > 0) n += 1;
        if (r.of.open != .no) {
            b[n] = .Open;
            n += 1;
        }
        return b[0..n];
    }

    /// Whether the mouse is over a word of it, and which.
    pub fn at(r: *const Row, y: usize, x: usize) ?usize {
        if (!r.there() or r.told or y != r.y or x < r.x + 2) return null;
        var b: [3]Word = undefined;
        const i = (x - r.x - 2) / (word_w + 1);
        return if (i < r.words(&b).len and (x - r.x - 2) % (word_w + 1) < word_w) i else null;
    }

    const word_w = " Copy ".len; // (all three have four letters)

    /// " | Copy  Info  Open | ": an empty cell on both sides, so that it does not touch the text.
    fn draw(r: *Row, th: *const theme.Theme, color: bool, width: usize) !screen.Lay {
        const a = r.ar.?.allocator();
        const tones = color and th.user.n > 0;
        const ground = if (tones) th.user.seq() else "";
        const on = if (tones) th.lit.seq() else theme.invert;
        const off = theme.reset;
        var o: std.ArrayList(u8) = .empty;
        if (r.told) {
            var cut: [400]u8 = undefined;
            const s = @import("../screen/wrap.zig").truncate(&cut, r.of.info, width -| 6);
            r.w = text.width(s) + 6;
            try o.print(a, " {s}  {f}  {s} ", .{ if (tones) ground else on, text.safe(s), off });
        } else {
            var b: [3]Word = undefined;
            const all = r.words(&b);
            r.w = 3 + all.len * (word_w + 1);
            try o.print(a, " {s} ", .{ground});
            for (all, 0..) |x, i| try o.print(a, "{s} {s} {s}{s} ", .{ if (i == r.sel) on else "", @tagName(x), if (i == r.sel) off else "", ground });
            try o.print(a, "{s} ", .{off});
        }
        r.x = @min(r.x, width -| r.w);
        return .{ .y = r.y, .x = r.x, .w = r.w, .s = o.items };
    }
};

// ---- what loop.zig calls; `b` is its Composer, whose lock is held ----

/// The row anew, or gone.
fn show(b: anytype) void {
    const s = b.row.on orelse return;
    s.lay = b.row.draw(b.dock.th, b.dock.color, s.width) catch null;
    b.dock.marked();
}

pub fn shut(b: anytype) void {
    if (b.row.on) |s| s.lay = null;
    if (b.row.ar) |*x| x.deinit() else return;
    b.row = .{};
    b.dock.marked();
}

/// For the mouse. True: that was for the row.
pub fn mouse(b: anytype, m: keys.Mouse) !bool {
    const r = &b.row;
    switch (m.what) {
        .menu => try open(b, m.y, m.x),
        .press => {
            covered(b);
            if (!r.there()) return false;
            b.from = null; // (it marks nothing)
            if (r.at(m.y, m.x)) |i| {
                r.sel = i;
                try take(b);
            } else shut(b);
        },
        .up, .down => {
            shut(b);
            return false;
        },
        else => return false,
    }
    return true;
}

/// The mouse went there: the word under it is chosen. True: another one than before.
pub fn hover(b: anytype, y: usize, x: usize) bool {
    const i = b.row.at(y, x) orelse return false;
    if (i == b.row.sel) return false;
    b.row.sel = i;
    show(b);
    return true;
}

/// The part below has grown over it: a row that nobody sees takes no key and no click.
pub fn covered(b: anytype) void {
    if (b.row.there() and b.row.y >= b.dock.rows -| b.dock.h) shut(b);
}

/// True: the key was for the row. Any other one closes it and goes where it always goes.
pub fn key(b: anytype, k: keys.Key) !bool {
    const r = &b.row;
    covered(b);
    if (!r.there()) return false;
    var wb: [3]Word = undefined;
    const n = r.words(&wb).len;
    if (!r.told) switch (k) {
        .left, .back_tab => {
            r.sel = (r.sel + n - 1) % n;
            show(b);
            return true;
        },
        .right, .tab => {
            r.sel = (r.sel + 1) % n;
            show(b);
            return true;
        },
        .enter => {
            try take(b);
            return true;
        },
        else => {},
    };
    shut(b);
    return k == .escape or k == .enter or k == .look;
}

/// Ctrl+X: the same for the last thing in the window that has something to copy.
pub fn byKey(b: anytype) !void {
    if (b.dock.front() == null) return b.say("/copy copies the last answer"); // (the text is the terminal's)
    const h = b.dock.rows - b.dock.h;
    var y = h;
    while (y > 0) {
        y -= 1;
        try open(b, y, 2);
        if (b.row.there()) return;
    }
    b.say("Nothing to copy yet");
}

fn open(b: anytype, y: usize, x: usize) !void {
    shut(b);
    const d = &b.dock;
    const s = d.front() orelse return;
    const h = d.rows -| d.h;
    if (y >= h or b.asking() or d.inJump(y, x)) return;
    const i = s.at + @as(isize, @intCast(y));
    if (i < 0 or i >= s.rows.items.len) return;
    var spot: Spot = .{ .row = @intCast(i), .col = x };
    if (y == 0) if (s.asked()) |r| {
        spot.row = r; // (the message that stands on the first row)
    };
    var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
    errdefer ar.deinit();
    const t = (try what(b, ar.allocator(), spot)) orelse return ar.deinit();
    b.row = .{ .ar = ar, .on = s, .of = t, .spot = spot, .x = x, .y = if (y + 1 < h) y + 1 else y -| 1 };
    show(b);
}

fn take(b: anytype) !void {
    const r = &b.row;
    var wb: [3]Word = undefined;
    switch (r.words(&wb)[r.sel]) {
        .Info => {
            r.told = true;
            show(b);
        },
        .Copy => {
            var ar = r.ar.?; // (it lives until the end of this)
            const t = r.of;
            r.ar = .init(b.c.gpa);
            shut(b);
            defer ar.deinit();
            var w: std.Io.Writer.Allocating = .init(ar.allocator());
            {
                b.dock.unlock();
                defer b.dock.lock();
                try clip.copy(ar.allocator(), b.c.io, &w.writer, t.copy);
            }
            b.dock.raw(w.written());
            b.say(t.said);
        },
        .Open => {
            const t = r.of;
            const spot = r.spot;
            shut(b);
            if (t.open == .step) try b.unfold(t.id) else if (!try b.link(spot)) _ = try b.file(spot);
        },
    }
}

// ---- what is under the mouse ----

fn what(b: anytype, a: Allocator, spot: Spot) !?Target {
    const s = b.dock.front().?;
    if (s.marked(spot.row)) |m| if (spot.col >= m[0] and spot.col < m[1]) return .{ .copy = try s.taken(a), .said = "Copied what is marked" };
    s.mark = null;
    if (try s.linkAt(a, spot)) |url| return .{ .copy = try a.dupe(u8, url), .said = "Copied the address", .open = .spot };
    if (try file(b, a, spot)) |t| return t;
    const from = if (b.pane()) |p| &p.disp else &b.c.disp;
    const id = s.stepAt(spot).id;
    if (id > 0) {
        const line = try plain(s, a, spot.row, spot.row + 1);
        // (the chat's thread holds that lock while it writes here)
        b.dock.unlock();
        defer b.dock.lock();
        return try step(from, a, id, line);
    }
    const k = around(s, spot.row) orelse return null;
    const shown = try plain(s, a, k.from, k.to);
    if (shown.len == 0) return null;
    // so many that begin the same way stand below: it is not their text
    var later: usize = 0;
    var i = k.to;
    while (i < s.rows.items.len) : (i += 1) if (begins(s, i) == @as(Begins, if (k.mine) .mine else .words)) {
        const x = around(s, i) orelse continue;
        if (texts.same(try plain(s, a, x.from, @min(x.to, x.from + 12)), shown)) later += 1; // (its beginning is enough)
        i = x.to - 1;
    };
    const c = codeAt(s, spot.row, k.from, k.to);
    const lines = if (c) |x| try plain(s, a, x.from, x.to) else "";
    var whole: []const u8 = shown;
    var info: []const u8 = "";
    var known = false;
    {
        b.dock.unlock();
        defer b.dock.lock();
        from.lock.lockUncancelable(b.c.io);
        defer from.lock.unlock(b.c.io);
        if (from.texts.find(shown, k.mine, later)) |x| {
            var f: [300]u8 = undefined;
            known = true;
            whole = try a.dupe(u8, x.text);
            info = try a.dupe(u8, x.facts(&f, std.Io.Clock.real.now(b.c.io).toMilliseconds()));
        }
    }
    if (k.mine) return .{ .copy = whole, .said = "Copied your message", .info = info };
    if (c) |x| {
        const all = try clip.codeBlocks(a, whole);
        return .{ .copy = if (x.of == all.len) all[x.nth].text else lines, .said = "Copied the code", .info = info };
    }
    return .{ .copy = whole, .said = if (known) "Copied the answer" else "Copied the text", .info = info };
}

fn file(b: anytype, a: Allocator, spot: Spot) !?Target {
    const k = b.c.coder orelse return null;
    const u = (try b.dock.front().?.under(a, spot)) orelse return null;
    const where: @import("../permissions/places.zig").Places = .{ .io = b.c.io, .root = k.project.root, .home = k.home };
    b.dock.unlock(); // (a slow drive does not hold the box)
    defer b.dock.lock();
    const f = try opens.named(a, &where, u.line, u.at) orelse return null;
    var info: []const u8 = "";
    if (std.Io.Dir.cwd().statFile(b.c.io, f.path, .{})) |st| {
        var d: [24]u8 = undefined;
        const now = std.Io.Clock.real.now(b.c.io).toMilliseconds();
        const day = texts.day(&d, st.mtime.toMilliseconds(), now);
        info = if (st.kind == .directory) try std.fmt.allocPrint(a, "a folder" ++ text.sep ++ "changed {s}", .{day}) else try std.fmt.allocPrint(a, "{s}" ++ text.sep ++ "changed {s}", .{ try size(a, st.size), day });
    } else |_| {}
    return .{ .copy = if (f.line > 0) try std.fmt.allocPrint(a, "{s}:{d}", .{ f.path, f.line }) else f.path, .said = "Copied the path", .info = info, .open = .spot };
}

fn size(a: Allocator, n: u64) ![]const u8 {
    const x: f64 = @floatFromInt(n);
    return if (n < 1000) std.fmt.allocPrint(a, "{d} bytes", .{n}) else if (n < 1_000_000) std.fmt.allocPrint(a, "{d:.1} KB", .{x / 1e3}) else std.fmt.allocPrint(a, "{d:.1} MB", .{x / 1e6});
}

/// A line of work: its command or commands, else the files, else what the line says.
fn step(d: anytype, a: Allocator, id: u32, line: []const u8) !Target {
    d.lock.lockUncancelable(d.io);
    defer d.lock.unlock(d.io);
    var cmds: std.ArrayList([]const u8) = .empty;
    var paths: std.ArrayList([]const u8) = .empty;
    var how: []const u8 = "";
    var out: []const u8 = "";
    var ms: i64 = 0;
    var n: usize = 0;
    for (d.steps.items) |*x| if (x.id == id or (x.group == id and x.group > 0)) {
        n += 1;
        ms += x.ms;
        out = std.mem.trim(u8, x.out, "\n");
        how = if (x.ok) "done" else "failed";
        const end = if (std.mem.lastIndexOfScalar(u8, out, '\n')) |i| i + 1 else 0; // "[exit 0]"
        if (std.mem.startsWith(u8, out[end..], "[exit ") and out[out.len - 1] == ']') {
            how = out[end + 1 .. out.len - 1];
            out = std.mem.trim(u8, out[0..end], "\n");
        }
        if (x.how.len > 0) how = x.how;
        const v = (try @TypeOf(d.*).Called.of(a, x.call)).arguments;
        if (v != .object) continue;
        if (v.object.get("command")) |c| if (c == .string) try cmds.append(a, try a.dupe(u8, c.string));
        if (v.object.get("path")) |p| if (p == .string) try paths.append(a, try a.dupe(u8, p.string));
        if (v.object.get("paths")) |p| if (p == .array) for (p.array.items) |y| if (y == .string) try paths.append(a, try a.dupe(u8, y.string));
    };
    var t: Target = .{ .open = .step, .id = id };
    const all = if (cmds.items.len > 0) cmds.items else paths.items;
    const kind = if (cmds.items.len > 0) "command" else "path";
    if (all.len > 0) {
        t.copy = try std.mem.join(a, "\n", all);
        t.said = if (all.len == 1) try std.fmt.allocPrint(a, "Copied the {s}", .{kind}) else try std.fmt.allocPrint(a, "Copied {d} {s}s", .{ all.len, kind });
    } else {
        t.copy = line;
        t.said = "Copied the line";
    }
    var tb: [24]u8 = undefined;
    const took = @import("../who_answers/remote_info.zig").took(&tb, ms);
    const lines = if (out.len == 0) 0 else std.mem.count(u8, out, "\n") + 1;
    if (n > 1) t.info = try std.fmt.allocPrint(a, "{d} steps" ++ text.sep ++ "{s}", .{ n, took }) else if (cmds.items.len == 1) t.info = try std.fmt.allocPrint(a, "{s}" ++ text.sep ++ "{s}" ++ text.sep ++ "{d} line{s}", .{ how, took, lines, if (lines == 1) "" else "s" }) else if (ms >= 100) t.info = try std.fmt.allocPrint(a, "{s}" ++ text.sep ++ "{s}", .{ how, took });
    return t;
}

const Begins = enum { mine, words, no };

/// What begins in this row: a message of the user's, words of the model's, or nothing.
fn begins(s: *const Screen, i: usize) Begins {
    const r = s.rows.items[i];
    if (r.from != r.line) return .no;
    const t = s.b.items[r.from..r.to];
    var k: usize = 0;
    while (k < t.len and t[k] == 0x1b) k += screen.seq(t[k..]);
    if (std.mem.startsWith(u8, t[k..], theme.pick ++ "\x1b")) return .mine;
    return if (std.mem.startsWith(u8, t[k..], theme.dot) and s.stepAt(.{ .row = i, .col = 0 }).id == 0) .words else .no;
}

/// The rows of the message or the answer that row `i` is in.
fn around(s: *const Screen, i: usize) ?struct { from: usize, to: usize, mine: bool } {
    if (blank(s, i)) return null;
    var from = i;
    while (begins(s, from) == .no) : (from -= 1) if (from == 0 or s.stepAt(.{ .row = from, .col = 0 }).id > 0) return null;
    var to = from + 1;
    while (to < s.rows.items.len and begins(s, to) == .no and s.stepAt(.{ .row = to, .col = 0 }).id == 0) to += 1;
    while (blank(s, to - 1)) to -= 1;
    if (to - from > 1 and grey(s, to - 1)) { // (how long it took is none of its words)
        to -= 1;
        while (blank(s, to - 1)) to -= 1;
    }
    return if (i < to) .{ .from = from, .to = to, .mine = begins(s, from) == .mine } else null;
}

fn blank(s: *const Screen, i: usize) bool {
    const t = s.b.items[s.rows.items[i].from..s.rows.items[i].to];
    var k: usize = 0;
    while (k < t.len) {
        if (t[k] == 0x1b) k += screen.seq(t[k..]) else if (t[k] == ' ') k += 1 else return false;
    }
    return true;
}

/// The line behind an answer (`finished` in display.zig): margin, then grey, with an empty row before.
fn grey(s: *const Screen, i: usize) bool {
    const r = s.rows.items[i];
    const t = s.b.items[r.line..r.to];
    const k = if (t.len > 0 and t[0] == 0x1b) screen.seq(t) else 0;
    if (i == 0 or !blank(s, i - 1)) return false;
    inline for (.{ "took ", "stopped", "cut: ", "thinking cut short" }) |x| if (std.mem.startsWith(u8, t[k..], "  " ++ theme.dim ++ x)) return true;
    return false;
}

/// The rows as they are read, without margins.
fn plain(s: *Screen, a: Allocator, from: usize, to: usize) ![]const u8 {
    const was = s.mark;
    defer s.mark = was;
    s.mark = .{ .{ .row = from, .col = 0 }, .{ .row = to - 1, .col = s.width } };
    const t = try s.taken(a);
    return std.mem.trim(u8, if (std.mem.startsWith(u8, t, theme.dot)) t[theme.dot.len..] else t, " \n");
}

/// The block of code that row `i` is in, the how many-th of the rows' it is, and how many there are.
fn codeAt(s: *const Screen, i: usize, from: usize, to: usize) ?struct { from: usize, to: usize, nth: usize, of: usize } {
    var n: usize = 0;
    var got: ?[3]usize = null;
    var k = from;
    while (k < to) {
        if (!code(s, k)) {
            k += 1;
            continue;
        }
        const a = k;
        while (k < to and code(s, k)) k += 1;
        if (i >= a and i < k) got = .{ a, k, n };
        n += 1;
    }
    const g = got orelse return null;
    return .{ .from = g[0], .to = g[1], .nth = g[2], .of = n };
}

/// Code stands two columns in and is cut anywhere (render.zig); a table is drawn from a source of its own.
fn code(s: *const Screen, i: usize) bool {
    const r = s.rows.items[i];
    const f = screen.Flow.of(s.b.items[r.line..r.to]);
    if (!f.cut or f.own < 4) return false;
    for (s.blocks.items) |x| if (x.src.len > 0 and x.id == 0 and r.line >= x.at and r.line < x.to) return false;
    return true;
}
