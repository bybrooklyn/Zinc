//! The user's message, and what goes on while no word comes.
const std = @import("std");
pub const Renderer = @import("../render.zig").Renderer;
pub const Error = @import("../render.zig").Error;
pub const Sink = @import("../../turn.zig").Sink;
const live = @import("../live.zig");
const term = @import("../term.zig");
pub const text = @import("../text.zig");
const theme = @import("../theme.zig");
pub const Flow = @import("../screen.zig").Flow;
const display = @import("../display.zig");
const Display = display.Display;
const Now = Display.Now;
const tail_rows = Display.tail_rows;
pub const onToolStart = Display.onToolStart;
pub const onToolAll = Display.onToolAll;
pub const onPictures = Display.onPictures;
pub const onTool = Display.onTool;
pub const onDiff = Display.onDiff;
pub const onApproveDecision = Display.onApproveDecision;
pub const onQuestions = Display.onQuestions;
pub const cast = Display.cast;
pub const onStop = Display.onStop;
pub const onProgress = Display.onProgress;
pub const onWaits = Display.onWaits;
pub const onWriting = Display.onWriting;
pub const onWrote = Display.onWrote;
pub const onThinking = Display.onThinking;
pub const onText = Display.onText;

/// What was thought for an answer that is over: it stands there when all of it shows.
pub fn thinks(d: *Display, s: []const u8) !void {
    const t = std.mem.trim(u8, s, " \n\r\t");
    if (!d.show_thinking or t.len == 0) return;
    try d.gap(.thought);
    d.dim = .{ .out = d.out, .color = d.color, .width = d.textWidth(), .margin = d.margin(), .flows = d.flows, .markdown = false, .base = theme.note, .mark = if (d.docked) theme.dot ++ " " else "", .mark_look = theme.dim };
    try d.dim.feed(t);
    try d.dim.finish();
}

/// From now on `w` leads to the rows over the box.
pub fn dock(d: *Display, w: *std.Io.Writer, th: *const theme.Theme) void {
    d.docked = true;
    d.out = w;
    d.th = th;
    d.pics.on = th.pictures;
    d.pics.bg = th.bg orelse .{ 24, 24, 24 };
    d.width = term.width(1);
    d.t0 = std.Io.Timestamp.now(d.io, .awake);
    d.think_start = d.t0;
}

pub fn undock(d: *Display, out: *std.Io.Writer) void {
    d.settle() catch {};
    d.out.flush() catch {};
    d.pics.free(out) catch {};
    d.pics.on = false;
    d.docked = false;
    d.flows = false;
    d.out = out;
    d.th = &.{};
}

pub fn margin(d: *const Display) usize {
    return if (d.docked) 2 else 0;
}

/// Before a line whose text begins `in` columns behind the margin; its further rows do too.
pub fn flow(d: *Display, in: usize, cut: bool) !void {
    return d.flowTo(d.out, in, cut);
}

pub fn flowTo(d: *Display, w: *std.Io.Writer, in: usize, cut: bool) !void {
    if (d.flows) try w.print("{f}", .{Flow{ .own = @max(d.margin() + in, 2), .hang = @max(d.margin() + in, 2), .cut = cut }});
}

pub fn indent(d: *Display) !void {
    try d.out.splatByteAll(' ', d.margin());
}

/// What the user sent through the box. A command stands there with the first thing that comes of
/// it, and not at all when nothing does (a panel that was only looked at).
pub fn sent(d: *Display, line: []const u8) !void {
    if (!d.docked or !isCommand(line)) return d.said(line);
    try d.settle();
    const l = try d.gpa.dupe(u8, line);
    d.gpa.free(d.held);
    d.held = l;
}

pub fn unhold(d: *Display) Error!void {
    const l = d.held;
    if (l.len == 0) return;
    d.held = &.{};
    defer d.gpa.free(l);
    try d.said(l);
}

/// All that was written stands there; a command that nothing came of does not.
pub fn settled(d: *Display) !void {
    try d.settle();
    try d.closeText();
    d.gpa.free(d.held);
    d.held = &.{};
    d.under = null;
    try d.out.flush();
}

pub fn isCommand(l: []const u8) bool {
    return l.len > 1 and l[0] == '/' and l[1] != '/' and std.mem.indexOfScalar(u8, l, '\n') == null;
}

/// What the user sent, set off from everything else.
pub fn said(d: *Display, line: []const u8) Error!void {
    if (d.held.len > 0) { // nothing came of that one
        d.gpa.free(d.held);
        d.held = &.{};
    }
    try d.gap(if (d.docked and isCommand(line)) .command else .said);
    if (!d.color) {
        try d.out.print("> {f}\n", .{text.safe(line)});
        return d.out.flush();
    }
    if (line.len > 1 and line[0] == '/' and line[1] != '/') {
        try d.flow(0, false);
        try d.out.print(theme.dim ++ theme.pick ++ " {f}" ++ theme.reset ++ "\n", .{text.safe(line)});
        return d.out.flush();
    }
    if (d.flows) {
        const tone = d.th.user.seq();
        var it = std.mem.splitScalar(u8, line, '\n');
        var mark: []const u8 = theme.pick;
        while (it.next()) |l| {
            try d.out.print("{f}", .{Flow{ .own = 2, .hang = 2 }});
            if (tone.len > 0) try d.out.print("{s}\x1b[{d}X", .{ tone, d.width });
            try d.out.print(theme.dim ++ "{s}" ++ theme.reset ++ "{s} {f}" ++ theme.reset ++ "\n", .{ mark, tone, text.safe(l) });
            mark = " ";
        }
        return d.out.flush();
    }
    var arena = std.heap.ArenaAllocator.init(d.gpa);
    defer arena.deinit();
    const w = @max(d.width, 12) - 1;
    const tone = d.th.user.seq();
    for (try Renderer.lines(arena.allocator(), line, w - 4, .{ .out = undefined, .cell = true, .markdown = false, .base = tone }), 0..) |l, i| {
        if (tone.len > 0) try d.out.print("{s}\x1b[{d}X", .{ tone, w + 1 });
        try d.out.print(theme.dim ++ "{s}" ++ theme.reset ++ "{s} {s}" ++ theme.reset ++ "\n", .{ if (i == 0) theme.pick else " ", tone, l });
    }
    try d.out.flush();
}

/// The same rows for the box, `width` columns: a message that waits for the model (loop.zig).
pub fn asSaid(d: *const Display, w: *std.Io.Writer, line: []const u8, width: usize) !void {
    var arena = std.heap.ArenaAllocator.init(d.gpa);
    defer arena.deinit();
    const tone = if (d.color) d.th.user.seq() else "";
    const dim, const off = if (d.color) .{ theme.dim, theme.reset } else .{ "", "" };
    const wide = @max(width, 12);
    for (try Renderer.lines(arena.allocator(), line, wide - 3, .{ .out = undefined, .cell = true, .markdown = false, .base = tone }), 0..) |l, i| {
        var b: [2048]u8 = undefined;
        const n = text.width(@import("../live.zig").strip(&b, l));
        try w.print("{s}{s}{s}{s}{s} {s}", .{ tone, dim, if (i == 0) theme.pick else " ", off, tone, l });
        if (tone.len > 0) try w.writeAll(tone);
        try w.splatByteAll(' ', wide -| (n + 2));
        try w.print("{s}\n", .{off});
    }
}

/// What goes on, for the rows over the line: a few words, the tokens written since the
/// message, and the latest thinking in rows of `width` ('\n' after each).
pub fn now(d: *Display, buf: []u8, thought: []u8, tail: []u8, width: usize) Now {
    d.lock.lockUncancelable(d.io);
    defer d.lock.unlock(d.io);
    var n: usize = 0;
    if (d.st.phase == .thinking and d.think == .live) {
        var out: [live.Thought.max][]const u8 = undefined;
        const all = d.st.thought.rows(width, &out);
        for (all[0..@min(all.len, d.rows_shown)]) |r| {
            const s = std.fmt.bufPrint(thought[n..], "{s}\n", .{r}) catch break;
            n += s.len;
        }
    }
    const team = d.crew.word(buf); // (a question of one of them ends the step, and the others go on); the list under the box still says theirs
    if (team.len > 0) return .{ .what = team, .tokens = d.wrote + d.chunks + d.crew.tokens(), .thought = "", .read = .{ 0, 0 }, .tail = "", .since = d.crew.from };
    return .{
        .what = live.label(buf, &d.st, 80),
        .tokens = d.wrote + d.chunks,
        .thought = thought[0..n],
        .read = if (d.st.phase == .prompt) .{ d.st.done, d.st.total } else .{ 0, 0 },
        .tail = if (d.st.phase == .tool and d.st.command) d.printing(tail) else "",
        .since = d.st.since,
    };
}

/// The last rows that the running command has printed.
pub fn printing(d: *Display, out: []u8) []const u8 {
    const p = d.peek orelse return "";
    var b: [2048]u8 = undefined;
    var s = std.mem.trimEnd(u8, p.last(&b), " \r\n\t");
    if (s.len == b.len) s = s[(std.mem.indexOfScalar(u8, s, '\n') orelse 0)..]; // (its first line is cut)
    var rows: [tail_rows][]const u8 = undefined;
    var k: usize = 0;
    var it = std.mem.splitBackwardsScalar(u8, s, '\n');
    while (it.next()) |l_| {
        const l = l_[if (std.mem.lastIndexOfScalar(u8, std.mem.trimEnd(u8, l_, "\r"), '\r')) |i| i + 1 else 0..]; // (a progress bar writes over its line)
        if (std.mem.trim(u8, l, " \t\r").len == 0) continue;
        rows[k] = l;
        k += 1;
        if (k == rows.len) break;
    }
    var n: usize = 0;
    while (k > 0) {
        k -= 1;
        const x = std.fmt.bufPrint(out[n..], "{f}\n", .{text.safe(text.completePrefix(rows[k][0..@min(rows[k].len, 300)]))}) catch break;
        n += x.len;
    }
    return out[0..n];
}

/// An exchange ended. `s`: its last line, "took 41s   $0.09", or "": there is none.
pub fn finished(d: *Display, s: []const u8) !void {
    d.lock.lockUncancelable(d.io);
    defer d.lock.unlock(d.io);
    try d.turnOverLocked();
    if (s.len > 0) {
        try d.gap(.end);
        try d.flow(0, false);
        try d.out.print("  {s}{f}{s}\n", .{ if (d.color) theme.dim else "", text.safe(s), if (d.color) theme.reset else "" });
    } else { // (what comes next is no part of it)
        try d.unhold();
        try d.closeText();
        if (d.last != .none) d.last = .end;
        d.under = null;
    }
    try d.out.flush();
    d.crew.settle();
}

/// A message was sent: its tokens count from zero.
pub fn began(d: *Display) void {
    d.unhold() catch {}; // (a command that starts work, "/commit": it stands there at once)
    d.lock.lockUncancelable(d.io);
    defer d.lock.unlock(d.io);
    d.wrote = 0;
    d.chunks = 0;
}

/// `n` tokens came, at `at` ms (the lock is held).
pub fn flowed(d: *Display, n: usize, at: i64) void {
    if (d.meter.add(n, at)) |r| if (d.metered) {
        d.rate = r;
    };
}

/// A reply ended with `n` tokens, the server's own count.
pub fn counted(d: *Display, n: usize) void {
    d.lock.lockUncancelable(d.io);
    defer d.lock.unlock(d.io);
    d.wrote += @max(n, d.chunks);
    d.chunks = 0;
    d.call_n = 0;
}

/// Seed the meters (context, speed); called by repl around each reply.
pub fn seedMeters(d: *Display, used: usize, limit: usize, rate: f64) void {
    d.lock.lockUncancelable(d.io);
    defer d.lock.unlock(d.io);
    d.ctx_used = used;
    d.ctx_limit = limit;
    if (rate > 0) d.rate = rate;
    d.st.ctx_used = used;
    d.st.ctx_limit = limit;
}

pub fn sink(d: *Display) Sink {
    return .{ .ctx = d, .thinking = onThinking, .text = onText, .stop = onStop, .again = onAgain, .progress = onProgress, .writing = onWriting, .wrote = onWrote, .waits = onWaits, .tool_start = onToolStart, .tool_all = onToolAll, .pictures = onPictures, .diff = onDiff, .tool = onTool, .approve = if (d.ask != null or d.panel != null) onApproveDecision else null, .questions = if (d.panel != null) onQuestions else null };
}

/// The answer above is not finished, and comes once more from its beginning.
pub fn onAgain(ctx: *anyopaque, why: []const u8) anyerror!void {
    const d = cast(ctx);
    try d.end();
    try d.gap(.note);
    try d.out.print("{s}{s}{f}{s}\n", .{ d.dotted(d.alone), if (d.color) theme.dim else "", text.safe(why), if (d.color) theme.reset else "" });
    d.begin();
}
