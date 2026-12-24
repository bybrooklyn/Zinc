//! The project's own tools in `zn chat` (docs/29): the server hands a call back, the terminal
//! runs it here, in the folder the chat was started in, and answers with the result.
//! Manual shows each change and asks. Auto goes ahead with files and in the sandbox; what a
//! command may do outside is for rules.zig, then judge.zig, then the user.
const std = @import("std");
const libc = @import("../../sys/pc.zig").c;
const Project = @import("../../tools/project.zig").Project;
const Mode = settings.Mode;
const Result = @import("../../tools/tool.zig").Result;
const tool = @import("../../tools/tool.zig");
const shell_zig = @import("../../tools/shell.zig");
const outcome = @import("../../tools/outcome.zig");
const untail = @import("../../tools/untail.zig");
const Jobs = @import("../../tools/jobs.zig").Jobs;
const Job = @import("../../tools/jobs.zig").Job;
const Picture = @import("../../tools/picture.zig").Picture;
const Call = @import("convo.zig").Call;
const Sink = @import("turn.zig").Sink;
const ask_zig = @import("ask.zig");
const Skills = @import("skills.zig").Skills;
const once = @import("turn.zig").once;
const ground_zig = @import("ground.zig");
const dots_zig = @import("dots.zig");
const rules = @import("rules.zig");
const npm = @import("rules_npm.zig");
const NpmBox = @import("npm_box.zig").Box;
const Held = @import("../../tools/held.zig").Held;
const hooks_zig = @import("hooks.zig");
const plugins_zig = @import("plugins.zig");
const places = @import("places.zig");
const check = @import("check.zig");
const exit_line = @import("exit_line.zig");
const settings = @import("../../tools/settings.zig");
const judge = @import("judge.zig");
const allowed = @import("allowed.zig");
const Convo = @import("convo.zig").Convo;
const undo_watch = @import("../../tools/undo_watch.zig");
const Stay = @import("../../tools/undo.zig").Stay;
const takeback = @import("takeback.zig");
const edits_zig = @import("../../tools/edits.zig");
const js = @import("../../sys/json_fast.zig");
const Allocator = std.mem.Allocator;

/// Sent with every request, byte for byte the same: the prompt's start stays cached.
/// `run`: where the sandbox works (shell.zig); `user`: somebody is there to ask (ask.zig);
/// `skill`: there are skills to load.
pub fn toolsJson(with: packed struct { run: bool = false, user: bool = false, skill: bool = false }) []const u8 {
    const all = comptime blk: {
        var out: [8][]const u8 = undefined;
        for (&out, 0..) |*o, i| {
            const w: @TypeOf(with) = @bitCast(@as(u3, i));
            o.* = files_json ++ "," ++ search_json ++ "," ++ @import("subagent.zig").json ++ (if (w.run) "," ++ run_json ++ "," ++ background_json else "") ++ (if (w.skill) "," ++ skill_json else "") ++ (if (w.user) "," ++ ask_zig.json else "") ++ "]";
        }
        break :blk out;
    };
    return all[@as(u3, @bitCast(with))];
}

const mac = @import("builtin").os.tag == .macos;
const win = @import("builtin").os.tag == .windows;
pub const nobody = "Nobody is here to allow this. Do without it, and say what the user has to run.";

/// Names a plugin's tool cannot have.
pub const taken = [_][]const u8{ "read_file", "edit_file", "write_file", "search", "task", "run_command", "background", "skill", "ask_user", "web_search", "fetch_url", "tool_search", "advice" };

const skill_json =
    \\{"type":"function","function":{"name":"skill","description":"Load a skill: its instructions, and leave to read its folder.","parameters":{"type":"object","properties":{"name":{"type":"string"}},"required":["name"]}}}
;

const run_json = if (win) win_json else
    \\{"type":"function","function":{"name":"run_command","description":"Run a bash command in the project's folder: build, test, git, installs, downloads, anything search cannot do. A sandbox: the web works and other folders can be read when the command names them; this computer's services, the local network and the user's logins do not. Processes left behind end with the command. Over 32 KB of output keeps its start and end, and says where all of it is saved: read_file it. Paths show without the project's folder.","parameters":{"type":"object","properties":{"command":{"type":"string"},"outside":{"type":"boolean","description":"true: run it outside the sandbox, as the user, with their logins: git push, gh, changing another folder, a program with a window or its own data"},"background":{"type":"boolean","description":"true: do not wait for it (a long build, a server). You are told when it ends"},"timeout":{"type":"integer","description":"seconds to wait for it, 120 if not given; then it goes on in the background"}},"required":["command"]}}}
;

const win_json =
    \\{"type":"function","function":{"name":"run_command","description":"Run a PowerShell command in the project's folder: build, test, git, anything search cannot do. A sandbox: no network, and nothing of the user's outside the project. Processes left behind end with the command. Over 32 KB of output keeps its start and end, and says where all of it is saved: read_file it. Paths show without the project's folder.","parameters":{"type":"object","properties":{"command":{"type":"string"},"outside":{"type":"boolean","description":"true: run it outside the sandbox, as the user, with their logins and network: git push, gh, installs, downloads, changing another folder"},"background":{"type":"boolean","description":"true: do not wait for it (a long build, a server). You are told when it ends"},"timeout":{"type":"integer","description":"seconds to wait for it, 120 if not given; then it goes on in the background"}},"required":["command"]}}}
;

const background_json =
    \\{"type":"function","function":{"name":"background","description":"Wait for a command that runs in the background, or stop it. Only when there is nothing else to do: you are told when it ends.","parameters":{"type":"object","properties":{"job":{"type":"integer"},"do":{"type":"string","enum":["wait","stop"]},"timeout":{"type":"integer","description":"seconds to wait, 600 if not given"}},"required":["job"]}}}
;

const search_json =
    \\{"type":"function","function":{"name":"search","description":"Find text in the project's files by regex, with file and line, or with only glob list files by name. Ignored and binary files are skipped, hidden and build folders too unless path names one. Use it instead of grep, find and ls.","parameters":{"type":"object","properties":{"pattern":{"type":"string"},"path":{"type":"string","description":"folder or file"},"glob":{"type":"string","description":"*.zig"},"around":{"type":"integer","description":"lines to show before and after each hit, 0 if not given"}}}}}
;

const files_json =
    \\[{"type":"function","function":{"name":"read_file","description":"Read one file (path) or several at once (paths), look at a picture (PNG, JPEG, WebP), or list a folder. Lines go behind the name: src/a.zig:40-120. A long file comes in parts.","parameters":{"type":"object","properties":{"path":{"type":"string"},"paths":{"type":"array","items":{"type":"string"},"description":"[\"src/a.zig\", \"src/b.zig:40-120\"]"}}}}},
    \\{"type":"function","function":{"name":"edit_file","description":"Replace text in a file. old must stand in the file once, copied exactly with its indentation: keep it short. For a long block give its first lines as old and its last lines as until: all between goes too. Several changes to one file: edits, a list of {old, new, until}, all or none.","parameters":{"type":"object","properties":{"path":{"type":"string"},"old":{"type":"string"},"new":{"type":"string"},"until":{"type":"string","description":"the block's last lines, once after old"},"edits":{"type":"array","items":{"type":"object","properties":{"old":{"type":"string"},"new":{"type":"string"},"until":{"type":"string"}},"required":["old","new"]}}},"required":["path"]}}},
    \\{"type":"function","function":{"name":"write_file","description":"Create a file, or replace all of one you have read. To change a file use edit_file.","parameters":{"type":"object","properties":{"path":{"type":"string"},"content":{"type":"string"}},"required":["path","content"]}}}
;

/// The server's tools that stay beside these (its own files and code tools work elsewhere).
pub const keep = "[\"web_search\",\"fetch_url\",\"tool_search\",\"mcp__*\"]";

/// How system() begins: 1.1.3 stored it as the user's own system text (saved.zig).
pub const opening = "You are Zinc, a coding agent in the user's terminal.";

pub fn system(a: Allocator, root: []const u8, with_run: bool, with_user: bool) ![]const u8 {
    return systemOf(a, try std.fmt.allocPrint(a, "The project is {s}. You are in that folder already.", .{root}), with_run, with_user);
}

/// The same for a chat in no project (ground.zig).
pub fn systemOn(a: Allocator, g: *const ground_zig.Ground, home: []const u8, with_run: bool, with_user: bool) ![]const u8 {
    return systemOf(a, try g.about(a, home, with_run), with_run, with_user);
}

fn systemOf(a: Allocator, where: []const u8, with_run: bool, with_user: bool) ![]const u8 {
    return std.fmt.allocPrint(a, opening ++
        \\ {s}
        \\
        \\A question gets an answer, not a change. A task gets done: go on until it works, and do not ask leave for what was plainly asked.{s}
        \\
        \\Be quick. Few large steps, not many small ones:
        \\- See what is there first: the folder, the files the task is about and their tests, all in one read_file. Calls that do not need each other's result go into one reply.
        \\- Think briefly, then act. A test run tells more than a long thought.
        \\- When a README or the user gives rules, check your code against each of them, the odd cases above all, before you say it is done. Tests you wrote yourself only show what you thought of.
        \\- Use the project's own checks and tools before you write a script. Fix a script with edit_file, never by writing it again.
        \\- Old output is taken out of a long chat. Do not read again what you still see.
        \\
        \\Which tool, and how:
        \\- search finds text and files; use it for that, not grep, find or ls in a command. The pattern is a regex: add_string|get_string finds both at once. With around 5 it shows five lines on both sides, and often no file has to be opened after it. With only glob it lists files by name.
        \\- read_file shows files; use it for that, not cat, sed or head in a command. All you need go into paths, in one call: ["src/a.zig", "src/b.zig:40-240"]. Take the whole file when it has under 500 lines, else 200 lines around the place. Never ten lines at a time.
        \\- edit_file changes a file. old is the shortest piece that stands in it once, copied exactly. Several places in one file go into edits, in one call. When it says Changed, it is done: do not read the file to check.
        \\- write_file is for a new file.{s}
        \\- web_search and fetch_url, when you have them, are for an error, a version or an interface you are not sure of. Look it up instead of guessing.
        \\- task gives a piece of work to a subagent: a review of one file, a wide search, a long read. It starts fresh, thinks for itself and brings back only its answer. For a big job call several in one reply, one for each file or question: they work side by side. Put all it must know into prompt, and what the answer must hold.
        \\
        \\Look before you change: search for the place, read that part and what uses it.
        \\Make the smallest change that does the job, in the style around it. Leave alone what you were not asked to touch, the user's own unfinished changes above all.
        \\A file that was there before you is the user's: never delete or replace it to make room for yours. Your own scripts and trials go to /tmp.{s}
        \\
        \\Say only what the user needs, in the fewest words that are still clear.
        \\- With a tool call: no text, or one sentence of at most 15 words with what you just found. "The parent class breaks it, not our patch." Never what you will do next, never your reasoning, never "Let me", "Now", "Actually" or "Wait".
        \\- At the end: the result first, two to four short sentences, or a short list. No headings, no table, nothing the user did not ask for.
        \\Write in Markdown. Never use an em dash or an en dash: write a full stop or a comma. Name a place in the code as file:line. No praise. The end says what changed, how it was checked and what is left. Never claim a check you did not run.
    , .{ where, if (with_user) ask_part else "", if (with_run) run_how else "", if (with_run) run_part else "" });
}

const ask_part = " When the request can mean different things, or before a big change that could go more than one way, ask with ask_user: one round of good questions beats a wrong guess.";

const run_how =
    \\
    \\- run_command is for what has to run: build, tests, git, the project's own scripts. One purpose a command. No cd to the project, relative paths, no echo headings, no 2>/dev/null. Of a long output take the part that counts: | tail -40, or a grep on the output. Give a timeout to what may hang.
    \\- Not sure of a program's flags? Run it with --help first. Never guess a flag.
    \\- run_command with outside set is only for logins (git push, gh), programs with a window, and changes outside the project.
;

const run_part =
    \\
    \\After a change run what checks it: its test, else the build. When your change broke something, fix it. When the same thing fails twice, stop and find out why before you try again.
    \\Commit, push, publish or delete only when asked to.
    \\
    \\Commands run in a sandbox. In it git and the web work, and a folder outside the project can be read when its path stands in the command. Logins, changes outside the project and programs with a window do not work there. That gh or git looks logged out in the sandbox says nothing about the user. Never search for tokens or keys, and never ask for one in the chat.
++ (if (mac)
    \\
    \\
    \\This is macOS: sed, date, stat and find are BSD's, not GNU's. In a command /tmp is shut. Your own folder for scratch files is $TMPDIR there, and /tmp to read_file. A server of yours may use the usual ports of development servers and any that stands in the command, but not port 0.
else if (win)
    \\
    \\
    \\This is Windows, and commands are PowerShell's, not bash's: Get-Content x -Tail 40, $env:NAME, ; between commands. They have no network: what needs it runs with outside set. Your own folder for scratch files is $env:TEMP in a command, and /tmp to read_file.
else
    "");

pub const Coder = struct {
    project: *Project, // the one that the running call works in (ground.zig)
    cache: ?[]const u8 = null, // the sandbox's HOME (shell.zig); null: no run_command
    tmp: ?[]const u8 = null, // its /tmp, for this chat
    no_run: []const u8 = "", // why there are no commands: said once at the start
    user: bool = false, // somebody sits at the box, to be asked
    time: @import("time_left.zig").Time = .{}, // -p's limit
    mode: Mode = .manual,
    only: ?[]const []const u8 = null, // -p --allowed-tools (only.zig); null: all
    planning: bool = false, // plan mode: it looks, and changes nothing
    always: bool = false, // "always" for a change to a file: no more of those questions in this chat
    allow_file: []const u8 = "", // where "always" for a command is kept (allowed.zig); "": nowhere
    home: []const u8 = "", // the user's, links followed
    since: i96 = 0, // when this chat began, on the real clock
    chat: ?struct { convo: *const Convo, server: judge.Server, slots: usize, pasted: *const @import("convo.zig").Pasted } = null, // for the judge
    hooks: ?*hooks_zig.Hooks = null, // the user's Claude Code hooks
    web: bool = false, // web or MCP text, or what the user's own command printed, is in this chat
    private: bool = false, // and a file of the user's from outside the project
    last: u64 = 0, // the last call, and how often it came in a row
    again: usize = 0,
    ahead: bool = false, // undo has looked through the project once
    waited: i96 = 0, // for the user's answer, in this call
    skills: *Skills = &no_skills,
    plugins: plugins_zig.Plugins = .{},
    jobs: ?*Jobs = null, // commands that may outlive their call; null: each is waited for
    waits_s: usize = 120, // for a command, whatever the model asks: it took 300 to 1,800 s for the slow version of a program
    plan_note: []const u8 = @import("convo.zig").plan_on, // what stands under a message in plan mode
    held: ?Held = null, // the project's folder, held open: nothing goes on once its path leads elsewhere
    fenced: bool = false, // nothing of the user's outside the project may be read (mcp_server over the network)
    who: ?*@import("who.zig").Who = null, // other models, and what they need here
    rest: []const Call = &.{}, // the calls of this reply after the one that runs
    checks: check.State = .{},
    peek: shell_zig.Peek = .{}, // what the command that runs prints (display.zig)
    helper: bool = false, // a subagent's call runs: what the chat was promised is not for it
    outlines: @import("../../tools/outline.zig").Given = .{ .least = 0 },
    sink: ?Sink = null, // of the running call
    ground: ?*ground_zig.Ground = null, // the chat is in no project, but above some

    var no_skills: Skills = .{};

    pub const Answer = struct { text: []const u8, stop: bool = false, picture: ?Picture = null, step: ?@import("convo.zig").Step = null };

    pub fn deinit(c: *Coder) void {
        if (c.jobs) |s| s.deinit(); // first: their /tmp goes next
        if (c.tmp) |t| std.Io.Dir.cwd().deleteTree(c.project.io, t) catch {};
        c.checks.deinit(c.project.gpa);
        c.outlines.deinit(c.project.gpa);
        if (c.ground) |g| g.deinit();
        c.project.free();
    }

    /// A new exchange starts, `row` in the stored conversation (saved.zig).
    pub fn begin(c: *Coder, row: usize) void {
        c.project.undo.row = row;
        if (c.ground) |g| for (g.rooms.items) |x| {
            x.project.undo.row = row;
        };
        if (c.since == 0) c.since = std.Io.Clock.real.now(c.project.io).nanoseconds;
        c.again = 0;
        c.last = 0;
    }

    /// Shift+Tab: Auto, Plan, Manual. What to say about it.
    pub fn nextMode(c: *Coder) []const u8 {
        c.always = false;
        if (c.ground) |g| g.quiet();
        if (c.planning) {
            c.planning = false;
            c.mode = .manual;
            return "Manual: it asks before each change and command";
        }
        if (c.mode == .manual) {
            c.mode = .auto;
            return "Auto: it works by itself";
        }
        c.planning = true;
        return "Plan: it looks and plans, and changes nothing";
    }

    /// Another chat.
    pub fn forget(c: *Coder) void {
        c.always = false;
        c.web = false;
        c.private = false;
        c.outlines.all.clearRetainingCapacity();
        if (c.ground) |g| g.forget();
    }

    /// The call works on the ground itself, in no project.
    pub fn bare(c: *const Coder) bool {
        return if (c.ground) |g| g.in == null else false;
    }

    /// A project whose files this chat changes, with its account for /undo; `name` stands before its
    /// paths for the user ("~/utils/").
    pub const Own = struct { p: *Project, name: []const u8 = "" };

    /// The chat's project, and on a ground each one below that it worked in.
    pub fn parts(c: *const Coder, a: Allocator) ![]const Own {
        var out: std.ArrayList(Own) = .empty;
        try out.append(a, .{ .p = c.project, .name = if (c.ground) |g| (if (std.mem.eql(u8, g.root, c.home)) "~/" else try std.mem.concat(a, u8, &.{ std.mem.trimEnd(u8, g.root, "/"), "/" })) else "" });
        if (c.ground) |g| for (g.rooms.items) |x| try out.append(a, .{ .p = x.project, .name = try std.mem.concat(a, u8, &.{ x.name, "/" }) });
        return out.items;
    }

    /// The accounts for /undo go with the chat: each is over, has the conversation's id, goes over
    /// into a new one, or is opened again (ground.zig has those of the projects below).
    pub fn undoLeave(c: *Coder) void {
        c.project.undo.leave();
        if (c.ground) |g| for (g.rooms.items) |x| x.project.undo.leave();
    }

    pub fn undoNamed(c: *Coder, id: []const u8) !void {
        try c.project.undo.named(id);
        if (c.ground) |g| for (g.rooms.items) |x| try g.named(x, id);
    }

    pub fn undoCut(c: *Coder, l: @import("../../tools/undo.zig").Link) !void {
        try c.project.undo.cut(l);
        if (c.ground) |g| for (g.rooms.items) |x| try x.project.undo.cut(l);
    }

    pub fn undoRenumber(c: *Coder, row: usize) void {
        c.project.undo.renumber(row);
        if (c.ground) |g| for (g.rooms.items) |x| x.project.undo.renumber(row);
    }

    pub fn undoOpen(c: *Coder, id: []const u8) !void {
        try c.project.undo.open(id);
        if (c.ground) |g| try g.reopen(c, id);
    }

    /// The folder the chat is in, for the user: also the project that `cd` led to.
    pub fn here(c: *const Coder) []const u8 {
        if (c.ground) |g| return if (g.now) |r| r.project.root else g.root;
        return c.project.root;
    }

    /// Where commands stand.
    fn stands(c: *const Coder) []const u8 {
        return if (c.bare()) c.ground.?.spot orelse c.project.root else c.project.root;
    }

    /// Run one call and show it. `stop`: the model is stuck, so the exchange ends.
    pub fn call(c: *Coder, a: Allocator, x: Call, sink: Sink) !Answer {
        return if (c.ground) |g| g.call(c, a, x, sink) else c.callHere(a, x, sink);
    }

    pub fn callHere(c: *Coder, a: Allocator, x_: Call, sink: Sink) !Answer {
        var x = x_;
        if (c.held) |h| if (!h.still(c.project.io, c.project.root)) return .{ .text = "The project's folder was moved or replaced meanwhile. Nothing more is done here.", .stop = true };
        if (c.time.closing(c.project.io)) return .{ .text = try std.mem.concat(a, u8, &.{ "Not run. ", try c.time.late(a, c.project.io) }) };
        if (c.only) |l| if (!@import("only.zig").has(l, x.name)) {
            if (sink.denied) |f| try f(sink.ctx, x.name, "It is not among --allowed-tools.");
            return .{ .text = "This tool is not allowed in this run. Do without it, and say what you could not do." };
        };
        if (try c.before(a, &x, sink)) |no| return no;
        const h = std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, x.name), x.args);
        c.again = if (h == c.last and !std.mem.eql(u8, x.name, "background")) c.again + 1 else 1; // (waiting once more is no mistake)
        c.last = h;
        if (c.again == 3) return .{ .text = "You made this same call three times. Its result will not change: do something else, or say what is in the way." };
        if (c.again > 4) return .{ .text = "Stopped: the same call again.", .stop = true };
        if (!c.ahead and c.cache != null and !c.bare()) @import("../../tools/undo_copies.zig").readAhead(&c.project.undo); // a command may come next
        c.ahead = true;
        const t0 = std.Io.Clock.awake.now(c.project.io).nanoseconds;
        var shown = false;
        c.waited = 0;
        const was = c.sink;
        c.sink = sink;
        defer c.sink = was;
        var r = try c.run(a, x, sink, &shown);
        if (c.ground) |g| try g.rename(a, x, &r);
        if (!r.ok and r.summary.ptr == r.text.ptr) r.summary = try couldNot(a, x.name, r.summary);
        const ms: i64 = @intCast(@divTrunc(std.Io.Clock.awake.now(c.project.io).nanoseconds - t0 - c.waited, std.time.ns_per_ms));
        const json = try std.mem.concat(a, u8, &.{ "{\"name\":", try js.text(a, .{ .string = x.name }), ",\"arguments\":", try js.text(a, .{ .string = x.args }), "}" });
        if (sink.tool) |f| try f(sink.ctx, json, r.summary, if (shown) "" else r.preview, r.ok, ms);
        r.text = try c.after(a, x, r.text, r.ok);
        const more = if (c.helper) "" else try c.news(a);
        if (more.len > 0) r.text = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ r.text, if (r.text.len > 0 and r.text[r.text.len - 1] != '\n') "\n" else "", more });
        if (sink.tool_all) |f| try f(sink.ctx, r.text);
        return .{ .text = r.text, .picture = r.picture, .step = .{ .sum = r.summary, .show = r.preview, .ok = r.ok, .ms = ms } };
    }

    /// Under the line, by the name that /config and Shift+Tab use too.
    pub fn modeShown(c: *const Coder) []const u8 {
        return if (c.planning) "plan" else @tagName(c.mode);
    }

    /// The same for the user's hooks, in Claude Code's words.
    pub fn modeName(c: *const Coder) []const u8 {
        return if (c.planning) "plan" else if (c.mode == .manual) "default" else "auto";
    }

    /// It is not the usual one: it changes nothing, or it no longer asks about changes.
    pub fn modeOdd(c: *const Coder) bool {
        return c.planning or (c.mode == .manual and c.always);
    }

    /// The call as the hooks know it: a plugin's tool is the command that it runs.
    fn asCommand(c: *const Coder, a: Allocator, x: Call) !Call {
        const t = c.plugins.tool(x.name) orelse return x;
        const v = js.parse(a, x.args) catch return x;
        if (v != .object) return x;
        return switch (try ofPlugin(a, t, v.object)) {
            .run => |o| .{ .id = x.id, .name = "run_command", .args = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = o }, .{}) },
            .no => x, // it does not run at all
        };
    }

    fn ofPlugin(a: Allocator, t: *const plugins_zig.Tool, o: std.json.ObjectMap) !union(enum) { run: std.json.ObjectMap, no: []const u8 } {
        const cmd = switch (try plugins_zig.line(a, t, o)) {
            .cmd => |s| s,
            .no => |w| return .{ .no = w },
        };
        var q: std.json.ObjectMap = .empty;
        try q.put(a, "command", .{ .string = cmd });
        try q.put(a, "outside", .{ .bool = t.outside });
        try q.put(a, "background", .{ .bool = t.background });
        try q.put(a, "timeout", .{ .integer = @intCast(t.timeout_s) });
        return .{ .run = q };
    }

    /// The user's PreToolUse hooks. An answer: the call does not run. They may change a command.
    pub fn before(c: *Coder, a: Allocator, x: *Call, sink: Sink) !?Answer {
        const h = c.hooks orelse return null;
        if (!h.any(.PreToolUse)) return null;
        const y = try c.asCommand(a, x.*);
        const name, const in = try hooks_zig.call(a, y.name, y.args, c.project.root);
        var more: std.json.ObjectMap = .empty;
        try more.put(a, "tool_name", .{ .string = name });
        try more.put(a, "tool_input", in);
        try more.put(a, "tool_use_id", .{ .string = x.id });
        const s = try h.fire(a, c.project.io, .PreToolUse, name, more, c.modeName());
        var no = s.deny;
        if (no == null) if (s.ask) |why| switch (try c.question(a, x.name, .{ .why = why, .always = "" }, sink)) {
            .no => |w| no = w orelse if (sink.approve == null) try std.fmt.allocPrint(a, "it wants the user asked first, and nobody is here ({s})", .{why}) else "The user said no.",
            else => {},
        };
        if (no) |why| {
            const sum = try std.fmt.allocPrint(a, "A hook stopped {s}", .{name});
            const json = try std.json.Stringify.valueAlloc(a, .{ .name = x.name, .arguments = x.args }, .{});
            if (sink.tool) |f| try f(sink.ctx, json, sum, why, false, 0);
            if (sink.denied) |f| try f(sink.ctx, sum, why);
            return .{ .text = try std.fmt.allocPrint(a, "Not run: a hook of the user's stopped it: {s}", .{why}), .step = .{ .sum = sum, .show = why, .ok = false, .ms = 0 } };
        }
        if (s.command) |cmd| if (std.mem.eql(u8, y.name, "run_command")) {
            const v = std.json.parseFromSliceLeaky(std.json.Value, a, y.args, .{}) catch return null;
            if (v != .object) return null;
            var o = v.object;
            try o.put(a, "command", .{ .string = cmd });
            x.name = y.name;
            x.args = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = o }, .{});
        };
        return null;
    }

    /// The hooks after a call: what they say goes under its result.
    pub fn after(c: *Coder, a: Allocator, x: Call, text: []const u8, ok: bool) ![]const u8 {
        const h = c.hooks orelse return text;
        const e: hooks_zig.Event = if (ok) .PostToolUse else .PostToolUseFailure;
        if (!h.any(e)) return text;
        const y = try c.asCommand(a, x);
        const name, const in = try hooks_zig.call(a, y.name, y.args, c.project.root);
        var more: std.json.ObjectMap = .empty;
        try more.put(a, "tool_name", .{ .string = name });
        try more.put(a, "tool_input", in);
        try more.put(a, "tool_use_id", .{ .string = x.id });
        var out: std.json.ObjectMap = .empty;
        if (ok and std.mem.eql(u8, name, "Bash")) {
            try out.put(a, "stdout", .{ .string = text });
            try out.put(a, "stderr", .{ .string = "" });
            try out.put(a, "interrupted", .{ .bool = false });
            try out.put(a, "isImage", .{ .bool = false });
        }
        try more.put(a, if (ok) "tool_response" else "error", if (out.count() > 0) .{ .object = out } else .{ .string = text });
        const s = try h.fire(a, c.project.io, e, name, more, c.modeName());
        const add = if (s.deny != null and s.context.len > 0) try std.mem.concat(a, u8, &.{ s.deny.?, "\n", s.context }) else s.deny orelse s.context;
        return if (add.len == 0) text else std.fmt.allocPrint(a, "{s}{s}[A hook of the user's says: {s}]", .{ text, if (text.len > 0 and text[text.len - 1] != '\n') "\n" else "", add });
    }

    fn run(c: *Coder, a: Allocator, x: Call, sink: Sink, shown: *bool) !Result {
        const v = js.parse(a, x.args) catch std.json.Value.null;
        if (v != .object) return bad(a, x.name, "its arguments are not a JSON object");
        const o = v.object;
        if (std.mem.eql(u8, x.name, "run_command")) {
            if (try c.plugins.refuses(a, tool.str(o, "command") orelse "")) |why| return .{ .ok = false, .text = why, .summary = "Not run", .preview = why };
            return c.shell(a, o, sink);
        }
        if (std.mem.eql(u8, x.name, "background")) return c.background(a, o, sink);
        if (std.mem.eql(u8, x.name, ask_zig.name)) {
            const f = sink.questions orelse return bad(a, x.name, "nobody is here to answer: decide yourself and say what you chose");
            const t0 = std.Io.Clock.awake.now(c.project.io).nanoseconds;
            defer c.waited += std.Io.Clock.awake.now(c.project.io).nanoseconds - t0;
            return ask_zig.run(a, o, sink.ctx, f);
        }
        if (std.mem.eql(u8, x.name, "skill")) return c.skill(a, o);
        if (std.mem.eql(u8, x.name, "search")) return if (c.bare()) c.ground.?.search(c, a, o, sink) else @import("../../tools/search_out.zig").call(a, c.project, o, .{ .f = sink.stop, .ctx = sink.ctx });
        if (std.mem.eql(u8, x.name, "read_file")) return c.readFiles(a, o);
        if (c.plugins.tool(x.name)) |t| {
            return switch (try ofPlugin(a, t, o)) {
                .run => |q| c.shell(a, q, sink),
                .no => |w| bad(a, x.name, w),
            };
        }
        if (c.who) |w| if (try w.tool(c, a, x.name, o, sink)) |r| return r;
        const path_ = tool.str(o, "path") orelse return bad(a, x.name, "path is missing");
        if (try @import("own_tmp.zig").change(c, a, x.name, path_, o)) |r| return r;
        if (c.planning and (std.mem.eql(u8, x.name, "edit_file") or std.mem.eql(u8, x.name, "write_file")))
            return .{ .ok = false, .text = "Plan mode is on: no file is changed. Put this change into the plan.", .summary = try std.fmt.allocPrint(a, "Left {s} alone while planning", .{path_}) };
        var path = path_;
        if (c.bare()) if (try c.ground.?.open(c, a, path_, &path, sink)) |no| return no;
        const planned = if (std.mem.eql(u8, x.name, "edit_file")) blk: {
            const ch = switch (try changes(a, o)) {
                .ok => |l| l,
                .no => |w| return bad(a, x.name, w),
            };
            break :blk try c.project.planEdits(a, path, ch);
        } else if (std.mem.eql(u8, x.name, "write_file"))
            try c.project.planWrite(a, path, tool.str(o, "content") orelse return bad(a, x.name, "content is missing"))
        else
            return bad(a, x.name, "there is no such tool");
        const plan = switch (planned) {
            .plan => |p| p,
            .no => |r| return r,
        };
        if (c.ground) |g| if (try g.may(c, a, sink)) |no| return no;
        if (c.mode == .manual and !c.always) {
            shown.* = true;
            if (sink.diff) |f| try f(sink.ctx, try std.mem.concat(a, u8, &.{ if (plan.before == null) "Create " else "Change ", plan.rel }), plan.diff);
            switch (try c.question(a, x.name, .{ .path = plan.rel, .always = "changes to files in this project" }, sink)) {
                .yes => {},
                .always => c.always = true,
                .no => |w| if (sink.approve == null) {
                    if (sink.denied) |f| try f(sink.ctx, try std.mem.concat(a, u8, &.{ if (plan.before == null) "create " else "change ", plan.rel }), "Zinc is set to Manual: it asks before each change.");
                    return .{ .ok = false, .text = nobody, .summary = try std.fmt.allocPrint(a, "Not changed: {s}", .{plan.rel}) };
                } else return .{ .ok = false, .text = w orelse "The user said no to this change. Ask what they want instead, or do it another way.", .summary = try std.fmt.allocPrint(a, "Not changed: {s}", .{plan.rel}) },
            }
        }
        return if (settings.errors() and !c.bare()) check.change(c, a, plan, sink) else c.project.commit(a, plan);
    }

    fn skill(c: *Coder, a: Allocator, o: std.json.ObjectMap) !Result {
        const name = std.mem.trim(u8, tool.str(o, "name") orelse "", " /");
        const i = c.skills.find(name) orelse return bad(a, "skill", "there is no skill of that name");
        if (!c.skills.all[i].model) return bad(a, "skill", "only the user can run that one");
        const text = c.skills.load(a, i, "") catch |e| return bad(a, "skill", @errorName(e));
        return .{ .text = text, .summary = try std.mem.concat(a, u8, &.{ "Loaded the skill ", name }) };
    }

    /// read_file: one file, or several in `paths`, each with the lines wanted of it behind it.
    pub fn readFiles(c: *Coder, a: Allocator, o: std.json.ObjectMap) !Result {
        c.outlines.least = settings.outline();
        c.project.outline = if (c.outlines.least > 0) &c.outlines else null;
        const list = try several(a, o.get("paths")) orelse try several(a, o.get("path")) orelse &.{};
        if (list.len < 2) {
            const at = part(if (list.len == 1) list[0].string else tool.str(o, "path") orelse tool.str(o, "paths") orelse return bad(a, "read_file", "path is missing"));
            return c.readOne(a, at.path, count(o, "offset", at.from), count(o, "limit", at.lines));
        }
        var text: std.ArrayList(u8) = .empty;
        var names: std.ArrayList(u8) = .empty;
        var good: usize = 0;
        for (list, 0..) |x, i| {
            if (i == max_reads or text.items.len >= many_bytes) {
                try text.print(a, "[{d} more not read: the answer is full. Ask for them again]\n", .{list.len - i});
                break;
            }
            const at = part(x.string);
            const r = try c.readOne(a, at.path, at.from, at.lines);
            if (text.items.len > 0) try text.append(a, '\n');
            if (r.picture != null) try text.print(a, "{s}: a picture. Read it alone to see it.\n", .{at.path}) else try text.appendSlice(a, r.text);
            if (text.items[text.items.len - 1] != '\n') try text.append(a, '\n');
            good += @intFromBool(r.ok);
            if (names.items.len > 0) try names.appendSlice(a, ", ");
            try names.appendSlice(a, try told(a, list, at.path));
        }
        const sum = if (good == list.len) try std.fmt.allocPrint(a, "Read {d} files: {s}", .{ good, names.items }) else try std.fmt.allocPrint(a, "Read {d} of {d} files: {s}", .{ good, list.len, names.items });
        return .{ .ok = good > 0, .text = text.items, .summary = sum };
    }

    fn readOne(c: *Coder, a: Allocator, path_: []const u8, from: usize, lines: usize) !Result {
        const path = if (mac or win) try c.ofTmp(a, path_) else path_;
        const in = try c.ofSkill(a, path);
        var folder = if (in) |s| blk: {
            const k = c.skills.all[s.i];
            if (!c.skills.open[s.i]) return bad(a, "read_file", try std.mem.concat(a, u8, &.{ "that is in the folder of the skill ", k.name, ", which is not loaded in this chat" }));
            break :blk Project.open(a, c.project.io, k.dir) catch |e| return bad(a, "read_file", @errorName(e));
        } else null;
        defer if (folder) |*f| f.deinit();
        if (folder) |*f| f.name = path;
        var r = if (folder) |*f| try f.read(a, in.?.rel, from, lines) else try c.readFile(a, path, from, lines);
        if (r.ok) r.summary = try std.mem.concat(a, u8, &.{ "Read ", if (in) |s| c.skills.all[s.i].name else "", if (in != null) "/" else "", r.summary });
        return r;
    }

    /// Not on Linux: a command's folder for scratch files by the names it has there, as /tmp.
    /// In the chat's own /tmp, or in a skill's folder: no place of the ground's.
    pub fn special(c: *Coder, a: Allocator, path: []const u8) !bool {
        return places.within(try c.ofTmp(a, path), "/tmp") or try c.ofSkill(a, path) != null;
    }

    fn ofTmp(c: *const Coder, a: Allocator, path: []const u8) ![]const u8 {
        for ([_][]const u8{ shell_zig.own_tmp, "${TMPDIR}", c.tmp orelse return path }) |n|
            if (places.within(path, n)) return std.mem.concat(a, u8, &.{ "/tmp", path[n.len..] });
        return path;
    }

    /// A path in a skill's folder outside the project.
    fn ofSkill(c: *Coder, a: Allocator, path: []const u8) !?Skills.In {
        const p = std.mem.trim(u8, path, " \t\r\n");
        const root = c.project.root;
        if (std.mem.startsWith(u8, p, root) and (p.len == root.len or std.fs.path.isSep(p[root.len]))) return null;
        return c.skills.holding(a, p);
    }

    /// A file of the project; of the sandbox's /tmp; or an ordinary one elsewhere, as `cat`
    /// outside the sandbox may (rules.zig).
    fn readFile(c: *Coder, a: Allocator, path: []const u8, offset: usize, lines: usize) !Result {
        const t = std.mem.trim(u8, path, " \t\r\n");
        const p = if (std.mem.trimEnd(u8, t, "/").len > 0) std.mem.trimEnd(u8, t, "/") else if (t.len > 0) "/" else return bad(a, "read_file", "path is missing");
        const out = c.bare() or places.within(p, "/tmp") or std.mem.startsWith(u8, p, "~/") or std.mem.startsWith(u8, p, "..") or (std.fs.path.isAbsolute(p) and !places.within(p, c.project.root));
        if (!out or (c.fenced and !places.within(p, "/tmp"))) return c.project.read(a, path, offset, lines);
        var dir: []const u8 = undefined;
        var rel: []const u8 = undefined;
        if (places.within(p, "/tmp") and !places.within(c.project.root, "/tmp")) {
            dir = c.tmp orelse return c.project.read(a, path, offset, lines);
            rel = if (p.len > 5) p[5..] else ".";
        } else {
            const at = c.where(false);
            const full = if (p[0] == '~') try std.mem.concat(a, u8, &.{ c.home, p[1..] }) else p;
            if (c.bare()) {
                if (try c.ground.?.names(c, a, full, c.sink)) |r| return r;
            } else if (!try rules.readable(a, &at, full)) return c.project.read(a, path, offset, lines); // it says no
            const real = (try at.real(a, c.project.root, full)).?;
            if (places.within(real, c.home)) if (c.ground) |g| try g.reads(c, a, real) else {
                c.private = true;
            };
            const folder = if (std.Io.Dir.cwd().statFile(c.project.io, real, .{})) |st| st.kind == .directory else |_| false;
            dir = if (folder) real else std.fs.path.dirname(real) orelse "/";
            rel = if (folder) "." else std.fs.path.basename(real);
        }
        // (on a ground by its own project: a file has to be read before it may be written over)
        const own = c.bare() and !std.mem.eql(u8, rel, ".") and places.within(dir, c.project.root) and !places.within(p, "/tmp");
        if (own) rel = std.mem.trimStart(u8, try std.fs.path.join(a, &.{ dir[c.project.root.len..], rel }), "/");
        var other: Project = undefined;
        if (!own) other = Project.open(c.project.gpa, c.project.io, dir) catch return bad(a, p, "there is no such file");
        defer if (own) {
            c.project.name = "";
        } else other.deinit();
        const q: *Project = if (own) c.project else &other;
        q.outline = c.project.outline;
        q.name = p;
        var r = try q.read(a, rel, offset, lines);
        for ([_]*[]const u8{ &r.text, &r.summary }) |s| if (std.mem.startsWith(u8, s.*, rel)) {
            s.* = try std.mem.concat(a, u8, &.{ p, s.*[rel.len..] });
        };
        return r;
    }

    pub fn where(c: *Coder, inside: bool) places.Places {
        const bare_ = c.bare();
        return .{ .undo = if (inside and !bare_ and c.project.undo.base.len > 0) &c.project.undo else null, .io = c.project.io, .ground = bare_, .root = c.stands(), .home = if (inside) shell_zig.guest_home else c.home, .since = c.since, .chat = &c.project.undo };
    }

    fn shell(c: *Coder, a: Allocator, o: std.json.ObjectMap, sink: Sink) !Result {
        const cache = c.cache orelse return bad(a, "run_command", "there is no sandbox for commands on this system");
        const cmd = std.mem.trim(u8, tool.str(o, "command") orelse "", " \t\r\n");
        if (cmd.len == 0) return bad(a, "run_command", "command is missing");
        const bare_ = c.bare();
        const asked_out = if (o.get("outside")) |v| v == .bool and v.bool else false;
        const into = if (c.ground != null) (try rules.outside(a, &c.where(false), cmd)).into else "";
        // on a ground the sandbox shows only what a command names: one that just reads runs outside, where that needs no question
        // (and one that writes only dot files which the user said yes to: in there it would write into a home of its own)
        var dots: dots_zig.Seen = .{ .a = a, .dots = if (c.ground) |g| &g.dots else &.{}, .home = c.home, .web = c.web };
        var out_at = c.where(false);
        if (c.ground) |g| if (!c.planning and places.within(c.home, g.root)) { // (else there is no account for them)
            out_at.dots = &dots;
        };
        var free = false;
        var known = false; // all that it does is writing those
        if (c.ground) |g| if (!c.planning and sink.approve != null) {
            var x = try rules.outside(a, &out_at, cmd);
            if (dots.wants.items.len > 0 and c.mode != .manual) {
                if (try g.askDots(c, a, dots.wants.items, sink)) |no| return no;
                dots.writes = .empty;
                dots.wants = .empty;
                x = try rules.outside(a, &out_at, cmd);
            }
            known = x.v == .run and dots.writes.items.len > 0;
            free = !asked_out and x.v == .run and (bare_ or known);
        };
        // one that writes into the home goes the way of `outside`: in the sandbox ~ is another folder, and
        // it would say "done" with nothing done
        const lifted = into.len > 0 and !asked_out and !free;
        const outside = asked_out or free or lifted;
        if (win and bare_ and !outside) return bad(a, "run_command", "in no project a command runs outside the sandbox only: set outside, or begin with a cd to the project");
        const line = headline(cmd, c.project.root);
        const first = if (c.ground != null) try std.mem.replaceOwned(u8, a, line, c.home, "~") else line;
        if (outside and sink.approve == null) {
            if (sink.denied) |f| {
                const v = (try rules.outside(a, &c.where(false), cmd)).v;
                try f(sink.ctx, first, if (v == .ask) v.ask else "It would leave the sandbox, with the user's logins.");
            }
            return .{ .ok = false, .text = nobody, .summary = "Not run" };
        }
        const program = c.forProgram();
        if (program and sink.approve == null) if (npm.gives(try rules.commands(a, &c.where(true), cmd))) |why| {
            if (sink.denied) |f| try f(sink.ctx, first, why);
            return .{ .ok = false, .text = try std.mem.concat(a, u8, &.{ why, " ", nobody }), .summary = "Not run" };
        };
        const alone = if (c.jobs) |s| s.running() == 0 else true; // what runs beside it could change the project under it
        const installs = program and !outside and alone and try npm.installs(a, cmd);
        const look = c.planning;
        if (look and outside) {
            const out = c.where(false);
            const v = (try rules.outside(a, &out, cmd)).v;
            if (v != .run) return .{ .ok = false, .text = "Plan mode is on: outside the sandbox only commands that just read run now. Put this one into the plan.", .summary = try std.mem.concat(a, u8, &.{ "Did not run while planning: ", first }) };
        }
        // (in the sandbox the project is read-only then: nothing to ask about)
        const q = if (look) null else try c.weigh(a, cmd, outside, first, sink, if (outside) &out_at else null);
        if (q) |x| {
            if (sink.approve == null) {
                if (sink.denied) |f| try f(sink.ctx, first, if (x.why.len > 0) x.why else "Zinc is set to Manual: it asks before each command.");
                return .{ .ok = false, .text = try std.mem.concat(a, u8, &.{ x.why, if (x.why.len > 0) " " else "", nobody }), .summary = "Not run" };
            }
            // all of it, however long, above the question
            if (sink.diff) |f| try f(sink.ctx, try std.mem.concat(a, u8, &.{ if (outside) "Outside the sandbox, with your network and logins:\n" else "Run ", cmd }), "");
            switch (try c.question(a, "run_command", .{ .why = x.why, .always = try std.mem.join(a, ", ", x.keys), .logins = outside }, sink)) {
                .yes => {},
                .always => for (x.keys) |k| if (c.allow_file.len > 0) allowed.add(a, c.project.io, c.allow_file, c.project.root, .{ .text = k, .outside = outside }) catch {},
                .no => |w| return .{ .ok = false, .text = w orelse "The user said no to this command. Ask what they want instead, or do it another way.", .summary = "Not run" },
            }
        }
        const doing = if (outside and !free) "Run outside the sandbox: " else "Run ";
        if (sink.tool_start) |f| try f(sink.ctx, try std.mem.concat(a, u8, &.{ doing, first }));
        var gate: Gate = .{ .c = c, .a = a, .cmd = cmd, .doing = try std.mem.concat(a, u8, &.{ doing, first }), .sink = sink, .installs = installs };
        const at = c.where(!outside);
        const writes_dots = outside and c.ground != null and dots.writes.items.len + dots.wants.items.len > 0;
        const reads = look or (bare_ and !outside) or (!writes_dots and (try rules.outside(a, &at, cmd)).v == .run); // then nothing can come of it
        if (!reads and !bare_ and !outside) if (c.ground) |g| if (try g.may(c, a, sink)) |no| return no;
        // what it names of the user's elsewhere it can read in there
        const shown: []const []const u8 = if (outside or c.fenced) &.{} else if (bare_) try c.ground.?.shows(c, a, cmd) else try rules.elsewhere(a, &c.where(false), cmd);
        for (shown) |p| c.private = c.private or places.within(p, c.home);
        var stays: std.ArrayList(Stay) = .empty;
        const since = c.project.undo.steps.items.len;
        // (in Manual the user has just said yes to the command itself)
        const dotted: ?dots_zig.Watch = if (writes_dots) try .begin(&c.ground.?.house(c).undo, a, try std.mem.concat(a, []const u8, &.{ dots.writes.items, dots.wants.items })) else null;
        const watch = if (reads or bare_) null else undo_watch.begin(&c.project.undo) catch |e| blk: {
            if (e == error.OutOfMemory) return e;
            try stays.append(a, .{ .not_kept = .disk });
            break :blk null;
        };
        // its own `| tail -20` hides what failed: all of it is kept beside the pipe
        const cut = if (win or outside or c.tmp == null) null else try untail.of(a, cmd, try std.fmt.allocPrint(a, "all-{d}.txt", .{shell_zig.spills.fetchAdd(1, .monotonic) + 1}));
        const asked = if (o.get("background")) |v| v == .bool and v.bool else false;
        // (whoever sits there waits no longer: after this it goes on in the background)
        const limit_s = c.limit(@min(count(o, "timeout", c.waits_s), if (c.jobs != null and c.tmp != null) c.waits_s else 1800));
        var opts: shell_zig.Options = .{
            .root = c.stands(),
            .ground = bare_,
            .command = if (cut) |x| x.command else cmd,
            .cut = cut,
            .outside = outside,
            .look = look,
            .cache = cache,
            .tmp = c.tmp,
            .ro = try c.skills.dirs(a),
            .named = shown,
            .fixed = if (c.hooks) |h| try h.scripts(a) else &.{},
            .net = if ((c.web or c.private) and !(q != null and c.mode == .manual)) .ask else .open,
            .may = Gate.may,
            .may_ctx = &gate,
            .out = if (settings.errors()) .errors else .usual,
            .timeout_s = limit_s,
            .stop = sink.stop,
            .stop_ctx = sink.ctx,
            .held = c.held,
            .peek = &c.peek,
            .peek_n = c.peek.begin(),
        };
        const box: ?NpmBox = if (installs) NpmBox.into(a, c.project.io, &opts, c.tmp orelse cache) catch |e| return bad(a, "run_command", @errorName(e)) else null;
        defer if (box) |*b| b.drop();
        if (installs) opts.timeout_s = @max(limit_s, c.limit(600)); // it does not go on in the background
        const began = std.Io.Clock.real.now(c.project.io).nanoseconds;
        var late = false;
        const ran = if (if (installs) null else c.jobs) |s| blk: {
            const j = s.start(first, opts) catch |e| break :blk @as(anyerror!shell_zig.Out, e);
            // (one meant for the background still gets a moment: most mistakes show at once)
            const over = s.wait(j, .{ .limit_s = if (asked) 2 else limit_s, .stop = sink.stop, .ctx = sink.ctx, .leave = &s.key }) catch true;
            if (!over) {
                if (!reads) {
                    try stays.append(a, .{ .not_kept = .later });
                    if (watch) |w| undo_watch.end(&c.project.undo, w, stays.items) catch |e| if (e == error.OutOfMemory) return e;
                }
                c.web = c.web or try rules.foreign(a, cmd, outside);
                return c.goesOn(a, j, asked);
            }
            defer j.drop();
            late = j.late;
            var r = j.got catch |e| break :blk @as(anyerror!shell_zig.Out, e);
            r.text = try a.dupe(u8, r.text);
            break :blk @as(anyerror!shell_zig.Out, r);
        } else shell_zig.run(a, c.project.io, opts);
        if (!reads) {
            if (ran) |r| (if (!known) try takeback.elsewhere(a, cmd, outside, r, &stays)) else |_| {}
            if (dotted) |d| try d.end(&c.ground.?.house(c).undo, a);
            if (watch) |w| undo_watch.end(&c.project.undo, w, stays.items) catch |e| {
                if (e == error.OutOfMemory) return e;
                try c.project.undo.add(.{ .stays = &.{.{ .not_kept = .disk }} });
            } else try c.project.undo.add(.{ .stays = stays.items });
        }
        const r = ran catch |e| return bad(a, "run_command", shell_zig.inWords(e));
        const no_hit = r.end == .exited and try exit_line.noHit(a, cmd, r.code);
        const good = r.end == .exited and (r.code == 0 or no_hit);
        const end = switch (r.end) {
            .exited => try std.fmt.allocPrint(a, "exit {d}", .{r.code}),
            .timeout => try std.fmt.allocPrint(a, "stopped after {d} s: time ran out", .{r.ms / 1000}),
            .stopped => if (late) try std.fmt.allocPrint(a, "stopped after {d} s: time ran out", .{r.ms / 1000}) else if (r.code == 126) "stopped" else "stopped by the user",
        };
        if (sink.ran) |f| try f(sink.ctx, first, end, if (r.end == .exited) r.code else null);
        const astray = if (outside or look or (bare_ and r.code != 0)) "" else try @import("own_home.zig").tell(a, c.project.io, cmd, cache, c.home, shown, began);
        const lost = try @import("missing.zig").tell(a, &c.project.undo, c.tmp, since);
        try c.project.printed(r.text);
        if (!outside and r.end == .exited) c.checks.saw(cmd, r.ms);
        if (outside or r.connected) c.web = c.web or try rules.foreign(a, cmd, outside);
        return .{
            .ok = good,
            .text = try std.fmt.allocPrint(a, "{s}{s}[{s}]{s}{s}{s}{s}", .{ r.text, if (r.text.len == 0 or r.text[r.text.len - 1] == '\n') "" else "\n", if (r.end == .exited) try exit_line.silent(a, end, r.text, no_hit) else end, if (look and r.code != 0 and std.ascii.findIgnoreCase(r.text, "read-only file system") != null) "\n[Plan mode is on: the project is read-only.]" else "", if (gate.shut) npm.hint else if (installs and r.code == 0) npm.left_out else if (bare_ and !outside and r.code != 0) ground_zig.hint else "", astray, lost.model }),
            .summary = try std.mem.concat(a, u8, &.{ if (outside and !free) "Ran outside the sandbox: " else "Ran ", first }),
            .preview = try std.mem.concat(a, u8, &.{ try ending(a, try went(a, r.text, end, good), r.text, 4), if (lost.user.len > 0) "\n" else "", lost.user }),
        };
    }

    /// What the model hears of a command that goes on without it.
    fn goesOn(c: *const Coder, a: Allocator, j: *const Job, asked: bool) !Result {
        return .{
            .ok = true,
            .text = try std.fmt.allocPrint(a, "{s} as job {d}. What it prints: read_file /tmp/{s}. {s}{s}", .{
                if (asked) "It runs in the background" else "It is still running and goes on in the background",
                j.id,
                if (j.o.cut) |x| x.name else try std.fmt.allocPrint(a, "job-{d}.txt", .{j.id}),
                if (c.helper) "If you need its result, wait for it with the tool background: nobody tells you when it ends." else if (c.user) "You will be told when it ends, so do something else meanwhile, or end your turn." else "If you need its result, wait for it with the tool background: what still runs when you finish is ended.",
                try c.time.say(a, c.project.io),
            }),
            .summary = try std.fmt.allocPrint(a, "In the background, job {d}: {s}", .{ j.id, j.name }),
        };
    }

    /// The tool `background`: wait for a job, or stop it.
    fn background(c: *Coder, a: Allocator, o: std.json.ObjectMap, sink: Sink) !Result {
        const s = c.jobs orelse return bad(a, "background", "nothing can run in the background here");
        const id = count(o, "job", 0);
        const j = s.get(@intCast(@min(id, std.math.maxInt(u32)))) orelse return bad(a, "background", try std.fmt.allocPrint(a, "there is no job {d}", .{id}));
        if (std.mem.eql(u8, tool.str(o, "do") orelse "wait", "stop")) j.halt.store(true, .release);
        if (sink.tool_start) |f| try f(sink.ctx, try std.fmt.allocPrint(a, "Waiting for job {d}: {s}", .{ j.id, j.name }));
        const t0 = std.Io.Clock.awake.now(c.project.io).nanoseconds;
        const most = @as(i96, c.limit(count(o, "timeout", 600))) * std.time.ns_per_s;
        while (!j.done.load(.acquire)) {
            if (sink.stop(sink.ctx)) return .{ .ok = false, .text = "The user stopped the waiting. The job goes on.", .summary = try std.fmt.allocPrint(a, "Stopped waiting for job {d}", .{j.id}) };
            if (std.Io.Clock.awake.now(c.project.io).nanoseconds - t0 > most) return .{ .ok = true, .text = try c.stillRuns(a, j), .summary = try std.fmt.allocPrint(a, "Job {d} is still running", .{j.id}) };
            std.Io.sleep(c.project.io, .fromMilliseconds(30), .awake) catch {};
        }
        j.told = true;
        const how, const text = try ended(a, j);
        const good = if (j.got) |r| r.end == .exited and r.code == 0 else |_| false;
        return .{ .ok = good, .text = try std.fmt.allocPrint(a, "{s}{s}[{s}]", .{ text, if (text.len == 0 or text[text.len - 1] == '\n') "" else "\n", how }), .summary = try std.fmt.allocPrint(a, "Job {d} ended: {s}", .{ j.id, j.name }), .preview = try ending(a, try went(a, text, how, good), text, 4) };
    }

    /// What a wait has to say of a job that goes on: a small model waits again, unless it hears that
    /// nothing comes and what else it can do.
    fn stillRuns(c: *const Coder, a: Allocator, j: *Job) ![]const u8 {
        const name = if (j.o.cut) |x| x.name else j.log.name;
        const size = j.printed();
        defer j.heard = size;
        return std.fmt.allocPrint(a, "Job {d} is still running, {d} s by now. {s}{s}{s}{s}", .{
            j.id,
            @divTrunc(j.ms(), 1000),
            if (size > j.heard) "What it printed by now: read_file /tmp/" else if (size > 0) "It has printed nothing new since your last wait. You can read what it printed (read_file /tmp/" else "It has printed nothing so far. You can wait on, stop it, or answer without it and say so.",
            if (size > 0) name else "",
            if (size > j.heard) "." else if (size > 0) "), stop it, or answer without it and say so." else "",
            try c.time.say(a, c.project.io),
        });
    }

    /// The jobs that ended since the model last heard of them; "": none.
    pub fn news(c: *Coder, a: Allocator) ![]const u8 {
        const s = c.jobs orelse return "";
        var out: std.ArrayList(u8) = .empty;
        while (s.news()) |j| {
            j.told = true;
            const how, const text = try ended(a, j);
            const failed = std.mem.startsWith(u8, text, @import("../../tools/errors.zig").lead); // only what failed: all of it
            const cut = if (failed) text else text[text.len - @min(text.len, 1500) ..];
            const from = if (cut.len == text.len) 0 else if (std.mem.indexOfScalar(u8, cut, '\n')) |i| i + 1 else 0;
            try out.print(a, "[Job {d} ended, {s}: {s}. All it printed: read_file /tmp/job-{d}.txt. {s}:\n{s}]\n", .{ j.id, how, j.name, j.id, if (failed) "What failed" else "The end of it", std.mem.trimEnd(u8, cut[from..], "\n") });
        }
        return out.items;
    }

    /// A question about a command: why it is asked, and what "always" would cover.
    const Question = struct { why: []const u8 = "", keys: []const []const u8 = &.{} };

    /// Null: it runs. What always asks has no keys, so "always" is not offered for it, and a
    /// saved one does not help it.
    pub fn weigh(c: *Coder, a: Allocator, cmd: []const u8, outside: bool, first: []const u8, sink: Sink, at: ?*const places.Places) !?Question {
        // (nothing here reads PowerShell, and /undo does not see there what a command did)
        if (comptime win) return .{ .why = "On Windows Zinc asks before each command: /undo cannot take back what one does." };
        const manual = c.mode == .manual;
        const in = c.where(true);
        const out = if (at) |x| x.* else c.where(false);
        if (!outside) {
            const v = (try rules.inside(a, &in, cmd)).v;
            if (v == .ask) return .{ .why = v.ask };
            if (!manual) return null;
        }
        const r = try rules.outside(a, if (outside) &out else &in, cmd);
        if (outside) c.private = c.private or r.home;
        if (outside and r.v == .ask) return .{ .why = if (r.rights and c.web) try std.mem.concat(a, u8, &.{ r.v.ask, " Text from the web is in this chat." }) else r.v.ask };
        const keys: []const []const u8 = if (r.v == .ask or !r.whole) &.{} else if (r.keys.len == 0) &.{rules.only_reads} else r.keys;
        const saved = keys.len > 0 and try c.isSaved(a, keys, outside);
        if (manual and !saved) return .{ .keys = keys };
        if (!outside or r.v == .run) return null;
        if (c.web) { // hooks are not in the command, and the agent can have changed them
            var git = false;
            for (r.keys) |k| git = git or std.mem.startsWith(u8, k, "git ");
            if (git and (try @import("../../tools/gitbox.zig").plan(a, c.project.io, c.project.root, &.{})).hooks_inside)
                return .{ .why = "Git runs hooks from this project, and text from the web is in this chat.", .keys = &.{} };
        }
        const j = try c.judged(a, cmd, null, first, sink);
        return if (j.allow or (saved and !j.told and !c.web)) null else .{ .why = j.why, .keys = keys };
    }

    fn isSaved(c: *Coder, a: Allocator, keys: []const []const u8, outside: bool) !bool {
        if (c.allow_file.len == 0) return false;
        const l = allowed.list(a, c.project.io, c.allow_file, c.project.root) catch return false;
        for (keys) |k| if (!allowed.has(l, k, outside)) return false;
        return true;
    }

    /// Another program began the exchange that goes on (mcp_server): no yes of the user's, however
    /// early, was for it.
    fn forProgram(c: *const Coder) bool {
        const x = c.chat orelse return false;
        var i = x.convo.msgs.items.len;
        while (i > 0) : (i -= 1) {
            const m = &x.convo.msgs.items[i - 1];
            if (m.words() and !m.aside) return m.ofProgram();
        }
        return false;
    }

    fn judged(c: *Coder, a: Allocator, cmd: []const u8, host: ?[]const u8, first: []const u8, sink: Sink) !judge.Answer {
        const x = c.chat orelse return .{ .why = "The check did not answer." };
        var said: std.ArrayList([]const u8) = .empty;
        for (x.convo.msgs.items) |*m| {
            const own = m.said();
            if (own.len > 0) try said.append(a, try x.pasted.without(a, own));
        }
        // (mcp_server) there is no wish of the user's to weigh this against
        if (c.forProgram() or said.items.len == 0) return .{ .allow = if (host) |h| @import("../../tools/url_out.zig").onlyGives(h) else false, .why = "You did not ask for this." };
        if (x.slots == 1 and x.server.via == null) return .{ .why = "This server holds one chat at a time, so nothing checked this." }; // the check would push this one out
        if (sink.tool_start) |f| try f(sink.ctx, try std.mem.concat(a, u8, &.{ "Checking ", first }));
        const t0 = std.Io.Clock.awake.now(c.project.io).nanoseconds;
        defer c.waited += std.Io.Clock.awake.now(c.project.io).nanoseconds - t0;
        return judge.ask(a, x.server, .{ .project = if (c.bare()) "none: the chat is in a folder that is no project, and what lies there is the person's own" else c.project.root, .said = said.items, .command = cmd, .host = host, .web = c.web }, sink.ctx, sink.stop);
    }

    /// In a chat with web text or private files a sandboxed command waits here at each new host.
    const Gate = struct {
        c: *Coder,
        a: Allocator,
        cmd: []const u8,
        doing: []const u8,
        sink: Sink,
        installs: bool = false, // it runs through npm.alone, and may reach npm's registry
        shut: bool = false, // it wanted npm's registry, and is no plain install

        fn may(ctx: *anyopaque, host: []const u8) bool {
            const g: *Gate = @ptrCast(@alignCast(ctx));
            return g.ask(host) catch false;
        }

        fn ask(g: *Gate, host: []const u8) !bool {
            const j: judge.Answer = if (g.installs and npm.registry(host)) .{ .allow = true } else try g.c.judged(g.a, g.cmd, host, g.doing, g.sink);
            var yes = j.allow;
            if (!yes and g.sink.approve != null) {
                if (g.sink.diff) |f| try f(g.sink.ctx, try std.fmt.allocPrint(g.a, "Let this command reach {s}, after {s}:\n{s}", .{ host, if (g.c.web) "text from the web came into this chat" else "files from outside the project were read", g.cmd }), "");
                yes = try g.c.question(g.a, "run_command", .{ .why = j.why, .always = "" }, g.sink) != .no;
            }
            g.shut = g.shut or (!yes and g.c.forProgram() and npm.registry(host));
            if (!yes and g.sink.approve == null) if (g.sink.denied) |f| try f(g.sink.ctx, headline(g.cmd, g.c.project.root), try std.fmt.allocPrint(g.a, "It may not reach {s}: something could be sent there.", .{host}));
            if (g.sink.tool_start) |f| try f(g.sink.ctx, g.doing);
            return yes;
        }
    };

    /// A command's seconds, or a wait's.
    fn limit(c: *const Coder, asked: usize) u32 {
        return c.time.limit(c.project.io, @intCast(std.math.clamp(asked, 1, 1800)));
    }

    const Said = union(enum) { yes, always, no: ?[]const u8 }; // no: in the user's words

    /// `args`: why, what "always" covers ("": it is not offered), and whether it is for outside.
    pub fn question(c: *Coder, a: Allocator, name: []const u8, args: anytype, sink: Sink) !Said {
        const f = sink.approve orelse return .{ .no = null }; // nobody there to ask
        const t0 = std.Io.Clock.awake.now(c.project.io).nanoseconds;
        const d = try f(sink.ctx, if (args.always.len == 0) once else name, try std.json.Stringify.valueAlloc(a, args, .{}), "");
        c.waited += std.Io.Clock.awake.now(c.project.io).nanoseconds - t0;
        if (std.mem.eql(u8, d, "allow")) return .yes;
        if (std.mem.eql(u8, d, "always")) return if (args.always.len > 0) .always else .yes;
        const words = if (std.mem.startsWith(u8, d, "deny:")) std.mem.trim(u8, d[5..], " \t\r\n") else "";
        return .{ .no = if (words.len > 0) try std.fmt.allocPrint(a, "The user said no: {s}\nDo that instead.", .{words}) else null };
    }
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

test "a command's step is named by what it does" {
    for ([_][2][]const u8{
        .{ "cd /w/p && make test", "make test" },
        .{ "echo \"=== a; b ===\"; grep -n x f; echo \"=== c\"", "grep -n x f; echo \"=== c\"" },
        .{ "cd /w/p && echo '--- x' && ls\npwd", "ls" },
        .{ "echo hi", "echo hi" },
        .{ "echo x > a", "echo x > a" },
        .{ "cd /other && ls", "cd /other && ls" },
    }) |t| try std.testing.expectEqualStrings(t[1], headline(t[0], "/w/p"));
}

/// How it went, for the step's line: "4 passed", "exit 1   a.c:3: expected ';'"; nothing to say: "".
fn went(a: Allocator, text: []const u8, end: []const u8, ok: bool) ![]const u8 {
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
fn couldNot(a: Allocator, name: []const u8, why: []const u8) ![]const u8 {
    const verb = for ([_][2][]const u8{ .{ "read_file", "Could not read" }, .{ "edit_file", "Could not change" }, .{ "write_file", "Could not write" }, .{ "search", "Could not search" } }) |v| {
        if (std.mem.eql(u8, name, v[0])) break v[1];
    } else return why;
    if (std.mem.indexOf(u8, why, ": ") == null) return why; // a sentence: "a.jpg is damaged."
    const own = std.mem.startsWith(u8, why, name); // "read_file: path is missing."
    return std.mem.concat(a, u8, &.{ verb, if (own) "" else " ", std.mem.trimEnd(u8, if (own) why[name.len..] else why, ".") });
}

test "a step that failed starts with what it could not do" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("Could not read a.txt: no such file", try couldNot(a, "read_file", "a.txt: no such file."));
    try std.testing.expectEqualStrings("Could not change: path is missing", try couldNot(a, "edit_file", "edit_file: path is missing."));
    try std.testing.expectEqualStrings("a.jpg is damaged.", try couldNot(a, "read_file", "a.jpg is damaged."));
    try std.testing.expectEqualStrings("exit 1", try couldNot(a, "run_command", "exit 1"));
}

pub fn bad(a: Allocator, name: []const u8, why: []const u8) !Result {
    const s = try std.fmt.allocPrint(a, "{s}: {s}.", .{ name, why });
    return .{ .ok = false, .text = s, .summary = s };
}

/// "src/a.zig:40-120" is those lines of it, "src/a.zig:40" the lines around that one,
/// "src/a.zig:40-" all from there. `from` 0: no lines were asked for.
const Part = struct { path: []const u8, from: usize = 0, lines: usize = std.math.maxInt(u32) };
const max_reads = 20;
const many_bytes = 64 << 10;

fn part(s: []const u8) Part {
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

fn count(o: std.json.ObjectMap, key: []const u8, default: usize) usize {
    return @intCast(std.math.clamp(tool.int(o, key) orelse return default, 1, std.math.maxInt(u32)));
}

/// A list of paths, also one that came as text or under the wrong name: ["a.py", "b.py"]. A file
/// may be called [id].tsx, so text is a list only when all of it reads as one. Null: none.
fn several(a: Allocator, v_: ?std.json.Value) !?[]const std.json.Value {
    var v = v_ orelse return null;
    if (v == .string) {
        if (!std.mem.startsWith(u8, std.mem.trimStart(u8, v.string, " \n"), "[")) return null;
        v = js.parse(a, v.string) catch return null;
    }
    if (v != .array or v.array.items.len == 0) return null;
    for (v.array.items) |x| if (x != .string) return null;
    return v.array.items;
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
                if (!(if (win) @import("../../sys/win_proc.zig").isZn(pid) else @import("../../tools/undo.zig").alive(pid))) d.deleteTree(io, e.name) catch {};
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
    _ = @import("own_tmp.zig");
    _ = exit_line;
    _ = check;
    _ = @import("find_test.zig");
    _ = takeback;
    _ = rules;
    _ = judge;
    _ = ground_zig;
    _ = @import("near.zig");
    _ = dots_zig;
    _ = @import("own_home.zig");
    _ = allowed;
    _ = @import("npm_box_test.zig");
    _ = @import("../../tools/held.zig");
}

/// A file's name for the step's line; with the folder that tells it from others of the same name.
fn told(a: Allocator, list: []const std.json.Value, path: []const u8) ![]const u8 {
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
