//! `/feedback [what]`: talk a problem through with the model, and get a draft issue.
//! `/feedback send`: Zinc itself (no model, no sandbox) takes the latest draft, scrubs it,
//! shows it, asks, and only then runs `gh` - or prints a link that is already filled in.
const std = @import("std");
const builtin = @import("builtin");
const Chat = @import("../repl.zig").Chat;
const panel = @import("../screen/panel.zig");
const config = @import("../../../config.zig");
const libc = @import("../../../operating_systems/pc.zig").c;

pub const repo = "bybrooklyn/Zinc";
pub const new_url = "https://github.com/" ++ repo ++ "/issues/new";
pub const start_mark = "--- ISSUE ---";
pub const end_mark = "--- END ISSUE ---";
/// The filled-in link stays under this many characters.
pub const url_max = 6000;

pub const Draft = struct { title: []const u8, body: []const u8 };

/// The words after `/feedback` in `msg`; null: it is not that command.
pub fn argOf(msg: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, msg, " \t\r\n");
    if (!std.mem.startsWith(u8, t, "/feedback")) return null;
    const rest = t["/feedback".len..];
    if (rest.len > 0 and rest[0] != ' ' and rest[0] != '\t' and rest[0] != '\n') return null;
    return std.mem.trim(u8, rest, " \t\r\n");
}

pub fn isSend(arg: []const u8) bool {
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, arg, " \t\r\n"), "send");
}

pub fn isSendMsg(msg: []const u8) bool {
    const arg = argOf(msg) orelse return false;
    return isSend(arg);
}

/// `zinc -p "/feedback ..."`: what the model is to get for that task. Null: another task
/// (`/feedback send` is not one: `sendDraft` takes it).
pub fn expand(a: std.mem.Allocator, msg: []const u8) !?[]const u8 {
    const arg = argOf(msg) orelse return null;
    if (isSend(arg)) return null;
    return try message(a, arg);
}

pub fn run(c: *Chat, arg: []const u8) !void {
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    if (isSend(arg)) return sendDraft(c, a);
    try c.send(try message(a, arg));
    // the model was told to say it; when it forgot, say it here
    var i = c.convo.msgs.items.len;
    while (i > 0) : (i -= 1) {
        const m = c.convo.msgs.items[i - 1];
        if (m.role != .assistant) continue;
        if (parseDraft(m.content) != null and std.mem.indexOf(u8, m.content, "/feedback send") == null)
            try c.note("Type /feedback send to file this draft.", .{});
        break;
    }
}

/// `/feedback send`: the latest draft, scrubbed, shown whole, asked about, then filed by
/// Zinc's own code. No panel (no terminal, `-p`): never filed, the filled-in link is printed.
pub fn sendDraft(c: *Chat, a: std.mem.Allocator) !void {
    const d = latest(c) orelse {
        try c.note("No draft yet. /feedback talks it through first; /feedback send files the draft it shows.", .{});
        return;
    };
    const home = config.homeDir();
    const homes = [_][]const u8{ home, config.userHome(home) };
    const user = userName();
    const title = try scrub(a, d.title, &homes, user);
    const body = try withInfo(a, try scrub(a, d.body, &homes, user));
    const ask_ = c.disp.panel orelse {
        try c.note("Not filed here: there is no terminal to ask in. This link files it:", .{});
        try printLink(c, try issueLink(a, title, body, url_max));
        return;
    };
    try c.note("Title: {s}", .{title});
    try c.note("{s}", .{body});
    const q = [_]panel.Question{.{
        .text = "File this issue on GitHub?",
        .note = "It is posted to " ++ repo ++ " under your GitHub account.",
        .choices = &.{
            .{ .label = "Yes, file it", .letter = 'y', .first = true },
            .{ .label = "No", .letter = 'n' },
        },
        .other = "",
    }};
    var box: panel.Panel = .init(c.gpa, "", &q);
    box.own = true;
    defer box.deinit();
    ask_.f(ask_.ctx, &box);
    if (box.state != .done or !box.chose(0, 0)) {
        try c.note("Not filed. The draft is still in this chat; /feedback send tries again.", .{});
        return;
    }
    if (try file(c.io, a, title, body)) |url| {
        try c.note("Filed \"{s}\": {s}", .{ title, url });
    } else {
        try c.note("gh could not file it (missing, or not signed in). This link files it:", .{});
        try printLink(c, try issueLink(a, title, body, url_max));
    }
}

/// The newest draft any assistant message holds; its text is in that message.
pub fn latest(c: *const Chat) ?Draft {
    var i = c.convo.msgs.items.len;
    while (i > 0) : (i -= 1) {
        const m = &c.convo.msgs.items[i - 1];
        if (m.role != .assistant) continue;
        if (parseDraft(m.content)) |d| return d;
    }
    return null;
}

/// The last complete draft in `text`: between the marker lines, `Title: ...` first, then the body.
pub fn parseDraft(text: []const u8) ?Draft {
    var from: usize = 0;
    var found: ?Draft = null;
    while (std.mem.indexOfPos(u8, text, from, start_mark)) |s| {
        const inner_from = s + start_mark.len;
        from = inner_from;
        const e = std.mem.indexOfPos(u8, text, inner_from, end_mark) orelse break;
        const inner = std.mem.trim(u8, text[inner_from..e], " \t\r\n");
        const nl = std.mem.indexOfScalar(u8, inner, '\n') orelse inner.len;
        const first = std.mem.trim(u8, inner[0..nl], " \t\r");
        if (!std.mem.startsWith(u8, first, "Title:")) continue;
        const title = std.mem.trim(u8, first["Title:".len..], " \t\r");
        const body = std.mem.trim(u8, inner[nl..], " \t\r\n");
        if (title.len > 0 and body.len > 0) found = .{ .title = title, .body = body };
    }
    return found;
}

fn userName() []const u8 {
    if (libc.getenv("USER")) |u| {
        const s = std.mem.span(u);
        if (s.len > 0) return s;
    }
    if (builtin.os.tag == .windows) if (libc.getenv("USERNAME")) |u| {
        const s = std.mem.span(u);
        if (s.len > 0) return s;
    };
    return "";
}

/// `body` with Zinc's version and OS under it.
pub fn withInfo(a: std.mem.Allocator, body: []const u8) ![]const u8 {
    var v: [48]u8 = undefined;
    const ver = @import("../who_answers/remote_info.zig").build(&v, @import("build_info").version, @import("build_info").commit);
    return std.fmt.allocPrint(a, "{s}\n\n---\nZinc {s} on {s}/{s}\n", .{ std.mem.trimEnd(u8, body, "\n"), ver, @tagName(builtin.os.tag), @tagName(builtin.cpu.arch) });
}

/// The filled-in new-issue link for `title` and `body`, URL-encoded, cut to `max_len` characters.
pub fn issueLink(a: std.mem.Allocator, title: []const u8, body: []const u8, max_len: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, new_url);
    try out.appendSlice(a, "?title=");
    const base = out.items.len;
    const title_done = try appendEncoded(a, &out, title, base + max_len / 3);
    try out.appendSlice(a, "&body=");
    const cut = "%0A%0A%28truncated%29"; // "\n\n(truncated)", encoded
    var limit = max_len;
    if (encodedLen(body) > max_len -| out.items.len and max_len > out.items.len + cut.len) limit = max_len - cut.len;
    const body_done = try appendEncoded(a, &out, body, limit);
    if ((!title_done or !body_done) and out.items.len + cut.len <= max_len) try out.appendSlice(a, cut);
    return out.toOwnedSlice(a);
}

fn encodedLen(s: []const u8) usize {
    var n: usize = 0;
    for (s) |ch| n += if (unreserved(ch)) 1 else 3;
    return n;
}

fn unreserved(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.' or ch == '~';
}

/// Appends `s` percent-encoded, stopping before `limit` characters in all; false: cut.
fn appendEncoded(a: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8, limit: usize) !bool {
    const hex = "0123456789ABCDEF";
    for (s) |ch| {
        const need: usize = if (unreserved(ch)) 1 else 3;
        if (out.items.len + need > limit) return false;
        if (need == 1) {
            try out.append(a, ch);
        } else {
            try out.appendSlice(a, &.{ '%', hex[ch >> 4], hex[ch & 0xF] });
        }
    }
    return true;
}

/// Home folders and the user name become placeholders, and so does anything that looks
/// like a key or a token.
pub fn scrub(a: std.mem.Allocator, text: []const u8, homes: []const []const u8, user: []const u8) ![]const u8 {
    var cur = try a.dupe(u8, text);
    for (homes) |h| {
        const home = std.mem.trimEnd(u8, h, "/");
        if (home.len <= 1) continue;
        cur = try std.mem.replaceOwned(u8, a, cur, home, "[home]");
    }
    if (user.len >= 2) cur = try replaceWord(a, cur, user, "[user]");
    return scrubSecrets(a, cur);
}

fn wordChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-';
}

fn replaceWord(a: std.mem.Allocator, s: []const u8, word: []const u8, by: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < s.len) {
        if (std.mem.startsWith(u8, s[i..], word) and (i == 0 or !wordChar(s[i - 1])) and (i + word.len == s.len or !wordChar(s[i + word.len]))) {
            try out.appendSlice(a, by);
            i += word.len;
            continue;
        }
        try out.append(a, s[i]);
        i += 1;
    }
    return out.toOwnedSlice(a);
}

fn tok(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-' or ch == '+' or ch == '=' or ch == '.';
}

const secret_prefixes = [_][]const u8{ "github_pat_", "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "sk-", "xoxb-", "xoxp-", "xoxa-", "xoxr-", "xoxs-", "glpat-", "hf_", "AKIA", "AIza" };
const secret_names = [_][]const u8{ "api_key", "apikey", "api-key", "access_token", "auth_token", "token", "secret", "password", "passwd", "authorization" };
const broken = " \t\r\n,\"'<>;)]}";

const Span = struct { from: usize, to: usize };

/// A key- or token-like run at `i`: a known prefix, `NAME=value`-like assignments, a
/// `Bearer ...`, or a long run of token characters with letters and digits in it.
fn scrubSecrets(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < s.len) {
        const start = i == 0 or !(std.ascii.isAlphanumeric(s[i - 1]) or s[i - 1] == '_' or s[i - 1] == '-' or s[i - 1] == '.');
        if (start) if (valueAt(s, i)) |v| {
            try out.appendSlice(a, s[i..v.from]);
            try out.appendSlice(a, "[token]");
            i = v.to;
            continue;
        };
        if (start) if (prefixAt(s, i)) |end| {
            try out.appendSlice(a, "[token]");
            i = end;
            continue;
        };
        if (start) if (secretSpanAt(s, i)) |v| {
            try out.appendSlice(a, s[i..v.from]);
            try out.appendSlice(a, "[token]");
            i = v.to;
            continue;
        };
        if (start and tok(s[i])) {
            var e = i;
            var digit = false;
            var letter = false;
            while (e < s.len and tok(s[e])) : (e += 1) {
                digit = digit or std.ascii.isDigit(s[e]);
                letter = letter or std.ascii.isAlphabetic(s[e]);
            }
            if (e - i >= 32 and digit and letter) try out.appendSlice(a, "[token]") else try out.appendSlice(a, s[i..e]);
            i = e;
            continue;
        }
        try out.append(a, s[i]);
        i += 1;
    }
    return out.toOwnedSlice(a);
}

/// The end of the run after a known secret prefix at `i`, when enough of it stands there.
fn prefixAt(s: []const u8, i: usize) ?usize {
    for (secret_prefixes) |p| {
        if (!std.mem.startsWith(u8, s[i..], p)) continue;
        var e = i + p.len;
        while (e < s.len and tok(s[e])) e += 1;
        if (e - (i + p.len) >= 8) return e;
    }
    return null;
}

/// An e-mail address at `i` (the whole span), or the user-and-password part of a
/// credentialed URL at `i` (only that part: the link itself stays).
fn secretSpanAt(s: []const u8, i: usize) ?Span {
    var j = i;
    while (j < s.len and (wordChar(s[j]) or s[j] == '.' or s[j] == '+')) j += 1;
    if (j == i) return null;
    if (j < s.len and s[j] == '@') { // an e-mail address
        var k = j + 1;
        while (k < s.len and (wordChar(s[k]) or s[k] == '.')) k += 1;
        while (k > j + 1 and s[k - 1] == '.') k -= 1; // a sentence's full stop is not its
        if (k > j + 1 and std.mem.indexOfScalar(u8, s[j + 1 .. k], '.') != null) return .{ .from = i, .to = k };
        return null;
    }
    if (std.mem.startsWith(u8, s[j..], "://")) { // a URL: a login before the last @ is not kept
        const auth_from = j + 3;
        const auth_to = std.mem.indexOfAnyPos(u8, s, auth_from, "/?# \t\r\n,\"'<>;)]}") orelse s.len;
        const at = std.mem.lastIndexOfScalar(u8, s[auth_from..auth_to], '@') orelse return null;
        if (at == 0) return null;
        return .{ .from = auth_from, .to = auth_from + at };
    }
    return null;
}

/// The value of a `NAME=value`, `NAME: value` or `Bearer value` at `i`; null: none stands there.
fn valueAt(s: []const u8, i: usize) ?Span {
    var e = i;
    while (e < s.len and wordChar(s[e])) e += 1;
    if (e == i) return null;
    const word = s[i..e];
    const bearer = std.ascii.eqlIgnoreCase(word, "bearer");
    var named = false;
    for (secret_names) |n| if (std.ascii.eqlIgnoreCase(word, n)) {
        named = true;
    };
    if (!bearer and !named) return null;
    var j = e;
    while (j < s.len and (s[j] == ' ' or s[j] == '\t')) j += 1;
    if (named) {
        if (j >= s.len or (s[j] != ':' and s[j] != '=')) return null;
        j += 1;
        while (j < s.len and (s[j] == ' ' or s[j] == '\t')) j += 1;
    } else if (j == e) return null; // a bare "bearer" is a noun, not a login
    if (j < s.len and (s[j] == '"' or s[j] == '\'')) j += 1;
    const from = j;
    while (j < s.len and std.mem.indexOfScalar(u8, broken, s[j]) == null) j += 1;
    if (j - from < 3 or (bearer and j - from < 6)) return null;
    if (named and std.ascii.eqlIgnoreCase(s[from..j], "bearer")) { // Authorization: Bearer ...
        var k = j;
        while (k < s.len and (s[k] == ' ' or s[k] == '\t')) k += 1;
        var e2 = k;
        while (e2 < s.len and std.mem.indexOfScalar(u8, broken, s[e2]) == null) e2 += 1;
        if (e2 - k >= 6) return .{ .from = from, .to = e2 };
    }
    return .{ .from = from, .to = j };
}

/// `gh issue create` with the body on stdin, as arguments only - never a shell. Null:
/// gh is missing, not signed in, or failed; the caller prints the link instead.
fn file(io: std.Io, a: std.mem.Allocator, title: []const u8, body: []const u8) !?[]const u8 {
    var child = std.process.spawn(io, .{
        .argv = &.{ "gh", "issue", "create", "-R", repo, "--title", title, "--body-file", "-" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch return null;
    child.stdin.?.writeStreamingAll(io, body) catch {
        child.kill(io);
        _ = child.wait(io) catch {};
        return null;
    };
    child.stdin.?.close(io);
    child.stdin = null;
    var b: [4096]u8 = undefined;
    var r = child.stdout.?.reader(io, &b);
    const out = r.interface.allocRemaining(a, .limited(1 << 20)) catch "";
    const term = child.wait(io) catch return null;
    if (term != .exited or term.exited != 0) return null;
    return lastLine(out);
}

fn lastLine(s: []const u8) ?[]const u8 {
    const t = std.mem.trimEnd(u8, s, " \t\r\n");
    if (t.len == 0) return null;
    const from = if (std.mem.lastIndexOfScalar(u8, t, '\n')) |i| i + 1 else 0;
    const line = std.mem.trim(u8, t[from..], " \t\r");
    return if (line.len > 0) line else null;
}

/// The link on its own line, unwrapped: a wrapped link is a broken one.
fn printLink(c: *Chat, link: []const u8) !void {
    if (c.disp.docked) try c.disp.gap(.note);
    try c.log.writeAll(link);
    try c.log.writeByte('\n');
    try c.log.flush();
}

fn message(a: std.mem.Allocator, arg: []const u8) ![]const u8 {
    const extra = std.mem.trim(u8, arg, " \t\n");
    if (extra.len == 0) return a.dupe(u8, plan);
    return std.fmt.allocPrint(a, "{s}\n\nWhat this is about: {s}\n", .{ plan, extra });
}

const plan =
    \\Talk through a problem you had with Zinc, the program you are in, so it can be filed as a GitHub issue.
    \\
    \\Ask me what happened and what I expected. Ask one or two questions at a time, and wait for my answers between them. Never invent details I have not given you, and never fill a gap with a guess: ask instead, or leave it out.
    \\
    \\When I have said enough, show the draft on its own, between these two lines exactly:
    \\
    \\--- ISSUE ---
    \\Title: <one line, plain and factual>
    \\<body: what happened, what I expected, and how to see it again, only what I told you>
    \\--- END ISSUE ---
    \\
    \\Leave out everything private: people's names, home paths and usernames, keys, tokens and passwords, and anything from this chat I did not ask to include. Do not write Zinc's version or operating system; Zinc adds those itself.
    \\
    \\After the draft, tell me in one short line to type /feedback send to file it. You cannot file it yourself, and do not say that you have.
;
