//! rules.zig for the programs that reach GitHub, package registries and the web.
const std = @import("std");
const rules = @import("rules.zig");
const Word = @import("words.zig").Word;
const Verdict = rules.Verdict;
const in = rules.in;
const long = rules.long;
const short = rules.short;
const eql = std.mem.eql;

fn at(w: []const Word, i: usize) []const u8 {
    return if (i < w.len) w[i].text else "";
}

const Row = struct { what: []const u8, acts: []const u8 };
const looks = [_]Row{
    .{ .what = "pr", .acts = "list view diff checks status" }, .{ .what = "issue", .acts = "list view status" },
    .{ .what = "run", .acts = "list view" },                   .{ .what = "release", .acts = "list view" },
    .{ .what = "repo", .acts = "list view" },                  .{ .what = "workflow", .acts = "list view" },
    .{ .what = "label", .acts = "list" },                      .{ .what = "cache", .acts = "list" },
};
const Ask = struct { what: []const u8, acts: []const u8, why: []const u8 };
const people = "Other people will see what it writes.";
const server = "It changes or deletes something on GitHub that is hard to put back.";
const publishes = "It publishes something.";
const asks = [_]Ask{
    .{ .what = "pr", .acts = "comment review", .why = people },
    .{ .what = "issue", .acts = "comment create new", .why = people },
    .{ .what = "gist", .acts = "create new edit", .why = publishes },
    .{ .what = "pr", .acts = "merge update-branch revert", .why = "It merges into a branch on GitHub." },
    .{ .what = "issue", .acts = "delete transfer", .why = server },
    .{ .what = "release", .acts = "create new edit upload", .why = publishes },
    .{ .what = "release", .acts = "delete delete-asset", .why = server },
    .{ .what = "repo", .acts = "create new fork sync", .why = publishes },
    .{ .what = "repo", .acts = "delete edit rename archive unarchive deploy-key autolink set-default", .why = server },
    .{ .what = "workflow", .acts = "run enable disable", .why = "It starts or stops a workflow on GitHub." },
    .{ .what = "run", .acts = "cancel delete", .why = server },
    .{ .what = "cache", .acts = "delete", .why = server },
    .{ .what = "gist", .acts = "delete rename", .why = server },
    .{ .what = "label", .acts = "delete edit clone", .why = server },
};

/// A `gh` command.
pub fn gh(w: []const Word) Verdict {
    const what = at(w, 1);
    const act = at(w, 2);
    if (w.len == 1 or in("--version --help help version", what)) return .run;
    for (w[1..]) |x| if (std.ascii.findIgnoreCase(x.text, "env") != null and !std.mem.startsWith(u8, x.text, "http")) {
        for (w[1..]) |y| if (short(y.text, "q") or long(y.text, "--jq")) return .{ .ask = "It prints variables, logins too." };
    };
    if (eql(u8, what, "auth")) return if (eql(u8, act, "status") and w.len == 3) .run else .{ .ask = "It shows or changes your GitHub login." };
    if (in("secret variable ssh-key gpg-key alias extension ext config codespace cs attestation", what)) return .{ .ask = "It touches a login or a setting of your GitHub account." };
    if (eql(u8, what, "api")) {
        if (eql(u8, act, "graphql")) return .{ .ask = server };
        for (w[2..], 2..) |x, i| {
            const get = in("GET get HEAD", at(w, i + 1));
            if (eql(u8, x.text, "-X") or eql(u8, x.text, "--method")) {
                if (!get) return .{ .ask = server };
            } else if (short(x.text, "XfFH") or long(x.text, "--method") or long(x.text, "--field") or long(x.text, "--raw-field") or long(x.text, "--input") or long(x.text, "--header") or long(x.text, "--hostname")) return .{ .ask = server };
            if (std.ascii.eqlIgnoreCase(x.text, "graphql")) return .{ .ask = server };
        }
        return .judge;
    }
    if (act.len > 0 and act[0] == '-') return if (in("--help -h", act)) .run else .{ .ask = "An option hides what gh is told to do." }; // gh pr -R a/b merge 5
    for (asks) |r| if (eql(u8, r.what, what) and in(r.acts, act)) return .{ .ask = r.why };
    for (looks) |r| if (eql(u8, r.what, what) and in(r.acts, act)) return look(w[3..]);
    return .judge;
}

/// The options with which a listing stays one: no browser, no other server.
fn look(w: []const Word) Verdict {
    var value = false; // the next word is an option's
    for (w) |x| {
        const t = x.text;
        defer value = !value and in("--json -q --jq --limit -L --state -s --author -A --assignee -a --label -l --search -S --base -B --head -H -R --repo --job -j --branch -b --workflow --status --event -e --commit --user -u", t);
        if (value) {
            if (std.mem.countScalar(u8, t, '/') > 1 and std.mem.indexOfScalar(u8, t, ' ') == null) return .judge; // host/owner/repo
            continue;
        }
        if (t.len > 0 and t[0] == '-') {
            if (std.mem.indexOfScalar(u8, t, '=')) |e| {
                if (!in("--json --jq --limit --state --author --assignee --label --search --base --head --job --branch --workflow --status --event --commit --user", t[0..e])) return .judge;
            } else if (!in("--json -q --jq --limit -L --state -s --author -A --assignee -a --label -l --search -S --base -B --head -H -R --repo --job -j --branch -b --workflow --status --event -e --commit --user -u --comments -c --log --log-failed --name-only --patch --verbose -v --draft --required", t)) return .judge;
        } else if (std.mem.indexOf(u8, t, "://") != null and !std.mem.startsWith(u8, t, "https://github.com/")) return .judge;
    }
    return .run;
}

/// curl, wget, aria2c: getting is judged, sending asks.
pub fn fetch(w: []const Word, n: []const u8) Verdict {
    const sends: Verdict = .judge; // (key() has no name for these)
    for (w[1..], 1..) |x, i| {
        const t = x.text;
        if (eql(u8, n, "curl")) {
            for ([_][]const u8{ "--data", "--data-ascii", "--data-binary", "--data-raw", "--data-urlencode", "--json", "--form", "--form-string", "--upload-file", "--user", "--cookie", "--netrc", "--netrc-file", "--netrc-optional", "--config", "--cert", "--key", "--oauth2-bearer", "--quote", "--unix-socket", "--abstract-unix-socket", "--url-query", "--mail-from", "--telnet-option" }) |f| if (long(t, f)) return sends;
            if (long(t, "--request")) if (!in("GET HEAD", if (std.mem.indexOfScalar(u8, t, '=')) |e| t[e + 1 ..] else at(w, i + 1))) return sends;
            if (long(t, "--header") and login(if (std.mem.indexOfScalar(u8, t, '=')) |e| t[e + 1 ..] else at(w, i + 1))) return sends;
            if (t.len > 1 and t[0] == '-' and t[1] != '-') for (t[1..], 2..) |ch, k| {
                const value = if (k < t.len) t[k..] else at(w, i + 1);
                if (std.mem.indexOfScalar(u8, "dFTubnKEQt", ch) != null) return sends;
                if (ch == 'X' and !in("GET HEAD", value)) return sends;
                if (ch == 'H' and login(value)) return sends;
                if (std.mem.indexOfScalar(u8, "XHoAeCDUcmrwxyYzP", ch) != null) break; // the rest is its value
            };
        } else {
            for ([_][]const u8{ "--post-data", "--post-file", "--body-data", "--body-file", "--method", "--user", "--password", "--http-user", "--http-password", "--load-cookies", "--execute", "--config", "--use-askpass", "--certificate", "--private-key", "--input-file", "--on-download-complete", "--conf-path", "--rpc-secret" }) |f| if (long(t, f)) return sends;
            if (short(t, "ei")) return sends;
            if (long(t, "--header") and login(if (std.mem.indexOfScalar(u8, t, '=')) |e| t[e + 1 ..] else at(w, i + 1))) return sends;
        }
    }
    return .judge;
}

fn login(header: []const u8) bool {
    for ([_][]const u8{ "auth", "token", "cookie", "key", "secret" }) |s| if (std.ascii.findIgnoreCase(header, s) != null) return true;
    return header.len == 0 or header[0] == '@';
}

/// What a package manager, a build or a program nobody knows is told to do, by the usual words.
pub fn others(w: []const Word, n: []const u8) Verdict {
    if (in("docker podman nerdctl", n)) {
        const s = at(w, 1);
        if (eql(u8, s, "compose") and !in("down rm kill exec run push", at(w, 2))) return .judge;
        return if (in("ps images logs version info inspect build stats top", s)) .judge else if (in("push login logout", s)) .{ .ask = "It publishes or signs in." } else .judge;
    }
    var seen: usize = 0;
    for (w[1..]) |x| {
        if (x.text.len == 0 or x.text[0] == '-') continue;
        seen += 1;
        if (seen > 4) break;
        for ([_][]const u8{ "publish", "unpublish", "release", "deploy", "upload", "login", "logout", "adduser", "token", "yank", "push", "owner", "dist-tag", "deprecate", "destroy", "auth", "twine", "config", "env" }) |k| {
            if (!std.ascii.startsWithIgnoreCase(x.text, k)) continue;
            if (x.text.len > k.len and std.ascii.isAlphanumeric(x.text[k.len])) continue;
            return .{ .ask = if (in("login logout adduser token owner auth config env", k)) "It signs in, or shows or changes logins and settings." else "It publishes or deploys something." };
        }
    }
    return .judge;
}
