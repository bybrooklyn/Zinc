//! Slash commands: what they are, and parsing.
const std = @import("std");
const theme = @import("theme.zig");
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
    model: []const u8, // empty: pick one; else part of its name
    providers: []const u8, // empty: list; else one to add
    history: []const u8, // empty: list; N or an id: continue it
    instructions,
    config,
    copy,
    plan: []const u8, // empty: on or off; else on, and this is what to plan
    compact: []const u8, // what to keep above all
    context,
    skills,
    hooks: []const u8, // empty: list; add: the project's
    plugins: []const u8, // empty: list; add: the project's
    tasks: []const u8, // empty: list; N: its output; stop N
    mcp: []const u8, // empty: list; NAME: its tools; add [NAME]: the project's
    find: []const u8, // search the project's files for it
    exit,
    /// carry on with a reply cut at its budget
    cont,
    /// a malformed or unknown command, with what to say
    bad: []const u8,
};

pub const Arg = enum { none, optional, needed };
/// `skills.zig` lists its own in this shape too. `acts`: it changes the chat, the files or git, or
/// sets the model to work; the menu wants it named (menu.zig).
pub const Named = struct { name: []const u8, desc: []const u8, arg: Arg = .none, acts: bool = false };

/// What a "/" shows (menu.zig), the most used first. The sampling ones only stand in /help.
pub const list = [_]Named{
    .{ .name = "/plan", .desc = "look and plan first, change nothing", .arg = .optional },
    .{ .name = "/undo", .desc = "take back the last exchange and what it did to files, or /clear", .acts = true },
    .{ .name = "/redo", .desc = "bring back what /undo took", .acts = true },
    .{ .name = "/clear", .desc = "start a new conversation", .acts = true },
    .{ .name = "/history", .desc = "go on with an earlier conversation", .arg = .optional },
    .{ .name = "/compact", .desc = "make room: a summary stands for the conversation", .arg = .optional, .acts = true },
    .{ .name = "/context", .desc = "what fills the context, and how much room is left" },
    .{ .name = "/btw", .desc = "a quick question beside the work, not kept", .arg = .needed },
    .{ .name = "/copy", .desc = "copy the last answer, or a code block of it" },
    .{ .name = "/config", .desc = "settings: start mode, thinking, notifications" },
    .{ .name = "/think", .desc = "how long it may think", .arg = .optional },
    .{ .name = "/image", .desc = "attach a picture to the next message", .arg = .needed },
    .{ .name = "/retry", .desc = "answer the last message again", .acts = true },
    .{ .name = "/model", .desc = "which model answers, and which providers are connected", .arg = .optional },
    .{ .name = "/providers", .desc = "the same screen: connect OpenRouter, ChatGPT, Ollama and others", .arg = .optional },
    .{ .name = "/help", .desc = "every command and key" },
    .{ .name = "/stats", .desc = "speed and token counts" },
    .{ .name = "/instructions", .desc = "the AGENTS.md and CLAUDE.md files it follows" },
    .{ .name = "/system", .desc = "show or set the system prompt", .arg = .optional },
    .{ .name = "/continue", .desc = "go on with a reply that was cut", .acts = true },
    .{ .name = "/save", .desc = "write the conversation to a file", .arg = .needed },
    .{ .name = "/load", .desc = "read a conversation from a file", .arg = .needed },
    .{ .name = "/max", .desc = "the longest answer, in tokens", .arg = .optional },
    .{ .name = "/exit", .desc = "quit", .acts = true },
    .{ .name = "/skills", .desc = "the skills this chat can load, or you run as /name" },
    .{ .name = "/mcp", .desc = "MCP servers and their tools", .arg = .optional },
    .{ .name = "/hooks", .desc = "your Claude Code hooks, and the project's", .arg = .optional },
    .{ .name = "/plugins", .desc = "tools and rules of your own, and the project's", .arg = .optional },
    .{ .name = "/tasks", .desc = "what runs in the background (ctrl+b sends a command there)", .arg = .optional },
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

pub const help = helpOn(@import("builtin").os.tag == .macos);

fn helpOn(comptime mac: bool) []const u8 {
    return
    \\  the chat
    \\    /clear                   start a new conversation
    \\    /history [N]             earlier conversations; N goes on with one
    \\    /retry  /continue        answer the last message again; go on with a reply that was cut
    \\    /btw <question>          a quick question beside the work, also while it goes on; not kept
    \\    /image <path>            attach a picture (also Ctrl+V, @file.png, or its path pasted)
    \\    /copy                    copy the last answer, or a code block of it
    \\    /compact [what to keep]  make room: a summary stands for the conversation (it also comes by itself)
    \\    /context                 what fills the context, the largest pieces of it, and how much room is left
    \\
    \\  the project
    \\    /plan [what]             look and plan first; nothing changes until you start it
    \\    /undo  /redo             take back the last exchange and what it did to files; bring it back
    \\    /find <text>             search the files (a regex; without capitals, case does not matter)
    \\    /review  /commit  /init  look over the changes; commit them; write an AGENTS.md
    \\    /instructions            the AGENTS.md and CLAUDE.md files it follows
    \\    /skills  /mcp [NAME]     what it can load; tool servers (/mcp add: the ones in .mcp.json)
    \\    /hooks                   your Claude Code hooks (/hooks add: the project's too)
    \\    /plugins                 tools and rules of your own (/plugins add: the project's too)
    \\    /tasks                   what runs in the background (/tasks 1: its output, /tasks stop 1)
    \\
    \\  settings
    \\    /config                  start mode, thinking, notifications
    \\    /think <how long>        auto, off, low, medium, high, xhigh or a number of tokens; show or hide
    \\    /model [name]            which model answers
    \\    /providers               the same screen: connect OpenRouter, ChatGPT, Ollama and others
    \\    /stats                   speed, tokens and cost
    \\    /system <text>           the system prompt (nothing: show it; -: the usual one again)
    \\    /max <tokens>            the longest answer (auto: as the context allows)
    \\    /save  /load <file>      the conversation to a file and back
    \\    /temp /top_p /top_k /presence /frequency /repetition /seed   sampling
    \\
    \\  keys
    \\    Shift+Enter              a new line (also
    ++ (if (mac) " Option" else " Alt") ++
        \\+Enter, Ctrl+J, or \ at the end)
        \\    Shift+Tab                Auto, Plan, Manual
        \\    Esc                      stop the reply, or clear the line; Ctrl+C twice leaves
        \\    Ctrl+O                   opens the last line of work with all that it said, and folds it
        \\    Mouse                    a click opens a line of work or takes a choice, dragging copies, the wheel scrolls
        \\    Ctrl+G                   write the message in your editor ($EDITOR)
        \\    Ctrl+F                   the whole chat in your pager, to search it
        \\    Ctrl+R                   search what you typed before; Up and Down go through it
        \\    Ctrl+Z  Ctrl+Y           take back an edit; put back what Ctrl+U, K or W cut
        \\    @file  !command          name a file; run a command yourself, and Zinc sees what it said
        \\    //text                   a message that begins with /
        \\
    ;
}

/// help with its headings bold and what each line says dim, wrapped under itself.
pub fn writeHelp(w: *std.Io.Writer, color: bool, width: usize) !void {
    const bold = if (color) theme.bold else "";
    const dim = if (color) theme.dim else "";
    const off = if (color) theme.reset else "";
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, help, "\n"), '\n');
    while (it.next()) |l| {
        if (l.len < 3 or l[2] != ' ') {
            try w.print("{s}{s}{s}\n", .{ if (l.len > 0) bold else "", l, if (l.len > 0) off else "" });
            continue;
        }
        const at = if (l.len > help_col and l[help_col - 1] == ' ') help_col else if (std.mem.lastIndexOf(u8, l, "   ")) |i| i + 3 else l.len;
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
        try w.print("{s}\n", .{off});
    }
}
const help_col = 29;

test "help: nothing is lost, and what a line says wraps under itself" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeHelp(&out.writer, false, 200);
    try std.testing.expectEqualStrings(help, out.written());
    // a Mac's keyboard says Option
    try std.testing.expect(std.mem.indexOf(u8, comptime helpOn(true), "(also Option+Enter, Ctrl+J,") != null and std.mem.indexOf(u8, comptime helpOn(false), "(also Alt+Enter, Ctrl+J,") != null);
    out.clearRetainingCapacity();
    try writeHelp(&out.writer, false, 80);
    var it = std.mem.splitScalar(u8, out.written(), '\n');
    while (it.next()) |l| try std.testing.expect(l.len <= 80);
    var a = std.mem.tokenizeAny(u8, help, " \n");
    var b = std.mem.tokenizeAny(u8, out.written(), " \n");
    while (a.next()) |x| try std.testing.expectEqualStrings(x, b.next().?);
}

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
    if (eq(name, "model") or eq(name, "models")) return .{ .model = arg };
    if (eq(name, "providers") or eq(name, "connect") or eq(name, "login")) return .{ .providers = arg };
    if (eq(name, "history")) return .{ .history = arg };
    if (eq(name, "instructions")) return .instructions;
    if (eq(name, "copy")) return .copy;
    if (eq(name, "btw")) return .{ .bad = "/btw <question>, in a chat with a server" }; // the box takes it before this
    if (eq(name, "compact")) return .{ .compact = arg };
    if (eq(name, "context")) return .context;
    if (eq(name, "config") or eq(name, "settings")) return .config;
    if (eq(name, "skills")) return .skills;
    if (eq(name, "mcp")) return .{ .mcp = arg };
    if (eq(name, "hooks")) return .{ .hooks = arg };
    if (eq(name, "plugins")) return .{ .plugins = arg };
    if (eq(name, "tasks")) return .{ .tasks = arg };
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
        try std.testing.expect(std.mem.indexOf(u8, help, c.name) != null or std.mem.eql(u8, c.name, "/help") or std.mem.eql(u8, c.name, "/exit"));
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
