//! Whether a message of the user's asks for a pull request. Strict: one short line of their own,
//! a bare request in it, and no word that could turn it round. When unsure it is no.
const std = @import("std");
const rules = @import("rules.zig");
const eql = std.mem.eql;
const has = std.mem.startsWith;

const max = 300;

/// Words that unsay, put off or make it depend on something.
const holds = "not no never nor dont don't doesnt doesn't cant can't cannot wont won't shouldnt shouldn't without wait hold stop cancel later yet instead skip";
/// And those with which a message is about pull requests and asks for none.
const about = holds ++ " after provided assuming only let show confirm their theirs if unless until when once before maybe might should ask say says said saying write wrote writes tell tells told read reads explain explains what why how whether mean means word words phrase title bot script button function workflow action tool command feature upstream fork other repo repository myself i'll ill we'll";
/// Said of the work itself; they put nothing off.
const fine = [_][]const u8{ "after that", "when you're done", "when you are done", "once you're done", "once you are done", "when done", "once done", "when it's ready", "when it is ready", "when it works", "once it works", "when it passes", "when tests pass", "when the tests pass", "once tests pass", "once the tests pass" };
const leads = [_][]const u8{ "please", "pls", "ok", "okay", "yes", "yeah", "now", "also", "then", "and", "just", "finally", "so", "go ahead", "can you", "could you", "would you", "will you", "i want you to", "i'd like you to", "i would like you to", "let's", "lets" };

pub fn asks(text: []const u8) bool {
    var b: [max]u8 = undefined;
    var t = plain(&b, text) orelse return false;
    if (std.mem.indexOfAny(u8, t, "\"`()<>{}[]") != null) return false;
    for (t, 0..) |ch, i| if (ch == '\'' and (i == 0 or i + 1 == t.len or !std.ascii.isAlphabetic(t[i - 1]) or !std.ascii.isAlphabetic(t[i + 1]))) return false;
    if (std.mem.indexOfScalar(u8, t, '?')) |q| { // only "can you ...?"
        var s: []const u8 = t;
        while (lead(s, leads[0..5])) |r| s = r;
        if (q + 1 != t.len or !(has(u8, s, "can you ") or has(u8, s, "could you ") or has(u8, s, "would you ") or has(u8, s, "will you "))) return false;
    }
    for (fine) |f| while (std.mem.indexOf(u8, t, f)) |i| {
        @memset(b[i..][0..f.len], ' ');
        t = b[0..t.len];
    };
    var it = std.mem.tokenizeAny(u8, t, " .,;:!?");
    while (it.next()) |w| if (rules.in(about, w)) return false;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= t.len) : (i += 1) {
        const cut: usize = if (i == t.len) 1 else if (std.mem.indexOfScalar(u8, ",;!?&", t[i]) != null or (t[i] == '.' and (i + 1 == t.len or t[i + 1] == ' '))) 1 else if (has(u8, t[i..], " and ")) 5 else if (has(u8, t[i..], " then ")) 6 else 0;
        if (cut == 0) continue;
        if (clause(t[start..i])) return true;
        i += cut - 1;
        start = @min(i + 1, t.len);
    }
    return false;
}

/// A later message that takes it back, or speaks of it in another way.
pub fn withdraws(text: []const u8) bool {
    var b: [4096]u8 = undefined;
    if (text.len > b.len) return true;
    for (text, 0..) |ch, i| {
        if (ch >= 0x80) return true; // (another language, perhaps: not read)
        b[i] = std.ascii.toLower(ch);
    }
    var it = std.mem.tokenizeAny(u8, b[0..text.len], " \t\r\n.,;:!?\"`()<>{}[]/-");
    while (it.next()) |w| if (rules.in(holds ++ " before after first let show confirm forget abort nevermind nvm undo ask revert discard scrap nein nicht non pas pr prs pull push pushing", w)) return true;
    return false;
}

/// One line of ASCII, in small letters; null: no such message.
fn plain(b: *[max]u8, text: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, text, " \t\r\n");
    if (t.len == 0 or t.len > max) return null;
    for (t, 0..) |ch, i| {
        if (ch < 0x20 or ch >= 0x7f) return null;
        b[i] = std.ascii.toLower(ch);
    }
    return b[0..t.len];
}

/// `s` behind one of `from`, where it begins with one.
fn lead(s: []const u8, from: []const []const u8) ?[]const u8 {
    for (from) |l| if (has(u8, s, l) and s.len > l.len and (s[l.len] == ' ' or s[l.len] == ','))
        return std.mem.trimStart(u8, s[l.len..], " ,");
    return null;
}

/// "open a pull request for this"
fn clause(c: []const u8) bool {
    var s = std.mem.trim(u8, c, " ");
    while (lead(s, &leads)) |r| s = r;
    s = lead(s, &.{ "open", "create", "make", "raise", "submit", "file", "put up" }) orelse return false;
    if (lead(s, &.{ "me", "us" })) |r| s = r;
    if (lead(s, &.{ "a", "an", "one", "another" })) |r| s = r;
    while (lead(s, &.{ "new", "draft" })) |r| s = r;
    const rest = for ([_][]const u8{ "pull request", "pull-request", "pr" }) |n| {
        if (has(u8, s, n) and (s.len == n.len or s[n.len] == ' ')) break std.mem.trimStart(u8, s[n.len..], " ");
    } else return false;
    if (std.mem.indexOfScalar(u8, rest, '/') != null) return false; // (another place, perhaps)
    var it = std.mem.tokenizeScalar(u8, rest, ' ');
    const next = it.next() orelse return true;
    return rules.in("for with against to into on please pls now too as from of that titled called about after thanks", next);
}

test "pr words: what asks for one" {
    for ([_][]const u8{
        "open a pull request",                  "make a PR",                             "Push it and open a PR.",                     "open a PR",
        "Fix the parser, then open a PR",       "please create a pull request for this", "can you open a PR?",                         "ok, now raise a draft PR against main",
        "commit, push and make a pull request", "open a PR when you're done",            "once the tests pass, open a PR",             "go ahead and submit a pr",
        "Could you put up a PR for that?",      "fix it, after that open a PR",          "fix the slug & open a pull-request. thanks",
    }) |t| std.testing.expect(asks(t)) catch |e| {
        std.debug.print("no: {s}\n", .{t});
        return e;
    };
}

test "pr words: what does not" {
    for ([_][]const u8{
        "don't open a PR yet",              "do not open a pull request",            "open a PR? not yet",                 "what is a pull request?",
        "how do I open a PR",               "review this PR",                        "open the PR",                        "when the PR is merged, delete the branch",
        "wait before you open a PR",        "never open a PR without asking me",     "if the tests pass, maybe open a PR", "i will open a PR myself",
        "you should not push or open a PR", "the docs say: open a PR",               "add a line saying, open a PR",       "rename the button to open a PR",
        "make the bot fetch and open a PR", "write 'fix, open a PR, done' to notes", "add \"open a PR\" to the list",      "open a PR review",
        "make a PR template",               "open a PR on the upstream repo",        "open a PR in my fork",               "can we open a PR?",
        "open a PR?",                       "fix it\nopen a PR",                     "merge the PR",                       "close the pull request",
        "look at the pull requests",        "once the PR is open, comment on it",    "after you open a PR, stop",          "I opened a PR",
        "open a PR later",                  "open a PR to octo/cat",                 "open a PR after I check it",         "open a PR, but let me read it",
        "öffne a PR, nein: open a PR",
        "(open a PR)",                      "tell me when to open a PR",
    }) |t| std.testing.expect(!asks(t)) catch |e| {
        std.debug.print("yes: {s}\n", .{t});
        return e;
    };
    for ([_][]const u8{ "don't open it", "wait", "no, leave that", "actually hold off", "is the PR needed?", "stop", "not yet" }) |t| try std.testing.expect(withdraws(t));
    for ([_][]const u8{ "yes, go on", "also fix the typo in the header", "go ahead" }) |t| try std.testing.expect(!withdraws(t));
}
