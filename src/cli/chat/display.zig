//! Where an exchange is shown: your message, the model's steps, its answer through the
//! Markdown renderer, blank lines between the kinds. What goes on right now shows in the
//! box at the bottom (loop.zig), or in a live line for a one-shot. Implements turn.Sink.
const std = @import("std");
const libc = @import("../../sys/pc.zig").c;
const Renderer = @import("render.zig").Renderer;
const Sink = @import("turn.zig").Sink;
const live = @import("live.zig");
const term = @import("term.zig");
const text = @import("text.zig");
const wrap = @import("wrap.zig");
const tools = @import("tools.zig");
const files = @import("files.zig");
const theme = @import("theme.zig");
const Flow = @import("screen.zig").Flow;
const Screen = @import("screen.zig").Screen;
const js = @import("../../sys/json_fast.zig");
const panel_zig = @import("panel.zig");
const Panel = panel_zig.Panel;
const Pictures = @import("pictures.zig");
const Picture = @import("../../tools/picture.zig").Picture;

/// A thought shorter than this (seconds) leaves no line.
const shown_after = if (@import("builtin").is_test) 0 else 8;

const read_width = @import("screen.zig").read_width;

pub const Display = struct {
    out: *std.Io.Writer,
    io: std.Io,
    color: bool,
    width: usize = 80,
    /// stdout is a terminal: the width is asked again each reply and each frame
    tty: bool = false,
    show_thinking: bool = false,
    rows_shown: usize = std.math.maxInt(usize), // of the thinking, over the line (0: none)
    /// polled once a token: the sink's stop (Ctrl+C)
    poll: ?struct { ctx: *anyopaque, f: *const fn (*anyopaque) bool } = null,
    /// the box at the bottom shows what goes on (loop.zig): no live line in the text
    docked: bool = false,
    /// ... on a screen of its own: it wraps the lines (screen.zig Flow)
    flows: bool = false,
    th: *const theme.Theme = &.{},
    ctx_used: usize = 0,
    ctx_limit: usize = 0,
    rate: f64 = 0, // tokens a second, the last reply
    /// answer source for approvals: reads one line (echoes, Esc/Ctrl+C cancels).
    /// `out` is stdout in loop; tests inject a fake that records the echo.
    ask: ?struct { ctx: *anyopaque, f: *const fn (*anyopaque, ?*std.Io.Writer) anyerror![]const u8 } = null,
    ask_buf: [256]u8 = undefined,
    /// the box can show questions (loop.zig): returns once they are answered or closed
    panel: ?struct { ctx: *anyopaque, f: *const fn (*anyopaque, *Panel) void } = null,
    /// straight to the terminal, past the rows over the box: the clipboard (loop.zig)
    raw: ?struct { ctx: *anyopaque, f: *const fn (*anyopaque, []const u8) void } = null,
    words: std.ArrayList(u8) = .empty, // an answer's own words
    /// the question is for one command alone: "always" is no answer (turn.zig `once`)
    once: bool = false,
    /// the step in question stands above it: what follows is its result
    asked: bool = false,
    /// what was drawn last, for the blank lines between
    last: Kind = .none,
    count_buf: [48]u8 = undefined,
    /// the last steps in full, for Ctrl+O
    steps: std.ArrayList(Step) = .empty,
    steps_bytes: usize = 0,
    step_id: u32 = 0,
    gpa: std.mem.Allocator = std.heap.page_allocator,

    md: Renderer = undefined,
    dim: Renderer = undefined,
    think: enum { none, live, shown, done } = .none,
    think_start: std.Io.Timestamp = undefined,
    started: bool = false,

    // the live area: drawn by the ticker thread; `lock` guards it and `out` while it runs
    st: live.State = .{},
    on: bool = false,
    lines: usize = 0,
    widths: [1 + live.preview_lines]usize = undefined,
    tick: usize = 0,
    /// thinking chunks so far (a token each, near enough)
    think_n: usize = 0,
    /// tokens since the message: of the replies done, and the pieces of this one
    wrote: usize = 0,
    chunks: usize = 0,
    call_n: usize = 0, // of them, in the call being written
    done: []const u8 = "", // how the last exchange went, in done_buf
    done_at: i64 = 0,
    crew: @import("crew.zig").Crew = .{}, // the subagents at work
    done_buf: [96]u8 = undefined,
    t0: std.Io.Timestamp = undefined,
    lock: std.Io.Mutex = .init,
    ticker: ?std.Thread = null,

    /// the last step has more than its one line
    tall: bool = false,
    pics: Pictures.Pictures = .{},

    const Step = struct { id: u32, ok: bool, head: bool = true, call: []u8, what: []u8, out: []u8, how: []u8 = &.{}, file: []u8 = &.{} }; // `head`: its line stands with it; `file`: the change
    const max_steps = 400; // (Ctrl+O lists the last of them)
    const max_steps_bytes = 4 << 20;

    fn keepStep(d: *Display, call: []const u8, what: []const u8, out: []const u8, ok: bool) void {
        const g = d.gpa;
        d.step_id += 1;
        const s: Step = .{ .id = d.step_id, .ok = ok, .call = g.dupe(u8, call) catch return, .what = g.dupe(u8, what) catch return, .out = g.dupe(u8, out) catch return };
        d.steps.append(g, s) catch return;
        d.steps_bytes += call.len + what.len + out.len;
        while (d.steps.items.len > max_steps or (d.steps_bytes > max_steps_bytes and d.steps.items.len > 1)) d.dropStep();
    }

    /// All of the last step's change, for Ctrl+O and a click.
    fn keepFile(d: *Display, hunk: []const u8) void {
        if (d.steps.items.len == 0 or d.steps.items[d.steps.items.len - 1].file.len > 0) return;
        const own = d.gpa.dupe(u8, hunk) catch return;
        d.steps.items[d.steps.items.len - 1].file = own;
        d.steps_bytes += own.len;
    }

    fn dropStep(d: *Display) void {
        const s = d.steps.orderedRemove(0);
        d.steps_bytes -= s.call.len + s.what.len + s.out.len + s.how.len + s.file.len;
        for ([_][]u8{ s.call, s.what, s.out, s.how, s.file }) |x| d.gpa.free(x);
    }

    /// Step `id` with all that it said, as it stands in the text once it is open. False: it is no
    /// longer kept. (For the box's thread: it must not hold the box's lock.)
    pub fn whole(d: *Display, gpa: std.mem.Allocator, id: u32, o: *std.ArrayList(u8)) !bool {
        d.lock.lockUncancelable(d.io);
        defer d.lock.unlock(d.io);
        const s = for (d.steps.items) |*x| {
            if (x.id == id) break x;
        } else return false;
        var out: std.Io.Writer.Allocating = .fromArrayList(gpa, o);
        defer o.* = out.toArrayList();
        var ar = std.heap.ArenaAllocator.init(gpa);
        defer ar.deinit();
        const a = ar.allocator();
        const call = try Called.of(a, s.call);
        var v = call.arguments; // (as the terminal's own tools give them, a string)
        if (v == .string) v = js.parse(a, v.string) catch v;
        const cmd = if (v == .object) if (v.object.get("command")) |x| if (x == .string) x.string else "" else "" else "";
        // the same line, but whole
        var t: Display = .{ .out = &out.writer, .io = d.io, .color = d.color, .width = d.width, .docked = d.docked, .flows = d.flows, .th = d.th };
        const hue = if (s.ok) tools.hue(call.name) else "\x1b[31m";
        const verb = std.mem.indexOfScalar(u8, s.what, ' ') orelse s.what.len;
        var it = std.mem.splitScalar(u8, if (s.head) cmd else "", '\n');
        const first = it.first();
        if (s.head) {
            try t.bullet(hue);
            try out.writer.print("{s}\x1b[1m{f}\x1b[0m", .{ hue, text.safe(s.what[0..verb]) });
            try out.writer.print(" {f}", .{text.safe(if (cmd.len > 0) first else std.mem.trimStart(u8, s.what[verb..], " "))});
            if (s.how.len > 0) try out.writer.print("{s}{s}{f}\x1b[0m", .{ text.sep, if (s.ok) "\x1b[2m" else "\x1b[31m", text.safe(s.how) });
            try out.writer.writeAll("\n");
        }
        while (it.next()) |l| {
            try t.flow(2, false);
            try t.indent();
            try out.writer.print("  {f}\n", .{text.safe(l)});
        }
        const look: tools.Look = .{ .color = d.color, .margin = d.margin(), .width = d.width -| 1, .th = d.th, .flows = d.flows };
        if (s.file.len > 0) try tools.renderHunk(&out.writer, s.file, look);
        const said_ = std.mem.trimEnd(u8, s.out, " \r\n");
        if (said_.len == 0 or std.mem.startsWith(u8, said_, "@@ ") or (s.file.len > 0 and std.mem.indexOfScalar(u8, said_, '\n') == null)) return true;
        it = std.mem.splitScalar(u8, said_, '\n');
        var n: usize = 0;
        while (it.next()) |l| : (n += 1) {
            try t.flow(2, true);
            try t.indent();
            if (n == most_open) return blk: {
                try out.writer.print("  \x1b[2m… {d} more lines, too many for here\x1b[0m\n", .{std.mem.count(u8, it.rest(), "\n") + 2});
                break :blk true;
            };
            try out.writer.print("  \x1b[2m{f}\x1b[0m\n", .{text.safe(std.mem.trimEnd(u8, l, "\r"))});
        }
        return true;
    }

    const most_open = 5000; // lines

    pub const Kind = enum { none, said, thought, step, text, note };

    /// A blank line where another kind of thing begins, and after a step with more than its
    /// line. A thought heads the steps after it.
    pub fn gap(d: *Display, next: Kind) !void {
        const was = d.last;
        const tall = d.tall;
        d.last = next;
        d.tall = false;
        if (was == .text) try d.md.finish();
        if (was == .none or (was == next and next != .said and !tall) or (was == .thought and next == .step)) return;
        try d.out.writeAll("\n");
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
    fn flow(d: *Display, in: usize, cut: bool) !void {
        if (d.flows) try d.out.print("{f}", .{Flow{ .own = @max(d.margin() + in, 2), .hang = @max(d.margin() + in, 2), .cut = cut }});
    }

    fn indent(d: *Display) !void {
        try d.out.splatByteAll(' ', d.margin());
    }

    /// What the user sent, set off from everything else.
    pub fn said(d: *Display, line: []const u8) !void {
        try d.gap(.said);
        if (!d.color) {
            try d.out.print("> {f}\n", .{text.safe(line)});
            return d.out.flush();
        }
        if (line.len > 1 and line[0] == '/' and line[1] != '/') {
            d.lock.lockUncancelable(d.io);
            d.done = ""; // it was about the answer above, not about what a command says
            d.lock.unlock(d.io);
            try d.flow(0, false);
            try d.out.print("\x1b[2m› {f}\x1b[0m\n", .{text.safe(line)});
            return d.out.flush();
        }
        if (d.flows) {
            const tone = d.th.user.seq();
            var it = std.mem.splitScalar(u8, line, '\n');
            while (it.next()) |l| {
                try d.out.print("{f}", .{Flow{ .own = 2, .hang = 2, .most = read_width }});
                if (tone.len > 0) try d.out.print("{s}\x1b[{d}X", .{ tone, d.width });
                try d.out.print("{s} {f}\x1b[0m\n", .{ if (tone.len > 0) " " else "\x1b[2m▌\x1b[0m", text.safe(l) });
            }
            return d.out.flush();
        }
        var arena = std.heap.ArenaAllocator.init(d.gpa);
        defer arena.deinit();
        const w = @max(d.width, 12) - 1;
        const tone = d.th.user.seq();
        for (try Renderer.lines(arena.allocator(), line, w - 4, .{ .out = undefined, .cell = true, .markdown = false, .base = tone })) |l| {
            if (tone.len > 0) try d.out.print("{s}\x1b[{d}X", .{ tone, w + 1 });
            // the tone sets it off; with none, a faint bar
            try d.out.print("{s} {s}\x1b[0m\n", .{ if (tone.len > 0) " " else "\x1b[2m▌\x1b[39m", l });
        }
        try d.out.flush();
    }

    pub const Now = struct {
        what: []const u8,
        tokens: usize,
        thought: []const u8,
        read: [2]usize, // of the prompt, and all of it (0: not known)
        done: []const u8, // the last exchange, and when it ended (term.nowMs)
        done_at: i64,
    };

    /// What goes on, for the rows over the line: a few words, the tokens written since the
    /// message, and the latest thinking in rows of `width` ('\n' after each).
    pub fn now(d: *Display, buf: []u8, thought: []u8, width: usize) Now {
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
        return .{
            .what = live.label(buf, &d.st, 80),
            .tokens = d.wrote + d.chunks + d.crew.tokens(),
            .thought = thought[0..n],
            .done = d.done,
            .done_at = d.done_at,
            .read = if (d.st.phase == .prompt) .{ d.st.done, d.st.total } else .{ 0, 0 },
        };
    }

    /// An exchange ended: what stands over the line until the next.
    pub fn finished(d: *Display, s: []const u8) void {
        d.lock.lockUncancelable(d.io);
        defer d.lock.unlock(d.io);
        d.done = s;
        d.done_at = term.nowMs();
    }

    /// A message was sent: its tokens count from zero.
    pub fn began(d: *Display) void {
        d.lock.lockUncancelable(d.io);
        defer d.lock.unlock(d.io);
        d.wrote = 0;
        d.chunks = 0;
        d.done = "";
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
        return .{ .ctx = d, .thinking = onThinking, .text = onText, .stop = onStop, .again = onAgain, .progress = onProgress, .writing = onWriting, .wrote = onWrote, .tool_start = onToolStart, .tool_all = onToolAll, .pictures = onPictures, .diff = onDiff, .tool = onTool, .approve = if (d.ask != null or d.panel != null) onApproveDecision else null, .questions = if (d.panel != null) onQuestions else null };
    }

    /// The answer above is not finished, and comes once more from its beginning.
    fn onAgain(ctx: *anyopaque, why: []const u8) anyerror!void {
        const d = cast(ctx);
        try d.end();
        try d.gap(.note);
        try d.indent();
        try d.out.print("{s}{f}{s}\n", .{ if (d.color) "\x1b[2m" else "", text.safe(why), if (d.color) "\x1b[0m" else "" });
        d.begin();
    }

    /// The live line shows what is running (State.setTool), kept until the tool ends.
    /// What a command of the user's does that can take a while, for the box; "": it is over.
    pub fn doing(d: *Display, what: []const u8) void {
        d.lock.lockUncancelable(d.io);
        defer d.lock.unlock(d.io);
        if (what.len > 0) return d.st.setTool(what);
        d.st.tool_len = 0;
        d.st.phase = .prompt;
    }

    fn onToolStart(ctx: *anyopaque, line: []const u8) anyerror!void {
        const d = cast(ctx);
        d.lock.lockUncancelable(d.io);
        const off = !d.on;
        d.lock.unlock(d.io);
        if (off) try d.startLive(); // the terminal's own tool, after the reply that called it
        d.lock.lockUncancelable(d.io);
        defer d.lock.unlock(d.io);
        d.st.setTool(line);
    }

    fn sinkDecision(ans: []const u8) []const u8 {
        return switch (files.parseAnswer(ans)) {
            .allow => "allow",
            .always => "always",
            .deny => "deny",
        };
    }

    fn onToolAll(ctx: *anyopaque, all: []const u8) anyerror!void {
        const d = cast(ctx);
        d.lock.lockUncancelable(d.io);
        defer d.lock.unlock(d.io);
        if (d.steps.items.len == 0) return;
        const s = &d.steps.items[d.steps.items.len - 1];
        const own = d.gpa.dupe(u8, all) catch return;
        d.steps_bytes = d.steps_bytes - s.out.len + own.len;
        d.gpa.free(s.out);
        s.out = own;
    }

    fn onPictures(ctx: *anyopaque, list: []const Picture) anyerror!void {
        _ = try cast(ctx).pictures(list); // where it draws none, the step's line has their size
    }

    /// Thumbnails under what was drawn last. False: not in this terminal.
    pub fn pictures(d: *Display, list: []const Picture) !bool {
        if (!d.pics.on or list.len == 0) return false;
        d.lock.lockUncancelable(d.io);
        defer d.lock.unlock(d.io);
        const look: Pictures.Look = .{ .width = d.width -| 1, .indent = d.margin() + @as(usize, if (d.last == .step) 2 else 0), .cell = Pictures.cellSize(1), .home = if (libc.getenv("HOME")) |h| std.mem.span(h) else "" };
        if (!try d.pics.show(d.gpa, d.io, d.out, list, look)) return false;
        d.tall = true;
        try d.out.flush();
        return true;
    }

    /// The chat they belong to is over.
    pub fn dropPictures(d: *Display) void {
        d.pics.free(d.out) catch {};
    }

    /// Ctrl+O: print the last tool call in full (args, then output/preview).
    /// Ctrl+O: a step with all that it said. With more than one the user picks it.
    pub fn expandLast(d: *Display) !void {
        const last = d.steps.items[d.steps.items.len -| panel_zig.max_choices..];
        const n = last.len;
        if (n == 0) {
            try d.gap(.note);
            try d.indent();
            try d.out.print("{s}nothing has run yet{s}\n", .{ if (d.color) "\x1b[2m" else "", if (d.color) "\x1b[0m" else "" });
            return d.out.flush();
        }
        var at = n - 1;
        if (n > 1) if (d.panel) |p| {
            var cs: [panel_zig.max_choices]panel_zig.Choice = undefined;
            for (last, cs[0..n]) |s, *x| x.* = .{ .label = s.what };
            const q = [_]panel_zig.Question{.{ .text = "Which step?", .choices = cs[0..n], .other = "", .at = at }};
            var box: Panel = .init(d.gpa, "", &q);
            box.own = true;
            defer box.deinit();
            p.f(p.ctx, &box);
            if (box.state != .done) return;
            at = box.cur[0];
        };
        const step = last[at];
        var arena = std.heap.ArenaAllocator.init(d.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const call = try Called.of(a, step.call);
        var v = call.arguments; // (as the terminal's own tools give them, a string)
        if (v == .string) v = js.parse(a, v.string) catch v;
        const cmd = if (v == .object) if (v.object.get("command")) |x| if (x == .string) x.string else "" else "" else "";
        try d.gap(.note);
        var it = std.mem.splitScalar(u8, if (cmd.len > 0) cmd else step.what, '\n');
        while (it.next()) |l| {
            try d.flow(0, false);
            try d.indent();
            try d.out.print("{s}{f}{s}\n", .{ if (d.color) "\x1b[1m" else "", text.safe(l), if (d.color) "\x1b[0m" else "" });
        }
        if (step.file.len > 0) try tools.renderHunk(d.out, step.file, .{ .color = d.color, .margin = d.margin(), .width = d.width -| 1, .th = d.th, .flows = d.flows });
        // (to a new file the model got one line, "Created x", unless a checker found something)
        const more = std.mem.indexOfScalar(u8, std.mem.trimEnd(u8, step.out, "\n"), '\n') != null;
        if (step.out.len > 0 and (step.file.len == 0 or more)) try d.printed(std.mem.trimEnd(u8, step.out, "\n"));
        try d.out.flush();
    }

    const Called = struct {
        name: []const u8 = "tool",
        arguments: std.json.Value = .null,

        fn of(a: std.mem.Allocator, json: []const u8) !Called {
            var c: Called = .{};
            const v = js.parse(a, json) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else c;
            if (v != .object) return c;
            if (v.object.get("name")) |n| if (n == .string) {
                c.name = n.string;
            };
            c.arguments = v.object.get("arguments") orelse .null;
            return c;
        }
    };

    fn onTool(ctx: *anyopaque, call_json: []const u8, sum: []const u8, output: []const u8, ok: bool, ms: i64) !void {
        const d = cast(ctx);
        d.lock.lockUncancelable(d.io);
        defer d.lock.unlock(d.io);
        d.st.tool_len = 0; // the tool is done: the live line takes the next phase
        var arena_state = std.heap.ArenaAllocator.init(d.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        // one line; under it the change, or what the command said
        d.stopLiveLocked();
        try d.closeThinkingLocked();
        const asked = d.asked; // its line and its change stand above the question already
        d.asked = false;
        try d.gap(.step);
        d.started = true;
        const call = try Called.of(a, call_json);
        const args = try js.text(a, call.arguments); // (a whole file, when one was written)
        var buf: [384]u8 = undefined;
        d.keepStep(call_json, tools.oneLine(a, &buf, call.name, args, sum), output, ok);
        const hunk = ok and std.mem.startsWith(u8, output, "@@ ");
        // how it went, at the line's end; a failed command's first line says it ("exit 1")
        var how: []const u8 = "";
        var said_ = output;
        if (!ok and std.mem.eql(u8, call.name, "run_command")) {
            const nl = std.mem.indexOfScalar(u8, output, '\n') orelse output.len;
            how = output[0..nl];
            said_ = output[@min(nl + 1, output.len)..];
        } else if (hunk) {
            how = d.changes(output);
        } else if (!ok and !d.color) {
            how = "failed"; // (else the dot is red)
        } else if (ms >= 2000 and !asked) {
            var tb: [24]u8 = undefined;
            how = try a.dupe(u8, @import("remote_info.zig").took(&tb, ms));
        }
        if (how.len > 0 and d.steps.items.len > 0) {
            const k = &d.steps.items[d.steps.items.len - 1];
            k.how = d.gpa.dupe(u8, how) catch &.{};
            d.steps_bytes += k.how.len;
        }
        if (d.steps.items.len > 0) d.steps.items[d.steps.items.len - 1].head = !asked;
        if (hunk) d.keepFile(output);
        // a click opens it where it stands (loop.zig)
        if (d.flows) try d.out.print(Screen.block ++ "s;{d}\x07", .{d.step_id});
        defer if (d.flows) {
            d.out.writeAll(Screen.block ++ "\x07") catch {};
            d.out.flush() catch {};
        };
        if (!asked) {
            var s = tools.oneLine(a, &buf, call.name, args, sum);
            if (hunk) s = s[0 .. std.mem.lastIndexOf(u8, s, " at line ") orelse s.len]; // the change has the number
            const hue = if (ok) tools.hue(call.name) else "\x1b[31m";
            try d.bullet(hue);
            try d.stepLine(s, how, !ok, hue);
        } else if (!ok and how.len > 0) try d.under(how, 1, true);
        const look: tools.Look = .{ .color = d.color, .margin = d.margin(), .width = d.width -| 1, .th = d.th, .flows = d.flows };
        d.tall = asked;
        if (hunk) {
            d.tall = true;
            var cut = look;
            if (tools.longFile(output)) cut.most = tools.file_rows;
            try tools.renderHunk(d.out, output, cut);
        } else if (ok and tools.isEdit(call.name, args)) {
            if (tools.editDiff(output)) |ed| {
                const c = tools.diffCounts(ed.old, ed.new);
                try d.out.print("\x1b[2m+{d} -{d}\x1b[0m\n", .{ c.add, c.del });
                try tools.renderDiff(d.out, ed.old, ed.new, d.color);
            } else try d.under(if (output.len > 0) output else if (asked) sum else "", 20, false);
        } else if (ok and asked and (std.mem.eql(u8, call.name, "edit_file") or std.mem.eql(u8, call.name, "write_file"))) {
            // the change stands above
        } else if (!ok or asked or std.mem.eql(u8, call.name, "run_command") or std.mem.eql(u8, call.name, "ask_user")) {
            // (what it is stands above already)
            try d.under(if (output.len > 0) said_ else if (!asked) "" else if (std.mem.eql(u8, call.name, "run_command")) (if (ok) "No output" else sum) else sum, 6, false);
        }
        if (!d.flows) try d.out.flush();
    }

    /// "Ran zig build test   exit 1": what was done stands out, how it went steps back. A long
    /// one takes two rows (Ctrl+O has all of it).
    fn stepLine(d: *Display, s: []const u8, how: []const u8, bad: bool, hue: []const u8) !void {
        const between = if (how.len > 0) text.sep else "";
        const room = @max(d.width, 24) - 1 - d.margin() - 2;
        const tail = text.width(between) + text.width(how);
        const verb = std.mem.indexOfScalar(u8, s, ' ') orelse s.len;
        const cut = if (text.width(s) + tail <= room) s.len else @max(verb, breakAt(s, room));
        if (d.color) try d.out.print("{s}\x1b[1m{f}\x1b[0m{f}", .{ hue, text.safe(s[0..verb]), text.safe(std.mem.trimEnd(u8, s[verb..cut], " ")) }) else try d.out.print("{f}", .{text.safe(std.mem.trimEnd(u8, s[0..cut], " "))});
        if (cut < s.len) {
            var b: [400]u8 = undefined;
            if (!d.flows) {
                try d.out.writeAll("\n");
                try d.indent();
                try d.out.writeAll("  ");
            } else if (s[cut - 1] == ' ') try d.out.writeAll(" ");
            try d.out.print("{f}", .{text.safe(wrap.truncate(&b, s[cut..], room -| tail))});
        }
        try d.out.print("{s}{s}{f}{s}\n", .{ between, if (!d.color) "" else if (bad) "\x1b[31m" else "\x1b[2m", text.safe(how), if (d.color) "\x1b[0m" else "" });
    }

    /// Where a row of `free` columns ends in `s`: after a space, or in a word that is too long.
    fn breakAt(s: []const u8, free: usize) usize {
        var i: usize = 0;
        var w: usize = 0;
        var gap_at: usize = 0;
        while (i < s.len) {
            const n = text.next(s, i);
            w += text.width(s[i..n]);
            if (w > free) break;
            i = n;
            if (s[i - 1] == ' ') gap_at = i;
        }
        if (i == s.len) return i;
        return if (gap_at > i / 2) gap_at else @max(i, text.next(s, 0));
    }

    fn bullet(d: *Display, colour: []const u8) !void {
        try d.flow(2, false);
        try d.indent();
        if (d.color) try d.out.print("{s}●\x1b[0m ", .{colour}) else try d.out.writeAll("● ");
    }

    /// What the user's own command said: all of it, up to a screenful's worth.
    pub fn printed(d: *Display, s: []const u8) !void {
        try d.gap(.step);
        d.tall = true;
        const max = 200;
        var it = std.mem.splitScalar(u8, s, '\n');
        const over = (std.mem.count(u8, s, "\n") + 1) -| max;
        var n: usize = 0;
        while (it.next()) |l| : (n += 1) if (n >= over and (n > 0 or l.len > 0)) {
            if (n == over and over > 0) try d.out.print("  … {d} lines before this\n", .{over});
            try d.flow(0, true);
            try d.indent();
            try d.out.print("{f}\n", .{text.safe(std.mem.trimEnd(u8, l, "\r"))});
        };
        try d.out.flush();
    }

    /// What a step gave, under its line: `max` lines, each cut to the width.
    fn under(d: *Display, s: []const u8, max: usize, bad: bool) !void {
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, s, " \r\n"), '\n');
        var n: usize = 0;
        while (it.next()) |l| {
            if (std.mem.trim(u8, l, " \t\r").len == 0 or std.mem.trim(u8, l, "-=_*~ \t\r").len == 0) continue; // nothing to read
            if (n == max) break;
            d.tall = true;
            n += 1;
            var b: [400]u8 = undefined;
            const t = wrap.truncate(&b, l[0..@min(l.len, 380)], @max(d.width, 14) - 4 - d.margin());
            try d.flow(2, true);
            try d.indent();
            try d.out.print("  {s}{f}{s}\n", .{ if (!d.color) "" else if (bad) "\x1b[31m" else "\x1b[2m", text.safe(t), if (d.color) "\x1b[0m" else "" });
        }
    }

    /// What an approval question is about, above it: a change (its file, then the diff) or
    /// a command, every line of it.
    fn onDiff(ctx: *anyopaque, what: []const u8, diff: []const u8) !void {
        const d = cast(ctx);
        d.lock.lockUncancelable(d.io);
        defer d.lock.unlock(d.io);
        d.st.tool_len = 0;
        d.stopLiveLocked();
        try d.closeThinkingLocked();
        try d.gap(.step);
        d.started = true;
        var it = std.mem.splitScalar(u8, what, '\n');
        try d.bullet("\x1b[2m");
        const first = it.first();
        const verb = if (d.color) std.mem.indexOfScalar(u8, first, ' ') orelse 0 else 0;
        if (verb > 0) try d.out.print("\x1b[1m{f}\x1b[0m", .{text.safe(first[0..verb])});
        try d.wrapped(first[verb..], verb, 2);
        if (diff.len > 0) try d.out.print("{s}{s}{s}{s}", .{ text.sep, if (d.color) "\x1b[2m" else "", d.changes(diff), if (d.color) "\x1b[0m" else "" });
        try d.out.writeAll("\n");
        while (it.next()) |l| {
            try d.flow(6, false);
            try d.indent();
            try d.out.writeAll("      ");
            try d.wrapped(l, 0, 6);
            try d.out.writeAll("\n");
        }
        if (diff.len > 0) try tools.renderHunk(d.out, diff, .{ .color = d.color, .margin = d.margin(), .width = d.width -| 1, .th = d.th, .flows = d.flows });
        d.asked = true;
        try d.out.flush();
    }

    /// All of `s`, `used` columns into its first row; the rows after it stand `hang` in.
    fn wrapped(d: *Display, s: []const u8, used: usize, hang: usize) !void {
        if (d.flows) return d.out.print("{f}", .{text.safe(s)});
        const room = @max(d.width, 24) - 1 - d.margin() - hang;
        var left = s;
        var free = room -| used;
        while (text.width(left) > free) {
            const cut = breakAt(left, free);
            try d.out.print("{f}\n", .{text.safe(std.mem.trimEnd(u8, left[0..cut], " "))});
            left = left[cut..];
            free = room;
            try d.indent();
            try d.out.splatByteAll(' ', hang);
        }
        try d.out.print("{f}", .{text.safe(left)});
    }

    /// "+2 -1" of a hunk.
    fn changes(d: *Display, hunk: []const u8) []const u8 {
        var add: usize = 0;
        var del: usize = 0;
        var it = std.mem.splitScalar(u8, hunk, '\n');
        while (it.next()) |l| if (l.len > 0) {
            add += @intFromBool(l[0] == '+');
            del += @intFromBool(l[0] == '-');
        };
        return std.fmt.bufPrint(&d.count_buf, "+{d} -{d}", .{ add, del }) catch "";
    }

    fn onApproveDecision(ctx: *anyopaque, name: []const u8, args: []const u8, conv: []const u8) ![]const u8 {
        _ = conv;
        const d = cast(ctx);
        if (d.panel) |p| return d.allow(p, name, args);
        const ask = d.ask orelse return error.NoApproval;
        {
            d.lock.lockUncancelable(d.io);
            defer d.lock.unlock(d.io);
            d.stopLiveLocked();
            d.once = std.mem.eql(u8, name, @import("turn.zig").once);
            var buf: [256]u8 = undefined;
            try d.out.print("{f}", .{text.safe(if (d.once) "  Allow? [y/n] " else if (d.asked) "  Allow? [y/n/always] " else tools.approvalLine(&buf, name, args, d.width))});
            try d.out.flush();
        }
        return sinkDecision(try ask.f(ask.ctx, d.out));
    }

    /// The allow prompt, in the box; what it is about stands above it already, or is put
    /// there. `args` may say why it asks and what an "always" would cover.
    fn allow(d: *Display, p: anytype, name: []const u8, args: []const u8) ![]const u8 {
        var arena = std.heap.ArenaAllocator.init(d.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const eq = std.mem.eql;
        const once = eq(u8, name, @import("turn.zig").once);
        const command = once or eq(u8, name, "run_command");
        const change = eq(u8, name, "edit_file") or eq(u8, name, "write_file");
        const page = if (eq(u8, name, "fetch_url")) tools.address(a, args) else null; // whole: what would go out shows
        {
            d.lock.lockUncancelable(d.io);
            defer d.lock.unlock(d.io);
            d.stopLiveLocked();
            if (!d.asked) { // a server tool: the whole call
                try d.closeThinkingLocked();
                try d.gap(.step);
                try d.bullet("\x1b[2m");
                try d.out.print("{s}{f}{s} {f}\n", .{ if (d.color) "\x1b[1m" else "", text.safe(if (page != null) "Open" else name), if (d.color) "\x1b[0m" else "", text.safe(page orelse args) });
            }
            try d.out.flush();
        }
        const Say = struct { ask: []const u8 = "", yes: []const u8 = "Yes", why: []const u8 = "", always: []const u8 = "", path: []const u8 = "", logins: bool = false };
        const say = std.json.parseFromSliceLeaky(Say, a, args, .{ .ignore_unknown_fields = true }) catch Say{};
        var cs: [3]panel_zig.Choice = undefined;
        var n: usize = 1;
        cs[0] = .{ .label = say.yes, .letter = 'y' };
        if (page == null and (say.always.len > 0 or !once)) {
            cs[n] = .{ .label = if (command and say.always.len > 0) try std.fmt.allocPrint(a, "Always for {s}", .{say.always}) else "Always in this chat", .letter = 'a' };
            n += 1;
        }
        cs[n] = .{ .label = "No", .letter = 'n' };
        const q = [_]panel_zig.Question{.{
            .text = if (say.ask.len > 0) say.ask else if (say.logins) "Run this outside the sandbox?" else if (command) "Run this?" else if (change) try std.fmt.allocPrint(a, "Change {s}?", .{if (say.path.len > 0) say.path else "this file"}) else if (page != null) "Open this page?" else try std.fmt.allocPrint(a, "Use {s}?", .{name}),
            .note = if (page == null) say.why else if (@import("../../tools/url_out.zig").carries(page.?)) "Its address holds something that looks like a key. Nothing of yours should go out in it." else "You have not named this site. A yes holds for it in this chat.",
            .choices = cs[0 .. n + 1],
            .other = "No, and say what to do instead",
        }};
        var box: Panel = .init(d.gpa, "", &q);
        defer box.deinit();
        p.f(p.ctx, &box);
        if (box.state != .done) return "deny";
        const w = box.words(0);
        if (w.len > 0) {
            d.words.clearRetainingCapacity();
            try d.words.print(d.gpa, "deny: {s}", .{w});
            return d.words.items;
        }
        return if (box.chose(0, 0)) "allow" else if (box.chose(0, n)) "deny" else "always";
    }

    fn onQuestions(ctx: *anyopaque, a: std.mem.Allocator, qs: []const panel_zig.Question) anyerror!?[]const []const u8 {
        const d = cast(ctx);
        const p = d.panel orelse return null;
        {
            d.lock.lockUncancelable(d.io);
            defer d.lock.unlock(d.io);
            d.stopLiveLocked();
            try d.closeThinkingLocked();
            try d.out.flush();
        }
        var box: Panel = .init(d.gpa, "Ask", qs);
        defer box.deinit();
        p.f(p.ctx, &box);
        if (box.state != .done) return null;
        const out = try a.alloc([]const u8, qs.len);
        const b = try a.alloc(u8, 4096);
        for (out, 0..) |*o, i| o.* = try a.dupe(u8, box.answer(b, i));
        return out;
    }

    /// Parse y/n/always from an answer line (via files.parseAnswer).
    pub fn parseApproval(ans: []const u8) enum { allow, deny, always } {
        return switch (files.parseAnswer(ans)) {
            .allow => .allow,
            .always => .always,
            .deny => .deny,
        };
    }

    /// An answer's text from before (replay.zig).
    pub fn told(d: *Display, s: []const u8) !void {
        if (s.len == 0) return;
        try d.gap(.text);
        d.md = .{ .out = d.out, .color = d.color, .width = d.textWidth(), .margin = d.margin(), .flows = d.flows, .th = d.th, .gpa = d.gpa };
        try d.md.feed(s);
        try d.md.finish();
        d.last = .note; // it is closed
    }

    /// Before the request: the spinner shows at once.
    pub fn begin(d: *Display) void {
        if (d.tty) d.width = term.width(1);
        // a column short of the edge: a full line leaves the cursor in no pending wrap
        d.md = .{ .out = d.out, .color = d.color, .width = d.textWidth(), .margin = d.margin(), .flows = d.flows, .th = d.th, .gpa = d.gpa };
        d.dim = .{ .out = d.out, .color = d.color, .width = d.textWidth(), .margin = d.margin(), .flows = d.flows, .markdown = false, .base = "\x1b[2;3m" };
        d.think = .none;
        d.think_n = 0;
        d.started = false;
        d.startLive() catch {};
    }

    /// The live line and its ticker, from now.
    fn startLive(d: *Display) !void {
        if (d.docked) {
            d.lock.lockUncancelable(d.io);
            defer d.lock.unlock(d.io);
            d.st = .{};
            d.t0 = std.Io.Timestamp.now(d.io, .awake);
            return;
        }
        if (!d.color) return;
        if (d.ticker) |t| t.join(); // it ended with the last live line
        d.ticker = null;
        d.st = .{};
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
        d.stopLive();
        try d.closeThinking();
        try d.md.finish();
        try d.out.flush();
    }

    /// Free the kept last tool call (Ctrl+O copy).
    pub fn deinit(d: *Display) void {
        d.words.deinit(d.gpa);
        while (d.steps.items.len > 0) d.dropStep();
        d.steps.deinit(d.gpa);
        d.steps = .empty;
    }

    /// The ticker: wakes every 10 ms (so stopping is quick), redraws every 80 ms.
    fn run(d: *Display) void {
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
    fn home(d: *Display) void {
        const up = live.rows(d.widths[0..d.lines], d.width) -| 1;
        if (up > 0) d.out.print("\x1b[{d}A", .{up}) catch {};
    }

    /// Redraw the live area in place (under `lock` once the ticker runs), as one
    /// synchronized update (terminals without it ignore the marks): no flicker.
    fn draw(d: *Display) void {
        d.out.writeAll("\x1b[?2026h") catch {};
        d.home();
        const t = if (d.st.phase == .thinking) d.think_start else d.t0;
        d.lines = live.frame(d.out, &d.st, d.tick, secondsSince(d.io, t), d.width, &d.widths) catch 0;
        d.out.writeAll("\x1b[J\x1b[?2026l") catch {};
    }

    /// Erase the live area and stop the ticker. Caller holds `lock` (Locked) or not.
    fn stopLiveLocked(d: *Display) void {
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

    fn cast(ctx: *anyopaque) *Display {
        return @ptrCast(@alignCast(ctx));
    }

    fn onStop(ctx: *anyopaque) bool {
        const d = cast(ctx);
        const p = d.poll orelse return false;
        return p.f(p.ctx);
    }

    fn onProgress(ctx: *anyopaque, done: usize, total: usize) void {
        const d = cast(ctx);
        d.lock.lockUncancelable(d.io);
        defer d.lock.unlock(d.io);
        d.st.done = done;
        d.st.total = total;
    }

    fn onWriting(ctx: *anyopaque, name: []const u8, what: []const u8, lines: usize, tokens: usize) void {
        const d = cast(ctx);
        if (d.docked and d.last == .text) { // its last word is still held back
            d.md.finish() catch {};
            d.out.flush() catch {};
        }
        d.lock.lockUncancelable(d.io);
        defer d.lock.unlock(d.io);
        if (tokens < d.call_n) d.call_n = 0; // the next call
        d.chunks += tokens - d.call_n;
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
    }

    /// Counted by who reads the reply, instead of an event a token.
    fn onWrote(ctx: *anyopaque, tokens: usize) void {
        const d = cast(ctx);
        d.lock.lockUncancelable(d.io);
        defer d.lock.unlock(d.io);
        d.chunks = tokens;
    }

    fn onThinking(ctx: *anyopaque, bytes: []const u8) !void {
        const d = cast(ctx);
        if (d.think == .none) {
            d.think_start = std.Io.Timestamp.now(d.io, .awake);
            d.think = if (d.show_thinking) .shown else .live;
            if (d.think == .shown) {
                d.stopLive();
                try d.gap(.thought);
            }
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
        d.st.phase = .thinking;
        d.chunks += @intFromBool(bytes.len > 0);
        d.st.gen_tokens = d.think_n;
        d.st.addThinking(bytes);
    }

    fn onText(ctx: *anyopaque, bytes: []const u8) !void {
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
            d.chunks += 1;
        }
        if (d.last != .text) try d.gap(.text);
        d.fit();
        try d.md.feed(b);
        try d.out.flush();
    }

    /// Of prose: past about 100 columns the eye loses its line. Commands, code and changes take all.
    pub fn textWidth(d: *const Display) usize {
        return @min(d.width -| 1, read_width + d.margin());
    }

    /// A resized terminal: wrap the rest at the new width.
    fn fit(d: *Display) void {
        if (!d.tty) return;
        const w = term.width(1);
        if (w == d.width) return;
        d.width = w;
        d.md.width = d.textWidth();
        d.dim.width = d.textWidth();
    }

    fn closeThinkingLocked(d: *Display) !void {
        var buf: [512]u8 = undefined;
        switch (d.think) {
            .none, .done => return,
            .shown => {
                try d.dim.finish();
                if (d.color) try d.out.writeAll(summary(&buf, secondsSince(d.io, d.think_start)));
            },
            .live => if (d.color and secondsSince(d.io, d.think_start) >= shown_after) { // a short one says nothing
                try d.gap(.thought);
                try d.indent();
                try d.out.writeAll(summary(&buf, secondsSince(d.io, d.think_start)));
            },
        }
        d.think = .done;
    }

    fn closeThinking(d: *Display) !void {
        return d.closeThinkingLocked();
    }

    /// "Thought for 12s", one dim line.
    fn summary(buf: []u8, secs: f64) []const u8 {
        return std.fmt.bufPrint(buf, "\x1b[2mThought for {d:.0}s\x1b[0m\n", .{secs}) catch "";
    }
};

fn secondsSince(io: std.Io, t: std.Io.Timestamp) f64 {
    const ns = t.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds;
    return @as(f64, @floatFromInt(ns)) / 1e9;
}

test "what goes on: reading, thinking, a file being written, and the tokens of the whole exchange" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = false, .docked = true, .gpa = std.testing.allocator };
    d.t0 = std.Io.Timestamp.now(d.io, .awake);
    d.think_start = d.t0;
    d.md = .{ .out = &out.writer, .color = false };
    const s = d.sink();
    var b: [256]u8 = undefined;
    var t: [600]u8 = undefined;
    d.began();
    s.progress.?(s.ctx, 4096, 8400);
    try std.testing.expectEqualStrings("Reading", d.now(&b, &t, 40).what);
    try std.testing.expectEqual([2]usize{ 4096, 8400 }, d.now(&b, &t, 40).read);
    try s.thinking(s.ctx, "The test fails.\nSo ");
    const n = d.now(&b, &t, 40);
    try std.testing.expectEqualStrings("The test fails.\nSo\n", n.thought);
    s.writing.?(s.ctx, "write_file", "a/b.py", 1, 8);
    s.writing.?(s.ctx, "write_file", "a/b.py", 12, 96);
    const w = d.now(&b, &t, 40);
    try std.testing.expectEqualStrings("Writing a/b.py, line 12", w.what);
    try std.testing.expectEqualStrings("", w.thought);
    try std.testing.expectEqual(@as(usize, 97), w.tokens);
    d.counted(120); // the server's own count
    s.writing.?(s.ctx, "run_command", "", 1, 8);
    try std.testing.expectEqual(@as(usize, 128), d.now(&b, &t, 40).tokens);
}

test "a thought is one short line afterwards" {
    var buf: [512]u8 = undefined;
    var vis: [512]u8 = undefined;
    try std.testing.expectEqualStrings("Thought for 12s\n", live.strip(&vis, Display.summary(&buf, 12.2)));
}

fn never(_: *anyopaque) bool {
    return false;
}

test "approvals: always allows (not denied), y allows, empty denies" {
    try std.testing.expect(Display.parseApproval("always") == .always);
    try std.testing.expect(Display.parseApproval("y") == .allow);
    try std.testing.expect(Display.parseApproval("") == .deny);
    try std.testing.expectEqualStrings("always", Display.sinkDecision("always"));
    try std.testing.expectEqualStrings("allow", Display.sinkDecision("y"));
    try std.testing.expectEqualStrings("deny", Display.sinkDecision("n"));
}

test "a remote tool_start shows in the live line and tool_end clears it" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = false, .width = 80, .gpa = std.testing.allocator };
    d.begin();
    const s = d.sink();
    try s.tool_start.?(s.ctx, "Bash zig build test");
    try std.testing.expectEqual(@as(usize, 19), d.st.tool_len);
    try s.tool.?(s.ctx, "{}", "Bash zig build test", "ok output", true, 12);
    try std.testing.expectEqual(@as(usize, 0), d.st.tool_len);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Bash zig build test") != null);
    try d.end();
    d.deinit();
}

test "an edit tool result shows its diff and counts" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = false, .width = 80, .gpa = std.testing.allocator };
    d.begin();
    const s = d.sink();
    try s.tool.?(s.ctx, "{\"name\":\"edit_file\",\"arguments\":{\"path\":\"a.zig\",\"old\":\"x\\n\",\"new\":\"y\\n\"}}", "Edit a.zig", "--- old\nx\n+++ new\ny\n", true, 3);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Edit a.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "+1 -1") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "- x") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "+ y") != null);
    try d.end();
    d.deinit();
}

test "per-line arena: tool lines do not leak on the GPA" {
    // onTool parses/summarises in a per-line arena freed on return; with the
    // testing allocator any leak of parse/valueAlloc memory fails this test.
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = false, .width = 80, .gpa = std.testing.allocator };
    d.begin();
    const s = d.sink();
    try s.tool.?(s.ctx, "{\"name\":\"read_file\",\"arguments\":{\"path\":\"src/x.zig\"}}", "", "fn main(){}", true, 1);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Read src/x.zig") != null);
    try d.end();
    d.deinit();
}

test "plain output is the reply alone; a terminal gets the spinner and its cursor back" {
    for ([_]bool{ false, true }) |color| {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = color, .width = 40 };
        var dummy: u8 = 0;
        d.poll = .{ .ctx = &dummy, .f = never };
        d.begin();
        const s = d.sink();
        s.progress.?(s.ctx, 3, 9);
        try s.thinking(s.ctx, "Let me think about this.");
        try s.text(s.ctx, "\n\nHello **there**, a reply long enough to wrap.");
        try d.end();
        const got = out.written();
        if (!color) {
            try std.testing.expectEqualStrings("Hello **there**, a reply long enough to wrap.\n", got);
            continue;
        }
        const hide = std.mem.indexOf(u8, got, "\x1b[?25l").?;
        try std.testing.expect(std.mem.lastIndexOf(u8, got, "\x1b[?25h").? > hide);
        try std.testing.expect(std.mem.indexOf(u8, got, "Thought") != null);
        try std.testing.expect(std.mem.indexOf(u8, got, "\x1b[1mthere") != null);
    }
}

test "tool text never reaches the terminal with control bytes; our colours and UTF-8 stay" {
    const evil = "a\x1b]52;c;QUJD\x07b\x1b[2Jc\xc2\x9bd\r e\xe6\x97\xa5 \xf0\x9f\x91\x8d";
    const clean = "abc e日 👍";
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = true, .width = 80, .gpa = std.testing.allocator };
    // the summary line (model-supplied command), a failed result, a non-diff edit result
    try d.sink().tool.?(d.sink().ctx, "{\"name\":\"run_code\",\"arguments\":{\"cmd\":\"" ++ "x\\u001b]0;t\\u0007y" ++ "\"}}", "", evil, false, 5);
    try d.sink().tool.?(d.sink().ctx, "{\"name\":\"write_file\",\"arguments\":{\"path\":\"a\"}}", "Edit a", evil, true, 5);
    try d.expandLast();
    var bad: usize = 0;
    var i: usize = 0;
    const w = out.written();
    while (i < w.len) : (i += 1) {
        if (w[i] == 0x1b) { // only our own SGR colours: ESC [ digits/; m
            var j = i + 1;
            if (j < w.len and w[j] == '[') j += 1 else bad += 1;
            while (j < w.len and (std.ascii.isDigit(w[j]) or w[j] == ';')) j += 1;
            if (j < w.len and w[j] == 'm') i = j else bad += 1;
        } else if (w[i] == 7 or w[i] == '\r') bad += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), bad);
    try std.testing.expect(std.mem.indexOf(u8, w, clean) != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "\x1b[31m") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "]0;t") != null); // the ESC went, the rest is plain text
    d.deinit();
}

test "the approval question is filtered too" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = false, .width = 100, .gpa = std.testing.allocator };
    const Ask = struct {
        fn f(_: *anyopaque, _: ?*std.Io.Writer) anyerror![]const u8 {
            return "n";
        }
    };
    var dummy: u8 = 0;
    d.ask = .{ .ctx = &dummy, .f = Ask.f };
    _ = try d.sink().approve.?(d.sink().ctx, "run_code", "{\"cmd\":\"ls\\u001b]52;c;QQ==\\u0007\"}", "c");
    try std.testing.expect(std.mem.indexOfScalar(u8, out.written(), 0x1b) == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, out.written(), 7) == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "ls ]52") != null);
}

test "the question speaks of logins only for a command that has them" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = false, .gpa = std.testing.allocator };
    defer d.deinit();
    const Seen = struct {
        text: []const u8 = "",
        fn f(ctx: *anyopaque, p: *Panel) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.text = p.qs[0].text;
        }
    };
    var seen: Seen = .{};
    d.panel = .{ .ctx = &seen, .f = Seen.f };
    const s = d.sink();
    const once = @import("turn.zig").once;
    _ = try s.approve.?(s.ctx, once, "{\"why\":\"x\",\"always\":\"\",\"logins\":false}", "");
    try std.testing.expectEqualStrings("Run this?", seen.text);
    _ = try s.approve.?(s.ctx, "run_command", "{\"why\":\"x\",\"always\":\"git push\",\"logins\":true}", "");
    try std.testing.expectEqualStrings("Run this outside the sandbox?", seen.text);
}

test "chat display: one blank line between kinds of things, none within one; a thought heads its steps" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const th: theme.Theme = .{};
    var d: Display = .{ .out = undefined, .io = std.testing.io, .color = true, .gpa = std.testing.allocator };
    d.dock(&out.writer, &th);
    d.width = 60;
    defer d.deinit();
    const s = d.sink();
    try d.said("fix it\nplease");
    d.begin();
    try s.thinking(s.ctx, "Look first.");
    try d.end();
    try s.tool.?(s.ctx, "{\"name\":\"read_file\"}", "Read a.zig, 7 lines", "", true, 1);
    try s.tool.?(s.ctx, "{\"name\":\"run_command\"}", "Ran ls", "a\n-----\nb", true, 1);
    try s.tool.?(s.ctx, "{\"name\":\"read_file\"}", "Read b.zig, 2 lines", "", true, 1);
    d.begin();
    try s.text(s.ctx, "\nDone.\n\n");
    try d.end();
    try d.said("/stats");
    var vis: [600]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\▌ fix it
        \\▌ please
        \\
        \\  Thought for 0s
        \\  ● Read a.zig, 7 lines
        \\  ● Ran ls
        \\    a
        \\    b
        \\
        \\  ● Read b.zig, 2 lines
        \\
        \\  Done.
        \\
        \\› /stats
        \\
    , live.strip(&vis, out.written()));
}

test "a step opens with all that it said: the command whole, the change, and nothing once it is dropped" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = true, .gpa = a, .width = 40, .docked = true, .flows = true };
    defer d.deinit();
    const s = d.sink();
    try s.tool.?(s.ctx, "{\"name\":\"run_command\",\"arguments\":{\"command\":\"make all\\ntest\"}}", "Ran make all", "exit 2\n… 2 more lines (Ctrl+O)\nthree", false, 5);
    try s.tool_all.?(s.ctx, "one\ntwo\nthree\n[exit 2]");
    try s.tool.?(s.ctx, "{\"name\":\"edit_file\",\"arguments\":{\"path\":\"a\"}}", "Changed a at line 3.", "@@ -3,1 +3,1 @@\n-x\n+y\n", true, 5);
    try s.tool_all.?(s.ctx, "Changed a at line 3.");
    try std.testing.expect(std.mem.count(u8, out.written(), Screen.block ++ "s;") == 2 and std.mem.count(u8, out.written(), Screen.block ++ "\x07") == 2);
    for ([_]struct { u32, bool, []const u8 }{
        .{ 1, true, "● Ran make all   exit 2    test    one    two    three    [exit 2]" },
        .{ 2, true, "● Changed a at line 3   +1 -1      3 -x      3 +y" },
        .{ 3, false, "" },
    }) |x| {
        var o: std.ArrayList(u8) = .empty;
        defer o.deinit(a);
        try std.testing.expectEqual(x[1], try d.whole(a, x[0], &o));
        var b: [600]u8 = undefined;
        const got = live.strip(&b, o.items);
        const flat = try std.mem.replaceOwned(u8, a, got, "\n", "");
        defer a.free(flat);
        try std.testing.expectEqualStrings(x[2], std.mem.trim(u8, flat, " "));
    }
}

test "a long command that asks is wrapped inside the margin" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = false, .gpa = std.testing.allocator, .width = 40 };
    defer d.deinit();
    const s = d.sink();
    try s.diff.?(s.ctx, "Run mkdir -p lib && mv textutil.py lib/text.py && sed -i 's/textutil/lib.text/' test_text.py\necho aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "");
    var it = std.mem.splitScalar(u8, std.mem.trim(u8, out.written(), "\n"), '\n');
    var n: usize = 0;
    while (it.next()) |l| : (n += 1) {
        try std.testing.expect(text.width(l) < 40);
        if (n > 0) try std.testing.expect(std.mem.startsWith(u8, l, "  "));
    }
    try std.testing.expect(n >= 5);
}

test "a long step takes two rows inside the margin, how it went at the end" {
    for ([_]bool{ false, true }) |color| {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = color, .gpa = std.testing.allocator, .width = 60 };
        defer d.deinit();
        try d.stepLine("Ran mkdir -p lib && mv textutil.py lib/text.py && mv helpers lib/helpers && sed -i s/textutil/lib.text/ test_text.py", "exit 1", true, "\x1b[36m");
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.written(), "\n"));
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "\u{2026}") != null and std.mem.indexOf(u8, out.written(), "exit 1") != null);
        out.clearRetainingCapacity();
        try d.stepLine("Ran zig build test", "exit 1", true, "\x1b[36m");
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "\n"));
    }
}
