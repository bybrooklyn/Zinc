//! Blocks of Markdown: headings, code, tables, pictures.
const std = @import("std");
const text = @import("../text.zig");
pub const code = @import("../highlight.zig");
pub const table = @import("../table.zig");
const mermaid = @import("../../charts/mermaid.zig");
const theme = @import("../theme.zig");
pub const Flow = @import("../screen.zig").Flow;
pub const Screen = @import("../screen.zig").Screen;
const render = @import("../render.zig");
pub const reset = render.reset;
pub const dim = render.dim;
pub const Error = render.Error;
const Renderer = render.Renderer;
const waits = Renderer.waits;
const waited = Renderer.waited;

/// Classify the line from its first bytes once they say enough (or the line ended).
pub fn decide(r: *Renderer, complete: bool) !void {
    const h = r.head[0..r.hn];
    const sp = std.mem.indexOfNone(u8, h, " ") orelse h.len;
    const rest = h[sp..];
    if (!r.markdown or r.cell) return r.start(h, 0, "", "", 0);
    if (r.fence > 0) {
        const n = std.mem.indexOfNone(u8, rest, &.{r.fence_c}) orelse rest.len;
        if (n == rest.len and !complete and (n > 0 or sp < 4)) return; // maybe its end
        if (n >= r.fence) {
            if (std.mem.trim(u8, rest[n..], " \t").len == 0) {
                if (!complete) return;
                r.hn = 0;
                return r.closeFence();
            }
        }
        r.kind = .code;
        r.line_start = false;
        r.hn = 0;
        const cut = @min(sp, r.fence_sp);
        var copy: [64]u8 = undefined;
        @memcpy(copy[0..h.len], h);
        return r.codeFeed(copy[cut..h.len]);
    }
    if (rest.len == 0) {
        if (complete) { // spaces alone: a blank line
            r.hn = 0;
            r.gap = true;
        }
        return;
    }
    if (rest[0] == '|') {
        r.line_start = false;
        r.kind = .table;
        r.hn = 0;
        return r.table.appendSlice(r.gpa, rest);
    }
    try r.drawTable();
    if (!complete and (std.mem.startsWith(u8, "```", rest) or std.mem.startsWith(u8, "~~~", rest))) return;
    if ((std.mem.startsWith(u8, rest, "```") and std.mem.indexOfScalar(u8, std.mem.trimStart(u8, rest, "`"), '`') == null) or std.mem.startsWith(u8, rest, "~~~")) {
        if (!complete) return;
        const n = std.mem.indexOfNone(u8, rest, rest[0..1]) orelse rest.len;
        const l = std.mem.trim(u8, rest[n..], " \t");
        r.langn = @min(std.mem.indexOfAny(u8, l, " {,") orelse l.len, r.lang.len);
        @memcpy(r.lang[0..r.langn], l[0..r.langn]);
        r.fence = n;
        r.fence_c = rest[0];
        r.fence_sp = sp;
        r.hn = 0;
        return r.openFence();
    }
    if (std.mem.indexOfScalar(u8, "-*_", rest[0]) != null) { // a rule across
        const n = std.mem.indexOfNone(u8, rest, rest[0..1]) orelse rest.len;
        if (n == rest.len and !complete) return;
        if (n >= 3 and std.mem.trim(u8, rest[n..], " ").len == 0) {
            if (!complete) return;
            r.hn = 0;
            try r.space(true);
            try r.blockBegins("---");
            r.mark = "";
            try r.out.splatByteAll(' ', r.margin);
            try r.out.writeAll(r.th.rule.seq());
            try r.out.splatBytesAll("─", r.room());
            try r.out.writeAll(reset ++ "\n");
            try r.blockEnds();
            r.gap = true;
            return;
        }
    }
    switch (rest[0]) {
        '#' => {
            const n = std.mem.indexOfNone(u8, rest, "#") orelse rest.len;
            if (n == rest.len and n <= 6 and !complete) return;
            if (n <= 6 and n < rest.len and rest[n] == ' ') {
                r.gap = r.any;
                r.is_h = true;
                return r.start(h, sp + n + 1, "", if (n > 2) theme.italic else theme.bold, 0);
            }
        },
        '-', '*', '+' => {
            if (rest.len < 3 and (rest.len == 1 or rest[1] == ' ') and !complete) return;
            if (rest.len > 1 and rest[1] == ' ') {
                const task = rest.len > 2 and rest[2] == '[';
                if (task and rest.len < 6 and !complete) return;
                const done = task and rest.len >= 6 and (std.mem.startsWith(u8, rest[2..], "[x] ") or std.mem.startsWith(u8, rest[2..], "[X] "));
                const open = task and std.mem.startsWith(u8, rest[2..], "[ ] ");
                const in = @min(sp, 16);
                const mark = if (done) dim ++ "✓" else if (open) dim ++ "○" else dim ++ "-";
                var pre: [48]u8 = undefined;
                return r.start(h, sp + 2 + @as(usize, if (done or open) 4 else 0), std.fmt.bufPrint(&pre, "{s}{s}{s} ", .{ h[0..in], mark, reset }) catch "", "", in + 2);
            }
        },
        '0'...'9' => {
            const n = std.mem.indexOfNone(u8, rest, "0123456789") orelse rest.len;
            if (n == rest.len and n < 4 and !complete) return;
            if (n < 4 and n + 1 == rest.len and (rest[n] == '.' or rest[n] == ')') and !complete) return;
            if (n < 4 and n + 1 < rest.len and (rest[n] == '.' or rest[n] == ')') and rest[n + 1] == ' ') {
                var pre: [48]u8 = undefined;
                const in = @min(sp, 16);
                return r.start(h, sp + n + 2, std.fmt.bufPrint(&pre, "{s}" ++ dim ++ "{s}{s} ", .{ h[0..in], rest[0 .. n + 1], reset }) catch "", "", in + n + 2);
            }
        },
        '>' => {
            if (rest.len == 1 and !complete) return;
            r.quoted = true;
            return r.start(h, sp + @as(usize, if (rest.len > 1 and rest[1] == ' ') 2 else 1), "  ", dim, 2);
        },
        else => {},
    }
    return r.start(h, 0, "", "", 0);
}

/// What is drawn for one width alone goes with its source, so that the screen can have it
/// drawn for another.
pub fn blockBegins(r: *Renderer, src: []const u8) !void {
    if (r.flows and !r.redrawn) try r.out.print(Screen.block ++ ";{d};{s}\x07", .{ r.margin, src });
}

pub fn blockEnds(r: *Renderer) !void {
    if (r.flows and !r.redrawn) try r.out.writeAll(Screen.block ++ "\x07");
}

/// Columns a line has.
pub fn room(r: *const Renderer) usize {
    return @max(r.width -| r.margin, 1);
}

/// The margin of a line of prose, with the mark in the first one.
pub fn lead(r: *Renderer) !void {
    const n = text.width(r.mark);
    if (n > 0) try r.out.print("{s}{s}{s}", .{ r.mark_look, r.mark, if (r.mark_look.len > 0) reset else "" });
    r.mark = "";
    try r.out.splatByteAll(' ', r.margin -| n);
}

/// Write the line's prefix, then the head bytes after the marker as ordinary text.
pub fn start(r: *Renderer, h: []const u8, skip: usize, prefix: []const u8, look: []const u8, indent: usize) !void {
    try r.space(false);
    r.after_h = r.is_h;
    r.is_h = false;
    r.line_start = false;
    r.kind = .para;
    r.line_style = look;
    if (r.flows) try r.out.print("{f}", .{Flow{ .own = r.margin + @as(usize, if (r.quoted) indent else 0), .hang = r.margin + indent }});
    try r.lead();
    try r.out.writeAll(prefix);
    r.col = indent;
    r.hang = indent;
    r.st = .{};
    r.prev = .space;
    try r.restyle(r.st);
    var copy: [64]u8 = undefined;
    const tail = copy[0 .. h.len - skip];
    @memcpy(tail, h[skip..]);
    r.hn = 0;
    var i: usize = 0;
    while (i < tail.len) {
        const n = text.cpNext(tail, i) - i;
        try r.inl(tail[i..][0..n]);
        i += n;
    }
}

pub fn openFence(r: *Renderer) !void {
    try r.space(true);
    r.hl = .{};
    r.picture = std.ascii.eqlIgnoreCase(r.lang[0..r.langn], "mermaid");
}

pub fn closeFence(r: *Renderer) !void {
    r.fence = 0;
    r.ccol = null;
    if (r.picture) try r.drawPicture();
    r.gap = true;
}

/// The start of a row of the block: set in.
pub fn codeRow(r: *Renderer) !void {
    if (r.flows) try r.out.print("{f}", .{Flow{ .own = r.margin + 2, .hang = r.margin + 2, .cut = true }});
    r.mark = "";
    try r.out.splatByteAll(' ', r.margin + 2);
    r.ccol = 0;
}

pub fn codeFeed(r: *Renderer, s: []const u8) !void {
    if (r.cbn + s.len > r.codebuf.len) {
        const n = r.cbn;
        r.cbn = 0;
        try r.codeLine(r.codebuf[0..n], false);
    }
    @memcpy(r.codebuf[r.cbn..][0..s.len], s);
    r.cbn += s.len;
}

pub fn codeLine(r: *Renderer, line: []const u8, ends: bool) !void {
    if (r.picture) return r.pictureLine(line, ends);
    if (r.ccol == null) try r.codeRow();
    var it: code.Iterator = .{ .line = line, .lang = .of(r.lang[0..r.langn]), .th = r.th, .state = r.hl };
    const wide = r.room() -| 2;
    while (it.next()) |p| {
        try r.out.writeAll(p.style);
        var i: usize = 0;
        while (i < p.s.len) {
            const j = text.next(p.s, i);
            const tab = p.s[i] == '\t';
            const w = if (tab) 4 - r.ccol.? % 4 else text.seqWidth(p.s[i..j]);
            if (!r.flows and r.ccol.? + w > wide) {
                try r.out.writeAll(reset ++ "\n");
                try r.codeRow();
                try r.out.writeAll(p.style);
            }
            if (tab) try r.out.splatByteAll(' ', w) else try r.out.writeAll(p.s[i..j]);
            r.ccol.? += w;
            i = j;
        }
        if (p.style.len > 0) try r.out.writeAll(reset);
    }
    r.hl = it.state;
    if (!ends) return;
    r.hl.endLine();
    try r.out.writeAll(reset ++ "\n");
    r.ccol = null;
}

pub fn drawTable(r: *Renderer) !void {
    if (r.table.items.len == 0) return;
    var arena: std.heap.ArenaAllocator = .init(r.gpa);
    defer arena.deinit();
    const rows = try table.draw(arena.allocator(), r.table.items, r.room(), r.th);
    if (rows.len > 0) {
        try r.space(true);
        try r.drawn(r.table.items, rows);
    }
    r.table.clearRetainingCapacity();
}

/// Rows that were made for this width, and their source.
pub fn drawn(r: *Renderer, src: []const u8, rows: []const []const u8) !void {
    r.gap = true;
    r.mark = "";
    try r.blockBegins(src);
    for (rows) |l| {
        if (l.len > 0) {
            if (r.flows) try r.out.print("{f}", .{Flow{ .own = r.margin, .hang = r.margin, .cut = true }});
            try r.out.splatByteAll(' ', r.margin);
            try r.out.writeAll(l);
        }
        try r.out.writeAll("\n");
    }
    try r.blockEnds();
}

/// A line of a picture's source. It is drawn once, when all of it is there; until then a line says
/// what it will be.
pub fn pictureLine(r: *Renderer, line: []const u8, ends: bool) !void {
    try r.table.appendSlice(r.gpa, line);
    if (ends) try r.table.append(r.gpa, '\n');
    if (!ends or !r.flows or r.redrawn or r.waiting) return;
    const what = mermaid.coming(line) orelse return;
    r.waiting = true;
    try r.out.print(waits ++ "{f}", .{Flow{ .own = r.margin, .hang = r.margin }});
    try r.out.splatByteAll(' ', r.margin);
    try r.out.print(dim ++ "Drawing {s}" ++ reset ++ "\n" ++ Screen.block ++ "\x07", .{what});
}

pub fn drawPicture(r: *Renderer) !void {
    r.picture = false;
    if (r.waiting) try r.out.writeAll(waited);
    r.waiting = false;
    var arena: std.heap.ArenaAllocator = .init(r.gpa);
    defer arena.deinit();
    const src = try arena.allocator().dupe(u8, r.table.items);
    r.table.clearRetainingCapacity();
    const whole = try std.fmt.allocPrint(arena.allocator(), "```mermaid\n{s}{s}", .{ src, if (r.cut) "" else "```" });
    if (try mermaid.draw(arena.allocator(), src, r.room(), r.th)) |rows| {
        if (!r.cut) return r.drawn(whole, rows);
        const said = try mermaid.quiet(arena.allocator(), "It broke off here: something may be missing.", r.room());
        return r.drawn(whole, try std.mem.concat(arena.allocator(), []const u8, &.{ rows, &.{""}, said }));
    }
    try r.blockBegins(whole);
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, src, "\n"), '\n');
    while (it.next()) |l| try r.codeLine(l, true);
    try r.blockEnds();
}

/// `s` drawn at `w` columns as `init` says, line by line.
pub fn lines(a: std.mem.Allocator, s: []const u8, w: usize, init: Renderer) Error![]const []const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var r = init;
    r.out = &out.writer;
    r.width = w;
    r.gpa = a;
    try r.feed(s);
    try r.finish();
    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out.written(), "\n"), '\n');
    while (it.next()) |l| try list.append(a, l);
    return list.items;
}

/// Columns of drawn text: its escapes take none.
pub fn shown(s: []const u8) usize {
    var w: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b) {
            i = (std.mem.indexOfScalarPos(u8, s, i, 'm') orelse s.len - 1) + 1;
            continue;
        }
        const j = text.next(s, i);
        w += text.seqWidth(s[i..j]);
        i = j;
    }
    return w;
}
