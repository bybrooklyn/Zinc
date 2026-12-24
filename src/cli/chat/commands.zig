//! Slash commands: what they are, and parsing.
const std = @import("std");
const think_level = @import("../../tok/think_level.zig");

pub const Think = union(enum) { show, hide, level: think_level.Level };

pub const Cmd = union(enum) {
    help,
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
    model,
    history: []const u8, // empty: list; N or an id: continue it
    instructions,
    config,
    copy,
    plan: []const u8, // empty: on or off; else on, and this is what to plan
    compact: []const u8, // what to keep above all
    skills,
    mcp: []const u8, // empty: list; NAME: its tools; add [NAME]: the project's
    find: []const u8, // search the project's files for it
    exit,
    /// carry on with a reply cut at its budget
    cont,
    /// a malformed or unknown command, with what to say
    bad: []const u8,
};

pub const Arg = enum { none, optional, needed };
/// `skills.zig` lists its own in this shape too.
pub const Named = struct { name: []const u8, desc: []const u8, arg: Arg = .none };

/// What a "/" shows (menu.zig), the most used first.
pub const list = [_]Named{
    .{ .name = "/clear", .desc = "start a new conversation" },
    .{ .name = "/undo", .desc = "take back the last exchange and what it did to files, or /clear" },
    .{ .name = "/redo", .desc = "bring back what /undo took" },
    .{ .name = "/history", .desc = "go on with an earlier conversation", .arg = .optional },
    .{ .name = "/compact", .desc = "make room: a summary stands for the conversation", .arg = .optional },
    .{ .name = "/plan", .desc = "look and plan first, change nothing", .arg = .optional },
    .{ .name = "/btw", .desc = "a quick question beside the work, not kept", .arg = .needed },
    .{ .name = "/copy", .desc = "copy the last answer, or a code block of it" },
    .{ .name = "/config", .desc = "settings: start mode, thinking, notifications" },
    .{ .name = "/think", .desc = "how long it may think", .arg = .optional },
    .{ .name = "/image", .desc = "attach a picture to the next message", .arg = .needed },
    .{ .name = "/retry", .desc = "answer the last message again" },
    .{ .name = "/model", .desc = "the model, its context and where it runs" },
    .{ .name = "/help", .desc = "every command and key" },
    .{ .name = "/stats", .desc = "speed and token counts" },
    .{ .name = "/instructions", .desc = "the AGENTS.md and CLAUDE.md files it follows" },
    .{ .name = "/system", .desc = "show or set the system prompt", .arg = .optional },
    .{ .name = "/continue", .desc = "go on with a reply that was cut" },
    .{ .name = "/save", .desc = "write the conversation to a file", .arg = .needed },
    .{ .name = "/load", .desc = "read a conversation from a file", .arg = .needed },
    .{ .name = "/max", .desc = "the longest answer, in tokens", .arg = .optional },
    .{ .name = "/temp", .desc = "sampling temperature", .arg = .needed },
    .{ .name = "/top_p", .desc = "sampling: top-p", .arg = .needed },
    .{ .name = "/top_k", .desc = "sampling: top-k", .arg = .needed },
    .{ .name = "/presence", .desc = "sampling: presence penalty", .arg = .needed },
    .{ .name = "/frequency", .desc = "sampling: frequency penalty", .arg = .needed },
    .{ .name = "/repetition", .desc = "sampling: repetition penalty", .arg = .needed },
    .{ .name = "/seed", .desc = "sampling: a fixed seed, or random", .arg = .needed },
    .{ .name = "/exit", .desc = "quit" },
    .{ .name = "/skills", .desc = "the skills this chat can load, or you run as /name" },
    .{ .name = "/mcp", .desc = "MCP servers and their tools", .arg = .optional },
    .{ .name = "/find", .desc = "search the project's files for text", .arg = .needed },
};

const Value = struct { name: []const u8, note: []const u8 };

/// Commands that are a message: the task, with what was typed after it.
pub const tasks = [_]struct { name: []const u8, desc: []const u8, text: []const u8 }{
    .{ .name = "/review", .desc = "look for real problems in the uncommitted changes", .text =
    \\Review the changes in this project that are not committed: git status, git diff, git diff --cached, and the new files. When there are none, review the last commit. Read enough around each change to judge it. Report only real problems (a bug, a case that breaks, a lost check, a security hole), the worst first: file:line, what goes wrong and when. Change nothing. When it is sound, say so in one line.
    },
    .{ .name = "/commit", .desc = "commit the changes, with a message in the project's style", .text =
    \\Commit the changes in this project. Look at git status, git diff and the last ten messages of git log. Leave out what does not belong in a commit (build output, secrets, scratch files) and name it. When the changes serve more than one purpose, make a commit for each. Write the messages in the style of the log. Do not push.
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

/// What may follow a command, for the menu.
pub fn values(name: []const u8) []const Value {
    if (std.mem.eql(u8, name, "/think")) return &.{
        .{ .name = "auto", .note = "by the message" },
        .{ .name = "off", .note = "answer at once" },
        .{ .name = "low", .note = "up to 512 tokens" },
        .{ .name = "medium", .note = "up to 2K" },
        .{ .name = "high", .note = "up to 8K" },
        .{ .name = "xhigh", .note = "up to 32K" },
        .{ .name = "show", .note = "keep the thinking on screen" },
        .{ .name = "hide", .note = "one line for each thought" },
    };
    return &.{};
}

const unknown = "unknown command; /help lists them";

/// Whether /name is a command here: a skill of that name cannot be run with it.
pub fn taken(name: []const u8) bool {
    var b: [80]u8 = undefined;
    const cmd = parse(std.fmt.bufPrint(&b, "/{s}", .{name}) catch return false) orelse return false;
    return !isUnknown(cmd);
}

/// Not a command: a skill, or a mistake.
pub fn isUnknown(cmd: Cmd) bool {
    return cmd == .bad and std.mem.eql(u8, cmd.bad, unknown);
}

pub const help =
    \\  /help                 this list
    \\  /clear                start a new conversation
    \\  /system <text>        set the system prompt (no text: show it; /system - drops it)
    \\  /think auto|off|low|medium|high|xhigh|N   thinking budget in tokens (low 512,
    \\                        medium 2K, high 8K, xhigh 32K; auto: by the message)
    \\  /think show|hide      the thinking as it streams, or one summary line
    \\  /temp <t>  /top_p <p>  /top_k <k>   sampling (temp 0: greedy)
    \\  /presence <p>  /frequency <p>  /repetition <r>   anti-repetition penalties
    \\                        (presence/frequency -2..2, repetition 0..2, 1: off)
    \\  /seed <n>|random      seed each reply (random: fresh entropy)
    \\  /max <tokens>|auto    answer length limit (auto: 32K or more, as the context allows)
    \\  /continue             carry on with a reply cut at /max (or type: continue)
    \\  /image <path>         attach a PNG, JPEG or WebP to the next message (or paste
    \\                        its path, type @file.png, or Ctrl+V a picture)
    \\  /save <file>  /load <file>   conversation as JSON (an OpenAI chat request)
    \\  /stats                last reply and session counters
    \\  /retry                sample the last reply again
    \\  /undo                 take back the last exchange, and what it and its commands did to files;
    \\                        after /clear: the conversation comes back
    \\  /redo                 bring back what /undo took, until you go on
    \\  /compact [what to keep]   a summary by the model stands for the conversation; it also comes
    \\                        by itself when the context is four fifths full
    \\  /plan [what]          plan mode: it looks, asks and plans, and changes nothing until you start it
    \\  /btw <question>       a quick question beside the work, also while it goes on; not kept
    \\  /copy                 the last answer or one of its code blocks, to the clipboard
    \\  /config               settings: start mode, thinking, notifications
    \\  /model info           model, experts, placement, context
    \\  /history [N|id]       saved conversations; N or an id continues one
    \\  /instructions         the AGENTS.md/CLAUDE.md files loaded at start (docs/16)
    \\  /review  /commit  /init   tasks: review the uncommitted changes, commit them, write AGENTS.md
    \\  /skills               the skills found at start; /name arguments runs one
    \\  /find TEXT            search the project's files (a regex; no capital: case does not matter)
    \\  /mcp [NAME]           MCP servers, or one's tools; /mcp add takes the project's .mcp.json
    \\  /exit                 quit (also Ctrl+D)
    \\  keys: Shift+Enter, Alt+Enter, Ctrl+J or a trailing \ for a new line; Ctrl+C or Esc stops a reply
    \\        or clears the line (Ctrl+C twice on an empty one quits); Shift+Tab: Auto, Plan, Manual;
    \\        Up/Down history, Ctrl+R searches it, Ctrl+O shows a step in full;
    \\        / lists the commands and @ the files: arrows choose, Enter or Tab takes one;
    \\        !command runs it in your shell and shows Zinc what it said;
    \\        Ctrl+Z takes back an edit, Ctrl+Y puts back what Ctrl+U, K or W cut;
    \\        //text sends a line starting with /
    \\
;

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
    if (eq(name, "help") or eq(name, "?")) return .help;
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
    if (eq(name, "image")) return if (arg.len > 0) .{ .image = arg } else .{ .bad = "/image <path to a PNG, JPEG or WebP>" };
    if (eq(name, "save")) return if (arg.len > 0) .{ .save = arg } else .{ .bad = "/save <file>" };
    if (eq(name, "load")) return if (arg.len > 0) .{ .load = arg } else .{ .bad = "/load <file>" };
    if (eq(name, "stats")) return .stats;
    if (eq(name, "retry") or eq(name, "regen")) return .retry;
    if (eq(name, "undo")) return .undo;
    if (eq(name, "plan")) return .{ .plan = arg };
    if (eq(name, "redo")) return .redo;
    if (eq(name, "model")) return .model;
    if (eq(name, "history")) return .{ .history = arg };
    if (eq(name, "instructions")) return .instructions;
    if (eq(name, "copy")) return .copy;
    if (eq(name, "btw")) return .{ .bad = "/btw <question>, in a chat with a server" }; // the box takes it before this
    if (eq(name, "compact")) return .{ .compact = arg };
    if (eq(name, "config") or eq(name, "settings")) return .config;
    if (eq(name, "skills")) return .skills;
    if (eq(name, "mcp")) return .{ .mcp = arg };
    if (eq(name, "find")) return if (arg.len > 0) .{ .find = arg } else .{ .bad = "/find TEXT" };
    if (eq(name, "exit") or eq(name, "quit") or eq(name, "q")) return .exit;
    return .{ .bad = unknown };
}

fn num(comptime T: type, s: []const u8, lo: T, hi: T) ?T {
    const v = switch (@typeInfo(T)) {
        .float => std.fmt.parseFloat(T, s) catch return null,
        else => std.fmt.parseInt(T, s, 10) catch return null,
    };
    if (!(v >= lo and v <= hi)) return null; // false for NaN too
    return v;
}

test "every command in the list is one, with what it asks for" {
    for (list) |c| {
        const p = parse(c.name).?;
        try std.testing.expect(c.desc.len > 0 and (p == .bad) == (c.arg == .needed));
    }
    for (values("/think")) |v| {
        var b: [32]u8 = undefined;
        try std.testing.expect(parse(try std.fmt.bufPrint(&b, "/think {s}", .{v.name})).? == .think);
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
    try std.testing.expectEqualStrings("be brief", parse("/system   be brief").?.system);
    try std.testing.expectEqual(@as(?u64, 42), parse("/seed 42").?.seed);
    try std.testing.expectEqual(@as(?u64, null), parse("/seed random").?.seed);
    try std.testing.expectEqualStrings("a b.png", parse("/image a b.png").?.image);
    try std.testing.expect(parse("/image").? == .bad);
    try std.testing.expect(parse("/frobnicate").? == .bad);
    try std.testing.expect(parse("/exit").? == .exit);
}

test "NaN is not a valid sampling value" {
    try std.testing.expect(parse("/temp nan").? == .bad);
    try std.testing.expect(parse("/temp inf").? == .bad);
    try std.testing.expectEqual(@as(f32, 0.7), parse("/temp 0.7").?.temp);
}
