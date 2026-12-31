//! rules.zig for git: what throws work away, what reads, what the judge sees.
const std = @import("std");
const rules = @import("rules.zig");
const words_zig = @import("words.zig");
const places = @import("places.zig");
const Word = words_zig.Word;
const Ctx = rules.Ctx;
const Verdict = rules.Verdict;
const in = rules.in;
const long = rules.long;
const short = rules.short;
const gitbox = @import("../../../agent_tools/git/gitbox.zig");
const auto = @import("rules_auto.zig");
const eql = std.mem.eql;

/// The command's own words: `git -C x log -3` is `log -3`.
pub fn sub(w: []const Word) []const Word {
    var i: usize = 1;
    while (i < w.len) : (i += 1) {
        const t = w[i].text;
        if (t.len == 0 or t[0] != '-') return w[i..];
        if (in("-C -c --git-dir --work-tree --namespace --exec-path --config-env --super-prefix", t)) i += 1;
    }
    return &.{};
}

/// Why it cannot be taken back, or null. Commits stay in git's log for weeks, but files that
/// were changed and never committed are gone.
pub fn undoes(c: *Ctx, all: []const Word) !?[]const u8 {
    const w = sub(all);
    if (w.len == 0) return null;
    const s = w[0].text;
    const free = c.at.auto;
    // (`git -C ../other reset`: it is another project's account that would have to have it)
    const away = c.outside and for (all[1..]) |x| {
        if (x.text.ptr == s.ptr) break false;
        if (in("-C --git-dir --work-tree", x.text) or long(x.text, "--git-dir") or long(x.text, "--work-tree")) break true;
    } else false;
    const act = if (w.len > 1) w[1].text else "";
    const drops = "It throws away changes that are not committed.";
    const files: ?[]const u8 = if (in("reset clean checkout restore switch checkout-index read-tree rm", s) and !away and c.covered()) null else drops; // /undo has them
    const rewrites = "It rewrites commits.";
    const again: ?[]const u8 = if (c.outside and !free) rewrites else null; // git's log keeps the old ones
    if (eql(u8, s, "reset")) for (w[1..]) |x| if (long(x.text, "--hard") or long(x.text, "--merge") or long(x.text, "--keep") or x.loose) return files;
    if (eql(u8, s, "clean")) {
        for (w[1..]) |x| if (short(x.text, "n") or long(x.text, "--dry-run")) return null;
        for (w[1..]) |x| if (short(x.text, "xX")) return "It deletes files git ignores.";
        return if (files == null) null else "It deletes files git does not know.";
    }
    if (eql(u8, s, "checkout")) {
        if (rules.anyFlag(w, "-fB", "--force") or rules.anyFlag(w, "-p", "--ours") or rules.anyFlag(w, "-p", "--theirs")) return files;
        var made = false; // -b: what follows is a branch
        for (w[1..]) |x| {
            made = made or short(x.text, "b") or long(x.text, "--orphan") or long(x.text, "--track") or eql(u8, x.text, "-t");
            if (eql(u8, x.text, "--") or eql(u8, x.text, ".") or long(x.text, "--pathspec-from-file")) return files;
        }
        if (!made) for (w[1..]) |x| if (x.text.len > 0 and x.text[0] != '-' and try c.there(x.text)) return files;
        return null;
    }
    if (eql(u8, s, "restore")) {
        for (w[1..]) |x| if (long(x.text, "--worktree") or short(x.text, "W")) return files;
        for (w[1..]) |x| if (long(x.text, "--staged") or short(x.text, "S")) return null;
        return files;
    }
    if (eql(u8, s, "switch") and (rules.anyFlag(w, "-fC", "--force") or rules.anyFlag(w, "-f", "--discard-changes") or rules.anyFlag(w, "-C", "--force-create"))) return files;
    if (eql(u8, s, "stash") and in("drop clear", act)) return drops;
    if (free and eql(u8, s, "branch") and rules.anyFlag(w, "-d", "--delete") and !rules.anyFlag(w, "-DfMC", "--force")) return null; // (git keeps one that is merged nowhere)
    if (eql(u8, s, "branch") and (rules.anyFlag(w, "-dDfMC", "--delete") or rules.anyFlag(w, "-f", "--force"))) return "It deletes or overwrites a branch.";
    if (eql(u8, s, "tag") and (rules.anyFlag(w, "-df", "--delete") or rules.anyFlag(w, "-f", "--force"))) return "It deletes or moves a tag.";
    if (eql(u8, s, "rebase") and (c.outside or !in("--continue --skip --abort --quit --edit-todo --show-current-patch", act))) return again;
    if (eql(u8, s, "pull") and rules.anyFlag(w, "-r", "--rebase")) return again;
    if (eql(u8, s, "commit")) for (w[1..]) |x| if (long(x.text, "--amend")) return again;
    if (in("filter-branch filter-repo replace update-ref", s)) return rewrites;
    if (eql(u8, s, "gc") and !c.outside) for (w[1..]) |x| {
        if (long(x.text, "--prune")) break;
    } else return null; // old commits stay for two weeks
    if (in("gc prune prune-packed", s) or (eql(u8, s, "reflog") and in("expire delete", act)) or (eql(u8, s, "maintenance") and !eql(u8, act, ""))) return "It clears out old commits for good.";
    if (eql(u8, s, "worktree") and in("remove prune", act) and !(free and !rules.anyFlag(w, "-f", "--force"))) return "It takes a working folder away.";
    if (eql(u8, s, "submodule") and (eql(u8, act, "deinit") or rules.anyFlag(w, "-f", "--force"))) return drops;
    if (eql(u8, s, "rm")) for (w[1..]) |x| if (short(x.text, "f") or long(x.text, "--force")) return files;
    if (eql(u8, s, "checkout-index") or eql(u8, s, "read-tree")) return files;
    return null;
}

pub const reads = "status log diff show shortlog describe rev-parse rev-list ls-files ls-tree blame annotate cat-file name-rev merge-base cherry range-diff whatchanged grep count-objects show-ref for-each-ref show-branch diff-tree diff-index diff-files check-ignore check-attr verify-commit verify-tag version";
const known = "add commit push pull merge checkout switch branch tag stash cherry-pick revert restore reset clone init mv rm apply am format-patch archive bundle worktree submodule sparse-checkout notes bisect lfs fsck ls-remote stage config remote fetch reflog var rerere help";

/// Outside the sandbox; what undoes() found is asked about already.
pub fn outside(c: *Ctx, all: []const Word) !Verdict {
    const settings: Verdict = .{ .ask = "It changes git's settings, which decide what programs git runs." };
    const free = c.at.auto;
    const was = c.bases;
    defer c.bases = was;
    var i: usize = 1;
    var here = true; // in the project's own repository
    while (i < all.len and all[i].text.len > 0 and all[i].text[0] == '-') : (i += 1) {
        const t = all[i].text;
        if (in("--no-pager -P --no-optional-locks --literal-pathspecs", t)) continue;
        if (in("--version --help", t)) return .run;
        if (i + 1 >= all.len) return c.dim();
        i += 1;
        const v = all[i].text;
        if (eql(u8, t, "-C")) {
            var at: std.ArrayList([]const u8) = .empty;
            for (c.bases.items) |b| try at.append(c.a, try c.at.real(c.a, b, v) orelse return c.dim());
            switch (try c.place(v)) {
                .inside, .plain => {},
                .hidden => if (!free) return c.dim(),
                .above, .unclear => return c.dim(),
                .login, .secret => return .{ .ask = rules.logins },
            }
            c.bases = at;
        } else if (eql(u8, t, "-c")) {
            for ([_][]const u8{ "user.name=", "user.email=", "color.", "core.quotepath=", "core.quotePath=", "advice.", "log.", "diff.renames=" }) |k| {
                if (std.mem.startsWith(u8, v, k)) break;
            } else if (!eql(u8, v, "core.pager=cat")) return settings;
        } else return settings;
    }
    const w = all[@min(i, all.len)..];
    if (w.len == 0) return .run;
    const s = w[0].text;
    for (w) |x| {
        if (std.mem.indexOf(u8, x.text, "ext::") != null) return .{ .ask = "It starts another program through git." };
        for ([_][]const u8{ "--upload-pack", "--receive-pack", "--exec", "--open-files-in-pager", "--ext-diff", "--extcmd" }) |f| if (long(x.text, f)) return .{ .ask = "It starts another program through git." };
    }
    for (c.bases.items) |b| {
        here = here and eql(u8, b, c.at.root);
        if (try gitbox.planted(c.a, c.at.io, c.at.root, b, in("add stage", s))) return .{ .ask = "A git repository in the project has settings that start programs, and they may be the agent's own." };
    }
    // one elsewhere can come out of an archive, settings and all (the project itself is the user's choice)
    for (c.bases.items) |b| if (!@import("places.zig").within(b, c.at.root) or c.at.ground) {
        if (try @import("../../../agent_tools/git/git_starts.zig").what(c.a, c.at.io, b)) |k| return .{ .ask = try std.fmt.allocPrint(c.a, "That git repository starts a program of its own: {s}.", .{k}) };
    };
    // a repository inside the project can be the model's own making, with settings that run a program
    var strange = false;
    if (!here) for (c.bases.items) |b| {
        strange = strange or try nested(c, b);
    };
    const quiet: Verdict = if (strange) .judge else .run;
    if (in("fetch pull push clone ls-remote submodule send-email", s)) auto.needs(c, .login);

    if (in(reads, s)) {
        for (w[1..]) |x| if (long(x.text, "--output") or (eql(u8, s, "grep") and short(x.text, "O"))) return c.dim();
        return quiet.worse(try rules.args(c, w[1..], .read));
    }
    if (free and eql(u8, s, "ls-remote")) return quiet.worse(fetch(w, free));
    if (eql(u8, s, "fetch")) return quiet.worse(fetch(w, free));
    if (eql(u8, s, "branch")) return if (onlyLists(w, "-a -r -v -vv -l --list --all --remotes --show-current --verbose --merged --no-merged --contains")) quiet else changes(c, w, strange);
    if (eql(u8, s, "tag")) return if (w.len == 1 or (w.len > 1 and in("-l --list -n --points-at --contains --merged", w[1].text) and onlyLists(w, "-l --list -n --points-at --contains --merged"))) quiet else changes(c, w, strange);
    if (eql(u8, s, "remote")) return if (w.len == 1 or (w.len == 2 and eql(u8, w[1].text, "-v")) or in("show get-url", w[1].text)) quiet else .{ .ask = "It changes where git sends to and gets from." };
    // (these take the options of `git log`, too: one of them writes what it shows into a file)
    if (in("stash reflog worktree notes", s)) for (w[1..]) |x| if (long(x.text, "--output")) return c.dim();
    if (eql(u8, s, "stash") and w.len > 1 and in("list show", w[1].text)) return quiet;
    if (eql(u8, s, "worktree") and w.len > 1 and eql(u8, w[1].text, "list")) return quiet;
    if (eql(u8, s, "reflog") and (w.len == 1 or eql(u8, w[1].text, "show"))) return quiet;
    if (eql(u8, s, "config")) {
        const k = if (w.len == 2) w[1].text else if (w.len == 3 and in("--get get --get-all", w[1].text)) w[2].text else return settings;
        for ([_][]const u8{ "user.", "branch.", "init.", "remote.", "core." }) |x| if (std.mem.startsWith(u8, k, x)) return quiet;
        if (free and w.len == 3) for ([_][]const u8{ "header", "token", "password", "credential", "secret" }) |x| {
            if (std.ascii.findIgnoreCase(k, x) != null) break;
        } else return quiet;
        return settings;
    }
    if (eql(u8, s, "push")) return push(c, w);
    if (in("send-email imap-send request-pull", s)) return .{ .ask = "It sends a message to somebody." };
    if (std.mem.startsWith(u8, s, "credential")) return .{ .ask = rules.logins };
    if ((in("bisect", s) and w.len > 1 and eql(u8, w[1].text, "run")) or (eql(u8, s, "submodule") and w.len > 1 and eql(u8, w[1].text, "foreach"))) return c.dim();
    if (eql(u8, s, "init")) for (w[1..]) |x| if (long(x.text, "--template")) return settings;
    if (eql(u8, s, "apply")) for (w[1..]) |x| if (long(x.text, "--unsafe-paths")) return c.dim();
    if (eql(u8, s, "clone")) for (w[1..]) |x| if (short(x.text, "cu") or long(x.text, "--config") or long(x.text, "--template")) return settings;
    if (!in(known, s)) return c.dim();
    return changes(c, w, strange);
}

/// Auto mode: a git command that changes no more than git or /undo has: a commit, a branch, a merge,
/// what a clone brings. Its hooks are the user's own, but for those that lie in the project.
fn gets(c: *Ctx, w: []const Word, s: []const u8) !bool {
    for (w[1..]) |x| if (x.unknown and x.loose) return false;
    if (eql(u8, s, "clone")) {
        var n: usize = 0;
        for (w[1..], 0..) |x, i| {
            if (x.text.len == 0) return false;
            if (x.text[0] == '-') {
                if (!in("--depth --branch -b --single-branch --recursive --recurse-submodules --quiet -q --filter --no-checkout -n --bare --mirror --no-tags --progress -v --shallow-submodules", std.mem.sliceTo(x.text, '='))) return false;
                continue;
            }
            if (in("--depth --branch -b --filter", w[i].text)) continue;
            n += 1;
            if (n == 1 and !web(x.text)) return false;
            if (n == 2) return n == 2 and try auto.harmless(c, x.text);
        }
        return n == 1 and try auto.reach(c);
    }
    for (c.bases.items) |b| {
        if (try c.at.of(c.a, "/", b) != .inside) return false; // (another project's: the judge)
        if (!places.within(b, c.at.root)) return false;
    }
    if ((gitbox.plan(c.a, c.at.io, c.at.root, &.{}) catch return false).hooks_inside) return false;
    return (try rules.args(c, w[1..], .write)) == .run;
}

/// An address on the web, not a folder here, and no program (ext::).
fn web(t: []const u8) bool {
    for ([_][]const u8{ "https://", "git@", "ssh://git@" }) |x| if (std.mem.startsWith(u8, t, x)) return !@import("../../../agent_tools/permissions/url_out.zig").carries(if (x[0] == 'h') t else "https://x/");
    return false;
}

/// A git command that writes: in this repository and to files in the project.
fn changes(c: *Ctx, w: []const Word, strange: bool) !Verdict {
    if (c.at.auto and !strange and !in("submodule archive bundle remote lfs", w[0].text) and try gets(c, w, w[0].text)) return .run;
    for (c.bases.items) |b| if (try c.at.of(c.a, "/", b) != .inside) return c.dim();
    return (try rules.args(c, w[1..], .write)).worse(.judge);
}

/// Whether `b` is in the project but not (surely) in the project's own repository.
fn nested(c: *Ctx, b: []const u8) !bool {
    if (!@import("places.zig").within(b, c.at.root)) return false;
    var at = b;
    while (at.len > c.at.root.len) : (at = std.fs.path.dirname(at) orelse return true)
        if (try c.at.exists(c.a, &.{ at, ".git" }) or try c.at.exists(c.a, &.{ at, "HEAD" })) return true;
    return false;
}

fn onlyLists(w: []const Word, flags: []const u8) bool {
    const lists = for (w[1..]) |x| {
        if (in("--list -l --contains --merged --no-merged --points-at", x.text)) break true;
    } else false;
    for (w[1..]) |x| if (x.text.len > 0 and x.text[0] == '-') {
        if (!in(flags, x.text) and !long(x.text, "--sort") and !long(x.text, "--format")) return false;
    } else if (!lists) return false;
    return true;
}

fn fetch(w: []const Word, free: bool) Verdict {
    for (w[1..], 0..) |x, i| {
        const t = x.text;
        if (t.len > 0 and t[0] == '-') {
            if (!in("--all --prune -p --tags -t --quiet -q --verbose -v --dry-run --no-tags -n --unshallow", t) and !std.mem.startsWith(u8, t, "--depth=") and !(free and in("--heads -h --refs --symref --exit-code --get-url --force -f", t))) return .judge;
        } else if (free and (web(t) or (i > 0 and refs(t)))) {
            continue;
        } else for (t) |ch| { // a remote's name, a branch: no address, no path, no a:b
            if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_' and ch != '.' and (ch != '/' or i == 0)) return .judge;
        }
    }
    return .run;
}

/// "main:main", "pull/5/head:pr5", "refs/heads/*"
fn refs(t: []const u8) bool {
    for (t) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "-_./:*+", ch) == null) return false;
    return t.len > 0 and t[0] != '/' and t[0] != '.' and std.mem.indexOf(u8, t, "::") == null;
}

fn push(c: *Ctx, w: []const Word) !Verdict {
    var first = true; // the remote
    for (w[1..], 0..) |x, i| {
        const t = x.text;
        if (short(t, "fd")) return .{ .ask = "It overwrites or deletes what is on the server." };
        for ([_][]const u8{ "--force", "--force-with-lease", "--force-if-includes", "--delete", "--mirror", "--prune" }) |f| if (long(t, f)) return .{ .ask = "It overwrites or deletes what is on the server." };
        if (long(t, "--tags") or long(t, "--follow-tags") or eql(u8, t, "tag") or std.mem.indexOf(u8, t, "refs/tags") != null or version(t)) return .{ .ask = "It pushes a tag, which can publish a release." };
        if (long(t, "--all") or long(t, "--branches")) return .{ .ask = "It pushes every branch." };
        const elsewhere: Verdict = .{ .ask = "It sends the code to an address, not to a known remote." };
        if (long(t, "--repo")) return elsewhere;
        if (t.len == 0 or t[0] == '-' or in("-o --push-option", w[i].text)) continue;
        if (t[0] == '+' or t[0] == ':') return .{ .ask = "It overwrites or deletes what is on the server." };
        if (std.mem.indexOf(u8, t, "://") != null or std.mem.indexOfScalar(u8, t, '@') != null or t[0] == '/' or t[0] == '.') return elsewhere;
        // host:path, and a folder here: a push runs that one's hooks
        if (first and (std.mem.indexOfScalar(u8, t, ':') != null or try c.there(t))) return elsewhere;
        first = false;
    }
    return changes(c, w, true);
}

/// v1.2, 1.2.3-rc1: a release's name.
fn version(t_in: []const u8) bool {
    const t = if (t_in.len > 0 and (t_in[0] | 32) == 'v') t_in[1..] else t_in;
    const n = std.mem.trimStart(u8, t, "0123456789");
    return n.len < t.len and n.len > 1 and n[0] == '.' and std.ascii.isDigit(n[1]);
}
