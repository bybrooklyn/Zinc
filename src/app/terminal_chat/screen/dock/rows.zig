//! The rows under and over the line, one by one.
const std = @import("std");
const text = @import("../text.zig");
const wrap = @import("../wrap.zig");
const theme = @import("../theme.zig");
pub const Row = @import("../../typing/menu.zig").Row;
const screen = @import("../screen.zig");
const begin_name = @import("../../who_answers/begin.zig").name;
const dock = @import("../dock.zig");
const Rows = dock.Rows;
const Dock = dock.Dock;
const fitting = dock.fitting;
pub const View = Dock.View;

/// Where the button came to stand: row `at` of these (from 1), 0: over the text, if at all.
pub fn jumps(d: *Dock, at: usize) void {
    const x = d.front() orelse return;
    d.jump = if (at > d.cut) (d.rows -| d.h) + at - d.cut - 1 else if (at == 0 and x.foot_n > 0) (d.rows -| d.h) -| 1 else null;
}

/// Whether a click there means the button.
pub fn inJump(d: *const Dock, y: usize, x: usize) bool {
    return if (d.jump) |j| y == j and x >= d.jump_x[0] and x < d.jump_x[1] else false;
}

/// Rows that step back, set in like the text.
pub fn quiet(d: *Dock, rows: []const u8, look: []const u8) void {
    var it = std.mem.splitScalar(u8, rows, '\n');
    while (it.next()) |l| if (l.len > 0) {
        var cut: [600]u8 = undefined;
        d.put(&d.new.b, "  {s}{f}{s}", .{ if (d.color) look else "", text.safe(wrap.truncate(&cut, l, d.wide() -| 4)), if (d.color) theme.reset else "" });
        d.new.end();
    };
}

/// The text begins at the top of the window. The rows it does not need stand empty over the
/// line, from row `at` on. How many those are. `soft` rows down here are there for as long as
/// the user wants them, and give their place back; `loose` ones do so one by one. While the
/// newest text is followed, fewer rows here let it down at once (earlier rows come back);
/// text that is scrolled up stays where it is.
pub fn fill(d: *Dock, at: usize, soft: usize, loose: usize) usize {
    const r = &d.new;
    const x = d.front() orelse return 0;
    const room = d.rows -| r.n;
    x.floor = 0;
    if (x.top == null) x.base = x.total() -| (room + soft + loose); // (not topmost: that reads the base it would forget)
    if ((d.still_till > 0 or (d.kept and soft > 0)) and x.top == null) x.floor = @intCast(@max(x.at, 0));
    d.kept = soft > 0; // (a list that gets shorter while one types in it leaves the text where it is)
    const n = @min(room -| (x.total() - x.topmost(room)), r.ends.len - r.n);
    r.pad(at, @intCast(n));
    r.free = n;
    r.free_at = at;
    d.hit.move(@intCast(n));
    return n;
}

/// Rows of the text that shows; not known in the terminal's own history.
pub fn scrTotal(d: *Dock) usize {
    return if (d.front()) |x| x.total() else 0;
}

/// Columns for all that has an end at the right.
pub fn wide(d: *const Dock) usize {
    return @min(d.cols, screen.cap);
}

/// Write the new rows where they differ, and stand at `cur_row`, `cur_col` of them.
pub fn put_rows(d: *Dock, cur_row: usize, cur_col: usize, cursor: bool) void {
    const r = &d.new;
    const h = @min(r.n, d.rows -| @as(usize, if (d.scr == null) 2 else 1));
    const cut = r.n - h; // a window too low for all of it: the first rows go
    d.cut = cut;
    const moved = h != d.h or cur_row -| cut != d.at_row or cur_col != d.at_col or cursor == d.hidden;
    const at = d.open();
    const from = d.o.items.len;
    if (h != d.h) d.fit(h);
    for (0..h) |k| { // from the last row up: those keep their place when `h` changes
        const i = r.n - 1 - k;
        const was: ?[]const u8 = if (k < d.was.n) d.was.get(d.was.n - 1 - k) else null;
        if (was) |x| if (std.mem.eql(u8, x, r.get(i))) continue;
        d.pen.row(d.gpa, &d.o, d.rows - k, was, r.get(i), d.cols) catch {};
    }
    if (cursor == d.hidden) d.print("\x1b[?25{s}", .{if (cursor) "h" else "l"});
    d.hidden = !cursor;
    d.at_row = cur_row -| cut;
    d.at_col = cur_col;
    d.close(at, from, moved);
    std.mem.swap(Rows, &d.new, &d.was);
}

/// "⠹ Running the tests   12s   1.2K tokens   esc stops it"
pub fn working(d: *Dock, v: View) void {
    const b = &d.new.b;
    const dim = if (d.color) theme.dim else "";
    const off = if (d.color) theme.reset else "";
    const live = if (d.color) v.heat else "";
    const have = d.wide() -| 4;
    var cut: [400]u8 = undefined;
    const now = wrap.truncate(&cut, v.now, have);
    const spin = if (v.spin.len > 0) v.spin else "?";
    if (v.shine) |s| d.lit(s, spin, now) else d.put(b, "{s}{s} {f}{s}", .{ live, spin, text.safe(now), off });
    var w = text.width(now);
    const bar = 20;
    if (v.read[1] > 0 and w + 2 + bar < have) {
        const n = @min(bar, (v.read[0] * bar + v.read[1] / 2) / v.read[1]);
        d.put(b, "  ", .{});
        for (0..n) |_| b.appendSlice(d.gpa, "━") catch {};
        d.put(b, "{s}", .{dim});
        for (n..bar) |_| b.appendSlice(d.gpa, "─") catch {};
        b.appendSlice(d.gpa, off) catch {};
        w += 2 + bar;
    }
    b.appendSlice(d.gpa, dim) catch {};
    for ([_][]const u8{ v.figures, v.hint }) |s| { // what does not fit is left out, the last first
        var it = std.mem.splitSequence(u8, s, text.sep);
        while (it.next()) |x| {
            const n = text.sep.len + text.width(x);
            if (x.len == 0 or w + n > have) continue;
            d.put(b, "{s}{f}", .{ text.sep, text.safe(x) });
            w += n;
        }
    }
    b.appendSlice(d.gpa, off) catch {};
}

/// `s`, and the light that runs over it from left to right.
pub fn lit(d: *Dock, shine: theme.Shine, spin: []const u8, s: []const u8) void {
    const b = &d.new.b;
    var one: [32]u8 = undefined;
    var two: [32]u8 = undefined;
    var was = shine.seq(d.th, &one, null);
    d.put(b, "{s}{s} ", .{ was, spin });
    var i: usize = 0;
    var col: f32 = 0;
    while (i < s.len) {
        const j = text.next(s, i);
        const w: f32 = @floatFromInt(text.seqWidth(s[i..j]));
        const c = shine.seq(d.th, if (was.ptr == &one) &two else &one, col + w / 2);
        if (!std.mem.eql(u8, was, c)) {
            b.appendSlice(d.gpa, c) catch {};
            was = c;
        }
        d.put(b, "{f}", .{text.safe(s[i..j])});
        col += w;
        i = j;
    }
    b.appendSlice(d.gpa, theme.reset) catch {};
}

/// Figures to the row's end, `w` columns being taken; the first ones go where they do not fit.
pub fn right(d: *Dock, w: usize, figures: []const u8) void {
    const have = d.wide() -| 4;
    var r = figures;
    while (r.len > 0 and w + text.width(r) + 2 > have) r = if (std.mem.indexOf(u8, r, text.sep)) |i| r[i + text.sep.len ..] else "";
    if (r.len == 0) return;
    d.new.b.appendNTimes(d.gpa, ' ', have -| w -| text.width(r)) catch {};
    d.put(&d.new.b, "{f}", .{text.safe(r)});
}

pub fn rule(d: *Dock) void {
    const b = &d.new.b;
    if (d.color) b.appendSlice(d.gpa, d.th.line.seq()) catch {};
    for (0..d.wide()) |_| b.appendSlice(d.gpa, "─") catch {};
    if (d.color) b.appendSlice(d.gpa, theme.reset) catch {};
    d.new.end();
}

/// "auto mode   Qwen4-35B-A3B   117 tok/s   14K of 64K   Copied": the mode always shows, and what
/// there is to say. Of the rest goes what does not fit.
pub fn place(d: *Dock, v: View) void {
    const b = &d.new.b;
    const dim = if (d.color) theme.dim else "";
    const off = if (d.color) theme.reset else "";
    const live = if (d.color) theme.live else "";
    const have = d.wide() -| 4;
    var lb: [300]u8 = undefined;
    if (v.alone) {
        const name = wrap.truncate(&lb, v.whose, d.wide() * 3 / 5);
        const w = text.width(name);
        const more = w + text.sep.len + text.width(v.left) < have;
        d.put(b, "  {f}{s}{s}{f}", .{ text.safe(name), dim, if (more) text.sep else "", text.safe(if (more) v.left else "") });
        d.right(if (more) w + text.sep.len + text.width(v.left) else w, v.right);
        b.appendSlice(d.gpa, off) catch {};
        return;
    }
    const say = wrap.truncate(&lb, v.left, have -| (text.width(v.mode) + text.sep.len));
    var need: usize = 0;
    for ([_][]const u8{ v.mode, v.root, say }) |s| need += if (s.len > 0) text.sep.len + text.width(s) else 0;
    need -|= text.sep.len;
    var fb: [700]u8 = undefined;
    const word = if (v.mode.len > 0) " mode" else "";
    // Zinc's own model on its way stands where its name will; or behind the one that answers meanwhile
    var gb: std.ArrayList(u8) = .empty;
    defer gb.deinit(d.gpa);
    const look = if (d.color) d.th else null;
    const load = if (v.who > 0) null else v.load;
    const lw = if (load) |g| g.draw(d.gpa, &gb, begin_name, look, have -| (need + word.len + text.sep.len)) catch 0 else 0;
    if (lw > 0) need += lw + text.sep.len;
    const whole_ = need + word.len + (if (v.right.len > 0) text.sep.len + text.width(v.right) else 0) <= have;
    const rest = fitting(&fb, v.right, have -| (need + text.sep.len));
    const root = need <= have or v.root.len == 0; // (a very narrow window)
    const blue = if (d.color) d.th.blue.seq() else "";
    const odd = v.loose or v.root.len > 0;
    d.put(b, "  {s}{s}{f}{s}{s}", .{ if (odd) live else blue, if (d.color) theme.bold else "", text.safe(v.mode), if (whole_) word else "", off });
    var any = v.mode.len > 0;
    if (v.root.len > 0 and root) {
        d.put(b, "{s}{s}{f}{s}", .{ if (any) text.sep else "", live, text.safe(v.root), off });
        any = true;
    }
    if (lw > 0) {
        d.put(b, "{s}{s}", .{ if (any) text.sep else "", gb.items });
        any = true;
    }
    if (rest.len > 0) {
        const n = if (v.who <= rest.len and std.mem.startsWith(u8, v.right, rest[0..v.who])) v.who else 0;
        d.put(b, "{s}{s}{f}{s}{s}{f}{s}", .{ if (any) text.sep else "", if (n > 0) blue else "", text.safe(rest[0..n]), if (n > 0) off else "", if (n < rest.len) dim else "", text.safe(rest[n..]), if (n < rest.len) off else "" });
        any = true;
    }
    const used = need + 2 * text.sep.len + text.width(rest);
    if (load == null) if (v.load) |g| if (used + 8 < have) {
        b.appendSlice(d.gpa, text.sep) catch {};
        _ = g.draw(d.gpa, b, begin_name, look, have - used) catch 0;
    };
    if (v.stage.len > 0 and used + text.width(v.stage) <= have) d.put(b, text.sep ++ "{s}{f}{s}", .{ dim, text.safe(v.stage), off });
    if (say.len > 0) d.put(b, "{s}{f}", .{ if (any) text.sep else "", text.safe(say) });
}

pub fn dimOn(d: *const Dock) []const u8 {
    return if (d.color) theme.dim else "";
}

/// The menu, in at most `room` rows: in a low window the line it is for stays in sight, and so
/// does the chosen one.
pub fn list(d: *Dock, all: []const Row, room: usize) void {
    const on = for (all, 0..) |m, i| {
        if (m.on) break i;
    } else 0;
    const n = @min(all.len, @max(room, 1));
    d.hit.menu_first = @min(on -| (n - 1), all.len - n);
    d.hit.menu_n = n;
    const menu = all[d.hit.menu_first..][0..n];
    const dim = if (d.color) theme.dim else "";
    const off = if (d.color) theme.reset else "";
    const have = d.wide() -| 4;
    var w: usize = 0;
    for (menu) |m| w = @max(w, text.width(m.name));
    d.menu_wide = @max(d.menu_wide, w);
    w = @min(d.menu_wide, have);
    for (menu) |m| {
        var nb: [400]u8 = undefined;
        var tb: [400]u8 = undefined;
        const name = wrap.truncate(&nb, m.name, w);
        d.put(&d.new.b, "{s}{s} {f}{s}", .{ if (m.on and d.color) theme.picked else "", if (m.on) theme.pick else " ", text.safe(name), off });
        if (m.note.len > 0 and w + 8 < have) {
            d.new.b.appendNTimes(d.gpa, ' ', w - text.width(name) + 2) catch {};
            d.put(&d.new.b, "{s}{f}{s}", .{ if (m.on) "" else dim, text.safe(wrap.truncate(&tb, m.note, have - w - 2)), off });
        }
        d.new.end();
    }
}
