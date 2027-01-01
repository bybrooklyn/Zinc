//! What the mouse does: links, files, folded steps, marked text.
const std = @import("std");
pub const term = @import("../screen/term.zig");
const title_zig = @import("../screen/title.zig");
const opens = @import("../typing/opens.zig");
pub const keys = @import("../typing/keys.zig");
const screen = @import("../screen/screen.zig");
const clip_zig = @import("../typing/clip.zig");
const at_mouse = @import("../typing/at_mouse.zig");
const loop = @import("../loop.zig");
const Composer = loop.Composer;
pub const of = Composer.of;

pub fn hold(ctx: *anyopaque, on: bool) void {
    const b = of(ctx);
    if (on or !b.far) return b.dock.hold(on);
    b.dock.lock(); // (far away only this box's thread writes)
    defer b.dock.unlock();
    b.dock.held = false;
    b.dock.stale = true;
    term.ring();
}

/// What was clicked in the chat: a web address, the name of a file, or a step.
pub fn openAt(b: *Composer, at: screen.Spot) !void {
    b.clicked = null;
    const s = b.dock.front() orelse return;
    if (try b.link(at) or try b.file(at)) return;
    const x = s.stepAt(at);
    if (x.id > 0) try b.unfold(x.id);
}

/// (With Shift the terminal opens an address itself. Ghostty hands Cmd and Ctrl clicks on to us.)
/// What the model writes can come from a page: an address that would carry a key out is not opened
/// by a click.
pub fn link(b: *Composer, at: screen.Spot) !bool {
    var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
    defer ar.deinit();
    const url = (try b.dock.front().?.linkAt(ar.allocator(), at)) orelse return false;
    if (@import("../../../agent_tools/permissions/url_out.zig").carries(url)) {
        b.say("Not opened: that address may carry a key");
        return true;
    }
    if (!b.far and @import("../../other_ai_providers/sign_in/oauth.zig").browse(b.c.io, url)) {
        b.say("Your browser opens it");
        return true;
    }
    var w: std.Io.Writer.Allocating = .init(ar.allocator()); // (over ssh the browser is on the other computer)
    {
        b.dock.unlock();
        defer b.dock.lock();
        try clip_zig.copy(ar.allocator(), b.c.io, &w.writer, url);
    }
    b.dock.raw(w.written());
    b.say("The address is copied");
    return true;
}

/// The name of a file: it opens in the user's own editor, at the line that stands behind it.
pub fn file(b: *Composer, at: screen.Spot) !bool {
    const k = b.c.coder orelse return false;
    var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const u = (try (b.dock.front() orelse return false).under(a, at)) orelse return false;
    const where: @import("../permissions/places.zig").Places = .{ .io = b.c.io, .root = k.project.root, .home = k.home };
    var copy: std.Io.Writer.Allocating = .init(a);
    const f, const how: opens.How = blk: { // (a slow drive does not hold the box)
        b.dock.unlock();
        defer b.dock.lock();
        const f = try opens.named(a, &where, u.line, u.at) orelse return false;
        if (!b.far) break :blk .{ f, try opens.open(a, b.c.io, f, b.c.opens_in) };
        // (over ssh the editor is on the other computer)
        try clip_zig.copy(a, b.c.io, &copy.writer, if (f.line > 0) try std.fmt.allocPrint(a, "{s}:{d}", .{ f.path, f.line }) else f.path);
        break :blk .{ f, .none };
    };
    if (b.far) {
        b.dock.raw(copy.written());
        b.say("The path is copied");
        return true;
    }
    var t: [160]u8 = undefined;
    const name = title_zig.clean(&t, std.fs.path.basename(f.path), 60);
    var s: [200]u8 = undefined;
    b.say(switch (how) {
        .opened => std.fmt.bufPrint(&s, "Opened {s}", .{name}) catch "Opened",
        .folder => "Its folder is open: the file itself would run",
        .none => "Nothing here opens files. /config, Files open in, names an editor",
    });
    return true;
}

/// A step that was clicked opens where it stands with all that it said, or folds again.
pub fn unfold(b: *Composer, id: u32) !void {
    const s = b.dock.front() orelse return;
    const from = if (b.pane()) |p| &p.disp else &b.c.disp;
    b.dock.marked();
    if (s.isOpen(id)) return s.fold(id);
    const gpa = b.c.gpa;
    var o: std.ArrayList(u8) = .empty;
    defer o.deinit(gpa);
    const got = blk: { // (the chat's thread holds that lock while it writes here)
        b.dock.unlock();
        defer b.dock.lock();
        break :blk try from.whole(gpa, id, &o);
    };
    if (got == .gone) return b.say("that step is too far back: only its line is kept");
    if (!try s.open(id, o.items, got == .all)) b.say("that is all of it");
}

/// A click down here: the cursor to that letter, a row of the menu into the line, the mark to an
/// answer, and the marked answer is taken.
/// Whether it shows that a click there takes something: for the hand.
pub fn takes(b: *Composer, y: usize, x: usize) bool {
    const d = &b.dock;
    const s = d.front() orelse return false;
    const h = d.rows -| d.h;
    if (b.row.at(y, x) != null) return true;
    if (d.inJump(y, x) or (y == 0 and h > 0 and s.asked() != null)) return true;
    if (y >= h) {
        if (b.asking()) return if (d.inPanel(y - h)) |row| b.panel.?.takes(&b.drawn, row, x) else false;
        return !b.ed.pasting and !b.ed.searching and (d.inRecent(y - h) != null or d.inUnder(y - h) != null or d.inMenu(y - h) != null);
    }
    var buf: [4096]u8 = undefined; // (a longer line is no link)
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    return s.takes(fba.allocator(), s.spot(@intCast(y), x));
}

pub fn click(b: *Composer, y: usize, x: usize) !void {
    if (b.asking()) {
        const p = b.panel.?;
        const row = b.dock.inPanel(y) orelse return;
        if (p.state != .open or !p.click(&b.drawn, row, x)) return;
        // it takes a click that was meant, as it takes a key: not one that only brought the window here
        const now = term.nowMs();
        if (now - b.came < 400 or b.tooEarly(.enter, now)) return b.say("once more to take it");
        b.handed = true;
        try p.key(.enter);
        if (p.state != .open) b.cond.signal(b.c.io);
        return;
    }
    if (b.ed.pasting or b.ed.searching) return;
    if (b.dock.inRecent(y)) |row| {
        const i = b.start.first + row;
        if (i >= b.start.rows.len) return;
        // (not with the click that only brought the window here)
        if (term.nowMs() - b.came < 400 and b.start.at != i) b.start.at = i else try b.goOn(i);
        return;
    }
    if (b.dock.inUnder(y)) |row| {
        var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
        defer ar.deinit();
        const all = try b.listed(ar.allocator(), true);
        const i = b.under.first + row;
        if (i >= all.len) return;
        if (b.under.on) |k| if (std.meta.eql(k, all[i].key)) return b.openView(k); // (the second one takes it)
        b.under.go(all, i);
        return;
    }
    if (b.dock.inLine(b.ed.line(), y, x)) |i| {
        b.under.on = null;
        b.start.at = null;
        b.ed.place(i);
    } else if (b.dock.inMenu(y)) |row| {
        if (!b.menu.choose(row)) return;
        try b.menu.tab(&b.ed);
        try b.pictures(null);
    } else return;
    b.menu.follow(b.ed.line(), b.ed.cur);
}

/// A draft goes away, and the user is told that it is not lost.
pub fn wipe(b: *Composer) !void {
    if (b.ed.line().len > 0) b.say("ctrl+z brings it back");
    try b.ed.clear();
}

/// The byte of the line under an absolute (y, x); null: not in it, or the line is not for typing.
fn lineAt(b: *Composer, y: usize, x: usize) ?usize {
    if (b.ed.pasting or b.ed.searching) return null;
    const h = b.dock.rows - b.dock.h;
    if (y < h) return null;
    return b.dock.inLine(b.ed.line(), y - h, x);
}

/// The byte of the line under a drag, clamped to the rows of it that show.
fn dragByte(b: *Composer, m: keys.Mouse) ?usize {
    const d = &b.dock;
    if (d.hit.seen == 0) return null;
    const h = d.rows - d.h;
    const y0: usize = if (m.y >= h) m.y - h else 0;
    const y = @min(@max(y0, d.hit.line), d.hit.line + d.hit.seen - 1);
    return d.inLine(b.ed.line(), y, m.x);
}

/// What is marked in the line, copied as marked text in the chat is (`clip.copy` reaches
/// the terminal's clipboard over ssh too). The mark stands until a click or a key drops it.
fn copySel(b: *Composer) !void {
    const d = &b.dock;
    var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
    defer ar.deinit();
    const t = try b.ed.taken(ar.allocator());
    if (t.len == 0) return;
    var w: std.Io.Writer.Allocating = .init(ar.allocator());
    {
        d.unlock();
        defer d.lock();
        try clip_zig.copy(ar.allocator(), b.c.io, &w.writer, t);
    }
    d.raw(w.written());
    b.say("Copied");
}

/// The wheel scrolls; the button marks, and what is marked is copied when it comes up. Two
/// presses take the word, three the line. The same in the line itself: a drag marks what is
/// typed, two presses its word, three its line, and Shift+press extends the mark.
pub fn mouse(b: *Composer, m: keys.Mouse) !void {
    const d = &b.dock;
    if (try at_mouse.mouse(b, m)) {
        if (m.what == .press) {
            b.line_from = null;
            b.ed.clearSel();
        }
        return;
    }
    var s = d.front() orelse return;
    const h = d.rows -| d.h;
    var anchor_at_press: usize = b.ed.cur; // where a Shift+press here extends from, before this press drops it
    if (m.what == .press) {
        b.said_n = 0;
        b.slide.stop();
        anchor_at_press = b.ed.anchor orelse b.ed.cur;
        b.ed.clearSel(); // (a click in the chat drops the line's mark; one in the line makes its own, below)
        b.line_from = null;
        if (d.inJump(m.y, m.x)) return b.slideToEnd();
        // the message on the first row: to where it stands
        if (m.y == 0 and h > 0) if (s.asked()) |r| return b.slideTo(@as(isize, @intCast(r)) - s.at, false);
        const now = term.nowMs();
        const again = now - b.click_at < 400 and m.y == b.click_y and @max(m.x, b.click_x) - @min(m.x, b.click_x) < 2;
        b.click_at = now;
        b.click_x = m.x;
        b.click_y = m.y;
        b.clicks = if (again) b.clicks + 1 else 1;
        b.clicked = null;
        s.mark = null;
        b.from = if (m.y < h) s.spot(m.y, m.x) else null;
        if (b.from) |p| if (b.clicks > 1) s.grow(p, b.clicks > 2);
        d.marked();
    }
    if (m.y >= h) switch (m.what) { // down here
        .press => {
            const at = lineAt(b, m.y, m.x);
            try b.click(m.y - h, m.x);
            s = d.front() orelse return; // (it can have opened another text, and that one is gone)
            if (at) |i| {
                b.line_from = i;
                if (m.shift) b.ed.extendSel(anchor_at_press, i) else if (b.clicks == 2) b.ed.selectWord(i) else if (b.clicks > 2) b.ed.selectLine(i);
                // (one press: `click` has put the cursor there, and a drag from `i` marks from there)
                b.menu.follow(b.ed.line(), b.ed.cur);
                d.marked();
            }
        },
        .up, .down => {
            const by: isize = if (m.what == .up) -1 else 1;
            if (b.asking()) return if (term.nowMs() > b.stood + 400) b.slideBy(.panel, by); // (a trackpad goes on by itself for a while)
            if (b.menu.open()) return b.slideBy(.menu, by);
        },
        else => {},
    };
    switch (m.what) {
        .up, .down => {
            if (b.slides != .text) b.slide.stop();
            b.slides = .text;
            b.slide.report(m.what == .up, term.nowMs());
        },
        .press => {}, // (counted, and marked, above)
        .drag => {
            if (b.line_from) |i| {
                if (dragByte(b, m)) |j| {
                    if (m.shift) {
                        if (b.ed.anchor) |a| b.ed.extendSel(a, j) else b.ed.dragSel(i, j);
                    } else b.ed.dragSel(i, j);
                    d.marked();
                }
            } else {
                const p = b.from orelse return;
                if (m.y == 0) d.scroll(-1) else if (m.y >= h) d.scroll(1);
                const to = s.spot(@min(m.y, h - 1), m.x);
                const back = to.row < p.row or (to.row == p.row and to.col < p.col);
                s.mark = if (back) .{ .{ .row = p.row, .col = p.col + 1 }, to } else .{ p, .{ .row = to.row, .col = to.col + 1 } };
                d.marked();
            }
        },
        .release => {
            if (b.line_from != null) {
                b.line_from = null;
                if (b.ed.selected() == null) return;
                return copySel(b);
            }
            const at = b.from orelse return;
            b.from = null;
            if (s.mark == null) { // a click, and nothing was marked
                if (b.clicks != 1) return;
                b.clicked = at;
                b.open_at = if (s.stepAt(at).more) 0 else b.click_at + 250;
                return;
            }
            var ar: std.heap.ArenaAllocator = .init(b.c.gpa);
            defer ar.deinit();
            const t = try s.taken(ar.allocator());
            if (t.len == 0) return;
            var w: std.Io.Writer.Allocating = .init(ar.allocator());
            {
                d.unlock();
                defer d.lock();
                try clip_zig.copy(ar.allocator(), b.c.io, &w.writer, t);
            }
            d.raw(w.written());
            b.say("Copied");
        },
        .move, .menu => {}, // (`heard`, at_mouse.zig)
    }
}
