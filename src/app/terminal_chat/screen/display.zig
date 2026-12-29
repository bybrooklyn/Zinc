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
    pub const doing = tools_zig.doing;
    pub const onToolStart = tools_zig.onToolStart;
    pub const sinkDecision = tools_zig.sinkDecision;
    pub const onToolAll = tools_zig.onToolAll;
    pub const onPictures = tools_zig.onPictures;
    pub const pictures = tools_zig.pictures;
    pub const dropPictures = tools_zig.dropPictures;
    pub const expandLast = tools_zig.expandLast;
    pub const onTool = tools_zig.onTool;
    pub const made = tools_zig.made;
    const bareName = tools_zig.bareName;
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
    const summary = reply.summary;
};

pub fn secondsSince(io: std.Io, t: std.Io.Timestamp) f64 {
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
