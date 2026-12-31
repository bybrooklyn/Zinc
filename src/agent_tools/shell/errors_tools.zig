//! How compilers and test tools write an error, for errors.zig. Most say `file:line: error: text`
//! or something near it (`general`): gcc, clang, zig, cargo's short form, go, tsc, mypy, ruff, javac,
//! ld, shell scripts. A rule of its own have those that name the place on another line, or tell of
//! a failed test: rustc, eslint, Python, node, Godot, CMake, and the test tools.
const std = @import("std");
const errors = @import("errors.zig");
const Block = errors.Block;
const Kind = errors.Kind;
const Allocator = std.mem.Allocator;
const Lines = []const []const u8;

pub const Place = struct { file: []const u8, line: u32, end: usize = 0 };

/// The error or failed test that line `i` begins (or, for bun, ends); null: none does.
pub fn at(a: Allocator, lines: Lines, i: usize, before: []const Block) !?Block {
    const raw = lines[i];
    const l = std.mem.trimStart(u8, raw, " \t");
    if (l.len < 4) return null;
    const next = if (i + 1 < lines.len) std.mem.trimStart(u8, lines[i + 1], " \t") else "";
    if (try testAt(a, lines, i, l, next, before)) |b| return b;
    if (begins(l, "Traceback (most recent call last)")) return traceback(lines, i);
    if (begins(l, "File \"") and has(l, ", line ")) { // Python's syntax errors have no more than this
        const p = placeIn(l) orelse return null;
        for (i + 1..@min(i + 6, lines.len)) |n| if (sev(lines[n]) != null)
            return .{ .kind = .err, .at = i, .head = n, .end = n + 1, .msg = lines[n], .file = p.file, .line = p.line };
        return null;
    }
    if (begins(next, "--> ") and raw.len == l.len) { // rustc, ruff
        const p = placeAt(next[4..]) orelse return null;
        const s = sev(l) orelse Sev{ .kind = .err, .msg = l };
        var end = i + 2;
        while (end < lines.len and lines[end].len > 0) end += 1;
        return .{ .kind = s.kind, .at = i, .head = i, .end = end, .msg = s.msg, .file = p.file, .line = p.line };
    }
    if (underPath(l)) |x| { // eslint: a file's name, its errors under it
        const own = before.len > 0 and before[before.len - 1].end == i and before[before.len - 1].say.len > 0;
        const file = if (own) before[before.len - 1].file else if (i > 0 and isPath(lines[i - 1])) lines[i - 1] else return null;
        const say = try std.fmt.allocPrint(a, "{s}:{s}: {s}: {s}", .{ file, x.place, if (x.kind == .err) "error" else "warning", x.msg });
        return .{ .kind = x.kind, .at = if (own) i else i - 1, .head = i, .end = i + 1, .msg = x.msg, .file = file, .line = x.line, .say = say };
    }
    if (begins(next, "at: ")) if (sev(l)) |s| { // Godot; its own source is none of the game's
        const end = deeper(lines, i + 1, raw.len - l.len);
        var b: Block = .{ .kind = s.kind, .at = i, .head = i, .end = end, .msg = s.msg, .settled = true };
        for (lines[i + 1 .. end]) |x| if (has(x, "res://")) if (placeIn(x)) |p| {
            b.file = p.file;
            b.line = p.line;
            break;
        };
        return b;
    };
    if (begins(l, "CMake Error at ")) {
        var end = i + 1;
        while (end < lines.len and (begins(lines[end], "  ") or (lines[end].len == 0 and end + 1 < lines.len and begins(lines[end + 1], "  ")))) end += 1;
        const p = placeIn(l) orelse return null;
        return .{ .kind = .err, .at = i, .head = i, .end = end, .msg = if (next.len > 0) next else l, .file = p.file, .line = p.line };
    }
    // node: the place alone, the code, what was thrown, the way there
    if (raw.len == l.len and i + 4 < lines.len and isCaret(lines[i + 2])) if (placeAt(l)) |p| if (p.end == l.len) {
        var end = i + 3;
        while (end < lines.len and lines[end].len == 0) end += 1;
        const head = end;
        while (end < lines.len and lines[end].len > 0) end += 1;
        if (head < end) return .{ .kind = .err, .at = i, .head = head, .end = end, .msg = lines[head], .file = p.file, .line = p.line };
    };
    if (begins(l, "panic: ") and i + 2 < lines.len and begins(lines[i + 2], "goroutine ")) { // go
        var end = i + 3;
        while (end < lines.len and lines[end].len > 0 and !begins(lines[end], "FAIL")) end += 1;
        return .{ .kind = .err, .at = i, .head = i, .end = end, .msg = l[7..] };
    }
    const h = general(raw) orelse return null;
    if (h.kind == .note) return null; // it belongs to the error over it, or to none
    var from = i;
    // bun shows the code first
    if (h.file.len == 0) while (from > 0 and i - from < 12 and (isGutter(lines[from - 1]) or isCaret(lines[from - 1]))) {
        from -= 1;
    };
    return .{ .kind = h.kind, .at = from, .head = i, .end = grow(lines, i + 1, raw.len - l.len), .msg = h.msg, .file = h.file, .line = h.line };
}

fn testAt(a: Allocator, lines: Lines, i: usize, l: []const u8, next: []const u8, before: []const Block) !?Block {
    const in = lines[i].len - l.len;
    var b: Block = .{ .kind = .fail, .at = i, .head = i, .end = i + 1, .msg = "" };
    if (in == 0 and l.len > 30 and l[0] == '_' and l[l.len - 1] == '_') { // pytest
        b.msg = std.mem.trim(u8, l, "_ ");
        if (b.msg.len == 0) return null;
        while (b.end < lines.len and !begins(lines[b.end], "====") and !(begins(lines[b.end], "_") and std.mem.endsWith(u8, lines[b.end], "_") and std.mem.trim(u8, lines[b.end], "_ ").len > 0)) b.end += 1;
    } else if (begins(l, "FAILED ") and has(l, "::")) { // its list at the end, when it told no more
        for (before) |x| if (x.kind == .fail) return null;
        b.msg = upTo(l, 7, std.mem.indexOf(u8, l, " - "));
    } else if ((begins(l, "FAIL: ") or begins(l, "ERROR: ")) and begins(next, "----------")) { // unittest
        b.msg = l[std.mem.indexOfScalar(u8, l, ' ').? + 1 ..];
        b.end = i + 2;
        while (b.end < lines.len and !begins(lines[b.end], "=====") and !begins(lines[b.end], "-----")) b.end += 1;
    } else if (begins(l, "---- ") and std.mem.endsWith(u8, l, " ----")) { // Rust
        b.msg = upTo(l, 5, std.mem.indexOf(u8, l, " stdout ----") orelse l.len - 5);
        while (b.end < lines.len and !begins(lines[b.end], "---- ") and !std.mem.eql(u8, lines[b.end], "failures:") and !begins(lines[b.end], "test result:")) b.end += 1;
    } else if (begins(l, "--- FAIL: ")) { // go
        b.msg = upTo(l, 10, std.mem.lastIndexOf(u8, l, " ("));
        while (b.end < lines.len and lines[b.end].len > 0 and indent(lines[b.end]) > in and !begins(std.mem.trimStart(u8, lines[b.end], " \t"), "--- ")) b.end += 1;
    } else if (begins(l, "error: '") and has(l, "' failed")) { // zig
        b.msg = upTo(l, 8, std.mem.indexOf(u8, l, "' failed"));
        b.end = deeper(lines, b.end, in);
    } else if (begins(l, "not ok ")) { // TAP
        b.msg = l[if (std.mem.indexOf(u8, l, " - ")) |k| k + 3 else 7..];
        if (std.mem.eql(u8, next, "---")) while (b.end < lines.len) : (b.end += 1) if (std.mem.eql(u8, std.mem.trim(u8, lines[b.end], " "), "...")) {
            b.end += 1;
            break;
        };
    } else if (begins(l, "(fail) ")) { // bun: what failed stands before its name
        b.msg = upTo(l, 7, std.mem.lastIndexOf(u8, l, " ["));
        while (b.at > 0 and i - b.at < 60) : (b.at -= 1) {
            const p = lines[b.at - 1];
            if (begins(p, "(pass)") or begins(p, "(fail)") or begins(p, "(skip)") or begins(p, "(todo)") or (p.len > 1 and p[p.len - 1] == ':' and isPath(p[0 .. p.len - 1]))) break;
        }
    } else if (begins(l, "FAIL  ") and has(l, " > ")) { // vitest
        b.msg = l[6..];
        while (b.end < lines.len and !begins(lines[b.end], "⎯") and !begins(std.mem.trimStart(u8, lines[b.end], " "), "FAIL  ")) b.end += 1;
    } else if (for ([_][]const u8{ "✖ ", "● ", "✕ ", "× " }) |m| {
        if (begins(l, m)) break m;
    } else null) |m| { // node, jest, mocha
        b.msg = l[m.len..];
        if (std.mem.eql(u8, b.msg, "failing tests:") or (std.ascii.isDigit(b.msg[0]) and has(b.msg, " problem"))) return null;
        if (std.mem.lastIndexOf(u8, b.msg, " (")) |k| if (std.mem.endsWith(u8, b.msg, "ms)")) {
            b.msg = b.msg[0..k];
        };
        while (b.end < lines.len) : (b.end += 1) {
            const x = lines[b.end];
            if (x.len > 0 and indent(x) <= in) break;
            if (begins(std.mem.trimStart(u8, x, " "), m)) break; // one in the suite of this name
        }
    } else return null;
    b.msg = try a.dupe(u8, b.msg);
    while (b.end > i + 1 and lines[b.end - 1].len == 0) b.end -= 1;
    return b;
}

fn upTo(l: []const u8, from: usize, to: ?usize) []const u8 {
    return l[from..@max(from, to orelse l.len)];
}

fn traceback(lines: Lines, i: usize) Block {
    const in = indent(lines[i]);
    const head = deeper(lines, i + 1, in);
    var end = @min(head + 1, lines.len);
    // (a message may have several lines)
    while (end < lines.len and end < head + 6 and lines[end].len > 0 and general(lines[end]) == null and !begins(lines[end], "Traceback")) end += 1;
    const h = @min(head, lines.len - 1);
    var b: Block = .{ .kind = .err, .at = i, .head = h, .end = end, .msg = lines[h] };
    for (lines[i..end]) |l| if (begins(std.mem.trimStart(u8, l, " "), "File \"")) if (placeIn(l)) |p| if (!isForeign(p.file)) {
        b.file = p.file; // the last of its own files
        b.line = p.line;
    };
    return b;
}

pub const Sev = struct { kind: Kind, msg: []const u8 };
const Head = struct { kind: Kind, msg: []const u8, file: []const u8 = "", line: u32 = 0 };

/// `file:line: error: text`, `error: text`, `ld: error: text`, and go's `file.go:3:4: text`.
fn general(raw: []const u8) ?Head {
    var l = std.mem.trimStart(u8, raw, " \t");
    for ([_][]const u8{ "vet: ", "ruby: ", "luac: ", "lua: " }) |x| if (begins(l, x)) {
        l = l[x.len..];
        break;
    };
    if (placeAt(l)) |p| {
        var rest = std.mem.trimStart(u8, l[p.end..], ": ");
        if (begins(rest, "- ")) rest = rest[2..]; // tsc on a terminal
        if (rest.len == 0 or isEcho(l)) return null;
        const s = sev(rest) orelse Sev{ .kind = .err, .msg = rest };
        const known = sev(rest) != null or isCode(rest) or std.mem.endsWith(u8, rest, "Error)") or // ruff; Ruby
            ((std.mem.endsWith(u8, p.file, ".go") or std.mem.endsWith(u8, p.file, ".lua")) and l[p.end] == ':' and !begins(rest, "0x")) or
            begins(l[p.file.len..], ": line "); // a shell's
        return if (known and !sumsUp(s.msg)) .{ .kind = s.kind, .msg = s.msg, .file = p.file, .line = p.line } else null;
    }
    for ([_][]const u8{ "undefined reference to ", "multiple definition of ", "cannot find -l" }) |x| if (std.mem.indexOf(u8, l, x)) |n| {
        var h: Head = .{ .kind = .err, .msg = l[n..] };
        const to = std.mem.indexOf(u8, l, ":(") orelse return h; // the object, or with debug data the source
        const f = l[if (std.mem.lastIndexOfScalar(u8, l[0..to], ' ')) |k| k + 1 else 0..to];
        if (!std.mem.endsWith(u8, f, ".o")) h.file = f;
        return h;
    };
    if (raw.len != l.len) return null; // further in: a part of something
    if (begins(l, "thread ")) if (std.mem.indexOf(u8, l, " panic: ")) |n| return .{ .kind = .err, .msg = l[n + 8 ..] }; // zig
    if (begins(l, "Segmentation fault")) return .{ .kind = .err, .msg = l };
    const s = sev(l) orelse blk: {
        const n = std.mem.indexOf(u8, l, ": ") orelse return null;
        if (std.mem.indexOfAny(u8, l[0..n], " \t\"'(") != null) return null;
        const s = sev(l[n + 2 ..]) orelse return null;
        for ([_][]const u8{ ".toml", ".yaml", ".yml", ".json" }) |x| if (std.mem.endsWith(u8, l[0..n], x)) return .{ .kind = s.kind, .msg = s.msg, .file = l[0..n] };
        break :blk if (s.kind == .err) s else return null;
    };
    if (sumsUp(s.msg)) return null;
    if (placeAt(s.msg)) |p| return .{ .kind = s.kind, .msg = std.mem.trimStart(u8, s.msg[p.end..], ": "), .file = p.file, .line = p.line };
    return .{ .kind = s.kind, .msg = s.msg };
}

/// Counts of errors, and the word that something failed: no error of its own.
fn sumsUp(m: []const u8) bool {
    if (m.len == 0 or (std.ascii.isDigit(m[0]) and has(m, " error"))) return true;
    for ([_][]const u8{ "could not compile", "aborting due to", "linker command failed", "ld returned", "test failed, to rerun", "the following", "process didn't exit", "warnings being treated as", "script \"", "Recipe `", "build failed", "Command failed" }) |x| if (has(m, x)) return true;
    return false;
}

const words = [_]struct { []const u8, Kind }{
    .{ "fatal error", .err },     .{ "error", .err },           .{ "warning", .warn }, .{ "note", .note },         .{ "help", .note },
    .{ "SCRIPT ERROR", .err },    .{ "USER ERROR", .err },      .{ "ERROR", .err },    .{ "USER WARNING", .warn }, .{ "WARNING", .warn },
    .{ "Error", .err },           .{ "Warning", .warn },        .{ "fatal", .err },    .{ "FATAL", .err },         .{ "panic", .err },
    .{ "PHP Fatal error", .err }, .{ "PHP Parse error", .err }, .{ "info", .note },    .{ "hint", .note },         .{ "remark", .note },
};

/// "error: text", "error[E0308]: text", "error TS2322: text", "TypeError: text".
pub fn sev(s: []const u8) ?Sev {
    for (words) |w| {
        if (!begins(s, w[0])) continue;
        var r = s[w[0].len..];
        if (begins(r, "(")) r = r[(std.mem.indexOfScalar(u8, r, ')') orelse return null) + 1 ..]; // zig's log scopes
        if (begins(r, "[")) r = r[(std.mem.indexOfScalar(u8, r, ']') orelse return null) + 1 ..];
        if (r.len > 2 and r[0] == ' ' and isCode(r[1..])) r = r[std.mem.indexOfAnyPos(u8, r, 1, ": ").?..];
        if (r.len > 1 and r[0] == ':') return .{ .kind = w[1], .msg = std.mem.trim(u8, r[1..], " ") };
    }
    // what a program threw
    const n = std.mem.indexOfAny(u8, s, ": ") orelse s.len;
    if (n < 6 or !std.ascii.isAlphabetic(s[0])) return null;
    for (s[0..n]) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '.') return null;
    if (!std.mem.endsWith(u8, s[0..n], "Error") and !std.mem.endsWith(u8, s[0..n], "Exception")) return null;
    if (n < s.len and s[n] == ' ' and !begins(s[n..], " [")) return null;
    return .{ .kind = .err, .msg = s };
}

/// "TS2322:", "F401 ", "C2065:": a tool's number for the error.
fn isCode(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len and std.ascii.isUpper(s[i])) i += 1;
    const n = i;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    return n > 0 and n < 5 and i > n + 1 and i < s.len and (s[i] == ':' or s[i] == ' ');
}

const Under = struct { kind: Kind, place: []const u8, line: u32, msg: []const u8 };

/// "12:5  error  text  rule"
fn underPath(l: []const u8) ?Under {
    var i: usize = 0;
    const line = number(l, &i) orelse return null;
    if (i >= l.len or l[i] != ':') return null;
    i += 1;
    _ = number(l, &i) orelse return null;
    const rest = std.mem.trimStart(u8, l[i..], " ");
    if (rest.len == l.len - i) return null;
    for ([_]struct { []const u8, Kind }{ .{ "error  ", .err }, .{ "warning  ", .warn } }) |w| if (begins(rest, w[0]))
        return .{ .kind = w[1], .place = l[0..i], .line = line, .msg = std.mem.trim(u8, rest[w[0].len..], " ") };
    return null;
}

/// Where the text of an error ends: its code, its marks and its notes go with it.
fn grow(lines: Lines, from: usize, in: usize) usize {
    var j = from;
    while (j < lines.len) {
        const l = lines[j];
        const t = std.mem.trimStart(u8, l, " \t");
        const marked = j + 1 < lines.len and isCaret(lines[j + 1]);
        if (t.len == 0) {
            // tsc has an empty line before the code
            if (j == from and j + 2 < lines.len and isCaret(lines[j + 2])) j += 1 else break;
        } else if (isNote(t)) {
            j += 1;
        } else if (general(l) != null) {
            break;
        } else if (isStep(l) or isEcho(l)) {
            j += 1;
        } else if (listAfter(lines, j)) |k| {
            j = k;
        } else if (l.len - t.len > in or isGutter(l) or isCaret(l) or begins(l, "referenced by:")) {
            j += 1;
        } else if (marked) {
            j += 2; // zig puts the code at the very left
        } else break;
    }
    return j;
}

/// gcc names a header within its list of candidates; where the list goes on.
fn listAfter(lines: Lines, j: usize) ?usize {
    if (!begins(lines[j], "In file included from ")) return null;
    var k = j + 1;
    while (k < lines.len and begins(std.mem.trimStart(u8, lines[k], " "), "from ")) k += 1;
    return if (k < lines.len and begins(std.mem.trimStart(u8, lines[k], " "), "•")) k else null;
}

/// bash: "a.sh: line 3: `fi'", the code of the error before
fn isEcho(l: []const u8) bool {
    const p = placeAt(l) orelse return false;
    return begins(l[p.end..], ": `") and begins(l[p.file.len..], ": line ");
}

/// zig: "/w/a.zig:3:5: 0x12db539 in main (a.zig)"
fn isStep(l: []const u8) bool {
    const p = placeAt(l) orelse return begins(l, "???:");
    return begins(l[p.end..], ": 0x");
}

fn isNote(l: []const u8) bool {
    const p = placeAt(l);
    const s = sev(std.mem.trimStart(u8, if (p) |x| l[x.end..] else l, ": ")) orelse return false;
    return s.kind == .note;
}

/// The lines further in than `in`, from `from` on; an empty one among them counts.
fn deeper(lines: Lines, from: usize, in: usize) usize {
    var j = from;
    var end = from;
    while (j < lines.len) : (j += 1) {
        if (lines[j].len == 0) continue;
        if (indent(lines[j]) <= in) break;
        end = j + 1;
    }
    return end;
}

/// `file:line[:col]`, `file(line[,col])` or `file: line 3:` where `l` begins.
pub fn placeAt(l_in: []const u8) ?Place {
    const skip: usize = if (begins(l_in, "file://")) 7 else 0;
    const l = l_in[skip..];
    var i: usize = 0;
    while (i < l.len) : (i += 1) switch (l[i]) {
        ' ', '\t', '"', '\'', '`', '<', '>', '|', ',', ';', '=', ')', '{' => return null,
        ':', '(' => {
            const round = l[i] == '(';
            var j = i + 1;
            if (!round and begins(l[j..], " line ")) j += 6;
            const n = number(l, &j) orelse if (round) return null else continue;
            if (!isPath(l[0..i])) return null;
            if (round) {
                if (j < l.len and l[j] == ',') {
                    j += 1;
                    _ = number(l, &j);
                }
                // (`list.at(3)` is code)
                if (!begins(l[j..], "):") and !begins(l[j..], ") :")) return null;
                j += 1;
            } else while (j + 1 < l.len and (l[j] == ':' or l[j] == '-') and std.ascii.isDigit(l[j + 1])) { // column, or to where
                j += 1;
                _ = number(l, &j);
            }
            return .{ .file = l[0..i], .line = n, .end = skip + j };
        },
        else => {},
    };
    return null;
}

/// The first place anywhere in a line, also Python's `File "x.py", line 3`.
pub fn placeIn(l: []const u8) ?Place {
    if (std.mem.indexOf(u8, l, "File \"")) |i| if (std.mem.indexOf(u8, l, "\", line ")) |j| if (j >= i + 6) {
        var k = j + 8;
        return .{ .file = l[i + 6 .. j], .line = number(l, &k) orelse return null };
    };
    if (std.mem.indexOf(u8, l, " on line ")) |j| if (std.mem.lastIndexOfScalar(u8, l[0..j], ' ')) |i| { // PHP
        var k = j + 9;
        if (isPath(l[i + 1 .. j])) return .{ .file = l[i + 1 .. j], .line = number(l, &k) orelse return null };
    };
    var i: usize = 1;
    while (i + 1 < l.len) : (i += 1) if ((l[i] == ':' or l[i] == '(') and std.ascii.isDigit(l[i + 1])) {
        const from = if (std.mem.lastIndexOfAny(u8, l[0..i], " \t(\"'<[@")) |k| k + 1 else 0;
        if (placeAt(l[from..])) |p| return p;
    };
    return null;
}

fn isPath(s: []const u8) bool {
    if (s.len == 0 or s.len > 400) return false;
    if (std.mem.eql(u8, s, "Makefile") or std.mem.eql(u8, s, "Dockerfile") or begins(s, "node:")) return true;
    var letter = false;
    var part = false;
    for (s) |c| {
        if (c == ' ') return false;
        letter = letter or std.ascii.isAlphabetic(c);
        part = part or c == '.' or c == '/' or c == '\\';
    }
    return letter and part;
}

fn number(s: []const u8, i: *usize) ?u32 {
    const from = i.*;
    while (i.* < s.len and std.ascii.isDigit(s[i.*])) i.* += 1;
    return std.fmt.parseInt(u32, s[from..i.*], 10) catch null;
}

/// A file that is not the project's by its name alone.
pub fn isForeign(f: []const u8) bool {
    for ([_][]const u8{ "node:", "node_modules/", "site-packages/", "dist-packages/", "/lib/python", ".cargo/registry/", ".rustup/", "/rustc/", "/go/pkg/mod/", "<", "/usr/", "/opt/", "/nix/store/", "/Library/", "Program Files" }) |x| if (has(f, x)) return true;
    return false;
}

/// A line that tells of one more step or test that went well, or of the way to a header.
pub fn wentWell(l: []const u8) bool {
    const t = std.mem.trimStart(u8, l, " \t");
    for ([_][]const u8{ "Compiling ", "Checking ", "Building ", "Downloading ", "Downloaded ", "Fresh ", "ok ", "✔ ", "✓ ", "(pass) ", "--- PASS", "=== RUN", "PASS ", "make[", "In file included from " }) |x| if (begins(t, x)) return true;
    if ((begins(t, "test ") or has(t, " ... ")) and std.mem.endsWith(u8, t, " ok")) return true;
    // "[ 12%] Building", "[12/340] CC x.o"
    const n = if (begins(t, "[")) std.mem.indexOfScalar(u8, t, ']') orelse 0 else 0;
    return n > 3 and has(t[1..n], if (t[n - 1] == '%') "%" else "/") and std.mem.indexOfNone(u8, t[1..n], "0123456789 %/") == null;
}

/// A file that others then miss names from.
pub fn isMissing(m: []const u8) bool {
    return any(m, &.{ "no such file or directory", "file not found", "cannot find module", "unresolved import", "can't find crate", "cannot find package", "no required module provides", "does not exist", "unable to load", "are you missing" });
}

pub fn isUnknown(m: []const u8) bool {
    return any(m, &.{ "undeclared", "unknown type name", "cannot find symbol", "cannot find type", "cannot find value", "cannot find function", "not declared", "does not name a type", "implicitly has an 'any' type" });
}

fn any(m: []const u8, l: []const []const u8) bool {
    for (l) |x| if (std.ascii.findIgnoreCase(m, x) != null) return true;
    return false;
}

/// "^~~~", also behind a gutter.
pub fn isCaret(l: []const u8) bool {
    const t = std.mem.trimStart(u8, l, " \t|");
    return t.len > 0 and (t[0] == '^' or (t[0] == '~' and std.mem.indexOfNone(u8, t, "~^ ") == null));
}

/// " 12 | code", and what rustc puts beside it.
pub fn isGutter(l: []const u8) bool {
    const t = std.mem.trimStart(u8, l, " \t");
    const n = std.mem.indexOfNone(u8, t, "0123456789") orelse return false;
    if (begins(std.mem.trimStart(u8, t[n..], " "), "|")) return true;
    return n == 0 and (begins(t, "= ") or begins(t, "--> ") or begins(t, "::: "));
}

fn indent(l: []const u8) usize {
    return l.len - std.mem.trimStart(u8, l, " \t").len;
}

pub const Pick = struct { lines: []const usize, left: usize };

/// The lines of an error that are worth reading: not the way through a library, not a third
/// note, and at most `max`.
pub fn pick(a: Allocator, lines: Lines, b: *const Block, max_in: usize) !Pick {
    var out: std.ArrayList(usize) = .empty;
    if (b.say.len > 0) return .{ .lines = try a.dupe(usize, &.{b.head}), .left = 0 };
    const max = if (b.own) max_in else 5;
    const pytest = b.kind == .fail and begins(lines[b.at], "_");
    var i = b.at;
    var notes: usize = 0;
    var away = false; // in a note about a library's file
    var aways: usize = 0;
    while (i < b.end) {
        const l = lines[i];
        const t = std.mem.trimStart(u8, l, " \t");
        const to = @max(i + 1, @min(deeper(lines, i + 1, l.len - t.len), b.end));
        if (i != b.head and (i != b.at or isGutter(l)) and (b.from == null or b.from.? != i)) {
            if (isFrame(t)) {
                // go and Rust name the function on the line before
                if (out.items.len > 0) {
                    const o = out.items[out.items.len - 1];
                    if (o + 1 == i and o != b.head and indent(lines[o]) < l.len - t.len and !isFrameEnd(t)) _ = out.pop();
                }
                i = to;
                continue;
            }
            if (isNote(t)) {
                notes += 1;
                // a library's own candidates: one says enough
                const p = placeAt(t);
                away = p != null and isForeign(p.?.file);
                aways += @intFromBool(away);
            } else if (!isGutter(l) and !isCaret(l)) away = false;
            if (away and aways > 1) {
                i += 1;
                continue;
            }
            if (notes > 4) {
                i += 1;
                continue;
            }
            // of zig's way to it the first step
            if (begins(t, "referenced by:")) {
                if (i + 1 < b.end) try out.appendSlice(a, &.{ i, i + 1 });
                i = to;
                continue;
            }
            if (pytest and !begins(t, "E ") and !begins(t, "> ") and placeAt(t) == null) {
                i += 1;
                continue;
            }
            // of the code before a mark the last two lines
            if (isGutter(l) and i + 3 < b.end and i < b.head and isGutter(lines[i + 1]) and isGutter(lines[i + 2]) and !isCaret(lines[i + 1])) {
                i += 1;
                continue;
            }
        }
        if (t.len > 0) try out.append(a, i);
        i += 1;
    }
    const all = out.items.len;
    if (all > max) {
        // what was thrown stands at the end of the way there: keep that end
        const end = std.mem.indexOfScalar(usize, out.items, b.head) orelse 0;
        const from = if (end + 2 > max) @min(end + 3 - max, out.items.len - max) else 0;
        if (from > 0) std.mem.copyForwards(usize, out.items[2..], out.items[from + 2 ..]);
        out.items.len = @min(out.items.len - from, max);
    }
    if (b.from) |f| if (f >= b.at and std.mem.indexOfScalar(usize, out.items, f) == null) {
        try out.append(a, f);
        std.mem.sort(usize, out.items, {}, std.sort.asc(usize));
    };
    return .{ .lines = out.items, .left = all -| max };
}

/// A step of the way through a library or the tool's own parts.
fn isFrame(t: []const u8) bool {
    if (begins(t, "???:")) return true; // zig, of a library without debug data
    const p = placeIn(t) orelse return false;
    if (!isForeign(p.file)) return false;
    return p.end == 0 or p.end >= t.len or sev(std.mem.trimStart(u8, t[p.end..], ": ")) == null;
}

/// Node, zig and Python have the function in the frame's own line.
fn isFrameEnd(t: []const u8) bool {
    return begins(t, "at ") or begins(t, "File \"") or has(t, " in ");
}

fn begins(s: []const u8, x: []const u8) bool {
    return std.mem.startsWith(u8, s, x);
}

fn has(s: []const u8, x: []const u8) bool {
    return std.mem.indexOf(u8, s, x) != null;
}
