//! The project's own tools in `zn chat` (docs/29): the server hands a call back, the terminal
//! runs it here, in the folder the chat was started in, and answers with the result.
//! Manual shows each change and asks. Auto goes ahead with files and in the sandbox; what a
//! command may do outside is for rules.zig, then judge.zig, then the user.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
pub const Project = @import("../../../agent_tools/files/project.zig").Project;
const Mode = settings.Mode;
pub const Result = @import("../../../agent_tools/tool.zig").Result;
pub const tool = @import("../../../agent_tools/tool.zig");
const shell_zig = @import("../../../agent_tools/shell/shell.zig");
const outcome = @import("../../../agent_tools/shell/outcome.zig");
const untail = @import("../../../agent_tools/shell/untail.zig");
const Jobs = @import("../../../agent_tools/shell/jobs.zig").Jobs;
pub const Job = @import("../../../agent_tools/shell/jobs.zig").Job;
const Picture = @import("../../../agent_tools/files/picture.zig").Picture;
pub const Call = @import("../convo.zig").Call;
pub const Sink = @import("../turn.zig").Sink;
const ask_zig = @import("../permissions/ask.zig");
const show_core = @import("../../../agent_tools/show/show.zig");
const showing = @import("coder/showing.zig");
const github = @import("../permissions/github.zig");
pub const Skills = @import("../extensions/skills.zig").Skills;
pub const once = @import("../turn.zig").once;
const ground_zig = @import("../permissions/ground.zig");
const dots_zig = @import("../permissions/dots.zig");
const agent_dirs = @import("../../../agent_tools/permissions/agent_dirs.zig");
const new_dirs = @import("../permissions/new_dirs.zig");
const sudo_zig = @import("../permissions/sudo.zig");
pub const quiet = @import("../permissions/quiet.zig");
const scratch = @import("../permissions/scratch.zig");
const rules = @import("../permissions/rules.zig");
const npm = @import("../permissions/rules_npm.zig");
pub const hot = @import("../permissions/hot.zig");
const NpmBox = @import("../permissions/npm_box.zig").Box;
const Held = @import("../../../agent_tools/files/held.zig").Held;
const hooks_zig = @import("../extensions/hooks.zig");
const plugins_zig = @import("../extensions/plugins.zig");
const places = @import("../permissions/places.zig");
const check = @import("check.zig");
const servers = @import("servers.zig");
const exit_line = @import("../screen/exit_line.zig");
const settings = @import("../../../agent_tools/permissions/settings.zig");
const judge = @import("../permissions/judge.zig");
const pr_wish = @import("../permissions/pr_wish.zig");
const plainly = @import("../permissions/plainly.zig");
const allowed = @import("../permissions/allowed.zig");
const Convo = @import("../convo.zig").Convo;
const undo_watch = @import("../../../agent_tools/undo/undo_watch.zig");
const Behind = @import("behind.zig").Behind;
pub const apart = @import("../subagents/apart.zig");
pub const Stay = @import("../../../agent_tools/undo/undo.zig").Stay;
const takeback = @import("../saved_chats/takeback.zig");
const edits_zig = @import("../../../agent_tools/files/edits.zig");
const js = @import("../../../server/api/formats/json_fast.zig");
pub const Allocator = std.mem.Allocator;

/// Sent with every request, byte for byte the same: the prompt's start stays cached.
/// `run`: where the sandbox works (shell.zig); `user`: somebody is there to ask (ask.zig);
/// `skill`: there are skills to load; `far`: a provider's model reads them; `symbol`: the user has a
/// language server for this project (servers.zig).
pub fn toolsJson(with: packed struct { run: bool = false, user: bool = false, skill: bool = false, far: bool = false, symbol: bool = false, screen: bool = false, whole: bool = false }) []const u8 {
    const all = comptime blk: {
        @setEvalBranchQuota(160_000);
        var out: [128][]const u8 = undefined;
        for (&out, 0..) |*o, i| {
            const w: @TypeOf(with) = @bitCast(@as(u7, i));
            o.* = files_json ++ "," ++ search_json ++ "," ++ (if (w.far) @import("../subagents/subagent.zig").json_far else @import("../subagents/subagent.zig").json) ++ (if (w.run) "," ++ (if (w.whole) whole_json else if (w.screen and !win) run_screen_json else run_json) ++ "," ++ background_json else "") ++ (if (w.skill) "," ++ skill_json else "") ++ (if (w.symbol) "," ++ servers.json else "") ++ (if (w.user) "," ++ ask_zig.json else "") ++ "," ++ show_core.json ++ "]";
        }
        break :blk out;
    };
    return all[@as(u7, @bitCast(with))];
}

pub const mac = @import("builtin").os.tag == .macos;
pub const win = @import("builtin").os.tag == .windows;
pub const broken_in: Result = .{ .ok = false, .text = "Not run: the user broke in.", .summary = "Not run" };
/// Said at the start of every chat and run that has it.
pub const whole_text = "--whole-machine: commands run as you on all of this computer, nobody is asked, and /undo does not bring back what they change.";
pub const nobody = "Nobody is here to allow this. Do without it, and say what the user has to run.";

/// Names a plugin's tool cannot have.
pub const taken = [_][]const u8{ "read_file", "edit_file", "write_file", "search", "task", "run_command", "background", "skill", "ask_user", "show", "web_search", "fetch_url", "tool_search", "advice", "memory", "symbol" };

const skill_json =
    \\{"type":"function","function":{"name":"skill","description":"Load a skill: its instructions, and leave to read its folder.","parameters":{"type":"object","properties":{"name":{"type":"string"}},"required":["name"]}}}
;

const run_json = if (win) win_json else
    \\{"type":"function","function":{"name":"run_command","description":"Run a bash command in the project's folder: build, test, git, installs, downloads, anything search cannot do. You get all it prints: put no tail, head or grep behind a test or a build. Over 32 KB you get the start and the end, and where all of it is saved. After two minutes it goes on in the background, and you go on too. The web works, and a folder elsewhere can be read when the command names it. Processes left behind end with the command.","parameters":{"type":"object","properties":{"command":{"type":"string"},"outside":{"type":"boolean","description":"true: run it as the user, with their logins, their home and this computer's services: git push, gh, changing another folder, a local database, a program with a window"},"background":{"type":"boolean","description":"true: do not wait for it (a long build, a server). You are told when it ends"}},"required":["command"]}}}
;

/// --whole-machine
const whole_json =
    \\{"type":"function","function":{"name":"run_command","description":"Run a bash command on this machine, as the user you are here: build, test, install, change settings, start services, in any folder. It begins in the folder of the task each time. You get all it prints: put no tail, head or grep behind a test or a build. Over 32 KB you get the start and the end, and where all of it is saved. After two minutes it goes on in the background, and you go on too. A server that has to run on after you finish is started with: nohup CMD > /tmp/x.log 2>&1 &","parameters":{"type":"object","properties":{"command":{"type":"string"},"timeout":{"type":"integer","description":"seconds to wait for it, 120 if not given"},"background":{"type":"boolean","description":"true: do not wait for it (a long build). You are told when it ends, and it ends with you"}},"required":["command"]}}}
;

const win_json =
    \\{"type":"function","function":{"name":"run_command","description":"Run a PowerShell command in the project's folder: build, test, git, anything search cannot do. You get all it prints: cut nothing off a test or a build. Over 32 KB you get the start and the end, and where all of it is saved. After two minutes it goes on in the background, and you go on too. No network, and nothing of the user's outside the project. Processes left behind end with the command.","parameters":{"type":"object","properties":{"command":{"type":"string"},"outside":{"type":"boolean","description":"true: run it as the user, with their logins and network: git push, gh, installs, downloads, changing another folder"},"background":{"type":"boolean","description":"true: do not wait for it (a long build, a server). You are told when it ends"}},"required":["command"]}}}
;

/// ZINC_SCREEN: two more of run_command's parameters.
const run_screen_json = run_json[0 .. run_json.len - run_end.len] ++
    \\,"screen":{"type":"string","description":"80x24: run it on a terminal of that size and get back the screen as text (rows left out are blank), then end it. Add colors to have them named"},"keys":{"type":"string","description":"with screen, in order: pauses (500ms), enter esc tab up down left right space ctrl-c, or text to type; | shows the screen there. Without keys it is read after 1s"}
++ run_end;
const run_end = "},\"required\":[\"command\"]}}}";

const background_json =
    \\{"type":"function","function":{"name":"background","description":"Wait for a command that runs in the background, or stop it. Only when there is nothing else to do: you are told when it ends.","parameters":{"type":"object","properties":{"job":{"type":"integer"},"do":{"type":"string","enum":["wait","stop"]},"timeout":{"type":"integer","description":"seconds to wait, 600 if not given"}},"required":["job"]}}}
;

const search_json =
    \\{"type":"function","function":{"name":"search","description":"Find text in the project's files by regex, with file and line, or with only glob list files by name. Ignored and binary files are skipped, hidden and build folders too unless path names one. Use it instead of grep, find and ls.","parameters":{"type":"object","properties":{"pattern":{"type":"string"},"path":{"type":"string","description":"folder or file"},"glob":{"type":"string","description":"*.zig"},"around":{"type":"integer","description":"lines to show before and after each hit, 0 if not given"}}}}}
;

const files_json =
    \\[{"type":"function","function":{"name":"read_file","description":"Read files, look at a picture (PNG, JPEG, WebP), or list a folder. Several files go into paths, in one call. Lines go behind the name: src/a.zig:40-240. A long file shows its start and says how to go on.","parameters":{"type":"object","properties":{"path":{"type":"string"},"paths":{"type":"array","items":{"type":"string"},"description":"[\"src/a.zig\", \"src/b.zig:40-240\"]"}}}}},
    \\{"type":"function","function":{"name":"edit_file","description":"Replace text in a file. old must stand in the file once, copied exactly with its indentation: keep it short. For a long block give its first lines as old and its last lines as until: all between goes too. Several changes to one file: edits, a list of {old, new, until}, all or none.","parameters":{"type":"object","properties":{"path":{"type":"string"},"old":{"type":"string"},"new":{"type":"string"},"until":{"type":"string","description":"the block's last lines, once after old"},"edits":{"type":"array","items":{"type":"object","properties":{"old":{"type":"string"},"new":{"type":"string"},"until":{"type":"string"}},"required":["old","new"]}}},"required":["path"]}}},
    \\{"type":"function","function":{"name":"write_file","description":"Create a file, or replace all of one you have read. Your own scripts: /tmp/name. To change a file use edit_file.","parameters":{"type":"object","properties":{"path":{"type":"string"},"content":{"type":"string"}},"required":["path","content"]}}}
;

/// The server's tools that stay beside these (its own files and code tools work elsewhere).
pub const keep = "[\"web_search\",\"fetch_url\",\"tool_search\",\"mcp__*\"]";

pub const opening = @import("../prompt.zig").opening; // (what the model is told besides is there)
const turns = @import("coder/turns.zig");
const running_zig = @import("coder/running.zig");
const reading = @import("coder/reading.zig");
const commands_zig = @import("coder/commands.zig");
const questions_zig = @import("coder/questions.zig");

pub const Coder = struct {
    project: *Project, // the one that the running call works in (ground.zig)
    cache: ?[]const u8 = null, // the sandbox's HOME (shell.zig); null: no run_command
    tmp: ?[]const u8 = null, // its /tmp, for this chat
    no_run: []const u8 = "", // why there are no commands: said once at the start
    user: bool = false, // somebody sits at the box, to be asked
    time: @import("../time_left.zig").Time = .{}, // -p's limit
    mode: Mode = .manual,
    only: ?[]const []const u8 = null, // -p --allowed-tools (only.zig); null: all
    planning: bool = false, // plan mode: it looks, and changes nothing
    yolo: bool = false, // /yolo typed at the terminal: nothing asks in this chat; never saved, over with /clear and /resume
    wish: pr_wish.Wish = .{}, // the user asked for a pull request
    always: bool = false, // "always" for a change to a file: no more of those questions in this chat
    whole: bool = false, // --whole-machine: every command runs as the user, anywhere, and nobody is asked
    own_dirs: []const []const u8 = &.{}, // Zinc's own folders for scratch files (`tmp`, `cache`), links followed
    allow_file: []const u8 = "", // where "always" for a command is kept (allowed.zig); "": nowhere
    home: []const u8 = "", // the user's, links followed
    since: i96 = 0, // when this chat began, on the real clock
    chat: ?struct { convo: *const Convo, server: judge.Server, slots: usize, pasted: *const @import("../convo.zig").Pasted } = null, // for the judge
    hooks: ?*hooks_zig.Hooks = null, // the user's Claude Code hooks
    web: bool = false, // web or MCP text, or what the user's own command printed, is in this chat
    private: bool = false, // and a file of the user's from outside the project
    last: u64 = 0, // the last call, and how often it came in a row
    again: usize = 0,
    ahead: bool = false, // undo has looked through the project once
    waited: i96 = 0, // for the user's answer, in this call
    skills: *Skills = &no_skills,
    folders: new_dirs.New = .{}, // agents' folders that commands brought
    plugins: plugins_zig.Plugins = .{},
    jobs: ?*Jobs = null, // commands that may outlive their call; null: each is waited for
    waits_s: usize = 120, // for a command, whatever the model asks: it took 300 to 1,800 s for the slow version of a program
    plan_note: []const u8 = @import("../convo.zig").plan_on, // what stands under a message in plan mode
    held: ?Held = null, // the project's folder, held open: nothing goes on once its path leads elsewhere
    fenced: bool = false, // nothing of the user's outside the project may be read (mcp_server over the network)
    who: ?*@import("../who_answers/who.zig").Who = null, // other models, and what they need here
    rest: []const Call = &.{}, // the calls of this reply after the one that runs
    checks: check.State = .{},
    servers: servers.Pool = .{},
    lsp: bool = false, // /config lets them look
    symbol: ?bool = null, // whether their tool is offered: that does not change in a chat, the prompt begins with it
    behind: Behind = .{}, // what commands in the background do to files, for /undo
    peek: shell_zig.Peek = .{}, // what the command that runs prints (display.zig)
    own: bool = false, // Zinc's own model answers, a small one
    looks: u32 = 0, // calls for this message that changed nothing (`enough`)
    helper: bool = false, // a subagent's call runs: what the chat was promised is not for it
    pages: ?*@import("pages.zig").Pages = null, // and the web pages that this one opens
    outlines: @import("../../../agent_tools/code_lookup/outline.zig").Given = .{ .least = 0 },
    sink: ?Sink = null, // of the running call
    sudo: sudo_zig.Sudo = .{}, // root for its commands, while the user lets it
    root: ?*sudo_zig.Seen = null, // of the command that is looked at, while that is on
    by_plugin: bool = false, // a plugin's tool runs
    quiet: quiet.Quiet = .{}, // auto mode: what was said yes to in this chat
    ground: ?*ground_zig.Ground = null, // the chat is in no project, but above some
    memory: ?*@import("../memory/memory.zig").Memory = null,

    var no_skills: Skills = .{};

    pub const Answer = struct { text: []const u8, stop: bool = false, picture: ?Picture = null, pics: []const Picture = &.{}, step: ?@import("../convo.zig").Step = null };

    pub fn deinit(c: *Coder) void {
        c.sudo.end();
        if (c.jobs) |s| s.deinit(); // first: their /tmp goes next
        var last: std.heap.ArenaAllocator = .init(c.project.gpa);
        defer last.deinit();
        new_dirs.leave(c, last.allocator()) catch {};
        c.folders.deinit(c.project.gpa);
        _ = c.behind.settle(null);
        c.behind.deinit(c.project.gpa);
        if (c.tmp) |t| if (std.mem.indexOf(u8, t, "/run-tmp/") != null or @import("builtin").is_test or mac or win) std.Io.Dir.cwd().deleteTree(c.project.io, t) catch {}; // (never a folder that is not our own)
        c.checks.deinit(c.project.gpa);
        c.servers.deinit(c.project.gpa);
        c.outlines.deinit(c.project.gpa);
        c.quiet.deinit(c.project.gpa);
        if (c.ground) |g| g.deinit();
        c.project.free();
    }

    /// The call works on the ground itself, in no project.
    pub fn bare(c: *const Coder) bool {
        return if (c.ground) |g| g.in == null else false;
    }

    /// A project whose files this chat changes, with its account for /undo; `name` stands before its
    /// paths for the user ("~/utils/").
    pub const Own = struct { p: *Project, name: []const u8 = "", notes: bool = false }; // notes: what it remembers

    pub fn notes(c: *const Coder) ?*Project {
        return if (c.memory) |m| m.p else null;
    }

    pub const agent_file = "Agents take skills, settings or programs to run from it.";

    /// Before a command the project is looked through, for /undo: told when it takes a while.
    pub const Looks = struct {
        sink: Sink,
        t0: i64,
        after: bool = false, // the command has run
        told: bool = false,

        pub fn stop(ctx: *anyopaque) bool {
            const l: *Looks = @ptrCast(@alignCast(ctx));
            if (!l.told and @import("../screen/term.zig").nowMs() - l.t0 > 100) {
                l.told = true;
                if (l.sink.tool_start) |f| f(l.sink.ctx, if (l.after) "Noting what the command changed, for /undo" else "Noting what the files are now, for /undo") catch {};
            }
            return !l.after and l.sink.stop(l.sink.ctx);
        }
    };

    /// A question about a command: why it is asked, and what "always" would cover.
    pub const Question = struct { why: []const u8 = "", keys: []const []const u8 = &.{}, each: bool = false }; // each: a yes is for this one time

    /// In a chat with web text or private files a sandboxed command waits here at each new host.
    pub const Gate = struct {
        c: *Coder,
        a: Allocator,
        cmd: []const u8,
        doing: []const u8,
        sink: Sink,
        installs: bool = false, // it runs through npm.alone, and may reach npm's registry
        shut: bool = false, // it wanted npm's registry, and is no plain install

        pub fn may(ctx: *anyopaque, host: []const u8) bool {
            const g: *Gate = @ptrCast(@alignCast(ctx));
            apart.wait(g.sink, false); // (the command goes on waiting for this)
            defer apart.wait(g.sink, true);
            return g.ask(host) catch false;
        }

        fn ask(g: *Gate, host: []const u8) !bool {
            if (g.c.yolo) return true; // /yolo: a new host asks nothing
            const j: judge.Answer = if ((g.installs and npm.registry(host)) or (quiet.on(g.c, g.sink) and try @import("../permissions/rules_net.zig").gives(g.a, g.cmd, host))) .{ .allow = true } else try g.c.judged(g.a, g.cmd, host, g.doing, g.sink);
            var yes = j.allow;
            if (!yes and g.sink.approve != null) {
                const shown = try plainly.of(g.a, g.cmd);
                const to = try plainly.of(g.a, host);
                if (g.sink.diff) |f| try f(g.sink.ctx, try std.fmt.allocPrint(g.a, "Let this command reach {s}, after {s}:\n{s}", .{ to, if (g.c.web) "text from the web came into this chat" else "files from outside the project were read", shown }), "");
                const from: []const u8 = if (g.c.web) "Text from the web came into this chat. " else "It read files from outside the project. ";
                const at = if (std.mem.indexOf(u8, shown, to)) |i| [2]u32{ @intCast(i), @intCast(i + to.len) } else [2]u32{ 0, 0 };
                yes = try g.c.question(g.a, "run_command", .{ .ask = try std.fmt.allocPrint(g.a, "Let this command reach {s}?", .{to}), .why = try std.mem.concat(g.a, u8, &.{ from, j.why }), .yes = "Let it", .no = "Do not let it", .always = "", .cmd = shown, .hot = &[_][2]u32{at} }, g.sink) != .no;
            }
            g.shut = g.shut or (!yes and g.c.forProgram() and npm.registry(host));
            if (!yes and g.sink.approve == null) if (g.sink.denied) |f| try f(g.sink.ctx, headline(g.cmd, g.c.project.root), try std.fmt.allocPrint(g.a, "It may not reach {s}: something could be sent there.", .{host}));
            if (g.sink.tool_start) |f| try f(g.sink.ctx, g.doing);
            return yes;
        }
    };

    pub const Said = union(enum) { yes, always, no: ?[]const u8 }; // no: in the user's words

    // A turn's beginning, its limits, and what the model is told before it (coder/turns.zig)
    pub const begin = turns.begin;
    pub const enough = turns.enough;
    pub const nextMode = turns.nextMode;
    pub const forget = turns.forget;
    pub const parts = turns.parts;
    pub const undoLeave = turns.undoLeave;
    pub const undoNamed = turns.undoNamed;
    pub const undoCut = turns.undoCut;
    pub const undoRenumber = turns.undoRenumber;
    pub const undoOpen = turns.undoOpen;
    pub const here = turns.here;
    pub const stands = turns.stands;

    // A tool call: which tool it is, what goes before and after it (coder/running.zig)
    pub const call = running_zig.call;
    pub const callHere = running_zig.callHere;
    pub const modeShown = running_zig.modeShown;
    pub const runs = running_zig.runs;
    pub const modeName = running_zig.modeName;
    pub const modeOdd = running_zig.modeOdd;
    pub const asCommand = running_zig.asCommand;
    const ofPlugin = running_zig.ofPlugin;
    pub const before = running_zig.before;
    pub const beforeTheirs = running_zig.beforeTheirs;
    pub const vet = running_zig.vet;
    pub const after = running_zig.after;
    pub const run = running_zig.run;
    pub const ofAnAgent = running_zig.ofAnAgent;
    const make = running_zig.make;
    pub const skill = running_zig.skill;

    // Files that the model reads (coder/reading.zig)
    pub const readFiles = reading.readFiles;
    pub const show = showing.show;
    pub const readOne = reading.readOne;
    pub const special = reading.special;
    pub const ofTmp = reading.ofTmp;
    pub const ofSkill = reading.ofSkill;
    pub const readFile = reading.readFile;
    pub const where = reading.where;

    // Commands in the project: run, waited for, put into the background (coder/commands.zig)
    pub const shell = commands_zig.shell;
    pub const shellAgain = commands_zig.shellAgain;
    pub const shellOnce = commands_zig.shellOnce;
    pub const anywhere = commands_zig.anywhere;
    pub const screenOf = commands_zig.screenOf;
    pub const coveredByWish = commands_zig.coveredByWish;
    pub const goesOn = commands_zig.goesOn;
    pub const background = commands_zig.background;
    pub const stillRuns = commands_zig.stillRuns;
    pub const news = commands_zig.news;

    // May this call run, or is the user asked? (coder/questions.zig)
    pub const weigh = questions_zig.weigh;
    pub const opens = questions_zig.opens;
    pub const withTmp = questions_zig.withTmp;
    pub const isSaved = questions_zig.isSaved;
    pub const forProgram = questions_zig.forProgram;
    pub const judged = questions_zig.judged;
    pub const runsScript = questions_zig.runsScript;
    pub const limit = questions_zig.limit;
    pub const question = questions_zig.question;
};

/// How a job ended, and what it printed.
pub fn ended(a: Allocator, j: *Job) !struct { []const u8, []const u8 } {
    const r = j.got catch |e| return .{ @errorName(e), "" };
    const how = if (r.end == .exited) try std.fmt.allocPrint(a, "exit {d}", .{r.code}) else "stopped";
    return .{ try std.fmt.allocPrint(a, "{s} after {d} s", .{ how, r.ms / 1000 }), r.text };
}

/// edit_file's changes: `edits` (a list, or the list as text), or `old` and `new` for one.
pub fn changes(a: Allocator, o: std.json.ObjectMap) !union(enum) { ok: []const edits_zig.Change, no: []const u8 } {
    var list = o.get("edits") orelse {
        const one = [_]edits_zig.Change{.{ .old = tool.str(o, "old") orelse return .{ .no = "old is missing" }, .new = tool.str(o, "new") orelse return .{ .no = "new is missing" }, .until = tool.str(o, "until") }};
        return .{ .ok = try a.dupe(edits_zig.Change, &one) };
    };
    if (o.contains("old") or o.contains("new")) return .{ .no = "give old and new, or edits, not both" };
    if (list == .string) list = std.json.parseFromSliceLeaky(std.json.Value, a, list.string, .{}) catch return .{ .no = "edits is not a list" };
    if (list != .array or list.array.items.len == 0) return .{ .no = "edits is not a list" };
    var out: std.ArrayList(edits_zig.Change) = .empty;
    for (list.array.items) |it| {
        if (it != .object) return .{ .no = "edits holds objects with old and new" };
        try out.append(a, .{ .old = tool.str(it.object, "old") orelse return .{ .no = "an edit has no old" }, .new = tool.str(it.object, "new") orelse return .{ .no = "an edit has no new" }, .until = tool.str(it.object, "until") });
    }
    return .{ .ok = out.items };
}

/// A command in one line: its first, without the `cd` to where it runs anyway.
/// The command as its step is named: without the way to the project, without headings (`echo
/// "=== x ==="`) and what they are joined with, its first line.
pub fn headline(cmd: []const u8, root: []const u8) []const u8 {
    var s = std.mem.trim(u8, cmd, " \n");
    while (true) {
        const go = std.mem.startsWith(u8, s, "cd ") and std.mem.startsWith(u8, std.mem.trimStart(u8, s[3..], "\"'"), root);
        if (!go and !std.mem.startsWith(u8, s, "echo ")) break;
        var i: usize = 3;
        var q: u8 = 0;
        while (i < s.len) : (i += 1) {
            if (q != 0) {
                if (s[i] == q) q = 0;
            } else if (s[i] == '"' or s[i] == '\'') q = s[i] else if (std.mem.indexOfScalar(u8, ";&\n|>", s[i]) != null) break;
        }
        if (i >= s.len or s[i] == '|' or s[i] == '>') break; // echo x > file does something
        const rest = std.mem.trimStart(u8, s[i..], ";&\n ");
        if (rest.len == 0) break;
        s = rest;
    }
    return s[0 .. std.mem.indexOfScalar(u8, s, '\n') orelse s.len];
}

/// How it went, for the step's line: "4 passed", "exit 1   a.c:3: expected ';'"; nothing to say: "".
pub fn went(a: Allocator, text: []const u8, end: []const u8, ok: bool) ![]const u8 {
    const x = try outcome.read(a, text, end, ok) orelse return "";
    return outcome.join(a, .{ .how = x.how, .why = x.why[0..@min(x.why.len, 300)], .bad = x.bad });
}

/// `end`, how much is left out, and the last `n` lines.
pub fn ending(a: Allocator, end: []const u8, s: []const u8, n: usize) ![]const u8 {
    const lines = std.mem.count(u8, std.mem.trimEnd(u8, s, "\n"), "\n") + 1;
    const keep_n = if (lines == n + 1) lines else n; // one line left out is no gain
    const tail = lastLines(s, keep_n);
    const more = lines -| keep_n;
    var b: [64]u8 = undefined;
    const cut = if (more > 0) try std.fmt.bufPrint(&b, "… {d} more lines (Ctrl+O)", .{more}) else "";
    const under = if (cut.len == 0) tail else try std.mem.join(a, "\n", &.{ cut, tail });
    return std.mem.trim(u8, if (end.len == 0) under else try std.mem.join(a, "\n", &.{ end, under }), "\n");
}

fn lastLines(s_in: []const u8, n: usize) []const u8 {
    const s = std.mem.trimEnd(u8, s_in, "\n");
    var i = s.len;
    var seen: usize = 0;
    while (i > 0) : (i -= 1) if (s[i - 1] == '\n') {
        seen += 1;
        if (seen == n) break;
    };
    return s[i..];
}

/// "a.txt: no such file." for the user: what did not work comes first, as in the other steps.
pub fn couldNot(a: Allocator, name: []const u8, why: []const u8) ![]const u8 {
    const verb = for ([_][2][]const u8{ .{ "read_file", "Could not read" }, .{ "edit_file", "Could not change" }, .{ "write_file", "Could not write" }, .{ "search", "Could not search" } }) |v| {
        if (std.mem.eql(u8, name, v[0])) break v[1];
    } else return why;
    if (std.mem.indexOf(u8, why, ": ") == null) return why; // a sentence: "a.jpg is damaged."
    const own = std.mem.startsWith(u8, why, name); // "read_file: path is missing."
    return std.mem.concat(a, u8, &.{ verb, if (own) "" else " ", std.mem.trimEnd(u8, if (own) why[name.len..] else why, ".") });
}

pub fn bad(a: Allocator, name: []const u8, why: []const u8) !Result {
    const s = try std.fmt.allocPrint(a, "{s}: {s}.", .{ name, why });
    return .{ .ok = false, .text = s, .summary = s };
}

/// "src/a.zig:40-120" is those lines of it, "src/a.zig:40" the lines around that one,
/// "src/a.zig:40-" all from there. `from` 0: no lines were asked for.
const Part = struct { path: []const u8, from: usize = 0, lines: usize = std.math.maxInt(u32) };
pub const max_reads = 20;
pub const many_bytes = 64 << 10;

pub fn part(s: []const u8) Part {
    const whole: Part = .{ .path = s };
    const colon = std.mem.lastIndexOfScalar(u8, s, ':') orelse return whole;
    if (colon == 0) return whole;
    var it = std.mem.splitScalar(u8, s[colon + 1 ..], '-');
    const from = std.fmt.parseInt(u32, it.next().?, 10) catch return whole;
    const end = it.next();
    if (end != null and end.?.len == 0 and it.next() == null and from > 0) return .{ .path = s[0..colon], .from = from };
    const to = if (end) |x| std.fmt.parseInt(u32, x, 10) catch return whole else null;
    if (it.next() != null or from == 0) return whole;
    if (to) |t| return .{ .path = s[0..colon], .from = from, .lines = t -| from + 1 };
    return .{ .path = s[0..colon], .from = @max(from, 40) - 39, .lines = 80 };
}

test "a path with its lines" {
    const eq = std.testing.expectEqualDeep;
    try eq(Part{ .path = "a.zig", .from = 40, .lines = 81 }, part("a.zig:40-120"));
    try eq(Part{ .path = "a.zig", .from = 61, .lines = 80 }, part("a.zig:100"));
    try eq(Part{ .path = "a.zig", .from = 1, .lines = 80 }, part("a.zig:7"));
    try eq(Part{ .path = "a.zig", .from = 40 }, part("a.zig:40-"));
    for ([_][]const u8{ "a.zig", "C:\\x\\a.zig", "a:b", ":4", "a:1-2-3", "a:0" }) |s| try std.testing.expectEqualStrings(s, part(s).path);
}

pub fn count(o: std.json.ObjectMap, key: []const u8, default: usize) usize {
    return @intCast(std.math.clamp(tool.int(o, key) orelse return default, 1, std.math.maxInt(u32)));
}

/// A list of paths, also one that came as text or under the wrong name: ["a.py", "b.py"]. A file
/// may be called [id].tsx, so text is a list only when all of it reads as one. Null: none.
pub fn several(a: Allocator, v_: ?std.json.Value) !?[]const std.json.Value {
    var v = v_ orelse return null;
    if (v == .string) {
        if (!std.mem.startsWith(u8, std.mem.trimStart(u8, v.string, " \n"), "[")) return null;
        v = js.parse(a, v.string) catch return null;
    }
    if (v != .array or v.array.items.len == 0) return null;
    for (v.array.items) |x| if (x != .string) return null;
    return v.array.items;
}

/// Whether this is a container: the marks that Docker, Podman and systemd leave in one.
pub fn contained(io: std.Io) bool {
    for ([_][]const u8{ "/.dockerenv", "/run/.containerenv" }) |f| if (std.Io.Dir.cwd().access(io, f, .{})) |_| return true else |_| {};
    return libc.getenv("container") != null;
}

/// This chat's /tmp: `dir`/<pid>. What a crashed chat left there goes.
pub fn ownTmp(a: Allocator, io: std.Io, dir: []const u8) ![]const u8 {
    const me = libc.getpid();
    if (std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true })) |d| {
        defer d.close(io);
        var it = d.iterate();
        while (it.next(io) catch null) |e| {
            const pid = std.fmt.parseInt(u31, e.name, 10) catch continue;
            if (mac or win) {
                if (!(if (win) @import("../../../operating_systems/windows/win_proc.zig").isZn(pid) else @import("../../../agent_tools/undo/undo.zig").alive(pid))) d.deleteTree(io, e.name) catch {};
                continue;
            }
            var b: [32]u8 = undefined; // (Linux has /proc)
            const proc = std.fmt.bufPrint(&b, "/proc/{d}", .{pid}) catch continue;
            if (pid != me) if (std.Io.Dir.cwd().access(io, proc, .{})) continue else |_| {};
            d.deleteTree(io, e.name) catch {};
        }
    } else |_| {}
    return std.fmt.allocPrint(a, "{s}/{d}", .{ dir, me });
}

/// Whether `dir` is a folder to work in: not the root, not HOME or one above it.
pub fn isProject(dir: []const u8, home: []const u8) bool {
    const d = std.mem.trimEnd(u8, dir, "/\\");
    if (d.len == 0 or (d.len == 2 and d[1] == ':')) return false;
    const h = std.mem.trimEnd(u8, home, "/\\");
    return !(std.mem.startsWith(u8, h, d) and (h.len == d.len or std.fs.path.isSep(h[d.len])));
}

test {
    _ = @import("coder_test.zig");
    _ = @import("../permissions/own_tmp.zig");
    _ = @import("../memory/memory_tool.zig");
    _ = github;
    _ = exit_line;
    _ = check;
    _ = @import("../slash_commands/find_test.zig");
    _ = takeback;
    _ = rules;
    _ = judge;
    _ = ground_zig;
    _ = @import("../permissions/near.zig");
    _ = hot;
    _ = @import("../permissions/asks.zig");
    _ = @import("../permissions/pr_wish.zig");
    _ = @import("../permissions/block.zig");
    _ = dots_zig;
    _ = @import("../permissions/own_home.zig");
    _ = sudo_zig;
    _ = servers;
    _ = @import("../permissions/sudo_panel.zig");
    _ = allowed;
    _ = @import("../permissions/npm_box_test.zig");
    _ = @import("../../../agent_tools/files/held.zig");
}

/// A file's name for the step's line; with the folder that tells it from others of the same name.
pub fn told(a: Allocator, list: []const std.json.Value, path: []const u8) ![]const u8 {
    const name = std.fs.path.basename(path);
    var deep: usize = 0; // folders up
    for (list) |x| if (x == .string) {
        const other = part(x.string).path;
        if (std.mem.eql(u8, other, path) or !std.mem.eql(u8, std.fs.path.basename(other), name)) continue;
        var p: ?[]const u8 = std.fs.path.dirname(path);
        var o: ?[]const u8 = std.fs.path.dirname(other);
        var n: usize = 1;
        while (p != null and o != null and std.mem.eql(u8, std.fs.path.basename(p.?), std.fs.path.basename(o.?))) : (n += 1) {
            p = std.fs.path.dirname(p.?);
            o = std.fs.path.dirname(o.?);
        }
        deep = @max(deep, n);
    };
    var at: ?[]const u8 = path;
    for (0..deep) |_| at = std.fs.path.dirname(at orelse break);
    const folder = at orelse return if (deep > 0) path else name;
    if (deep == 0) return name;
    return std.fmt.allocPrint(a, "{s}/{s}{s}", .{ std.fs.path.basename(folder), if (deep > 1) "…/" else "", name });
}

test "coder: files of the same name are told apart by their folder" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const list = try std.json.parseFromSliceLeaky([]const std.json.Value, a,
        \\["crates/core/src/lib.rs","crates/net/src/lib.rs","lib.rs","a/x.zig","b/x.zig:10-20","one.md"]
    , .{});
    for ([_][2][]const u8{ .{ "crates/core/src/lib.rs", "core/…/lib.rs" }, .{ "crates/net/src/lib.rs", "net/…/lib.rs" }, .{ "lib.rs", "lib.rs" }, .{ "a/x.zig", "a/x.zig" }, .{ "b/x.zig", "b/x.zig" }, .{ "one.md", "one.md" } }) |t|
        try std.testing.expectEqualStrings(t[1], try told(a, list, t[0]));
}
