//! What failed, out of the long output of a command that failed (docs/29): every different
//! error once, with its place and the code there, how often it came and where else, and the
//! failed tests with what they expected. `find` reads the usual form (`file:line: error: text`)
//! and its relatives, and has a rule of its own only for a tool that writes another way
//! (errors_tools.zig). `shorten` leaves out the rest and says so. Its lines stay the tool's own,
//! in the tool's order: there is nothing new to learn to read it.
const std = @import("std");
const tools = @import("errors_tools.zig");
const beneath = @import("../files/beneath.zig");
const Allocator = std.mem.Allocator;
const Lines = []const []const u8;

pub const lead = "[Shortened to what failed: "; // how a shortened output begins

const short = 1500; // bytes: an output up to this stays as it is
const max_shown = 24; // different errors with their text; of more only the places
const max_text = 9 << 10; // bytes of them
const max_lines = 14; // of one error,
const max_test = 20; // and of one failed test
const wide = 300; // bytes of one line: a compiler's command line has thousands
const rest_max = 8 << 10; // bytes of lines that belong to no error: up to here they all stay
const first_n = 6; // (but for those of what went well), else so many of the output's start,
const last_n = 12; // and of its end, which always stays

pub const Kind = enum { err, warn, note, fail }; // fail: a test

pub const Block = struct {
    kind: Kind,
    at: usize, // its first line
    head: usize, // the line that names it
    end: usize, // behind its last
    msg: []const u8, // the same in another place: the same error
    file: []const u8 = "",
    line: u32 = 0,
    own: bool = true, // in the project, not in a header of the system or a library
    say: []const u8 = "", // stands for the head line
    from: ?usize = null, // of one that is not `own`: the line that leads to it from the project
    again: usize = 0, // the very same, once more
    also: std.ArrayList([]const u8) = .empty, // where the like of it stands
    after: usize = 0, // of a missing file: names in the same file that nobody knows now
    hide: bool = false, // folded into another
    settled: bool = false, // there is no more to its place than `file` says

    /// What makes it the same error when lines above it came or went.
    pub fn key(b: *const Block, a: Allocator) ![]const u8 {
        return std.fmt.allocPrint(a, "{s}\x00{s}", .{ b.file, b.msg });
    }

    pub fn place(b: *const Block, a: Allocator) ![]const u8 {
        if (b.file.len == 0) return "";
        return if (b.line == 0) b.file else std.fmt.allocPrint(a, "{s}:{d}", .{ b.file, b.line });
    }
};

/// The errors and failed tests of `text`, in its order, those that repeat another hidden.
pub fn find(a: Allocator, text: []const u8, root: []const u8) !struct { lines: Lines, all: []Block } {
    var l: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n "), '\n');
    while (it.next()) |x| try l.append(a, std.mem.trimEnd(u8, x, " \t\r"));
    const lines = l.items;
    var all: std.ArrayList(Block) = .empty;
    var i: usize = 0;
    while (i < lines.len) {
        var b = try tools.at(a, lines, i, all.items) orelse {
            i += 1;
            continue;
        };
        // (one that is told from its end takes in what stood before it)
        while (all.items.len > 0 and all.items[all.items.len - 1].at >= b.at) _ = all.pop();
        i = @max(b.end, i + 1);
        if (b.kind == .note) continue;
        b.file = try inProject(a, b.file, root);
        b.own = b.file.len == 0 or isOwn(b.file);
        if ((!b.own or b.file.len == 0) and !b.settled) for (lines[b.at..b.end], b.at..) |x, n| {
            const p = tools.placeIn(x) orelse continue;
            const f = try inProject(a, p.file, root);
            if (!isOwn(f)) continue;
            if (b.file.len > 0) b.from = n else {
                b.file = f;
                b.line = p.line;
            }
            break;
        };
        if (!b.own and b.from == null) {
            // gcc names the way there first
            var n = b.at;
            const stop = if (all.items.len > 0) all.items[all.items.len - 1].end else 0;
            while (n > stop and n + 30 > b.at) {
                n -= 1;
                const p = tools.placeIn(lines[n]) orelse continue;
                if (!isOwn(try inProject(a, p.file, root))) continue;
                b.from = n;
                break;
            }
        }
        try all.append(a, b);
    }
    try fold(a, all.items);
    return .{ .lines = lines, .all = all.items };
}

/// Hides what repeats another. In the project each of three alike is shown, for its code; in a
/// system's header one, whatever name it is about.
fn fold(a: Allocator, all: []Block) !void {
    const Seen = struct { shown: usize = 0, last: usize = 0 };
    var seen: std.StringHashMapUnmanaged(Seen) = .empty;
    var missing: std.StringHashMapUnmanaged(usize) = .empty; // the file, its error
    for (all, 0..) |*b, i| {
        if (b.kind == .err and b.own and b.file.len > 0 and tools.isMissing(b.msg)) {
            const g = try missing.getOrPut(a, b.file);
            if (!g.found_existing) g.value_ptr.* = i;
        } else if (b.kind == .err) if (missing.get(b.file)) |m| if (tools.isUnknown(b.msg)) {
            all[m].after += 1;
            b.hide = true;
            continue;
        };
        if (b.kind == .fail) {
            const g = try seen.getOrPut(a, try std.fmt.allocPrint(a, "test {s}", .{b.msg}));
            if (!g.found_existing) {
                g.value_ptr.* = .{ .last = i };
            } else { // named in a list and told of elsewhere: the longer one
                const o = &all[g.value_ptr.last];
                if (b.end - b.at > o.end - o.at) {
                    o.hide = true;
                    g.value_ptr.last = i;
                } else b.hide = true;
            }
            continue;
        }
        const k = if (b.own) b.msg else try plain(a, b.msg);
        const same = try seen.getOrPut(a, try std.fmt.allocPrint(a, "{t} {s} {s}:{d}", .{ b.kind, k, if (b.own) b.file else "", if (b.own) b.line else 0 }));
        if (same.found_existing) {
            all[same.value_ptr.last].again += 1;
            b.hide = true;
            continue;
        }
        same.value_ptr.* = .{ .last = i };
        if (!b.own) continue;
        // alike: the same words in another place, or in the same file about another name
        for ([_][]const u8{
            try std.fmt.allocPrint(a, "{t} {s}", .{ b.kind, k }),
            try std.fmt.allocPrint(a, "{t} {s} in {s}", .{ b.kind, try plain(a, k), b.file }),
        }, [_]usize{ 3, 5 }) |x, most| {
            const g = try seen.getOrPut(a, x);
            if (!g.found_existing) g.value_ptr.* = .{};
            if (g.value_ptr.shown < most) {
                g.value_ptr.shown += 1;
                g.value_ptr.last = i;
                continue;
            }
            const name = if (most == 5) quoted(b.msg) else "";
            try all[g.value_ptr.last].also.append(a, try std.fmt.allocPrint(a, "{s}{s}{s}", .{ try b.place(a), if (name.len > 0) " " else "", name }));
            b.hide = true;
            break;
        }
    }
}

/// Without the names in quotes and without numbers.
fn plain(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = s;
    while (rest.len > 0) {
        const q = quoted(rest);
        const n = if (q.len > 0) @intFromPtr(q.ptr) - @intFromPtr(rest.ptr) else rest.len;
        for (rest[0..n]) |c| if (!std.ascii.isDigit(c)) try out.append(a, c);
        if (q.len > 0) try out.append(a, '\'');
        rest = rest[n + q.len ..];
    }
    return out.items;
}

/// The first name in quotes, with them; "" when there is none.
fn quoted(s: []const u8) []const u8 {
    var best: []const u8 = "";
    for ([_][2][]const u8{ .{ "‘", "’" }, .{ "`", "`" }, .{ "`", "'" }, .{ "'", "'" }, .{ "\"", "\"" } }) |q| {
        const i = std.mem.indexOf(u8, s, q[0]) orelse continue;
        const j = std.mem.indexOfPos(u8, s, i + q[0].len, q[1]) orelse continue;
        if (best.len == 0 or i < @intFromPtr(best.ptr) - @intFromPtr(s.ptr)) best = s[i .. j + q[1].len];
    }
    return best;
}

/// The path as the model writes it: from the project's folder.
fn inProject(a: Allocator, f: []const u8, root: []const u8) ![]const u8 {
    var p = f;
    if (root.len > 1 and p.len > root.len + 1 and std.mem.startsWith(u8, p, root) and std.fs.path.isSep(p[root.len])) p = p[root.len + 1 ..];
    if (std.mem.startsWith(u8, p, "res://")) p = p[6..];
    while (std.mem.startsWith(u8, p, "./")) p = p[2..];
    return if (p.ptr == f.ptr) f else a.dupe(u8, p);
}

fn isOwn(f: []const u8) bool {
    return f.len > 0 and !tools.isForeign(f);
}

pub const Options = struct {
    root: []const u8, // the project's folder: its paths are shown from here, its code from its files
    saved: []const u8, // where all of the output is
    failed: bool = true, // false: it says it went well: only a log that is mostly errors is shortened
    io: ?std.Io = null, // to read the code at an error whose tool does not print it
};

/// `text` shortened to what failed; null: it is short, there is no error in it that is known
/// here, or not much would go. Whoever calls this keeps the whole and gives its place.
pub fn shorten(a: Allocator, text: []const u8, o: Options) !?[]const u8 {
    if (text.len <= short or o.saved.len == 0) return null;
    const f = try find(a, text, o.root);
    const lines = f.lines;
    if (!o.failed) {
        var n: usize = 0;
        for (f.all) |*b| n += b.end - b.at;
        if (2 * n < lines.len) return null;
    }
    var different: usize = 0;
    var errs: usize = 0;
    var tests: usize = 0;
    var warns: usize = 0;
    for (f.all) |*b| switch (b.kind) {
        .err => {
            errs += 1;
            different += @intFromBool(!b.hide);
        },
        .fail => tests += @intFromBool(!b.hide),
        .warn => warns += 1,
        .note => {},
    };
    if (errs + tests == 0) return null;

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, lead);
    if (tests > 0) try out.print(a, "{d} test{s}{s}", .{ tests, if (tests == 1) "" else "s", if (errs > 0) ", " else "" });
    if (errs > different) try out.print(a, "{d} different error{s}, {d} in all", .{ different, if (different == 1) "" else "s", errs }) else if (errs > 0) try out.print(a, "{d} error{s}", .{ errs, if (errs == 1) "" else "s" });
    if (warns > 0) try out.print(a, "; {d} warning{s} left out", .{ warns, if (warns == 1) "" else "s" });
    try out.print(a, ". All {d} lines: read_file {s}]\n", .{ lines.len, o.saved });

    var dir: ?std.Io.Dir = if (o.io) |io| std.Io.Dir.cwd().openDir(io, o.root, .{}) catch null else null;
    defer if (dir) |*d| d.close(o.io.?);
    var w: Writer = .{ .a = a, .out = &out, .lines = lines, .root = o.root, .dir = dir, .io = o.io };
    var over: std.ArrayList([]const u8) = .empty; // the places of those past the limit
    const tail = lines.len -| last_n; // from here all stand as they came
    // (another command's output may stand before the errors, and was asked for as well)
    var rest: usize = 0;
    {
        var i: usize = 0;
        for (f.all) |*b| {
            while (i < b.at) : (i += 1) rest += weight(lines[i]);
            i = @max(i, b.end);
        }
        while (i < lines.len) : (i += 1) rest += weight(lines[i]);
    }
    const start = out.items.len;
    var shown: usize = 0;
    var n: usize = 0; // the next block
    var i: usize = 0;
    while (i < tail) {
        while (n < f.all.len and f.all[n].at < i) n += 1;
        const b = if (n < f.all.len and f.all[n].at == i) &f.all[n] else {
            if (i < first_n or (rest <= rest_max and weight(lines[i]) > 0)) try w.line(i);
            i += 1;
            continue;
        };
        i = @max(b.end, i + 1);
        if (b.kind == .warn or b.hide) continue;
        if (shown == max_shown or out.items.len - start > max_text) {
            try over.append(a, if (b.kind == .fail) b.msg else try b.place(a));
            continue;
        }
        shown += 1;
        try w.block(b, tail);
    }
    if (over.items.len > 0) try w.places("more, only their places", over.items);
    for (tail..lines.len) |k| {
        try w.line(k);
        for (f.all) |*b| if (b.end == k + 1 and !b.hide and b.kind != .warn) try w.notes(b, true);
    }
    return if (out.items.len * 10 < text.len * 9) out.items else null;
}

fn weight(l: []const u8) usize {
    return if (tools.wentWell(l)) 0 else @min(l.len, wide) + 1;
}

/// Whether a command that went well says at its end that another did not: `...; echo rc=$?`.
pub fn saysFailed(text: []const u8) bool {
    const t = std.mem.trimEnd(u8, text, " \r\n");
    var i = t.len;
    for (0..3) |_| i = std.mem.lastIndexOfScalar(u8, t[0..i], '\n') orelse 0;
    for ([_][]const u8{ "rc", "exit", "status", "code" }) |w| {
        var from = i;
        while (std.ascii.findIgnoreCasePos(t, from, w)) |k| : (from = k + 1) {
            const v = std.mem.trimStart(u8, t[k + w.len ..], " :=");
            if (v.len < t.len - k - w.len and v.len > 0 and v[0] >= '1' and v[0] <= '9') return true;
        }
    }
    return false;
}

/// Some errors of `lines` alone, each once.
pub fn tell(a: Allocator, lines: Lines, some: []Block, root: []const u8, io: std.Io) ![]const u8 {
    for (some) |*b| {
        b.again = 0;
        b.after = 0;
        b.also = .empty;
        b.hide = false;
    }
    try fold(a, some);
    return show(a, lines, some, root, io);
}

/// The errors of a long output that stand between two of its bytes; null: none.
pub fn between(a: Allocator, text: []const u8, from: usize, to: usize, root: []const u8, io: std.Io) !?[]const u8 {
    const f = try find(a, text, root);
    var some: std.ArrayList(Block) = .empty;
    for (f.all) |b| {
        const at = @intFromPtr(f.lines[b.at].ptr) - @intFromPtr(text.ptr);
        if (!b.hide and (b.kind == .err or b.kind == .fail) and at >= from and at < to) try some.append(a, b);
    }
    return if (some.items.len == 0) null else try show(a, f.lines, some.items, root, io);
}

fn show(a: Allocator, lines: Lines, some: []const Block, root: []const u8, io: std.Io) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var dir: ?std.Io.Dir = std.Io.Dir.cwd().openDir(io, root, .{}) catch null;
    defer if (dir) |*d| d.close(io);
    var w: Writer = .{ .a = a, .out = &out, .lines = lines, .root = root, .dir = dir, .io = io, .counts = false };
    var over: std.ArrayList([]const u8) = .empty;
    var n: usize = 0;
    for (some) |*b| {
        if (b.hide) continue;
        n += 1;
        if (n > 10 or out.items.len > 4 << 10) try over.append(a, try b.place(a)) else try w.block(b, lines.len);
    }
    if (over.items.len > 0) try w.places("more, only their places", over.items);
    return std.mem.trimEnd(u8, out.items, "\n");
}

/// Lines go out in order; what is left out between two is counted.
const Writer = struct {
    a: Allocator,
    out: *std.ArrayList(u8),
    lines: Lines,
    root: []const u8,
    dir: ?std.Io.Dir,
    io: ?std.Io,
    done: usize = 0, // up to here lines are out or left out
    counts: bool = true, // say how many

    fn line(w: *Writer, i: usize) !void {
        if (i < w.done) return;
        try w.skip(i);
        try w.put(w.lines[i]);
        w.done = i + 1;
    }

    fn skip(w: *Writer, to: usize) !void {
        var n: usize = 0;
        for (w.lines[w.done..to]) |l| n += @intFromBool(l.len > 0);
        if (n > 2 and w.counts) try w.out.print(w.a, "[... {d} lines ...]\n", .{n}); // (that something is gone the first line says)
        w.done = to;
    }

    /// One line, the project's folder taken off its paths, a very long one cut in its middle.
    fn put(w: *Writer, l_in: []const u8) !void {
        const l = if (w.root.len > 1) try std.mem.replaceOwned(u8, w.a, l_in, try std.mem.concat(w.a, u8, &.{ w.root, "/" }), "") else l_in;
        if (l.len <= wide) return w.out.print(w.a, "{s}\n", .{l});
        var x: []const u8 = l[0 .. wide * 2 / 3];
        while (x.len > 0 and l[x.len] & 0xc0 == 0x80) x.len -= 1;
        var y: []const u8 = l[l.len - wide / 4 ..];
        while (y.len > 0 and y[0] & 0xc0 == 0x80) y = y[1..];
        try w.out.print(w.a, "{s} [... {d} characters ...] {s}\n", .{ x, l.len - x.len - y.len, y });
    }

    /// What says something of an error, up to `tail`: from there every line stands anyway.
    fn block(w: *Writer, b: *const Block, tail: usize) !void {
        if (b.from) |n| if (n < b.at) try w.line(n);
        try w.skip(@max(w.done, b.at));
        const pick = try tools.pick(w.a, w.lines, b, if (b.kind == .fail) max_test else max_lines);
        var code = false;
        for (pick.lines) |i| if (i < tail) {
            try w.put(if (i == b.head and b.say.len > 0) b.say else w.lines[i]);
            code = code or (i != b.head and (tools.isGutter(w.lines[i]) or tools.isCaret(w.lines[i])));
        };
        w.done = @min(b.end, tail);
        if (pick.left > 0) try w.out.print(w.a, "  [... {d} more line{s} of it ...]\n", .{ pick.left, if (pick.left == 1) "" else "s" });
        if (b.end <= tail) try w.notes(b, !code);
    }

    fn notes(w: *Writer, b: *const Block, bare: bool) !void {
        if (bare and b.end - b.at < 3) try w.source(b);
        if (b.again > 0) try w.out.print(w.a, "  [the same {d} more time{s}]\n", .{ b.again, if (b.again == 1) "" else "s" });
        if (b.after > 0) try w.out.print(w.a, "  [{d} more error{s} in this file about names nobody knows: they may go with this one]\n", .{ b.after, if (b.after == 1) "" else "s" });
        if (b.also.items.len > 0) try w.places("more like it", b.also.items);
    }

    fn places(w: *Writer, what: []const u8, l: []const []const u8) !void {
        try w.out.print(w.a, "  [{d} {s}: ", .{ l.len, what });
        const n = @min(l.len, 30);
        for (l[0..n], 0..) |p, i| try w.out.print(w.a, "{s}{s}", .{ if (i == 0) "" else ", ", p[0..@min(p.len, 120)] });
        try w.out.appendSlice(w.a, if (l.len > n) ", ...]\n" else "]\n");
    }

    /// The line it is about and one on each side: go, tsc and mypy name only the place.
    fn source(w: *Writer, b: *const Block) !void {
        const dir = w.dir orelse return;
        const io = w.io.?;
        if (!b.own or b.line == 0 or b.kind != .err) return;
        const f = beneath.openRead(io, dir, b.file) catch return;
        defer f.close(io);
        var buf: [4096]u8 = undefined;
        var r = f.reader(io, &buf);
        const text = r.interface.allocRemaining(w.a, .limited(4 << 20)) catch return;
        if (std.mem.indexOfScalar(u8, text, 0) != null) return;
        var it = std.mem.splitScalar(u8, text, '\n');
        var n: usize = 1;
        while (it.next()) |l| : (n += 1) {
            if (n + 1 < b.line) continue;
            if (n > b.line + 1) break;
            const s = std.mem.trimEnd(u8, l, " \t\r");
            if (s.len > 0) try w.out.print(w.a, "  {d: >5} | {s}\n", .{ n, s[0..@min(s.len, 160)] });
        }
    }
};

test {
    _ = @import("errors_test.zig");
    _ = @import("outcome_test.zig");
}
