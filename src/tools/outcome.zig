//! How a command went, in a few words for its line in the chat: "12 passed", "1 of 15 failed" with
//! the first test that failed and why, else "exit 1" with the first error. It reads what the usual
//! test programs write: unittest, pytest, cargo, zig, go, node, jest, vitest, bun, ctest.
const std = @import("std");
const errors = @import("errors.zig");
const places = @import("errors_tools.zig");
const Allocator = std.mem.Allocator;
const Lines = []const []const u8;

/// Between how it went and why, in one line (`split`).
pub const sep = "   ";

const Count = struct {
    passed: usize = 0,
    failed: usize = 0,
    all: bool = true, // false: go tells only of those that failed
    packages: usize = 0, // go's, that went well
    any: bool = false,
};

pub const Line = struct { how: []const u8, why: []const u8 = "", bad: bool };

/// `end`: how it ended ("exit 1"), `ok`: well. Null: it went well, and there is nothing to add.
pub fn read(a: Allocator, text: []const u8, end: []const u8, ok: bool) !?Line {
    var l: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |x| try l.append(a, std.mem.trimEnd(u8, x, " \t\r"));
    const c = count(l.items);
    if (c.failed > 0) return .{
        .how = if (c.all) try std.fmt.allocPrint(a, "{d} of {d} failed", .{ c.failed, c.passed + c.failed }) else try std.fmt.allocPrint(a, "{d} failed", .{c.failed}),
        .why = try firstFailed(a, text, l.items),
        .bad = true,
    };
    if (!ok) return .{ .how = end, .why = try firstError(a, text, l.items), .bad = true };
    if (!c.any) return null;
    return .{ .how = if (c.passed > 0) try std.fmt.allocPrint(a, "{d} passed", .{c.passed}) else if (c.packages > 0) try std.fmt.allocPrint(a, "{d} package{s} passed", .{ c.packages, if (c.packages == 1) "" else "s" }) else return null, .bad = false };
}

pub fn join(a: Allocator, x: Line) ![]const u8 {
    return if (x.why.len == 0) x.how else std.mem.concat(a, u8, &.{ x.how, sep, x.why });
}

/// The first row of what a step shows, when it says how it went. (A chat that was kept has it, too.)
pub fn split(s: []const u8, ok: bool) ?Line {
    const row = s[0 .. std.mem.indexOfScalar(u8, s, '\n') orelse s.len];
    const at = std.mem.indexOf(u8, row, sep);
    const how = row[0 .. at orelse row.len];
    const reason = if (at) |i| row[i + sep.len ..] else "";
    var w = std.mem.splitScalar(u8, how, ' ');
    const n = std.fmt.parseInt(usize, w.first(), 10) catch return if (ok or how.len == 0) null else .{ .how = how, .why = reason, .bad = true };
    _ = n;
    const word = how[(std.mem.lastIndexOfScalar(u8, how, ' ') orelse return null) + 1 ..];
    if (is(word, "failed")) return .{ .how = how, .why = reason, .bad = true };
    return if (is(word, "passed") and at == null) .{ .how = how, .bad = false } else null;
}

// ---- how many ----

fn count(lines: Lines) Count {
    var c: Count = .{};
    var ran: ?usize = null; // unittest: "Ran 4 tests in 0.1s", how they went comes after it
    var pass: usize = 0; // bun: known to be its own only at "Ran 2 tests across"
    var fail: usize = 0;
    for (lines) |raw| {
        const l = std.mem.trim(u8, raw, " \t=");
        if (l.len == 0) continue;
        if (begins(l, "Ran ") and has(l, " tests across ") or begins(l, "Ran 1 test across ")) {
            add(&c, pass, fail);
            pass = 0;
            fail = 0;
        } else if (begins(l, "Ran ") and has(l, " test") and has(l, " in ")) {
            ran = first(l[4..]);
        } else if (ran != null and (is(l, "OK") or begins(l, "OK (") or begins(l, "FAILED ("))) {
            const bad = named(l, "failures=") + named(l, "errors=") + named(l, "unexpected successes=");
            add(&c, ran.? -| (bad + named(l, "skipped=") + named(l, "expected failures=")), bad);
            ran = null;
        } else if (begins(l, "test result: ")) { // cargo
            add(&c, before(l, " passed"), before(l, " failed"));
        } else if (begins(l, "Build Summary: ")) { // zig build
            if (std.mem.indexOf(u8, l, " tests passed")) |i| {
                const from = if (std.mem.lastIndexOfScalar(u8, l[0..i], ' ')) |k| k + 1 else 0;
                add(&c, first(l[from..]) orelse 0, before(l[i..], " failed"));
            }
        } else if (begins(l, "All ") and std.mem.endsWith(u8, l, " tests passed.")) { // zig test
            add(&c, first(l[4..]) orelse 0, 0);
        } else if (has(l, " passed; ") and has(l, " skipped; ") and std.mem.endsWith(u8, l, " failed.")) {
            add(&c, before(l, " passed"), before(l, " failed"));
        } else if (begins(raw, "--- PASS: ")) { // go
            c.passed += 1;
            c.any = true;
        } else if (begins(raw, "--- FAIL: ")) {
            c.failed += 1;
            c.any = true;
        } else if (begins(raw, "ok  \t")) {
            c.packages += 1;
            c.any = true;
        } else if (begins(l, "ℹ pass ") or begins(l, "# pass ")) { // node
            add(&c, last(l), 0);
        } else if (begins(l, "ℹ fail ") or begins(l, "# fail ")) {
            add(&c, 0, last(l));
        } else if (begins(l, "Tests:") and std.mem.endsWith(u8, l, " total")) { // jest
            add(&c, before(l, " passed"), before(l, " failed"));
        } else if (begins(l, "Tests  ") and std.mem.endsWith(u8, l, ")")) { // vitest
            add(&c, before(l, " passed"), before(l, " failed"));
        } else if (std.mem.endsWith(u8, l, " pass") and first(l) != null and std.mem.count(u8, l, " ") == 1) {
            pass = first(l).?;
        } else if (std.mem.endsWith(u8, l, " fail") and first(l) != null and std.mem.count(u8, l, " ") == 1) {
            fail = first(l).?;
        } else if (has(l, "% tests passed, ") and has(l, " tests failed out of ")) { // ctest
            const bad = before(l, " tests failed");
            add(&c, last(l) -| bad, bad);
        } else if (pytest(l)) add(&c, before(l, " passed"), before(l, " failed") + before(l, " error"));
    }
    c.all = c.passed > 0 or c.packages == 0 and !goAlone(lines);
    return c;
}

fn add(c: *Count, passed: usize, failed: usize) void {
    c.passed += passed;
    c.failed += failed;
    c.any = c.any or passed + failed > 0;
}

/// Go without -v says nothing of the tests that went well.
fn goAlone(lines: Lines) bool {
    for (lines) |l| if (begins(l, "--- FAIL: ")) return true;
    return false;
}

/// "1 failed, 3 passed, 2 warnings in 0.12s": numbers and words, and the time.
fn pytest(l: []const u8) bool {
    const in = std.mem.lastIndexOf(u8, l, " in ") orelse return false;
    const time = l[in + 4 ..];
    if (time.len < 2 or !std.ascii.isDigit(time[0]) or std.mem.indexOfScalar(u8, time, 's') == null) return false;
    var it = std.mem.splitSequence(u8, l[0..in], ", ");
    var any = false;
    while (it.next()) |x| {
        const sp = std.mem.indexOfScalar(u8, x, ' ') orelse return false;
        _ = std.fmt.parseInt(usize, x[0..sp], 10) catch return false;
        for ([_][]const u8{ "passed", "failed", "error", "errors" }) |w| any = any or is(x[sp + 1 ..], w);
    }
    return any;
}

/// The number before a word: before("3 passed; 1 failed", " failed") is 1.
fn before(l: []const u8, word: []const u8) usize {
    const i = std.mem.indexOf(u8, l, word) orelse return 0;
    var k = i;
    while (k > 0 and std.ascii.isDigit(l[k - 1])) k -= 1;
    return std.fmt.parseInt(usize, l[k..i], 10) catch 0;
}

fn first(l: []const u8) ?usize {
    var k: usize = 0;
    while (k < l.len and std.ascii.isDigit(l[k])) k += 1;
    return std.fmt.parseInt(usize, l[0..k], 10) catch null;
}

fn last(l: []const u8) usize {
    return std.fmt.parseInt(usize, l[(std.mem.lastIndexOfScalar(u8, l, ' ') orelse return 0) + 1 ..], 10) catch 0;
}

/// "failures=2" in unittest's brackets. ("failures=" stands in "expected failures=" as well.)
fn named(l: []const u8, key: []const u8) usize {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, l, from, key)) |i| {
        from = i + key.len;
        if (i >= 2 and !begins(l[i - 2 ..], ", ") and l[i - 1] != '(') continue;
        return first(l[from..]) orelse 0;
    }
    return 0;
}

// ---- which, and why ----

fn firstFailed(a: Allocator, text: []const u8, lines: Lines) ![]const u8 {
    const f = try errors.find(a, text, "");
    for (f.all) |b| if (b.kind == .fail and !b.hide) return said(a, name(b.msg), try why(a, f.lines[b.at..b.end], b.head - b.at));
    for (lines, 0..) |l, i| {
        if (begins(l, "FAIL (") and i > 0) { // zig test: "2/2 a.test.late...expected 4, found 5"
            const x = lines[i - 1];
            const at = std.mem.indexOf(u8, x, "...") orelse continue;
            return said(a, name(x[(std.mem.indexOfScalar(u8, x, ' ') orelse 0)..at]), x[at + 3 ..]);
        }
        if (is(l, "The following tests FAILED:") and i + 1 < lines.len) { // ctest: "2 - late (Failed)"
            const x = lines[i + 1];
            const at = (std.mem.indexOf(u8, x, " - ") orelse continue) + 3;
            return a.dupe(u8, x[at .. std.mem.lastIndexOf(u8, x, " (") orelse x.len]);
        }
    }
    return "";
}

fn said(a: Allocator, n: []const u8, w: []const u8) ![]const u8 {
    const t = std.mem.trim(u8, w, " ");
    return if (t.len == 0) a.dupe(u8, n) else std.fmt.allocPrint(a, "{s}: {s}", .{ n, t });
}

/// The test's own name, without its file, suite or class.
fn name(s_: []const u8) []const u8 {
    var s = std.mem.trim(u8, s_, " ");
    for ([_][]const u8{ ".test.", "::", " > ", " › " }) |x| if (std.mem.lastIndexOf(u8, s, x)) |i| {
        s = s[i + x.len ..];
    };
    if (std.mem.indexOf(u8, s, " (")) |i| if (s[s.len - 1] == ')') return s[0..i];
    return s;
}

/// What its output gives as the reason. `head`: the line with its name.
fn why(a: Allocator, l: Lines, head: usize) ![]const u8 {
    var want: []const u8 = "";
    var got: []const u8 = "";
    for (l, 0..) |raw, i| {
        const x = std.mem.trim(u8, raw, " \t");
        const next = for (l[@min(i + 1, l.len)..]) |y| {
            if (std.mem.trim(u8, y, " \t").len > 0) break std.mem.trim(u8, y, " \t");
        } else "";
        if (begins(x, "E   ")) return bare(std.mem.trim(u8, x[1..], " ")); // pytest
        if (begins(x, "Expected: ")) want = x[10..]; // jest, bun
        if (begins(x, "Received: ")) got = x[10..];
        if (want.len > 0 and got.len > 0) return std.fmt.allocPrint(a, "expected {s}, got {s}", .{ want, got });
        if (has(x, "panicked at ")) { // Rust
            if (!has(next, "failed")) return next;
            for (l[i..]) |y| {
                const z = std.mem.trim(u8, y, " ");
                if (begins(z, "left: ")) want = z[6..];
                if (begins(z, "right: ")) return std.fmt.allocPrint(a, "left {s}, right {s}", .{ want, z[7..] });
            }
            return next;
        }
        if (begins(x, "error: '") and has(x, "' failed")) { // zig build
            const at = std.mem.indexOf(u8, x, "' failed").? + 8;
            const rest = std.mem.trim(u8, x[at..], ": ");
            return if (rest.len > 0) rest else next;
        }
        if (begins(x, "AssertionError") or begins(x, "error: |") or begins(x, "Error: ")) { // node, vitest
            const at = std.mem.indexOf(u8, x, ": ") orelse continue;
            const s = x[at + 2 ..];
            if (s.len == 0 or s[0] == '|') return if (std.mem.endsWith(u8, next, ":")) below(l[i + 1 ..]) else next;
            if (std.mem.endsWith(u8, s, ":")) return next;
            return s[0 .. std.mem.indexOf(u8, s, " // ") orelse s.len];
        }
        if (begins(x, "Traceback (most recent call last)")) { // unittest: its last line says it
            var k = l.len;
            while (k > i) {
                k -= 1;
                if (l[k].len > 0 and l[k][0] != ' ') return bare(l[k]);
            }
        }
    }
    if (head + 1 < l.len) {
        const x = std.mem.trim(u8, l[head + 1], " \t");
        if (places.placeIn(x)) |_| if (std.mem.indexOf(u8, x, ": ")) |i| return x[i + 2 ..]; // go
        return if (begins(x, "-----") or begins(x, "at ")) "" else x;
    }
    return "";
}

/// The second line with something in it.
fn below(l: Lines) []const u8 {
    var n: usize = 0;
    for (l) |x| if (std.mem.trim(u8, x, " \t").len > 0) {
        n += 1;
        if (n == 2) return std.mem.trim(u8, x, " \t");
    };
    return "";
}

fn bare(s: []const u8) []const u8 {
    return if (begins(s, "AssertionError: ")) s[16..] else s;
}

fn firstError(a: Allocator, text: []const u8, lines: Lines) ![]const u8 {
    const f = try errors.find(a, text, "");
    for (f.all) |b| if (b.kind == .err and !b.hide) {
        const p = try b.place(a);
        return if (p.len == 0) b.msg else std.fmt.allocPrint(a, "{s}: {s}", .{ p, b.msg });
    };
    for (f.all) |b| if (b.kind == .fail and !b.hide) return said(a, name(b.msg), try why(a, f.lines[b.at..b.end], b.head - b.at));
    for (lines) |l| for ([_][]const u8{ "error", "Error", "not found", "No such file", "fatal:", "denied" }) |w| {
        if (has(l, w)) return std.mem.trim(u8, l, " \t");
    };
    var k = lines.len;
    while (k > 0) { // else its last word
        k -= 1;
        const l = std.mem.trim(u8, lines[k], " \t-=_*~");
        if (l.len > 0 and l[0] != '[') return l;
    }
    return "";
}

fn is(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn begins(s: []const u8, x: []const u8) bool {
    return std.mem.startsWith(u8, s, x);
}

fn has(s: []const u8, x: []const u8) bool {
    return std.mem.indexOf(u8, s, x) != null;
}
