//! What the model did between two texts, in one quiet line that only counts: "Read 3 files, ran 2
//! commands, 1 failed". What failed is grey, and red once the reply is over and it is broken still
//! (`broken`). A click opens it (display.zig).
const std = @import("std");
const text = @import("text.zig");
const wrap = @import("wrap.zig");
const theme = @import("theme.zig");
const tools = @import("../coding/tools.zig");
const outcome = @import("../../../agent_tools/shell/outcome.zig");
const checks = @import("../coding/checks.zig");
const Allocator = std.mem.Allocator;

/// `refused`: a command that was not run, `kept`: a change that was not made, since somebody said no.
pub const Kind = enum { read, listed, searched, web, opened, ran, started, waited, sent, skill, noted, asked, advice, change, refused, kept, other };

pub const Deed = struct {
    kind: Kind = .other,
    n: usize = 1, // files of one call,
    failed: usize = 0, // and those of them that were not read
    name: []const u8 = "",
    line: []const u8, // the step's own line
    bad: bool = false,
    ran: bool = true, // it did happen: a command that failed did, a file that is not there was not read
    how: []const u8 = "",
    why: []const u8 = "",
    checks: []const checks.Check = &.{}, // of a command: what in it is a check, a test or a build
    change: []const u8 = "", // the file that was changed, or could not be
    red: bool = false, // broken still, and the reply is over
};

/// A step as it is counted. `sum`: its own line, `show`: what it gave, in short.
pub fn of(a: Allocator, tool: []const u8, args: std.json.Value, sum_: []const u8, show: []const u8, ok: bool) !Deed {
    const sum = std.mem.trimEnd(u8, tools.flat(a, sum_), ".");
    var d: Deed = .{ .line = sum, .bad = !ok, .ran = ok };
    const edits = is(tool, "edit_file") or is(tool, "write_file");
    for ([_]struct { []const u8, Kind }{ .{ "read_file", .read }, .{ "search", .searched }, .{ "symbol", .searched }, .{ "web_search", .web }, .{ "fetch_url", .opened }, .{ "background", .waited }, .{ "skill", .skill }, .{ "memory", .noted }, .{ "ask_user", .asked }, .{ @import("../subagents/advice.zig").name, .advice }, .{ "run_command", .refused } }) |k| {
        if (is(tool, k[0])) d.kind = k[1];
    }
    if (d.kind == .asked and args == .object) if (args.object.get("questions")) |q| if (q == .array) {
        d.n = @max(q.array.items.len, 1);
    };
    if (edits) d.kind = if (begins(sum, "Could not ")) .change else .kept;
    if (is(tool, @import("../subagents/subagent.zig").name)) {
        const from = std.mem.indexOf(u8, sum, ": ") orelse return d; // "Subagent: Audit codecs, 3 steps"
        d.kind = .sent;
        d.ran = true;
        const cost = std.mem.lastIndexOf(u8, sum, ", $") orelse sum.len; // (where it cost something)
        d.name = sum[from + 2 .. std.mem.lastIndexOf(u8, sum[0..cost], ", ") orelse sum.len];
        if (!ok) d.how = "no answer";
        return d;
    }
    if (!ok and !is(tool, "run_command")) {
        const at = std.mem.indexOf(u8, sum, ": ") orelse {
            d.why = tools.flat(a, show[0 .. std.mem.indexOfScalar(u8, show, '\n') orelse show.len]);
            return d;
        };
        d.how = sum[0..at];
        d.why = sum[at + 2 ..];
        if (d.kind == .change) d.change = try a.dupe(u8, arg(args, "path") orelse "");
        return d;
    }
    if (is(tool, "run_command")) {
        const out = "Ran outside the sandbox: "; // (chats from before 1.2 have it)
        const outside = begins(sum, out);
        const back = "In the background, job ";
        if (ok and begins(sum, back)) if (std.mem.indexOfPos(u8, sum, back.len, ": ")) |i| {
            d.kind = .started;
            d.name = sum[i + 2 ..];
            return d;
        };
        if (!outside and !begins(sum, "Ran ")) { // it did not run
            d.how = if (ok) "" else sum;
            const why = if (ok) "" else tools.flat(a, show[0 .. std.mem.indexOfScalar(u8, show, '\n') orelse show.len]);
            const cmd = if (ok) "" else std.mem.trim(u8, arg(args, "command") orelse "", " \n"); // (its question is gone: it has to stand here)
            const row = tools.flat(a, cmd[0 .. std.mem.indexOfScalar(u8, cmd, '\n') orelse cmd.len]);
            d.why = if (row.len == 0) why else if (why.len == 0) row else try std.mem.concat(a, u8, &.{ row, ": ", why });
            return d;
        }
        d.kind = .ran;
        d.ran = true;
        d.name = sum[if (outside) out.len else 4..];
        if (outcome.split(show, ok)) |x| {
            d.how = tools.flat(a, x.how);
            d.why = tools.flat(a, x.why);
            d.bad = x.bad;
        }
        if (unchecked(d)) return d;
        const counted = d.bad and std.mem.endsWith(u8, d.how, " failed");
        d.checks = try checks.of(a, arg(args, "command") orelse d.name, d.bad and !counted);
        if (counted and d.checks.len == 0) d.checks = try a.dupe(checks.Check, &.{.{ .kind = d.name }}); // tests, whatever ran them
    } else if (is(tool, "read_file") and begins(sum, "Read ")) {
        d.kind = if (std.mem.indexOf(u8, sum, ", a folder with ") != null) .listed else .read;
        d.name = sum[5 .. std.mem.indexOf(u8, sum, ", ") orelse sum.len];
        if (args == .object) if (args.object.get("paths")) |v| if (v == .array) {
            d.n = @max(v.array.items.len, 1);
            const of_ = std.mem.indexOf(u8, sum, " of ") orelse return d; // "Read 2 of 3 files: ..."
            const got = std.fmt.parseInt(usize, sum[5..of_], 10) catch return d;
            if (got >= d.n) return d;
            d.how = try std.fmt.allocPrint(a, "{d} file{s} not read", .{ d.n - got, if (d.n - got == 1) "" else "s" });
            d.failed = d.n - got;
            d.bad = true;
        };
    } else if (is(tool, "search")) {
        const pat = arg(args, "pattern") orelse arg(args, "query") orelse "";
        if (pat.len == 0) return d;
        d.kind = .searched;
        d.name = tools.flat(a, pat);
    } else if (is(tool, "web_search")) {
        d.kind = .web;
        d.name = tools.flat(a, arg(args, "query") orelse return d);
    } else if (is(tool, "fetch_url")) {
        d.kind = .opened;
        d.name = tools.page(a, try std.json.Stringify.valueAlloc(a, args, .{})) orelse return d;
    }
    return d;
}

/// All of it, counted: "Read 3 files, ran 2 commands, 1 failed". What they were and what went wrong
/// stands where a click opens it. (`all`: with a `deed` in each.)
pub fn write(w: *std.Io.Writer, all: anytype, color: bool) !void {
    const dim, const off = if (color) .{ theme.dim, theme.reset } else .{ "", "" };
    try w.writeAll(dim);
    var first = true;
    for (all, 0..) |*x_, i| {
        const x = &x_.deed;
        for (all[0..i]) |*y| {
            if (y.deed.kind == x.kind) break;
        } else {
            var n: usize = 0;
            for (all[i..]) |*y| n += if (y.deed.kind == x.kind) y.deed.n else 0;
            try phrase(w, x.kind, n, first);
            first = false;
        }
    }
    try w.writeAll(off);
    var bad: usize = 0;
    var red = false;
    for (all, 0..) |*x, i| {
        if (!x.deed.bad or x.deed.kind == .refused or x.deed.kind == .kept or mended(all[i + 1 ..], x.deed)) continue;
        bad += @max(x.deed.failed, 1);
        red = red or x.deed.red;
    }
    if (bad > 0) try w.print("{s}, {s}{d} failed{s}", .{ dim, if (color and red) theme.bad else "", bad, off });
}

/// Whether the `i`th of a reply's deeds failed, matters, and was not tried again: a check, a test or a
/// build, and a change that could not be made. Whatever else failed was a step on the way.
pub fn broken(all: anytype, i: usize) bool {
    const x: *const Deed = &all[i].deed;
    if (!x.bad) return false;
    if (x.change.len > 0) {
        for (all[i + 1 ..]) |*y| if (y.deed.change.len > 0 and alike(x.change, y.deed.change)) return false;
        return true;
    }
    for (x.checks) |c| for (0..@max(c.on.len, 1)) |k| { // (each of its files can be checked again by itself)
        const one: checks.Check = .{ .kind = c.kind, .on = if (c.on.len > 0) c.on[k..][0..1] else &.{} };
        for (all[i + 1 ..]) |*y| {
            if (checks.again(one, y.deed.checks)) break;
        } else return true;
    };
    return false;
}

/// "./a/b.zig" and "/p/a/b.zig" are one file.
fn alike(x_: []const u8, y_: []const u8) bool {
    const x = if (begins(x_, "./")) x_[2..] else x_;
    const y = if (begins(y_, "./")) y_[2..] else y_;
    const s, const l = if (x.len < y.len) .{ x, y } else .{ y, x };
    return std.mem.endsWith(u8, l, s) and (l.len == s.len or s.len == 0 or l[l.len - s.len - 1] == '/');
}

/// Nothing was checked: the program is not there, or the user stopped it.
fn unchecked(d: Deed) bool {
    for ([_][]const u8{ "exit 127", "exit 126", "stopped", "stopped by the user" }) |x| if (is(d.how, x)) return true;
    const i = std.mem.indexOf(u8, d.why, "No module named ") orelse return false;
    const w = std.mem.trim(u8, d.why[i + "No module named ".len ..], "'\" .");
    for ([_][]const u8{ "pytest", "mypy", "ruff", "flake8", "pylint", "tox", "nox", "black", "build", "coverage" }) |m| if (is(w, m)) return true;
    return false;
}

/// The same thing went well afterwards: the test that failed was run again.
fn mended(after: anytype, x: Deed) bool {
    for (after) |*y| if (y.deed.kind == x.kind and !y.deed.bad and y.deed.name.len > 0 and is(y.deed.name, x.name)) return true;
    return false;
}

fn phrase(w: *std.Io.Writer, k: Kind, n: usize, first: bool) !void {
    const verb, const one, const many = switch (k) {
        .read => .{ "read", "file", "files" },
        .listed => .{ "listed", "folder", "folders" },
        .searched => .{ "searched", "time", "times" },
        .web => .{ "searched the web", "time", "times" },
        .opened => .{ "opened", "page", "pages" },
        .ran => .{ "ran", "command", "commands" },
        .started => .{ "started", "job", "jobs" },
        .waited => .{ "checked", "job", "jobs" },
        .sent => .{ "ran", "subagent", "subagents" },
        .skill => .{ "loaded", "skill", "skills" },
        .noted => .{ "read", "note", "notes" },
        .advice => .{ "asked", "model", "models" },
        .change => .{ "tried", "change", "changes" },
        .asked => return w.print("{s}sked {d} question{s}, no answer", .{ if (first) "A" else ", a", n, if (n == 1) "" else "s" }),
        .refused => return w.print("{s}{d} command{s} not run", .{ if (first) "" else ", ", n, if (n == 1) "" else "s" }),
        .kept => return w.print("{s}{d} change{s} not made", .{ if (first) "" else ", ", n, if (n == 1) "" else "s" }),
        .other => .{ "used", "tool", "tools" },
    };
    try w.print("{s}{c}{s} {d} {s}", .{ if (first) "" else ", ", if (first) std.ascii.toUpper(verb[0]) else verb[0], verb[1..], n, if (n == 1) one else many });
}

fn arg(v: std.json.Value, k: []const u8) ?[]const u8 {
    if (v != .object) return null;
    const x = v.object.get(k) orelse return null;
    return if (x == .string and x.string.len > 0) x.string else null;
}

fn is(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn begins(s: []const u8, x: []const u8) bool {
    return std.mem.startsWith(u8, s, x);
}

test "deeds: what was done is counted, and how much of it failed" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const One = struct { deed: Deed };
    const Step = struct { []const u8, []const u8, []const u8, []const u8, bool };
    const read1: Step = .{ "read_file", "{\"path\":\"shelf/store.py\"}", "Read shelf/store.py, 40 lines", "", true };
    const read2: Step = .{ "read_file", "{\"paths\":[\"a\",\"b\"]}", "Read a and b", "", true };
    const look: Step = .{ "search", "{\"pattern\":\"is_late\"}", "Searched is_late: 3 hits in 2 files", "", true };
    const bad: Step = .{ "run_command", "{}", "Ran python3 -m unittest", "1 of 4 failed   test_late: False is not true\nx", false };
    const good: Step = .{ "run_command", "{}", "Ran python3 -m unittest", "4 passed\nOK", true };
    const make: Step = .{ "run_command", "{}", "Ran make", "exit 2   a.c:3: expected ';'\nx", false };
    const none: Step = .{ "read_file", "{\"path\":\"no.py\"}", "Could not read no.py: there is no such file", "", false };
    const change: Step = .{ "edit_file", "{\"path\":\"a.py\"}", "Could not change a.py: the text to replace is not there", "", false };
    const Case = struct { []const Step, []const u8 };
    for ([_]Case{
        .{ &.{read1}, "Read 1 file" },
        .{ &.{ read1, look, read2, bad }, "Read 3 files, searched 1 time, ran 1 command, 1 failed" },
        .{ &.{good}, "Ran 1 command" },
        .{ &.{ bad, good }, "Ran 2 commands" }, // it was put right
        .{ &.{ good, make }, "Ran 2 commands, 1 failed" },
        .{ &.{ make, bad }, "Ran 2 commands, 2 failed" },
        .{ &.{none}, "Read 1 file, 1 failed" },
        .{ &.{ look, none }, "Searched 1 time, read 1 file, 1 failed" },
        .{ &.{ look, look }, "Searched 2 times" },
        .{ &.{ .{ "read_file", "{\"paths\":[\"a\",\"b\",\"c\"]}", "Read 1 of 3 files: a", "", true }, look }, "Read 3 files, searched 1 time, 2 failed" },
        .{ &.{ .{ "read_file", "{\"path\":\"tests\"}", "Read tests, a folder with 4 entries", "", true }, read1 }, "Listed 1 folder, read 1 file" },
        .{ &.{.{ "fetch_url", "{\"url\":\"https://a.org/b?q=1\"}", "Read a.org", "", true }}, "Opened 1 page" },
        .{ &.{.{ "web_search", "{\"query\":\"zig io\"}", "Searched the web for zig io", "", true }}, "Searched the web 1 time" },
        .{ &.{ make, .{ "run_command", "{}", "Ran outside the sandbox: git push", "", true } }, "Ran 2 commands, 1 failed" },
        .{ &.{.{ "run_command", "{}", "Not run", "The user said no.", false }}, "1 command not run" },
        .{ &.{ read1, .{ "run_command", "{\"command\":\"make\"}", "Not run", "a hook stopped it", false }, make }, "Read 1 file, 1 command not run, ran 1 command, 1 failed" },
        .{ &.{ change, change }, "Tried 2 changes, 2 failed" },
        .{ &.{.{ "write_file", "{\"path\":\"a.py\"}", "Not changed: a.py", "", false }}, "1 change not made" },
        .{ &.{ read1, .{ "skill", "{}", "Loaded the skill x", "", true }, .{ "run_command", "{}", "In the background, job 1: make: all", "", true }, .{ "background", "{}", "Job 1 is still running", "", true } }, "Read 1 file, loaded 1 skill, started 1 job, checked 1 job" },
        .{ &.{.{ "mcp__a__b", "{}", "Called a b Fix it", "no such repo\nx", false }}, "Used 1 tool, 1 failed" },
        .{ &.{ read1, .{ "task", "{}", "Subagent: first, 2 steps", "", true } }, "Read 1 file, ran 1 subagent" },
        .{ &.{ .{ "task", "{}", "Subagent: first, 2 steps", "all good", true }, .{ "task", "{}", "Subagent: the second, or so, 1 step", "It stopped.", false } }, "Ran 2 subagents, 1 failed" },
        .{ &.{.{ "ask_user", "{\"questions\":[{},{}]}", "Asked you, no answer", "", true }}, "Asked 2 questions, no answer" },
        .{ &.{.{ "x", "{}", "a\x1b[31mb\nc", "", true }}, "Used 1 tool" },
    }) |c| {
        const l = try a.alloc(One, c[0].len);
        for (c[0], l) |s, *d| d.deed = try of(a, s[0], try std.json.parseFromSliceLeaky(std.json.Value, a, s[1], .{}), s[2], s[3], s[4]);
        var out: std.Io.Writer.Allocating = .init(a);
        try write(&out.writer, l, false);
        try std.testing.expectEqualStrings(c[1], out.written());
        out.clearRetainingCapacity();
        try write(&out.writer, l, true);
        var b: [400]u8 = undefined;
        try std.testing.expectEqualStrings(c[1], @import("live.zig").strip(&b, out.written()));
    }
}

test "deeds: broken is a check that failed the last time, and a change that was not made; no step on the way" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const One = struct { deed: Deed };
    const Step = struct { []const u8, []const u8, bool }; // the command or the file, how it went, ok
    const Case = struct { []const Step, []const usize };
    for ([_]Case{
        .{ &.{.{ "pacman -Q tmux 2>&1; sudo -n pacman -S tmux", "exit 1   no such file", false }}, &.{} },
        .{ &.{.{ "pytest -q", "1 of 4 failed   test_late", false }}, &.{0} },
        .{ &.{ .{ "pytest -q", "1 of 4 failed   test_late", false }, .{ "python3 -m pytest", "4 passed", true } }, &.{} },
        .{ &.{ .{ "make", "exit 2   a.c:3: x", false }, .{ "cat a.c", "", true }, .{ "make 2>&1 | tail", "exit 2   a.c:4: y", false } }, &.{2} }, // the last time
        .{ &.{ .{ "make", "exit 2   x", false }, .{ "make clean", "", true } }, &.{0} },
        .{ &.{ .{ "bash -n a.sh b.sh", "exit 2   x", false }, .{ "bash -n a.sh", "", true }, .{ "bash -n b.sh", "", true } }, &.{} },
        .{ &.{.{ "zsh -n ~/.zshrc", "exit 127   zsh: command not found", false }}, &.{} }, // nothing was checked
        .{ &.{.{ "make", "stopped by the user", false }}, &.{} },
        .{ &.{.{ "make", "stopped after 120 s: time ran out", false }}, &.{0} },
        .{ &.{.{ "python3 -m pytest", "exit 1   /usr/bin/python3: No module named pytest", false }}, &.{} },
        .{ &.{.{ "python3 -m pytest", "exit 1   E   ModuleNotFoundError: No module named 'shelf'", false }}, &.{0} },
        .{ &.{ .{ "./x.py", "2 of 3 failed   a", false }, .{ "ls", "", true } }, &.{0} }, // tests, whatever ran them
        .{ &.{.{ "=a.zig", "a.zig: the text to replace is not there", false }}, &.{0} },
        .{ &.{ .{ "=./src/a.zig", "a.zig: the text to replace is not there", false }, .{ "=/p/src/a.zig", "", true } }, &.{} },
        .{ &.{ .{ "=a.zig", "a.zig: the text to replace is not there", false }, .{ "=ba.zig", "", true } }, &.{0} },
        .{ &.{ .{ "make", "exit 2   x", false }, .{ "=a.zig", "a.zig: no", false } }, &.{ 0, 1 } },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0][0][0]});
        const l = try a.alloc(One, c[0].len);
        for (c[0], l) |s, *d| if (s[0][0] == '=') {
            const args = try std.json.parseFromSliceLeaky(std.json.Value, a, try std.fmt.allocPrint(a, "{{\"path\":\"{s}\"}}", .{s[0][1..]}), .{});
            d.deed = if (s[2]) .{ .line = "", .change = s[0][1..] } else try of(a, "edit_file", args, try std.mem.concat(a, u8, &.{ "Could not change ", s[1] }), "", false);
        } else {
            const args = try std.json.parseFromSliceLeaky(std.json.Value, a, try std.fmt.allocPrint(a, "{{\"command\":\"{s}\"}}", .{s[0]}), .{});
            d.deed = try of(a, "run_command", args, try std.mem.concat(a, u8, &.{ "Ran ", s[0] }), s[1], s[2]);
        };
        var got: std.ArrayList(usize) = .empty;
        for (0..l.len) |i| if (broken(l, i)) try got.append(a, i);
        try std.testing.expectEqualSlices(usize, c[1], got.items);
    }
}
