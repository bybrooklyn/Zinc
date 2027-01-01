//! Where an exchange is shown: your message, the model's steps, its answer through the
//! Markdown renderer, blank lines between the kinds. What goes on right now shows in the
//! box at the bottom (loop.zig), or in a live line for a one-shot. Implements turn.Sink.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
pub const Renderer = @import("render.zig").Renderer;
pub const Error = @import("render.zig").Error;
pub const Sink = @import("../turn.zig").Sink;
pub const live = @import("live.zig");
const term = @import("term.zig");
pub const text = @import("text.zig");
const wrap = @import("wrap.zig");
const tools = @import("../coding/tools.zig");
pub const files = @import("../typing/files.zig");
const theme = @import("theme.zig");
pub const Flow = @import("screen.zig").Flow;
pub const Screen = @import("screen.zig").Screen;
const js = @import("../../../server/api/formats/json_fast.zig");
const panel_zig = @import("panel.zig");
pub const Panel = panel_zig.Panel;
const Pictures = @import("pictures.zig");
pub const Picture = @import("../../../agent_tools/files/picture.zig").Picture;

/// A thought shorter than this (seconds) leaves no line.
pub const shown_after = if (@import("builtin").is_test) 0 else 8;

const deeds_zig = @import("deeds.zig");
pub const cap = @import("screen.zig").cap;
const steps_zig = @import("display/steps.zig");
const questions_zig = @import("display/questions.zig");
const sending = @import("display/sending.zig");
const tools_zig = @import("display/tools.zig");
pub const reply = @import("display/reply.zig");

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
    pub const Step = struct { id: u32, group: u32 = 0, ok: bool, red: bool = false, ms: i64 = 0, call: []u8, what: []u8, out: []u8, how: []u8 = &.{}, change: []u8 = &.{} };
    /// `step`: the one that is kept of it (0: none), `group`: its line on the screen (0: it has none there).
    pub const Done = struct { deed: deeds_zig.Deed, step: u32 = 0, group: u32 = 0, alone: bool = false };
    const max_steps = 400; // (Ctrl+O in the terminal's own history lists the last of them)

    pub fn keepStep(d: *Display, x: struct { id: u32 = 0, group: u32 = 0, ok: bool, call: []const u8, what: []const u8, out: []const u8, how: []const u8 = "", change: []const u8 = "" }) void {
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

    pub fn size(s: *const Step) usize {
        return s.call.len + s.what.len + s.out.len + s.how.len + s.change.len;
    }

    pub const Whole = enum { gone, under, all };

    pub const most_open = 5000; // lines

    pub const Kind = enum { none, said, command, thought, step, deeds, answer, text, note, page, end };

    pub const Now = struct {
        what: []const u8,
        tokens: usize,
        thought: []const u8,
        read: [2]usize, // of the prompt, and all of it (0: not known)
        tail: []const u8, // the last rows of the command that runs
        since: i64, // when the step that runs began (term.nowMs)
    };

    pub const tail_rows = 3;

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

    /// All of `s`, `used` columns into its first row; the rows after it stand `hang` in.
    pub fn wrapped(d: *Display, s: []const u8, used: usize, hang: usize) !void {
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

    // The model's steps, as short lines between its texts (display/steps.zig)
    pub const dropStep = steps_zig.dropStep;
    pub const dropSteps = steps_zig.dropSteps;
    pub const whole = steps_zig.whole;
    pub const row = steps_zig.row;
    pub const body = steps_zig.body;
    const commandOf = steps_zig.commandOf;
    pub const gap = steps_zig.gap;
    pub const dotted = steps_zig.dotted;
    pub const closeText = steps_zig.closeText;
    pub const settle = steps_zig.settle;
    pub const deedLine = steps_zig.deedLine;
    pub const turnOver = steps_zig.turnOver;
    pub const turnOverLocked = steps_zig.turnOverLocked;
    pub const did = steps_zig.did;
    pub const subOver = steps_zig.subOver;
    const put = steps_zig.put;
    pub const helped = steps_zig.helped;

    // Questions about a step, and what came of them (display/questions.zig)
    pub const whyShort = questions_zig.whyShort;
    pub const titleOf = questions_zig.titleOf;
    pub const warned = questions_zig.warned;
    pub const askBegins = questions_zig.askBegins;
    pub const askEnds = questions_zig.askEnds;
    pub const askOver = questions_zig.askOver;
    pub const onApproveDecision = questions_zig.onApproveDecision;
    pub const allow = questions_zig.allow;
    pub const onQuestions = questions_zig.onQuestions;
    pub const parseApproval = questions_zig.parseApproval;

    // The user's message, and what goes on while no word comes (display/sending.zig)
    pub const thinks = sending.thinks;
    pub const dock = sending.dock;
    pub const undock = sending.undock;
    pub const margin = sending.margin;
    pub const flow = sending.flow;
    pub const flowTo = sending.flowTo;
    pub const indent = sending.indent;
    pub const sent = sending.sent;
    pub const unhold = sending.unhold;
    pub const settled = sending.settled;
    const isCommand = sending.isCommand;
    pub const said = sending.said;
    pub const asSaid = sending.asSaid;
    pub const now = sending.now;
    pub const printing = sending.printing;
    pub const finished = sending.finished;
    pub const began = sending.began;
    pub const flowed = sending.flowed;
    pub const counted = sending.counted;
    pub const seedMeters = sending.seedMeters;
    pub const sink = sending.sink;
    const onAgain = sending.onAgain;

    // What tools do, print and change (display/tools.zig)
    pub const showShone = tools_zig.showShone;
    pub const doing = tools_zig.doing;
    pub const plainTask = tools_zig.plainTask;
    pub const pastTask = tools_zig.pastTask;
    pub const stepsAbove = tools_zig.stepsAbove;
    pub const onToolStart = tools_zig.onToolStart;
    pub const sinkDecision = tools_zig.sinkDecision;
    pub const onToolAll = tools_zig.onToolAll;
    pub const onPictures = tools_zig.onPictures;
    pub const pictures = tools_zig.pictures;
    pub const dropPictures = tools_zig.dropPictures;
    pub const expandLast = tools_zig.expandLast;
    pub const onTool = tools_zig.onTool;
    pub const made = tools_zig.made;
    pub const bareName = tools_zig.bareName;
    pub const changed = tools_zig.changed;
    pub const file = tools_zig.file;
    pub const looks = tools_zig.looks;
    pub const answered = tools_zig.answered;
    const breakAt = tools_zig.breakAt;
    pub const bullet = tools_zig.bullet;
    pub const printed = tools_zig.printed;
    pub const onDiff = tools_zig.onDiff;

    // The reply itself: begun, thought about, written, ended (display/reply.zig)
    pub const told = reply.told;
    pub const keep = reply.keep;
    pub const begin = reply.begin;
    pub const thoughts = reply.thoughts;
    pub const renderer = reply.renderer;
    pub const startLive = reply.startLive;
    pub const end = reply.end;
    pub const deinit = reply.deinit;
    pub const run = reply.run;
    pub const home = reply.home;
    pub const draw = reply.draw;
    pub const stopLiveLocked = reply.stopLiveLocked;
    pub const stopLive = reply.stopLive;
    pub const cast = reply.cast;
    pub const onStop = reply.onStop;
    pub const onProgress = reply.onProgress;
    pub const onWaits = reply.onWaits;
    pub const onWriting = reply.onWriting;
    pub const onWrote = reply.onWrote;
    pub const onThinking = reply.onThinking;
    pub const onText = reply.onText;
    pub const textWidth = reply.textWidth;
    pub const fit = reply.fit;
    pub const closeThinkingLocked = reply.closeThinkingLocked;
    pub const closeThinking = reply.closeThinking;
    pub const summary = reply.summary;
};

pub fn secondsSince(io: std.Io, t: std.Io.Timestamp) f64 {
    const ns = t.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds;
    return @as(f64, @floatFromInt(ns)) / 1e9;
}

test {
    _ = @import("display_test.zig");
}
