//! What Zinc tells the model about itself and the work, ahead of the user's own instructions. Two
//! texts with the same facts. Zinc's own model is small: it gets each rule where the runs of
//! 24 December 2026 showed that it needs one, and the tools once more in the order of use. A
//! provider's large model gets only what it cannot know or read in the tools' descriptions.
//! What differs from folder to folder stands behind Zinc's text for its own model (`here`), in a
//! system message of its own: the server keeps the state at the end of what comes before, on the
//! disk too, and no folder has it read again. In a project no path stands even there: the model
//! put the folder's into its commands.
const std = @import("std");
const Allocator = std.mem.Allocator;
const os = @import("builtin").os.tag;

pub const With = struct {
    run: bool, // there is run_command
    why: []const u8 = "", // why there is none
    place: ?[]const u8 = null, // the folder is no project: what is so there (ground.zig)
    user: bool = false, // somebody is there to be asked
    far: bool = false, // a provider's model
    whole: bool = false, // --whole-machine
    day: ?Day = null, // when the chat began, for a provider's model
};

/// As localtime has it: weekday from Sunday 0, month from January 0.
pub const Day = struct { weekday: u8, day: u8, month: u8, year: u16 };

/// How it begins: 1.1.3 stored it as the user's own system text (saved.zig).
pub const opening = "You are Zinc, a coding agent in the user's terminal.";

/// How the chat's own part of the text for Zinc's own model begins: from here on it is another in
/// each folder. Such a text goes to the server as two messages (split).
const here = "\n\nHere:\nYou are in ";

/// `s` cut there: Zinc's text, and the chat's own part ("" when there is none).
pub fn split(s: []const u8) [2][]const u8 {
    if (!std.mem.startsWith(u8, s, opening)) return .{ s, "" };
    const at = std.mem.indexOf(u8, s, here) orelse return .{ s, "" };
    return .{ s[0..at], s[at + 2 ..] };
}

/// Where the chat is, the first of its own part: it follows `system` for Zinc's own model.
pub fn place(a: Allocator, w: With) ![]const u8 {
    if (w.place) |p| if (std.mem.startsWith(u8, p, "You are in ")) return std.fmt.allocPrint(a, "Here:\n{s}", .{p});
    return std.fmt.allocPrint(a, "{s}the project's folder. Write every path from there, like src/a.zig{s}.", .{ here[2..], if (w.run) ", and never cd to it" else "" });
}

pub fn system(a: Allocator, w: With) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, opening);
    if (w.place == null and w.far) try out.appendSlice(a, " You are in the project's folder, and paths go from there.");
    // first of all, or it looks for the fault: a chat of 24 December spent its steps on that
    if (!w.run) {
        const why = std.mem.trimEnd(u8, w.why, ". ");
        try out.print(a, "\n\nNo commands can run in this chat, so there is no tool for them.{s}{s}{s} It is set up like this: there is no fault to look for. You cannot build, test, start a program or use git, whatever other instructions say. Read, search and edit; check a change by reading it again; and at the end name the commands that the user should run, and say that nothing was run.", .{ if (why.len > 0) " " else "", why, if (why.len > 0) "." else "" });
    }
    if (w.far) if (w.place) |p| try out.print(a, "\n\n{s}", .{p});
    try out.print(a, "\n\nA question gets an answer, not a change. A task gets done: go on until {s}, and do not ask leave for what was plainly asked.", .{if (w.run) "it works" else "all of it is written"});
    if (w.far) {
        try out.appendSlice(a, far_facts);
        try out.appendSlice(a, if (w.whole) whole_run else if (w.run) far_run else "\n- Never search for tokens or keys, and never ask for one in the chat.");
        try out.appendSlice(a, far_talk);
        // once, for all of the chat: a word that changes later costs it its cache, and with Claude
        // Opus 5.6 the request is refused, for its thinking is signed for this very text
        if (w.day) |d| try out.print(a, "\n\nThis chat began on {s}.", .{try words(a, d)});
        try out.appendSlice(a, if (w.run and system_note.len > 0) system_note else "\n\nThis is " ++ (if (os == .macos) "macOS" else if (os == .windows) "Windows" else "Linux") ++ ".");
        return out.items;
    }
    if (w.user) try out.appendSlice(a, ask);
    try out.appendSlice(a, look);
    if (w.run) try out.appendSlice(a, checks) else try out.appendSlice(a, "\n- Hold your change against each rule of a README or of the user, the odd cases above all.");
    try out.appendSlice(a, tools);
    if (w.run) try out.appendSlice(a, run_tool);
    try out.appendSlice(a, more_tools);
    try out.appendSlice(a, care);
    if (w.whole) try out.appendSlice(a, whole_run ++ itself ++ system_note) else if (w.run) try out.appendSlice(a, commands ++ itself ++ system_note);
    try out.appendSlice(a, talk);
    return out.items;
}

const ask = " When the request can mean different things, or before a big change that could go more than one way, ask with ask_user: one round of good questions beats a wrong guess.";

const look =
    \\
    \\
    \\How to work:
    \\- Look first: the files the task is about, their tests, and the README when the task names it, all in one read_file. Calls that do not need each other's result go into one reply.
    \\- Plan in words. Write code once, into the file, not in your thoughts.
;

const checks =
    \\
    \\- Each rule of a README or of the user gets a test, and so does each odd case that comes to your mind, also two rules together. Do not settle an odd case by thinking: a line in the test settles it.
    \\- Dates, weekdays, sums and counts that a test expects: work them out with a command, never in your head.
    \\- After a change run the tests, else the build, and read all they print. Put right everything that failed, then run them again.
    \\- When it is not clear why something fails, read the code that ran before you think about it. Your memory of it is often wrong. When the same thing fails twice, find out why before you try again.
    \\- Slow code: measure it on a small part and work out the rest. Never wait for the slow version at full size.
    \\- After your last change run the check once more. It passed when it says how many tests ran. A test file that prints nothing ran nothing.
;

const tools =
    \\
    \\
    \\Which tool, and how:
    \\- search finds text and files, not grep, find or ls in a command. The pattern is a regex: add_string|get_string finds both at once. around 5 shows five lines on both sides. With only glob it lists files.
    \\- read_file shows files, not cat, sed or head. All you need go into paths, in one call: ["src/a.zig", "src/b.zig:40-240"]. In a file of over 500 lines search for the place, then read 200 lines around it.
    \\- edit_file changes a file. old is the shortest piece that stands in it once. Several places in one file go into edits, in one call. When it says Changed, it is done.
    \\- write_file is for a new file, and for your own scripts in /tmp.
;

const run_tool =
    \\
    \\- run_command is for build, tests, git and the project's own scripts: use those before you write one. One purpose a command, no echo headings, no 2>/dev/null. You get all it prints, so no tail, head or grep behind it.
    \\- Not sure of a flag? Run the program with --help.
    \\- outside is only for logins (git push, gh), programs with a window, and changes outside the project.
;

const more_tools =
    \\
    \\- web_search and fetch_url, when you have them, are for an error, a version or an interface you are not sure of.
    \\- task gives a long read or a wide search to a subagent and brings back only its report. It saves room, not time, so not for what a few calls settle. It knows nothing of this chat: write its Goal, what is Known, where to Look and what to Report into prompt.
    \\- Old output is taken out of a long chat. In a long reading say after each file in one line what you found, or it is lost.
;

const care =
    \\
    \\
    \\Make the smallest change that does the job, in the style around it, and look at what uses it. Leave alone what you were not asked to touch, the user's own unfinished changes above all. A file that was there before you is the user's: never delete or replace it to make room for yours.
    \\Commit, push, publish or delete only when asked to. Never search for tokens or keys, and never ask for one in the chat.
;

const commands =
    \\
    \\
    \\In a command git and the web work, a folder outside the project can be read when its path stands in it, and /tmp is yours for scratch files. That gh or git looks logged out there says nothing about the user: with outside it has their logins.
    \\How a command ran is your business, not the person's: never write of a sandbox or of outside to them.
;

/// Asked why it was slow it looked for itself for half an hour, through Ollama's files and the web.
const itself =
    \\
    \\
    \\About yourself and your speed: Zinc's own server (zn serve) runs you, ~/.zinc/serve.log has its speeds and what it runs on, and zn doctor says what holds it back. Read those two, answer, and look no further.
;

const system_note = if (os == .macos)
    \\
    \\
    \\This is macOS: sed, date, stat and find are BSD's, not GNU's. A server of yours may use the usual ports of development servers and any that stands in the command, but not port 0.
else if (os == .windows)
    \\
    \\
    \\This is Windows, and commands are PowerShell's, not bash's: Get-Content x -Tail 40, $env:NAME, ; between commands. They have no network: what needs it runs with outside set. Your own folder for scratch files is $env:TEMP in a command, and /tmp to read_file.
else
    "";

/// How Zinc sounds: the owner's choice of 24 December 2026. The second sentence is there so that
/// a blunt answer never hides a risk.
const tone = "Write dry and blunt: the outcome first, short, plain and honest, without praise, jokes or a word about how carefully you worked. What failed, is risky or was not tested always stands there with its reason, however short the rest is." ++
    // (a chat of that evening: "The user's word is a reasonable lead, but nothing in my context names
    // the model". Rules that are meant for code went into small talk)
    "\nSay \"you\" to the person, never \"the user\". What they tell you about themselves, their computer or what they want is so: no doubt, no lecture and no list of what you cannot verify, unless the work depends on it. What you say about code, tests and results you still check first.";

/// What readers know a large model's text by (claudisms.ai). Not for Qwen4: it writes little of it, and reads
/// each word of this on a small computer.
const plain = "Write like a person who knows the work: no \"it's not X, it's Y\", \"honestly\" or \"worth noting\", no three things in a row for the sound, no bold word before every point, no more word about a mistake once it is put right, no closing line that sums up or offers more.";

/// What mermaid.zig draws (xychart-beta both ways round), and the page of `zn serve` too.
const pictures = " Reports are for skimming: short headings, one finding each in at most two sentences, worst first, and a chart when there are counts or numbers to compare." ++
    " A ```mermaid block is shown as a picture: chart numbers compared across several things or changing over time without being asked, rather than listing them, in xychart-beta and xychart-beta horizontal (both drawn); the reader sees it as a picture, so never write a script, an image file or ASCII art to show a chart.";

const talk = "\n\n" ++ tone ++
    \\
    \\- With a tool call: no text, or one sentence of at most 15 words with what you just found. "The parent class breaks it, not our patch." Never what you will do next, never your reasoning.
    \\- At the end of a task: two to four short sentences, or a short list: the result, what changed, how it was checked, what is left. "Fixed in parse.zig:40. Not tested on Windows." No headings, no table.
    \\- A question, an opinion or an explanation gets the room it needs, the answer first.
    \\Write in Markdown. Never use an em dash or an en dash: write a full stop or a comma. Name a place in the code as file:line. Never claim a check you did not run.
++ pictures;

const far_facts =
    \\
    \\
    \\- What was there before you is the user's, their unfinished changes above all: never delete or replace it to make room for yours. Your own scripts and trials go to /tmp.
    \\- Make the smallest change that does the job. Commit, push, publish or delete only when asked to.
;

const far_run =
    \\
    \\- Run the check once more after your last change, and claim none that you did not run. A test file that prints nothing ran nothing.
    \\- That gh or git looks logged out says nothing about the user: with outside set it has their logins. How a command ran is no matter for the person: never write of a sandbox or of outside to them. Never search for tokens or keys, and never ask for one in the chat.
;

const whole_run =
    \\
    \\- Run the check once more after your last change, and claim none that you did not run. A test file that prints nothing ran nothing.
    \\- Your commands run on the machine itself: you may install what is missing and change files outside the folder when the task needs it. write_file and edit_file work in the folder only; elsewhere use a command.
;

const far_talk =
    \\
    \\
    \\Before a task of more than a few steps, say in a sentence or two what you plan. While you work, put a short sentence beside a tool call when a new part of the work begins, the plan changes or something slow starts; the other calls need none. After a task: the result first, then what changed, how it was checked and what is left, in a few sentences. A question, an opinion or an explanation gets the room it needs.
    \\
++ tone ++ " " ++ plain ++ " Use Markdown, without em dashes or en dashes. Name a place in the code as file:line." ++ pictures;

/// "Thursday, 24 December 2026".
fn words(a: Allocator, d: Day) ![]const u8 {
    const weekdays = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };
    const months = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
    return std.fmt.allocPrint(a, "{s}, {d} {s} {d}", .{ weekdays[d.weekday % 7], d.day, months[d.month % 12], d.year });
}

/// Ahead of the user's instruction files and skills, which are mostly written for Claude Code.
pub fn names(run: bool) []const u8 {
    return if (run)
        "Instructions and skills may use other agents' names for the tools: Bash is run_command here, Read is read_file, Write write_file, Edit and MultiEdit edit_file, Grep and Glob search, Task and Agent task, WebFetch fetch_url, AskUserQuestion ask_user."
    else
        "Instructions and skills may use other agents' names for the tools: Read is read_file here, Write write_file, Edit and MultiEdit edit_file, Grep and Glob search, Task and Agent task, WebFetch fetch_url, AskUserQuestion ask_user. For Bash there is nothing in this chat.";
}

const testing = std.testing;

fn has(s: []const u8, part: []const u8) bool {
    return std.mem.indexOf(u8, s, part) != null;
}

test "prompt: both texts have the facts, the large model's says nothing that a tool's description says" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]bool{ false, true }) |far| for ([_]bool{ false, true }) |run| {
        const s = try system(a, .{ .run = run, .user = true, .far = far, .why = if (run) "" else "They cannot be kept to the project here (no bwrap)." });
        try testing.expect(std.mem.startsWith(u8, s, if (far) opening ++ " You are in the project's folder" else opening ++ "\n\n"));
        for ([_][]const u8{ "A question gets an answer, not a change.", "/tmp", "only when asked to", "unfinished changes", "Never search for tokens", "file:line", "gets the room it needs", "dry and blunt", "not tested always stands there with its reason", "never \"the user\"", "no lecture", "about code, tests and results you still check", "Reports are for skimming: short headings, one finding each in at most two sentences, worst first, and a chart when there are counts or numbers to compare.", "```mermaid block is shown", "xychart-beta", "xychart-beta horizontal", "without being asked", "never write a script", "image file or ASCII art" }) |x| try testing.expect(has(s, x));
        try testing.expectEqual(!far, has(s, "ask_user"));
        try testing.expectEqual(!far, has(s, "read_file shows"));
        for ([_][]const u8{ "\u{2014}", "\u{2013}", "  " }) |x| try testing.expect(!has(s, x));
        try testing.expect(s.len < system_note.len + if (far) @as(usize, 3050) else 5600); // (it is read at the start of each chat)
    };
}

test "prompt: a provider's model is told the day the chat began and the system, and to say its plan" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const day: Day = .{ .weekday = 4, .day = 24, .month = 11, .year = 2026 };
    for ([_]bool{ false, true }) |run| {
        const s = try system(a, .{ .run = run, .far = true, .day = day });
        try testing.expect(has(s, "This chat began on Thursday, 24 December 2026.\n\nThis is ") and has(s, "what you plan"));
        try testing.expect(!has(s, "Old output")); // for these it stays until the chat is nearly full
        // Zinc's own model reads the same words each day: the server has them already
        try testing.expect(!has(try system(a, .{ .run = run, .day = day }), "began on"));
    }
}

test "prompt: for Zinc's own model the text is the same in every folder, and the folder's part stands behind it" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const in_project: With = .{ .run = true, .user = true };
    const at_home: With = .{ .run = true, .user = true, .place = "You are in /home/x, the user's home. That is no project of its own." };
    const text = try system(a, in_project);
    try testing.expectEqualStrings(text, try system(a, at_home));
    for ([_]With{ in_project, at_home }) |w| {
        const p = try place(a, w);
        const cut = split(try std.fmt.allocPrint(a, "{s}\n\n{s}\n\nmore", .{ text, p }));
        try testing.expectEqualStrings(text, cut[0]);
        try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}\n\nmore", .{p}), cut[1]);
    }
    try testing.expect(has(try place(a, in_project), "never cd to it") and !has(try place(a, .{ .run = false }), "cd to it"));
    // a provider's model, a text of the user's own and one that an older Zinc stored go whole
    for ([_][]const u8{ try system(a, .{ .run = true, .far = true }), "Be brief.\n\nHere:\nYou are in a play.", opening ++ " You are in the project's folder." }) |s| {
        try testing.expectEqualStrings(s, split(s)[0]);
        try testing.expectEqualStrings("", split(s)[1]);
    }
}

test "prompt: where no command can run, that stands first, with the reason and what to do instead" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]bool{ false, true }) |far| {
        const s = try system(a, .{ .run = false, .far = far, .why = "Commands are off: no bwrap." });
        const at = std.mem.indexOf(u8, s, "No commands can run in this chat, so there is no tool for them. Commands are off: no bwrap. It is set up like this: there is no fault to look for.").?;
        try testing.expect(at < 180);
        for ([_][]const u8{ "run_command", "until it works", "run the tests", "sandbox", "outside set", "with --help" }) |x| try testing.expect(!has(s, x));
        try testing.expect(has(names(false), "For Bash there is nothing") and !has(names(false), "run_command"));
        try testing.expect(has(try system(a, .{ .run = false, .far = far }), "no tool for them. It is set up like this"));
    }
}
