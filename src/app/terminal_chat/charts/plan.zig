//! What stands in an order in time: "gantt" as bars over the days, "timeline" as a list with its dates,
//! and "mindmap" as a tree.
const std = @import("std");
const text = @import("../screen/text.zig");
const theme = @import("../screen/theme.zig");
const canvas = @import("canvas.zig");
const graph = @import("graph.zig");
const Canvas = canvas.Canvas;
const Allocator = std.mem.Allocator;

const most = 200; // rows

// ---- gantt ----

const Task = struct { name: []const u8, id: []const u8 = "", from: i64 = 0, to: i64 = 0, point: bool = false, days: bool = false, done: bool = false, section: usize = 0 };

/// Minutes. Null: something in it is not known, and then nothing is guessed.
pub fn gantt(a: Allocator, src: []const u8, wide: usize, th: *const theme.Theme) !?[]const []const u8 {
    const say: graph.Reader = .{ .a = a, .s = "" };
    var title: []const u8 = "";
    var sections: std.ArrayList([]const u8) = .empty;
    try sections.append(a, "");
    var tasks: std.ArrayList(Task) = .empty;
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t\r;");
        if (l.len == 0 or std.mem.startsWith(u8, l, "%%")) continue;
        const w = l[0 .. std.mem.indexOfAny(u8, l, " \t") orelse l.len];
        const rest = std.mem.trim(u8, l[w.len..], " \t");
        if (eql(w, "title")) {
            title = try say.words(rest);
            continue;
        }
        if (eql(w, "section")) {
            try sections.append(a, try say.words(rest));
            continue;
        }
        const colon = std.mem.indexOfScalar(u8, l, ':') orelse continue;
        if (eql(w, "dateFormat") or eql(w, "axisFormat") or eql(w, "tickInterval") or eql(w, "excludes") or eql(w, "todayMarker") or eql(w, "weekday")) continue;
        if (tasks.items.len == most) return error.TooLarge;
        var t: Task = .{ .name = try say.words(l[0..colon]), .section = sections.items.len - 1 };
        var from: ?i64 = null;
        var to: ?i64 = null;
        var it = std.mem.splitScalar(u8, l[colon + 1 ..], ',');
        while (it.next()) |x_| {
            const x = std.mem.trim(u8, x_, " \t");
            if (eql(x, "done")) t.done = true else if (eql(x, "active") or eql(x, "crit") or x.len == 0) continue else if (eql(x, "milestone")) t.point = true else if (std.mem.startsWith(u8, x, "after ")) {
                var ids = std.mem.tokenizeScalar(u8, x[6..], ' ');
                while (ids.next()) |id| for (tasks.items) |o| if (eql(o.id, id)) {
                    from = @max(from orelse o.to, o.to);
                };
                if (from == null) return null;
            } else if (date(x)) |d| {
                if (from == null) from = d else to = d;
            } else if (long(x)) |n| {
                t.days = @mod(n, 1440) == 0; // it ends with a day, not on the next one
                to = (from orelse if (tasks.items.len > 0) tasks.items[tasks.items.len - 1].to else return null) +| n;
            } else t.id = x;
        }
        t.from = from orelse if (tasks.items.len > 0) tasks.items[tasks.items.len - 1].to else return null;
        t.to = to orelse if (t.point) t.from else return null;
        if (t.to < t.from) return null;
        try tasks.append(a, t);
    }
    if (tasks.items.len == 0) return null;
    var first: i64 = std.math.maxInt(i64);
    var last: i64 = std.math.minInt(i64);
    var left: usize = 0;
    for (tasks.items) |t| {
        first = @min(first, t.from);
        last = @max(last, t.to);
        left = @max(left, text.width(t.name) + if (t.section > 0) @as(usize, 2) else 0);
    }
    if (last <= first or last - first > 1440 * 366 * 200) return null;
    left = @min(left, @max(10, wide * 2 / 5));
    const days = @mod(first, 1440) == 0 and last - first >= 1440 * 2;
    const right: usize = if (days) 17 else 13; // "12 Dec to 14 Dec"
    if (left + right + 16 > wide) return null;
    const room: usize = @min(wide - left - right - 4, 72);
    var k = Canvas.init(a, wide, tasks.items.len + sections.items.len * 2) catch return null;
    var y: usize = 0;
    var in: usize = 0;
    const scale = @as(f64, @floatFromInt(room)) / @as(f64, @floatFromInt(last - first));
    for (tasks.items) |t| {
        if (t.section != in) {
            if (in > 0) y += 1;
            in = t.section;
            k.put(0, y, sections.items[in], .words);
            y += 1;
        }
        const set: usize = if (in > 0) 2 else 0;
        k.put(set, y, (try canvas.wrap(a, t.name, left - set))[0], if (in > 0) .quiet else .words);
        const x: usize = @intFromFloat(@as(f64, @floatFromInt(t.from - first)) * scale);
        const e: usize = @intFromFloat(@round(@as(f64, @floatFromInt(t.to - first)) * scale));
        const at = left + 2;
        if (t.point) k.put(at + @min(x, room - 1), y, "◆", .mark) else for (@min(x, room - 1)..@max(@min(e, room), @min(x, room - 1) + 1)) |c| k.put(at + c, y, "━", if (t.done) .line else .mark);
        const said = if (t.point or t.to - t.from <= 1440 and days) try day(a, t.from, days) else try std.fmt.allocPrint(a, "{s} to {s}", .{ try day(a, t.from, days), try day(a, if (t.days and days) t.to - 1440 else t.to, days) });
        k.put(at + room + 2, y, said, .quiet);
        y += 1;
    }
    return try canvas.titled(a, title, "", wide, try k.rows(th));
}

/// "2025-12-31" or "2025-12-31 14:30", or a time alone, in minutes.
fn date(s: []const u8) ?i64 {
    if (s.len >= 10 and s[4] == '-' and s[7] == '-') {
        const y = std.fmt.parseInt(i64, s[0..4], 10) catch return null;
        const m = std.fmt.parseInt(i64, s[5..7], 10) catch return null;
        const d = std.fmt.parseInt(i64, s[8..10], 10) catch return null;
        if (m < 1 or m > 12 or d < 1 or d > 31 or y < 0) return null;
        const rest = std.mem.trim(u8, s[10..], " T");
        return daysOf(y, m, d) * 1440 + if (rest.len > 0) clock(rest) orelse return null else 0;
    }
    return clock(s);
}

fn clock(s: []const u8) ?i64 {
    if (s.len < 4 or s.len > 8) return null;
    const c = std.mem.indexOfScalar(u8, s, ':') orelse return null;
    const h = std.fmt.parseInt(i64, s[0..c], 10) catch return null;
    const m = std.fmt.parseInt(i64, s[c + 1 .. @min(c + 3, s.len)], 10) catch return null;
    return if (h < 0 or h > 24 or m < 0 or m > 59) null else h * 60 + m;
}

/// "3d", "2w", "4h", "30m", "1.5d"
fn long(s: []const u8) ?i64 {
    const n = std.mem.indexOfNone(u8, s, "0123456789.") orelse return null;
    const x = std.fmt.parseFloat(f64, s[0..n]) catch return null;
    const unit: f64 = for ([_]struct { []const u8, f64 }{ .{ "d", 1440 }, .{ "w", 10080 }, .{ "h", 60 }, .{ "m", 1 }, .{ "M", 43200 }, .{ "y", 525600 } }) |u| {
        if (eql(s[n..], u[0])) break u[1];
    } else return null;
    return if (x > 100_000) null else @intFromFloat(x * unit);
}

/// Days since the first of March of the year 0, and back.
fn daysOf(y_: i64, m: i64, d: i64) i64 {
    const y = if (m <= 2) y_ - 1 else y_;
    const era = @divFloor(y, 400);
    const of = @mod(y, 400);
    return era * 146097 + of * 365 + @divFloor(of, 4) - @divFloor(of, 100) + @divFloor(153 * @mod(m + 9, 12) + 2, 5) + d - 1;
}

fn day(a: Allocator, at: i64, days: bool) ![]const u8 {
    if (!days) return std.fmt.allocPrint(a, "{d:0>2}:{d:0>2}", .{ @as(u64, @intCast(@divFloor(@mod(at, 1440), 60))), @as(u64, @intCast(@mod(at, 60))) });
    const n = @mod(@divFloor(at, 1440), 146097);
    const y = @divFloor(n - @divFloor(n, 1460) + @divFloor(n, 36524) - @divFloor(n, 146096), 365);
    const of = n - (365 * y + @divFloor(y, 4) - @divFloor(y, 100));
    const m = @divFloor(5 * of + 2, 153);
    const names = [_][]const u8{ "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec", "Jan", "Feb" };
    return std.fmt.allocPrint(a, "{d} {s}", .{ of - @divFloor(153 * m + 2, 5) + 1, names[@intCast(m)] });
}

// ---- timeline ----

pub fn timeline(a: Allocator, src: []const u8, wide: usize, th: *const theme.Theme) !?[]const []const u8 {
    const say: graph.Reader = .{ .a = a, .s = "" };
    const Row = struct { when: []const u8, what: []const u8, section: bool = false };
    var rows: std.ArrayList(Row) = .empty;
    var title: []const u8 = "";
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t\r;");
        if (l.len == 0 or std.mem.startsWith(u8, l, "%%")) continue;
        if (rows.items.len >= most) return error.TooLarge;
        if (std.mem.startsWith(u8, l, "title ")) {
            title = try say.words(l[6..]);
            continue;
        }
        if (std.mem.startsWith(u8, l, "section ")) {
            try rows.append(a, .{ .when = "", .what = try say.words(l[8..]), .section = true });
            continue;
        }
        var it = std.mem.splitSequence(u8, l, " : "); // (a time of the day has a colon too)
        const when = std.mem.trim(u8, it.next().?, " \t:");
        var first = true;
        while (it.next()) |x| : (first = false) {
            const what = try say.words(x);
            if (what.len > 0) try rows.append(a, .{ .when = if (first and l[0] != ':') try say.words(when) else "", .what = what });
        }
        if (first and when.len > 0) try rows.append(a, if (l[0] == ':') .{ .when = "", .what = try say.words(when) } else .{ .when = try say.words(when), .what = "" });
    }
    if (rows.items.len == 0) return null;
    var left: usize = 0;
    for (rows.items) |r| left = @max(left, text.width(r.when));
    left = @min(left, wide / 3);
    if (wide < left + 14) return null;
    var out: std.ArrayList([]const u8) = .empty;
    for (rows.items, 0..) |r, i| {
        if (r.section) {
            if (i > 0) try out.append(a, "");
            try out.appendSlice(a, try canvas.wrap(a, r.what, wide));
            continue;
        }
        const when = try canvas.wrap(a, r.when, left);
        const what = try canvas.wrap(a, r.what, wide - left - 5);
        for (0..@max(when.len, what.len)) |y| {
            const w = if (y < when.len) when[y] else "";
            var o: std.ArrayList(u8) = .empty;
            try o.appendNTimes(a, ' ', left - text.width(w));
            try o.print(a, "{s}  {s}{s}{s}  {s}", .{ w, th.rule.seq(), if (y == 0 and r.when.len > 0) "●" else "│", theme.reset, if (y < what.len) what[y] else "" });
            try out.append(a, o.items);
        }
    }
    return try canvas.titled(a, title, "", wide, out.items);
}

// ---- mindmap ----

pub fn mindmap(a: Allocator, src: []const u8, wide: usize, th: *const theme.Theme) !?[]const []const u8 {
    const Node = struct { set: usize, deep: usize, label: []const u8 };
    var nodes: std.ArrayList(Node) = .empty;
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw| {
        const l = std.mem.trimEnd(u8, raw, " \t\r;");
        const t = std.mem.trimStart(u8, l, " \t");
        if (t.len == 0 or std.mem.startsWith(u8, t, "%%") or std.mem.startsWith(u8, t, ":::") or std.mem.startsWith(u8, t, "::icon")) continue;
        if (nodes.items.len == most) return error.TooLarge;
        var r: graph.Reader = .{ .a = a, .s = t };
        while (r.i < t.len and std.mem.indexOfScalar(u8, "[({", t[r.i]) == null) r.i += 1;
        const label = if (r.i < 24 and r.i < t.len and std.mem.indexOfScalar(u8, t[0..r.i], ' ') == null) if (r.shape()) |s| s.text else |_| t else t;
        const set = l.len - t.len;
        var deep: usize = 0;
        var i = nodes.items.len;
        while (i > 0) { // under the last one that is set in less
            i -= 1;
            if (nodes.items[i].set < set) {
                deep = nodes.items[i].deep + 1;
                break;
            }
        } else if (nodes.items.len > 0) deep = 1; // (a second root belongs to the first)
        const one = try r.words(label);
        const flat = try a.dupe(u8, one);
        std.mem.replaceScalar(u8, flat, '\n', ' ');
        try nodes.append(a, .{ .set = set, .deep = deep, .label = flat });
    }
    if (nodes.items.len == 0) return null;
    var out: std.ArrayList([]const u8) = .empty;
    for (nodes.items, 0..) |n, i| {
        if (n.deep * 3 + 12 > wide) return null;
        var lead: std.ArrayList(u8) = .empty; // of its first row, and of the others
        var more: std.ArrayList(u8) = .empty;
        for (1..n.deep + 1) |d| {
            // whether another one comes at this depth
            const goes = for (nodes.items[i + 1 ..]) |m| {
                if (m.deep < d) break false;
                if (m.deep == d) break true;
            } else false;
            const last = d == n.deep;
            try lead.appendSlice(a, if (last) (if (goes) "├─ " else "╰─ ") else if (goes) "│  " else "   ");
            try more.appendSlice(a, if (goes) "│  " else "   ");
        }
        for (try canvas.wrap(a, n.label, wide - n.deep * 3), 0..) |l, y| try out.append(a, if (n.deep == 0)
            try std.mem.concat(a, u8, &.{ theme.bold, l, theme.reset })
        else
            try std.mem.concat(a, u8, &.{ th.rule.seq(), if (y == 0) lead.items else more.items, theme.reset, l }));
    }
    return out.items;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}
