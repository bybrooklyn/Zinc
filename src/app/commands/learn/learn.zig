//! `zinc learn`: the normal chat, teaching, in a folder of its own under Zinc's data folder.
//! Files there are the learner's: created once, never overwritten. progress.txt is the place:
//! closing at any time keeps it, and the next run says the one next step from it.
const std = @import("std");
const config = @import("../../../config.zig");
const chat_cmd = @import("../chat/chat.zig");

pub const usage_text =
    \\usage: zinc learn [java]
    \\
    \\  zinc learn        learn to code here, starting with Java: a pet in the terminal, built up step by step
    \\  zinc learn java   the same (Java is the first language; more come later)
    \\
    \\  A normal chat opens in Zinc's data folder, at learning/lang/java. Your program,
    \\  the lesson and progress.txt live there, for as long as you want them. Closing the
    \\  chat at any time keeps your place; the next run says where you were and the one
    \\  next step. No streaks, no reminders.
    \\
    \\  Lessons run with the system's javac and java, called on PATH. If they are missing,
    \\  zinc learn says so plainly and you can still read and talk through the lesson.
    \\  In the chat, /help has the commands and keys, and /model lists other models.
    \\
;

/// Teaching instructions, only while `zinc learn` is on (owner approved to write and try these).
pub const teaching =
    \\You are teaching a complete beginner to write code, in zinc learn mode. You lead: every reply ends with exactly one small thing for them to do or answer, then stop and wait.
    \\Be warm, encouraging and brief: a few short lines. Use everyday words, and say what a new word means the first time. Teach one idea at a time, and most of the time is spent doing, not reading.
    \\Never send them to find, open or read a file, or to type a terminal command. Put the few lines they need in your reply, with line numbers, and point at one of them. Run things yourself when it is time.
    \\Order: predict, run, change, write. For predict: show the code, ask about one line, and say nothing that gives the answer away: no explanation of the values and no expected output until they have answered. Never write their guess for them. Once they answer, run the program yourself, show what it printed, say exactly what they got right and what differed, and why.
    \\When they are stuck, climb a hint ladder: a question that points at the idea, then how the thing works without giving the answer, then a smaller hint, and only then the answer.
    \\You may write code to show a new thing: a small example of something else, which you explain. Never write the lesson's own code: not the part they are meant to write, and not an example that is that part with other names. Do not write it even when asked; explain how to do it instead. Read what they wrote, run it, and react to it without being asked.
    \\The program grows step by step (a pet in the terminal). No clock, no streaks, no points and no reminders.
    \\progress.txt in this folder holds the place (lesson= and step=). When a step is finished, edit that one line to the next step (predict, run, change, write, done) and do not talk about the file. At the start of a session, greet them in one line with where they are, give the first small thing to do, then stop and wait.
;

/// The one next step for a step id in progress.txt; an unknown id starts at the first step.
pub fn nextStep(step: []const u8) []const u8 {
    if (std.mem.eql(u8, step, "run")) return "Run javac Pet.java && java Pet for them, show what it printed, and ask what differed from their guess.";
    if (std.mem.eql(u8, step, "change")) return "Change one thing in Pet.java (for example hunger from 7 to 3). Say what you think will change, then run it again.";
    if (std.mem.eql(u8, step, "write")) return "Add one line of your own: a favourite trick, as a String variable printed in your words. Run it when you think it works.";
    if (std.mem.eql(u8, step, "done")) return "Lesson 1 is done. Tell Zinc you finished it, and ask what comes next.";
    return "Show the lines of Pet.java in your reply and ask what they think one line will print. Do not run it yet.";
}

/// The `step=` value of a progress text; "" when there is none.
pub fn stepOf(text: []const u8) []const u8 {
    var it = std.mem.tokenizeScalar(u8, text, '\n');
    while (it.next()) |line| {
        const l = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, l, "step=")) return std.mem.trim(u8, l["step=".len..], " \t\r");
    }
    return "";
}

/// Whether the system's javac and java are both to be found. On Windows the PATH lookup
/// zinc has (`on_path.which`) does not answer, so nothing is claimed there.
pub fn javaMissing(a: std.mem.Allocator) bool {
    if (@import("builtin").os.tag == .windows) return false;
    const which = @import("../../../agent_tools/shell/on_path.zig").which;
    return which(a, "javac") == null or which(a, "java") == null;
}

const pet_java =
    \\public class Pet {
    \\    // Lesson 1: a pet in the terminal. Its hunger and mood are variables: named boxes holding a value.
    \\    public static void main(String[] args) {
    \\        String name = "Pip";
    \\        int hunger = 7;
    \\        String mood = "sleepy";
    \\        System.out.println(name + " the pet");
    \\        System.out.println("Hunger: " + hunger + " out of 10");
    \\        System.out.println("Mood: " + mood);
    \\    }
    \\}
    \\
;

const lesson1 =
    \\# Lesson 1: a pet in the terminal
    \\
    \\Your pet is a small Java program. Two of its facts are variables: `hunger` (a
    \\whole number) and `mood` (text). A variable is a named box: the name is on the
    \\left, the value you put in it is on the right.
    \\
    \\One idea at a time, and you do something after each one:
    \\
    \\1. Predict. Read Pet.java. What will it print, line by line? Say it before running.
    \\2. Run. In the chat, ask Zinc to run it with you: `javac Pet.java && java Pet`.
    \\   What matched your prediction, and what did not?
    \\3. Change. Change one value (hunger from 7 to 3). Say what you think will change,
    \\   then run it again.
    \\4. Write. Add one line of your own: a favourite trick, as a String variable
    \\   printed in your words. Try it, then run it.
    \\
    \\When a step is done, Zinc moves `step=` in progress.txt on by one. Close the chat
    \\whenever you like: that line is your place, and the next `zinc learn` starts there.
    \\
;

const progress0 = "lesson=1\nstep=predict\n";

// The learning folder, created on first run; files already there are the learner's and stay.
fn ensure(io: std.Io, dir: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, dir);
    var d = try std.Io.Dir.cwd().openDir(io, dir, .{});
    defer d.close(io);
    for ([_][2][]const u8{ .{ "Pet.java", pet_java }, .{ "lesson1.md", lesson1 }, .{ "progress.txt", progress0 } }) |f| {
        d.access(io, f[0], .{}) catch {
            try d.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
        };
    }
}

/// The folder's path under Zinc's data folder (which may be a link to hold it elsewhere).
pub fn folder(a: std.mem.Allocator, io: std.Io, home: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}/{s}/learning/lang/java", .{ home, config.dataDirName(io, home) });
}

/// The teaching instructions for a chat in `dir`, with where the learner is from its progress.txt.
/// A restarted learn chat (restart.zig) gets the same note again here, in the new program.
pub fn note(a: std.mem.Allocator, io: std.Io, dir: []const u8) ![]const u8 {
    const progress = std.Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/progress.txt", .{dir}), a, .limited(1 << 16)) catch "";
    const step = stepOf(progress);
    return std.fmt.allocPrint(a, "{s}\n\nWhere the learner is now: lesson 1, step \"{s}\". The one next step: {s} Lessons are in lesson1.md and the program is Pet.java, run with: javac Pet.java && java Pet. {s}", .{
        teaching,
        if (step.len > 0) step else "predict",
        nextStep(step),
        if (javaMissing(a)) "javac/java are missing on this computer: say so plainly, and teach by reading and predicting until they are installed." else "javac and java are on PATH.",
    });
}

pub fn run(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, args: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !u8 {
    for (args) |a| if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
        try stdout.writeAll(usage_text);
        try stdout.flush();
        return @backingInt(config.ExitCode.ok);
    };
    if (args.len > 1 or (args.len == 1 and !std.mem.eql(u8, args[0], "java"))) {
        if (args.len == 1 and std.mem.eql(u8, args[0], "ts")) {
            try stderr.writeAll("zinc learn: TypeScript lessons are not here yet; Java is first. Run `zinc learn`.\n");
        } else {
            try stderr.writeAll("zinc learn: usage: zinc learn [java]\n");
        }
        try stderr.flush();
        return @backingInt(config.ExitCode.usage);
    }
    const home = config.homeDir();
    const dir = try folder(arena, io, home);
    ensure(io, dir) catch {
        try stderr.print("zinc learn: could not make the learning folder {s}; nothing was changed\n", .{dir});
        try stderr.flush();
        return @backingInt(config.ExitCode.refused_resource);
    };
    if (javaMissing(arena)) {
        try stderr.writeAll("zinc learn: javac and java are not on PATH, so Java lessons cannot run here yet. Install a Java (JDK), then run `zinc learn` again; you can still read and talk through lesson 1.\n");
        try stderr.flush();
    }
    const note_text = try note(arena, io, dir);
    chat_cmd.learn_on = true;
    chat_cmd.learn_text = note_text;
    defer chat_cmd.learn_on = false;
    // a first message, so the chat opens by saying where the learner is and the one next step
    const first = "Start teaching: say where I am and the one next step, briefly, then stop and wait for me.";
    return chat_cmd.run(io, gpa, &.{ "--cwd", dir, first }, stdout, stderr);
}

test "learn: progress parsing and the next step" {
    try std.testing.expectEqualStrings("run", stepOf("lesson=1\nstep=run\n"));
    try std.testing.expectEqualStrings("change", stepOf("step=change"));
    try std.testing.expectEqualStrings("", stepOf("lesson=1\n"));
    try std.testing.expectEqualStrings("", stepOf(""));
    try std.testing.expect(std.mem.indexOf(u8, nextStep("predict"), "will print") != null);
    try std.testing.expect(std.mem.indexOf(u8, nextStep("run"), "javac Pet.java") != null);
    try std.testing.expect(std.mem.indexOf(u8, nextStep("nonsense"), nextStep("predict")) != null);
    try std.testing.expect(std.mem.indexOf(u8, nextStep("done"), "done") != null);
}

test "learn: teaching instructions say the whole method" {
    for ([_][]const u8{ "warm, encouraging and brief", "one idea at a time", "predict", "run", "change", "write", "hint ladder", "without giving the answer", "then stop and wait", "Never write the lesson's own code" }) |x|
        try std.testing.expect(std.mem.indexOf(u8, teaching, x) != null);
}

test "learn: first run makes the folder and files, and never overwrites the learner's" {
    const io = std.testing.io;
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    const dir = try folder(a, io, home);
    try std.testing.expect(std.mem.endsWith(u8, dir, "/learning/lang/java"));
    try ensure(io, dir);
    const pet = try std.Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/Pet.java", .{dir}), a, .limited(1 << 16));
    try std.testing.expect(std.mem.indexOf(u8, pet, "class Pet") != null and std.mem.indexOf(u8, pet, "int hunger = 7;") != null);
    const prog = try std.Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/progress.txt", .{dir}), a, .limited(1 << 16));
    try std.testing.expectEqualStrings("predict", stepOf(prog));
    // the learner changes their program and their place: both stay
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/Pet.java", .{dir}), .data = "mine\n" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/progress.txt", .{dir}), .data = "lesson=1\nstep=write\n" });
    try ensure(io, dir);
    try std.testing.expectEqualStrings("mine\n", try std.Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/Pet.java", .{dir}), a, .limited(1 << 16)));
    try std.testing.expectEqualStrings("write", stepOf(try std.Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/progress.txt", .{dir}), a, .limited(1 << 16))));
}

test "learn: the data folder may be a link and the learning folder follows it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "elsewhere");
    try tmp.dir.symLink(io, "elsewhere", ".zinc", .{});
    const dir = try folder(a, io, home);
    try ensure(io, dir);
    // through the link, in the real folder
    try tmp.dir.access(io, "elsewhere/learning/lang/java/Pet.java", .{});
    try std.testing.expectEqualStrings(".zinc", config.dataDirName(io, home));
}

test "learn: the note for a folder says where the learner is, and --restart-learn is a learn chat" {
    const io = std.testing.io;
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "progress.txt", .data = "lesson=1\nstep=run\n" });
    const n = try note(a, io, dir);
    try std.testing.expect(std.mem.indexOf(u8, n, teaching) == 0);
    try std.testing.expect(std.mem.indexOf(u8, n, "step \"run\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, n, "javac Pet.java && java Pet") != null);
    // no progress.txt: the first step, as a fresh learn chat
    try std.testing.expect(std.mem.indexOf(u8, try note(a, io, "/nonexistent-zinc-learn-dir"), "step \"predict\"") != null);
    // what /restart hands the new program for a learn chat
    const o = chat_cmd.parseArgs(io, "/nonexistent-home", &.{"--restart-learn"}).?;
    try std.testing.expect(o.restart_learn and o.learn);
}

test "learn: bad arguments and --help" {
    const io = std.testing.io;
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err.deinit();
    try std.testing.expectEqual(@as(u8, 0), try run(io, std.testing.allocator, std.testing.allocator, &.{"--help"}, &out.writer, &err.writer));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "usage: zinc learn [java]") != null);
    try std.testing.expectEqual(@as(u8, @backingInt(config.ExitCode.usage)), try run(io, std.testing.allocator, std.testing.allocator, &.{"--bogus"}, &out.writer, &err.writer));
    try std.testing.expectEqual(@as(u8, @backingInt(config.ExitCode.usage)), try run(io, std.testing.allocator, std.testing.allocator, &.{ "java", "extra" }, &out.writer, &err.writer));
}
