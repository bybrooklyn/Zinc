//! Lines named instead of written again (ZINC_MOVE): a block of one file goes behind a line of
//! another or of the same one, and with `move` leaves where it stood. Worked out here, not made.
const std = @import("std");
const edit = @import("edit.zig");
const edits = @import("edits.zig");
const project = @import("project.zig");
const Project = project.Project;
const Result = project.Result;
const Allocator = std.mem.Allocator;

const bom = "\xef\xbb\xbf";
const blank = " \t\r\n";

pub const Ref = struct {
    from: []const u8, // "a.py", or "a.py:40-90"
    old: ?[]const u8 = null, // the block's first lines
    until: ?[]const u8 = null, // its last ones
    after: ?[]const u8 = null, // a line of the destination, or its number; null: the end
    move: bool = false,
    indent: i64 = 0,
};

/// `dst`: the file the lines go to; `src`: the other one they leave, when it is another.
pub const Out = union(enum) { plan: struct { dst: Project.Plan, src: ?Project.Plan = null }, no: Result };

const At = struct { rel: []const u8, at: []const u8, text: ?[]const u8 };
const Span = struct { from: usize, to: usize }; // lines, from 0, `to` not among them

fn say(a: Allocator, comptime fmt: []const u8, args: anytype) !Out {
    const t = try std.fmt.allocPrint(a, fmt, args);
    return .{ .no = .{ .ok = false, .text = t, .summary = t } };
}

pub fn plan(p: *Project, a: Allocator, path: []const u8, r: Ref) !Out {
    var from = std.mem.trim(u8, r.from, blank);
    var range: ?[2]usize = null;
    if (std.mem.lastIndexOfScalar(u8, from, ':')) |i| if (numbers(from[i + 1 ..])) |n| {
        range = n;
        from = from[0..i];
    };
    const s: At = switch (try p.target(a, from)) {
        .at => |t| .{ .rel = t[0], .text = t[1], .at = t[2] },
        .no => |x| return .{ .no = x },
    };
    const d: At = switch (try p.target(a, path)) {
        .at => |t| .{ .rel = t[0], .text = t[1], .at = t[2] },
        .no => |x| return .{ .no = x },
    };
    const source = s.text orelse return say(a, "{s}: there is no such file to take lines from.", .{s.rel});
    for ([_]At{ s, d }) |f| if (f.text) |t| {
        if (std.mem.indexOfScalar(u8, t[0..@min(t.len, 8192)], 0) != null) return say(a, "{s} is not a text file.", .{f.rel});
        if (!p.seen.contains(f.rel) and !p.wasPrinted(t)) return say(a, "{s}: read it first.", .{f.rel});
    };
    const same = std.mem.eql(u8, s.at, d.at);
    const lines = try cut(a, source);

    // the block
    var span: Span = undefined;
    if (r.old) |old| {
        span = switch (try byText(a, s.rel, source, old, r.until)) {
            .span => |x| x,
            .no => |w| return say(a, "{s}", .{w}),
        };
    } else {
        if (r.until != null) return say(a, "until needs old: the block's first lines.", .{});
        const n = range orelse return say(a, "Which lines of {s}? Give old and until, its first and last lines.", .{s.rel});
        if (!fresh(p, s.rel, source)) return say(a, "{s} changed since you read it, so its line numbers are stale: give old and until, the block's first and last lines, or read it again.", .{s.rel});
        if (n[0] == 0 or n[0] > n[1] or n[1] > lines.len) return say(a, "{s} has {d} lines: {d}-{d} is not among them.", .{ s.rel, lines.len, n[0], n[1] });
        span = .{ .from = n[0] - 1, .to = n[1] };
    }
    const count = span.to - span.from;

    // where to
    const dest = d.text orelse "";
    const into = if (same) lines else try cut(a, dest);
    var at = into.len;
    if (r.after) |raw| {
        const word = std.mem.trim(u8, raw, blank);
        if (d.text == null) {
            if (word.len > 0 and !std.mem.eql(u8, word, "0")) return say(a, "{s} is a new file: leave after out.", .{d.rel});
        } else if (std.fmt.parseInt(usize, word, 10)) |n| {
            if (n > 0 and !fresh(p, d.rel, dest)) return say(a, "{s} changed since you read it, so its line numbers are stale: give after as a line's text, or read it again.", .{d.rel});
            if (n > into.len) return say(a, "{s} has {d} lines: there is no line {d}.", .{ d.rel, into.len, n });
            at = n;
        } else |_| if (word.len > 0) switch (try edits.locate(a, dest, raw)) {
            .one => |x| at = @min(into.len, edit.lineOf(dest, x.from + std.mem.trimEnd(u8, dest[x.from..x.to], "\r\n").len)),
            .many => |m| return say(a, "after stands {d} times in {s} (lines {d} and {d}{s}): add lines to it, or give the number.", .{ m.n, d.rel, m.lines[0], m.lines[1], if (m.n > 2) ", ..." else "" }),
            .none, .empty => return say(a, "after was not found in {s}: copy the line exactly.", .{d.rel}),
        };
    }
    if (same and r.move and at > span.from and at < span.to) return say(a, "after is inside the lines {d}-{d} that move.", .{ span.from + 1, span.to });
    if (same and r.move and r.indent == 0 and at >= span.from and at <= span.to) return say(a, "Lines {d}-{d} of {s} stand there already.", .{ span.from + 1, span.to, s.rel });

    // the lines as they arrive
    const eol: []const u8 = if (edit.dos(if (d.text != null) dest else source)) "\r\n" else "\n";
    const block = try a.alloc([]const u8, count);
    const tabs = for (lines[span.from..span.to]) |l| {
        if (std.mem.startsWith(u8, l, "\t")) break true;
    } else false;
    for (block, lines[span.from..span.to], span.from..) |*o, l, i| {
        var body = std.mem.trimEnd(u8, l, "\r\n");
        if (i == 0 and std.mem.startsWith(u8, body, bom)) body = body[bom.len..];
        if (r.indent != 0 and std.mem.trim(u8, body, blank).len > 0) {
            const by: usize = @min(@abs(r.indent), 64);
            if (r.indent > 0) {
                const pad = try a.alloc(u8, by);
                @memset(pad, if (tabs) '\t' else ' ');
                body = try std.mem.concat(a, u8, &.{ pad, body });
            } else {
                const have = body.len - std.mem.trimStart(u8, body, " \t").len;
                if (have < by) return say(a, "indent {d}: line {d} of {s} is indented by only {d}.", .{ r.indent, i + 1, s.rel, have });
                body = body[by..];
            }
        }
        o.* = try std.mem.concat(a, u8, &.{ body, eol });
    }
    if (!same) for ([_]?[]const u8{ source, d.text }) |t| if (t) |x| if (!std.unicode.utf8ValidateSlice(x)) for (block) |l| {
        for (l) |ch| if (ch > 0x7f) return say(a, "{s} or {s} is not UTF-8 text: these lines would mix two encodings.", .{ s.rel, d.rel });
    };

    var out: std.ArrayList([]const u8) = .empty;
    var new_at = at; // where the block starts in the new file
    if (same and r.move) {
        if (at >= span.to) new_at -= count;
        try out.appendSlice(a, lines[0..span.from]);
        try out.appendSlice(a, lines[span.to..]);
    } else try out.appendSlice(a, into);
    // a byte order mark stays first
    const marked = new_at == 0 and std.mem.startsWith(u8, dest, bom);
    if (marked and out.items.len > 0 and std.mem.startsWith(u8, out.items[0], bom)) out.items[0] = out.items[0][bom.len..];
    try out.insertSlice(a, new_at, block);
    if (marked) out.items[0] = try std.mem.concat(a, u8, &.{ bom, out.items[0] });
    const after = try join(a, out.items, eol, d.text == null and ends(source) or ends(dest));
    if (d.text != null and std.mem.eql(u8, after, dest)) return say(a, "{s} already holds this text.", .{d.rel});

    var src: ?Project.Plan = null;
    if (!same and r.move) {
        var left: std.ArrayList([]const u8) = .empty;
        try left.appendSlice(a, lines[0..span.from]);
        try left.appendSlice(a, lines[span.to..]);
        if (span.from == 0 and left.items.len > 0 and std.mem.startsWith(u8, source, bom)) left.items[0] = try std.mem.concat(a, u8, &.{ bom, left.items[0] });
        const rest = try join(a, left.items, if (edit.dos(source)) "\r\n" else "\n", ends(source));
        src = .{ .rel = s.rel, .at = s.at, .before = source, .after = rest, .said = "", .diff = try edit.diff(a, source, rest, 3) };
    }

    var said: std.ArrayList(u8) = .empty;
    try said.print(a, "{s} lines {d}-{d}", .{ if (r.move) "Moved" else "Copied", span.from + 1, span.to });
    if (!same) try said.print(a, " of {s} to {s}{s}, lines {d}-{d} there", .{ s.rel, if (d.text == null) "the new file " else "", d.rel, new_at + 1, new_at + count }) else try said.print(a, " of {s} to lines {d}-{d}", .{ s.rel, new_at + 1, new_at + count });
    if (r.move) {
        const gap = if (same and new_at <= span.from) span.from + count else span.from;
        const total = if (same) out.items.len else lines.len - count;
        if (gap < total) try said.print(a, "; what followed them{s}{s} is at line {d} now.", .{ if (same) "" else " in ", if (same) "" else s.rel, gap + 1 }) else try said.print(a, "; they were the last lines, {s} has {d} now.", .{ s.rel, total });
    } else if (same) {
        const was = if (at <= span.from) span.from + count else span.from;
        try said.print(a, "; the originals start at line {d}.", .{was + 1});
    } else try said.appendSlice(a, ".");
    return .{ .plan = .{ .dst = .{ .rel = d.rel, .at = d.at, .before = d.text, .after = after, .said = said.items, .diff = try edit.diff(a, dest, after, 3) }, .src = src } };
}

/// "40-90" or "40".
fn numbers(s: []const u8) ?[2]usize {
    const i = std.mem.indexOfScalar(u8, s, '-') orelse s.len;
    const x = std.fmt.parseInt(usize, s[0..i], 10) catch return null;
    if (i == s.len) return .{ x, x };
    return .{ x, std.fmt.parseInt(usize, s[i + 1 ..], 10) catch return null };
}

fn fresh(p: *const Project, rel: []const u8, text: []const u8) bool {
    const s = p.seen.get(rel) orelse return false;
    return s.numbers == project.hash(text);
}

fn byText(a: Allocator, rel: []const u8, text: []const u8, old: []const u8, until: ?[]const u8) !union(enum) { span: Span, no: []const u8 } {
    const first = switch (try edits.locate(a, text, old)) {
        .one => |x| x,
        .many => |m| return .{ .no = try std.fmt.allocPrint(a, "old stands {d} times in {s} (lines {d} and {d}{s}): add lines to it so that it stands once.", .{ m.n, rel, m.lines[0], m.lines[1], if (m.n > 2) ", ..." else "" }) },
        .none, .empty => return .{ .no = try std.fmt.allocPrint(a, "old was not found in {s}: copy the block's first lines exactly.", .{rel}) },
    };
    var end = first.to;
    if (until) |u| {
        if (std.mem.trim(u8, u, blank).len < edits.until_min) return .{ .no = "until is too short to say where the block ends: give its last line or two." };
        end = switch (try edits.locate(a, text[first.to..], u)) {
            .one => |x| first.to + x.to,
            .many => |m| return .{ .no = try std.fmt.allocPrint(a, "until stands {d} times after old in {s}: add lines to it so that it stands once.", .{ m.n, rel }) },
            .none, .empty => return .{ .no = try std.fmt.allocPrint(a, "until was not found after old in {s}: copy the block's last lines exactly.", .{rel}) },
        };
    }
    // whole lines only
    const head = if (std.mem.lastIndexOfScalar(u8, text[0..first.from], '\n')) |i| i + 1 else 0;
    var lead = text[head..first.from];
    if (std.mem.startsWith(u8, lead, bom)) lead = lead[bom.len..];
    const stop = if (end > 0 and text[end - 1] == '\n') end else std.mem.indexOfScalarPos(u8, text, end, '\n') orelse text.len;
    if (std.mem.trim(u8, lead, blank).len > 0 or std.mem.trim(u8, text[end..@max(end, stop)], blank).len > 0)
        return .{ .no = "old and until name whole lines: give them from the line's start to its end." };
    const last = std.mem.trimEnd(u8, text[0..end], "\r\n").len;
    return .{ .span = .{ .from = edit.lineOf(text, first.from) - 1, .to = edit.lineOf(text, last) } };
}

/// The lines, each with its end.
fn cut(a: Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const e = if (std.mem.indexOfScalarPos(u8, text, i, '\n')) |n| n + 1 else text.len;
        try out.append(a, text[i..e]);
        i = e;
    }
    return out.items;
}

fn ends(text: []const u8) bool {
    return text.len == 0 or text[text.len - 1] == '\n';
}

/// One line end at every seam, and at the end only as `last` says.
fn join(a: Allocator, lines: []const []const u8, eol: []const u8, last: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (lines, 1..) |l, i| {
        try out.appendSlice(a, l);
        if (i < lines.len and !std.mem.endsWith(u8, l, "\n")) try out.appendSlice(a, eol);
    }
    if (lines.len > 0) {
        if (last and !std.mem.endsWith(u8, out.items, "\n")) try out.appendSlice(a, eol);
        if (!last and std.mem.endsWith(u8, out.items, "\n")) out.items.len -= if (std.mem.endsWith(u8, out.items, "\r\n")) 2 else 1;
    }
    return out.items;
}
