//! The reply itself: begun, thought about, written, ended.
const std = @import("std");
const libc = @import("../../../../operating_systems/pc.zig").c;
pub const Renderer = @import("../render.zig").Renderer;
const live = @import("../live.zig");
const term = @import("../term.zig");
const theme = @import("../theme.zig");
pub const Screen = @import("../screen.zig").Screen;
pub const cap = @import("../screen.zig").cap;
const display = @import("../display.zig");
const shown_after = display.shown_after;
const Display = display.Display;
const secondsSince = display.secondsSince;

/// An answer's text from before (replay.zig).
pub fn told(d: *Display, s: []const u8) !void {
    if (s.len == 0) return;
    try d.gap(.text);
    d.md = d.renderer();
    try d.md.feed(s);
    try d.md.finish();
    d.keep(.{ .text = s });
}

/// What was said, for whoever wants to copy it from the screen.
pub fn keep(d: *Display, x: @import("../../saved_chats/texts.zig").Text) void {
    if (!d.flows) return;
    d.lock.lockUncancelable(d.io);
    defer d.lock.unlock(d.io);
    d.texts.add(d.gpa, x);
}

/// Before the request: the spinner shows at once.
pub fn begin(d: *Display) void {
    if (d.tty) d.width = term.width(1);
    // a column short of the edge: a full line leaves the cursor in no pending wrap
    d.md = d.renderer();
    d.dim = d.thoughts();
    d.think = .none;
    d.think_n = 0;
    d.started = false;
    d.startLive() catch {};
}

pub fn thoughts(d: *Display) Renderer {
    return .{ .out = d.out, .color = d.color, .width = d.textWidth(), .margin = d.margin(), .flows = d.flows, .markdown = false, .base = theme.note };
}

/// For the model's words: the first line has the mark in its margin.
pub fn renderer(d: *Display) Renderer {
    return .{ .out = d.out, .color = d.color, .width = d.textWidth(), .margin = d.margin(), .mark = if (d.docked) theme.dot ++ " " else "", .flows = d.flows, .th = d.th, .files = if (d.files) |*f| f else null, .gpa = d.gpa };
}

/// The live line and its ticker, from now.
pub fn startLive(d: *Display) !void {
    if (d.docked) {
        d.lock.lockUncancelable(d.io);
        defer d.lock.unlock(d.io);
        d.st = .{ .first = d.fresh };
        d.st.enter(1);
        d.st.hear();
        d.t0 = std.Io.Timestamp.now(d.io, .awake);
        return;
    }
    if (!d.color) return;
    d.stopLive(); // one that nobody ended (a command of the user's, /compact) would never end by itself
    d.st = .{ .first = d.fresh };
    d.st.ctx_used = d.ctx_used;
    d.st.ctx_limit = d.ctx_limit;
    d.t0 = std.Io.Timestamp.now(d.io, .awake);
    d.on = true;
    d.lines = 0;
    if (d.poll != null) d.out.writeAll("\x1b[?25l") catch {}; // raw mode: Ctrl+C cannot kill us
    d.draw();
    d.out.flush() catch {};
    d.ticker = std.Thread.spawn(.{}, run, .{d}) catch null;
}

/// After the reply (or a failed one): close what is open.
pub fn end(d: *Display) !void {
    d.lock.lockUncancelable(d.io);
    d.st.heard = 0; // (nobody is waited for any more)
    d.lock.unlock(d.io);
    d.stopLive();
    try d.closeThinking();
    try d.md.finish();
    if (!d.docked) try d.settle();
    try d.out.flush();
    d.crew.settle();
}

/// Free the kept last tool call (Ctrl+O copy).
pub fn deinit(d: *Display) void {
    d.pics.done(d.gpa);
    d.stopLive();
    d.gpa.free(d.held);
    d.held = &.{};
    d.gpa.free(d.about);
    d.about = &.{};
    d.words.deinit(d.gpa);
    while (d.steps.items.len > 0) d.dropStep();
    d.steps.deinit(d.gpa);
    d.steps = .empty;
    d.texts.deinit(d.gpa);
    d.texts = .{};
    d.deeds.deinit(d.gpa);
    d.deeds = .empty;
    d.deeds_ar.deinit();
    d.deeds_ar = .init(std.heap.page_allocator);
    d.gpa.free(d.question.diff);
    d.question = .{};
    d.crew.deinit();
}

/// The ticker: wakes every 10 ms (so stopping is quick), redraws every 80 ms.
pub fn run(d: *Display) void {
    var n: usize = 0;
    while (true) : (n += 1) {
        const ts: libc.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
        _ = libc.nanosleep(&ts, null);
        d.lock.lockUncancelable(d.io);
        defer d.lock.unlock(d.io);
        if (!d.on) return;
        if (n % 8 != 7) continue;
        d.tick += 1;
        if (d.tty) d.width = term.width(1);
        d.draw();
        d.out.flush() catch {};
    }
}

/// Up to the live area's first row: the rows its lines take now (a narrowed terminal
/// re-flows them).
pub fn home(d: *Display) void {
    const up = live.rows(d.widths[0..d.lines], d.width) -| 1;
    if (up > 0) d.out.print("\x1b[{d}A", .{up}) catch {};
}

/// Redraw the live area in place (under `lock` once the ticker runs), as one
/// synchronized update (terminals without it ignore the marks): no flicker.
pub fn draw(d: *Display) void {
    d.out.writeAll("\x1b[?2026h") catch {};
    d.home();
    const t = if (d.st.phase == .thinking) d.think_start else d.t0;
    d.lines = live.frame(d.out, &d.st, d.tick, secondsSince(d.io, t), d.width, &d.widths) catch 0;
    d.out.writeAll("\x1b[J\x1b[?2026l") catch {};
}

/// Erase the live area and stop the ticker. Caller holds `lock` (Locked) or not.
pub fn stopLiveLocked(d: *Display) void {
    d.st.enter(4);
    d.st.phase = .writing;
    if (d.on) {
        if (d.tty) d.width = term.width(1);
        d.home();
        d.out.writeAll("\r\x1b[J") catch {};
        if (d.poll != null) d.out.writeAll("\x1b[?25h") catch {};
        d.on = false;
        d.lines = 0;
    }
}

pub fn stopLive(d: *Display) void {
    d.lock.lockUncancelable(d.io);
    d.stopLiveLocked();
    d.lock.unlock(d.io);
    if (d.ticker) |t| t.join();
    d.ticker = null;
}

pub fn cast(ctx: *anyopaque) *Display {
    return @ptrCast(@alignCast(ctx));
}

pub fn onStop(ctx: *anyopaque) bool {
    const d = cast(ctx);
    const p = d.poll orelse return false;
    return p.f(p.ctx);
}

pub fn onProgress(ctx: *anyopaque, done: usize, total: usize) void {
    const d = cast(ctx);
    d.lock.lockUncancelable(d.io);
    defer d.lock.unlock(d.io);
    d.st.hear();
    d.st.done = done;
    d.st.total = total;
}

pub fn onWaits(ctx: *anyopaque, who: []const u8) void {
    const d = cast(ctx);
    d.lock.lockUncancelable(d.io);
    defer d.lock.unlock(d.io);
    if (d.st.phase != .prompt and d.st.phase != .tool) return;
    d.st.phase = .prompt;
    d.st.who_n = @min(who.len, d.st.who.len);
    @memcpy(d.st.who[0..d.st.who_n], who[0..d.st.who_n]);
}

pub fn onWriting(ctx: *anyopaque, name: []const u8, what: []const u8, lines: usize, tokens: usize) void {
    const d = cast(ctx);
    if (d.docked and d.open) { // its last word is still held back
        d.md.finish() catch {};
        d.out.flush() catch {};
    }
    d.lock.lockUncancelable(d.io);
    defer d.lock.unlock(d.io);
    if (tokens < d.call_n) d.call_n = 0; // the next call
    d.chunks += tokens - d.call_n;
    d.flowed(tokens - d.call_n, d.clock());
    d.call_n = tokens;
    var b: [320]u8 = undefined;
    const cmd = std.mem.eql(u8, name, "run_command");
    const s = if (std.mem.eql(u8, name, "write_file") and what.len > 0)
        std.fmt.bufPrint(&b, "Writing {s}, line {d}", .{ what, lines })
    else if (std.mem.eql(u8, name, "edit_file") and what.len > 0)
        std.fmt.bufPrint(&b, "Changing {s}", .{what})
    else
        std.fmt.bufPrint(&b, "{s}", .{if (cmd) "Writing a command" else "Choosing the next step"});
    d.st.setTool(s catch "Writing");
    d.st.theirs = true;
    d.st.hear();
}

/// Counted by who reads the reply, instead of an event a token.
pub fn onWrote(ctx: *anyopaque, tokens: usize) void {
    const d = cast(ctx);
    d.lock.lockUncancelable(d.io);
    defer d.lock.unlock(d.io);
    d.st.hear();
    d.flowed(tokens -| d.chunks, d.clock());
    d.chunks = tokens;
}

pub fn onThinking(ctx: *anyopaque, bytes: []const u8) !void {
    const d = cast(ctx);
    if (d.think == .none) {
        d.think_start = std.Io.Timestamp.now(d.io, .awake);
        d.think = if (d.show_thinking) .shown else .live;
        if (d.think == .shown) {
            d.stopLive();
            d.dim = d.thoughts();
            try d.gap(.thought);
            if (d.docked) d.dim.mark = theme.dot ++ " ";
            d.dim.mark_look = theme.dim;
        }
    }
    if (bytes.len > 0) { // (also thinking that is shown as it comes)
        d.lock.lockUncancelable(d.io);
        defer d.lock.unlock(d.io);
        d.flowed(1, d.clock());
    }
    if (d.think == .done) return;
    d.think_n += @intFromBool(bytes.len > 0); // (empty: it has begun to think and shows nothing yet)
    if (d.think == .shown) {
        d.fit();
        try d.dim.feed(bytes);
        try d.out.flush();
        return;
    }
    d.lock.lockUncancelable(d.io);
    defer d.lock.unlock(d.io);
    d.st.enter(3);
    d.st.hear();
    d.st.phase = .thinking;
    d.chunks += @intFromBool(bytes.len > 0);
    d.st.gen_tokens = d.think_n;
    d.st.addThinking(bytes);
}

pub fn onText(ctx: *anyopaque, bytes: []const u8) !void {
    const d = cast(ctx);
    var b = bytes;
    if (!d.started) { // the blank lines after </think>
        b = std.mem.trimStart(u8, b, " \n\r\t");
        if (b.len == 0) return;
        d.started = true;
        d.stopLive();
    }
    try d.closeThinking();
    {
        d.lock.lockUncancelable(d.io);
        defer d.lock.unlock(d.io);
        d.st.hear();
        d.chunks += 1;
        d.flowed(1, d.clock());
    }
    if (!d.open) {
        try d.gap(.text);
        if (d.md.any) d.md = d.renderer(); // (steps came in between)
        d.open = true;
    }
    d.fit();
    try d.md.feed(b);
    if (d.flows) try d.out.writeAll(Screen.flowing);
    try d.out.flush();
}

/// Of the model's words, the margin among them.
pub fn textWidth(d: *const Display) usize {
    return if (d.docked) @import("../screen.zig").edge(d.width) else @min(d.width -| 1, cap);
}

/// A resized terminal: wrap the rest at the new width.
pub fn fit(d: *Display) void {
    if (!d.tty) return;
    const w = term.width(1);
    if (w == d.width) return;
    d.width = w;
    d.md.width = d.textWidth();
    d.dim.width = d.textWidth();
}

pub fn closeThinkingLocked(d: *Display) !void {
    var buf: [512]u8 = undefined;
    switch (d.think) {
        .none, .done => return,
        .shown => {
            try d.dim.finish();
            if (d.color) try d.out.writeAll(summary(&buf, secondsSince(d.io, d.think_start)));
        },
        .live => if (d.color and !d.docked and secondsSince(d.io, d.think_start) >= shown_after) { // a short one says nothing
            try d.gap(.thought);
            try d.indent();
            try d.out.writeAll(summary(&buf, secondsSince(d.io, d.think_start)));
        },
    }
    d.think = .done;
}

pub fn closeThinking(d: *Display) !void {
    return d.closeThinkingLocked();
}

/// "Thought for 12s", one dim line.
pub fn summary(buf: []u8, secs: f64) []const u8 {
    return std.fmt.bufPrint(buf, theme.dim ++ "Thought for {d:.0}s" ++ theme.reset ++ "\n", .{secs}) catch "";
}
