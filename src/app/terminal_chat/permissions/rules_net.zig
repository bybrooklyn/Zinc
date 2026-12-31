//! rules.zig for the programs that reach GitHub, package registries and the web.
const std = @import("std");
const rules = @import("rules.zig");
const Word = @import("words.zig").Word;
const Verdict = rules.Verdict;
const in = rules.in;
const long = rules.long;
const auto = @import("rules_auto.zig");
const url_out = @import("../../../agent_tools/permissions/url_out.zig");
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

/// More that only looks or fetches, free in auto mode.
const gets = [_]Row{
    .{ .what = "pr", .acts = "checkout" },                          .{ .what = "run", .acts = "watch download" },
    .{ .what = "release", .acts = "download" },                     .{ .what = "repo", .acts = "clone" },
    .{ .what = "search", .acts = "repos issues prs code commits" }, .{ .what = "gist", .acts = "list view" },
    .{ .what = "status", .acts = "" },                              .{ .what = "org", .acts = "list" },
    .{ .what = "ruleset", .acts = "list view check" },              .{ .what = "project", .acts = "list view item-list field-list" },
};

/// The kinds of thing on GitHub: what does not only look at one or fetch it, changes it.
const things = "pr issue release repo run workflow cache gist label project ruleset";

/// A `gh` command. What it asks about is asked each time.
pub fn gh(c: *rules.Ctx, w: []const Word) Verdict {
    const v = told(c, w);
    if (v == .ask) c.anew = true;
    return v;
}

fn told(c: *rules.Ctx, w: []const Word) Verdict {
    const open = c.at.auto and c.outside;
    const what = at(w, 1);
    const act = at(w, 2);
    if (w.len == 1 or in("--version --help help version", what)) return .run;
    for (w[1..]) |x| if (std.ascii.findIgnoreCase(x.text, "env") != null and !std.mem.startsWith(u8, x.text, "http")) {
        for (w[1..]) |y| if (short(y.text, "q") or long(y.text, "--jq")) return .{ .ask = "It prints variables, logins too." };
    };
    if (eql(u8, what, "auth")) return if (eql(u8, act, "status") and w.len == 3) .run else .{ .ask = "It shows or changes your GitHub login." };
    if (in("secret variable ssh-key gpg-key alias extension ext config codespace cs attestation", what)) return .{ .ask = "It touches a login or a setting of your GitHub account." };
    if (eql(u8, what, "api")) {
        if (open and eql(u8, act, "graphql")) return if (asksOnly(w[3..])) .run else .{ .ask = server };
        if (eql(u8, act, "graphql")) return .{ .ask = server };
        const gets_it = open and for (w[2..], 2..) |x, i| { // (then -f is a part of the address)
            if (in("-X --method", x.text) and in("GET get HEAD", at(w, i + 1))) break true;
        } else false;
        for (w[2..], 2..) |x, i| {
            if (gets_it and in("-f --raw-field", x.text)) continue;
            if (open and in("-H --header", w[i - 1].text) and std.ascii.startsWithIgnoreCase(x.text, "accept:")) continue;
            if (open and in("-H --header", x.text) and std.ascii.startsWithIgnoreCase(at(w, i + 1), "accept:")) continue;
            const get = in("GET get HEAD", at(w, i + 1));
            if (eql(u8, x.text, "-X") or eql(u8, x.text, "--method")) {
                if (!get) return .{ .ask = server };
            } else if (short(x.text, "XfFH") or long(x.text, "--method") or long(x.text, "--field") or long(x.text, "--raw-field") or long(x.text, "--input") or long(x.text, "--header") or long(x.text, "--hostname")) return .{ .ask = server };
            if (std.ascii.eqlIgnoreCase(x.text, "graphql")) return .{ .ask = server };
            if (open and x.unknown) return .judge;
        }
        return if (open) .run else .judge;
    }
    if (what.len > 0 and what[0] == '-') return .{ .ask = "An option hides what gh is told to do." };
    if (act.len > 0 and act[0] == '-') return if (in("--help -h", act)) .run else .{ .ask = "An option hides what gh is told to do." }; // gh pr -R a/b merge 5
    for (asks) |r| if (eql(u8, r.what, what) and in(r.acts, act)) return .{ .ask = r.why };
    for (looks) |r| if (eql(u8, r.what, what) and in(r.acts, act)) return look(w[3..]);
    for (gets) |r| if (eql(u8, r.what, what) and (r.acts.len == 0 or in(r.acts, act))) {
        for (w[2..]) |x| if (x.unknown or in("-w --web", x.text)) return .judge;
        return if (open) .run else .judge;
    };
    return if (w.len > 2 and in(things, what)) .{ .ask = "It changes something on GitHub." } else .judge;
}

/// A question to GitHub's other interface, in so many words, and no change.
fn asksOnly(w: []const Word) bool {
    var query = false;
    for (w, 0..) |x, i| {
        if (x.unknown or in("--input --hostname -X --method", x.text)) return false;
        if (std.mem.startsWith(u8, x.text, "query=")) {
            const s = std.mem.trimStart(u8, x.text["query=".len..], " \n\t");
            if (std.ascii.findIgnoreCase(s, "mutation") != null or s.len == 0 or s[0] == '@') return false;
            query = true;
        } else if (i > 0 and in("-F --field", w[i - 1].text) and std.mem.indexOf(u8, x.text, "=@") != null) return false; // (a file's text)
    }
    return query;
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

/// curl, wget, aria2c: getting is judged, or free in auto mode; what sends goes to the judge, who asks
/// when the user did not. To this computer itself nothing is sent anywhere.
pub fn fetch(c: *rules.Ctx, w: []const Word, n: []const u8) Verdict {
    return if (c.at.auto and c.outside) free(c, w, n) else .judge; // (key() has no name for these)
}

fn free(c: *rules.Ctx, w: []const Word, n: []const u8) Verdict {
    var here = true;
    var any = false;
    var value = false; // an option's
    for (w[1..], 0..) |x, i| {
        if (in("-H -A -e --header --user-agent --referer", w[i].text) and url_out.wordsCarry(x.text, &.{})) return .{ .ask = "Something in it looks like a key." };
        defer value = x.text.len > 1 and x.text[0] == '-' and valued(x.text);
        if (x.unknown) return .judge;
        // curl's file:// reads what is on this computer, in any case of letters, and -w can write into a file
        if (std.ascii.findIgnoreCase(x.text, "file:") != null or std.mem.indexOf(u8, x.text, "%output{") != null) return .judge;
        if (std.mem.indexOf(u8, x.text, "w@") != null or (i > 0 and std.mem.startsWith(u8, x.text, "@") and (long(w[i].text, "--write-out") or short(w[i].text, "w")))) return .judge; // (its text from a file)
        const web = std.mem.indexOf(u8, x.text, "://") != null;
        if (!web and (value or (x.text.len > 0 and x.text[0] == '-') or std.mem.indexOfAny(u8, x.text, ".:") == null)) continue;
        any = true;
        if (local(x.text)) auto.needs(c, .computer) else {
            here = false;
            if (url_out.carries(x.text)) return .{ .ask = "An address in it looks like it holds a key." };
        }
    }
    if (any and here) return .run;
    // (what it gets is a new file where it stands)
    if ((!eql(u8, n, "curl") or rules.anyFlag(w, "-OJ", "--remote-name")) and !(auto.reach(c) catch false)) return .judge;
    return switch (sends(w, n)) {
        .nothing => .run,
        .data => .judge,
        .login => .{ .ask = "It sends a login along." },
    };
}

/// The options of these programs whose value is no address.
fn valued(t: []const u8) bool {
    if (std.mem.startsWith(u8, t, "--")) return std.mem.indexOfScalar(u8, t, '=') == null;
    return std.mem.indexOfScalar(u8, "oOHAXdFTumwUePCDcrxyYzbKEtQi", t[t.len - 1]) != null and t[t.len - 1] != 'O';
}

/// Whether `host` gives and takes nothing in, as far as `cmd` goes there: one that only gives, and for a
/// package manager the places that its packages come from. (A script could bring a key of its own.)
pub fn gives(a: std.mem.Allocator, cmd: []const u8, host: []const u8) !bool {
    if (url_out.onlyGives(host)) return true;
    const from = for ([_][]const u8{
        "registry.npmjs.org", "registry.yarnpkg.com", "npm.jsr.io",   "jsr.io",             "deno.land",             "crates.io",       "static.crates.io",   "index.crates.io",     "static.rust-lang.org", "proxy.golang.org",
        "sum.golang.org",     "ziglang.org",          "rubygems.org", "index.rubygems.org", "repo.maven.apache.org", "repo1.maven.org", "plugins.gradle.org", "services.gradle.org", "api.nuget.org",        "conda.anaconda.org",
        "repo.anaconda.com",  "hackage.haskell.org",  "repo.hex.pm",  "packagist.org",      "repo.packagist.org",
    }) |x| {
        if (std.ascii.eqlIgnoreCase(x, host)) break true;
    } else url_out.ofKnown(host);
    if (!from) return false;
    const s = try @import("words.zig").parse(a, cmd, "");
    if (s.odd != null) return false;
    for (s.cmds) |x| if (x.words.len > 0) {
        const n = rules.name(x.words[0]);
        if (in("npm npx pnpm yarn bun bunx deno cargo rustup go zig gem bundle bundler pip pip3 uv uvx poetry pipx mvn gradle gradlew dotnet conda mamba stack cabal mix composer", n)) return true;
    };
    return false;
}

/// Whether all that a request goes to is this computer itself, in so many words.
pub fn home(w: []const Word) bool {
    var any = false;
    for (w[1..]) |x| {
        if (x.unknown) return false;
        if (std.mem.indexOf(u8, x.text, "://") == null and !std.mem.startsWith(u8, x.text, "localhost") and !std.mem.startsWith(u8, x.text, "127.")) continue;
        if (!local(x.text)) return false;
        any = true;
    }
    return any;
}

fn local(url: []const u8) bool {
    var b: [260]u8 = undefined;
    const h = url_out.hostOf(&b, url);
    return in("localhost 127.0.0.1 0.0.0.0 [::1]", h) or std.mem.endsWith(u8, h, ".localhost");
}

pub const Sends = enum { nothing, data, login };

/// What such a request takes along.
pub fn sends(w: []const Word, n: []const u8) Sends {
    var got: Sends = .nothing;
    const curl = eql(u8, n, "curl");
    for (w[1..], 1..) |x, i| {
        const t = x.text;
        const said = if (std.mem.indexOfScalar(u8, t, '=')) |e| t[e + 1 ..] else at(w, i + 1);
        if (long(t, "--header") and !eql(u8, t, "--head") and login(said)) return .login;
        for (if (curl) &curl_logins else &wget_logins) |f| if (long(t, f)) return .login;
        for (if (curl) &curl_data else &wget_data) |f| if (long(t, f)) {
            got = .data;
        };
        if (!curl) {
            if (short(t, "ei")) got = .data;
            continue;
        }
        if (long(t, "--request") and !in("GET HEAD", said)) got = .data;
        if (t.len > 1 and t[0] == '-' and t[1] != '-') for (t[1..], 2..) |ch, k| {
            const value = if (k < t.len) t[k..] else at(w, i + 1);
            if (std.mem.indexOfScalar(u8, "ubnE", ch) != null or (ch == 'H' and login(value))) return .login;
            if (std.mem.indexOfScalar(u8, "dFTKQt", ch) != null or (ch == 'X' and !in("GET HEAD", value))) got = .data;
            if (std.mem.indexOfScalar(u8, "dFTKQtXHoAeCDUcmrwxyYzP", ch) != null) break; // the rest is its value
        };
    }
    return got;
}

const curl_logins = [_][]const u8{ "--user", "--cookie", "--netrc", "--netrc-file", "--netrc-optional", "--cert", "--key", "--oauth2-bearer" };
const curl_data = [_][]const u8{ "--data", "--data-ascii", "--data-binary", "--data-raw", "--data-urlencode", "--json", "--form", "--form-string", "--upload-file", "--config", "--quote", "--unix-socket", "--abstract-unix-socket", "--url-query", "--mail-from", "--telnet-option", "--engine", "--proto-default" };
const wget_logins = [_][]const u8{ "--user", "--password", "--http-user", "--http-password", "--load-cookies", "--use-askpass", "--certificate", "--private-key" };
const wget_data = [_][]const u8{ "--post-data", "--post-file", "--body-data", "--body-file", "--method", "--execute", "--config", "--input-file", "--on-download-start", "--on-download-pause", "--on-download-stop", "--on-download-complete", "--on-download-error", "--on-bt-download-complete", "--conf-path", "--rpc-secret" };
fn login(header: []const u8) bool {
    for ([_][]const u8{ "auth", "token", "cookie", "key", "secret" }) |s| if (std.ascii.findIgnoreCase(header, s) != null) return true;
    return header.len == 0 or header[0] == '@';
}

/// What a package manager, a build or a program nobody knows is told to do, by the usual words.
pub fn others(c: *const rules.Ctx, w: []const Word, n: []const u8) Verdict {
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
            if (c.at.auto and c.outside and in("config env", k)) continue; // (npm config get, conda env list)
            return .{ .ask = if (in("login logout adduser token owner auth config env", k)) "It signs in, or shows or changes logins and settings." else "It publishes or deploys something." };
        }
    }
    return .judge;
}
