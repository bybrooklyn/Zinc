//! The box with the line and what stands around it.
const std = @import("std");
const text = @import("../text.zig");
const wrap = @import("../wrap.zig");
const theme = @import("../theme.zig");
const typed_zig = @import("../../permissions/typed.zig");
const term = @import("../term.zig");
const dock = @import("../dock.zig");
const Dock = dock.Dock;
const clip = dock.clip;
pub const View = Dock.View;
pub const dimOn = Dock.dimOn;

/// The composer's picture, one write. The rows down here come first: a typed letter waits for
/// nothing. Then the text, when it is due. The caller holds the lock.
pub fn show(d: *Dock, v: View) void {
    if (d.stuck) {
        if (!term.takes(d.fd, 0)) return;
        d.stuck = false;
        d.clear();
    }
    d.begin();
    const all = d.anew;
    const one = all or !d.far; // (on a slow line the letter that was typed does not wait for the text)
    const at = if (one) d.open() else 0;
    const from = d.o.items.len;
    const now = d.due() == 0;
    if (d.still_till > 0 and term.nowMs() >= d.still_till) d.still_till = 0;
    if (now or all) d.flow();
    d.box(v);
    if (all or now or d.footed) d.words();
    d.footed = false;
    if (one) d.close(at, from, all);
    d.anew = false;
    d.send();
}

/// The rows down here alone.
pub fn draw(d: *Dock, v: View) void {
    d.begin();
    d.box(v);
    d.send();
}

/// They as `v` says, into `o`, where they changed.
pub fn box(d: *Dock, v: View) void {
    const dim = if (d.color) theme.dim else "";
    const off = if (d.color) theme.reset else "";
    const r = &d.new;
    r.clear();
    d.hit = .{};
    if (v.panel.len > 0) return d.asking(v);

    // what is thought stands right under the text; the line that says what goes on keeps its place
    // above the composer, however little text there is. Under text from before (scrolled up) it
    // stands alone
    const up = d.below() > 0;
    var soft: usize = 0; // rows that the user opened: the text comes back when they go
    var loose: usize = 0; // those of the subagents: it comes back with each that goes
    // (in the terminal's own history a line still being written has no blank one under it yet)
    if ((up or (d.scr == null and !d.fresh)) and v.aside.len + v.sent.len + v.thought.len + v.now.len + v.waiting.len > 0) r.end();
    if (!up and v.sent.len > 0) d.lines(v.sent);
    if (v.aside.len > 0) {
        var rows = std.mem.splitScalar(u8, v.aside[0 .. v.aside.len - 1], '\n');
        while (rows.next()) |l| {
            r.b.appendSlice(d.gpa, l) catch {};
            r.end();
        }
        r.end();
        soft += r.n;
    }
    const before = r.n;
    if (!up and std.mem.trim(u8, v.thought, "\n").len > 0) {
        d.quiet(v.thought, theme.note);
        for (@min(r.n - before, v.deep)..v.deep) |_| r.end();
        r.end();
    }
    const low = r.n; // free rows go in here
    if (!up and v.now.len > 0 and v.tail.len > 0) {
        if (v.deep > 0) for (@min(std.mem.count(u8, v.tail, "\n"), v.deep)..v.deep) |_| r.end();
        d.quiet(v.tail, theme.dim);
    }
    if (!up and v.steps.len > 0) d.quiet(v.steps, theme.dim);
    if (v.waiting.len > 0 and r.n > low) r.end();
    // as a message that is sent looks, but dim, and it says that it waits
    for (v.waiting) |m| {
        var cut: [600]u8 = undefined;
        const nl = std.mem.indexOfScalar(u8, m.name, '\n') orelse m.name.len;
        const label = if (m.on) "editing" else "queued";
        const have = d.wide() -| (label.len + 6);
        const t = wrap.truncate(&cut, m.name[0..nl], have);
        const more = if (nl < m.name.len) " …" else "";
        d.put(&r.b, "{s}{s}" ++ theme.pick ++ " {f}{s}", .{ v.tone, dimOn(d), text.safe(t), more });
        r.b.appendNTimes(d.gpa, ' ', d.wide() -| (2 + text.width(t) + text.width(more) + label.len + 2)) catch {};
        d.put(&r.b, "{s}  {s}", .{ label, off });
        r.end();
    }
    if (v.waiting.len > 0 and v.now.len > 0) r.end();
    if (v.now.len > 0) {
        d.working(v);
        r.end();
    }
    // (the button stands in the empty row over the line, else over the last row of the text)
    const gap = v.now.len + v.waiting.len > 0;
    d.jump = null;
    if (gap and up and v.jump.len > 0) d.button(v.jump, &r.b);
    if (gap) r.end();
    const place_ = if (gap and up and v.jump.len > 0) r.n else 0;
    d.foot(if (up and !gap) v.jump else "");
    const recent = r.n;
    if (v.recent.len > 0 and !up) {
        if (r.n == 0 and d.scr == null and !d.fresh) r.end();
        d.lines(v.recent);
        r.end();
    }
    if (v.menu.len == 0) {
        d.menu_rows = 0;
        d.menu_wide = 0;
    }
    const top = r.n;
    d.rule();
    if (v.alone) {
        d.hit.place = r.n;
        d.place(v);
        r.end();
        const free_ = d.fill(low, soft, 0);
        d.put_rows(free_ + top, 0, false);
        return d.jumps(if (place_ > 0) free_ + place_ else 0);
    }
    if (d.scr) |*x| x.low = v.start;

    const inner = d.cols -| 3; // "› ", and the cursor after the last column
    d.wrapped(v.line, inner);
    const all = d.starts.items;
    const at = wrap.rowOf(all, v.cur);
    const seen = @min(all.len, @max(1, @min(10, d.rows / 3)));
    const first = @min(at -| (seen - 1), all.len - seen); // the cursor's row shows
    for (first..first + seen) |i| {
        // (in a list the mark is there, and this one steps back)
        const mark = if (!d.color) "" else if (v.root.len > 0) theme.live else if (v.listed) dim else d.th.blue.seq();
        d.put(&r.b, "{s}{s}{s}{s} ", .{ mark, if (d.color and !v.listed) theme.bold else "", if (i > 0) " " else if (v.root.len > 0) "#" else theme.pick, off });
        if (v.line.len == 0) { // the words stand behind the cursor: nothing is typed yet
            var cut: [200]u8 = undefined;
            d.put(&r.b, "  {s}{s}{s}", .{ dim, wrap.truncate(&cut, v.empty, inner -| 2), off });
        } else {
            const from = r.b.items.len;
            d.typed(all[i], clip(d.row(v.line, i), inner), v); // (what is typed is clean; a line can come from a file too)
            std.mem.replaceScalar(u8, r.b.items[from..], '\t', ' ');
            if (v.ghost.len > 0 and i + 1 == all.len and text.width(d.row(v.line, i)) + text.width(v.ghost) <= inner) d.put(&r.b, "{s}{f}{s}", .{ dim, text.safe(v.ghost), off });
        }
        r.end();
    }
    d.rule();
    d.hit = .{ .line = top + 1, .first = first, .seen = seen, .recent = recent, .recent_n = if (top > recent) top - recent - 1 else 0 };
    if (v.menu.len > 0) {
        d.hit.menu = r.n;
        const low_ = d.rows < 14; // no room for an empty row
        d.list(v.menu, (d.rows -| 2) -| (seen + 3 + @as(usize, @intFromBool(!low_))));
        // (with each letter fewer commands are left: the line that is typed in stays where it is)
        d.menu_rows = @max(d.menu_rows, r.n - d.hit.menu);
        if (!low_) for (r.n - d.hit.menu..d.menu_rows + 1) |_| r.end();
        soft += r.n - d.hit.menu;
    } else if (v.under.len > 0) {
        d.hit.under = r.n;
        d.lines(v.under);
        d.hit.under_n = r.n - d.hit.under;
        // (it is as high as what it has: a row that goes leaves no hole, and the text takes its place)
        r.end();
        loose = r.n - d.hit.under;
    }
    d.hit.place = r.n; // always the last row
    d.place(v);
    r.end();

    const free_ = if (v.start) 0 else d.fill(low, soft + seen - 1, loose);
    d.put_rows(free_ + top + 1 + at - first, 2 + @min(inner, text.width(v.line[all[at]..v.cur])), !v.listed);
    d.jumps(if (place_ > 0) free_ + place_ else 0);
}

/// A row of what is typed, which begins at `from` in it. What is marked is inverted,
/// as marked text is in the conversation (screen_parts/scrolling.zig `put`).
pub fn typed(d: *Dock, from: usize, s: []const u8, v: View) void {
    const end = from + s.len;
    if (!d.color or v.line.len > 16 << 10) {
        const sel = v.sel orelse return d.put(&d.new.b, "{f}", .{text.safe(s)});
        var p = from;
        while (p < end) {
            var q = end;
            var want = false;
            if (p < sel[0]) q = @min(q, sel[0]) else if (p < sel[1]) {
                q = @min(q, sel[1]);
                want = true;
            }
            d.put(&d.new.b, "{s}{f}{s}", .{ if (want) theme.invert else "", text.safe(v.line[p..q]), if (want) theme.invert_off else "" });
            p = q;
        }
        return;
    }
    var at: usize = 0;
    while (at < end) {
        const x = typed_zig.next(v.line, at, v.skills);
        const seg_end = @min(x.end, end);
        const seg_from = @max(at, from);
        at = x.end;
        if (x.end <= from) continue;
        const tone = switch (x.kind) {
            .text => "",
            .command, .file => d.th.named.seq(),
            .code => d.th.code_word.seq(),
        };
        var p = seg_from;
        while (p < seg_end) {
            var q = seg_end;
            var want = false;
            if (v.sel) |sel| {
                if (p < sel[0]) q = @min(q, sel[0]) else if (p < sel[1]) {
                    q = @min(q, sel[1]);
                    want = true;
                }
            }
            d.put(&d.new.b, "{s}{s}{s}{f}{s}{s}", .{ tone, if (x.kind == .command) theme.bold else "", if (want) theme.invert else "", text.safe(v.line[p..q]), if (want) theme.invert_off else "", if (tone.len > 0) theme.reset else "" });
            p = q;
        }
    }
}

/// Rows that are drawn already, a '\n' after each.
pub fn lines(d: *Dock, s: []const u8) void {
    var it = std.mem.splitScalar(u8, s[0 .. s.len - 1], '\n');
    while (it.next()) |l| {
        d.new.b.appendSlice(d.gpa, l) catch {};
        d.new.end();
    }
}

pub fn asking(d: *Dock, v: View) void {
    const r = &d.new;
    d.rule();
    var it = std.mem.splitScalar(u8, v.panel[0 .. v.panel.len - 1], '\n');
    while (it.next()) |l| {
        r.b.appendSlice(d.gpa, l) catch {};
        r.end();
    }
    d.rule();
    d.hit.place = r.n;
    d.place(v);
    r.end();
    d.hit.panel = 1;
    d.foot(if (d.below() > 0) v.jump else "");
    const c = v.panel_cur orelse .{ 0, 0 };
    d.put_rows(d.fill(0, if (v.own) r.n -| 4 else 0, 0) + 1 + c[0], c[1], v.panel_cur != null);
    d.jumps(0);
}

/// "  Jump to the end   click or esc  ", in the middle of the row, on the ground of a message.
pub fn button(d: *Dock, s: []const u8, o: *std.ArrayList(u8)) void {
    const w = text.width(s) + 4;
    const tone = if (!d.color) "" else if (d.th.user.n > 0) d.th.user.seq() else theme.invert;
    d.jump_x = .{ (d.wide() -| w) / 2, (d.wide() -| w) / 2 + w };
    o.appendNTimes(d.gpa, ' ', d.jump_x[0]) catch {};
    d.put(o, "{s}  {f}  {s}", .{ tone, text.safe(s), if (d.color) theme.reset else "" });
}

/// The same over the text's last row, or ("") nothing there.
pub fn foot(d: *Dock, s: []const u8) void {
    const x = d.front() orelse return;
    var o: std.ArrayList(u8) = .empty;
    defer o.deinit(d.gpa);
    if (s.len > 0) d.button(s, &o);
    const n = if (o.items.len > x.foot.len) 0 else o.items.len;
    if (std.mem.eql(u8, x.foot[0..x.foot_n], o.items[0..n])) return;
    @memcpy(x.foot[0..n], o.items[0..n]);
    x.foot_n = n;
    d.stale = true;
    d.footed = true;
}
