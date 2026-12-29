//! Where an exchange is shown: your message, the model's steps, its answer through the
//! Markdown renderer, blank lines between the kinds. What goes on right now shows in the
//! box at the bottom (loop.zig), or in a live line for a one-shot. Implements turn.Sink.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const Renderer = @import("render.zig").Renderer;
const Error = @import("render.zig").Error;
const Sink = @import("../turn.zig").Sink;
const live = @import("live.zig");
const term = @import("term.zig");
const text = @import("text.zig");
const wrap = @import("wrap.zig");
const tools = @import("../coding/tools.zig");
const files = @import("../typing/files.zig");
const theme = @import("theme.zig");
const Flow = @import("screen.zig").Flow;
const Screen = @import("screen.zig").Screen;
const js = @import("../../../server/api/formats/json_fast.zig");
const panel_zig = @import("panel.zig");
const Panel = panel_zig.Panel;
const Pictures = @import("pictures.zig");
const Picture = @import("../../../agent_tools/files/picture.zig").Picture;

/// A thought shorter than this (seconds) leaves no line.
const shown_after = if (@import("builtin").is_test) 0 else 8;

const deeds_zig = @import("deeds.zig");
const cap = @import("screen.zig").cap;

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
    files: ?@import("../permissions/places.zig").Places = null, // where the files are that an answer names (opens.zig)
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
    open: bool = false, // a text of the model's is being written
    /// what was done since the message, and from `since` on the work since the last text, for its one
    /// line (deeds.zig); `group`: its block on the screen
    deeds: std.ArrayList(Done) = .empty,
    deeds_ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    since: usize = 0,
    group: u32 = 0,
    alone: bool = false, // what comes now hangs under nothing: it begins with a dot
    question: struct { id: u32 = 0, last: Kind = .none, tall: bool = false, diff: []u8 = &.{} } = .{}, // what stands over a question goes once it is answered
    peek: ?*@import("../../../agent_tools/shell/shell.zig").Peek = null, // what the running command prints
    turn: ?@import("page.zig").Turn = null, // another text over the box
    /// the last steps in full, for Ctrl+O
    steps: std.ArrayList(Step) = .empty,
    steps_bytes: usize = 0,
    steps_most: usize = 4 << 20, // of those bytes
    step_id: u32 = 0,
    step_ms: i64 = 0, // how long the one took that is kept next
    texts: @import("../saved_chats/texts.zig").Texts = .{}, // what was said, for the row at the mouse
    gpa: std.mem.Allocator = std.heap.page_allocator,

    md: Renderer = undefined,
    dim: Renderer = undefined,
    think: enum { none, live, shown, done } = .none,
    think_start: std.Io.Timestamp = undefined,
    started: bool = false,
    fresh: bool = false, // nothing was answered in this chat yet (repl.zig)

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
    meter: live.Meter = .{},
    metered: bool = false, // Zinc's own model answers: `rate` follows what it writes
    clock: *const fn () i64 = @import("term.zig").nowMs, // when a piece came
    crew: @import("../subagents/crew.zig").Crew = .{}, // its subagents
    done_buf: [96]u8 = undefined,
    t0: std.Io.Timestamp = undefined,
    lock: std.Io.Mutex = .init,
    ticker: ?std.Thread = null,

    /// the last step has more than its one line
    tall: bool = false,
    about: []u8 = &.{}, // what the question that comes next is about
    held: []u8 = &.{}, // a command of the user's that nothing came of yet (command)
    under: ?usize = null, // so many notes stand under the last command
    pics: Pictures.Pictures = .{},

    /// `group`: the line it stands in; `change`: its hunk, all of it.
    /// `red`: it is broken still, and the reply is over.
    const Step = struct { id: u32, group: u32 = 0, ok: bool, red: bool = false, ms: i64 = 0, call: []u8, what: []u8, out: []u8, how: []u8 = &.{}, change: []u8 = &.{} };
    /// `step`: the one that is kept of it (0: none), `group`: its line on the screen (0: it has none there).
    const Done = struct { deed: deeds_zig.Deed, step: u32 = 0, group: u32 = 0, alone: bool = false };
    const max_steps = 400; // (Ctrl+O in the terminal's own history lists the last of them)

    fn keepStep(d: *Display, x: struct { id: u32 = 0, group: u32 = 0, ok: bool, call: []const u8, what: []const u8, out: []const u8, how: []const u8 = "", change: []const u8 = "" }) void {
        const g = d.gpa;
        if (x.id == 0) d.step_id += 1;
        d.steps.append(g, .{
            .id = if (x.id > 0) x.id else d.step_id,
            .group = x.group,
            .ok = x.ok,
            .ms = d.step_ms,
            .call = g.dupe(u8, x.call) catch &.{},
            .what = g.dupe(u8, x.what) catch &.{},
            .out = g.dupe(u8, x.out) catch &.{},
            .how = g.dupe(u8, x.how) catch &.{},
            .change = g.dupe(u8, x.change) catch &.{},
        }) catch return;
        d.steps_bytes += size(&d.steps.items[d.steps.items.len - 1]);
        while (d.steps.items.len > max_steps or (d.steps_bytes > d.steps_most and d.steps.items.len > 1)) d.dropStep();
    }

    fn size(s: *const Step) usize {
        return s.call.len + s.what.len + s.out.len + s.how.len + s.change.len;
    }

    fn dropStep(d: *Display) void {
        const s = d.steps.orderedRemove(0);
        d.steps_bytes -= size(&s);
        for ([_][]u8{ s.call, s.what, s.out, s.how, s.change }) |x| d.gpa.free(x);
    }

    pub fn dropSteps(d: *Display, l: *std.ArrayList(Step)) void {
        for (l.items) |s| for ([_][]u8{ s.call, s.what, s.out, s.how, s.change }) |x| d.gpa.free(x);
        l.deinit(d.gpa);
        l.* = .empty;
    }

    pub const Whole = enum { gone, under, all };

    /// What a click on `id` opens: rows for under it, or (`all`) the whole of it anew. A line for
    /// several steps opens into them, each to be opened by itself. (For the box's thread: it must
    /// not hold the box's lock.)
    pub fn whole(d: *Display, gpa: std.mem.Allocator, id: u32, o: *std.ArrayList(u8)) !Whole {
        d.lock.lockUncancelable(d.io);
        defer d.lock.unlock(d.io);
        var out: std.Io.Writer.Allocating = .fromArrayList(gpa, o);
        defer o.* = out.toArrayList();
        const w = &out.writer;
        var n: usize = 0;
        var one: ?*const Step = null;
        for (d.steps.items) |*x| if (x.group == id or x.id == id) {
            n += 1;
            one = x;
        };
        const s = one orelse return .gone;
        if (n > 1) {
            for (d.steps.items) |*x| if (x.group == id) {
                try w.print(Screen.block ++ "s;{d}\x07", .{x.id});
                try d.row(w, x);
                try w.writeAll(Screen.block ++ "\x07");
            };
            return .under;
        }
        if (s.change.len > 0) {
            try d.changed(w, s, false);
            if (std.mem.indexOfScalar(u8, std.mem.trimEnd(u8, s.out, "\n"), '\n') != null and !std.mem.startsWith(u8, s.out, "@@ ")) try d.body(w, s, 4); // (what a checker found)
            return .all;
        }
        // (the line only counts: what it was comes first, a step of several has said that already)
        if (s.id != id) try d.row(w, s);
        try d.body(w, s, 6);
        return .under;
    }

    /// One step of several: "    Ran make   exit 2   a.c:3: expected ';'".
    fn row(d: *Display, w: *std.Io.Writer, s: *const Step) !void {
        const c = d.color;
        try d.flowTo(w, 2, false);
        try w.splatByteAll(' ', d.margin() + 2);
        try w.print("{s}{f}{s}", .{ if (c) theme.dim else "", text.safe(s.what), if (c) theme.reset else "" });
        if (s.how.len > 0) try w.print("{s}{s}{f}{s}", .{ text.sep, if (!c) "" else if (s.ok) theme.good else if (s.red) theme.bad else theme.dim, text.safe(s.how), if (c) theme.reset else "" });
        try w.writeAll("\n");
    }

    const most_open = 5000; // lines

    /// All that a step said, `in` columns in; a command with more than its first line comes first.
    fn body(d: *Display, w: *std.Io.Writer, s: *const Step, in: usize) !void {
        const c = d.color;
        var ar = std.heap.ArenaAllocator.init(d.gpa);
        defer ar.deinit();
        const cmd = try commandOf(ar.allocator(), s.call);
        const dim, const off = if (c) .{ theme.dim, theme.reset } else .{ "", "" };
        if (cmd.len > 0 and (std.mem.indexOfScalar(u8, cmd, '\n') != null or std.mem.indexOf(u8, s.what, cmd) == null)) {
            var it = std.mem.splitScalar(u8, cmd, '\n');
            while (it.next()) |l| {
                try d.flowTo(w, in - d.margin(), true);
                try w.splatByteAll(' ', in);
                try w.print("{f}\n", .{text.safe(l)});
            }
        }
        const all = std.mem.trimEnd(u8, s.out, " \r\n");
        if (all.len == 0) return;
        var it = std.mem.splitScalar(u8, all, '\n');
        var n: usize = 0;
        while (it.next()) |l| : (n += 1) {
            try d.flowTo(w, in - d.margin(), true);
            try w.splatByteAll(' ', in);
            if (n == most_open) return w.print("{s}… {d} more lines, too many for here{s}\n", .{ dim, std.mem.count(u8, it.rest(), "\n") + 2, off });
            try w.print("{s}{f}{s}\n", .{ dim, text.safe(std.mem.trimEnd(u8, l, "\r")), off });
        }
    }

    fn commandOf(a: std.mem.Allocator, call: []const u8) ![]const u8 {
        const c = try Called.of(a, call);
        const v = c.arguments;
        if (v != .object) return "";
        const x = v.object.get(if (std.mem.eql(u8, c.name, "memory")) "more" else "command") orelse return ""; // (a note's fact stands in its line)
        return if (x == .string) x.string else "";
    }

    pub const Kind = enum { none, said, command, thought, step, deeds, answer, text, note, page, end };

    /// Every block begins with a dot, and an empty row stands before it: white for the model's words,
    /// grey for what was done, green for a change, yellow for what waits for you. The work stands right
    /// under the words it belongs to, without a dot. A command of the user's and its few words are one
    /// thing, and so are several of them.
    pub fn gap(d: *Display, next: Kind) Error!void {
        if (next != .deeds) try d.settle();
        try d.unhold();
        const was = d.last;
        const few = if (d.under) |n| n <= 2 else false;
        d.under = switch (next) {
            .command => 0,
            .note => if (d.under) |n| n + 1 else null,
            else => null,
        };
        const tall = d.tall;
        d.last = next;
        d.tall = false;
        try d.closeText();
        d.alone = was != .none or next != .note; // (the first lines of all have none)
        if (was == .none) return;
        const near = !tall and switch (next) {
            .deeds, .answer => was == .text or was == .answer or was == .deeds,
            .note => was == .note or was == .command,
            .command => was == .command or (was == .note and few),
            .thought => was == .thought,
            else => false,
        };
        d.alone = !near;
        if (!near) try d.out.writeAll("\n");
    }

    /// The margin of a block's first line, whose words are not the model's.
    pub fn dotted(d: *const Display, alone: bool) []const u8 {
        if (!d.docked) return "";
        return if (!alone) "  " else if (d.color) theme.dim ++ theme.dot ++ theme.reset ++ " " else theme.dot ++ " ";
    }

    fn closeText(d: *Display) Error!void {
        if (!d.open) return;
        d.open = false;
        try d.md.finish();
    }

    /// The work since the last text is done: its line stands.
    pub fn settle(d: *Display) Error!void {
        if (d.deeds.items.len == d.since) return;
        if (!d.flows) {
            // what stands in the terminal's own history can turn red no more: it is as it is by now
            for (d.since..d.deeds.items.len) |i| d.deeds.items[i].deed.red = deeds_zig.broken(d.deeds.items, i);
            try d.gap(.deeds);
            try d.deedLine(d.deeds.items[d.since..], d.alone);
        }
        d.since = d.deeds.items.len;
        d.group = 0;
    }

    fn deedLine(d: *Display, all: []const Done, alone: bool) !void {
        try d.flow(0, false);
        try d.out.writeAll(d.dotted(alone));
        try deeds_zig.write(d.out, all, d.color);
        try d.out.writeAll("\n");
    }

    /// The reply is over: the lines of what is broken still turn red, where they stand.
    pub fn turnOver(d: *Display) !void {
        d.lock.lockUncancelable(d.io);
        defer d.lock.unlock(d.io);
        try d.turnOverLocked();
        try d.out.flush();
    }

    fn turnOverLocked(d: *Display) !void {
        try d.settle();
        const all = d.deeds.items;
        var i: usize = 0;
        while (i < all.len) {
            const from = i;
            var red = false;
            while (i < all.len and (i == from or (all[i].group == all[from].group and all[i].group > 0))) : (i += 1) {
                const x = &all[i];
                if (x.group == 0 or !deeds_zig.broken(all, i)) continue;
                x.deed.red = true;
                red = true;
                for (d.steps.items) |*s| if (s.id == x.step) {
                    s.red = true;
                };
            }
            if (!red) continue;
            try d.out.print(Screen.block ++ "u;{d}\x07", .{all[from].group});
            try d.deedLine(all[from..i], all[from].alone);
            try d.out.writeAll(Screen.block ++ "\x07");
        }
        d.deeds.clearRetainingCapacity();
        d.since = 0;
        _ = d.deeds_ar.reset(.retain_capacity);
    }

    /// One more step into the line; on its own screen it grows where it stands.
    fn did(d: *Display, x: deeds_zig.Deed) !void {
        if (!d.flows) {
            try d.closeText(); // (what is said after it begins anew, and the line stands between the two)
            return d.deeds.append(d.gpa, .{ .deed = x });
        }
        if (d.group == 0) {
            try d.gap(.deeds);
            d.step_id += 1;
            d.group = d.step_id;
            try d.out.print(Screen.block ++ "s;{d}\x07", .{d.group});
        } else try d.out.print(Screen.block ++ "u;{d}\x07", .{d.group});
        const alone = if (d.deeds.items.len > d.since) d.deeds.items[d.since].alone else d.alone;
        try d.deeds.append(d.gpa, .{ .deed = x, .group = d.group, .alone = alone });
        try d.deedLine(d.deeds.items[d.since..], alone);
        try d.out.writeAll(Screen.block ++ "\x07");
    }

    /// A subagent is over, from its own thread: its line stands under the words that sent it. A click
    /// opens its answer, once the model has it (onTool).
    pub fn subOver(d: *Display, x_: ?*@import("../subagents/crew.zig").One, ok: bool, said_: []const u8) void {
        const x = x_ orelse return;
        d.lock.lockUncancelable(d.io);
        defer d.lock.unlock(d.io);
        if (!ok) x.why_n = put(&x.why, whyShort(said_));
        d.crew.end(x, ok);
        if (!d.docked) return;
        d.helped(x.title[0..x.title_n], ok, said_, x.ms) catch return;
        x.line = d.step_id;
        d.out.flush() catch {};
    }

    fn put(b: []u8, s: []const u8) usize {
        const t = text.completePrefix(s[0..@min(s.len, b.len)]);
        @memcpy(b[0..t.len], t);
        return t.len;
    }

    /// "Finished "Audit codecs"   31s", "Failed "Audit minis"   no connection   40s".
    fn helped(d: *Display, title: []const u8, ok: bool, said_: []const u8, ms: i64) !void {
        try d.settle();
        try d.gap(.deeds);
        d.step_id += 1;
        if (d.flows) try d.out.print(Screen.block ++ "s;{d}\x07", .{d.step_id});
        try d.flow(0, false);
        const dim, const off = if (d.color) .{ theme.dim, theme.reset } else .{ "", "" };
        try d.out.print("{s}{s}{s}{s}{s} \"{f}\"", .{ d.dotted(d.alone), if (ok or !d.color) dim else theme.bad, if (ok) "Finished" else "Failed", off, dim, text.safe(title) });
        var b: [24]u8 = undefined;
        const time = if (ms > 0) @import("under.zig").List.whole(&b, ms) else "";
        if (!ok) { // all of it in one row
            var cut: [400]u8 = undefined;
            const why = wrap.truncate(&cut, whyShort(said_), d.textWidth() -| (d.margin() + "Failed \"\"".len + text.width(title) + 2 * text.sep.len + time.len));
            if (why.len > 3) try d.out.print(text.sep ++ "{f}", .{text.safe(why)});
        }
        if (time.len > 0) try d.out.print(text.sep ++ "{s}", .{time});
        try d.out.print("{s}\n", .{off});
        if (d.flows) try d.out.writeAll(Screen.block ++ "\x07");
    }

    /// Of "It was cut off before its report: No connection to a.org could be made (its certificate). To let it
    /// finish ..." what fits into a line: "No connection to a.org could be made".
    fn whyShort(s_: []const u8) []const u8 {
        var s = std.mem.trim(u8, s_[0 .. std.mem.indexOfScalar(u8, s_, '\n') orelse s_.len], " ");
        const lead = @import("../subagents/mates.zig").cut_off;
        if (std.mem.startsWith(u8, s, lead)) s = s[lead.len..];
        for ([_][]const u8{ ". ", " (" }) |x| s = s[0 .. std.mem.indexOf(u8, s, x) orelse s.len];
        return std.mem.trimEnd(u8, s, ". ");
    }

    fn titleOf(args: std.json.Value, sum: []const u8) []const u8 {
        if (args == .object) if (args.object.get("title")) |t| if (t == .string and t.string.len > 0) return t.string;
        const from = std.mem.indexOf(u8, sum, ": ") orelse return "a subagent"; // "Subagent: Audit codecs, 3 steps"
        const end_ = std.mem.lastIndexOf(u8, sum, ", $") orelse sum.len; // (where it cost something)
        return sum[from + 2 .. std.mem.lastIndexOf(u8, sum[0..end_], ", ") orelse end_];
    }

    /// What nothing may fold away stands right under the line.
    fn warned(d: *Display, s: []const u8) !void {
        try d.settle();
        try d.flow(0, false);
        try d.indent();
        try d.out.print("{s}{f}{s}\n", .{ if (d.color) theme.warn else "", text.safe(s), if (d.color) theme.reset else "" });
    }

    /// What stands over a question, to be taken away once it is answered: what came of it has its
    /// place in the line, or is a change like any other.
    fn askBegins(d: *Display, diff: []const u8) !void {
        try d.settle();
        try d.closeText();
        d.gpa.free(d.question.diff);
        d.step_id += 1;
        d.question = .{ .id = d.step_id, .last = d.last, .tall = d.tall, .diff = d.gpa.dupe(u8, diff) catch &.{} };
        if (d.flows) try d.out.print(Screen.block ++ "s;{d}\x07", .{d.step_id});
        try d.gap(.step);
    }

    fn askEnds(d: *Display) !void {
        if (d.flows) try d.out.writeAll(Screen.block ++ "\x07");
        d.asked = true;
    }

    fn askOver(d: *Display) !void {
        if (!d.flows) return;
        try d.out.print(Screen.block ++ "u;{d}\x07" ++ Screen.block ++ "\x07", .{d.question.id});
        d.last = d.question.last;
        d.tall = d.question.tall;
    }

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
    fn flow(d: *Display, in: usize, cut: bool) !void {
        return d.flowTo(d.out, in, cut);
    }

    fn flowTo(d: *Display, w: *std.Io.Writer, in: usize, cut: bool) !void {
        if (d.flows) try w.print("{f}", .{Flow{ .own = @max(d.margin() + in, 2), .hang = @max(d.margin() + in, 2), .cut = cut }});
    }

    fn indent(d: *Display) !void {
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

    fn unhold(d: *Display) Error!void {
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

    fn isCommand(l: []const u8) bool {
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
            const n = text.width(@import("live.zig").strip(&b, l));
            try w.print("{s}{s}{s}{s}{s} {s}", .{ tone, dim, if (i == 0) theme.pick else " ", off, tone, l });
            if (tone.len > 0) try w.writeAll(tone);
            try w.splatByteAll(' ', wide -| (n + 2));
            try w.print("{s}\n", .{off});
        }
    }

    pub const Now = struct {
        what: []const u8,
        tokens: usize,
        thought: []const u8,
        read: [2]usize, // of the prompt, and all of it (0: not known)
        tail: []const u8, // the last rows of the command that runs
        since: i64, // when the step that runs began (term.nowMs)
    };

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
        const team = d.crew.now(buf); // (a question of one of them ends the step, and the others go on)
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

    const tail_rows = 3;

    /// The last rows that the running command has printed.
    fn printing(d: *Display, out: []u8) []const u8 {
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
    fn flowed(d: *Display, n: usize, at: i64) void {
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
    fn onAgain(ctx: *anyopaque, why: []const u8) anyerror!void {
        const d = cast(ctx);
        try d.end();
        try d.gap(.note);
        try d.out.print("{s}{s}{f}{s}\n", .{ d.dotted(d.alone), if (d.color) theme.dim else "", text.safe(why), if (d.color) theme.reset else "" });
        d.begin();
    }

    /// The live line shows what is running (State.setTool), kept until the tool ends.
    /// What a command of the user's does that can take a while, for the box; "": it is over.
    pub fn doing(d: *Display, what: []const u8) void {
        d.lock.lockUncancelable(d.io);
        defer d.lock.unlock(d.io);
        if (what.len > 0) return d.st.setTool(what);
        d.st.tool_len = 0;
        d.st.enter(1);
        d.st.phase = .prompt;
    }

    fn onToolStart(ctx: *anyopaque, line: []const u8) anyerror!void {
        const d = cast(ctx);
        d.lock.lockUncancelable(d.io);
        const off = !d.on;
        const step = d.st.step;
        const since = d.st.since;
        const who = d.st.who;
        const who_n = d.st.who_n;
        d.lock.unlock(d.io);
        if (off) try d.startLive(); // the terminal's own tool, after the reply that called it
        d.lock.lockUncancelable(d.io);
        defer d.lock.unlock(d.io);
        d.st.who = who;
        d.st.who_n = who_n;
        d.st.step = step; // (a command that asked for something and goes on is the same step)
        d.st.since = since;
        const does = "Run ";
        d.st.command = std.mem.startsWith(u8, line, does);
        var b: [192]u8 = undefined;
        d.st.setTool(if (d.st.command) std.fmt.bufPrint(&b, "Running {s}", .{line[does.len..][0..@min(line.len - does.len, 180)]}) catch line else line);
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
        const look: Pictures.Look = .{ .width = d.width -| 1, .indent = d.margin(), .cell = Pictures.cellSize(1), .home = if (libc.getenv("HOME")) |h| std.mem.span(h) else "" };
        if (!try d.pics.show(d.gpa, d.io, d.out, list, look)) return false;
        try d.settle(); // (what comes after it has a line of its own)
        d.tall = true;
        try d.out.flush();
        return true;
    }

    /// The chat they belong to is over.
    pub fn dropPictures(d: *Display) void {
        d.pics.free(d.out) catch {};
    }

    /// Ctrl+O in the terminal's own history: a step with all that it said. With more than one the
    /// user picks it. (On its own screen the line opens where it stands: loop.zig.)
    pub fn expandLast(d: *Display) !void {
        const last = d.steps.items[d.steps.items.len -| panel_zig.max_choices..];
        const n = last.len;
        if (n == 0) {
            try d.gap(.note);
            try d.out.print("{s}{s}nothing has run yet{s}\n", .{ d.dotted(d.alone), if (d.color) theme.dim else "", if (d.color) theme.reset else "" });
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
        const step = &last[at];
        try d.gap(.note);
        if (step.change.len > 0) try d.changed(d.out, step, false) else {
            try d.row(d.out, step);
            try d.body(d.out, step, d.margin() + 4);
        }
        d.tall = true;
        try d.out.flush();
    }

    pub const Called = struct {
        name: []const u8 = "tool",
        arguments: std.json.Value = .null,

        pub fn of(a: std.mem.Allocator, json: []const u8) !Called {
            var c: Called = .{};
            const v = js.parse(a, json) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else c;
            if (v != .object) return c;
            if (v.object.get("name")) |n| if (n == .string) {
                c.name = n.string;
            };
            c.arguments = v.object.get("arguments") orelse .null;
            if (c.arguments == .string) c.arguments = js.parse(a, c.arguments.string) catch c.arguments; // (as the terminal's own tools give them)
            return c;
        }
    };

    fn onTool(ctx: *anyopaque, call_json: []const u8, sum: []const u8, output: []const u8, ok: bool, ms: i64) !void {
        const d = cast(ctx);
        d.lock.lockUncancelable(d.io);
        defer d.lock.unlock(d.io);
        d.step_ms = ms;
        d.st.tool_len = 0; // the tool is done: the live line takes the next phase
        var arena_state = std.heap.ArenaAllocator.init(d.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        d.stopLiveLocked();
        try d.closeThinkingLocked();
        if (d.think == .done) d.think = .none; // (a step in the middle of a reply: it can think again behind it)
        d.started = true;
        const call = try Called.of(a, call_json);
        const edits = std.mem.eql(u8, call.name, "edit_file") or std.mem.eql(u8, call.name, "write_file");
        var got = output;
        const asked = d.asked;
        d.asked = false;
        if (asked) {
            try d.askOver();
            if (ok and edits and got.len == 0) got = d.question.diff;
        }
        const args = try js.text(a, call.arguments); // (a whole file, when one was written)
        var buf: [384]u8 = undefined;
        const what = tools.oneLine(a, &buf, call.name, args, sum);
        if (ok and edits) if (tools.editDiff(got)) |e| { // (another server's: both texts, and not where they stand)
            const own = @import("../../../agent_tools/files/edit.zig");
            got = try own.moved(a, try own.diff(a, e.old, e.new, 3), null);
        };
        const hunk = ok and std.mem.startsWith(u8, got, "@@ ");
        if (hunk or (ok and edits)) {
            d.keepStep(.{ .ok = true, .call = call_json, .what = if (hunk) bareName(what) else what, .out = output, .change = if (hunk) got else "" });
            if (asked and !d.flows) { // it stands above already
                try d.made(call.arguments);
                d.last = .step;
                d.tall = true;
                return d.out.flush();
            }
            const s = &d.steps.items[d.steps.items.len - 1];
            try d.gap(.step);
            if (d.flows) try d.out.print(Screen.block ++ "s;{d}\x07", .{s.id});
            try d.changed(d.out, s, true);
            d.tall = hunk;
            if (d.flows) try d.out.writeAll(Screen.block ++ "\x07");
            try d.made(call.arguments);
        } else if (ok and std.mem.eql(u8, call.name, "ask_user") and output.len > 0) {
            d.keepStep(.{ .ok = ok, .call = call_json, .what = what, .out = output });
            try d.gap(.answer);
            try d.answered(call.arguments, output);
        } else if (d.docked and std.mem.eql(u8, call.name, @import("../subagents/subagent.zig").name)) {
            const title = titleOf(call.arguments, sum);
            var id = d.crew.lineOf(title); // (it stands there since that one was over)
            if (id == 0) {
                try d.helped(title, ok, output, ms);
                id = d.step_id;
            }
            if (std.mem.indexOf(u8, output, @import("../coding/missing.zig").lost)) |i| try d.warned(output[i .. std.mem.indexOfScalarPos(u8, output, i, '\n') orelse output.len]);
            d.keepStep(.{ .id = id, .ok = ok, .call = call_json, .what = what, .out = output });
        } else if (ok and @import("../memory/memory_tool.zig").stands(call.name, sum)) {
            d.keepStep(.{ .ok = ok, .call = call_json, .what = sum, .out = output });
            try d.settle(); // (counted with other steps nobody would see it)
            try d.gap(.deeds);
            if (d.flows) try d.out.print(Screen.block ++ "s;{d}\x07", .{d.step_id});
            try d.flow(0, false);
            try d.out.print("{s}{s}", .{ d.dotted(d.alone), if (d.color) theme.dim else "" });
            try d.wrapped(sum, 0, 0);
            try d.out.print("{s}\n", .{if (d.color) theme.reset else ""});
            if (d.flows) try d.out.writeAll(Screen.block ++ "\x07");
        } else {
            const x = try deeds_zig.of(d.deeds_ar.allocator(), call.name, call.arguments, if (sum.len > 0) sum else what, output, ok);
            try d.did(x);
            const group = if (d.flows) d.group else 0;
            const at = d.deeds.items.len - 1;
            if (std.mem.indexOf(u8, output, @import("../coding/missing.zig").lost)) |i| try d.warned(output[i .. std.mem.indexOfScalarPos(u8, output, i, '\n') orelse output.len]);
            d.keepStep(.{ .group = group, .ok = !x.bad, .call = call_json, .what = what, .out = output, .how = x.how });
            d.deeds.items[at].step = d.step_id;
        }
        try d.out.flush();
    }

    /// A file was changed: what could not be changed in it before is put right.
    fn made(d: *Display, args: std.json.Value) !void {
        const path = if (args == .object) args.object.get("path") orelse return else return;
        if (path != .string) return;
        try d.settle(); // (it has a line of its own)
        try d.deeds.append(d.gpa, .{ .deed = .{ .line = "", .change = try d.deeds_ar.allocator().dupe(u8, path.string) } });
        d.since = d.deeds.items.len;
    }

    /// "Changed a.zig at line 3", "at lines 3, 9", "a.zig: lines 3-5 replaced", "Created b.zig, 50
    /// lines": the change has the numbers.
    fn bareName(s: []const u8) []const u8 {
        for ([_][]const u8{ " at line ", " at lines " }) |x| if (std.mem.lastIndexOf(u8, s, x)) |i| return s[0..i];
        if (std.mem.endsWith(u8, s, " replaced")) if (std.mem.lastIndexOf(u8, s, ": lines ")) |i| return s[0..i];
        const i = std.mem.lastIndexOf(u8, s, ", ") orelse return s;
        return if (std.mem.endsWith(u8, s, " lines") or std.mem.endsWith(u8, s, " line")) s[0..i] else s;
    }

    /// "● Changed shelf/store.py   +1 -2", and the change under it (`short`: of a long one its first
    /// rows).
    fn changed(d: *Display, w: *std.Io.Writer, s: *const Step, short: bool) !void {
        const verb = std.mem.indexOfScalar(u8, s.what, ' ') orelse s.what.len;
        const path = std.mem.trim(u8, s.what[verb..], " ");
        var add: usize = 0;
        var del: usize = 0;
        var it = std.mem.splitScalar(u8, s.change, '\n');
        while (it.next()) |l| if (l.len > 0) {
            add += @intFromBool(l[0] == '+');
            del += @intFromBool(l[0] == '-');
        };
        try d.file(w, s.what[0..verb], path, add, del, "");
        if (s.change.len == 0) return;
        var look = d.looks(path);
        if (short and tools.longer(s.change)) look.most = tools.first_rows;
        try tools.renderHunk(w, s.change, look);
    }

    /// The line over a change, here and in /diff. `instead`: what stands there, not lines.
    pub fn file(d: *Display, w: *std.Io.Writer, verb: []const u8, path: []const u8, add: usize, del: usize, instead: []const u8) !void {
        const c = d.color;
        const off = if (c) theme.reset else "";
        try d.flowTo(w, 0, false);
        try w.splatByteAll(' ', d.margin() -| 2);
        try w.print("{s}" ++ theme.dot ++ "{s} {s}{f}{s} {f}", .{ if (c) theme.good else "", off, if (c) theme.bold else "", text.safe(verb), off, text.safe(path) });
        if (add + del > 0) try w.writeAll(text.sep);
        if (add > 0) try w.print("{s}+{d}{s}", .{ if (c) theme.good else "", add, off });
        if (add > 0 and del > 0) try w.writeAll(" ");
        if (del > 0) try w.print("{s}-{d}{s}", .{ if (c) theme.bad else "", del, off });
        if (instead.len > 0) try w.print(text.sep ++ "{s}{s}{s}", .{ if (c) theme.dim else "", instead, off });
        try w.writeAll("\n");
    }

    /// How a change of `path` is drawn.
    pub fn looks(d: *const Display, path: []const u8) tools.Look {
        return .{ .color = d.color, .margin = d.margin(), .width = @min(d.width -| 1, cap - 2), .th = d.th, .flows = d.flows, .lang = .of(std.mem.trimStart(u8, std.fs.path.extension(path), ".")) };
    }

    /// "When does a book become late?  After 30 full days", for each question.
    fn answered(d: *Display, args: std.json.Value, output: []const u8) !void {
        const qs: []const std.json.Value = if (args == .object) if (args.object.get("questions")) |v| if (v == .array) v.array.items else &.{} else &.{} else &.{};
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, output, "\n"), '\n');
        var i: usize = 0;
        while (it.next()) |l| : (i += 1) {
            var q: []const u8 = "";
            var head: []const u8 = "";
            if (i < qs.len and qs[i] == .object) for ([_][]const u8{ "header", "question" }, [_]*[]const u8{ &head, &q }) |k, x| if (qs[i].object.get(k)) |v| if (v == .string) {
                x.* = v.string;
            };
            // (the line begins with the question or its short name, and either can have ": " in it)
            const at = std.mem.indexOf(u8, l, ": ") orelse 0;
            const from = for ([_][]const u8{ q, head }) |x| {
                if (x.len > 0 and std.mem.startsWith(u8, l, x) and std.mem.startsWith(u8, l[x.len..], ": ")) break x.len + 2;
            } else if (at > 0) at + 2 else 0;
            q = if (q.len == 0) l[0..at] else @import("../permissions/ask.zig").short(q, "")[0];
            const answer = if (std.mem.endsWith(u8, l, " (Recommended)")) l[from .. l.len - " (Recommended)".len] else l[from..];
            try d.flow(0, false);
            try d.out.print("{s}{s}{f}{s}  {f}\n", .{ d.dotted(d.alone and i == 0), if (d.color) theme.dim else "", text.safe(q), if (d.color) theme.reset else "", text.safe(answer) });
        }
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

    /// The mark in the margin of a line that begins something.
    fn bullet(d: *Display, colour: []const u8) !void {
        try d.flow(0, false);
        try d.out.splatByteAll(' ', d.margin() -| 2);
        if (d.color) try d.out.print("{s}" ++ theme.dot ++ theme.reset ++ " ", .{colour}) else try d.out.writeAll(theme.dot ++ " ");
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

    /// What an approval question is about, above it: a change (its file, then the diff) or
    /// a command, every line of it.
    fn onDiff(ctx: *anyopaque, what: []const u8, diff: []const u8) !void {
        const d = cast(ctx);
        d.lock.lockUncancelable(d.io);
        defer d.lock.unlock(d.io);
        d.st.tool_len = 0;
        d.stopLiveLocked();
        try d.closeThinkingLocked();
        if (d.panel != null and diff.len == 0) { // it stands in the question itself
            d.gpa.free(d.about);
            d.about = &.{};
            d.about = try d.gpa.dupe(u8, what);
            return d.out.flush();
        }
        try d.askBegins(diff);
        d.started = true;
        var it = std.mem.splitScalar(u8, what, '\n');
        try d.bullet(theme.live);
        const first = it.first();
        const verb = if (d.color) std.mem.indexOfScalar(u8, first, ' ') orelse 0 else 0;
        if (verb > 0) try d.out.print(theme.bold ++ "{f}" ++ theme.reset, .{text.safe(first[0..verb])});
        try d.wrapped(first[verb..], verb, 2);
        try d.out.writeAll("\n");
        while (it.next()) |l| {
            try d.flow(2, false);
            try d.indent();
            try d.out.writeAll("  ");
            try d.wrapped(l, 0, 2);
            try d.out.writeAll("\n");
        }
        if (diff.len > 0) {
            const k = d.looks(first);
            try tools.renderHunk(d.out, diff, k);
        }
        try d.askEnds();
        try d.out.flush();
    }

    /// All of `s`, `used` columns into its first row; the rows after it stand `hang` in.
    fn wrapped(d: *Display, s: []const u8, used: usize, hang: usize) !void {
        if (d.flows) return d.out.print("{f}", .{text.safe(s)});
        const room = @min(@max(d.width, 24) - 1, cap - 2) - d.margin() - hang;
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

    fn onApproveDecision(ctx: *anyopaque, name: []const u8, args: []const u8, conv: []const u8) ![]const u8 {
        const d = cast(ctx);
        if (d.panel) |p| return d.allow(p, name, args, std.mem.eql(u8, conv, @import("../turn.zig").ours));
        const ask = d.ask orelse return error.NoApproval;
        {
            d.lock.lockUncancelable(d.io);
            defer d.lock.unlock(d.io);
            d.stopLiveLocked();
            d.once = std.mem.eql(u8, name, @import("../turn.zig").once);
            var buf: [256]u8 = undefined;
            var ar: std.heap.ArenaAllocator = .init(d.gpa);
            defer ar.deinit();
            const Own = struct { why: []const u8 = "", always: []const u8 = "" };
            const own: Own = if (std.mem.eql(u8, conv, @import("../turn.zig").ours)) std.json.parseFromSliceLeaky(Own, ar.allocator(), args, .{ .ignore_unknown_fields = true }) catch .{} else .{};
            if (own.why.len > 0) try d.out.print("  {f}\n", .{text.safe(own.why)});
            if (own.always.len > 0) try d.out.print("  always is for: {f}\n", .{text.safe(own.always)});
            try d.out.print("{f}", .{text.safe(if (d.once) "  Allow? [y/n] " else if (d.asked) "  Allow? [y/n/always] " else tools.approvalLine(&buf, name, args, d.width))});
            try d.out.flush();
        }
        return sinkDecision(try ask.f(ask.ctx, d.out));
    }

    /// The allow prompt, in the box (asks.zig); what it is about stands in it, a change of a file above
    /// it. `own`: `args` are Zinc's own words about it.
    fn allow(d: *Display, p: anytype, name: []const u8, args: []const u8, own: bool) ![]const u8 {
        var arena = std.heap.ArenaAllocator.init(d.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        defer {
            d.gpa.free(d.about);
            d.about = &.{};
        }
        {
            d.lock.lockUncancelable(d.io);
            defer d.lock.unlock(d.io);
            d.stopLiveLocked();
            try d.closeThinkingLocked();
            try d.out.flush();
        }
        const x = try @import("../permissions/asks.zig").of(a, name, args, own, d.about, d.width);
        const qs = [_]panel_zig.Question{x.q};
        var box: Panel = .init(d.gpa, "", &qs);
        defer box.deinit();
        p.f(p.ctx, &box);
        if (box.state != .done) return "deny";
        const w = box.words(0);
        if (w.len > 0) {
            d.words.clearRetainingCapacity();
            try d.words.print(d.gpa, "deny: {s}", .{w});
            return d.words.items;
        }
        return if (box.chose(0, 0)) "allow" else if (x.always) |n| (if (box.chose(0, n)) "always" else "deny") else "deny";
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
        d.md = d.renderer();
        try d.md.feed(s);
        try d.md.finish();
        d.keep(.{ .text = s });
    }

    /// What was said, for whoever wants to copy it from the screen.
    pub fn keep(d: *Display, x: @import("../saved_chats/texts.zig").Text) void {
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

    fn thoughts(d: *Display) Renderer {
        return .{ .out = d.out, .color = d.color, .width = d.textWidth(), .margin = d.margin(), .flows = d.flows, .markdown = false, .base = theme.note };
    }

    /// For the model's words: the first line has the mark in its margin.
    fn renderer(d: *Display) Renderer {
        return .{ .out = d.out, .color = d.color, .width = d.textWidth(), .margin = d.margin(), .mark = if (d.docked) theme.dot ++ " " else "", .flows = d.flows, .th = d.th, .files = if (d.files) |*f| f else null, .gpa = d.gpa };
    }

    /// The live line and its ticker, from now.
    fn startLive(d: *Display) !void {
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
        d.st.hear();
        d.st.done = done;
        d.st.total = total;
    }

    fn onWaits(ctx: *anyopaque, who: []const u8) void {
        const d = cast(ctx);
        d.lock.lockUncancelable(d.io);
        defer d.lock.unlock(d.io);
        if (d.st.phase != .prompt and d.st.phase != .tool) return;
        d.st.phase = .prompt;
        d.st.who_n = @min(who.len, d.st.who.len);
        @memcpy(d.st.who[0..d.st.who_n], who[0..d.st.who_n]);
    }

    fn onWriting(ctx: *anyopaque, name: []const u8, what: []const u8, lines: usize, tokens: usize) void {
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
    fn onWrote(ctx: *anyopaque, tokens: usize) void {
        const d = cast(ctx);
        d.lock.lockUncancelable(d.io);
        defer d.lock.unlock(d.io);
        d.st.hear();
        d.flowed(tokens -| d.chunks, d.clock());
        d.chunks = tokens;
    }

    fn onThinking(ctx: *anyopaque, bytes: []const u8) !void {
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
        return if (d.docked) @import("screen.zig").edge(d.width) else @min(d.width -| 1, cap);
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
            .live => if (d.color and !d.docked and secondsSince(d.io, d.think_start) >= shown_after) { // a short one says nothing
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
        return std.fmt.bufPrint(buf, theme.dim ++ "Thought for {d:.0}s" ++ theme.reset ++ "\n", .{secs}) catch "";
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
    var q: [600]u8 = undefined;
    d.began();
    s.progress.?(s.ctx, 4096, 8400);
    try std.testing.expectEqualStrings("Reading", d.now(&b, &t, &q, 40).what);
    try std.testing.expectEqual([2]usize{ 4096, 8400 }, d.now(&b, &t, &q, 40).read);
    try s.thinking(s.ctx, "The test fails.\nSo ");
    const n = d.now(&b, &t, &q, 40);
    try std.testing.expectEqualStrings("The test fails.\nSo\n", n.thought);
    s.writing.?(s.ctx, "write_file", "a/b.py", 1, 8);
    s.writing.?(s.ctx, "write_file", "a/b.py", 12, 96);
    const w = d.now(&b, &t, &q, 40);
    try std.testing.expectEqualStrings("Writing a/b.py, line 12", w.what);
    try std.testing.expectEqualStrings("", w.thought);
    try std.testing.expectEqual(@as(usize, 97), w.tokens);
    d.counted(120); // the server's own count
    s.writing.?(s.ctx, "run_command", "", 1, 8);
    try std.testing.expectEqual(@as(usize, 128), d.now(&b, &t, &q, 40).tokens);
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
    try s.thinking(s.ctx, "I look it up.");
    try s.tool_start.?(s.ctx, "Bash zig build test");
    try std.testing.expectEqual(@as(usize, 19), d.st.tool_len);
    try s.tool.?(s.ctx, "{}", "Bash zig build test", "ok output", true, 12);
    try std.testing.expectEqual(@as(usize, 0), d.st.tool_len);
    try s.thinking(s.ctx, "So that is it."); // it goes on in the same reply
    try std.testing.expect(d.st.phase == .thinking);
    try d.end();
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Used 1 tool") != null);
    d.deinit();
}

test "an edit tool result shows its diff and counts" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = false, .width = 80, .gpa = std.testing.allocator };
    d.begin();
    const s = d.sink();
    try s.tool.?(s.ctx, "{\"name\":\"edit_file\",\"arguments\":{\"path\":\"a.zig\",\"old\":\"x\\n\",\"new\":\"y\\n\"}}", "Edit a.zig", "--- old\none\ntwo\nx\n+++ new\none\ntwo\ny\n", true, 3);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Edit a.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "+1 -1") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\n  one\n  two\n- x\n+ y\n") != null); // no numbers: nobody said where it is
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
    try d.end();
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Read 1 file") != null);
    d.deinit();
}

test "an approval without an ask hook fails, an ask returning deny denies" {
    const gpa = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = false, .width = 80, .gpa = gpa };
    // no ask hook (headless): the decision errors rather than approving
    try std.testing.expectError(error.NoApproval, Display.onApproveDecision(&d, "run_code", "{}", "c"));
    const No = struct {
        fn f(_: *anyopaque, _: ?*std.Io.Writer) anyerror![]const u8 {
            return "n";
        }
    };
    var dummy: u8 = 0;
    d.ask = .{ .ctx = &dummy, .f = No.f };
    try std.testing.expectEqualStrings("deny", try Display.onApproveDecision(&d, "run_code", "{}", "c"));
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
    try d.row(d.out, &d.steps.items[0]); // (as a click opens it)
    try d.body(d.out, &d.steps.items[0], 4);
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
    try std.testing.expect(std.mem.indexOf(u8, w, theme.dim) != null);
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
        block: bool = false,
        fn f(ctx: *anyopaque, p: *Panel) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.text = p.qs[0].text;
            s.block = std.mem.eql(u8, p.qs[0].block, "make\nclean");
        }
    };
    var seen: Seen = .{};
    d.panel = .{ .ctx = &seen, .f = Seen.f };
    const s = d.sink();
    const once = @import("../turn.zig").once;
    const ours = @import("../turn.zig").ours;
    _ = try s.approve.?(s.ctx, once, "{\"why\":\"x\",\"always\":\"\",\"logins\":false}", ours);
    try std.testing.expectEqualStrings("Run this?", seen.text);
    _ = try s.approve.?(s.ctx, "run_command", "{\"why\":\"x\",\"always\":\"git push\",\"logins\":true}", ours);
    try std.testing.expectEqualStrings("Run this?", seen.text);
    // what it is about stands in the question and not above it, once
    try s.diff.?(s.ctx, "make\nclean", "");
    _ = try s.approve.?(s.ctx, once, "{\"why\":\"x\",\"always\":\"\",\"logins\":false}", ours);
    try std.testing.expect(seen.block and out.written().len == 0);
    _ = try s.approve.?(s.ctx, once, "{\"why\":\"x\",\"always\":\"\",\"logins\":false}", ours);
    try std.testing.expect(!seen.block);
}

test "chat display: the words are the thread, the work between them is one line right under them" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const th: theme.Theme = .{};
    var d: Display = .{ .out = undefined, .io = std.testing.io, .color = true, .gpa = a };
    d.dock(&out.writer, &th);
    d.width = 100;
    defer d.deinit();
    const s = d.sink();
    try d.said("fix it\nplease");
    d.begin();
    try s.thinking(s.ctx, "Look first.");
    try s.text(s.ctx, "I'll look.");
    try d.end();
    try s.tool.?(s.ctx, "{\"name\":\"read_file\"}", "Read a.zig, 7 lines", "", true, 1);
    try s.tool.?(s.ctx, "{\"name\":\"run_command\"}", "Ran make", "1 of 4 failed   late: False is not true\n-----\nb", false, 1);
    d.begin(); // a reply without a word goes on in the same line
    try d.end();
    try s.tool.?(s.ctx, "{\"name\":\"read_file\",\"arguments\":\"{\\\"paths\\\":[\\\"b.zig\\\",\\\"c.zig\\\"]}\"}", "Read 2 files: b.zig, c.zig", "", true, 1);
    try s.tool.?(s.ctx, "{\"name\":\"ask_user\",\"arguments\":{\"questions\":[{\"question\":\"When: now?\",\"header\":\"Time\"}]}}", "Asked you a question", "Time: After 30 days (Recommended)\n", true, 1);
    try s.tool.?(s.ctx, "{\"name\":\"edit_file\",\"arguments\":{\"path\":\"a.zig\"}}", "Changed a.zig at line 3.", "@@ -3,1 +3,1 @@\n-x\n+y\n", true, 5);
    try s.tool.?(s.ctx, "{\"name\":\"write_file\"}", "Created b.zig, 2 lines", "@@ -1,0 +1,2 @@\n+a\n+b\n", true, 5);
    try s.tool.?(s.ctx, "{\"name\":\"write_file\"}", "Created c.zig, 1 line", "@@ -1,0 +1,1 @@\n+a\n", true, 5);
    try s.tool.?(s.ctx, "{\"name\":\"run_command\"}", "Ran make", "4 passed\nok", true, 1);
    d.begin();
    try s.text(s.ctx, "\nDone.\n\n");
    try d.end();
    try d.finished("took 41s   $0.09");
    try d.said("/stats");
    const vis = try a.alloc(u8, out.written().len);
    defer a.free(vis);
    try std.testing.expectEqualStrings(
        \\› fix it
        \\  please
        \\
        \\● I'll look.
        \\  Read 3 files, ran 1 command, 1 failed
        \\  When: now?  After 30 days
        \\
        \\● Changed a.zig   +1 -1
        \\     3 - x
        \\     3 + y
        \\
        \\● Created b.zig   +2
        \\     1 + a
        \\     2 + b
        \\
        \\● Created c.zig   +1
        \\     1 + a
        \\
        \\● Ran 1 command
        \\
        \\● Done.
        \\
        \\  took 41s   $0.09
        \\
        \\› /stats
        \\
    , live.strip(vis, out.written()));
}

test "a command and what comes of it are one thing, several of them too, and one that nothing came of is not there" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = true, .gpa = a, .width = 60, .docked = true };
    defer d.deinit();
    const note = struct {
        fn f(x: *Display, s: []const u8) !void {
            try x.gap(.note);
            try x.out.print("  {s}\n", .{s});
        }
    }.f;
    try d.finished("41s   $0.09");
    try d.sent("/config"); // looked at, and closed again
    try d.sent("/model");
    try note(&d, "Haiku answers now.");
    try d.sent("/providers");
    try d.sent("/clear");
    try note(&d, "New chat.");
    try d.sent("hello");
    try note(&d, "Stopped.");
    try d.sent("/usage");
    for ([_][]const u8{ "one", "two", "three" }) |x| try note(&d, x);
    try d.sent("/help");
    try d.gap(.page);
    try d.out.writeAll("  a page of its own\n");
    try d.sent("/commit");
    d.began();
    try d.sent("/config");
    const vis = try a.alloc(u8, out.written().len);
    defer a.free(vis);
    try std.testing.expectEqualStrings(
        \\  41s   $0.09
        \\
        \\› /model
        \\  Haiku answers now.
        \\› /clear
        \\  New chat.
        \\
        \\› hello
        \\
        \\  Stopped.
        \\
        \\› /usage
        \\  one
        \\  two
        \\  three
        \\
        \\› /help
        \\
        \\  a page of its own
        \\
        \\› /commit
        \\
    , live.strip(vis, out.written()));
}

test "a line opens with all that its step said, one for several into those, a change anew; and nothing once it is dropped" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = true, .gpa = a, .width = 60, .docked = true, .flows = true };
    defer d.deinit();
    const s = d.sink();
    try s.tool.?(s.ctx, "{\"name\":\"run_command\",\"arguments\":{\"command\":\"make all\\ntest\"}}", "Ran make all", "exit 2\n… 2 more lines (Ctrl+O)\nthree", false, 5);
    try s.tool_all.?(s.ctx, "one\ntwo\nthree\n[exit 2]");
    try s.tool.?(s.ctx, "{\"name\":\"edit_file\",\"arguments\":{\"path\":\"a\"}}", "Changed a at line 3.", "@@ -3,1 +3,1 @@\n-x\n+y\n", true, 5);
    try s.tool_all.?(s.ctx, "Changed a at line 3.");
    try s.tool.?(s.ctx, "{\"name\":\"read_file\"}", "Read a, 2 lines", "", true, 5);
    try s.tool_all.?(s.ctx, "a, 2 lines:\nx\ny");
    try s.tool.?(s.ctx, "{\"name\":\"run_command\",\"arguments\":{\"command\":\"make\"}}", "Ran make", "4 passed", true, 5);
    try s.tool_all.?(s.ctx, "ok\n[exit 0]");
    // two lines and a change; the second line was written twice, the second time in its place
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, out.written(), Screen.block ++ "s;"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), Screen.block ++ "u;"));
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, out.written(), Screen.block ++ "\x07"));
    for ([_]struct { u32, Display.Whole, []const u8 }{
        .{ 1, .under, "Ran make all   exit 2      make all      test      one      two      three      [exit 2]" },
        .{ 3, .all, "● Changed a   +1 -1     3 - x     3 + y" },
        .{ 4, .under, "Read a, 2 lines    Ran make   4 passed" },
        .{ 5, .under, "a, 2 lines:      x      y" },
        .{ 6, .under, "ok      [exit 0]" },
        .{ 9, .gone, "" },
    }) |x| {
        var o: std.ArrayList(u8) = .empty;
        defer o.deinit(a);
        errdefer std.debug.print("step {d}\n", .{x[0]});
        try std.testing.expectEqual(x[1], try d.whole(a, x[0], &o));
        var b: [900]u8 = undefined;
        const bare = try a.dupe(u8, live.strip(&b, o.items));
        defer a.free(bare);
        for ([_][]const u8{ "s;5", "s;6", "\n", "\x07" }) |m| { // (what is left of the marks)
            const k = std.mem.replace(u8, bare, m, "", bare);
            @memset(bare[bare.len - k * m.len ..], ' ');
        }
        const flat = bare;
        try std.testing.expectEqualStrings(x[2], std.mem.trim(u8, flat, " "));
    }
}

test "a subagent leaves one line, at once when it is over, and a click opens its answer; a chat from before has the same" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = false, .gpa = a, .flows = true, .width = 74 };
    defer d.deinit();
    d.docked = true;
    d.crew.gpa = a;
    try std.testing.expectEqualStrings("it was stuck on the same call", Display.whyShort(@import("../subagents/mates.zig").cut_off ++ "it was stuck on the same call. To let it finish\nmore"));
    d.crew.start();
    var two: [2]?*@import("../subagents/crew.zig").One = undefined;
    for (&two, [_][]const u8{ "Audit codecs", "Audit minis" }) |*x, n| {
        x.* = d.crew.add(n);
        d.crew.begin(x.*);
        x.*.?.from = std.math.maxInt(i64) / 2; // no time behind their lines, however slow the machine is
    }
    d.subOver(two[0], true, "All good.");
    d.subOver(two[1], false, @import("../subagents/mates.zig").cut_off ++ "No connection to a.org could be made (its certificate). To let it finish call task.");
    d.crew.over();
    const seen = try a.dupe(u8, out.written());
    defer a.free(seen);
    for ([_][]const u8{ "Finished \"Audit codecs\"", "Failed \"Audit minis\"   No connection to a.org could be made\n" }) |s| {
        errdefer std.debug.print("{s}\n", .{seen});
        try std.testing.expect(std.mem.indexOf(u8, seen, s) != null);
    }
    const s = d.sink();
    const call = "{\"name\":\"task\",\"arguments\":{\"title\":\"Audit codecs\",\"prompt\":\"p\"}}";
    try s.tool.?(s.ctx, call, "Subagent: Audit codecs, 3 steps", "All good.", true, 5);
    try std.testing.expectEqualStrings(seen, out.written()); // nothing is said twice
    var o: std.ArrayList(u8) = .empty;
    defer o.deinit(a);
    try std.testing.expect(try d.whole(a, d.step_id - 1, &o) == .under and std.mem.indexOf(u8, o.items, "All good.") != null);
    // as it is shown again later there is no row of it
    out.clearRetainingCapacity();
    try s.tool.?(s.ctx, call, "Subagent: Audit codecs, 3 steps", "All good.", true, 31_000);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Finished \"Audit codecs\"   31s\n") != null and std.mem.indexOf(u8, out.written(), "Ran") == null);
}

test "what stood over a question goes once it is answered, and what came of it has its usual place" {
    const a = std.testing.allocator;
    var ar: std.heap.ArenaAllocator = .init(a);
    defer ar.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = true, .gpa = a, .width = 60, .docked = true, .flows = true };
    defer d.deinit();
    const s = d.sink();
    var x: Screen = .{ .gpa = a, .width = 60 };
    defer x.deinit();
    var past: std.ArrayList(u8) = .empty;
    const T = struct {
        fn see(o: *std.Io.Writer.Allocating, y: *Screen, p: *std.ArrayList(u8), al: std.mem.Allocator, want: []const u8) !void {
            try y.add(o.written(), p);
            o.clearRetainingCapacity();
            var all: std.ArrayList(u8) = .empty;
            defer all.deinit(std.testing.allocator);
            try y.everything(&all);
            const b = try al.alloc(u8, all.items.len);
            try std.testing.expectEqualStrings(want, live.strip(b, all.items));
        }
    };
    d.begin();
    try s.text(s.ctx, "Now.");
    try d.end();
    try s.diff.?(s.ctx, "Run make", "");
    try T.see(&out, &x, &past, ar.allocator(), "● Now.\n\n● Run make\n");
    try s.tool.?(s.ctx, "{\"name\":\"run_command\"}", "Ran make", "4 passed", true, 5);
    try T.see(&out, &x, &past, ar.allocator(), "● Now.\n  Ran 1 command\n");
    try s.diff.?(s.ctx, "Change a.py", "@@ -3,1 +3,1 @@\n-x\n+y\n");
    try s.tool.?(s.ctx, "{\"name\":\"edit_file\"}", "Changed a.py at line 3.", "", true, 5);
    try s.diff.?(s.ctx, "Change b.py", "@@ -1,1 +1,1 @@\n-x\n+y\n");
    try s.tool.?(s.ctx, "{\"name\":\"edit_file\"}", "Not changed: b.py", "", false, 5);
    try T.see(&out, &x, &past, ar.allocator(), "● Now.\n  Ran 1 command\n\n● Changed a.py   +1 -1\n     3 - x\n     3 + y\n\n● 1 change not made\n");
}

test "what a running command prints shows in its last rows, a progress bar as it stands" {
    var peek: @import("../../../agent_tools/shell/shell.zig").Peek = .{};
    var d: Display = .{ .out = undefined, .io = std.testing.io, .color = true, .gpa = std.testing.allocator, .docked = true, .peek = &peek };
    const s = d.sink();
    var b: [256]u8 = undefined;
    var t: [600]u8 = undefined;
    var q: [900]u8 = undefined;
    d.on = true;
    try s.tool_start.?(s.ctx, "Run make");
    const n = peek.begin();
    try std.testing.expectEqualStrings("", d.now(&b, &t, &q, 40).tail);
    peek.add(n, "one\ntwo\n\n10%\r50%\r\nfour\x1b[2Jx\n");
    try std.testing.expectEqualStrings("two\n50%\nfourx\n", d.now(&b, &t, &q, 40).tail);
    try std.testing.expectEqualStrings("Running make", d.now(&b, &t, &q, 40).what);
    try s.tool_start.?(s.ctx, "Checking a.py");
    try std.testing.expectEqualStrings("", d.now(&b, &t, &q, 40).tail);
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

test "a step begins anew with what runs, not with its words: the same command twice is two, a file's next line is none" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = true, .gpa = a, .docked = true };
    defer d.deinit();
    const s = d.sink();
    const T = struct {
        /// Whether it began anew since the last look.
        fn anew(x: *Display) bool {
            defer x.st.since = 5;
            return x.st.since != 5;
        }
    };
    d.begin();
    try std.testing.expect(T.anew(&d));
    try s.thinking(s.ctx, "a");
    try std.testing.expect(T.anew(&d));
    try s.thinking(s.ctx, "b");
    try std.testing.expect(!T.anew(&d));
    s.writing.?(s.ctx, "write_file", "a.py", 1, 8);
    try std.testing.expect(T.anew(&d));
    s.writing.?(s.ctx, "write_file", "a.py", 12, 96);
    try std.testing.expect(!T.anew(&d));
    for (0..2) |_| {
        try s.tool_start.?(s.ctx, "Run make");
        try std.testing.expect(T.anew(&d));
        try s.tool_start.?(s.ctx, "Run make"); // (it asked for a host, and goes on)
        try std.testing.expect(!T.anew(&d));
        try s.tool.?(s.ctx, "{\"name\":\"run_command\"}", "Ran make", "", true, 5);
        _ = T.anew(&d);
    }
}

test "a change's title leaves out what its lines say themselves" {
    for ([_][2][]const u8{ .{ "Changed a.py at line 3", "Changed a.py" }, .{ "Changed a.py at lines 48, 1", "Changed a.py" }, .{ "Changed a.py: lines 3-5 replaced", "Changed a.py" }, .{ "Created b.py, 50 lines", "Created b.py" }, .{ "Wrote b.py", "Wrote b.py" } }) |x| try std.testing.expectEqualStrings(x[1], Display.bareName(x[0]));
}

test "in the terminal's own history too the work stands between the words it was done between" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = true, .gpa = a, .width = 60, .docked = true };
    defer d.deinit();
    const s = d.sink();
    for ([_][]const u8{ "First.\n", "Second.\n" }) |t| {
        d.begin();
        try s.text(s.ctx, t);
        try d.end();
        try s.tool.?(s.ctx, "{\"name\":\"run_command\",\"arguments\":{\"command\":\"make\"}}", "Ran make", "", true, 1);
    }
    try d.finished("4s");
    var b: [1024]u8 = undefined;
    try std.testing.expectEqualStrings("● First.\n  Ran 1 command\n\n● Second.\n  Ran 1 command\n\n  4s\n", live.strip(&b, out.written()));
}

test "a quick answer ends without a word, and what comes after it is no part of it" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = true, .gpa = a, .width = 60, .docked = true };
    defer d.deinit();
    const s = d.sink();
    for (0..2) |_| {
        d.begin();
        try s.text(s.ctx, "Hello.\n");
        try d.end();
        try d.finished("");
    }
    try s.tool.?(s.ctx, "{\"name\":\"run_command\",\"arguments\":{\"command\":\"make\"}}", "Ran make", "", true, 1);
    try d.finished("stopped");
    var b: [1024]u8 = undefined;
    try std.testing.expectEqualStrings("● Hello.\n\n● Hello.\n\n● Ran 1 command\n\n  stopped\n", live.strip(&b, out.written()));
}

test "a failure is grey while the reply runs; what is broken still as it ends turns red where it stands" {
    const a = std.testing.allocator;
    const Run = struct {
        d: Display,
        out: std.Io.Writer.Allocating,
        s: Screen,

        fn run(r: *@This(), cmd: []const u8, show: []const u8, ok: bool) !void {
            var b: [400]u8 = undefined;
            const k = r.d.sink();
            try k.tool.?(k.ctx, try std.fmt.bufPrint(&b, "{{\"name\":\"run_command\",\"arguments\":{{\"command\":\"{s}\"}}}}", .{cmd}), try std.fmt.bufPrint(b[300..], "Ran {s}", .{cmd}), show, ok, 1);
        }
        fn says(r: *@This(), t: []const u8) !void {
            r.d.begin();
            const k = r.d.sink();
            try k.text(k.ctx, t);
            try r.d.end();
        }
        /// All that stands there by now.
        fn seen(r: *@This()) ![]const u8 {
            try r.d.out.flush();
            if (!r.d.flows) return r.out.written();
            var past: std.ArrayList(u8) = .empty;
            defer past.deinit(a);
            try r.s.add(r.out.written(), &past);
            r.out.clearRetainingCapacity();
            return r.s.b.items;
        }
        /// The lines with red in them.
        fn red(r: *@This(), want: []const []const u8) !void {
            var it = std.mem.splitScalar(u8, try r.seen(), '\n');
            var n: usize = 0;
            while (it.next()) |l| if (std.mem.indexOf(u8, l, theme.bad) != null) {
                errdefer std.debug.print("{s}\n", .{l});
                try std.testing.expect(n < want.len and std.mem.indexOf(u8, l, want[n]) != null);
                n += 1;
            };
            errdefer std.debug.print("{s}\n", .{r.seen() catch ""});
            try std.testing.expectEqual(want.len, n);
        }
    };
    for ([_]bool{ true, false }) |own| for ([_]usize{ 148, 60 }) |cols| {
        var r: Run = .{ .d = undefined, .out = .init(a), .s = .{ .gpa = a, .width = cols } };
        defer r.out.deinit();
        defer r.s.deinit();
        r.d = .{ .out = &r.out.writer, .io = std.testing.io, .color = true, .width = cols, .gpa = a, .docked = true, .flows = own };
        defer r.d.deinit();
        try r.d.said("go");
        try r.run("pacman -Q tmux", "exit 1   config file could not be read", false);
        try r.says("No pacman here.\n");
        try r.run("python3 -m unittest", "1 of 4 failed   test_late: no", false);
        try r.run("make", "exit 2   a.c:3: expected ';'", false);
        try r.red(&.{});
        try r.says("I repair the test first.\n");
        try r.run("python3 -m unittest", "4 passed", true);
        // the terminal's own history keeps what was true when it was written there
        try r.red(if (own) &.{} else &.{"2 failed"});
        try r.says("The build is still broken.\n");
        const before = try a.dupe(u8, try r.seen());
        defer a.free(before);
        try r.d.finished("4s");
        try r.red(&.{"2 failed"});
        if (!own) continue;
        // the same words and rows, and once it is opened only what is broken is red
        var x: std.ArrayList(u8) = .empty;
        defer x.deinit(a);
        var b1: [4096]u8 = undefined;
        var b2: [4096]u8 = undefined;
        try std.testing.expect(std.mem.startsWith(u8, live.strip(&b1, try r.seen()), live.strip(&b2, before)));
        const id = for (r.d.steps.items) |s| {
            if (s.red) break s.group;
        } else return error.TestUnexpectedResult;
        try std.testing.expect(try r.d.whole(a, id, &x) == .under);
        var it = std.mem.splitScalar(u8, x.items, '\n');
        while (it.next()) |l| try std.testing.expectEqual(std.mem.indexOf(u8, l, "Ran make") != null, std.mem.indexOf(u8, l, theme.bad) != null);
        // the next message has nothing to do with it
        try r.d.said("and now");
        try r.run("make", "", true);
        try r.d.finished("1s");
        try r.red(&.{"2 failed"});
    };
}

test "speed: it is the chat's own model's while it writes, and the reply's figure takes its place" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var d: Display = .{ .out = &out.writer, .io = std.testing.io, .color = false, .gpa = std.testing.allocator };
    for ([_]bool{ false, true }) |own| {
        d.metered = own;
        d.meter = .{};
        d.rate = 71;
        for (0..30) |i| d.flowed(5, @intCast(1000 + i * 100));
        try std.testing.expectApproxEqAbs(@as(f64, if (own) 50 else 71), d.rate, 0.01);
    }
    d.seedMeters(100, 1000, 0); // a reply too short to measure: the last number stays
    try std.testing.expectApproxEqAbs(@as(f64, 50), d.rate, 0.01);
    d.seedMeters(100, 1000, 64);
    try std.testing.expectEqual(@as(f64, 64), d.rate);
}
