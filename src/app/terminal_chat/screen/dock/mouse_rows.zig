//! What a row under the mouse is, and what goes to the terminal.
const std = @import("std");
const libc = @import("../../../../operating_systems/pc.zig").c;
const text = @import("../text.zig");
const wrap = @import("../wrap.zig");
const term = @import("../term.zig");
const dock = @import("../dock.zig");
const Dock = dock.Dock;

/// The row of the start's list under a click.
pub fn inRecent(d: *const Dock, y: usize) ?usize {
    const at = (y + d.cut) -% d.hit.recent;
    return if (at < d.hit.recent_n) at else null;
}

/// The byte of the line under a click, `y` from the first of the rows down here; null: not in the line.
pub fn inLine(d: *const Dock, line: []const u8, y: usize, x: usize) ?usize {
    const at = (y + d.cut) -% d.hit.line;
    if (at >= d.hit.seen or !std.mem.eql(u8, line, d.of.items)) return null;
    const from = d.starts.items[d.hit.first + at];
    const s = d.row(line, d.hit.first + at);
    var i: usize = 0;
    while (i < s.len and text.width(s[0..text.next(s, i)]) <= x -| 2) i = text.next(s, i);
    return from + i;
}

/// The row of the menu under a click.
pub fn inMenu(d: *const Dock, y: usize) ?usize {
    const at = (y + d.cut) -% d.hit.menu;
    return if (at < d.hit.menu_n) d.hit.menu_first + at else null;
}

/// The row of the list of subagents and jobs under a click.
pub fn inUnder(d: *const Dock, y: usize) ?usize {
    const at = (y + d.cut) -% d.hit.under;
    return if (at < d.hit.under_n) at else null;
}

/// Whether that is the row that says where you are.
pub fn inPlace(d: *const Dock, y: usize) bool {
    return d.hit.place > 0 and y + d.cut == d.hit.place;
}

/// The row of the question under a click.
pub fn inPanel(d: *const Dock, y: usize) ?usize {
    return if (d.hit.panel > 0 and y + d.cut >= d.hit.panel) y + d.cut - d.hit.panel else null;
}

/// Where the line's rows begin; found again only when the line or the width changed.
pub fn wrapped(d: *Dock, s: []const u8, width: usize) void {
    if (d.starts.items.len > 0 and width == d.of_width and std.mem.eql(u8, s, d.of.items)) return;
    wrap.starts(d.gpa, &d.starts, s, width) catch {};
    d.of.clearRetainingCapacity();
    d.of.appendSlice(d.gpa, s) catch {};
    d.of_width = width;
}

pub fn row(d: *const Dock, s: []const u8, i: usize) []const u8 {
    const all = d.starts.items;
    return std.mem.trimEnd(u8, s[all[i]..if (i + 1 < all.len) all[i + 1] else s.len], "\n");
}

/// They take `h` rows from now on.
pub fn fit(d: *Dock, h: usize) void {
    if (d.front()) |x| {
        d.h = h;
        if (d.held) return;
        d.passed();
        x.draw(&d.o, &d.pen, d.rows - h) catch {};
        d.stale = false;
        return;
    }
    d.pen.off(d.gpa, &d.o) catch {};
    d.pen.at = null;
    if (h > d.h) {
        const n = h - d.h;
        d.print("\x1b8", .{});
        for (0..n) |_| d.print("\x1bD", .{}); // down, scrolling at the end: the column stays
        d.print("\x1b[{d}A\x1b7", .{n});
        d.pen.style = null; // (the text's own came back with its place)
    } else for (d.rows - d.h + 1..d.rows - h + 1) |y| d.print("\x1b[{d};1H\x1b[0m\x1b[K", .{y});
    d.print("\x1b[1;{d}r", .{d.rows - h});
    d.h = h;
}

/// The terminal has another size: take the box away, and put it at the new bottom.
pub fn resize(d: *Dock) bool {
    const s = term.size(d.fd);
    const cols = @max(s.cols, 16);
    const rows = @max(s.rows, 6);
    if (cols == d.cols and rows == d.rows) return false;
    if (d.scr) |*x| {
        d.cols = cols;
        d.rows = rows;
        d.h = @min(d.h, rows - 2);
        x.resize(cols) catch {};
        if (d.over) |o| o.scr.resize(cols) catch {};
        d.was.clear();
        d.stale = true;
        d.anew = true;
        return true;
    }
    // a narrower terminal has wrapped each of the box's rows
    const each = (d.cols + cols - 1) / cols;
    d.begin();
    d.print("\x1b[?2026h\x1b[{d}A\r\x1b[J\x1b7\x1b[r\x1b8", .{d.at_row * each + d.at_col / cols});
    d.cols = cols;
    d.rows = rows;
    d.h = @min(d.h, rows - 2);
    d.addN('\n', d.h - @intFromBool(d.ended));
    d.region();
    d.print("\x1b[?2026l", .{});
    d.ended = true;
    if (d.seen == 0) d.fresh = true;
    d.words(); // (not before: it would go over the box's old rows, and they stayed in the history)
    d.send();
    d.was.clear();
    return true;
}

/// The scroll region over the box; the text's place at its last row.
pub fn region(d: *Dock) void {
    d.print("\x1b[1;{d}r\x1b[{d};1H\x1b[0m\x1b7", .{ d.rows - d.h, d.rows - d.h });
}

pub fn park(d: *Dock) void {
    const y = d.rows - d.h + 1 + d.at_row;
    if (d.pen.at) |p| if (p[0] == y and p[1] == d.at_col + 1) return;
    d.pen.at = .{ y, d.at_col + 1 };
    d.print("\x1b[{d};{d}H", .{ y, d.at_col + 1 });
}

pub fn print(d: *Dock, comptime f: []const u8, a: anytype) void {
    d.put(&d.o, f, a);
}

pub fn put(d: *Dock, l: *std.ArrayList(u8), comptime f: []const u8, a: anytype) void {
    l.print(d.gpa, f, a) catch {};
}

pub fn addN(d: *Dock, b: u8, n: usize) void {
    d.o.appendNTimes(d.gpa, b, n) catch {};
}

pub fn send(d: *Dock) void {
    if (d.late.items.len > 0) { // first, from the byte where it was cut
        d.o.insertSlice(d.gpa, 0, d.late.items) catch {};
        d.late.clearRetainingCapacity();
    }
    var s: []const u8 = d.o.items;
    while (s.len > 0) {
        const n = libc.write(d.fd, s.ptr, s.len);
        if (n <= 0) {
            const e = std.c.errno(n);
            if (n < 0 and e == .INTR) continue;
            if (n < 0 and e == .AGAIN and term.takes(d.fd, 2000)) continue;
            d.stuck = n < 0 and e == .AGAIN;
            // (the text in the terminal's own history is kept nowhere else)
            if (d.stuck and d.scr == null) d.late.appendSlice(d.gpa, s) catch {};
            return;
        }
        s = s[@intCast(n)..];
    }
}
