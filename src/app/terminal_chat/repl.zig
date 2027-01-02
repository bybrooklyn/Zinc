//! The chat session: messages go to the engine, slash commands change settings or the
//! conversation. No terminal handling here (chat.zig and the editor do that).
const std = @import("std");
const cmds = @import("slash_commands/commands.zig");
const text_mod = @import("screen/text.zig");
pub const Title = @import("screen/title.zig");
const convo_zig = @import("convo.zig");
pub const turn = @import("turn.zig");
const sampler = @import("../../engine/text_generation/choosing_words/sampler.zig");
pub const Remote = @import("who_answers/remote.zig").Remote;
pub const info = @import("who_answers/remote_info.zig");
const theme_zig = @import("screen/theme.zig");
const Display = @import("screen/display.zig").Display;
const stats_line = @import("screen/stats.zig");
pub const Renderer = @import("screen/render.zig").Renderer;
const Convo = convo_zig.Convo;
pub const saved = @import("saved_chats/saved.zig");
const shorten = @import("saved_chats/shorten.zig");
const takeback = @import("saved_chats/takeback.zig");
pub const btw = @import("slash_commands/btw.zig");
pub const trim = @import("saved_chats/trim.zig");
const journal = @import("saved_chats/journal.zig");
const sent_zig = @import("saved_chats/sent.zig");
const Leave = @import("saved_chats/leaving.zig").Leave;
pub const clip = @import("typing/clip.zig");
pub const panel = @import("screen/panel.zig");
const hooks_zig = @import("extensions/hooks.zig");
const side_web = @import("permissions/side_web.zig");
const subagent = @import("subagents/subagent.zig");
const coder_zig = @import("coding/coder.zig");
const shell_zig = @import("../../agent_tools/shell/shell.zig");
const skills_zig = @import("extensions/skills.zig");
const mcp_zig = @import("extensions/mcp.zig");
const find_zig = @import("slash_commands/find.zig");
pub const diag = @import("diag.zig");
const conv_store = @import("../../server/chat_history/conv_store.zig");
const Store = conv_store.Store;
const think_level = @import("../../engine/text_generation/thinking/think_level.zig");
pub const picture = @import("../../agent_tools/files/picture.zig");
const setting = @import("slash_commands/setting.zig");
const self_zig = @import("who_answers/self.zig");
const remote_ctl = @import("permissions/remote_ctl.zig");
pub const restart_zig = @import("restart.zig");
pub const Attached = @import("typing/attach.zig").Attached;
const instructions_zig = @import("chat/instructions.zig");
const keeping = @import("chat/keeping.zig");
const extensions = @import("chat/extensions.zig");
const sending = @import("chat/sending.zig");
const commands = @import("chat/commands.zig");

pub const Info = struct {
    model: []const u8 = "",
    experts: []const u8 = "none",
    trunk: []const u8 = "CPU",
    mtp: bool = false,
};

/// What the project instructions loaded (instructions.zig): one line per file when
/// /instructions lists them; empty when none was found.
pub const InstructionsInfo = struct {
    labels: []@import("extensions/instructions.zig").Loaded = &.{},
    text: []const u8 = "",
};

/// Where replies come from: this process's engine or a running server.
pub const Backend = union(enum) {
    local: *turn.Engine,
    remote: *Remote,

    pub fn reply(b: Backend, convo: *const Convo, sink: turn.Sink) !turn.Reply {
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
    /// What it takes of a file put into a message: pictures, a video as a video, sound.
    /// A provider's video and sound only in chat completions (conn.zig says so too).
    pub fn media(b: Backend) @import("typing/attach.zig").Caps {
        return switch (b) {
            .local => |e| .{ .eyes = e.hasVision() },
            .remote => |r| if (r.far()) |c| .{
                .eyes = c.model.eyes,
                .video = c.model.video and c.entry.format == .chat,
                .audio = c.model.audio and c.entry.format == .chat,
            } else .{ .eyes = r.hasVision() },
        };
    }
    pub fn fit(b: Backend) ?usize {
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
    pub fn knobs(b: Backend) Knobs {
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
pub fn stepThink(changed: bool, failed: bool) usize {
    return if (!changed) think_level.high else if (failed) think_level.high / 2 else think_level.low * 2;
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
    /// `zinc learn` only: teaching instructions, ahead of the user's own part.
    learn_text: []const u8 = "",
    /// the pictures of the messages to come
    attached: Attached,
    /// worse.zig's
    told_worse: @import("../../server/api/status/fallbacks.zig").Set = .{},
    /// notes, errors and the status line (stderr for one-shot replies)
    log: *std.Io.Writer,
    log_color: bool,
    first: []const u8 = "", // sent as soon as the chat stands
    then: []const u8 = "", // and this one after it
    first_ours: bool = false, // first is Zinc's own opening (learn), not typed
    then_ours: bool = false, // then likewise, behind a first that is ours
    next_ours: bool = false, // the message being sent is ours: consumed by send
    asks: bool = false, // and before that: whether Zinc's server is to be started (other_pc.zig)
    own_start: @import("who_answers/begin.zig").How = .no, // or how it comes up behind the chat
    own_always: bool = false, // the user said: each time, and it goes on when the chat ends
    refill: ?[]u8 = null, // a message for the line again, to be changed (takeback.zig)
    before: []const u8 = "", // what there was to say before that: a line each
    aloud: ?*std.Io.Writer = null, // while the rest waits for `before`: for what the user has to see now
    hooks: hooks_zig.Hooks = .{},
    agents: @import("extensions/claude_agents.zig").Agents = .{}, // Claude Code's kinds of subagent
    claude_waits: @import("extensions/claude_project.zig").Found = .{}, // the project's, not allowed
    claude_notes: []const u8 = "", // Claude Code's for this project, where nobody has said yes to them
    hook_log: [600]u8 = undefined,
    hook_start: []const u8 = "", // what SessionStart added, for the first message
    nags: usize = 0, // how often a Stop hook kept this exchange going
    /// /superverify
    audit: @import("permissions/audit_run.zig").State = .{},
    /// no "ok" after settings (applying command-line flags)
    quiet: bool = false,
    own_screen: bool = true, // the conversation on a screen that is gone when it ends (screen.zig)
    /// a word on the desktop after a long turn, and when a question waits (notify.zig)
    notify: bool = false,
    opens_in: @import("typing/opens.zig").Choice = .auto, // a file that is clicked
    awake: @import("who_answers/awake.zig").Awake = .{}, // the computer does not go to sleep in a turn
    /// The conversation store (saved.zig); null: nothing is saved.
    store: ?*Store = null,
    conv_id: ?[]u8 = null,
    opened: ?@import("../../server/chat_history/conv_store.zig").Conv = null, // the stored one that was just read, for replay.zig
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
    journal_said: bool = false, // a journal that cannot be written was said this exchange
    unsaved_said: bool = false, // a store that cannot be written was said this episode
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
    memory: @import("memory/memory.zig").Memory = .{}, // what it remembers of earlier chats
    mates: @import("subagents/mates.zig").Mates = .{}, // subagents that are over and can go on
    teams: std.ArrayList(*subagent.Team) = .empty, // subagents still at work, reports owed
    crew_gate: subagent.Shared = .{}, // their calls and the chat's own take turns under it
    /// Where replies go instead of the display (-p's JSON and time limit); null: the display.
    to: ?turn.Sink = null,
    tee: ?*@import("events.zig").Tee = null, // `to` writes events down: it hears where a reply begins and ends, and the user's lines and notes
    /// /remote's box-side control (remote_ctl.zig); null: no interactive input box here.
    ctl: ?*remote_ctl.Ctl = null,
    /// `zn host`'s child (loop.zig `hosted`): no terminal; the remote server runs on
    /// loopback with an ephemeral secret for the host process, and lines/answers come
    /// through the web page only.
    host_child: bool = false,
    /// A line comes from a person at this terminal (loop.zig `interactive`/`cooked`):
    /// only then may /yolo turn on. False for -p, `zn host` and every other way a line arrives.
    typed: bool = false,
    remote_want: RemoteMode = .ask, // chat.remote, until /config or the first-start question settles it
    home: []const u8 = "", // the data home (chat.zig sets it): settings and remote-auth.json live under it
    /// Hears where a turn begins, and how it ends, with its answer (loop.zig: the window's title, a
    /// word on the desktop). Null: there is no box.
    told: ?struct { ctx: *anyopaque, f: *const fn (*anyopaque, Title.State, []const u8) void } = null,
    /// what was said and done so far, for a side question from the box's thread
    account: []u8 = "",
    account_mu: std.Io.Mutex = .init,
    still: ?*@import("slash_commands/beside.zig").Still = null, // what commands read while this works
    notes_to: ?*std.ArrayList(u8) = null, // a screen that stands says them itself (models.zig)
    /// A message the user finished while the exchange ran (loop.zig), owned by the caller.
    steer: ?struct { ctx: *anyopaque, f: *const fn (*anyopaque) ?@import("typing/editor.zig").Line } = null,
    /// A command that only shows or sets, finished while the exchange ran, for its next step
    /// (loop.zig; beside.zig `when`): the line as typed, owned by the caller.
    now_cmd: ?struct { ctx: *anyopaque, f: *const fn (*anyopaque) ?[]u8 } = null,
    /// Text typed or queued stands in the box (loop.zig): /restart asks before it takes
    /// the chat away, so nothing unsent is lost.
    held: ?struct { ctx: *anyopaque, f: *const fn (*anyopaque) bool } = null,
    /// /restart's hand-over (restart.zig, loop.zig): take what is typed, queued and
    /// on screen; freeze the box's thread for the last take, before the exec.
    restart_snap: ?struct { ctx: *anyopaque, f: *const fn (*anyopaque, std.mem.Allocator, *restart_zig.Snap) anyerror!bool } = null,
    restart_freeze: ?struct { ctx: *anyopaque, f: *const fn (*anyopaque, bool) void } = null,
    /// A turn is running (sending.zig `work`): a restart then carries its reply on.
    working: std.atomic.Value(bool) = .init(false),
    /// /restart was pressed while a turn ran (composer/sending.zig): its stream was
    /// stopped at once, and the reply goes on after the exec (restart.zig `resume_work`).
    restart_pending: std.atomic.Value(bool) = .init(false),
    /// This program was exec'd over a chat that stands (restart.zig): no banner,
    /// no replay - the screen is already what it was.
    seamless: bool = false,
    go_on_at_start: bool = false, // an interrupted reply carries on by itself (loop.zig)
    /// The executable as this chat began (restart.zig), and whether its replacement was said.
    exe_stamp: ?restart_zig.Stamp = null,
    exe_told: bool = false,
    in_now: bool = false, // applyNow runs: one it starts must not call it again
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

    /// The shared gate while subagents run (subagent.zig `lockCrew`).
    pub fn lockCrew(c: *Chat) bool {
        return subagent.lockCrew(c);
    }

    pub fn unlockCrew(c: *Chat, held: bool) void {
        subagent.unlockCrew(c, held);
    }

    pub const bare_rules = "This chat has no tools: you cannot run commands, read or write files, or look anything up. Never write that you are about to run or check something, and never write a command as if it ran. Answer from what you know and what the user gives you; when something has to be run or read, ask the user to do it and show you.";

    pub fn init(gpa: std.mem.Allocator, io: std.Io, eng: Backend, out: *std.Io.Writer, color: bool) Chat {
        return .{ .gpa = gpa, .io = io, .eng = eng, .attached = .{ .gpa = gpa, .io = io }, .convo = .init(gpa), .disp = .{ .out = out, .io = io, .color = color, .gpa = gpa, .crew = .{ .gpa = gpa } }, .log = out, .log_color = color };
    }

    pub fn dropOpened(c: *Chat) void {
        if (c.opened) |*x| x.deinit();
        c.opened = null;
    }

    pub fn deinit(c: *Chat) void {
        subagent.finishAll(c);
        c.teams.deinit(c.gpa);
        if (c.exe_stamp) |s| if (s.path.len > 0) c.gpa.free(s.path);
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

    /// Run the calls the last reply made; their results are the next messages.
    /// False: the user broke in, or the model is stuck.
    pub fn runCalls(c: *Chat, rep: *const turn.Reply) !bool {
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
        var team: ?*subagent.Team = null; // this reply's subagents, once the first task is called
        var jobi: usize = 0; // the next of them
        var gate = subagent.Gate.init(c, sk); // the chat's own calls, while they run
        var webbed: usize = 0; // calls up to here ran side by side (side_web.zig)
        for (calls, 0..) |x, i| {
            if (i < webbed) continue;
            if (rep.doneFor(x.id)) |m| {
                const held = c.lockCrew();
                c.convo.add(m) catch |e| {
                    c.unlockCrew(held);
                    return e;
                };
                c.unlockCrew(held);
                continue;
            }
            const n_web = if (go and c.teams.items.len == 0 and r0.far() != null and k.who != null and !k.time.closing(c.io)) side_web.many(calls[i..]) else 0;
            if (n_web > 1 and for (calls[i..][0..n_web]) |y| {
                if (rep.doneFor(y.id) != null) break false;
            } else true) {
                try show(sk, &pics);
                webbed = i + n_web;
                go = try c.sideBySide(k, a, calls[i..], n_web, sk);
                continue;
            }
            c.steps += 1;
            if (c.teams.items.len == 0) k.rest = calls[i + 1 ..]; // (else under the gate, below)
            if (!std.mem.eql(u8, x.name, "read_file")) try show(sk, &pics);
            const shut = k.time.closing(c.io);
            const is_task = std.mem.eql(u8, x.name, subagent.name);
            var r: coder_zig.Coder.Answer = undefined;
            if (is_task and (team != null or (go and !shut))) { // (else `call` says that it is too late)
                if (team == null) {
                    team = try subagent.startTeam(c, calls, sk);
                    team.?.waitFirst(); // the first report comes before the model thinks again
                }
                if (!go) {
                    r = .{ .text = "Not run: the user broke in." };
                } else {
                    r = try team.?.answer(a, jobi, sk);
                    // news of background jobs rides on the last report still owed, in `take`
                    if (team.?.allReported()) {
                        const more = try k.news(a);
                        if (more.len > 0) r.text = try std.mem.concat(a, u8, &.{ r.text, "\n", more });
                    }
                }
                jobi += 1;
            } else if (!go) {
                r = .{ .text = "Not run: the user broke in." };
            } else if (c.teams.items.len > 0) {
                gate.lock();
                k.rest = calls[i + 1 ..];
                r = k.call(a, x, gate.sink()) catch |e| {
                    gate.release();
                    return e;
                };
                gate.release();
            } else {
                r = try k.call(a, x, sk);
            }
            if (!shut and i + 1 == calls.len and k.time.closing(c.io)) r.text = try std.mem.concat(a, u8, &.{ r.text, "\n[", try k.time.late(a, c.io), "]" });
            if (r.picture) |p| try pics.append(a, p);
            try pics.appendSlice(a, r.pics);
            if (c.leave.unanswered.swap(false, .acq_rel)) r.text = try std.mem.concat(a, u8, &.{ r.text, "\n[Nobody could answer: the user's terminal was gone. That is not a no: ask again if it still matters.]" });
            {
                const held = c.lockCrew(); // a subagent starting reads the chat (behind) under it
                defer c.unlockCrew(held);
                try c.convo.lent(a, c.io, x);
                try c.convo.add(try c.resultOf(a, x.id, r));
            }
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

    /// How hard it thinks was changed from `was`: what that costs, when it costs something. False: nothing.
    pub fn rethought(c: *Chat, was: think_level.Level) !bool {
        const costs = c.rethinks(was);
        if (costs < 0.01) return false;
        const x = c.eng.remote.far().?;
        var ar: std.heap.ArenaAllocator = .init(c.gpa);
        defer ar.deinit();
        var b: [32]u8 = undefined;
        try c.note("{s}. {s} reads this chat anew for that: about {s}.", .{ try setting.thinking(ar.allocator(), x, c.convo.think), x.model.label(), @import("who_answers/who.zig").money(&b, costs) });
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

    /// /yolo, typed at the terminal: for this chat nothing asks and no check runs, until
    /// /yolo again, Shift+Tab, /plan or /config's mode ends it. Nothing is saved: the flag
    /// lives on the Coder alone, forget() (a new or resumed chat) drops it, and no other
    /// way a line arrives here (typed is false) may turn it on.
    pub fn yolo(c: *Chat, arg: []const u8) !void {
        const p = c.coder orelse return c.note("/yolo needs Zinc's tools, and they are off in this chat.", .{});
        if (!c.typed) return c.note("/yolo can only be turned on by typing it at this terminal.", .{});
        const word = std.mem.trim(u8, arg, " \t");
        const on = if (word.len == 0) !p.yolo else if (std.mem.eql(u8, word, "on")) true else if (std.mem.eql(u8, word, "off")) false else {
            try c.note("/yolo, /yolo on or /yolo off", .{});
            return;
        };
        if (on == p.yolo) return c.note("{s}", .{if (on) "YOLO is on already." else "YOLO is off."});
        p.yolo = on;
        if (on) {
            p.planning = false; // (plan changes nothing; /yolo the opposite)
            try c.note("YOLO is on for this chat: nothing will ask before a command, a change or a connection and the auto check is skipped, but sudo still asks for your password and a hook that says no still stops the call, until you type /yolo again or change mode.", .{});
        } else {
            try c.note("YOLO is off.", .{});
        }
    }

    /// A command that only shows or sets, beside.when `now`, typed while a turn runs: on its
    /// own thread, against this chat, the moment Enter is pressed. Only fields the turn thread
    /// reads at its next request or tool question are touched (the sampling knobs, the thinking
    /// level and its showing, the coder's yolo and planning flags, /remote's box-side control);
    /// the running request has its copies already, and a long tool call is not stopped or held.
    /// /seed is the one exception to run(): reseeding Zinc's own session here would move the
    /// sampler under the running reply, so only the seed is stored; the next reply reseeds from
    /// it as it always does (turn.zig Engine.run).
    pub fn runNow(c: *Chat, cmd: cmds.Cmd) !void {
        if (cmd == .seed) {
            c.eng.knobs().seed.* = cmd.seed;
            if (!c.quiet) {
                var ar: std.heap.ArenaAllocator = .init(c.gpa);
                defer ar.deinit();
                if (try setting.said(ar.allocator(), c, cmd)) |s| try c.note("{s}", .{s});
            }
            return;
        }
        _ = try c.run(cmd);
    }

    pub fn run(c: *Chat, cmd: cmds.Cmd) anyerror!bool { // (named: applyNow calls it from inside a reply)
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
                    try c.fail("cannot write {s} ({s}). Check the file's folder exists and can be written, then send the message again.", .{ path, @errorName(err) });
                    return true;
                };
                try c.note("Saved {d} messages to {s}.", .{ c.convo.msgs.items.len, path });
            },
            .load => |path| {
                const json = std.Io.Dir.cwd().readFileAlloc(c.io, path, c.gpa, .limited(256 << 20)) catch |err| {
                    try c.fail("cannot read {s} ({s}). Check the file is still there and can be read, then /load it again.", .{ path, @errorName(err) });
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
                p.yolo = false; // changing mode the usual way ends /yolo
                if (what.len == 0) {
                    p.planning = !p.planning;
                    try c.note("{s}", .{if (p.planning) "Plan mode is on: it looks, asks and plans, and changes nothing. /plan or Shift+Tab ends it." else "Plan mode is off."});
                    return true;
                }
                p.planning = true;
                c.send(what) catch |e| if (e != error.ReplyFailed) return e;
            },
            .sudo => |arg| try @import("permissions/sudo_panel.zig").run(c, arg),
            .yolo => |arg| try c.yolo(arg),
            .undo => try takeback.undo(c),
            .rewind => try takeback.rewind(c),
            .diff => |name| try @import("slash_commands/diff.zig").run(c, name),
            .redo => try takeback.redo(c),
            .model => |arg| try @import("who_answers/models.zig").run(c, arg),
            .providers => |arg| try @import("who_answers/providers.zig").run(c, arg),
            .compact => |focus| shorten.run(c, focus, null, true) catch |e| if (e != error.ReplyFailed) return e,
            .context => try @import("slash_commands/context.zig").run(c),
            .superverify => |arg| try @import("permissions/audit_run.zig").command(c, arg),
            .recon => |arg| try @import("slash_commands/recon.zig").run(c, arg),
            .feedback => |arg| try @import("slash_commands/feedback.zig").run(c, arg),
            .copy => try c.copy(),
            .config => try @import("slash_commands/prefs.zig").run(c),
            .remote => |arg| try remote_ctl.Ctl.run(c, arg),
            .restart => return restart_zig.run(c),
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
            .memory => try @import("memory/memory_screen.zig").run(c),
            .mcp => |arg| try mcp_zig.run(c, arg),
            .hooks => |arg| try c.showHooks(arg),
            .plugins => |arg| try c.showPlugins(arg),
            .tasks => |arg| try @import("slash_commands/tasks.zig").command(c, arg),
            .find => |text| try find_zig.run(c, text),
        }
        if (!c.quiet) {
            var ar: std.heap.ArenaAllocator = .init(c.gpa);
            defer ar.deinit();
            if (try setting.said(ar.allocator(), c, cmd)) |s| try c.note("{s}", .{s});
        }
        return true;
    }

    // What the model is told before the chat: the project, the tools, the user's instructions (chat/instructions.zig)
    pub const useProject = instructions_zig.useProject;
    pub const changed = instructions_zig.changed;
    pub const setTools = instructions_zig.setTools;
    pub const remember = instructions_zig.remember;
    pub const setSystemText = instructions_zig.setSystemText;
    pub const systemFor = instructions_zig.systemFor;

    // A chat's place on disk: saved, begun anew, kept (chat/keeping.zig)
    pub const newConversation = keeping.newConversation;
    pub const storeAnew = keeping.storeAnew;
    pub const reset = keeping.reset;
    pub const unsaved = keeping.unsaved;
    pub const save = keeping.save;
    pub const persist = keeping.persist;
    pub const note = keeping.note;
    pub const trouble = keeping.trouble;

    // The user's hooks and plugins, as the chat shows them (chat/extensions.zig)
    pub const hookLog = extensions.hookLog;
    pub const hook = extensions.hook;
    const startSink = extensions.startSink;
    pub const showPlugins = extensions.showPlugins;
    pub const offerPlugins = extensions.offerPlugins;
    pub const showHooks = extensions.showHooks;
    pub const offerHooks = extensions.offerHooks;
    pub const showHookScripts = extensions.showHookScripts;

    // A message on its way, and the reply to it (chat/sending.zig)
    pub const filesNow = sending.filesNow;
    pub const fail = sending.fail;
    pub const banner = sending.banner;
    pub const head = sending.head;
    pub const addUser = sending.addUser;
    pub const resultOf = sending.resultOf;
    const imageOf = sending.imageOf;
    pub const heldBack = sending.heldBack;
    pub const send = sending.send;
    pub const work = sending.work;
    const retry = sending.retry;
    pub const weigh = sending.weigh;
    pub const guess = sending.guess;
    pub const began = sending.began;
    pub const kept = sending.kept;
    pub const since = sending.since;
    pub const generate = sending.generate;
    pub const tells = sending.tells;
    pub const lastTurn = sending.lastTurn;
    pub const lastWords = sending.lastWords;
    pub const leaves = sending.leaves;
    pub const begins = sending.begins;
    pub const troubled = sending.troubled;
    pub const startPlan = sending.startPlan;
    pub const madeRoom = sending.madeRoom;
    pub const tell = sending.tell;
    pub const applyNow = sending.applyNow;
    pub const steered = sending.steered;
    pub const reply = sending.reply;
    pub const lastExchange = sending.lastExchange;
    pub const lastAsked = sending.lastAsked;
    pub const status = sending.status;
    pub const own = sending.own;

    // The commands that change or tell something (chat/commands.zig)
    pub const line = commands.line;
    pub const lineOurs = commands.lineOurs;
    pub const isMessage = commands.isMessage;
    pub const asSkill = commands.asSkill;
    pub const sendSkill = commands.sendSkill;
    pub const attach = commands.attach;
    pub const copy = commands.copy;
    pub const stats = commands.stats;
    pub const model = commands.model;
};
