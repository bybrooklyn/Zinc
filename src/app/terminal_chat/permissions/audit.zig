//! /superverify's first pass: plain code over the chat's messages. What it finds are leads to
//! look at, never verdicts; only what audit_proof.zig can show goes on. Two kinds only: "unread"
//! and "unsaid" were tried on 600 stored sessions and were wrong nearly every time.
const std = @import("std");
const convo = @import("../convo.zig");
const Msg = convo.Msg;
const Allocator = std.mem.Allocator;

/// `unproven`: it says done and nothing ran since the last change to code. `failed`: the last
/// test or build since then failed.
pub const Kind = enum { unproven, failed };
pub const Lead = struct {
    kind: Kind,
    at: usize, // the message
    what: []const u8, // the command, or the sentence that claims
    key: u64,
};

/// A turn: from a message of the user's to the next one.
pub const Piece = struct { from: usize, to: usize };

/// Newest first.
pub fn pieces(a: Allocator, msgs: []const Msg) ![]Piece {
    var out: std.ArrayList(Piece) = .empty;
    var to = msgs.len;
    var i = msgs.len;
    while (i > 0) {
        i -= 1;
        if (msgs[i].said().len == 0 or msgs[i].aside) continue;
        try out.append(a, .{ .from = i, .to = to });
        to = i;
    }
    return out.items;
}

/// By what stands in it: the same turn is not checked twice.
pub fn hash(msgs: []const Msg) u64 {
    var h = std.hash.Wyhash.init(0x5eef);
    for (msgs) |m| {
        h.update(@tagName(m.role));
        h.update(m.content);
        h.update("\x00");
        for (m.calls) |c| {
            h.update(c.name);
            h.update(c.args);
            h.update("\x00");
        }
    }
    return h.final();
}

pub fn arg(a: Allocator, args: []const u8, name: []const u8) ?[]const u8 {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, args, .{}) catch return null;
    if (v != .object) return null;
    const x = v.object.get(name) orelse return null;
    return if (x == .string) x.string else null;
}

pub fn result(msgs: []const Msg, from: usize, id: []const u8) ?*const Msg {
    for (msgs[from..]) |*m| if (m.role == .tool and std.mem.eql(u8, m.call_id, id)) return m;
    return null;
}

pub fn ok(m: *const Msg) bool {
    if (m.step) |s| if (!s.ok) return false;
    const t = std.mem.trimEnd(u8, m.content, " \n");
    const at = std.mem.lastIndexOf(u8, t, "[exit ") orelse return true;
    return std.mem.startsWith(u8, t[at..], "[exit 0") or !std.mem.endsWith(u8, t, "]");
}

const runners = [_][]const u8{ "bash", "bun", "cargo", "cmake", "deno", "dotnet", "go", "gradle", "just", "make", "meson", "mvn", "ninja", "node", "npm", "pnpm", "python", "python3", "rake", "sh", "swift", "uv", "yarn", "zig" };
const checkers = [_][]const u8{ "ctest", "eslint", "jest", "mypy", "phpunit", "pytest", "rspec", "tox", "tsc", "vitest" };

fn oneOf(w: []const u8, list: []const []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, w, x)) return true;
    return false;
}

/// A test, a build or a lint: what a failure of says that the work is not right. Only the last
/// command of a line counts, the exit code being its own; a look around (ls, cat, a probe given
/// on the command line or in a here-document) is none.
fn isCheck(cmd: []const u8) bool {
    if (std.mem.indexOf(u8, cmd, "<<") != null) return false;
    var last = std.mem.trim(u8, cmd, " \n;&");
    for ([_][]const u8{ ";", "&&", "\n" }) |sep| if (std.mem.lastIndexOf(u8, last, sep)) |i| {
        last = last[i + sep.len ..];
    };
    var it = std.mem.tokenizeAny(u8, std.mem.sliceTo(last, '|'), " \t()\"'");
    const first = while (it.next()) |w| {
        if (std.mem.indexOfScalar(u8, w, '=') == null and !oneOf(w, &.{ "timeout", "time", "env", "nice" }) and !std.ascii.isDigit(w[0])) break w;
    } else return false;
    const prog = std.fs.path.basename(first);
    if (oneOf(prog, &checkers)) return true;
    if (std.mem.startsWith(u8, first, "./") and std.mem.indexOf(u8, prog, "test") != null) return true;
    if (!oneOf(prog, &runners)) return false;
    if (std.mem.eql(u8, prog, "make") or std.mem.eql(u8, prog, "ninja")) return true;
    while (it.next()) |w| {
        if (oneOf(w, &.{ "-c", "-e" })) break; // a probe
        if (oneOf(w, &.{ "build", "check", "clippy", "lint", "vet", "py_compile" })) return true;
        if (std.mem.indexOf(u8, std.fs.path.basename(w), "test") != null) return true;
    }
    return false;
}

const starts = [_][]const u8{ "done", "fixed", "tested", "verified", "all done", "all tested", "all fixed", "everything works" };
const holds = [_][]const u8{ "tests pass", "tests now pass", "all pass", "it works", "works now", "and tested", "and verified" };
const nots = [_][]const u8{ "not ", "n't ", "never ", "no ", "untested", "without " };

/// The line of `text` that says it works or is done.
fn claim(text: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t-*#>");
        const said = for (starts) |c| {
            if (std.ascii.startsWithIgnoreCase(l, c) and (l.len == c.len or !std.ascii.isAlphabetic(l[c.len]))) break true;
        } else for (holds) |c| {
            if (std.ascii.findIgnoreCase(l, c) != null) break true;
        } else false;
        if (!said) continue;
        for (nots) |n| {
            if (std.ascii.findIgnoreCase(l, n) != null) break;
        } else return l;
    }
    return null;
}

fn isDoc(path: []const u8) bool {
    for ([_][]const u8{ ".md", ".txt", ".rst", ".log", ".commit" }) |x| if (std.mem.endsWith(u8, path, x)) return true;
    return false;
}

/// Newest first.
pub fn leads(a: Allocator, msgs: []const Msg) ![]Lead {
    var out: std.ArrayList(Lead) = .empty;
    var red: ?struct { at: usize, cmd: []const u8 } = null; // the last check since the last change
    var bare = false; // a change with no command after it
    var any = false; // code was changed at all
    for (msgs, 0..) |*m, i| {
        if (m.role != .assistant) continue;
        for (m.calls) |c| {
            const r = result(msgs, i + 1, c.id) orelse continue;
            if (std.mem.eql(u8, c.name, "edit_file") or std.mem.eql(u8, c.name, "write_file")) {
                const p = arg(a, c.args, "path") orelse continue;
                if (!ok(r) or isDoc(p)) continue;
                bare = true;
                any = true;
                red = null; // (what failed before a change is what it was made for)
            } else if (std.mem.eql(u8, c.name, "run_command")) {
                const cmd = arg(a, c.args, "command") orelse continue;
                if (ok(r)) bare = false;
                // (a test run that found no test is no failing one)
                if (isCheck(cmd)) red = if (ok(r) or std.mem.indexOf(u8, r.content, "NO TESTS RAN") != null) null else .{ .at = i, .cmd = cmd };
            }
        }
        if (m.calls.len == 0 and bare) if (claim(m.content)) |line| {
            try add(a, &out, .unproven, i, line);
            bare = false; // (once for these changes)
        };
    }
    if (red) |f| if (any) try add(a, &out, .failed, f.at, f.cmd);
    std.mem.sort(Lead, out.items, {}, struct {
        fn newer(_: void, x: Lead, y: Lead) bool {
            return x.at > y.at;
        }
    }.newer);
    return out.items;
}

fn add(a: Allocator, out: *std.ArrayList(Lead), kind: Kind, at: usize, what: []const u8) !void {
    var h = std.hash.Wyhash.init(@backingInt(kind));
    h.update(what);
    const key = h.final();
    for (out.items) |x| if (x.key == key) return;
    try out.append(a, .{ .kind = kind, .at = at, .what = what, .key = key });
}

test "superverify: a test that still fails and a done that was never run, newest first" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const run = Msg{ .role = .assistant, .content = "", .calls = &.{.{ .id = "1", .name = "run_command", .args = "{\"command\":\"cd x && make test\"}" }} };
    const boom = Msg{ .role = .tool, .call_id = "1", .content = "boom\n[exit 2]" };
    const edit = Msg{ .role = .assistant, .content = "", .calls = &.{.{ .id = "2", .name = "edit_file", .args = "{\"path\":\"a.c\"}" }} };
    const edited = Msg{ .role = .tool, .call_id = "2", .content = "Changed a.c" };
    const done = Msg{ .role = .assistant, .content = "All tested and done." };
    const ask = Msg{ .role = .user, .content = "fix the bug" };
    // the failure the change was made for is none
    var l = try leads(a, &.{ ask, run, boom, edit, edited, done });
    try std.testing.expectEqual(@as(usize, 1), l.len);
    try std.testing.expectEqual(Kind.unproven, l[0].kind);
    l = try leads(a, &.{ ask, edit, edited, run, boom, done });
    try std.testing.expectEqual(@as(usize, 2), l.len);
    try std.testing.expectEqual(Kind.unproven, l[0].kind);
    try std.testing.expectEqual(Kind.failed, l[1].kind);
    try std.testing.expectEqual(@as(usize, 1), (try pieces(a, &.{ ask, done })).len);
}

test "superverify: what counts as a check, and as a claim" {
    for ([_][]const u8{ "python3 -m unittest test_a", "cd x && cargo test 2>&1 | tail", "node --test", "ls; make test", "zig build", "timeout 5 pytest -q", "python test_snake.py" }) |c| try std.testing.expect(isCheck(c));
    for ([_][]const u8{ "ls -la tests", "cat test_a.py", "git log --oneline", "python3 -c \"import a; a.test()\"", "grep -rn test src", "make test; python3 bench.py", "python3 - <<'E'\ntest()\nE" }) |c| try std.testing.expect(!isCheck(c));
    for ([_][]const u8{ "It is not tested yet.", "I haven't verified it.", "Untested.", "Paths never tested.", "3. Only `Progress` is tested directly" }) |t| try std.testing.expect(claim(t) == null);
    try std.testing.expectEqualStrings("Fixed: the loop ends.", claim("- Fixed: the loop ends.").?);
}
