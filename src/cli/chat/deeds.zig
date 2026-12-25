//! What the model did between two texts, in one quiet line: "Read 3 files, searched for is_late,
//! ran python3 -m unittest   1 of 4 failed   test_late: False is not true". A single thing by its
//! name, several by their number; what went wrong in the same line: grey, and red once the reply is over
//! and it is broken still (`broken`). A click opens it (display.zig).
const std = @import("std");
const text = @import("text.zig");
const wrap = @import("wrap.zig");
const theme = @import("theme.zig");
const tools = @import("tools.zig");
const outcome = @import("../../tools/outcome.zig");
const checks = @import("checks.zig");
const Allocator = std.mem.Allocator;

pub const Kind = enum { read, listed, searched, web, opened, ran, started, sent, other };

pub const Deed = struct {
    kind: Kind = .other,
    n: usize = 1, // files of one call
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
    if (is(tool, @import("subagent.zig").name)) {
        const from = std.mem.indexOf(u8, sum, ": ") orelse return d; // "Subagent: Audit codecs, 3 steps"
        d.kind = .sent;
        d.ran = true;
        d.name = sum[from + 2 .. std.mem.lastIndexOf(u8, sum, ", ") orelse sum.len];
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
        if ((is(tool, "edit_file") or is(tool, "write_file")) and begins(sum, "Could not ")) d.change = try a.dupe(u8, arg(args, "path") orelse "");
        return d;
    }
    if (is(tool, "run_command")) {
        const out = "Ran outside the sandbox: ";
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
        d.name = if (outside) try std.mem.concat(a, u8, &.{ sum[out.len..], " outside the sandbox" }) else sum[4..];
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
            d.n = got;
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

/// All of it, without the margin and the end of the line.
/// (`all`: with a `deed` in each.)
pub fn write(w: *std.Io.Writer, all: anytype, color: bool) !void {
    const dim, const off = if (color) .{ theme.dim, theme.reset } else .{ "", "" };
    try w.writeAll(dim);
    var first = true;
    for (all, 0..) |*x_, i| {
        const x = &x_.deed;
        if (!x.ran) continue;
        if (x.kind != .other) if (for (all[0..i]) |*y| {
            if (y.deed.kind == x.kind and y.deed.ran) break true;
        } else false) continue;
        var n: usize = 0;
        for (all[i..]) |*y| n += if (y.deed.kind == x.kind and y.deed.ran) y.deed.n else 0;
        if (x.kind == .other) n = 1;
        if (!first) try w.writeAll(", ");
        try phrase(w, x.*, n, first);
        first = false;
    }
    try w.writeAll(off);
    var bad: usize = 0;
    var last: Deed = undefined;
    var good: []const u8 = "";
    var runs: usize = 0;
    for (all, 0..) |*x_, i| {
        const x = &x_.deed;
        runs += @intFromBool(x.kind == .ran or x.kind == .sent);
        if (!x.bad) {
            if (x.how.len > 0) good = x.how;
        } else if (!mended(all[i + 1 ..], x.*)) {
            bad += 1;
            last = x.*;
        }
    }
    const between = if (first) "" else text.sep;
    if (bad == 0) {
        if (good.len > 0) try w.print("{s}{s}{f}{s}", .{ between, if (color) theme.good else "", text.safe(good), off });
        return;
    }
    const red = if (!color) "" else for (all) |*x| {
        if (x.deed.red) break theme.bad;
    } else theme.dim;
    var b: [200]u8 = undefined;
    const many = bad > 1 or (last.kind == .sent and runs > 1);
    if (many) try w.print("{s}{s}{d} failed{s}", .{ between, red, bad, off });
    if (many or (last.kind == .ran and runs > 1)) { // which of them
        if (many) try w.print("{s}{s}", .{ text.sep, dim }) else try w.print("{s}{s}", .{ between, red });
        const n = if (last.name.len > 0) last.name else last.line;
        try w.print("{f}{s}{f}{s}", .{ text.safe(wrap.truncate(&b, n, 40)), if (last.how.len > 0 and last.name.len > 0) ": " else "", text.safe(if (last.name.len > 0) last.how else ""), off });
    } else try w.print("{s}{s}{f}{s}", .{ between, red, text.safe(if (last.how.len > 0) last.how else last.line), off });
    if (last.why.len > 0 and (bad == 1 or last.name.len > 0)) try w.print("{s}{s}{f}{s}", .{ text.sep, dim, text.safe(wrap.truncate(&b, last.why, 100)), off });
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

fn phrase(w: *std.Io.Writer, x: Deed, n: usize, first: bool) !void {
    const verb, const many = switch (x.kind) {
        .read => .{ "read", "files" },
        .listed => .{ "listed", "folders" },
        .searched => .{ "searched", "times" },
        .web => .{ "searched the web", "times" },
        .opened => .{ "opened", "pages" },
        .ran => .{ "ran", "commands" },
        .started => .{ "started", "jobs" },
        .sent, .other => {
            if (n > 1) return w.print("{s} {d} subagents", .{ if (first) "Ran" else "ran", n });
            var c: [1]u8 = .{if (first or x.line.len < 2 or std.ascii.isUpper(x.line[1])) (if (x.line.len > 0) x.line[0] else ' ') else std.ascii.toLower(x.line[0])};
            return w.print("{s}{f}", .{ &c, text.safe(if (x.line.len > 0) x.line[1..] else "") });
        },
    };
    try w.print("{c}{s} ", .{ if (first) std.ascii.toUpper(verb[0]) else verb[0], verb[1..] });
    if (n > 1) return w.print("{d} {s}", .{ n, many });
    var b: [200]u8 = undefined;
    try w.print("{s}{f}{s}", .{ if (x.kind == .searched or x.kind == .web) "for " else "", text.safe(wrap.truncate(&b, x.name, 60)), if (x.kind == .started) " in the background" else "" });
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

test "deeds: one by its name, several counted, what failed in the same line" {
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
    const Case = struct { []const Step, []const u8 };
    for ([_]Case{
        .{ &.{read1}, "Read shelf/store.py" },
        .{ &.{ read1, look, read2, bad }, "Read 3 files, searched for is_late, ran python3 -m unittest   1 of 4 failed   test_late: False is not true" },
        .{ &.{good}, "Ran python3 -m unittest   4 passed" },
        .{ &.{ bad, good }, "Ran 2 commands   4 passed" }, // it was put right
        .{ &.{ good, make }, "Ran 2 commands   make: exit 2   a.c:3: expected ';'" },
        .{ &.{ make, bad }, "Ran 2 commands   2 failed   python3 -m unittest: 1 of 4 failed   test_late: False is not true" },
        .{ &.{none}, "Could not read no.py   there is no such file" },
        .{ &.{ look, none }, "Searched for is_late   Could not read no.py   there is no such file" },
        .{ &.{ look, look }, "Searched 2 times" },
        .{ &.{ .{ "read_file", "{\"paths\":[\"a\",\"b\",\"c\"]}", "Read 2 of 3 files: a, b", "", true }, look }, "Read 2 files, searched for is_late   1 file not read" },
        .{ &.{.{ "read_file", "{\"path\":\"tests\"}", "Read tests, a folder with 4 entries", "", true }}, "Listed tests" },
        .{ &.{.{ "fetch_url", "{\"url\":\"https://a.org/b?q=1\"}", "Read a.org", "", true }}, "Opened a.org/b" },
        .{ &.{.{ "web_search", "{\"query\":\"zig io\"}", "Searched the web for zig io", "", true }}, "Searched the web for zig io" },
        .{ &.{.{ "run_command", "{}", "Ran outside the sandbox: git push", "", true }}, "Ran git push outside the sandbox" },
        .{ &.{.{ "run_command", "{}", "Not run", "The user said no.", false }}, "Not run   The user said no." },
        .{ &.{.{ "run_command", "{\"command\":\"git push origin main\\necho x\"}", "Not run", "", false }}, "Not run   git push origin main" },
        .{ &.{ read1, .{ "run_command", "{\"command\":\"make\"}", "Not run", "a hook stopped it", false } }, "Read shelf/store.py   Not run   make: a hook stopped it" },
        .{ &.{ read1, .{ "skill", "{}", "Loaded the skill x", "", true }, .{ "run_command", "{}", "In the background, job 1: make: all", "", true } }, "Read shelf/store.py, loaded the skill x, started make: all in the background" },
        .{ &.{.{ "mcp__a__b", "{}", "Called a b Fix it", "no such repo\nx", false }}, "Called a b Fix it   no such repo" },
        .{ &.{ read1, .{ "task", "{}", "Subagent: first, 2 steps", "", true } }, "Read shelf/store.py, subagent: first, 2 steps" },
        .{ &.{ .{ "task", "{}", "Subagent: first, 2 steps", "", true }, .{ "task", "{}", "Subagent: second, 1 step", "", true } }, "Ran 2 subagents" },
        .{ &.{ .{ "task", "{}", "Subagent: first, 2 steps", "all good", true }, .{ "task", "{}", "Subagent: the second, or so, 1 step", "It stopped.", false } }, "Ran 2 subagents   1 failed   the second, or so: no answer" },
        .{ &.{.{ "task", "{}", "Subagent: first, 2 steps", "It stopped.", false }}, "Subagent: first, 2 steps   no answer" },
        .{ &.{.{ "x", "{}", "a\x1b[31mb\nc", "", true }}, "a [31mb c" }, // nothing of it is the terminal's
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
