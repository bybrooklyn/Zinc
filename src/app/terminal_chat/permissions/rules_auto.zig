//! rules.zig in auto mode, where a question is only for real damage: deleting or writing over what /undo
//! cannot bring back, sending or publishing, root, and files with logins in them. So reading is free
//! wherever it is, and writing where /undo has a copy, where nothing was before, or in a folder for
//! scratch files. What this cannot follow, and programs nobody has looked into, stay with the judge.
const std = @import("std");
const rules = @import("rules.zig");
const places = @import("places.zig");
const agents = @import("../../../agent_tools/permissions/agent_dirs.zig");
const net = @import("rules_net.zig");
const Word = @import("words.zig").Word;
const Ctx = rules.Ctx;
const Verdict = rules.Verdict;
const in = rules.in;
const eql = std.mem.eql;

/// What a command needs that it only has as the user: this computer (its services, its programs), which it
/// gets when the model asks for that; their home, or a login that git or gh has, which it gets by itself.
pub const Needs = enum { none, computer, user, login };

pub fn needs(c: *Ctx, n: Needs) void {
    if (@backingInt(n) > @backingInt(c.needs)) c.needs = n;
}

/// Whether what is written to `path` can come back, or takes nothing away. Never what decides which
/// programs start later: git's own files, an agent's settings, a folder where programs are looked for.
pub fn harmless(c: *Ctx, path: []const u8) !bool {
    return try look(c, path) == .fine;
}

const Look = enum { fine, over, starts, no }; // over: it is an ordinary file, and it would be gone

fn look(c: *Ctx, path: []const u8) !Look {
    if (!c.at.auto or !c.outside) return .no;
    var got: Look = .fine;
    for (c.bases.items) |b| {
        const r = try c.at.real(c.a, b, path) orelse return .no;
        if (places.isSecret(r)) return .no;
        if (c.at.temp(r)) continue;
        const own = !c.at.ground and places.within(r, c.at.root);
        // (by the name it is said with too: the folder can be a link to another one)
        if (rules.inGit(r) or agents.of(if (own) r[c.at.root.len..] else r) or agents.of(path) or (own and try agents.holds(c.a, c.at.io, c.at.root, r))) {
            try c.mayWrite(path); // (one that decides over an agent's rights has a reason of its own)
            return .starts;
        }
        if (own) {
            if (!c.at.kept) return .no;
            if (try rules.over(c, .{ .text = path }) != null) got = .over; // (so large that nobody has a copy)
            continue;
        }
        if (try c.at.of(c.a, "/", r) != .plain or rules.ofSystem(r)) return .no;
        if (byName(r)) return .starts;
        needs(c, .user);
        if (c.at.dots) |d| if (try d.keep(c.at.io, r)) continue; // (a copy goes into the home's account for /undo)
        if (!try c.at.old(c.a, r)) continue; // nothing is there, or it was made in this chat
        if (!printed(std.fs.path.basename(r))) got = .over;
    }
    return got;
}

/// What a command prints into by habit, each time anew: run.log, log6.txt, x.out, a lock.
fn printed(n: []const u8) bool {
    for ([_][]const u8{ ".log", ".tmp", ".pid", ".lock", ".out", ".err" }) |e| if (std.mem.endsWith(u8, n, e)) return true;
    return std.mem.endsWith(u8, n, ".txt") and (std.mem.startsWith(u8, n, "log") or std.mem.startsWith(u8, n, "out"));
}

/// Files that start programs by themselves, or are found as one.
pub fn starts(r: []const u8) bool {
    return agents.of(r) or byName(r);
}

/// In a folder where programs are looked for by their name. (A project's own bin/ is none.)
fn byName(r: []const u8) bool {
    const dir = std.fs.path.dirname(r) orelse return false;
    if (std.mem.endsWith(u8, dir, "/bin") or std.mem.endsWith(u8, dir, "/sbin")) return true;
    var on = std.mem.splitScalar(u8, if (std.c.getenv("PATH")) |p| std.mem.span(p) else "", ':');
    while (on.next()) |p| if (p.len > 1 and (eql(u8, std.mem.trimEnd(u8, p, "/"), dir) or eql(u8, std.mem.trimEnd(u8, p, "/"), r))) return true;
    return false;
}

/// A write to `path`, which is no place of logins: free, or why it is asked about. Null: the usual rules.
pub fn write(c: *Ctx, path: []const u8, add: bool) !?Verdict {
    return switch (try look(c, path)) {
        .fine => .run,
        .over => if (add or try c.granted(path, .write)) .run else blk: {
            try c.noteAskedPath(path, .write);
            break :blk .{ .ask = try std.fmt.allocPrint(c.a, "It writes over {s}, and /undo has no copy of that.", .{path}) };
        },
        .starts => .{ .ask = try std.fmt.allocPrint(c.a, "It changes which programs start later: {s}.", .{path}) },
        .no => null,
    };
}

/// The same for a path that a program is only given, and may write: over an old file it is the judge's.
pub fn given(c: *Ctx, path: []const u8) !?Verdict {
    return switch (try look(c, path)) {
        .fine => .run,
        .starts => try write(c, path, false),
        else => null,
    };
}

const bundle = "0123456789cxtzjJvfkpCdnqolrm"; // tar's and unzip's letters that start nothing and stay where they are

/// The programs that only make, copy, move or change the files they name. Null: the usual rules.
pub fn writer(c: *Ctx, w: []const Word, n: []const u8) !?Verdict {
    if (!c.at.auto or !c.outside) return null;
    for (w[1..]) |x| if (x.unknown or x.glob) return null;
    if (eql(u8, n, "rm")) return if (try reach(c)) .run else null; // (what cannot come back was asked about before this)
    if (in("tar unzip gzip gunzip xz unxz zstd bzip2 patch split csplit", n)) {
        // (tar has options that start programs, or leave the folder)
        for (w[1..]) |x| if (x.text.len > 1 and x.text[0] == '-') {
            if (x.text[1] == '-') {
                if (!in("--strip-components --exclude --directory --verbose --decompress --keep --force --quiet --stdout", std.mem.sliceTo(x.text, '='))) return null;
            } else if (std.mem.indexOfNone(u8, x.text[1..], bundle) != null) return null;
        };
        if (eql(u8, n, "tar")) {
            // its first word is one of options without a dash, too
            if (w.len > 1 and w[1].text.len > 0 and w[1].text[0] != '-' and std.mem.indexOfNone(u8, w[1].text, bundle) != null) return null;
            for (w[1..]) |x| {
                if (std.mem.indexOfScalar(u8, x.text, ':') != null) return null; // host:x.tar is on another computer
                if (std.mem.startsWith(u8, x.text, "--directory=") and try c.place(x.text["--directory=".len..]) != .inside) return null;
            }
        }
        for (w[1..]) |x| if (x.text.len > 0 and x.text[0] != '-' and (try c.place(x.text) != .inside or try look(c, x.text) == .starts)) return null;
        return if (try reach(c)) .run else null;
    }
    if (!in("mkdir touch ln cp mv install tee truncate chmod rmdir", n)) return null;
    var l: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (i < w.len) : (i += 1) {
        const t = w[i].text;
        if (t.len == 0) return null;
        if (t[0] != '-') try l.append(c.a, t) else {
            if (rules.short(t, "tTS")) return null;
            // (a long one can be cut short, name another place, or start a program: --strip-program)
            if (std.mem.startsWith(u8, t, "--") and !in("-- --parents --verbose --recursive --force --no-clobber --archive --preserve --no-preserve --no-dereference --dereference --symbolic --relative --update --mode --owner --group --append --size --no-create --directory --no-target-directory --compare --strip --ignore-fail-on-non-empty --reflink --sparse --link --symbolic-link --backup --strip-trailing-slashes --changes --quiet --silent", std.mem.sliceTo(t, '='))) return null;
            if (rules.short(t, "mog") and in("mkdir install", n)) i += 1; // its value
            if (eql(u8, n, "truncate") and eql(u8, t, "-s")) i += 1;
        }
    }
    if (l.items.len == 0) return null;
    var v: Verdict = .run;
    if (in("ln cp mv install", n)) {
        if (l.items.len < 2) return null;
        const to = l.pop().?;
        const folder = try rules.isFolder(c, to);
        for (l.items) |from| {
            if (eql(u8, n, "mv") and !try movable(c, from)) return null;
            if (std.mem.endsWith(u8, from, "/.") or in(". ..", std.fs.path.basename(from))) return null;
            if (!eql(u8, n, "ln") and try rules.args(c, &.{.{ .text = from }}, .read) != .run) return null; // (a copy of a login is one)
            v = v.worse(try write(c, if (folder) try std.fs.path.join(c.a, &.{ to, std.fs.path.basename(from) }) else to, false) orelse return null);
            // a link to what programs read later is as good as writing it
            if (eql(u8, n, "ln") and try c.place(from) != .inside and try c.place(from) != .plain) return null;
        }
        return v;
    }
    if (eql(u8, n, "chmod")) {
        _ = l.orderedRemove(0); // the rights
        for (l.items) |p| if (try c.place(p) != .inside) return null;
        return if (l.items.len > 0) .run else null;
    }
    for (l.items) |p| v = v.worse(try write(c, p, eql(u8, n, "touch") or eql(u8, n, "mkdir") or (eql(u8, n, "tee") and rules.anyFlag(w, "-a", "--append"))) orelse return null);
    return v;
}

/// What is moved away comes back with /undo, or is scratch. (The user's own elsewhere: the judge.)
fn movable(c: *Ctx, path: []const u8) !bool {
    if (try c.place(path) != .inside) return false;
    for (c.bases.items) |b| {
        const r = try c.at.real(c.a, b, path) orelse return false;
        if (rules.inGit(r) or agents.of(if (places.within(r, c.at.root)) r[c.at.root.len..] else r)) return false;
    }
    return true;
}

/// All that a command makes where it stands is in the project, where /undo has it, or is scratch.
pub fn reach(c: *Ctx) !bool {
    for (c.bases.items) |b| {
        if (c.at.temp(b)) continue;
        if (c.at.ground or !places.within(b, c.at.root) or !c.at.kept) return false;
    }
    return true;
}

/// `sed -i 's/a/b/' x`: free where the file is.
pub fn sed(c: *Ctx, w: []const Word) !?Verdict {
    if (!c.at.auto or !c.outside) return null;
    var l: std.ArrayList(Word) = .empty;
    var place = false;
    for (w) |x| {
        if (x.unknown or x.glob) return null;
        if (in("-i --in-place", x.text)) place = true else try l.append(c.a, x);
    }
    if (!place or !rules.sedReads(l.items)) return null;
    var i: usize = 1;
    while (i < l.items.len and in("-n -E -r -u", l.items[i].text)) i += 1;
    if (i + 1 >= l.items.len) return null;
    var v: Verdict = .run;
    for (l.items[i + 1 ..]) |x| v = v.worse(try write(c, x.text, false) orelse return null);
    return v;
}

/// dd between ordinary files. (To a disk it asks as ever.)
pub fn dd(c: *Ctx, w: []const Word) !?Verdict {
    if (!c.at.auto or !c.outside) return null;
    var v: Verdict = .run;
    for (w[1..]) |x| {
        if (x.unknown or x.glob) return null;
        const e = std.mem.indexOfScalar(u8, x.text, '=') orelse return null;
        const k = x.text[0..e];
        const p = x.text[e + 1 ..];
        if (eql(u8, k, "if")) {
            if (in("/dev/zero /dev/urandom /dev/random", p)) continue;
            v = v.worse(try rules.args(c, &.{.{ .text = p }}, .read));
        } else if (eql(u8, k, "of")) {
            if (!eql(u8, p, "/dev/null")) v = v.worse(try write(c, p, false) orelse return null);
        }
    }
    return v;
}

/// rsync's words without the names that it is to leave out.
pub fn copied(c: *Ctx, w: []const Word) ![]const Word {
    var l: std.ArrayList(Word) = .empty;
    for (w, 0..) |x, i| {
        if (i > 0 and in("--exclude --include --filter -f", w[i - 1].text)) continue;
        if (std.mem.startsWith(u8, x.text, "--exclude=") or std.mem.startsWith(u8, x.text, "--include=")) continue;
        try l.append(c.a, x);
    }
    return l.items;
}

/// Programs that only tell of this computer, of what runs on it and what is installed. Null: it does more,
/// or an option is not known here.
pub fn looks(c: *Ctx, w: []const Word, n: []const u8) ?Verdict {
    if (!c.at.auto or !c.outside) return null;
    for (w[1..]) |x| if (x.unknown and x.loose) return null;
    const a1 = if (w.len > 1) w[1].text else "";
    const a2 = if (w.len > 2) w[2].text else "";
    const ok = if (eql(u8, n, "fuser"))
        !rules.anyFlag(w, "-kKi", "--kill")
    else if (in("pgrep pidof lsof ss netstat lsusb lspci sensors uptime dmesg who w last lscpu lsblk sw_vers system_profiler vm_stat arp", n))
        !(eql(u8, n, "dmesg") and rules.anyFlag(w, "-cCDEn", "--clear")) and !(eql(u8, n, "ss") and (rules.anyFlag(w, "-KD", "--kill") or rules.anyFlag(w, "-K", "--diag"))) // (-D writes a file)
    else if (eql(u8, n, "ps")) blk: { // `ps e` has every program's variables
        // (`-axe` is `axe` to it, as no user is called x; and on a Mac it is -E)
        for (w[1..]) |x| if (x.text.len > 1 and x.text[0] == '-' and x.text[1] != '-' and x.text[1] != 'o' and (std.mem.indexOfScalar(u8, x.text, 'E') != null or (std.mem.indexOfScalar(u8, x.text, 'e') != null and std.mem.indexOfScalar(u8, x.text, 'x') != null))) break :blk false;
        for (w[1..], 0..) |x, i| if (x.text.len > 0 and x.text[0] != '-' and !in("-o -p -C -u -U -g -G -t --pid --ppid --user --format --sort -N", w[i].text) and std.mem.indexOfScalar(u8, x.text, 'e') != null and std.mem.indexOfNone(u8, x.text, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ") == null) break :blk false;
        break :blk true;
    } else if (eql(u8, n, "nvidia-smi")) blk: {
        for (w[1..]) |x| if (x.text.len > 0 and x.text[0] == '-' and !in("-q -L -i -d -l -lms -x --query --list-gpus --id --display --loop --format", std.mem.sliceTo(x.text, '=')) and !std.mem.startsWith(u8, x.text, "--query-")) break :blk false;
        break :blk true;
    } else if (eql(u8, n, "systemctl"))
        verb(w, "--user --system --no-pager --no-legend --full -l --all -a --plain --failed --value --quiet -q", "-n --lines -t --type -p --property --state -o --output", "status show cat is-active is-enabled is-failed list-units list-unit-files list-timers list-jobs list-dependencies list-sockets get-default")
    else if (eql(u8, n, "journalctl"))
        verb(w, "--user --system --no-pager -b --boot -k --dmesg -r --reverse -e -x -q --quiet -a --all -f --follow --list-boots --disk-usage -ex -xe -xeu -eu", "-u --unit --user-unit -n --lines -S --since -U --until -p --priority -o --output -g --grep -t --identifier", null)
    else if (in("docker podman", n))
        (in("ps images logs version info top stats port", a1) and !in("-H --host", a1)) or (in("network volume image container", a1) and eql(u8, a2, "ls")) or (eql(u8, a1, "compose") and in("ps logs ls images", a2))
    else if (eql(u8, n, "brew"))
        in("list ls info search outdated deps leaves config doctor uses desc cat --version -v --prefix --cellar --repository", a1)
    else if (in("pacman yay paru", n))
        std.mem.startsWith(u8, a1, "-Q") or std.mem.startsWith(u8, a1, "-F") or in("-Ss -Si -Sii -Sg -V --version --query", a1)
    else if (eql(u8, n, "dpkg"))
        in("-l -L -S -s --list --listfiles --search --status --version --print-architecture", a1)
    else if (in("apt apt-cache", n))
        in("list show search policy depends rdepends madison --version", a1) and
            only(w[2..], "--installed --upgradable --upgradeable --manual-installed -a --all-versions --no-all-versions -n --names-only -f --full -i --important --recurse -q --quiet") // (-o names a program)
    else if (in("dnf yum zypper", n))
        in("list info search repolist provides --version", a1) and
            only(w[2..], "--installed --available --updates --upgrades --extras --obsoletes --recent --all --showduplicates --enabled --disabled -q --quiet -v --verbose -C --cacheonly") // (--setopt names plugins)
    else if (eql(u8, n, "rpm"))
        std.mem.startsWith(u8, a1, "-q") and for (w[1..]) |x| { // (--pipe, --define and -E start programs)
            if (std.mem.indexOf(u8, x.text, "%(") != null) break false;
            if (x.text.len < 2 or x.text[0] != '-') continue;
            if (x.text[1] != '-' and std.mem.indexOfNone(u8, x.text[1..], "qailfpdcsvRL") == null) continue;
            if (!in("--all --info --list --file --package --requires --provides --changelog --last --scripts --docfiles --configfiles --state --whatprovides --whatrequires --recommends --conflicts --obsoletes --queryformat --qf", std.mem.sliceTo(x.text, '='))) break false;
        } else true
    else if (in("flatpak snap", n))
        in("list info search --version version", a1)
    else if (eql(u8, n, "launchctl"))
        in("list print print-disabled version", a1)
    else if (eql(u8, n, "pmset"))
        eql(u8, a1, "-g")
    else if (eql(u8, n, "xcode-select"))
        in("-p --print-path -v --version", a1)
    else if (eql(u8, n, "softwareupdate"))
        in("-l --list --history", a1)
    else if (eql(u8, n, "scutil"))
        in("--get --dns --proxy --nwi", a1)
    else if (eql(u8, n, "networksetup"))
        std.mem.startsWith(u8, a1, "-get") or std.mem.startsWith(u8, a1, "-list")
    else if (eql(u8, n, "tailscale"))
        in("status ip version ping netcheck", a1)
    else if (eql(u8, n, "crontab"))
        eql(u8, a1, "-l") and w.len == 2
    else if (in("timedatectl hostnamectl localectl loginctl", n))
        w.len == 1 or in("status show", a1) or std.mem.startsWith(u8, a1, "list-")
    else if (eql(u8, n, "gsettings"))
        std.mem.startsWith(u8, a1, "list-") or in("get range describe", a1)
    else if (eql(u8, n, "ifconfig"))
        w.len <= 2
    else if (eql(u8, n, "ip"))
        !for (w[1..]) |x| {
            if (in("add del delete set flush change replace append exec save restore up down", x.text)) break true;
        } else false
    else if (eql(u8, n, "sysctl"))
        !for (w[1..]) |x| {
            if (std.mem.indexOfScalar(u8, x.text, '=') != null or (rules.short(x.text, "wpfr") or rules.long(x.text, "--write") or rules.long(x.text, "--load") or rules.long(x.text, "--system"))) break true;
        } else false
    else
        return null;
    if (!ok) return null;
    needs(c, .user); // (from inside it sees only itself)
    return .run;
}

/// No other options than `flags` among them.
fn only(w: []const Word, flags: []const u8) bool {
    for (w) |x| if (x.text.len > 0 and x.text[0] == '-' and !in(flags, x.text)) return false;
    return true;
}

/// The first word that is neither an option nor an option's value is one of `verbs` (null: there is none),
/// and all options are known.
fn verb(w: []const Word, flags: []const u8, valued: []const u8, verbs: ?[]const u8) bool {
    var i: usize = 1;
    var found = false;
    while (i < w.len) : (i += 1) {
        const t = w[i].text;
        if (t.len == 0) return false;
        if (t[0] == '-') {
            if (in(flags, t)) continue;
            const e = std.mem.indexOfScalar(u8, t, '=');
            if (in(valued, if (e) |k| t[0..k] else t)) {
                if (e == null) {
                    i += 1;
                    if (i >= w.len or (w[i].text.len > 0 and w[i].text[0] == '-')) return false; // (its value may not be one: then this would be an option)
                }
                continue;
            }
            if (t.len > 2 and t[1] != '-' and in(valued, t[0..2])) continue; // -n50
            if (t[1] == 'b' and std.mem.indexOfNone(u8, t[2..], "-0123456789") == null) continue; // -b-1
            return false;
        }
        const l = verbs orelse return false;
        if (!found and !in(l, t)) return false;
        found = true;
    }
    return found or verbs == null;
}

test {
    _ = @import("rules_auto_test.zig");
}
