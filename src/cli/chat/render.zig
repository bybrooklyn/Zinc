//! Streaming Markdown: headings, bold, italic, code, links, lists, quotes, tables and code
//! blocks, word-wrapped at the terminal width. Works a codepoint at a time, so how the text
//! is split into tokens never changes the output (a code line and a table show once whole).
//! Without color it drops control bytes and passes the rest through.
const std = @import("std");
const text = @import("text.zig");
const code = @import("highlight.zig");
const theme = @import("theme.zig");
const Flow = @import("screen.zig").Flow;
const Screen = @import("screen.zig").Screen;
const Places = @import("places.zig").Places;

const reset = theme.reset;
const dim = theme.dim;
const no_tones: theme.Theme = .{};

/// What is on at a place in a line.
const Style = struct {
    bold: bool = false,
    ital: bool = false,
    strike: bool = false,
    code: bool = false, // between backticks. That alone looks like all the rest
    file: bool = false, // a file or folder that a click opens
    cmd: bool = false, // a command that the user is meant to run
    link: bool = false,
    url: bool = false,
};

pub const Error = std.mem.Allocator.Error || std.Io.Writer.Error;

pub const Renderer = struct {
    out: *std.Io.Writer,
    color: bool = true,
    /// columns the text may take, the margin among them
    width: usize = 80,
    /// blank columns at the left
    margin: usize = 0,
    /// stands in the margin of the first line, when that is prose
    mark: []const u8 = "",
    mark_look: []const u8 = "", // its colour; "": the terminal's own
    /// false: plain wrapped text in `base` style (thinking), no Markdown
    markdown: bool = true,
    /// a table's cell: no blocks, only what stands in a line
    cell: bool = false,
    /// lines go out whole, each with how it goes on: the chat's own screen wraps them (screen.zig)
    flows: bool = false,
    redrawn: bool = false, // ... and this is one of its tables, for a window of another size
    base: []const u8 = "",
    th: *const theme.Theme = &no_tones,
    after_h: bool = false, // the block before was a heading
    is_h: bool = false,
    gpa: std.mem.Allocator = std.heap.page_allocator,

    u: [4]u8 = undefined,
    un: usize = 0,
    head: [64]u8 = undefined,
    hn: usize = 0,
    line_start: bool = true,
    kind: enum { para, code, table } = .para,
    /// something was drawn; a blank line stands before what comes next
    any: bool = false,
    gap: bool = false,

    fence: usize = 0, // its backticks, or tildes (`fence_c`); 0: no code block
    fence_c: u8 = '`',
    skip: bool = false, // the rest of the fence's own line
    fence_sp: usize = 0,
    lang: [32]u8 = undefined,
    langn: usize = 0,
    codebuf: [1024]u8 = undefined,
    cbn: usize = 0,
    ccol: ?usize = null, // columns of the code row drawn so far
    table: std.ArrayList(u8) = .empty,

    line_style: []const u8 = "",
    st: Style = .{},
    ticks: usize = 0, // the backticks that opened the code
    /// The code word being read: what it is shows at its end (`named`).
    span: [600]u8 = undefined,
    sn: usize = 0,
    held: bool = false,
    files: ?*const Places = null, // where the files are that it can name; null: none is looked for
    before: [160]u8 = undefined, // the last of the text, and where in it a command for the user ended
    bn: usize = 0,
    cmd_at: ?usize = null,
    run_c: u8 = 0, // markers read, until what follows tells their meaning
    run_n: usize = 0,
    esc: bool = false,
    prev: enum { space, punct, word } = .space,
    link: [600]u8 = undefined,
    ln: usize = 0,
    in: enum { none, label, mid, url, off } = .none,

    word: [320]u8 = undefined,
    wn: usize = 0,
    ww: usize = 0,
    at: usize = 0, // its last character, and the columns of that
    aw: usize = 0,
    wst: Style = .{}, // the style the word starts in
    spaces: usize = 0,
    col: usize = 0,
    quoted: bool = false,
    hang: usize = 0, // where a wrapped line starts

    pub fn feed(r: *Renderer, bytes: []const u8) Error!void {
        if (!r.color) return r.pass(bytes);
        for (bytes) |b| {
            if (control(b)) continue;
            if (r.un == 0 and b < 0x80) {
                try r.cp(&.{b});
                continue;
            }
            if (r.un > 0 and b & 0xc0 != 0x80) r.un = 0; // broken sequence: drop it
            r.u[r.un] = b;
            r.un += 1;
            if (r.un >= text.seqLen(r.u[0])) {
                const n = r.un;
                r.un = 0;
                if ((n == 2 and r.u[0] == 0xc2 and text.c1(r.u[1])) or text.turns(r.u[0..n])) continue;
                try r.cp(r.u[0..n]);
            }
        }
    }

    fn pass(r: *Renderer, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        r.line_start = bytes[bytes.len - 1] == '\n';
        var from: usize = 0; // written up to here
        for (bytes, 0..) |b, i| {
            if (r.un > 0) { // held until it is whole: a C1 control and a sign that turns the text are dropped
                r.u[r.un] = b;
                r.un += 1;
                const c = r.u[0..r.un];
                from = i + 1;
                if (c.len == 2 and c[0] == 0xe2 and (b == 0x80 or b == 0x81)) continue;
                r.un = 0;
                if ((c.len == 2 and c[0] == 0xc2 and text.c1(b)) or text.turns(c)) continue;
                try r.out.writeAll(c[0 .. c.len - 1]);
                from = i; // (it can begin the next one)
            }
            const holds = b == 0xc2 or b == 0xe2;
            if (!holds and !control(b)) continue;
            try r.out.writeAll(bytes[from..i]);
            from = i + 1;
            if (holds) {
                r.u[0] = b;
                r.un = 1;
            }
        }
        return r.out.writeAll(bytes[from..]);
    }

    /// ESC, CR and the other controls but newline and tab: model text (steered by a web
    /// page) must not drive the terminal (OSC 52 clipboard, title, overwrites).
    fn control(b: u8) bool {
        return (b < 0x20 and b != '\n' and b != '\t') or b == 0x7f;
    }

    /// End of the stream: draw what is held, reset styles, end the line.
    pub fn finish(r: *Renderer) Error!void {
        if (!r.color) {
            r.un = 0; // a character that did not end: dropped
            if (!r.line_start) try r.out.writeAll("\n");
            r.line_start = true;
            return;
        }
        if (r.line_start and r.hn > 0) try r.decide(true);
        if (!r.line_start) try r.endLine();
        try r.drawTable();
        if (r.fence > 0) try r.closeFence();
        r.table.deinit(r.gpa);
        r.table = .empty;
    }

    fn cp(r: *Renderer, s: []const u8) !void {
        if (r.skip) {
            r.skip = s[0] != '\n';
            return;
        }
        if (r.line_start) {
            if (s[0] == '\n') {
                if (r.hn > 0) {
                    try r.decide(true);
                    return if (r.line_start) {} else r.endLine(); // a fence or a rule is drawn whole
                }
                if (r.fence > 0) return r.codeLine("", true);
                try r.drawTable();
                r.gap = true;
                return;
            }
            if (r.hn + s.len > r.head.len) { // undecided this long: plain text
                const was = r.fence;
                try r.decide(true);
                r.skip = r.fence != was;
                if (r.line_start and !r.skip) try r.start(r.head[0..r.hn], 0, "", "", 0);
                return r.cp(s);
            }
            @memcpy(r.head[r.hn..][0..s.len], s);
            r.hn += s.len;
            return r.decide(false);
        }
        if (s[0] == '\n') return r.endLine();
        switch (r.kind) {
            .code => try r.codeFeed(s),
            .table => try r.table.appendSlice(r.gpa, s),
            .para => try r.inl(s),
        }
    }

    /// A blank line before what comes, when one is due (never at the top).
    fn space(r: *Renderer, want: bool) !void {
        // (a heading stands right on its text, also where the source has a blank line)
        if (r.any and (r.gap or want) and (!r.after_h or r.is_h)) try r.out.writeAll("\n");
        r.after_h = false;
        r.any = true;
        r.gap = false;
    }

    /// Classify the line from its first bytes once they say enough (or the line ended).
    fn decide(r: *Renderer, complete: bool) !void {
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
                try r.drawTable();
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
    fn blockBegins(r: *Renderer, src: []const u8) !void {
        if (r.flows and !r.redrawn) try r.out.print(Screen.block ++ ";{d};{s}\x07", .{ r.margin, src });
    }

    fn blockEnds(r: *Renderer) !void {
        if (r.flows and !r.redrawn) try r.out.writeAll(Screen.block ++ "\x07");
    }

    /// Columns a line has.
    fn room(r: *const Renderer) usize {
        return @max(r.width -| r.margin, 1);
    }

    /// The margin of a line of prose, with the mark in the first one.
    fn lead(r: *Renderer) !void {
        const n = text.width(r.mark);
        if (n > 0) try r.out.print("{s}{s}{s}", .{ r.mark_look, r.mark, if (r.mark_look.len > 0) reset else "" });
        r.mark = "";
        try r.out.splatByteAll(' ', r.margin -| n);
    }

    /// Write the line's prefix, then the head bytes after the marker as ordinary text.
    fn start(r: *Renderer, h: []const u8, skip: usize, prefix: []const u8, look: []const u8, indent: usize) !void {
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

    // ---- code blocks ----

    fn openFence(r: *Renderer) !void {
        try r.space(true);
    }

    fn closeFence(r: *Renderer) !void {
        r.fence = 0;
        r.ccol = null;
        r.gap = true;
    }

    /// The start of a row of the block: set in.
    fn codeRow(r: *Renderer) !void {
        if (r.flows) try r.out.print("{f}", .{Flow{ .own = r.margin + 2, .hang = r.margin + 2, .cut = true }});
        r.mark = "";
        try r.out.splatByteAll(' ', r.margin + 2);
        r.ccol = 0;
    }

    fn codeFeed(r: *Renderer, s: []const u8) !void {
        if (r.cbn + s.len > r.codebuf.len) {
            const n = r.cbn;
            r.cbn = 0;
            try r.codeLine(r.codebuf[0..n], false);
        }
        @memcpy(r.codebuf[r.cbn..][0..s.len], s);
        r.cbn += s.len;
    }

    fn codeLine(r: *Renderer, line: []const u8, ends: bool) !void {
        if (r.ccol == null) try r.codeRow();
        var it: code.Iterator = .{ .line = line, .lang = .of(r.lang[0..r.langn]) };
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
        if (!ends) return;
        try r.out.writeAll(reset ++ "\n");
        r.ccol = null;
    }

    // ---- tables ----

    const max_cols = 40;

    /// The rows read, in columns as wide as they need; the widest give way to the width,
    /// their text wrapped.
    fn drawTable(r: *Renderer) !void {
        if (r.table.items.len == 0) return;
        var arena_state = std.heap.ArenaAllocator.init(r.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const src = try a.dupe(u8, r.table.items);
        r.table.clearRetainingCapacity();
        const Row = [max_cols][]const u8;
        var rows: std.ArrayList(Row) = .empty;
        var right: [max_cols]bool = @splat(false);
        var cols: usize = 0;
        var header = false;
        var src_rows = std.mem.splitScalar(u8, std.mem.trimEnd(u8, src, "\n"), '\n');
        while (src_rows.next()) |l| {
            var row: Row = @splat("");
            const n = split(std.mem.trim(u8, l, " \t"), &row);
            if (rows.items.len == 1 and rule(row[0..n])) {
                header = true;
                for (row[0..n], right[0..n]) |c, *x| x.* = c[c.len - 1] == ':' and c[0] != ':';
                continue;
            }
            cols = @max(cols, n);
            try rows.append(a, row);
        }
        if (cols == 0) return;
        var w: [max_cols]usize = @splat(1);
        for (rows.items) |row| for (row[0..cols], w[0..cols]) |c, *x| {
            for (try r.cellLines(a, c, 4096, false)) |l| x.* = @max(x.*, shown(l));
        };
        const gaps = 3 * (cols - 1);
        const avail = r.room() -| gaps;
        var sum: usize = 0;
        for (w[0..cols]) |x| sum += x;
        while (sum > avail) : (sum -= 1) {
            const at = std.mem.indexOfMax(usize, w[0..cols]);
            if (w[at] <= 4) break;
            w[at] -= 1;
        }
        try r.space(true);
        r.gap = true;
        r.mark = "";
        try r.blockBegins(src);
        const flow: Flow = .{ .own = r.margin, .hang = r.margin, .cut = true };
        if (sum > avail) { // more columns than there is width for: as it came
            for (rows.items) |row| {
                if (r.flows) try r.out.print("{f}", .{flow});
                try r.out.splatByteAll(' ', r.margin);
                for (row[0..cols], 0..) |c, i| try r.out.print("{s}{s}", .{ if (i > 0) " | " else "", c });
                try r.out.writeAll("\n");
            }
            return r.blockEnds();
        }
        var tall = false;
        const drawn = try a.alloc([max_cols][]const []const u8, rows.items.len);
        for (rows.items, drawn, 0..) |row, *d, k| for (row[0..cols], d[0..cols], w[0..cols]) |c, *x, cw| {
            x.* = try r.cellLines(a, c, cw, header and k == 0);
            if (x.len > 1) tall = true;
        };
        for (drawn, 0..) |d, k| {
            if (tall and k > 0 and !(header and k == 1)) try r.out.writeAll("\n");
            var high: usize = 1;
            for (d[0..cols]) |x| high = @max(high, x.len);
            for (0..high) |y| {
                if (r.flows) try r.out.print("{f}", .{flow});
                try r.out.splatByteAll(' ', r.margin);
                var owed: usize = 0; // spaces, once something stands after them
                for (d[0..cols], w[0..cols], right[0..cols]) |x, cw, rt| {
                    const l = if (y < x.len) x[y] else "";
                    const pad = cw -| shown(l);
                    if (shown(l) > 0) {
                        try r.out.splatByteAll(' ', owed + if (rt) pad else 0);
                        try r.out.writeAll(l);
                        owed = if (rt) 0 else pad;
                    } else owed += cw;
                    owed += 3;
                }
                try r.out.writeAll("\n");
            }
            if (header and k == 0) {
                if (r.flows) try r.out.print("{f}", .{flow});
                try r.out.splatByteAll(' ', r.margin);
                try r.out.writeAll(r.th.rule.seq());
                for (w[0..cols], 0..) |cw, i| {
                    if (i > 0) try r.out.writeAll("   ");
                    try r.out.splatBytesAll("─", cw);
                }
                try r.out.writeAll(reset ++ "\n");
            }
        }
        try r.blockEnds();
    }

    /// The cells of "| a | b |"; "\|" and a bar in backticks are text. What is more than there are
    /// columns for stands in the last one.
    fn split(l: []const u8, row: *[max_cols][]const u8) usize {
        var n: usize = 0;
        var from: usize = 1;
        var i: usize = 1;
        var tick = false;
        while (i <= l.len) : (i += 1) {
            if (i < l.len and l[i] == '`') tick = !tick;
            if (i < l.len and (l[i] != '|' or tick or l[i - 1] == '\\')) continue;
            const c = std.mem.trim(u8, l[@min(from, i)..i], " \t");
            if (i == l.len and c.len == 0) break;
            if (n < row.len) {
                row[n] = c;
                n += 1;
            } else row[n - 1] = l[@intFromPtr(row[n - 1].ptr) - @intFromPtr(l.ptr) .. i];
            from = i + 1;
        }
        return n;
    }

    fn rule(cells: []const []const u8) bool {
        for (cells) |c| if (c.len == 0 or std.mem.indexOfNone(u8, c, "-:| ") != null) return false;
        return cells.len > 0;
    }

    fn cellLines(r: *const Renderer, a: std.mem.Allocator, s: []const u8, w: usize, head: bool) Error![]const []const u8 {
        return lines(a, s, w, .{ .out = undefined, .cell = true, .th = r.th, .base = if (head) theme.bold else "" });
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
    fn shown(s: []const u8) usize {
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

    // ---- what stands in a line ----

    fn inl(r: *Renderer, s: []const u8) std.Io.Writer.Error!void {
        if (!r.markdown) return r.put(s);
        if (r.in != .none and r.in != .off) return r.linkFeed(s);
        if (r.run_n > 0) {
            if (s[0] == r.run_c) {
                r.run_n += 1;
                return;
            }
            try r.marks(s[0]);
        }
        if (r.esc) {
            r.esc = false;
            if (std.ascii.isPrint(s[0]) and !std.ascii.isAlphanumeric(s[0]) and s[0] != ' ') return r.put(s);
            try r.put("\\");
        }
        if (!r.st.code) switch (s[0]) {
            '\\' => {
                r.esc = true;
                return;
            },
            '[' => if (r.in == .none) {
                r.in = .label;
                r.ln = 0;
                return r.hold(s);
            },
            else => {},
        };
        if (r.st.code and s[0] != '`') return r.lit(s);
        if (s[0] == '`' or (!r.st.code and std.mem.indexOfScalar(u8, "*_~", s[0]) != null)) {
            r.run_c = s[0];
            r.run_n = 1;
            return;
        }
        try r.put(s);
    }

    /// Whether markers open or close a style is told by what stands on both sides.
    fn marks(r: *Renderer, next: u8) !void {
        const c = r.run_c;
        const n = r.run_n;
        r.run_n = 0;
        const next_word = std.ascii.isAlphanumeric(next) or next >= 0x80;
        const next_space = std.mem.indexOfScalar(u8, " \n\t,.;:)!?", next) != null;
        var was = r.st;
        if (c == '`') {
            if (r.st.code and n == r.ticks) {
                r.st.code = false;
                return r.named();
            }
            if (r.st.code or next == '\n') { // text after all
                for (0..n) |_| try r.lit("`");
                return;
            }
            r.st.code = true;
            r.ticks = n;
            r.held = true;
            r.sn = 0;
            return;
        } else {
            const closes = r.prev != .space and (c != '_' or !next_word);
            const opens = !next_space and (r.prev != .word or (c == '*' and n > 1));
            if (c == '~') {
                if (n == 2 and (if (r.st.strike) closes else opens)) r.st.strike = !r.st.strike;
            } else if (n <= 3) {
                const b = n >= 2;
                const i = n != 2;
                const on = (!b or r.st.bold) and (!i or r.st.ital);
                if (if (on) closes else opens) {
                    if (b) r.st.bold = !on;
                    if (i) r.st.ital = !on;
                }
            }
        }
        if (std.meta.eql(was, r.st)) { // text after all
            for (0..n) |_| try r.put(&.{c});
            return;
        }
        std.mem.swap(Style, &was, &r.st); // the word so far keeps its own style
        if (r.wn == 0) r.wst = was;
        r.st = was;
        try r.styleToWord();
    }

    /// A character between backticks.
    fn lit(r: *Renderer, s: []const u8) std.Io.Writer.Error!void {
        if (!r.held) return r.put(s);
        if (r.sn + s.len > r.span.len) {
            try r.letGo();
            return r.put(s);
        }
        @memcpy(r.span[r.sn..][0..s.len], s);
        r.sn += s.len;
    }

    /// What was held of a code word is text.
    fn letGo(r: *Renderer) std.Io.Writer.Error!void {
        r.held = false;
        var i: usize = 0;
        while (i < r.sn) {
            const j = text.cpNext(r.span[0..r.sn], i);
            try r.put(r.span[i..j]);
            i = j;
        }
        r.sn = 0;
    }

    /// The code word is whole: blue when a click opens it, bold when it is there to be run.
    fn named(r: *Renderer) std.Io.Writer.Error!void {
        if (!r.held) return;
        const s = r.span[0..r.sn];
        if (!r.cell) if (r.files) |f| {
            var ar: std.heap.ArenaAllocator = .init(r.gpa);
            defer ar.deinit();
            r.st.file = @import("opens.zig").clickable(ar.allocator(), f, s) catch false;
        };
        r.st.cmd = !r.cell and !r.st.file and @import("meant.zig").toRun(r.before[0..r.bn], r.cmd_at, s);
        const cmd = r.st.cmd;
        if (!cmd and !r.st.file) return r.letGo();
        if (r.wn == 0) r.wst = r.st;
        try r.styleToWord();
        try r.letGo();
        r.st.cmd = false;
        r.st.file = false;
        if (r.wn == 0) r.wst = r.st;
        try r.styleToWord();
        if (cmd) r.cmd_at = r.bn;
    }

    /// The last of the text is kept: it says what a code word behind it is there for.
    fn note(r: *Renderer, s: []const u8) void {
        if (r.cell or !r.markdown) return;
        if (r.bn + s.len > r.before.len) {
            const half = text.cpNext(r.before[0..r.bn], r.before.len / 2);
            std.mem.copyForwards(u8, r.before[0 .. r.bn - half], r.before[half..r.bn]);
            r.bn -= half;
            r.cmd_at = if (r.cmd_at) |i| std.math.sub(usize, i, half) catch null else null;
        }
        @memcpy(r.before[r.bn..][0..s.len], s);
        r.bn += s.len;
    }

    fn hold(r: *Renderer, s: []const u8) std.Io.Writer.Error!void {
        if (r.ln + s.len > r.link.len) {
            try r.unhold();
            return r.inl(s);
        }
        @memcpy(r.link[r.ln..][0..s.len], s);
        r.ln += s.len;
    }

    /// Not a link: what was held is text.
    fn unhold(r: *Renderer) std.Io.Writer.Error!void {
        const n = r.ln;
        r.ln = 0;
        r.in = .off;
        try r.again(r.link[0..n]);
        r.in = .none;
    }

    fn again(r: *Renderer, s: []const u8) std.Io.Writer.Error!void {
        var i: usize = 0;
        while (i < s.len) {
            const j = text.cpNext(s, i);
            try r.inl(s[i..j]);
            i = j;
        }
    }

    /// "[label](address)": the label underlined, then the address, so nothing hides behind it.
    fn linkFeed(r: *Renderer, s: []const u8) std.Io.Writer.Error!void {
        switch (r.in) {
            .label => {
                if (s[0] == '[') {
                    try r.unhold();
                    return r.inl(s);
                }
                if (s[0] == ']') r.in = .mid;
                return r.hold(s);
            },
            .mid => {
                if (s[0] != '(') {
                    try r.unhold();
                    return r.inl(s);
                }
                r.in = .url;
                return r.hold(s);
            },
            else => {
                if (s[0] == ' ' or s[0] != ')') return r.hold(s);
                const all = r.link[0..r.ln];
                const mid = std.mem.indexOf(u8, all, "](") orelse return r.unhold();
                const label = all[1..mid];
                const url = all[mid + 2 ..];
                r.ln = 0;
                r.in = .off;
                r.st.link = true;
                try r.styleToWord();
                try r.again(label);
                if (r.run_n > 0) try r.marks(' ');
                r.st.link = false;
                try r.styleToWord();
                const file = std.mem.indexOfScalar(u8, url, ':') == null and std.mem.endsWith(u8, url, std.mem.trim(u8, label, "`"));
                if (!file and !std.mem.eql(u8, label, url)) {
                    try r.put(" ");
                    r.st.url = true;
                    try r.styleToWord();
                    try r.put("(");
                    var i: usize = 0;
                    while (i < url.len) {
                        const j = text.cpNext(url, i);
                        try r.put(url[i..j]);
                        i = j;
                    }
                    try r.put(")");
                    r.st.url = false;
                    try r.styleToWord();
                }
                r.in = .none;
            },
        }
    }

    fn put(r: *Renderer, s: []const u8) std.Io.Writer.Error!void {
        r.note(s);
        if (s[0] == ' ' or s[0] == '\t') {
            try r.flushWord();
            r.spaces += 1;
            r.prev = .space;
            return;
        }
        r.prev = if (std.ascii.isAlphanumeric(s[0]) or s[0] >= 0x80) .word else .punct;
        try r.wordAdd(s);
    }

    fn seq(r: *const Renderer, st: Style, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "{s}{s}{s}{s}{s}{s}{s}{s}{s}", .{
            reset,                                     r.base,                            r.line_style,
            if (st.bold or st.cmd) theme.bold else "", if (st.ital) theme.italic else "", if (st.strike) theme.struck else "",
            if (st.link) theme.link else "",           if (st.url) dim else "",           if (st.file) theme.code else "",
        }) catch reset;
    }

    fn restyle(r: *Renderer, st: Style) !void {
        var buf: [128]u8 = undefined;
        try r.out.writeAll(r.seq(st, &buf));
    }

    fn styleToWord(r: *Renderer) !void {
        var buf: [128]u8 = undefined;
        const q = r.seq(r.st, &buf);
        if (r.wn + q.len > r.word.len) try r.flushWord();
        @memcpy(r.word[r.wn..][0..q.len], q);
        r.wn += q.len;
        r.at = r.wn;
    }

    /// One codepoint more. A mark or a joiner belongs to the letter or emoji before it.
    fn wordAdd(r: *Renderer, s: []const u8) std.Io.Writer.Error!void {
        if (r.wn + s.len > r.word.len) try r.flushWord();
        if (s[0] >= 0x80 and r.at < r.wn) {
            @memcpy(r.word[r.wn..][0..s.len], s);
            const both = r.word[r.at .. r.wn + s.len];
            if (text.next(both, 0) == both.len) {
                r.wn += s.len;
                const w = text.seqWidth(both);
                r.ww = r.ww - r.aw + w;
                r.aw = w;
                if (r.at == 0 or both.len > 128 or r.ww <= r.room() -| r.hang) return;
                // it grew past the edge (⚠ became ⚠️): what is before it goes first
                var last: [128]u8 = undefined;
                const n = both.len;
                @memcpy(last[0..n], both);
                r.wn = r.at;
                r.ww -= w;
                try r.flushWord();
                @memcpy(r.word[0..n], last[0..n]);
                r.wst = r.st;
                r.wn = n;
                r.ww = w;
                return;
            }
        }
        const w = text.seqWidth(s);
        if (r.ww > 0 and r.ww + w > r.room() -| r.hang) try r.flushWord(); // wider than a line: break it
        if (r.wn == 0) r.wst = r.st;
        r.at = r.wn;
        r.aw = w;
        @memcpy(r.word[r.wn..][0..s.len], s);
        r.wn += s.len;
        r.ww += w;
    }

    fn flushWord(r: *Renderer) std.Io.Writer.Error!void {
        if (r.wn == 0) return;
        if (!r.flows and r.ww > 0 and r.col > r.hang and r.col + r.spaces + r.ww > r.room()) {
            try r.out.writeAll(reset ++ "\n");
            try r.out.splatByteAll(' ', r.margin);
            try r.out.splatByteAll(' ', r.hang);
            try r.restyle(r.wst);
            r.col = r.hang;
        } else if (r.spaces > 0) {
            const fits = r.flows or r.col + r.spaces + r.ww <= r.room();
            if (!fits and r.ww == 0) { // (colours alone: the spaces wait for the word, which goes to the next row)
                try r.out.writeAll(r.word[0..r.wn]);
                r.wn = 0;
                r.at = 0;
                return;
            }
            if (fits) try r.out.splatByteAll(' ', r.spaces); // (else: before a word that takes all of the row)
            if (fits) r.col += r.spaces;
        }
        r.spaces = 0;
        try r.out.writeAll(r.word[0..r.wn]);
        r.col += r.ww;
        r.wn = 0;
        r.ww = 0;
        r.at = 0;
    }

    fn endLine(r: *Renderer) !void {
        switch (r.kind) {
            .code => {
                const n = r.cbn;
                r.cbn = 0;
                try r.codeLine(r.codebuf[0..n], true);
            },
            .table => try r.table.append(r.gpa, '\n'),
            .para => {
                if (r.in != .none) try r.unhold();
                if (r.run_n > 0) try r.marks('\n');
                if (r.held) try r.letGo();
                if (r.esc) try r.put("\\");
                try r.flushWord();
                r.note("\n");
                try r.out.writeAll(reset ++ "\n");
            },
        }
        r.esc = false;
        r.st = .{};
        r.quoted = false;
        r.spaces = 0;
        r.col = 0;
        r.line_start = true;
        r.line_style = "";
        r.kind = .para;
        r.hn = 0;
    }
};

fn renderAs(a: std.mem.Allocator, src: []const u8, chunk: usize, init: Renderer) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    var r = init;
    r.out = &out.writer;
    r.gpa = a;
    var i: usize = 0;
    while (i < src.len) : (i += chunk) try r.feed(src[i..@min(src.len, i + chunk)]);
    try r.finish();
    return out.toOwnedSlice();
}

fn renderChunks(a: std.mem.Allocator, src: []const u8, chunk: usize, color: bool) ![]u8 {
    return renderAs(a, src, chunk, .{ .out = undefined, .color = color, .width = 24 });
}

/// What `src` looks like at `width`, without its escapes.
fn seen(a: std.mem.Allocator, src: []const u8, width: usize) ![]u8 {
    const out = try renderAs(a, src, 3, .{ .out = undefined, .width = width });
    defer a.free(out);
    return visible(a, out);
}

fn visible(a: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b) {
            i += 2; // ESC [
            while (i < s.len and !std.ascii.isAlphabetic(s[i])) i += 1;
            i += 1;
            continue;
        }
        try out.append(a, s[i]);
        i += 1;
    }
    return out.toOwnedSlice(a);
}

fn expectSeen(want: []const u8, src: []const u8, width: usize) !void {
    const a = std.testing.allocator;
    const got = try seen(a, src, width);
    defer a.free(got);
    try std.testing.expectEqualStrings(want, got);
}

const sample =
    "# Título\nSome **bold** and `côde` text that is *long* enough to wrap twice here.\n" ++
    "- one 日本語\n12. two\n> quoted line that goes on and on\n```zig\nconst x = \"**no bold**\";\n```\n* * end*\n" ++
    "| a | `b|c` |\n|---|--:|\n| 1 | [x](http://y.z) |\nafter \\*this\\* 2*3 snake_case ~~no~~\n\n\n---\n- [x] done\n";

test "output does not depend on how the stream is split, UTF-8 included" {
    const a = std.testing.allocator;
    const whole = try renderChunks(a, sample, sample.len, true);
    defer a.free(whole);
    for ([_]usize{ 1, 2, 3, 5, 7 }) |n| {
        const got = try renderChunks(a, sample, n, true);
        defer a.free(got);
        try std.testing.expectEqualStrings(whole, got);
    }
    try std.testing.expect(std.unicode.utf8ValidateSlice(whole));
}

test "markdown styling, code fences and wrapping" {
    const a = std.testing.allocator;
    const out = try renderChunks(a, sample, 1, true);
    defer a.free(out);
    const vis = try visible(a, out);
    defer a.free(vis);
    for ([_][]const u8{ "\n  const x = \"**no bold**\n  \";\n", "- one 日本語", "12. two", "  quoted line that goes\n  on and on\n", "✓ done", "after *this* 2*3", "snake_case no", "a              b|c\n─   ──────────────\n1   x (http://y.z)\n\nafter" }) |x|
        if (std.mem.indexOf(u8, vis, x) == null) {
            std.debug.print("missing {s} in\n{s}\n", .{ x, vis });
            return error.TestUnexpectedResult;
        };
    for ([_][]const u8{ "**bold**", "```", "# ", "\n\n\n", "](" }) |x| try std.testing.expect(std.mem.indexOf(u8, vis, x) == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[1mbold") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[3mlong") != null);
    var lines = std.mem.splitScalar(u8, vis, '\n');
    while (lines.next()) |l| try std.testing.expect(text.width(l) <= 24);
}

test "emphasis: what is text stays text, and a wrapped word keeps its style" {
    try expectSeen("2 * 3 * 4, a*b, f(*args), x_y_z, ** no **, `\n", "2 * 3 * 4, a*b, f(\\*args), x_y_z, ** no **, `\n", 80);
    try expectSeen("both, one, code *x* and C:\\dir\n", "***both***, _one_, ``code *x*`` and C:\\dir\n", 80);
    try expectSeen("[1] and [a](b\n", "[1] and [a](b\n", 80);
    try expectSeen("a.md, y.z (http://x.w/y.z)\n", "[a.md](docs/a.md), [y.z](http://x.w/y.z)\n", 80);
    const a = std.testing.allocator;
    const out = try renderAs(a, "aaaa **bbbb cccc** d\n", 1, .{ .out = undefined, .width = 9 });
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "\n\x1b[0m\x1b[1mcccc") != null);
}

test "an emoji with its sign, its colour or its family counts as it is drawn" {
    const a = std.testing.allocator;
    const src = "one ⚠️ two ✔️ three 👨‍👩‍👧 four 👍🏽 five ℹ️ six ❤️ seven ▶️ eight ⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️\n";
    for (10..40) |w| {
        const out = try renderAs(a, src, 1, .{ .out = undefined, .width = w });
        defer a.free(out);
        const v = try visible(a, out);
        defer a.free(v);
        var it = std.mem.splitScalar(u8, v, '\n');
        while (it.next()) |l| {
            try std.testing.expect(text.width(l) <= w);
            try std.testing.expect(!std.mem.startsWith(u8, l, "\u{fe0f}") and !std.mem.startsWith(u8, l, "\u{200d}"));
        }
    }
    try expectSeen("a    b\n──   ─\n⚠️   x\nok   y\n", "| a | b |\n|---|---|\n| ⚠️ | x |\n| ok | y |\n", 40);
}

test "long words break at the width; list items wrap with a hanging indent" {
    try expectSeen("see\n" ++ "xxxxxxxxxxxxxxxxxxxxxxxx" ++ "\n" ++ "xxxxxx" ++ " ok\n" ++
        "- a list item that is\n  long enough to wrap\n  - two\n", "see " ++ "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" ++ " ok\n- a list item that is long enough to wrap\n  - two\n", 24);
}

test "code between tildes is code, a fence's long line goes with it, and code in one line is no fence" {
    try expectSeen("a\n\n  # no heading\n  ```\n\nb\n", "a\n~~~python\n# no heading\n```\n~~~\nb\n", 40);
    try expectSeen("  x\n", "```python title=\"a name of a file that is longer than what is looked at.py\"\nx\n```\n", 40);
    try expectSeen("ls -l and no\n", "```ls -l``` and ~~no~~\n", 40);
}

test "a table of many columns loses none" {
    const a = std.testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(a);
    for (0..3) |row| {
        for (0..50) |i| try if (row == 1) src.appendSlice(a, "|-") else src.print(a, "|{d}", .{i});
        try src.appendSlice(a, "|\n");
    }
    const got = try seen(a, src.items, 400);
    defer a.free(got);
    for (0..50) |i| {
        var b: [8]u8 = undefined;
        try std.testing.expect(std.mem.indexOf(u8, got, try std.fmt.bufPrint(&b, "{d}", .{i})) != null);
    }
}

test "one blank line between blocks, none at the top or the end; the margin holds" {
    const a = std.testing.allocator;
    const out = try renderAs(a, "\n\nintro\n# Head\ntext\n\n\n\nmore\n```\ncode\n```\nend\n\n\n", 4, .{ .out = undefined, .width = 40, .margin = 2 });
    defer a.free(out);
    const vis = try visible(a, out);
    defer a.free(vis);
    try std.testing.expectEqualStrings("  intro\n\n  Head\n  text\n\n  more\n\n    code\n\n  end\n", vis);
}

test "a table's columns line up, wrap when they must, and align right" {
    try expectSeen(
        "name                      value\n───────────────────────   ─────\nx                            42\na fairly long cell here      99\n",
        "| name | value |\n| --- | ---: |\n| x | 42 |\n| a fairly long cell here | 99 |\n",
        60,
    );
    try expectSeen(
        "name            value\n─────────────   ─────\nx               42\n\na fairly long   99\ncell here\n\nafter\n",
        "| name | value |\n| --- | --- |\n| x | 42 |\n| a fairly long cell here | 99 |\nafter\n",
        21,
    );
}

test "a code block is set in, has no bar and no label, and long lines stay inside" {
    const a = std.testing.allocator;
    const out = try renderAs(a, "```py\nx = 'aaaaaaaaaaaaaaaaaaaaaaaaaaa'\n\n```\n", 5, .{ .out = undefined, .width = 24, .margin = 2 });
    defer a.free(out);
    var rows = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out, "\n"), '\n');
    var n: usize = 0;
    while (rows.next()) |l| : (n += 1) {
        try std.testing.expect(std.mem.startsWith(u8, l, "    ") and std.mem.indexOf(u8, l, "│") == null);
        const v = try visible(a, l);
        defer a.free(v);
        try std.testing.expect(text.width(v) <= 24);
    }
    try std.testing.expectEqual(@as(usize, 3), n); // two rows for the long line, the empty line
}

test "a code word that a click opens is blue, a command that is there to be run is bold, and no other is anything" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "p/shelf");
    try tmp.dir.writeFile(io, .{ .sub_path = "p/shelf/store.py", .data = "x\n" });
    const root = try tmp.dir.realPathFileAlloc(io, "p", a);
    defer a.free(root);
    const at: Places = .{ .io = io, .root = root, .home = "/nonexistent/home" };
    const src = "# H `shelf/store.py`\nThe check in `shelf/store.py:3` is wrong, `is_late` and **`npm test`** say so,\n`gone/x.py` too. Run `npm run dev` in `shelf/`, then `make -j4 all`.\n\n| h |\n|---|\n| `shelf/store.py` |\n";
    for ([_][3]u8{ .{ 20, 20, 20 }, .{ 250, 250, 250 } }) |bg| for ([_]usize{ 148, 60 }) |cols| for ([_]bool{ false, true }) |flows| {
        const th = theme.from(bg, true);
        const got = try renderAs(a, src, 3, .{ .out = undefined, .width = cols, .th = &th, .files = &at, .flows = flows });
        defer a.free(got);
        errdefer std.debug.print("{s}\n", .{got});
        for ([_][]const u8{ "shelf/store.py", "shelf/store.py:3", "shelf/" }) |w| {
            const want = try std.mem.concat(a, u8, &.{ theme.code, w, theme.reset });
            defer a.free(want);
            try std.testing.expect(std.mem.indexOf(u8, got, want) != null);
        }
        // (each further row of a colour begins with it again: only in rows of 60, and no name here is cut)
        try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, got, theme.code));
        for ([_][]const u8{ theme.bold ++ "npm run", theme.bold ++ "npm test", theme.bold ++ "make -j4" }) |w| try std.testing.expect(std.mem.indexOf(u8, got, w) != null);
        try std.testing.expect(std.mem.indexOf(u8, got, theme.reset ++ "is_late") == null and std.mem.indexOf(u8, got, "wrong, is_late and ") != null);
        // the words are the same as without any of it, however they came in
        const plain = try renderAs(a, src, 5, .{ .out = undefined, .width = cols, .th = &th, .flows = flows });
        defer a.free(plain);
        const v1 = try visible(a, got);
        defer a.free(v1);
        const v2 = try visible(a, plain);
        defer a.free(v2);
        try std.testing.expectEqualStrings(v2, v1);
        try std.testing.expect(std.mem.indexOf(u8, plain, theme.code) == null);
    };
    // one that never ends, one that is longer than what is held, and backticks in it
    try expectSeen("a b c\nd\n", "a `b c\nd\n", 80);
    try expectSeen("x a`b c y\n", "x ``a`b c`` y\n", 80);
    const long = "`" ++ @as([700]u8, @splat('z')) ++ "` y";
    const l = try renderAs(a, long, 7, .{ .out = undefined, .width = 1000, .files = &at });
    defer a.free(l);
    try std.testing.expect(std.mem.indexOf(u8, l, &@as([700]u8, @splat('z'))) != null);
}

test "the first line of prose has the mark in its margin, code and tables have none" {
    const a = std.testing.allocator;
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "one two three four\n\nfive\n", "● one two\n  three\n  four\n\n  five\n" },
        .{ "# H\ntext\n", "● H\n  text\n" },
        .{ "- a\n- b\n", "● - a\n  - b\n" },
        .{ "```\nx\n```\ny\n", "    x\n\n  y\n" },
        .{ "| a |\n|---|\n| b |\n", "  a\n  ─\n  b\n" },
    }) |c| {
        const out = try renderAs(a, c[0], 3, .{ .out = undefined, .width = 11, .margin = 2, .mark = "● " });
        defer a.free(out);
        const v = try visible(a, out);
        defer a.free(v);
        try std.testing.expectEqualStrings(c[1], v);
    }
}

test "a heading stands on its text, and prose takes the width it is given" {
    const a = std.testing.allocator;
    const w = "word word word word word word word word word word ";
    const out = try renderAs(a, "## H\n\ntext\n\n" ++ w ++ w ++ w ++ w ++ "\n", 7, .{ .out = undefined, .width = 150 });
    defer a.free(out);
    const v = try visible(a, out);
    defer a.free(v);
    try std.testing.expect(std.mem.startsWith(u8, v, "H\ntext\n\n"));
    var it = std.mem.splitScalar(u8, v, '\n');
    var most: usize = 0;
    while (it.next()) |l| most = @max(most, text.width(l));
    try std.testing.expect(most > 140 and most <= 150);
}

test "without color the text passes through untouched" {
    const a = std.testing.allocator;
    const out = try renderChunks(a, sample, 3, false);
    defer a.free(out);
    try std.testing.expectEqualStrings(sample, out);
}

test "terminal controls in model text are dropped, with color or without" {
    const a = std.testing.allocator;
    const src = "a\x1b]52;c;ZXZpbA==\x07b\rc\x7f\td\n";
    for ([_]bool{ true, false }) |color| {
        const out = try renderChunks(a, src, 2, color);
        defer a.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, "]52") != null); // the text stays
        try std.testing.expect(std.mem.indexOfAny(u8, out, "\x07\r\x7f") == null);
        if (!color) try std.testing.expect(std.mem.indexOfScalar(u8, out, 0x1b) == null);
    }
}

test "signs that turn the reading direction are dropped: a command must read as what it runs" {
    const a = std.testing.allocator;
    for ([_]bool{ true, false }) |color| for ([_]usize{ 1, 2, 3, 64 }) |chunk| {
        const out = try renderChunks(a, "rm \u{202e}txt.sh \u{2066}x\u{2069} \u{2026}שלום\u{200f}\n", chunk, color);
        defer a.free(out);
        for ([_][]const u8{ "\u{202e}", "\u{2066}", "\u{2069}" }) |x| try std.testing.expect(std.mem.indexOf(u8, out, x) == null);
        try std.testing.expect(std.mem.indexOf(u8, out, "\u{2026}שלום\u{200f}") != null);
    };
}

test "a space at the edge before a change of style is no column too many" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var r: Renderer = .{ .out = &out.writer, .width = 12 };
    try r.feed("one two four `code`\n\n \u{1f600}abcdefghijklmnopqrstuvwxyz\n");
    try r.finish();
    var it = std.mem.splitScalar(u8, out.written(), '\n');
    while (it.next()) |l| try std.testing.expect(Renderer.shown(l) <= 12);
}

test "C1 controls in UTF-8 (OSC, CSI as U+009D, U+009B) are dropped, at any split" {
    const a = std.testing.allocator;
    const src = "x\xc2\x9d52;c;ZXZpbA==\xc2\x9c y\xc2\x9b2J \xc3\xa9\xc2\xa0z\n";
    for ([_]bool{ true, false }) |color| for ([_]usize{ 1, 2, 3, 64 }) |chunk| {
        const out = try renderChunks(a, src, chunk, color);
        defer a.free(out);
        for ([_][]const u8{ "\xc2\x9d", "\xc2\x9c", "\xc2\x9b" }) |c| try std.testing.expect(std.mem.indexOf(u8, out, c) == null);
        try std.testing.expect(std.mem.indexOf(u8, out, "52;c;") != null and std.mem.indexOf(u8, out, "2J") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "\xc3\xa9\xc2\xa0z") != null); // é and NBSP stay
    };
}

fn renderAt(a: std.mem.Allocator, src: []const u8, width: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    var r: Renderer = .{ .out = &out.writer, .width = width, .markdown = false, .base = "\x1b[2;3m" };
    for (src) |b| try r.feed(&.{b});
    try r.finish();
    return out.toOwnedSlice();
}

test "thinking wraps at word boundaries; wide characters and escapes keep the columns" {
    const a = std.testing.allocator;
    const src = "思考は日本語で続きます、とても長い文です。 then English words 🙂🙂 mixed in, " ++
        "an escape \x1b[31mred\x1b[0m and a\rcarriage return, e\u{301}tude.";
    for ([_]usize{ 12, 17, 30 }) |w| {
        const out = try renderAt(a, src, w);
        defer a.free(out);
        // only the renderer's own styles: the model's ESC was dropped
        try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[31m") == null);
        try std.testing.expect(std.mem.indexOfScalar(u8, out, '\r') == null);
        const vis = try visible(a, out);
        defer a.free(vis);
        try std.testing.expect(std.mem.indexOf(u8, vis, "red") != null);
        var lines = std.mem.splitScalar(u8, vis, '\n');
        while (lines.next()) |l| {
            try std.testing.expect(text.width(l) <= w);
            try std.testing.expect(!std.mem.startsWith(u8, l, " ")); // breaks eat the space
        }
    }
}

test "a narrower width takes effect mid-stream" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var r: Renderer = .{ .out = &out.writer, .width = 60, .markdown = false };
    try r.feed("one two three four five six seven eight nine ten\n");
    r.width = 12;
    try r.feed("one two three four five six seven eight nine ten");
    try r.finish();
    const vis = try visible(a, out.written());
    defer a.free(vis);
    var lines = std.mem.splitScalar(u8, vis, '\n');
    var n: usize = 0;
    while (lines.next()) |l| : (n += 1) if (n >= 1) try std.testing.expect(text.width(l) <= 12);
    try std.testing.expect(n >= 6);
}
