//! Slash commands: what they are, and parsing.
const std = @import("std");
const theme = @import("../screen/theme.zig");
const think_level = @import("../../../engine/text_generation/thinking/think_level.zig");

pub const Think = union(enum) { show, hide, level: think_level.Level };

pub const Cmd = union(enum) {
    help: []const u8, // "all": the rest too
    clear,
    system: []const u8, // empty: show it; `-`: drop it
    think: ?Think, // null: show the setting
    temp: f32,
    top_p: f32,
    top_k: u32,
    presence: f32,
    frequency: f32,
    repetition: f32,
    seed: ?u64, // null: fresh randomness every reply
    max: ?usize,
    image: []const u8,
    save: []const u8,
    load: []const u8,
    stats,
    retry,
    undo,
    redo,
    rewind,
    diff: []const u8, // empty: all files; else those with this in their path
    model: []const u8, // empty: pick one; else part of its name
    providers: []const u8, // empty: list; else one to add
    history: []const u8, // empty: list; N or an id: continue it
    instructions,
    memory,
    config,
    remote: []const u8, // empty: on (or show the addresses while on); on, off, reset
    restart, // the new program on disk takes over this chat (restart.zig)
    copy,
    plan: []const u8, // empty: on or off; else on, and this is what to plan
    compact: []const u8, // what to keep above all
    context,
    superverify: []const u8, // empty: on or off; count [model]: over stored chats
    recon: []const u8, // what matters to the user in this merge
    feedback: []const u8, // empty: talk it through; send: file the latest draft
    skills,
    hooks: []const u8, // empty: list; add: the project's
    plugins: []const u8, // empty: list; add: the project's
    sudo: []const u8, // empty: for this chat; once, off
    yolo: []const u8, // empty: on or off; on, off
    tasks: []const u8, // empty: list; N: its output; stop N
    mcp: []const u8, // empty: list; NAME: its tools; add [NAME]: the project's
    find: []const u8, // search the project's files for it
    exit,
    subagents, // the box shows them (loop.zig)
    /// carry on with a reply cut at its budget
    cont,
    /// a malformed command, with what to say
    bad: []const u8,
    /// no command of ours: a skill's name, or a mistake
    unknown: []const u8,
};

pub const Arg = enum { none, optional, needed };
/// `skills.zig` lists its own in this shape too. `acts`: it changes the chat, the files or git, or
/// sets the model to work; the menu wants it named (menu.zig).
/// `hint`: what a skill says of its arguments.
pub const Named = struct { name: []const u8, desc: []const u8, arg: Arg = .none, acts: bool = false, hint: []const u8 = "" };

/// What a "/" shows (menu.zig), the most used first; `tasks` come after the first four.
pub const list = [_]Named{
    .{ .name = "/plan", .desc = "look and plan first, change nothing", .arg = .optional },
    .{ .name = "/undo", .desc = "take back the last message and what it did to files, or /clear", .acts = true },
    .{ .name = "/clear", .desc = "start a new chat", .acts = true },
    .{ .name = "/resume", .desc = "go on with an earlier chat", .arg = .optional },
    .{ .name = "/btw", .desc = "a quick question beside the work, not kept", .arg = .needed },
    .{ .name = "/model", .desc = "which model answers, and how hard it thinks", .arg = .optional },
    .{ .name = "/usage", .desc = "tokens, cost and speed" },
    .{ .name = "/diff", .desc = "what is different in the files since this chat began", .arg = .optional },
    .{ .name = "/context", .desc = "what fills the chat, and how much room is left" },
    .{ .name = "/compact", .desc = "shorten the chat: a summary takes its place", .arg = .optional, .acts = true },
    .{ .name = "/copy", .desc = "copy the last answer, or a code block of it" },
    .{ .name = "/sudo", .desc = "let Zinc run commands as root in this chat", .arg = .optional },
    .{ .name = "/yolo", .desc = "allow everything in this chat and ask nothing; type again to turn off", .arg = .optional },
    .{ .name = "/config", .desc = "settings, and what this project brings" },
    .{ .name = "/remote", .desc = "follow this chat from your phone or another computer", .arg = .optional },
    .{ .name = "/skills", .desc = "the skills Zinc can load, or you run as /name" },
    .{ .name = "/memory", .desc = "what Zinc remembers for later chats" },
    .{ .name = jobs, .desc = "what runs in the background", .arg = .optional },
    .{ .name = "/help", .desc = "the commands and keys" },
    .{ .name = "/exit", .desc = "leave; zinc -c comes back", .acts = true },
};

/// Shown only while there is one.
pub const jobs = "/jobs";

/// What is needed now and then, and other names for the ones above: the menu shows them once
/// their name is begun. Nothing here may go: people know these names, from Zinc or from others.
pub const rest = [_]Named{
    .{ .name = "/redo", .desc = "bring back what /undo took", .acts = true },
    .{ .name = "/rewind", .desc = "go back to an earlier message (also Esc twice)", .acts = true },
    .{ .name = "/retry", .desc = "answer the last message again, or go on with an answer that broke off", .acts = true },
    .{ .name = "/think", .desc = "how long it may think, in this chat", .arg = .optional },
    .{ .name = "/image", .desc = "attach a picture to the next message", .arg = .needed },
    .{ .name = "/video", .desc = "attach a video to the next message", .arg = .needed },
    .{ .name = "/audio", .desc = "attach a sound file to the next message", .arg = .needed },
    .{ .name = "/find", .desc = "search the project's files for text", .arg = .needed },
    .{ .name = "/save", .desc = "write the chat to a file", .arg = .needed },
    .{ .name = "/load", .desc = "read a chat from a file", .arg = .needed },
    .{ .name = "/instructions", .desc = "the AGENTS.md and CLAUDE.md files Zinc follows" },
    .{ .name = "/mcp", .desc = "MCP servers and their tools", .arg = .optional },
    .{ .name = "/superverify", .desc = "check this chat's work", .arg = .optional, .acts = true },
    .{ .name = "/recon", .desc = "gather every branch's work, merge it, clean up", .arg = .optional, .acts = true },
    .{ .name = "/feedback", .desc = "talk through a problem, then file it as a GitHub issue", .arg = .optional, .acts = true },
    .{ .name = "/hooks", .desc = "your Claude Code hooks, and the project's", .arg = .optional },
    .{ .name = "/plugins", .desc = "tools and rules of your own, and the project's", .arg = .optional },
    .{ .name = "/providers", .desc = "connect OpenRouter, ChatGPT, Ollama and others", .arg = .optional },
    .{ .name = "/system", .desc = "show or set the system prompt", .arg = .optional },
    .{ .name = "/max", .desc = "the longest answer, in tokens", .arg = .optional },
    .{ .name = "/history", .desc = "the same as /resume", .arg = .optional },
    .{ .name = "/restart", .desc = "start the new Zinc on disk, and go on with this chat", .acts = true },
    .{ .name = "/stats", .desc = "the same as /usage" },
    .{ .name = "/cost", .desc = "the same as /usage" },
    .{ .name = "/status", .desc = "the same as /usage" },
    .{ .name = "/tasks", .desc = "the same as /jobs", .arg = .optional },
    .{ .name = "/subagents", .desc = "all subagents of this chat, also those that are done" },
    .{ .name = "/continue", .desc = "the same as /retry, for an answer that was cut off", .acts = true },
    .{ .name = "/permissions", .desc = "the same as /config" },
    .{ .name = "/settings", .desc = "the same as /config" },
    .{ .name = "/export", .desc = "the same as /save", .arg = .needed },
    .{ .name = "/new", .desc = "the same as /clear", .acts = true },
    .{ .name = "/quit", .desc = "the same as /exit", .acts = true },
};

/// What may follow a command. `put`: what stands in the line for it, when that is not its name.
pub const Value = struct {
    name: []const u8,
    note: []const u8 = "",
    put: []const u8 = "",

    pub fn text(v: *const Value) []const u8 {
        return if (v.put.len > 0) v.put else v.name;
    }
};

/// Commands that are a message: the task, with what was typed after it.
pub const tasks = [_]struct { name: []const u8, desc: []const u8, text: []const u8 }{
    .{ .name = "/review", .desc = "look for real problems in the uncommitted changes", .text =
    \\Review the changes in this project that are not committed: git status, git diff, git diff --cached, and the new files. When there are none, review the last commit. Read enough around each change to judge it. Report only real problems (a bug, a case that breaks, a lost check, a security hole), the worst first: file:line, what goes wrong and when. Change nothing. When it is sound, say so in one line.
    },
    .{ .name = "/commit", .desc = "commit the changes, with a message in the project's style", .text =
    \\Commit the changes in this project. Look at git status, git diff and the last ten messages of git log. Leave out what does not belong in a commit (build output, secrets, scratch files) and name it. When the changes serve more than one purpose, make a commit for each. Write the messages in the style of the log. Do not push.
    },
    .{ .name = "/setup", .desc = "have Zinc set itself up: status line, hooks, skills, MCP servers", .text =
    \\Set Zinc up the way the user asks, after this guide. When nothing is asked below, say in a few lines what can be set up and stop. Read a file before you change it and keep what else is in it. Change only what was asked, then say what changed and whether it counts now or at the next start. Never ask for, read or write an API key or a password: for a provider, the user types /providers.
    \\- Status line: "chat": {"status": "model,speed,context,cost,folder,branch,ram,vram"} in ~/.zinc/settings.json, the parts that show, in order. It follows at once. /config does the same.
    \\- Skill (the user runs it as /NAME, or you load it when it fits): .claude/skills/NAME/SKILL.md in the project, or in ~ for every project. It starts with ---, then name: and description: lines, then ---, then the instructions. Counts at the next start.
    \\- Hook (a command that runs by itself): ~/.claude/settings.json, as in Claude Code: {"hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "..."}]}]}}. Events: SessionStart, SessionEnd, UserPromptSubmit, PreToolUse, PostToolUse, PostToolUseFailure, PreCompact, Stop. It gets JSON on stdin; exit 2 blocks. Only type "command". Counts at the next start.
    \\- MCP server (more tools): the shell commands zn mcp list, zn mcp add NAME COMMAND [ARGS], zn mcp add NAME https://..., zn mcp remove NAME. A new one needs Zinc's server started again.
    \\- What every chat should know about a project: AGENTS.md in it (/init writes one).
    \\- Provider or model: the user types /providers or /model. Other settings: /config.
    },
    .{ .name = "/init", .desc = "write an AGENTS.md: how this project is built, tested and laid out", .text =
    \\Write AGENTS.md for this project, for the agents that will work in it: what it is, how to build, run and test it, where things are, and the rules its code follows that one would not guess. Run each command before you write it down. Facts only, under 60 lines. When there is an AGENTS.md or CLAUDE.md already, improve that one.
    },
};

/// The message a task command stands for, in `a`; null: it is none.
pub fn taskOf(a: std.mem.Allocator, line: []const u8) !?[]const u8 {
    const sp = std.mem.indexOfScalar(u8, line, ' ') orelse line.len;
    const more = std.mem.trim(u8, line[sp..], " \t");
    for (tasks) |t| if (std.mem.eql(u8, t.name, line[0..sp])) return if (more.len == 0) try a.dupe(u8, t.text) else try std.fmt.allocPrint(a, "{s}\n\n{s}", .{ t.text, more });
    return null;
}

pub fn isTask(line: []const u8) bool {
    for (tasks) |t| if (std.mem.eql(u8, t.name, line[0 .. std.mem.indexOfScalar(u8, line, ' ') orelse line.len])) return true;
    return false;
}

test "a task command is its message, with what follows it" {
    const a = std.testing.allocator;
    const r = (try taskOf(a, "/review only the tests")).?;
    defer a.free(r);
    try std.testing.expect(std.mem.startsWith(u8, r, "Review the changes") and std.mem.endsWith(u8, r, "\n\nonly the tests"));
    try std.testing.expect(try taskOf(a, "/reviews") == null and try taskOf(a, "review") == null);
}

/// What may follow a command, whatever the model and the project are (offers.zig has the rest).
pub fn values(name: []const u8) []const Value {
    if (std.mem.eql(u8, name, "/think")) return &.{
        .{ .name = "auto", .note = "the model decides" },
        .{ .name = "off", .note = "answer at once" },
        .{ .name = "low", .note = "up to 512 tokens" },
        .{ .name = "medium", .note = "up to 2K" },
        .{ .name = "high", .note = "up to 8K" },
        .{ .name = "xhigh", .note = "up to 32K" },
        .{ .name = "show", .note = "keep the thinking on screen" },
        .{ .name = "hide", .note = "one line for each thought" },
    };
    if (std.mem.eql(u8, name, "/sudo")) return &.{
        .{ .name = "once", .note = "for the next message only" },
        .{ .name = "off", .note = "end it now" },
    };
    if (std.mem.eql(u8, name, "/yolo")) return &.{
        .{ .name = "on", .note = "allow everything in this chat, ask nothing" },
        .{ .name = "off", .note = "ask as the mode says again" },
    };
    if (std.mem.eql(u8, name, "/remote")) return &.{
        .{ .name = "on", .note = "show this chat on your phone or another computer" },
        .{ .name = "off", .note = "stop it" },
        .{ .name = "reset", .note = "a new sign-in secret, shown again" },
    };
    return &.{};
}

/// Names from other agents, since 2026-12-24: a skill that is called so goes before.
const lent = [_][]const u8{ "diff", "resume", "usage", "cost", "status", "jobs", "rewind", "permissions", "export" };

/// Whether /name is a command here: a skill of that name cannot be run with it.
pub fn taken(name: []const u8) bool {
    for (lent) |l| if (std.mem.eql(u8, l, name)) return false;
    var b: [80]u8 = undefined;
    const cmd = parse(std.fmt.bufPrint(&b, "/{s}", .{name}) catch return false) orelse return false;
    return cmd != .unknown;
}

/// The command that a mistyped name was meant for; null: none is near.
pub fn near(name: []const u8, skills: []const Named) ?[]const u8 {
    var best: ?[]const u8 = null;
    var least: usize = @min(3, name.len / 2 + 1); // so many letters off are too many
    for ([_][]const Named{ &list, &rest, skills }) |l| for (l) |c| {
        const n = off(name, c.name[1..]);
        if (n < least) {
            least = n;
            best = c.name;
        }
    };
    for (tasks) |c| {
        const n = off(name, c.name[1..]);
        if (n < least) {
            least = n;
            best = c.name;
        }
    }
    return best;
}

/// Letters to add, leave out, change or swap with the next to make `a` into `b`.
pub fn off(a: []const u8, b: []const u8) usize {
    const most = 24;
    if (a.len > most or b.len > most) return most;
    var d: [most + 1][most + 1]usize = undefined;
    for (0..a.len + 1) |i| for (0..b.len + 1) |j| {
        if (i == 0 or j == 0) {
            d[i][j] = i + j;
            continue;
        }
        d[i][j] = @min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + @intFromBool(a[i - 1] != b[j - 1]));
        if (i > 1 and j > 1 and a[i - 1] == b[j - 2] and a[i - 2] == b[j - 1]) d[i][j] = @min(d[i][j], d[i - 2][j - 2] + 1);
    };
    return d[a.len][b.len];
}

/// What most people need, on one screen.
pub const help =
    \\  Say what you want done. Some commands:
    \\    /plan <what>             look and plan first; nothing changes until you say so
    \\    /undo                    take back the last message and what it did to files
    \\    /clear                   a new chat; /undo brings this one back
    \\    /resume                  go on with an earlier chat
    \\    /model                   which model answers; connect others
    \\    /usage                   tokens and cost
    \\    /compact                 shorten a long chat
    \\    /btw <question>          ask something while the work goes on
    \\    /config                  settings, and what this project brings
    \\    /exit                    leave; zinc -c comes back here
    \\
    \\  keys
    \\    Shift+Tab                Auto, Plan, Manual
    \\    Esc                      stop the work; twice at rest: back to an earlier message
    \\    Shift+Enter              a new line
    \\    Ctrl+O                   open the last line of work, or fold it; a click does it too
    \\    Ctrl+S                   put away what is typed until the next message is sent, or bring it back
    \\    @file  !command          name a file; run a command yourself
    \\  / shows all commands, ? all keys, and /help all explains the rest.
;

/// "/help all": the rest of them.
pub const help_more =
    \\  the chat
    \\    /retry                   answer the last message again, or go on where the answer broke off
    \\    /rewind                  go back to one of your messages; what came after it goes, also from the files
    \\    /redo                    bring back what /undo or /rewind took
    \\    /context                 what fills the chat, and how much room is left
    \\    /copy                    copy the last answer, or a code block of it
    \\    /sudo  /sudo off         let Zinc run commands as root in this chat; end it
    \\    /yolo                    allow everything in this chat and ask nothing; type again to turn it off
    \\    /remote on|off|reset     follow this chat from your phone or another computer
    \\    /restart                 start the new Zinc on disk; this chat goes on there
    \\    /superverify             check the work of this chat, until typed again
    \\    /recon                   merge every branch's finished work and clean up
    \\    /feedback [what|send]    talk through a problem; send files its draft on GitHub
    \\    /image <file>            attach a picture (also Ctrl+V, @file.png, or its path pasted)
    \\    /video <file>            attach a video (/audio a sound file; @file.mp4 or a pasted path too)
    \\    /save  /load <file>      the chat to a file and back
    \\    //text                   a message that begins with /
    \\
    \\  the project
    \\    /diff [name]             what is different in the files since this chat began
    \\    /review  /commit  /init  look over the changes; commit them; write an AGENTS.md
    \\    /find <text>             search the files (a regex; without capitals, case does not matter)
    \\    /jobs                    what runs in the background (/jobs 1: what it printed, /jobs stop 1)
    \\    /subagents               all subagents of this chat, also those that are done; Enter looks inside
    \\    /instructions            the AGENTS.md and CLAUDE.md files Zinc follows
    \\    /memory                  what Zinc remembers for later chats: read it, change it, delete it
    \\    /skills                  what Zinc can load, and you can run as /name
    \\    /mcp  /hooks  /plugins   tool servers; your Claude Code hooks; tools and rules of your own
    \\                             (with add: the ones this project brings, too)
    \\
    \\  the model
    \\    /providers               connect OpenRouter, ChatGPT, Ollama and others
    \\    /think <how long>        auto, off, low, medium, high, xhigh or a number of tokens; show or hide
    \\    /max <tokens>            the longest answer (auto: as the context allows)
    \\    /system <text>           the system prompt (nothing: show it; -: the usual one again)
    \\    /temp /top_p /top_k /presence /frequency /repetition /seed   sampling
    \\
;

/// The key as it is called on the keyboard.
const alt = if (@import("builtin").os.tag == .macos) "Option" else "Alt";

const clip_key = if (@import("builtin").os.tag == .windows) "Alt+V" else "Ctrl+V";

/// What "?" shows while it stands alone in the line.
pub const keys = [_]Named{
    .{ .name = "Enter", .desc = "send; a setting (/yolo, /remote, /think) applies at once while Zinc works" },
    .{ .name = "Shift+Enter", .desc = "a new line (also " ++ alt ++ "+Enter, Ctrl+J, or \\ at the end)" },
    .{ .name = "Shift+Tab", .desc = "Auto, Plan, Manual" },
    .{ .name = "Esc", .desc = "stop the work; twice at rest: back to an earlier message" },
    .{ .name = "Ctrl+C", .desc = "stop, or empty the line; twice at rest: leave" },
    .{ .name = "Ctrl+O", .desc = "open the last line of work with all that it said, or fold it" },
    .{ .name = "Mouse", .desc = "a click opens a line of work or takes a choice; dragging copies; the wheel scrolls" },
    .{ .name = "Right click", .desc = "copy, open, or what is known of what is under the mouse; Ctrl+X: of the last answer" },
    .{ .name = "Tab", .desc = "at the start: into the chats over the line; Enter opens one, Esc goes back" },
    .{ .name = "Down", .desc = "into the subagents and jobs under the line; Enter shows what one does, Esc goes back" },
    .{ .name = "Ctrl+B", .desc = "send a running command to the background" },
    .{ .name = "Ctrl+R", .desc = "search what you typed before; Up and Down go through it" },
    .{ .name = "Ctrl+F", .desc = "search the chat" },
    .{ .name = "Ctrl+G", .desc = "write the message in your editor" },
    .{ .name = clip_key, .desc = "paste, also a picture" },
    .{ .name = "Ctrl+Z", .desc = "bring back what was in the line" },
    .{ .name = "Ctrl+S", .desc = "put away what is typed until the next message is sent, or bring it back" },
    .{ .name = "@file  !command", .desc = "name a file; run a command yourself, and Zinc sees what it said" },
};

/// help with its headings bold and what each line says dim, wrapped under itself.
pub fn writeHelp(w: *std.Io.Writer, what: []const u8, color: bool, width: usize) !void {
    const bold = if (color) theme.bold else "";
    const dim = if (color) theme.dim else "";
    const off_ = if (color) theme.reset else "";
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, what, "\n"), '\n');
    while (it.next()) |l| {
        if (l.len > 3 and l[2] == '/') { // no heading: where to find the rest
            try w.print("{s}{s}{s}\n", .{ dim, l, off_ });
            continue;
        }
        if (l.len < 3 or l[2] != ' ') {
            try w.print("{s}{s}{s}\n", .{ if (l.len > 0) bold else "", l, if (l.len > 0) off_ else "" });
            continue;
        }
        const at = if (l[4] == ' ') help_col else if (l.len > help_col and l[help_col - 1] == ' ') help_col else if (std.mem.lastIndexOf(u8, l, "   ")) |i| i + 3 else l.len;
        try w.print("{s}{s}", .{ l[0..at], dim });
        var col = at;
        var first = true;
        var words = std.mem.tokenizeScalar(u8, l[at..], ' ');
        while (words.next()) |x| {
            if (!first and col + 1 + x.len > @max(width, help_col + 20)) {
                try w.writeByte('\n');
                try w.splatByteAll(' ', help_col);
                col = help_col;
            } else if (!first) {
                try w.writeByte(' ');
                col += 1;
            }
            try w.writeAll(x);
            col += x.len;
            first = false;
        }
        try w.print("{s}\n", .{off_});
    }
}
const help_col = 29;

/// The command after a "!", for the user's shell: one line, and no picture's Markdown.
pub fn own(line: []const u8) ?[]const u8 {
    if (line.len < 2 or line[0] != '!' or line[1] == '[' or line[1] == '!' or std.mem.indexOfScalar(u8, line, '\n') != null) return null;
    const cmd = std.mem.trim(u8, line[1..], " \t");
    return if (cmd.len > 0) cmd else null;
}

test "a line after ! is a command, a pasted text is not" {
    try std.testing.expectEqualStrings("git status", own("! git status").?);
    for ([_][]const u8{ "!", "! ", "!!", "![a](b.png)", "!rm x\nmore", "wow!" }) |l| try std.testing.expect(own(l) == null);
}

/// Null when `line` is a message (`//x` is the message `/x`).
pub fn parse(line: []const u8) ?Cmd {
    const t = std.mem.trim(u8, line, " \t\r\n");
    if (t.len < 2 or t[0] != '/' or t[1] == '/') return null;
    const sp = std.mem.indexOfAny(u8, t, " \t") orelse t.len;
    const name = t[1..sp];
    if (std.mem.indexOfScalar(u8, name, '/') != null) return null; // a path
    const arg = std.mem.trim(u8, t[sp..], " \t");
    const eq = struct {
        fn f(a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    }.f;
    if (eq(name, "help") or eq(name, "?")) return .{ .help = arg };
    if (eq(name, "clear") or eq(name, "new")) return .clear;
    if (eq(name, "system")) return .{ .system = arg };
    if (eq(name, "think")) {
        if (arg.len == 0) return .{ .think = null };
        if (eq(arg, "show")) return .{ .think = .show };
        if (eq(arg, "hide")) return .{ .think = .hide };
        return .{ .think = .{ .level = think_level.parse(arg) orelse return .{ .bad = "/think auto|off|low|medium|high|xhigh|<tokens>|show|hide" } } };
    }
    if (eq(name, "temp")) return .{ .temp = num(f32, arg, 0, 5) orelse return .{ .bad = "/temp <0..5>" } };
    if (eq(name, "top_p")) return .{ .top_p = num(f32, arg, 0, 1) orelse return .{ .bad = "/top_p <0..1>" } };
    if (eq(name, "top_k")) return .{ .top_k = num(u32, arg, 0, 1 << 20) orelse return .{ .bad = "/top_k <n> (0: off)" } };
    if (eq(name, "presence")) return .{ .presence = num(f32, arg, -2, 2) orelse return .{ .bad = "/presence <-2..2>" } };
    if (eq(name, "frequency")) return .{ .frequency = num(f32, arg, -2, 2) orelse return .{ .bad = "/frequency <-2..2>" } };
    if (eq(name, "repetition")) return .{ .repetition = num(f32, arg, 0, 2) orelse return .{ .bad = "/repetition <0..2> (1: off)" } };
    if (eq(name, "seed")) {
        if (eq(arg, "random") or eq(arg, "off")) return .{ .seed = null };
        return .{ .seed = num(u64, arg, 0, std.math.maxInt(u64)) orelse return .{ .bad = "/seed <n>|random" } };
    }
    if (eq(name, "max")) return .{ .max = if (arg.len == 0) null else if (eq(arg, "auto")) 0 else num(usize, arg, 1, 1 << 24) orelse return .{ .bad = "/max <tokens>|auto" } };
    if (eq(name, "continue")) return .cont;
    if (eq(name, "image") or eq(name, "video") or eq(name, "audio")) return if (arg.len > 0) .{ .image = arg } else .{ .bad = "/image <path to a picture, video or audio file>" };
    if (eq(name, "save") or eq(name, "export")) return if (arg.len > 0) .{ .save = arg } else .{ .bad = "/save <file>" };
    if (eq(name, "load")) return if (arg.len > 0) .{ .load = arg } else .{ .bad = "/load <file>" };
    if (eq(name, "usage") or eq(name, "stats") or eq(name, "cost") or eq(name, "status")) return .stats;
    if (eq(name, "retry") or eq(name, "regen")) return .retry;
    if (eq(name, "undo")) return .undo;
    if (eq(name, "rewind")) return .rewind;
    if (eq(name, "diff")) return .{ .diff = arg };
    if (eq(name, "plan")) return .{ .plan = arg };
    if (eq(name, "sudo")) return .{ .sudo = arg };
    if (eq(name, "yolo")) return .{ .yolo = arg };
    if (eq(name, "redo")) return .redo;
    if (eq(name, "model") or eq(name, "models")) return .{ .model = arg };
    if (eq(name, "providers") or eq(name, "connect") or eq(name, "login")) return .{ .providers = arg };
    if (eq(name, "resume") or eq(name, "history")) return .{ .history = arg };
    if (eq(name, "instructions")) return .instructions;
    if (eq(name, "memory") or eq(name, "memories")) return .memory;
    if (eq(name, "copy")) return .copy;
    if (eq(name, "btw")) return .{ .bad = "/btw <question>, in a chat with a server" }; // the box takes it before this
    if (eq(name, "compact")) return .{ .compact = arg };
    if (eq(name, "context")) return .context;
    if (eq(name, "superverify")) return .{ .superverify = arg };
    if (eq(name, "recon")) return .{ .recon = arg };
    if (eq(name, "feedback")) return .{ .feedback = arg };
    if (eq(name, "config") or eq(name, "settings") or eq(name, "permissions")) return .config;
    if (eq(name, "remote")) return .{ .remote = arg };
    if (eq(name, "restart")) return .restart;
    if (eq(name, "skills")) return .skills;
    if (eq(name, "mcp")) return .{ .mcp = arg };
    if (eq(name, "hooks")) return .{ .hooks = arg };
    if (eq(name, "plugins")) return .{ .plugins = arg };
    if (eq(name, "jobs") or eq(name, "tasks")) return .{ .tasks = arg };
    if (eq(name, "find")) return if (arg.len > 0) .{ .find = arg } else .{ .bad = "/find TEXT" };
    if (eq(name, "subagents") or eq(name, "agents")) return .subagents;
    if (eq(name, "exit") or eq(name, "quit") or eq(name, "q")) return .exit;
    return .{ .unknown = name };
}

fn num(comptime T: type, s: []const u8, lo: T, hi: T) ?T {
    const v = switch (@typeInfo(T)) {
        .float => std.fmt.parseFloat(T, s) catch return null,
        else => std.fmt.parseInt(T, s, 10) catch return null,
    };
    if (!(v >= lo and v <= hi)) return null; // false for NaN too
    return v;
}

test "every command in the lists is one, with what it asks for, and is explained once" {
    const all = help ++ help_more;
    for ([_][]const Named{ &list, &rest }) |l| for (l) |c| {
        errdefer std.debug.print("{s}\n", .{c.name});
        const p = parse(c.name).?;
        try std.testing.expect(c.desc.len > 0 and p != .unknown and (p == .bad) == (c.arg == .needed));
        if (std.mem.startsWith(u8, c.desc, "the same as ")) {
            const other = c.desc[12 .. std.mem.indexOfAny(u8, c.desc, ",:") orelse c.desc.len];
            if (c.arg != .needed and !std.mem.eql(u8, c.name, "/continue") and !std.mem.eql(u8, c.name, "/providers")) try std.testing.expectEqual(std.meta.activeTag(parse(other).?), std.meta.activeTag(p));
            continue;
        }
        try std.testing.expect(std.mem.indexOf(u8, all, c.name) != null);
    };
    for (values("/think")) |v| {
        var b: [32]u8 = undefined;
        try std.testing.expect(parse(try std.fmt.bufPrint(&b, "/think {s}", .{v.name})).? == .think);
    }
    var rows = std.mem.count(u8, help, "\n");
    rows += 4; // the line, its rules and where you are
    try std.testing.expect(rows <= 24); // it shows whole in the smallest usual window
}

test "every command that a text of the chat names is one" {
    inline for (.{ "../repl.zig", "../saved_chats/saved.zig", "../saved_chats/shorten.zig", "../loop.zig", "tasks.zig", "../extensions/mcp.zig", "../who_answers/who.zig", "../who_answers/models.zig", "../who_answers/providers.zig", "../extensions/hooks.zig", "../saved_chats/takeback.zig", "prefs.zig", "../extensions/brings.zig", "diff.zig", "setting.zig", "context_view.zig", "../extensions/skills.zig", "../who_answers/remote.zig", "../../other_ai_providers/connection/conn.zig", "../../commands/chat/chat.zig", "../../../server/api/status/friendly_err.zig" }) |f| {
        const s = @embedFile(f);
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, s, i, " /")) |k| {
            i = k + 2;
            var e = i;
            while (e < s.len and (std.ascii.isLower(s[e]) or s[e] == '_')) e += 1;
            const from = std.mem.lastIndexOfScalar(u8, s[0..k], '\n') orelse 0;
            if (e - i < 3 or std.mem.count(u8, s[from..k], "\"") % 2 == 0 or std.mem.indexOf(u8, s[from..k], "//") != null) continue; // only in a text
            if (e < s.len and (s[e] == '/' or s[e] == '-' or std.ascii.isUpper(s[e]))) continue; // a path
            const name = s[i..e];
            if (std.mem.eql(u8, name, "name") or std.mem.eql(u8, name, "tmp") or std.mem.eql(u8, name, "tdd") or std.mem.eql(u8, name, "homework") or std.mem.eql(u8, name, "usr")) continue; // (the last ones are skills and a folder in tests)
            errdefer std.debug.print("{s}: /{s}\n", .{ f, name });
            try std.testing.expect(parse(s[k + 1 .. e]).? != .unknown or isTask(s[k + 1 .. e]));
        }
    }
}

test "parsing commands and messages" {
    try std.testing.expect(parse("hello") == null);
    try std.testing.expect(parse("//etc/passwd") == null);
    try std.testing.expect(parse("/home/me/a.py does not start") == null);
    try std.testing.expectEqual(@as(f32, 0.7), parse("/temp 0.7").?.temp);
    try std.testing.expect(parse("/temp hot").? == .bad);
    try std.testing.expectEqual(@as(usize, 512), parse(" /think low ").?.think.?.level.tokens);
    try std.testing.expectEqual(@as(usize, 3000), parse("/think 3000").?.think.?.level.tokens);
    try std.testing.expect(parse("/think show").?.think.? == .show);
    try std.testing.expect(parse("/think lots").? == .bad);
    try std.testing.expectEqual(@as(?usize, 0), parse("/max auto").?.max);
    try std.testing.expectEqual(@as(?usize, null), parse("/max").?.max);
    try std.testing.expect(parse("/continue").? == .cont);
    try std.testing.expectEqualStrings("", parse("/yolo").?.yolo);
    try std.testing.expectEqualStrings("off", parse("/yolo off").?.yolo);
    try std.testing.expectEqualStrings("on", parse(" /yolo on ").?.yolo);
    try std.testing.expectEqualStrings("be brief", parse("/system   be brief").?.system);
    try std.testing.expectEqual(@as(?u64, 42), parse("/seed 42").?.seed);
    try std.testing.expectEqual(@as(?u64, null), parse("/seed random").?.seed);
    try std.testing.expectEqualStrings("a b.png", parse("/image a b.png").?.image);
    try std.testing.expect(parse("/image").? == .bad);
    try std.testing.expectEqualStrings("frobnicate", parse("/frobnicate").?.unknown);
    try std.testing.expect(parse("/exit").? == .exit);
}

test "NaN is not a valid sampling value" {
    try std.testing.expect(parse("/temp nan").? == .bad);
    try std.testing.expect(parse("/temp inf").? == .bad);
    try std.testing.expectEqual(@as(f32, 0.7), parse("/temp 0.7").?.temp);
}
