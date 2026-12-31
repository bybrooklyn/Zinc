//! The chat session: messages go to the engine, slash commands change settings or the
//! conversation. No terminal handling here (chat.zig and the editor do that).
const std = @import("std");
const cmds = @import("commands.zig");
const text_mod = @import("text.zig");
const Title = @import("title.zig");
const convo_zig = @import("convo.zig");
const turn = @import("turn.zig");
const sampler = @import("../../tok/sampler.zig");
const Remote = @import("remote.zig").Remote;
const info = @import("remote_info.zig");
const theme_zig = @import("theme.zig");
const Display = @import("display.zig").Display;
const stats_line = @import("stats.zig");
const Renderer = @import("render.zig").Renderer;
const Convo = convo_zig.Convo;
const saved = @import("saved.zig");
const shorten = @import("shorten.zig");
const takeback = @import("takeback.zig");
const btw = @import("btw.zig");
const trim = @import("trim.zig");
const journal = @import("journal.zig");
const sent_zig = @import("sent.zig");
const Leave = @import("leaving.zig").Leave;
const clip = @import("clip.zig");
const panel = @import("panel.zig");
const hooks_zig = @import("hooks.zig");
const side_web = @import("side_web.zig");
const subagent = @import("subagent.zig");
const coder_zig = @import("coder.zig");
const shell_zig = @import("../../tools/shell.zig");
const skills_zig = @import("skills.zig");
const mcp_zig = @import("mcp.zig");
const find_zig = @import("find.zig");
const diag = @import("diag.zig");
const conv_store = @import("../../server/conv_store.zig");
const Store = conv_store.Store;
const think_level = @import("../../tok/think_level.zig");
const picture = @import("../../tools/picture.zig");
const setting = @import("setting.zig");
const self_zig = @import("self.zig");
const remote_ctl = @import("remote_ctl.zig");
const Attached = @import("attach.zig").Attached;

pub const Info = struct {
    model: []const u8 = "",
    experts: []const u8 = "none",
    trunk: []const u8 = "CPU",
    mtp: bool = false,
};

/// What the project instructions loaded (instructions.zig): one line per file when
/// /instructions lists them; empty when none was found.
pub const InstructionsInfo = struct {
    labels: []@import("instructions.zig").Loaded = &.{},
    text: []const u8 = "",
};

/// Where replies come from: this process's engine or a running server.
pub const Backend = union(enum) {
    local: *turn.Engine,
    remote: *Remote,

    fn reply(b: Backend, convo: *const Convo, sink: turn.Sink) !turn.Reply {
        return switch (b) {
            inline else => |e| e.reply(convo, sink),
        };
    }
    pub fn limit(b: Backend) usize {
        return switch (b) {
            inline else => |e| e.limit(),
        };
    }
    pub fn vision(b: Backend) bool {
        return switch (b) {
            inline else => |e| e.hasVision(),
        };
    }
    fn fit(b: Backend) ?usize {
        return switch (b) {
            .local => |e| e.session.last_fit,
            .remote => null, // the server's message already carries its count
        };
    }
    pub fn last(b: Backend) turn.Stats {
        return switch (b) {
            inline else => |e| e.last,
        };
    }
    /// The settings both keep under the same names.
    fn knobs(b: Backend) Knobs {
        return switch (b) {
            inline else => |e| .{ .params = &e.params, .seed = &e.seed, .max = &e.max_tokens },
        };
    }
};

/// chat.remote: whether a new interactive chat is reachable from another screen.
pub const RemoteMode = enum {
    ask,
    on,
    off,

    pub fn of(s: []const u8) RemoteMode {
        return if (std.mem.eql(u8, s, "on")) .on else if (std.mem.eql(u8, s, "off")) .off else .ask;
    }
};

/// What /retry asks for again.
pub const Failed = union(enum) {
    none, // the last exchange, from its start: it came to its end, or the user broke in
    here, // its request broke: the conversation waits for a reply as it stands
    out: convo_zig.Msg, // the message was refused for what is in it, and left the conversation: it would be in the way
    held: []const u8, // a hook of the user's stopped the message
};

const Knobs = struct { params: *sampler.SampleParams, seed: *?u64, max: *usize };

/// Thinking tokens for a step after the first, when the level is auto. Until a file is changed
/// the model may plan: the reply after the files were read is the one that designs. With 512
/// tokens there (until 2026-12-24) it wrote faulty programs and spent its time on repairs.
/// After that a short look at a result does; a failed check gets room to find the cause.
fn stepThink(changed: bool, failed: bool) usize {
    return if (!changed) think_level.high else if (failed) think_level.high / 2 else think_level.low * 2;
}

test "a step's thinking: room until the first change and after a failure, else little" {
    try std.testing.expect(stepThink(false, false) == 8192 and stepThink(false, true) == 8192);
    try std.testing.expect(stepThink(true, true) == 4096 and stepThink(true, false) == 1024);
}

pub const Chat = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    eng: Backend,
    convo: Convo,
    disp: Display,
    info: Info = .{},
    /// No tools at all here: the model is told so.
    bare: bool = false,
    /// The project instructions loaded at session start (instructions.zig); their text
    /// sits in the system prompt after Zinc's own, and /instructions lists the files.
    instructions: InstructionsInfo = .{},
    /// The user-set part of the system prompt (--system / /system); the instructions
    /// are appended to it by setSystemText, so /clear keeps both without doubling.
    system_user: []const u8 = "",
    /// the pictures of the messages to come
    attached: Attached,
    /// worse.zig's
    told_worse: @import("../../server/fallbacks.zig").Set = .{},
    /// notes, errors and the status line (stderr for one-shot replies)
    log: *std.Io.Writer,
    log_color: bool,
    first: []const u8 = "", // sent as soon as the chat stands
    then: []const u8 = "", // and this one after it
    asks: bool = false, // and before that: whether Zinc's server is to be started (other_pc.zig)
    own_start: @import("begin.zig").How = .no, // or how it comes up behind the chat
    own_always: bool = false, // the user said: each time, and it goes on when the chat ends
    refill: ?[]u8 = null, // a message for the line again, to be changed (takeback.zig)
    before: []const u8 = "", // what there was to say before that: a line each
    aloud: ?*std.Io.Writer = null, // while the rest waits for `before`: for what the user has to see now
    hooks: hooks_zig.Hooks = .{},
    hook_log: [600]u8 = undefined,
    hook_start: []const u8 = "", // what SessionStart added, for the first message
    nags: usize = 0, // how often a Stop hook kept this exchange going
    /// /superverify
    audit: @import("audit_run.zig").State = .{},
    /// no "ok" after settings (applying command-line flags)
    quiet: bool = false,
    own_screen: bool = true, // the conversation on a screen that is gone when it ends (screen.zig)
    /// a word on the desktop after a long turn, and when a question waits (notify.zig)
    notify: bool = false,
    opens_in: @import("opens.zig").Choice = .auto, // a file that is clicked
    awake: @import("awake.zig").Awake = .{}, // the computer does not go to sleep in a turn
    /// The conversation store (saved.zig); null: nothing is saved.
    store: ?*Store = null,
    conv_id: ?[]u8 = null,
    opened: ?@import("../../server/conv_store.zig").Conv = null, // the stored one that was just read, for replay.zig
    conv_title: []const u8 = "",
    last_file: []const u8 = "", // which conversation each folder had last (last.zig)
    by: conv_store.By = .user, // who talks here
    placed: bool = false, // the stored one says so, and this folder
    told_plan: bool = false, // the model was last told that plan mode is on
    step_level: ?think_level.Level = null, // for the next reply only
    owed: bool = false, // the last reply was all thinking: it is asked for its answer
    recovered: usize = 0, // the last messages came from journal.zig
    failed: Failed = .none, // (its texts lie with the conversation's)
    broke: bool = false, // the last message got no answer, and the user did not stop it (loop.zig)
    unfit: bool = false, // the last request was refused for what is in it
    /// What goes on ends by itself and is not broken off: files are being put back (takeback.zig).
    whole: std.atomic.Value(bool) = .init(false),
    leave: Leave = .{}, // the terminal is gone, or it is being closed: the running step is the last
    journaled: usize = 0, // messages of the running exchange that are on disk (journal.zig)
    live: ?*journal.Live = null, // where
    sent: sent_zig.Sent = .{}, // the conversation as it goes out, on disk
    returns: []const u8 = "", // what the user hears as a stored chat goes on (sent.zig), in the conversation's arena
    counted: usize = 0, // the server's own count (last.context) is for the chat with so many messages
    fresh: usize = 0, // about so many tokens came after them (trim.zig)
    beyond: usize = 0, // what the server counted beyond our own texts: its rules, its tools, the marks between messages
    shortened: usize = 0, // how often room was made: places in the conversation from before mean nothing then
    pasted: convo_zig.Pasted = .{}, // in this session, for the judge
    /// What the store holds of convo.msgs (by position) and of the system prompt.
    saved: std.ArrayList(saved.Saved) = .empty,
    saved_system: ?saved.Saved = null,
    /// the last reply was cut at its budget: 'continue' carries on
    cut: bool = false,
    /// engine diagnostics from stderr (diag.zig), shown above the prompt; off until started
    diag: diag.Capture = .{},
    /// headless -p: the Headless collector textSink records refused steps into (null off -p)
    headless_refused: ?*@import("headless.zig").Headless = null,

    /// The project's tools (coder.zig); null: a plain chat.
    coder: ?*coder_zig.Coder = null,
    coder_text: []const u8 = "",
    coder_far: []const u8 = "", // the same for a provider's model (prompt.zig)
    coder_here: []const u8 = "", // where the chat is, for Zinc's own (prompt.place): behind all that is the same in every folder
    names_skills: bool = false, // the user types here: a skill's /name counts anywhere in a message, not only at its start
    skills: skills_zig.Skills = .{},
    mcp: mcp_zig.Here = .{},
    memory: @import("memory.zig").Memory = .{}, // what it remembers of earlier chats
    mates: @import("mates.zig").Mates = .{}, // subagents that are over and can go on
    /// Where replies go instead of the display (-p's JSON and time limit); null: the display.
    to: ?turn.Sink = null,
    tee: ?*@import("events.zig").Tee = null, // `to` writes events down: it hears where a reply begins and ends, and the user's lines and notes
    /// /remote's box-side control (remote_ctl.zig); null: no interactive input box here.
    ctl: ?*remote_ctl.Ctl = null,
    remote_want: RemoteMode = .ask, // chat.remote, until /config or the first-start question settles it
    home: []const u8 = "", // the data home (chat.zig sets it): settings and remote-auth.json live under it
    /// Hears where a turn begins, and how it ends, with its answer (loop.zig: the window's title, a
    /// word on the desktop). Null: there is no box.
    told: ?struct { ctx: *anyopaque, f: *const fn (*anyopaque, Title.State, []const u8) void } = null,
    /// what was said and done so far, for a side question from the box's thread
    account: []u8 = "",
    account_mu: std.Io.Mutex = .init,
    still: ?*@import("beside.zig").Still = null, // what commands read while this works
    notes_to: ?*std.ArrayList(u8) = null, // a screen that stands says them itself (models.zig)
    /// A message the user finished while the exchange ran (loop.zig), owned by the caller.
    steer: ?struct { ctx: *anyopaque, f: *const fn (*anyopaque) ?@import("editor.zig").Line } = null,
    /// chat.note: a message taken up mid-turn says so to the model (convo.aside_note)
    aside_note: bool = false,
    /// this exchange: when it began, and the calls it ran
    t0: i96 = 0,
    spent0: f64 = 0, // dollars, when the exchange began
    times: stats_line.Times = .{}, // and what the ones before took
    steps: usize = 0,
    /// -p --max-turns: replies an exchange may take (0: no limit).
    max_replies: usize = 0,
    ending: bool = false, // the reply after the last of them: its calls are not run
    /// what /undo and /redo go back to besides the files
    back: takeback.Back = .{},

    pub fn sink(c: *Chat) turn.Sink {
        return c.to orelse c.disp.sink();
    }

    /// Work in this folder: its tools join the server's, their rules the system prompt.
    pub fn useProject(c: *Chat, k: *coder_zig.Coder, rules: []const u8) void {
        c.coder = k;
        c.coder_text = rules;
        k.skills = &c.skills;
        k.memory = &c.memory;
        c.memory.home = k.home;
        c.disp.peek = &k.peek;
        c.disp.files = .{ .io = c.io, .root = k.project.root, .home = k.home };
        if (@import("builtin").os.tag != .windows) if (c.store) |s| {
            k.project.undo.pen = s.pen;
        };
        c.setTools();
    }

    /// Another model answers or helps: the tools, the rules and the name on screen follow.
    pub fn changed(c: *Chat) !void {
        const w = c.eng.remote.who orelse return;
        c.info.model = w.label();
        if (c.coder != null) c.setTools();
        try c.setSystemText(c.system_user);
        c.disp.seedMeters(c.eng.last().context, c.eng.limit(), 0);
    }

    fn setTools(c: *Chat) void {
        const k = c.coder.?;
        k.own = c.eng.remote.far() == null;
        if (k.symbol == null) k.symbol = @import("servers.zig").offered(k, std.heap.page_allocator) catch false;
        var zincs = coder_zig.toolsJson(.{ .run = k.cache != null, .user = k.user, .skill = c.skills.rules.len > 0, .far = c.eng.remote.far() != null, .symbol = k.symbol.?, .screen = @import("../../tools/settings.zig").screen(), .whole = k.whole });
        c.memory.offered = c.memory.on and k.user; // (with nobody there to see what it notes, it notes nothing)
        if (c.memory.offered) zincs = @import("memory_tool.zig").with(std.heap.page_allocator, zincs) catch zincs;
        // (a plugin's tools are commands: without a sandbox there are none; kept as long as the program)
        const own_ = if (k.cache != null) k.plugins.json(std.heap.page_allocator, zincs) catch zincs else zincs;
        c.eng.remote.project = own_;
        c.eng.remote.around = k;
        defer if (k.only) |l| c.eng.remote.offer(l);
        const w = c.eng.remote.who orelse return;
        k.who = w;
        w.base = own_;
        c.eng.remote.project = w.tools(std.heap.page_allocator, c.eng.remote.far() != null) catch own_;
    }

    /// A chat begins: what is remembered by now stands in its system text, and stays as it is.
    pub fn remember(c: *Chat) !void {
        const k = c.coder orelse return;
        if (!c.memory.on and !c.memory.offered) return;
        c.memory.look(if (k.ground != null) null else k.project.root);
        if (c.convo.msgs.items.len == 0) c.convo.notes = null; // (one that goes on has its own)
        if (c.memory.offered != (c.memory.on and k.user)) c.setTools();
        try c.setSystemText(c.system_user);
    }

    pub const bare_rules = "This chat has no tools: you cannot run commands, read or write files, or look anything up. Never write that you are about to run or check something, and never write a command as if it ran. Answer from what you know and what the user gives you; when something has to be run or read, ask the user to do it and show you.";

    /// The system prompt as sent: the user's part, the project tools' rules, the skills, the project
    /// instructions, what is remembered.
    pub fn setSystemText(c: *Chat, user: []const u8) !void {
        const duped = try c.gpa.dupe(u8, user);
        c.gpa.free(c.system_user);
        c.system_user = duped;
        var ar: std.heap.ArenaAllocator = .init(c.gpa);
        defer ar.deinit();
        const a = ar.allocator();
        if (c.memory.on and c.convo.notes == null) c.convo.notes = try c.convo.arena.allocator().dupe(u8, c.memory.own);
        try c.convo.setSystem(try c.systemFor(a, c.eng == .remote and c.eng.remote.far() != null, if (c.coder != null) try self_zig.inText(c, a) else ""));
    }

    /// The same for Zinc's own model or for a provider's (`far`): a subagent may be the other one.
    /// `self`: what it is told of itself (self.zig).
    pub fn systemFor(c: *const Chat, a: std.mem.Allocator, far: bool, self: []const u8) ![]u8 {
        const u = std.mem.trim(u8, c.system_user, " \t\r\n");
        const p = std.mem.trim(u8, c.instructions.text, " \t\r\n");
        const k = c.coder;
        const own_ = if (far and c.coder_far.len > 0) c.coder_far else c.coder_text;
        const names = if (k != null and (c.skills.rules.len > 0 or p.len > 0 or k.?.ground != null)) @import("prompt.zig").names(k.?.runs()) else "";
        // (Zinc's server adds the guard itself)
        // (last, for it is another one in every chat: all before it has been read)
        const notes = if (k == null or !c.memory.on) "" else if (far) c.memory.far else c.convo.notes orelse c.memory.own;
        const at = if (far) "" else c.coder_here; // (the user's own words are the folder's, or this chat's: behind it)
        const parts = [_][]const u8{ if (c.bare) bare_rules else "", if (at.len > 0) "" else u, own_, at, if (at.len > 0) u else "", self, if (far and k != null) @import("../../tools/guard.zig").short else "", names, if (k != null) c.skills.rules else "", if (std.mem.indexOf(u8, u, p) != null) "" else p, notes };
        var joined: std.ArrayList(u8) = .empty;
        errdefer joined.deinit(a);
        for (parts) |x| if (x.len > 0) {
            if (joined.items.len > 0) try joined.appendSlice(a, "\n\n");
            try joined.appendSlice(a, x);
        };
        return joined.toOwnedSlice(a);
    }

    pub fn init(gpa: std.mem.Allocator, io: std.Io, eng: Backend, out: *std.Io.Writer, color: bool) Chat {
        return .{ .gpa = gpa, .io = io, .eng = eng, .attached = .{ .gpa = gpa, .io = io }, .convo = .init(gpa), .disp = .{ .out = out, .io = io, .color = color, .gpa = gpa, .crew = .{ .gpa = gpa } }, .log = out, .log_color = color };
    }

    pub fn dropOpened(c: *Chat) void {
        if (c.opened) |*x| x.deinit();
        c.opened = null;
    }

    pub fn deinit(c: *Chat) void {
        c.audit.deinit();
        if (c.live) |l| l.leave(c);
        c.dropOpened();
        c.gpa.free(c.account);
        if (c.refill) |x| c.gpa.free(x);
        c.gpa.free(c.system_user);
        c.attached.deinit();
        c.disp.deinit();
        c.convo.deinit();
        c.newConversation();
        c.memory.deinit();
        c.leave.deinit(c);
        c.pasted.clear(c.gpa);
        if (c.eng == .remote) if (c.eng.remote.who) |w| {
            w.pen = null;
        };
        if (c.store) |s| if (s.pen) |p| {
            if (!p.ends(1000) and !c.leave.slow) std.debug.print("zinc: saving the chat, the drive is busy\n", .{});
            p.end();
            if (p.fault()) |e| std.debug.print("zinc: the last of this chat could not be saved: {s}\n", .{@errorName(e)});
        };
    }

    /// The next save starts a new stored conversation, and nothing leads back to this one.
    pub fn newConversation(c: *Chat) void {
        c.back.drop(c.gpa);
        c.reset();
        if (c.eng == .remote) if (c.eng.remote.who) |w| w.owes(0);
        if (c.coder) |k| k.undoLeave();
    }

    /// The next save starts a new stored conversation. The chat goes on (shorten.zig): what came
    /// into it, what the user allowed and the loaded skills stay.
    pub fn storeAnew(c: *Chat) void {
        c.sent.close(c);
        if (c.conv_id) |id| {
            c.leave.left(c, id);
            c.gpa.free(id);
        }
        if (c.conv_title.len > 0) c.gpa.free(c.conv_title);
        c.conv_id = null;
        c.placed = false;
        c.conv_title = "";
        for (c.saved.items) |x| c.gpa.free(x.id);
        c.saved.clearAndFree(c.gpa);
        if (c.saved_system) |x| c.gpa.free(x.id);
        c.saved_system = null;
        c.cut = false;
        c.failed = .none;
        // the next reply names a new server conversation (workspace, approvals)
        if (c.eng == .remote) {
            c.eng.remote.conv_id = "";
            c.eng.remote.resumed_conv_id = null;
        }
    }

    /// Another chat.
    pub fn reset(c: *Chat) void {
        c.storeAnew();
        c.mates.clear(c.gpa);
        c.counted = 0;
        c.fresh = 0;
        c.beyond = 0;
        if (c.eng == .remote) {
            c.eng.remote.web = false;
            c.eng.remote.last.context = 0; // that was the other one's
            c.disp.seedMeters(0, c.eng.remote.n_ctx, 0);
        }
        @import("web_here.zig").forget();
        c.told_plan = false;
        if (c.coder) |k| k.forget();
        c.skills.forget();
        c.disp.dropPictures();
        c.disp.crew.clear();
        if (c.coder) |k| if (k.jobs) |s| {
            c.disp.crew.jobs = s.last;
            s.before.store(s.last, .release);
        };
    }

    /// What the drive refused meanwhile is said now, not with the next message, and given once more.
    pub fn unsaved(c: *Chat) !void {
        const p = (if (c.store) |s| s.pen else null) orelse return;
        if (p.within(100) and p.failed()) try c.save();
    }

    fn save(c: *Chat) !void {
        saved.persist(c) catch |e| try c.fail("Not saved: {s}", .{@errorName(e)});
    }

    /// Persist the conversation as it stands (headless runs use this after the reply).
    pub fn persist(c: *Chat) !void {
        try c.save();
    }

    pub fn note(c: *Chat, comptime fmt: []const u8, args: anytype) !void {
        if (c.tee) |tee| {
            const s = try std.fmt.allocPrint(c.gpa, fmt, args);
            defer c.gpa.free(s);
            try tee.note(s);
        }
        if (c.notes_to) |l| return l.print(c.gpa, " " ++ fmt, args);
        const w = c.log;
        if (c.disp.docked) try c.disp.gap(.note);
        if (c.log_color) { // dim, word-wrapped to the terminal
            const s = try std.fmt.allocPrint(c.gpa, fmt, args);
            defer c.gpa.free(s);
            var r: Renderer = .{ .out = w, .width = c.disp.textWidth(), .margin = c.disp.margin(), .flows = c.disp.flows, .markdown = false, .base = theme_zig.dim, .mark = if (c.disp.docked and c.disp.alone) theme_zig.dot ++ " " else "", .mark_look = theme_zig.dim };
            try r.feed(s);
            try r.finish();
        } else {
            const s = try std.fmt.allocPrint(c.gpa, fmt, args);
            defer c.gpa.free(s);
            try w.print("{f}\n", .{text_mod.safe(s)});
        }
        try w.flush();
    }

    /// What went wrong at a provider: a line of what it is and what to do, and dim under it what
    /// the provider says. After a refusal also what became of the files.
    fn trouble(c: *Chat) !void {
        const r = c.eng.remote;
        var arena = std.heap.ArenaAllocator.init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var one = r.wrong.text();
        if (r.wrong.kind == .refused) if (r.far()) |x| {
            // what it stopped at came after the last reply; that one was let through
            const by = try c.convo.arena.allocator().dupe(u8, x.by);
            var i = c.convo.msgs.items.len;
            while (i > 0 and c.convo.msgs.items[i - 1].role != .assistant) : (i -= 1) c.convo.msgs.items[i - 1].no_to = by;
            one = try std.mem.concat(a, u8, &.{ one, " ", try c.filesNow(a), "Say it another way, or pick another model with /model, then /retry." });
        };
        if (c.tee) |tee| {
            try tee.fail(one);
            const more = r.wrong.more();
            if (more.len > 0) try tee.fail(more);
        }
        const w = c.log;
        if (c.disp.docked) try c.disp.gap(.note);
        const margin = c.disp.margin();
        for ([_][]const u8{ one, r.wrong.more() }, 0..) |s, k| {
            if (s.len == 0) continue;
            if (!c.log_color) {
                try w.print("{s}{f}\n", .{ if (k == 0) "error: " else "", text_mod.safe(s) });
                continue;
            }
            for (try Renderer.lines(a, s, @max(c.disp.textWidth(), margin + 28) - margin - 2, .{ .out = undefined, .cell = true, .markdown = false, .base = if (k == 1) theme_zig.dim else theme_zig.bad }), 0..) |l, i| {
                try w.print("{s}{s}" ++ theme_zig.reset ++ "\n", .{ if (i == 0 and k == 0) c.disp.dotted(c.disp.alone) else "  "[0..@min(margin, 2)], l });
            }
        }
        try w.flush();
    }

    /// What this exchange did to files, in a sentence.
    fn filesNow(c: *Chat, a: std.mem.Allocator) ![]const u8 {
        const k = c.coder orelse return "";
        const row = saved.rowOf(c.convo.msgs.items, c.lastExchange() orelse return "");
        var out: std.ArrayList(u8) = .empty;
        var n: usize = 0;
        var more = false; // of what commands did there is no whole account
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (try k.parts(a)) |p| for (p.p.undo.steps.items) |s| if (s.row >= row) {
            more = more or s.left.len > 0 or s.stays.len > 0;
            for (s.changes) |x| {
                const path = try std.mem.concat(a, u8, &.{ p.name, x.path });
                if ((try seen.getOrPut(a, path)).found_existing) continue;
                n += 1;
                if (n <= 3) try out.print(a, "{s}{s}", .{ if (n > 1) ", " else "", path });
            }
        };
        if (n == 0) return if (more) "What commands did before stays. " else "No file was changed. ";
        if (n > 3) try out.print(a, " and {d} more", .{n - 3});
        return std.fmt.allocPrint(a, "Changed before, and still so: {s}{s} (/undo takes it back). ", .{ out.items, if (more) ", and what commands did besides" else "" });
    }

    pub fn fail(c: *Chat, comptime fmt: []const u8, args: anytype) !void {
        if (c.tee) |tee| {
            const s = try std.fmt.allocPrint(c.gpa, fmt, args);
            defer c.gpa.free(s);
            try tee.fail(s);
        }
        if (c.notes_to) |l| return l.print(c.gpa, " " ++ fmt, args);
        const w = c.log;
        if (c.disp.docked) try c.disp.gap(.note);
        const s = try std.fmt.allocPrint(c.gpa, fmt, args);
        defer c.gpa.free(s);
        if (c.log_color) {
            var arena = std.heap.ArenaAllocator.init(c.gpa); // the word is red; what it says wraps beside it
            defer arena.deinit();
            const margin = c.disp.margin();
            for (try Renderer.lines(arena.allocator(), s, @max(c.disp.textWidth(), margin + 28) - margin - 8, .{ .out = undefined, .cell = true, .markdown = false }), 0..) |l, i| {
                try w.print("{s}{s}{s}" ++ theme_zig.reset ++ "\n", .{ if (i == 0) c.disp.dotted(c.disp.alone) else "  "[0..@min(margin, 2)], if (i == 0) theme_zig.bad ++ "error:" ++ theme_zig.reset ++ " " else "       ", l });
            }
        } else {
            try w.writeAll(c.disp.dotted(c.disp.alone));
            try w.print("error: {f}\n", .{text_mod.safe(s)});
        }
        try w.flush();
    }

    pub fn banner(c: *Chat) !void {
        if (!try @import("logo.zig").open(c)) try c.head();
        if (c.eng == .remote) {
            const said = if (c.own_start != .no) "" else try @import("who.zig").banner(c.gpa, c.eng.remote);
            defer c.gpa.free(said);
            if (said.len > 0) try c.note("{s}", .{said});
        }
        if (c.coder) |k| if (k.no_run.len > 0) try c.note("{s}.", .{k.no_run});
        if (c.coder) |k| if (k.whole) try c.fail("{s}", .{coder_zig.whole_text});
        try mcp_zig.offer(c);
        try c.offerHooks();
        if (c.coder) |k| for (k.plugins.faults) |f| try c.fail("{s}", .{f});
        try c.offerPlugins();
    }

    /// The first lines of a chat: who answers, and where.
    pub fn head(c: *Chat) !void {
        const w = c.log;
        const bold, const dim, const off = if (c.disp.color) .{ theme_zig.bold, theme_zig.dim, theme_zig.reset } else .{ "", "", "" };
        if (c.disp.flows) try w.writeAll("\n"); // (at the top of the window)
        try w.splatByteAll(' ', c.disp.margin());
        var v: [48]u8 = undefined;
        try w.print("{s}Zinc{s} {s}{s}{s}", .{ bold, off, dim, info.build(&v, @import("build_info").version, @import("build_info").commit), off });
        if (!c.disp.docked and c.info.model.len > 0) try w.print(text_mod.sep ++ "{f}", .{text_mod.safe(c.info.model)}); // (else it stands under the line)
        var b: [600]u8 = undefined;
        if (c.coder) |k| try w.print(text_mod.sep ++ "{f}", .{text_mod.safe(info.short(&b, k.project.root))});
        try w.writeAll("\n");
        try w.flush(); // (nothing may follow it for a while)
        c.disp.last = .note;
        if (c.eng == .remote) try info.banner(c) else try c.note("experts {s}, trunk {s}, context {d}, images {s}{s}", .{
            c.info.experts,                         c.info.trunk, c.eng.limit(), if (c.eng.vision()) "on" else "off",
            if (c.info.mtp) ", MTP drafts" else "",
        });
    }

    /// A message of the user's, with the pictures it names (attach.zig); they show under it.
    pub fn addUser(c: *Chat, msg: []const u8, aside: bool) !void {
        var arena = std.heap.ArenaAllocator.init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        // (a finished job, a hook and a skill name files too, and it is not the user who speaks there)
        const own_ = if (std.mem.startsWith(u8, msg, convo_zig.job_mark)) 0 else @min(std.mem.indexOf(u8, msg, convo_zig.hook_mark) orelse msg.len, std.mem.indexOf(u8, msg, convo_zig.skill_mark) orelse msg.len);
        const new = try c.attached.mentioned(a, msg[0..own_], c.eng.vision());
        if (new.no) |why| try c.note("{s}", .{why});
        const got = try c.attached.take(a, if (new.text) |t| try std.mem.concat(a, u8, &.{ t, msg[own_..] }) else msg, if (c.coder) |k| k.project.root else null);
        const images = try a.alloc(convo_zig.Image, got.pics.len);
        for (got.pics, images) |p, *i| i.* = try imageOf(a, p);
        const planning = if (c.coder) |k| k.planning else false;
        const note_: []const u8 = if (planning) c.coder.?.plan_note else if (c.told_plan) convo_zig.plan_off else "";
        const skill = if (c.names_skills) try skills_zig.named(c, a, try c.pasted.without(a, msg[0..own_])) else ""; // (not what a pasted text names)
        try c.convo.add(.{ .role = .user, .content = try std.mem.concat(a, u8, &.{ got.text, if (skill.len > 0) convo_zig.skill_mark else "", skill, if (c.coder != null) @import("status.zig").hint(msg) else "", if (c.coder) |k| k.sudo.news() else "", try self_zig.news(c, a), note_ }), .images = images, .aside = aside });
        c.told_plan = planning;
        if (c.coder) |k| k.wish.heard(try c.pasted.without(a, c.convo.last().?.said()));
        if (c.to != null or try c.disp.pictures(got.pics)) return;
        var b: [64]u8 = undefined;
        for (got.pics[got.noted..]) |p| try c.note("{s}, {s}", .{ p.path, p.facts(&b) });
    }

    /// A call's result as the model gets it, a picture it read with it.
    pub fn resultOf(c: *Chat, a: std.mem.Allocator, id: []const u8, r: coder_zig.Coder.Answer) !convo_zig.Msg {
        var m: convo_zig.Msg = .{ .role = .tool, .content = r.text, .call_id = id, .step = r.step };
        if (r.picture) |p| {
            if (c.eng.vision()) m.images = try a.dupe(convo_zig.Image, &.{try imageOf(a, p)}) else m.content = try std.mem.concat(a, u8, &.{ r.text, " You cannot see it: this model has no vision. The user sees it." });
        }
        return m;
    }

    fn imageOf(a: std.mem.Allocator, p: picture.Picture) !convo_zig.Image {
        const s = try picture.send(a, p);
        return .{ .b64 = s.b64, .mime = s.mime };
    }

    /// The hooks are told where this conversation's file is.
    pub fn hookLog(c: *Chat) void {
        if (c.store) |s| if (c.conv_id) |id| {
            c.hooks.log = std.fmt.bufPrint(&c.hook_log, "{s}/{s}.jsonl", .{ s.dir, id }) catch "";
        };
    }

    /// The user's hooks for an event of the chat itself. What they have to tell the user shows.
    pub fn hook(c: *Chat, a: std.mem.Allocator, e: hooks_zig.Event, key: []const u8, value: std.json.Value) !hooks_zig.Said {
        if (!c.hooks.any(e)) return .{};
        c.hookLog();
        var more: std.json.ObjectMap = .empty;
        if (key.len > 0) try more.put(a, key, value);
        if (e == .Stop) try more.put(a, "stop_hook_active", .{ .bool = c.nags > 0 });
        const said = c.hooks.fire(a, c.io, e, if (e == .SessionStart or e == .SessionEnd) value.string else "", more, if (c.coder) |k| (if (k.planning) "plan" else if (k.mode == .manual) "default" else "auto") else "default", if (c.to != null or c.disp.docked) (if (e == .SessionEnd) null else c.sink()) else if (c.log_color or c.aloud != null) startSink(c) else null) catch |err| {
            if (err != error.Interrupted) return err;
            if (e == .SessionStart) return .{};
            if (e != .Stop) try c.note("Stopped.", .{});
            return error.ReplyFailed;
        };
        if (c.disp.docked) c.disp.doing("");
        if (said.warn.len > 0) try c.note("{s}", .{said.warn});
        return said;
    }

    /// Before the box stands, and after it is gone: a line of its own says what is waited for (Ctrl+C
    /// ends the program there).
    fn startSink(c: *Chat) turn.Sink {
        const S = struct {
            fn say(ctx: *anyopaque, line_: []const u8) anyerror!void {
                const x: *Chat = @ptrCast(@alignCast(ctx));
                const w = x.aloud orelse x.disp.out; // (`log` is kept back until the box stands)
                try w.print("  " ++ theme_zig.dim ++ "{f}" ++ theme_zig.reset ++ "\n", .{text_mod.safe(line_)});
                try w.flush();
            }
            fn put(_: *anyopaque, _: []const u8) anyerror!void {}
            fn no(_: *anyopaque) bool {
                return false;
            }
        };
        return .{ .ctx = c, .thinking = S.put, .text = S.put, .stop = S.no, .tool_start = S.say };
    }

    /// "/plugins": what they add; "/plugins add": the project's too, from the next message on.
    pub fn showPlugins(c: *Chat, arg: []const u8) !void {
        const k = c.coder orelse return c.note("Plugins need a project.", .{});
        const p = &k.plugins;
        if (std.mem.eql(u8, arg, "add")) {
            if (p.offered.len == 0) return c.note("No project plugins to turn on.", .{});
            @import("allowed.zig").add(c.gpa, c.io, k.allow_file, k.project.root, .{ .text = p.key, .outside = true }) catch |e| return if (e == error.Damaged) c.note("{s}", .{@import("allowed.zig").damaged_text}) else e;
            return c.note("On from the next start; zinc -c keeps this chat. If they change, Zinc asks again.", .{});
        }
        for (p.faults) |f| try c.fail("{s}", .{f});
        if (p.names.len == 0 and p.offered.len == 0) return c.note("No plugins. One is a folder with a plugin.toml, in .zinc/plugins here or in ~/.zinc/plugins.", .{});
        for (p.names) |n| try c.note("{s}", .{n});
        for (p.tools) |t| try c.note("  {s: <14} {s}", .{ t.name, t.about });
        for (p.rules) |r| try c.note("  {s}", .{r.say});
        try c.offerPlugins();
    }

    /// A project's plugins are commands from a repository: named, and used after a yes.
    pub fn offerPlugins(c: *Chat) !void {
        const k = c.coder orelse return;
        if (k.plugins.offered.len == 0) return;
        const l = try std.mem.join(c.gpa, ", ", k.plugins.offered);
        defer c.gpa.free(l);
        try c.note("This project has its own plugins: {s}. Off until /plugins add. Read them first: .zinc/plugins.", .{l});
    }

    /// "/hooks": which run; "/hooks add": the project's too.
    pub fn showHooks(c: *Chat, arg: []const u8) !void {
        const h = &c.hooks;
        const k = c.coder orelse return c.note("Hooks need a project.", .{});
        if (std.mem.eql(u8, arg, "add")) {
            if (h.offered.len == 0) return c.note("No project hooks to turn on.", .{});
            @import("allowed.zig").add(c.gpa, c.io, k.allow_file, k.project.root, .{ .text = h.key, .outside = true }) catch |e| return if (e == error.Damaged) c.note("{s}", .{@import("allowed.zig").damaged_text}) else e;
            const all = try c.gpa.alloc(hooks_zig.Hook, h.all.len + h.offered.len); // (as long as the chat)
            @memcpy(all[0..h.all.len], h.all);
            @memcpy(all[h.all.len..], h.offered);
            h.all = all;
            h.offered = &.{};
            return c.note("On. If they change, Zinc asks again.", .{});
        }
        if (h.all.len == 0 and h.offered.len == 0) return c.note("No hooks. Zinc runs Claude Code's: ~/.claude/settings.json, and a project's .claude/settings.json.", .{});
        for (h.all) |x| try c.note("{t: <18}{s: <14} {s}{s}", .{ x.event, if (x.matcher.len > 0) x.matcher else "*", x.command, if (x.theirs) "  (this project's)" else "" });
        if (h.offered.len > 0) try c.offerHooks();
        if (h.other > 0) try c.note("{d} of another type than \"command\" are left out: Zinc does not run those.", .{h.other});
    }

    /// The project's hooks are code from a repository: shown in full, run after a yes.
    pub fn offerHooks(c: *Chat) !void {
        if (c.hooks.offered.len == 0) return;
        try c.note("This project has its own hooks. Off until /hooks add.", .{});
        for (c.hooks.offered) |x| try c.note("  {t} {s}: {s}", .{ x.event, if (x.matcher.len > 0) x.matcher else "*", x.command });
    }

    /// The Stop hooks want it to go on: their reason is the next message. At most 8 times, and
    /// never when it was the user who stopped it, or nobody is there any more.
    fn heldBack(c: *Chat) !bool {
        if (!c.hooks.any(.Stop) or c.nags == 8 or c.leave.now()) return false;
        const s_ = c.sink();
        if (s_.stop(s_.ctx)) return false;
        var arena = std.heap.ArenaAllocator.init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const last = if (c.convo.last()) |m| m.content else "";
        const s = c.hook(a, .Stop, "last_assistant_message", .{ .string = last }) catch |e| return if (e == error.ReplyFailed) false else e;
        const why = s.deny orelse if (s.context.len > 0) s.context else return false;
        if (s.stop) return false;
        c.nags += 1;
        try c.note("A hook keeps it going: {s}", .{why});
        try c.convo.add(.{ .role = .user, .aside = true, .content = try std.mem.concat(a, u8, &.{ convo_zig.hook_mark, why }) });
        return true;
    }

    /// A user message: send it, stream the reply.
    pub fn send(c: *Chat, msg_: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(c.gpa);
        defer arena.deinit();
        if (c.disp.docked) c.disp.doing(""); // (else the last reply's words stand there until the request goes out)
        const said = c.hook(arena.allocator(), .UserPromptSubmit, "prompt", .{ .string = msg_ }) catch |e| {
            if (e == error.ReplyFailed) c.failed = .{ .held = try c.convo.arena.allocator().dupe(u8, msg_) };
            return e;
        };
        if (said.deny) |why| {
            c.failed = .{ .held = try c.convo.arena.allocator().dupe(u8, msg_) };
            try c.fail("a hook stopped this message: {s}", .{why});
            c.broke = true;
            return error.ReplyFailed;
        }
        const extra = if (c.hook_start.len > 0 and said.context.len > 0) try std.mem.concat(arena.allocator(), u8, &.{ c.hook_start, "\n", said.context }) else if (c.hook_start.len > 0) c.hook_start else said.context;
        c.hook_start = "";
        const msg = if (extra.len > 0) try std.mem.concat(arena.allocator(), u8, &.{ msg_, convo_zig.hook_mark, extra }) else msg_;
        c.nags = 0;
        _ = try c.madeRoom();
        const at = c.convo.msgs.items.len;
        try c.addUser(msg, false);
        if (c.coder) |k| k.begin(saved.rowOf(c.convo.msgs.items, at));
        takeback.forget(c);
        c.began();
        c.tell();
        if (!c.disp.docked) c.disp.last = .none;
        if (c.coder != null) try c.save(); // the message is safe before the work begins
        try @import("new_dirs.zig").look(c);
        try c.work(at);
        try @import("new_dirs.zig").look(c);
    }

    /// Replies until the exchange ends. One that breaks stays as far as it came: the files are
    /// changed, and the model has to know. /retry goes on from there. `new`: where a message
    /// stands that goes out for the first time. It leaves the chat only when it was refused itself.
    fn work(c: *Chat, new: ?usize) !void {
        const cuts = c.shortened;
        c.failed = .none;
        if (c.still) |s| s.take(c);
        defer if (c.still) |s| s.drop(c.io);
        defer if (!c.leave.mid) journal.done(c);
        defer c.disp.turnOver() catch {}; // (also one that was stopped, or broke)
        c.generate() catch |e| {
            if (c.leave.mid) return e; // its steps are in the journal, for the chat that goes on
            if (c.unfit and new != null and c.convo.msgs.items.len == new.? + 1 and c.shortened == cuts) {
                c.failed = .{ .out = c.convo.pop().? }; // refused once, it would be with every message after it
                return e;
            }
            c.failed = .here;
            try c.save();
            return e;
        };
    }

    /// /retry: what got no answer is asked again as it stands, and nothing that was done goes. An
    /// exchange that came to its end begins anew, from the files as they were before it.
    fn retry(c: *Chat) !void {
        const gone: ?convo_zig.Msg = switch (c.failed) {
            .out => |x| x,
            .here => c.convo.last(),
            else => null,
        };
        if (gone) |x| if (x.no_to.len > 0 and c.eng == .remote) if (c.eng.remote.far()) |f| if (std.mem.eql(u8, f.by, x.no_to))
            return c.note("{s} would stop the same again. Say it another way, or pick another model with /model first.", .{f.model.label()});
        switch (c.failed) {
            .none => {},
            .held => |t| {
                const t_ = try c.gpa.dupe(u8, t);
                defer c.gpa.free(t_);
                return c.send(t_);
            },
            .out => |m| {
                const at = c.convo.msgs.items.len;
                try c.convo.msgs.append(c.convo.arena.allocator(), m);
                if (c.coder) |k| k.begin(saved.rowOf(c.convo.msgs.items, at));
                if (c.coder != null) try c.save();
                takeback.forget(c);
                c.began();
                return c.work(at);
            },
            .here => {
                const last = c.convo.last() orelse return c.note("Nothing to retry.", .{});
                if (last.role == .assistant) { // (a stored exchange that broke off: its steps are in that one)
                    try c.disp.said("go on");
                    return c.send("go on");
                }
                takeback.forget(c);
                c.began();
                return c.work(null);
            },
        }
        const last = c.convo.last() orelse return c.note("Nothing to retry.", .{});
        if (c.coder == null) {
            const prev = if (last.role == .assistant) c.convo.pop() else null;
            c.generate() catch |err| {
                // the failed retry keeps the old reply, on any error (unless a new one was added)
                if (prev) |m| if (c.convo.last()) |l| if (l.role != .assistant) try c.convo.add(m);
                return err;
            };
            return;
        }
        const at = c.lastAsked() orelse return c.note("That message is in the summary now. /undo brings the full chat back.", .{});
        const cuts = c.shortened;
        try takeback.again(c, at);
        c.began();
        c.work(null) catch |e| {
            // nothing came of it: all is as it was, the files too
            if (!c.leave.mid and c.convo.msgs.items.len == at + 1 and c.shortened == cuts) {
                _ = c.convo.pop();
                c.failed = .none;
                try takeback.redo(c);
            } else takeback.forget(c);
            return e;
        };
        takeback.forget(c);
    }

    /// The context's size from the text, until a reply counts it.
    pub fn weigh(c: *Chat) void {
        if (c.eng != .remote) return;
        const r = c.eng.remote;
        r.last.context = c.guess() + c.beyond;
        c.counted = c.convo.msgs.items.len;
        c.fresh = 0;
        c.disp.seedMeters(r.last.context, r.n_ctx, 0);
    }

    fn guess(c: *Chat) usize {
        const far = c.eng.remote.far() != null;
        var bytes: usize = c.convo.system.len + c.eng.remote.project.len;
        for (c.convo.msgs.items) |*m| bytes += m.sentTo(far).len + if (m.muteTo(far)) 0 else m.reasoning.len;
        return bytes * 10 / 36;
    }

    fn began(c: *Chat) void {
        c.t0 = std.Io.Clock.awake.now(c.io).nanoseconds;
        c.steps = 0;
        if (c.eng == .remote) c.spent0 = if (c.eng.remote.who) |w| w.spent() else 0;
        c.disp.began();
    }

    /// The answer that just ended, with what is known of it. (One with calls: only its own time.)
    fn kept(c: *Chat, r: *const turn.Reply) void {
        const who = if (c.eng == .remote) c.eng.remote.who else null;
        const far = c.eng == .remote and c.eng.remote.far() != null;
        var cost: [24]u8 = undefined;
        const alone: i64 = @intCast((r.stats.prefill_ns + r.stats.decode_ns) / std.time.ns_per_ms);
        c.disp.keep(.{
            .text = c.convo.last().?.content,
            .name = if (who) |w| w.label() else c.info.model,
            .ms = if (r.calls.len > 0) alone else c.since(),
            .tokens = r.stats.tokens,
            .rate = if (far) 0 else r.stats.tokPerS(),
            .cost = if (far) who.?.price(&cost, if (r.calls.len > 0) r.stats.cost else who.?.spent() - c.spent0) else "",
        });
    }

    /// ms since the exchange began.
    fn since(c: *const Chat) i64 {
        return @intCast(@divTrunc(std.Io.Clock.awake.now(c.io).nanoseconds - c.t0, std.time.ns_per_ms));
    }

    /// Replies, and the terminal's own tools between them, until one ends without a call.
    fn generate(c: *Chat) !void {
        var n: usize = 1;
        var room = true;
        c.disp.metered = !(c.eng == .remote and c.eng.remote.far() != null);
        defer c.step_level = null;
        c.awake.hold();
        defer c.awake.let();
        if (c.coder) |k| k.sudo.working(true);
        defer if (c.coder) |k| if (k.sudo.over()) c.note("sudo is off again.", .{}) catch {};
        var end: Title.State = .failed;
        c.tells(.working);
        defer c.tells(end);
        defer c.times.add(c.since(), if (c.eng == .remote) if (c.eng.remote.who) |w| w.spent() - c.spent0 else 0 else 0);
        var from = c.begins();
        var cuts = c.shortened;
        c.owed = false;
        defer if (c.eng == .remote) {
            c.eng.remote.no_calls = false;
        };
        while (true) : (n += 1) {
            c.lastWords();
            if (!try c.reply(false) and !try c.heldBack()) {
                try @import("audit_run.zig").feed(c, true);
                const s_ = c.sink();
                if (s_.stop(s_.ctx) or c.leave.now() or !try @import("audit_run.zig").deliver(c, true, null)) break; // (else it goes on with what was found)
            }
            if (c.coder != null) journal.step(c, from);
            if (c.leave.now()) return c.leaves();
            if (c.owed) {
                c.step_level = .off; // the thinking is done: a call now, or the answer
                continue;
            }
            if (c.convo.think == .auto) c.step_level = .{ .tokens = stepThink(c.convo.changedSince(from), c.troubled()) };
            c.fresh = trim.since(c, c.counted);
            if (try trim.run(c, trim.full(c))) try c.note("Old output left out to stay fast: about {d}K tokens now.", .{(c.eng.last().context + c.fresh) / 1024});
            if (try trim.fit(c)) try c.note("That was more than fits into this chat, so its middle was left out.", .{});
            if (n == c.max_replies) {
                try c.lastTurn();
                c.cut = true;
                try c.save();
                end = .stopped;
                return c.note("Stopped after {d} step{s} (--max-turns).", .{ n, if (n == 1) "" else "s" });
            }
            if (room) room = try c.madeRoom(); // (once it failed, not at every step again)
            if (c.leave.now()) return c.leaves();
            if (cuts != c.shortened) { // it goes on in another conversation
                cuts = c.shortened;
                from = c.begins();
            }
            const told = try @import("audit_run.zig").deliver(c, false, null);
            if ((try c.steered() or told) and c.coder != null) journal.step(c, from); // (it is seen, so it is kept, also if this is killed)
            try @import("audit_run.zig").feed(c, false);
        }
        end = .done;
        try c.startPlan();
    }

    fn tells(c: *Chat, s: Title.State) void {
        const t = c.told orelse return;
        const l = c.convo.last();
        t.f(t.ctx, s, if (l != null and l.?.role == .assistant) l.?.content else "");
    }

    /// The steps of -p are used up: one more reply without tools, so that what it found is not lost.
    fn lastTurn(c: *Chat) !void {
        const s = c.sink();
        if (c.coder == null or s.stop(s.ctx)) return;
        try c.convo.add(.{ .role = .user, .aside = true, .content = "[This run has reached its step limit: no tool runs any more. Answer now: what you found, what you did, and what is still open or not checked.]" });
        c.ending = true;
        defer c.ending = false;
        c.step_level = .off;
        c.owed = true; // (it is not asked once more)
        if (c.eng == .remote) c.eng.remote.no_calls = true;
        _ = c.reply(false) catch |e| {
            if (e != error.ReplyFailed) return e;
            _ = c.convo.pop();
        };
    }

    /// The last part of a run with a time limit: an answer, no tool and no more thinking.
    fn lastWords(c: *Chat) void {
        const k = c.coder orelse return;
        if (!k.time.closing(c.io)) return;
        k.time.last = true;
        c.step_level = .off;
        if (c.eng == .remote) c.eng.remote.no_calls = true;
    }

    /// The chat ends in the middle of the exchange, which is in the journal.
    fn leaves(c: *Chat) error{ReplyFailed} {
        c.leave.mid = true;
        return error.ReplyFailed;
    }

    /// Where the replies of the running exchange begin.
    fn begins(c: *const Chat) usize {
        return if (c.lastExchange()) |i| i + 1 else c.convo.msgs.items.len;
    }

    /// A command of the last step failed: it may think longer about the next. (A search without
    /// a hit ends with 1 too, and is none.)
    fn troubled(c: *const Chat) bool {
        const l = c.convo.msgs.items;
        var i = l.len;
        while (i > 0 and l[i - 1].role == .tool) : (i -= 1) {
            const s = l[i - 1].step orelse continue;
            if (!s.ok and std.mem.indexOf(u8, l[i - 1].content, "[exit ") != null) return true;
        }
        return false;
    }

    /// The reply holds a plan: start it, change it, or go on planning.
    fn startPlan(c: *Chat) anyerror!void {
        const k = c.coder orelse return;
        const ask_ = c.disp.panel orelse return;
        const last = c.convo.last() orelse return;
        if (!k.planning or !last.plans()) return;
        const q = [_]panel.Question{.{ .text = "Start with this plan?", .choices = &.{
            .{ .label = "Start in Auto", .note = "It works by itself." },
            .{ .label = "Start in Manual", .note = "It asks before every change and command." },
            .{ .label = "Keep planning" },
        }, .other = "Say what should be different" }};
        var box: panel.Panel = .init(c.gpa, "", &q);
        defer box.deinit();
        ask_.f(ask_.ctx, &box);
        if (box.state != .done or box.chose(0, 2)) return;
        const typed = try c.gpa.dupe(u8, box.words(0));
        defer c.gpa.free(typed);
        if (typed.len == 0) {
            k.planning = false;
            k.mode = if (box.chose(0, 1)) .manual else .auto;
        }
        const go = if (typed.len > 0) typed else "Go ahead with the plan.";
        try c.disp.said(go);
        try c.send(go);
    }

    /// False: there had to be room and there is none (it was said). The message or the step it
    /// was for goes on all the same: a fifth of the context is left.
    fn madeRoom(c: *Chat) !bool {
        c.fresh = trim.since(c, c.counted);
        if (!shorten.due(c)) return true;
        if (c.still) |s| s.drop(c.io); // another conversation takes this one's place
        shorten.run(c, "", null, false) catch |e| return if (e == error.ReplyFailed) false else e;
        return true;
    }

    fn tell(c: *Chat) void {
        if (c.told == null) return; // no box
        if (c.still) |s| s.take(c);
        var arena = std.heap.ArenaAllocator.init(c.gpa);
        defer arena.deinit();
        const s = btw.account(arena.allocator(), &c.convo) catch return;
        const copy_ = c.gpa.dupe(u8, s) catch return;
        c.account_mu.lockUncancelable(c.io);
        defer c.account_mu.unlock(c.io);
        c.gpa.free(c.account);
        c.account = copy_;
    }

    /// What the user typed meanwhile, for the next reply to see.
    fn steered(c: *Chat) !bool {
        c.tell();
        const s = c.steer orelse return false;
        const n = c.convo.msgs.items.len;
        while (s.f(s.ctx)) |l| {
            defer l.deinit(c.gpa);
            const t = try l.full(c.gpa);
            defer c.gpa.free(t);
            try c.pasted.note(c.gpa, l.pastes);
            try c.disp.said(l.shown);
            if (c.tee) |tee| try tee.user(t);
            var ar: std.heap.ArenaAllocator = .init(c.gpa);
            defer ar.deinit();
            const said = c.hook(ar.allocator(), .UserPromptSubmit, "prompt", .{ .string = t }) catch |e| {
                if (e == error.ReplyFailed and c.refill == null) c.refill = try c.gpa.dupe(u8, t); // back into the line
                return e;
            };
            const with = try std.mem.concat(ar.allocator(), u8, &.{ t, if (said.context.len > 0) convo_zig.hook_mark else "", said.context, if (c.aside_note) convo_zig.aside_note else "" });
            if (said.deny) |why| try c.fail("a hook stopped this message: {s}", .{why}) else try c.addUser(with, true);
        }
        return c.convo.msgs.items.len > n;
    }

    /// Run the calls the last reply made; their results are the next messages.
    /// False: the user broke in, or the model is stuck.
    fn runCalls(c: *Chat, rep: *const turn.Reply) !bool {
        const calls = rep.calls;
        const k = c.coder orelse return false;
        const r0 = c.eng.remote;
        k.web = k.web or r0.web;
        for (c.convo.msgs.items) |*m| k.web = k.web or std.mem.startsWith(u8, m.content, convo_zig.ran_mark);
        k.chat = .{ .convo = &c.convo, .server = .{ .port = r0.port, .key = r0.key, .via = if (r0.port == 0) r0.far() else null, .who = r0.who, .chat = c.conv_id }, .slots = r0.slots, .pasted = &c.pasted };
        var arena = std.heap.ArenaAllocator.init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const sk = c.sink();
        var pics: std.ArrayList(picture.Picture) = .empty; // read one after the other: side by side
        var go = true;
        defer k.rest = &.{};
        var team: ?[]?coder_zig.Coder.Answer = null; // the subagents' answers, once the first is called
        var webbed: usize = 0; // calls up to here ran side by side (side_web.zig)
        for (calls, 0..) |x, i| {
            if (i < webbed) continue;
            if (rep.doneFor(x.id)) |m| {
                try c.convo.add(m);
                continue;
            }
            const n_web = if (go and r0.far() != null and k.who != null and !k.time.closing(c.io)) side_web.many(calls[i..]) else 0;
            if (n_web > 1 and for (calls[i..][0..n_web]) |y| {
                if (rep.doneFor(y.id) != null) break false;
            } else true) {
                try show(sk, &pics);
                webbed = i + n_web;
                go = try c.sideBySide(k, a, calls[i..], n_web, sk);
                continue;
            }
            c.steps += 1;
            k.rest = calls[i + 1 ..];
            if (!std.mem.eql(u8, x.name, "read_file")) try show(sk, &pics);
            const shut = k.time.closing(c.io);
            const ask_ = std.mem.eql(u8, x.name, subagent.name) and (team != null or !shut); // (else `call` says that it is too late)
            if (go and team == null and ask_) team = try subagent.runAll(c, a, calls, sk);
            var r: coder_zig.Coder.Answer = if (!go) .{ .text = "Not run: the user broke in." } else if (ask_) team.?[i].? else try k.call(a, x, sk);
            if (!shut and i + 1 == calls.len and k.time.closing(c.io)) r.text = try std.mem.concat(a, u8, &.{ r.text, "\n[", try k.time.late(a, c.io), "]" });
            if (r.picture) |p| try pics.append(a, p);
            if (c.leave.unanswered.swap(false, .acq_rel)) r.text = try std.mem.concat(a, u8, &.{ r.text, "\n[Nobody could answer: the user's terminal was gone. That is not a no: ask again if it still matters.]" });
            try c.convo.lent(a, c.io, x);
            try c.convo.add(try c.resultOf(a, x.id, r));
            if (r.stop or sk.stop(sk.ctx)) go = false;
            r0.web = r0.web or k.web; // kept with the chat (saved.zig)
        }
        try show(sk, &pics);
        return go;
    }

    /// The first `n` of `calls`, web calls all, at the same time. False: as `runCalls`.
    fn sideBySide(c: *Chat, k: *coder_zig.Coder, a: std.mem.Allocator, calls: []const convo_zig.Call, n: usize, sk: turn.Sink) !bool {
        var batch: side_web.Batch = .{ .c = c, .k = k, .sink = sk, .line = .{ .io = c.io } };
        defer batch.deinit();
        c.steps += n;
        batch.run(calls, n);
        var go = true;
        for (calls[0..n], batch.jobs[0..n], 0..) |x, *j, i| {
            var r: coder_zig.Coder.Answer = if (go) try j.got else .{ .text = "Not run: the user broke in." };
            if (i + 1 == calls.len and k.time.closing(c.io)) r.text = try std.mem.concat(a, u8, &.{ r.text, "\n[", try k.time.late(a, c.io), "]" });
            try c.convo.add(try c.resultOf(a, x.id, r));
            if (r.stop or sk.stop(sk.ctx)) go = false;
        }
        c.eng.remote.web = c.eng.remote.web or k.web;
        return go;
    }

    fn show(sk: turn.Sink, pics: *std.ArrayList(picture.Picture)) !void {
        if (pics.items.len > 0) if (sk.pictures) |f| try f(sk.ctx, pics.items);
        pics.clearRetainingCapacity();
    }

    /// Reply to the conversation as it stands (it ends with a user message or tool results).
    /// True: the reply called tools, they ran, and it goes on.
    fn reply(c: *Chat, more: bool) !bool {
        if (c.eng == .remote) c.eng.remote.resumed_conv_id = c.conv_id;
        if (c.eng == .remote) c.eng.remote.keptAs(c.conv_id);
        if (c.eng == .remote) c.eng.remote.foreign = @import("web_here.zig").foreign(c);
        if (c.eng == .remote) c.eng.remote.calm = if (c.coder) |k| @import("quiet.zig").on(k, c.sink()) else false;
        if (c.eng == .remote) c.eng.remote.own = .{ .pasted = &c.pasted };
        if (c.eng == .remote) c.eng.remote.keep = &c.convo; // (what its own tools read goes in as they end)
        defer if (c.eng == .remote) {
            c.eng.remote.keep = null;
        };
        c.cut = false;
        c.unfit = false;
        // seed the status-line context meter from the last reply's usage
        c.disp.seedMeters(c.eng.last().context, c.eng.limit(), 0);
        c.disp.fresh = for (c.convo.msgs.items) |*m| {
            if (m.role == .assistant) break false;
        } else true;
        c.disp.begin();
        const level = c.convo.think;
        // (a provider's model has one level for a whole exchange, or its cache is lost)
        if (c.step_level) |l| if (c.eng != .remote or c.eng.remote.far() == null) {
            c.convo.think = l;
        };
        if (c.tee) |t| {
            t.cols = c.disp.width;
            try t.begin(c.info.model);
        }
        if (c.coder) |k| k.time.asks = true;
        const got = if (more) c.eng.local.cont(c.sink()) else if (c.eng == .remote) trim.reply(c, c.sink()) else c.eng.reply(&c.convo, c.sink());
        c.convo.think = level;
        if (c.coder) |k| k.time.asks = false;
        var r = got catch |e| {
            c.disp.end() catch {};
            c.broke = e != error.Interrupted;
            c.unfit = switch (e) {
                error.Server => c.eng == .remote and c.eng.remote.bad,
                error.ContextTooLong, error.ContextTooLargeForMemory, error.NoVision, error.InvalidImage => true,
                else => false,
            };
            switch (e) {
                error.ContextTooLong => try c.fail("The chat is longer than the context of {d} tokens. /compact shortens it, /clear starts a new one. For more room start zinc again with {s}.", .{ c.eng.limit(), if (@import("../../server/friendly_err.zig").ctx_from_ram) "more RAM (--ram N), which sets the context" else "a larger --ctx" }),
                error.Server => if (c.eng == .remote and c.eng.remote.wrong.kind != null) try c.trouble() else try c.fail("{s}", .{c.eng.remote.err_msg}),
                error.ContextTooLargeForMemory => {
                    var buf: [512]u8 = undefined;
                    try c.fail("{s}", .{@import("../../server/friendly_err.zig").kvRefusedText(c.eng.fit(), .harness, &buf)});
                },
                error.OutOfMemory => try c.fail("Not enough memory. Close other programs, or start zinc --lite. zn doctor shows what fits.", .{}),
                error.NoVision => try c.fail("this model has no vision encoder; images are refused", .{}),
                else => try c.fail("{s}", .{@errorName(e)}),
                error.InvalidImage => try c.fail("the image could not be read (PNG, JPEG or WebP only)", .{}),
                error.Interrupted => try c.note("Stopped.", .{}),
            }
            return error.ReplyFailed;
        };
        defer r.deinit(c.gpa);
        if (c.tee) |t| try t.end(r.calls, r.stats.tokens, r.stats.truncated);
        try c.disp.end();
        c.disp.counted(r.stats.tokens);
        try @import("worse.zig").tell(c, r.stats.worse);
        if (c.eng == .remote) if (c.eng.remote.far()) |x| {
            var lb: [320]u8 = undefined;
            const s = x.little(&lb);
            if (s.len > 0) try c.note("{s}", .{s});
        };
        if (c.eng == .remote) if (c.eng.remote.who) |w| {
            const s = w.trouble();
            if (s.len > 0) try c.note("{s}, so it did not search. /config, Web search, puts that right.", .{s});
        };
        const calls: []const convo_zig.Call = if (c.ending) &.{} else r.calls;
        c.counted = c.convo.msgs.items.len + @intFromBool(!more); // with this reply
        c.fresh = 0;
        if (c.eng == .remote) c.beyond = r.stats.prompt -| c.guess();
        // (a few words that came in one piece have no speed)
        c.disp.seedMeters(r.stats.context, c.eng.limit(), if (r.stats.tokens >= 24 and r.stats.decode_ns > 300 * std.time.ns_per_ms) r.stats.tokPerS() else 0);
        defer c.diag.flush(c.gpa, c.log, c.log_color);
        const asked = c.owed; // this is the answer it was asked for; what comes after thinks again
        c.owed = false;
        if (!more and calls.len == 0 and !r.stats.interrupted and !r.stats.context_full and !r.stats.truncated and std.mem.trim(u8, r.text, " \r\n").len == 0 and std.mem.trim(u8, r.reasoning, " \r\n").len == 0) {
            c.broke = true;
            try c.fail("{s} sent an empty answer.{s}", .{ if (c.info.model.len > 0) c.info.model else "The model", if (c.to == null) " /retry asks again." else "" });
            return error.ReplyFailed;
        }
        if (more) { // onto the reply it continues
            const was = c.convo.last().?;
            const t = try std.mem.concat(c.gpa, u8, &.{ was.content, r.text });
            defer c.gpa.free(t);
            const rs = try std.mem.concat(c.gpa, u8, &.{ was.reasoning, r.reasoning });
            defer c.gpa.free(rs);
            _ = c.convo.pop(); // only now: an allocation failure above keeps the old reply
            try c.convo.add(.{ .role = .assistant, .content = t, .reasoning = rs });
        } else try c.convo.add(.{ .role = .assistant, .content = r.text, .reasoning = r.reasoning, .calls = calls, .by = r.by, .proof = r.proof, .searched = r.searched, .brief = if (calls.len > 0) try convo_zig.gist(c.convo.arena.allocator(), r.text, calls) else null });
        c.kept(&r);
        if (calls.len > 0) {
            if (c.still) |s| s.take(c); // (the calls can take long)
            if (try c.runCalls(&r)) return true;
            try c.save();
            try c.note("Stopped.", .{});
            return false;
        }
        const cut_off = if (c.coder) |k| r.stats.interrupted and !k.time.last and k.time.closing(c.io) else false; // it still thought when the time for its answer came
        if (cut_off or (c.coder != null and !asked and !r.stats.interrupted and !r.stats.context_full and r.reasoning.len > 0 and std.mem.trim(u8, r.text, " \n").len == 0)) {
            _ = c.convo.pop();
            const ask = try convo_zig.answerNow(c.gpa, r.reasoning, cut_off);
            defer c.gpa.free(ask);
            try c.convo.add(.{ .role = .user, .aside = true, .content = ask });
            c.owed = true;
            return true;
        }
        try c.save();
        if (c.disp.docked) {
            var cost: [24]u8 = undefined;
            var ended: [96]u8 = undefined;
            const paid = if (c.eng == .remote) if (c.eng.remote.who) |w| w.price(&cost, w.spent() - c.spent0) else "" else "";
            try c.disp.finished(stats_line.brief(&ended, c.since(), paid, r.stats));
        } else try c.status(r.stats);
        if (r.stats.looped) try c.note("It began to repeat itself, so the answer was ended there. /retry asks again.", .{});
        if (r.stats.truncated) {
            c.cut = true;
            const more_ = if (c.to != null) "." else if (c.eng.knobs().max.* > 0) ". /retry goes on, /max auto allows longer ones." else ". /retry goes on.";
            try c.note("Cut off after {d} tokens{s}", .{ r.stats.tokens, more_ });
        }
        c.tell();
        return false;
    }

    /// Where the last exchange starts: its user message.
    pub fn lastExchange(c: *const Chat) ?usize {
        var i = c.convo.msgs.items.len;
        while (i > 0) : (i -= 1) if (c.convo.msgs.items[i - 1].role == .user and !c.convo.msgs.items[i - 1].aside) return i - 1;
        return null;
    }

    /// Where the user's last message stands, for /undo and /retry. The end of a job in the
    /// background is an exchange of its own, and what followed from it goes with the message that
    /// began the job. Null: all of the user's are in the summary.
    pub fn lastAsked(c: *const Chat) ?usize {
        var i = c.convo.msgs.items.len;
        while (i > 0) : (i -= 1) {
            const m = &c.convo.msgs.items[i - 1];
            if (m.role == .user and !m.aside and !std.mem.startsWith(u8, m.content, convo_zig.job_mark)) return i - 1;
        }
        return c.lastExchange();
    }

    pub fn status(c: *Chat, s: turn.Stats) !void {
        var buf: [256]u8 = undefined;
        var b: [24]u8 = undefined;
        const w = if (c.eng == .remote and c.eng.remote.far() != null) c.eng.remote.who else null;
        try c.note("{s}", .{if (w) |x| stats_line.far(&buf, s, x.bill(&b)) else stats_line.line(&buf, s, c.disp.width -| 1)});
    }

    /// "!git status": the user's own command, as they would type it in their shell. What it
    /// says stands in the chat for the next reply to see.
    fn own(c: *Chat, cmd: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const root = if (c.coder) |k| k.project.root else try std.process.currentPathAlloc(c.io, a);
        const s = c.sink();
        if (s.tool_start) |f| try f(s.ctx, try std.mem.concat(a, u8, &.{ "Running ", cmd }));
        const ran = shell_zig.run(a, c.io, .{ .root = root, .command = cmd, .cache = "", .outside = true, .timeout_s = 1800, .stop = s.stop, .stop_ctx = s.ctx });
        c.disp.stopLive(); // (without the box its line has a thread, which the next reply waited for without end)
        const r = ran catch |e| return c.fail("{s} did not start ({s})", .{ cmd, @errorName(e) });
        const text = std.mem.trimEnd(u8, r.text, " \r\n");
        try c.disp.printed(text);
        const end = switch (r.end) {
            .exited => if (r.code == 0) "" else try std.fmt.allocPrint(a, "exit {d}", .{r.code}),
            .timeout => "stopped after half an hour",
            .stopped => "stopped",
        };
        if (end.len > 0) try c.note("{s}", .{end});
        try c.convo.add(.{ .role = .user, .aside = true, .content = try std.mem.concat(a, u8, &.{ convo_zig.ran_mark, "$ ", cmd, "\n", text, if (end.len > 0) "\n[" else "", end, if (end.len > 0) "]" else "" }) });
        if (c.conv_id != null) try c.save(); // the chat may end before the next message
    }

    /// How hard it thinks was changed from `was`: what that costs, when it costs something. False: nothing.
    pub fn rethought(c: *Chat, was: think_level.Level) !bool {
        const costs = c.rethinks(was);
        if (costs < 0.01) return false;
        const x = c.eng.remote.far().?;
        var ar: std.heap.ArenaAllocator = .init(c.gpa);
        defer ar.deinit();
        var b: [32]u8 = undefined;
        try c.note("{s}. {s} reads this chat anew for that: about {s}.", .{ try setting.thinking(ar.allocator(), x, c.convo.think), x.model.label(), @import("who.zig").money(&b, costs) });
        return true;
    }

    /// What the change of the thinking level from `was` costs, in dollars: a provider's model may have
    /// to read all of the chat anew for it.
    fn rethinks(c: *const Chat, was: think_level.Level) f64 {
        const x = (if (c.eng == .remote) c.eng.remote.far() else null) orelse return 0;
        // (OpenAI's cache does not mind; Claude's does, where the change is no message of its own)
        const minds = x.entry.format == .messages or std.mem.startsWith(u8, x.model.id, "anthropic/");
        if (!minds or x.steady() or c.convo.first(x.by) == null) return 0;
        return if (std.mem.eql(u8, x.effort(was), x.effort(c.convo.think))) 0 else x.again(c.eng.last().context, c.eng.remote.hour);
    }

    /// A line typed at the prompt. False: quit.
    pub fn line(c: *Chat, text: []const u8) !bool {
        const t = std.mem.trim(u8, text, " \t\r\n");
        if (t.len == 0) return true;
        if (c.tee) |tee| try tee.user(t);
        const cmd = cmds.parse(text);
        const theirs = c.asSkill(t);
        if (cmd) |x| if (x != .unknown and (theirs == null or cmds.taken(c.skills.all[theirs.?].name))) return c.run(x);
        if (cmds.own(t)) |x| {
            try c.own(x);
            return true;
        }
        if (cmd) |x| if (!c.isMessage(t)) return c.run(x); // it says so
        if (c.cut and std.ascii.eqlIgnoreCase(t, "continue")) return c.run(.cont);
        const r = if (cmd != null) c.sendSkill(t) else c.send(if (std.mem.startsWith(u8, t, "//")) t[1..] else t);
        r catch |e| if (e != error.ReplyFailed) return e;
        return true;
    }

    /// "/review", or the name of a skill: a message for the model.
    pub fn isMessage(c: *const Chat, t: []const u8) bool {
        return c.asSkill(t) != null or (c.coder != null and cmds.isTask(t));
    }

    /// The skill that "/name arguments" runs.
    fn asSkill(c: *const Chat, t: []const u8) ?usize {
        if (t.len < 2 or t[0] != '/') return null;
        const i = c.skills.find(t[1 .. std.mem.indexOfAny(u8, t, " \t\n") orelse t.len]) orelse return null;
        return if (c.skills.all[i].user) i else null;
    }

    /// Send "/name arguments": the line as typed, then the skill's text. No skill: a task's
    /// message (/review), or the line as it is.
    pub fn sendSkill(c: *Chat, t: []const u8) !void {
        const i = c.asSkill(t) orelse {
            const task = if (c.coder != null) try cmds.taskOf(c.gpa, t) else null;
            defer if (task) |x| c.gpa.free(x);
            return c.send(task orelse t);
        };
        var arena = std.heap.ArenaAllocator.init(c.gpa);
        defer arena.deinit();
        const args = std.mem.trim(u8, t[1 + c.skills.all[i].name.len ..], " \t\n");
        const body = c.skills.load(arena.allocator(), i, args) catch |e| {
            try c.fail("{s}/SKILL.md cannot be read ({s})", .{ c.skills.all[i].dir, @errorName(e) });
            return error.ReplyFailed;
        };
        try c.send(try std.mem.concat(arena.allocator(), u8, &.{ t, convo_zig.skill_mark, body }));
    }

    pub fn run(c: *Chat, cmd: cmds.Cmd) !bool {
        const k = c.eng.knobs();
        switch (cmd) {
            .help => |what| {
                if (c.disp.docked) try c.disp.gap(.page);
                try cmds.writeHelp(c.log, cmds.help, c.log_color, c.disp.width);
                if (std.mem.eql(u8, what, "all")) {
                    try c.log.writeByte('\n');
                    try cmds.writeHelp(c.log, cmds.help_more, c.log_color, c.disp.width);
                }
                try c.log.flush();
            },
            .exit => return false,
            .subagents => try c.note("Subagents show under the line you type in, and there is none here.", .{}),
            .bad => |msg| try c.fail("{s}", .{msg}),
            .unknown => |name| {
                var b: [40]u8 = undefined;
                if (cmds.isTask(std.fmt.bufPrint(&b, "/{s}", .{name}) catch "")) {
                    try c.note("/{s} needs a project.", .{name});
                } else if (cmds.near(name, c.skills.menu)) |x| try c.note("No /{s}. Did you mean {s}?", .{ name, x }) else try c.note("No /{s}. / shows all commands.", .{name});
            },
            .clear => {
                const n = c.convo.msgs.items.len;
                if (n > 0) try takeback.setAside(c, .clear, n) else try takeback.empty(c);
                if (c.disp.turn != null) try c.head();
                try c.note("New chat.{s}", .{if (n > 0 or (c.disp.turn != null and if (c.back.past) |*p| p.how == .clear else false)) " /undo brings the last one back." else ""});
            },
            .system => |s| {
                if (s.len == 0) {
                    try c.note("system: {s}", .{if (c.convo.system.len > 0) c.convo.system else "(none)"});
                } else {
                    try c.setSystemText(if (std.mem.eql(u8, s, "-")) "" else s);
                    c.convo.firsts.clearRetainingCapacity(); // (the user wants it now, whatever it costs)
                    if (!c.quiet) try c.note("system prompt {s}", .{if (c.convo.system.len > 0) "set" else "dropped"});
                }
            },
            .think => |t| switch (t orelse {
                var ar: std.heap.ArenaAllocator = .init(c.gpa);
                defer ar.deinit();
                try c.note("{s}", .{try setting.thinking(ar.allocator(), if (c.eng == .remote) c.eng.remote.far() else null, c.convo.think)});
                return true;
            }) {
                .show, .hide => c.disp.show_thinking = t.? == .show,
                .level => |l| {
                    const was = c.convo.think;
                    c.convo.think = l;
                    if (!c.quiet and try c.rethought(was)) return true;
                },
            },
            .cont => {
                if (!c.cut) {
                    try c.note("Nothing was cut off.", .{});
                    return true;
                }
                // a server has the reply as text only: ask it to go on
                const r = if (c.eng == .remote) c.send("go on from exactly where you stopped") else if (c.reply(true)) |_| {} else |e| e;
                r catch |err| if (err != error.ReplyFailed) return err;
            },
            .temp => |v| {
                k.params.temperature = v;
                k.params.given |= sampler.SampleParams.given_temperature;
            },
            .top_p => |v| {
                k.params.top_p = v;
                k.params.given |= sampler.SampleParams.given_top_p;
            },
            .top_k => |v| {
                k.params.top_k = v;
                k.params.given |= sampler.SampleParams.given_top_k;
            },
            .presence => |v| {
                k.params.presence_penalty = v;
                k.params.given |= sampler.SampleParams.given_presence;
            },
            .frequency => |v| {
                k.params.frequency_penalty = v;
                k.params.given |= sampler.SampleParams.given_frequency;
            },
            .repetition => |v| {
                k.params.repetition_penalty = v;
                k.params.given |= sampler.SampleParams.given_repetition;
            },
            .seed => |v| {
                k.seed.* = v;
                if (v == null and c.eng == .local) {
                    var b: [8]u8 = undefined;
                    c.io.random(&b);
                    c.eng.local.session.prng = .init(@bitCast(b));
                }
            },
            .max => |v| if (v) |n| {
                k.max.* = n;
            } else {
                if (c.eng == .remote) if (c.eng.remote.far()) |x| {
                    var ar: std.heap.ArenaAllocator = .init(c.gpa);
                    defer ar.deinit();
                    try c.note("Now: {s}. /max N changes it.", .{try setting.longest(ar.allocator(), x, k.max.*)});
                    return true;
                };
                var mb: [24]u8 = undefined;
                try c.note("max {s} tokens for the answer (the thinking has its own budget: /think)", .{if (k.max.* == 0) "auto (131072, within the context left)" else std.fmt.bufPrint(&mb, "{d}", .{k.max.*}) catch "?"});
                return true;
            },
            .image => |path| _ = try c.attach(path),
            .save => |path| {
                const json = try c.convo.toJson(c.gpa);
                defer c.gpa.free(json);
                std.Io.Dir.cwd().writeFile(c.io, .{ .sub_path = path, .data = json }) catch |err| {
                    try c.fail("cannot write {s} ({s})", .{ path, @errorName(err) });
                    return true;
                };
                try c.note("Saved {d} messages to {s}.", .{ c.convo.msgs.items.len, path });
            },
            .load => |path| {
                const json = std.Io.Dir.cwd().readFileAlloc(c.io, path, c.gpa, .limited(256 << 20)) catch |err| {
                    try c.fail("cannot read {s} ({s})", .{ path, @errorName(err) });
                    return true;
                };
                defer c.gpa.free(json);
                c.convo.load(json) catch {
                    try c.fail("No saved chat in {s}.", .{path});
                    return true;
                };
                c.newConversation();
                if (c.coder != null) try c.setSystemText(c.system_user); // (its own is another folder's, or none)
                if (c.eng == .remote) c.eng.remote.web = true; // whose words these are, a file cannot say
                try c.note("Read {d} messages.", .{c.convo.msgs.items.len});
            },
            .stats => try c.stats(),
            .retry => {
                if (c.cut and c.failed == .none) return c.run(.cont); // cut at its length: it goes on
                c.retry() catch |e| if (e != error.ReplyFailed) return e;
            },
            .plan => |what| {
                const p = c.coder orelse {
                    try c.note("/plan needs a project.", .{});
                    return true;
                };
                if (what.len == 0) {
                    p.planning = !p.planning;
                    try c.note("{s}", .{if (p.planning) "Plan mode is on: it looks, asks and plans, and changes nothing. /plan or Shift+Tab ends it." else "Plan mode is off."});
                    return true;
                }
                p.planning = true;
                c.send(what) catch |e| if (e != error.ReplyFailed) return e;
            },
            .sudo => |arg| try @import("sudo_panel.zig").run(c, arg),
            .undo => try takeback.undo(c),
            .rewind => try takeback.rewind(c),
            .diff => |name| try @import("diff.zig").run(c, name),
            .redo => try takeback.redo(c),
            .model => |arg| try @import("models.zig").run(c, arg),
            .providers => |arg| try @import("providers.zig").run(c, arg),
            .compact => |focus| shorten.run(c, focus, null, true) catch |e| if (e != error.ReplyFailed) return e,
            .context => try @import("context.zig").run(c),
            .superverify => |arg| try @import("audit_run.zig").command(c, arg),
            .copy => try c.copy(),
            .config => try @import("prefs.zig").run(c),
            .remote => |arg| try remote_ctl.Ctl.run(c, arg),
            .history => |arg| try saved.history(c, arg),
            .instructions => {
                if (c.instructions.labels.len == 0) {
                    try c.note("No AGENTS.md or CLAUDE.md. /init writes one.", .{});
                    return true;
                }
                try c.note("Zinc follows:", .{});
                var b: [600]u8 = undefined;
                for (c.instructions.labels) |l| try c.note("  {s}{s}", .{ info.short(&b, l.path), if (l.truncated) "   too long: its end is left out" else "" });
            },
            .skills => try skills_zig.show(c),
            .memory => try @import("memory_screen.zig").run(c),
            .mcp => |arg| try mcp_zig.run(c, arg),
            .hooks => |arg| try c.showHooks(arg),
            .plugins => |arg| try c.showPlugins(arg),
            .tasks => |arg| try @import("tasks.zig").command(c, arg),
            .find => |text| try find_zig.run(c, text),
        }
        if (!c.quiet) {
            var ar: std.heap.ArenaAllocator = .init(c.gpa);
            defer ar.deinit();
            if (try setting.said(ar.allocator(), c, cmd)) |s| try c.note("{s}", .{s});
        }
        return true;
    }

    /// /image and --image: false when it was refused, and it was said why.
    pub fn attach(c: *Chat, path: []const u8) !bool {
        var arena = std.heap.ArenaAllocator.init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const why = if (!c.eng.vision()) "this model has no vision encoder; images are refused" else switch (try c.attached.file(a, path, true) orelse Attached.Added{ .no = try std.fmt.allocPrint(a, "cannot read {s}", .{path}) }) {
            .no => |why| why,
            .ok => |k| {
                try c.note("attached {s} ({s}); it goes with the next message", .{ path, k.facts });
                return true;
            },
        };
        try c.fail("{s}", .{why});
        return false;
    }

    /// The last answer, or one of its code blocks, as it was written: no margin, no wrapping.
    fn copy(c: *Chat) !void {
        const all = for (0..c.convo.msgs.items.len) |i| {
            const m = c.convo.msgs.items[c.convo.msgs.items.len - 1 - i];
            if (m.role == .assistant and std.mem.trim(u8, m.content, " \n").len > 0) break std.mem.trim(u8, m.content, " \n");
        } else return c.note("Nothing to copy yet.", .{});
        var arena = std.heap.ArenaAllocator.init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const blocks = try clip.codeBlocks(a, all);
        var what = all;
        if (blocks.len > 0) if (c.disp.panel) |p| {
            const cs = try a.alloc(panel.Choice, @min(blocks.len, panel.max_choices - 1) + 1);
            cs[0] = .{ .label = "The whole answer" };
            for (cs[1..], blocks[0 .. cs.len - 1]) |*x, b| x.* = .{ .label = try std.fmt.allocPrint(a, "{s}, {d} line{s}: {s}", .{ if (b.lang.len > 0) b.lang else "code", b.lines, if (b.lines == 1) "" else "s", b.first }) };
            const q = [_]panel.Question{.{ .text = "Copy what?", .choices = cs, .other = "", .at = if (blocks.len == 1) 1 else 0 }};
            var box: panel.Panel = .init(c.gpa, "", &q);
            box.own = true;
            defer box.deinit();
            p.f(p.ctx, &box);
            if (box.state != .done) return;
            if (box.cur[0] > 0) what = blocks[box.cur[0] - 1].text;
        };
        if (c.disp.raw) |r| {
            var w: std.Io.Writer.Allocating = .init(a);
            try clip.copy(a, c.io, &w.writer, what);
            r.f(r.ctx, w.written());
        } else try clip.copy(c.gpa, c.io, c.disp.out, what);
        try c.note("Copied {d} line{s}.", .{ std.mem.count(u8, what, "\n") + 1, if (std.mem.indexOfScalar(u8, what, '\n') == null) "" else "s" });
    }

    /// /usage: this chat, what it cost, the last answer. The speed is Zinc's own model's: how fast
    /// a provider's answer came says nothing about it.
    fn stats(c: *Chat) !void {
        const n = stats_line.count;
        var b1: [16]u8 = undefined;
        var b2: [16]u8 = undefined;
        const s = c.eng.last();
        const far = if (c.eng == .remote) c.eng.remote.far() else null;
        const msgs = c.convo.msgs.items.len;
        try c.note("this chat     {s} of {s} tokens, {d} message{s}", .{ n(&b1, s.context), stats_line.size(&b2, c.eng.limit()), msgs, if (msgs == 1) "" else "s" });
        var tb: [96]u8 = undefined;
        if (c.times.n > 0) try c.note("time          {s}", .{c.times.words(&tb)});
        if (c.eng == .remote) try info.cost(c.eng.remote, c);
        if (c.eng == .remote) try info.quota(c.eng.remote, c);
        if (s.tokens > 0) {
            const first = @as(f64, @floatFromInt(if (s.ttft_ns > 0) s.ttft_ns else s.prefill_ns)) / 1e9;
            if (far == null) {
                try c.note("last answer   {d} tokens at {d:.0} tok/s, the first after {d:.1} s", .{ s.tokens, s.tokPerS(), first });
                try c.note("              {s} tokens read for it, {s} more were known already", .{ n(&b1, s.prompt -| s.reused), n(&b2, s.reused) });
            } else try c.note("last answer   {d} tokens; {s} read for it, {s} of them from the cache", .{ s.tokens, n(&b1, s.prompt), n(&b2, s.reused) });
            if (s.drafted > 0) try c.note("              {d}% of the drafted tokens held", .{s.accepted * 100 / s.drafted});
        }
        const k = c.eng.knobs();
        var ar: std.heap.ArenaAllocator = .init(c.gpa);
        defer ar.deinit();
        try c.note("thinking      {s}", .{setting.inRow(try setting.thinking(ar.allocator(), far, c.convo.think))});
        if (k.max.* > 0) try c.note("at most       {d} tokens in an answer", .{k.max.*});
        if (far != null) return; // (the rest is about this computer)
        switch (c.eng) {
            .local => |e| try c.note("this program  {s} tokens written, {d} saved states ({d:.1} MiB)", .{ n(&b1, e.session.tokens_generated), e.marks.items.len, @as(f64, @floatFromInt(e.markBytes())) / (1 << 20) }),
            .remote => |r| try info.stats(r, c),
        }
        const p = k.params.*;
        var sb: [24]u8 = undefined;
        const seed = if (k.seed.*) |v| std.fmt.bufPrint(&sb, "{d}", .{v}) catch "?" else "random";
        try c.note("sampling      temp {d}, top_p {d}, top_k {d}, seed {s}", .{ p.temperature, p.top_p, p.top_k, seed });
        if (p.hasPenalties()) try c.note("              presence {d}, frequency {d}, repetition {d}", .{ p.presence_penalty, p.frequency_penalty, p.repetition_penalty });
    }

    pub fn model(c: *Chat) !void {
        if (c.eng == .remote) return info.model(c.eng.remote, c);
        const m = c.eng.local.session.model;
        try c.note("model {s}: {d} layers, {d} experts ({d} a token), vocab {d}", .{ c.info.model, m.cfg.numLayers(), m.cfg.num_experts, m.cfg.top_k, m.cfg.vocab_size });
        try c.note("experts {s}, trunk {s}, context {d}, images {s}, MTP {s}", .{
            c.info.experts, c.info.trunk, c.eng.limit(), if (c.eng.vision()) "on" else "off", if (c.info.mtp) "on" else "off",
        });
    }
};
