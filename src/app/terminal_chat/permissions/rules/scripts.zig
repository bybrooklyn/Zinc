//! Commands inside commands: shells, interpreters, wrappers, readers.
const std = @import("std");
const words_zig = @import("../words.zig");
const net = @import("../rules_net.zig");
const links = @import("../rules_links.zig");
const rules = @import("../rules.zig");
const words_zig_zig = @import("words.zig");
const command_lists = @import("command_lists.zig");
pub const Word = rules.Word;
pub const Allocator = rules.Allocator;
pub const eql = rules.eql;
const Verdict = rules.Verdict;
const Ctx = rules.Ctx;
const one = rules.one;
const setting = rules.setting;
pub const shells = command_lists.shells;
pub const interpreters = command_lists.interpreters;
pub const words = words_zig_zig.words;
const wrappers = command_lists.wrappers;
pub const in = words_zig_zig.in;
pub const name = words_zig_zig.name;
pub const long = words_zig_zig.long;
pub const short = words_zig_zig.short;

pub fn script(c: *Ctx, text: []const u8) Allocator.Error!Verdict {
    c.depth += 1;
    defer c.depth -= 1;
    if (c.depth > 8) return c.dim();
    const s = try words_zig.parse(c.a, text, c.at.home);
    var v: Verdict = .run;
    var fetches = false; // a download, and in the same line something that runs a file
    var starts = false;
    var judged = false;
    defer c.more = c.more or (judged and v == .ask);
    for (s.cmds) |x| {
        const this = try one(c, x);
        judged = judged or this == .judge;
        v = v.worse(this);
        try c.sets.appendSlice(c.a, x.sets);
        if (x.words.len == 0) continue;
        const n = name(x.words[0]);
        fetches = fetches or (in("curl wget aria2c", n) and !(c.at.auto and net.home(x.words))); // (its own server's answer is no download)
        starts = starts or in(shells ++ interpreters ++ " chmod", n) or std.mem.startsWith(u8, x.words[0].text, "./") or std.mem.startsWith(u8, x.words[0].text, "/tmp");
        c.temp = c.temp or eql(u8, n, "mktemp");
    }
    if (!c.outside) return v;
    if (fetches and starts) v = v.worse(.{ .ask = "It downloads something and runs it." });
    if (v == .ask) return v;
    const o = s.odd orelse return v;
    return if (s.hidden) .{ .ask = o } else c.dim();
}

/// `env X=1 cmd`, `timeout 5 cmd`, `bash -c '...'`: what counts is the command in it.
pub fn unwrapped(c: *Ctx, w: []const Word, n: []const u8) !?Verdict {
    if (in(shells, n)) {
        var i: usize = 1;
        while (i < w.len) : (i += 1) {
            const t = w[i].text;
            if (t.len < 2 or (t[0] != '-' and t[0] != '+')) return null;
            if (w[i].unknown or w[i].glob or t[0] == '+' or std.mem.indexOfNone(u8, t[1..], "celuxvo") != null) return if (in("--version --help", t)) null else c.stuck();
            const named = std.mem.indexOfScalar(u8, t, 'o') != null; // -eo pipefail
            if (std.mem.indexOfScalar(u8, t, 'c') != null) {
                const at = i + 1 + @as(usize, @intFromBool(named));
                if (at >= w.len or w[at].unknown or w[at].glob) return c.stuck();
                const v = try script(c, w[at].text);
                return if (in("bash sh dash ksh mksh ash", n)) v else v.worse(c.stuck()); // zsh and fish have words of their own
            }
            if (named) i += 1;
        }
        return null;
    }
    if (eql(u8, n, "command") and w.len > 1 and in("-v -V", w[1].text)) return .run;
    if (eql(u8, n, "arch")) for (w[1..]) |x| if (eql(u8, x.text, "-e")) return c.stuck(); // (a variable for it)
    const own = for (wrappers) |x| {
        if (eql(u8, x[0], n)) break x;
    } else return null;
    var v: Verdict = .run;
    var i: usize = 1;
    while (i < w.len) : (i += 1) {
        const t = w[i].text;
        if (t.len > 0 and t[0] == '-') {
            if (w[i].unknown or w[i].glob) return c.stuck();
            if (in(own[1], t) or long(t, "--signal") or long(t, "--kill-after")) {
                if (std.mem.startsWith(u8, t, "--") and std.mem.indexOfScalar(u8, t, '=') == null and !in(own[1], t)) i += 1;
                continue;
            }
            if (in(own[2], t)) { // its value is the next word
                i += 1;
                continue;
            }
            if (t.len > 2 and t[1] != '-' and in(own[2], t[0..2])) continue;
            if (eql(u8, n, "nice") and std.mem.indexOfNone(u8, t[1..], "0123456789") == null) continue;
            return c.stuck();
        }
        if (eql(u8, n, "env")) if (std.mem.indexOfScalar(u8, t, '=')) |e| {
            if (c.outside) v = v.worse(setting(.{ .name = t[0..e], .value = .{ .text = t[e + 1 ..] } }, true));
            if (v != .run) c.whole = false;
            continue;
        };
        if (eql(u8, n, "timeout") and i + 1 < w.len) i += 1; // (.5 and inf are times too)
        return v.worse(try words(c, w[i..]));
    }
    return if (eql(u8, n, "env") and c.outside) .{ .ask = "It prints every variable, logins too." } else v;
}

pub fn interpreter(c: *Ctx, w: []const Word, n: []const u8) Verdict {
    const how: Verdict = .judge; // a program written on the spot: the judge reads it (and key() has no name for it)
    for (w[1..]) |x| {
        const t = x.text;
        if (eql(u8, t, "-")) return how;
        if (t.len > 0 and t[0] == '-') {
            if (in("--version --help -V --test", t)) return .judge;
            if (eql(u8, t, "-m")) return net.others(c, w, n).worse(.judge); // python -m
            if (short(t, "cerpEnlRB") or long(t, "--eval") or long(t, "--print") or long(t, "--run")) return how;
            continue;
        }
        if (in("bun deno", n)) return if (in("x eval repl", t)) how else net.others(c, w, n).worse(.judge);
        return .judge; // a script
    }
    return how; // from its input
}

/// The readers with an option that writes or starts something.
pub fn reader(w: []const Word, n: []const u8) Verdict {
    const starts: Verdict = .judge;
    var plain: usize = 0;
    for (w[1..], 1..) |x, i| {
        const t = x.text;
        if (t.len == 0) continue;
        if (t[0] != '-' or t.len == 1) plain += 1;
        if (x.glob and std.mem.indexOfScalar(u8, "*?[", t[0]) != null) return .judge; // a file's name can be an option
        if (eql(u8, n, "rg")) if (long(t, "--pre") or long(t, "--hostname-bin")) return starts;
        if (eql(u8, n, "rg")) if (short(t, "u.L") or long(t, "--hidden") or long(t, "--no-ignore") or long(t, "--follow")) return .judge;
        if (eql(u8, n, "rg") and links.hiddenGlob(w[i..])) return .judge; // (such a pattern goes over what rg leaves out)
        if (eql(u8, n, "diff") and (short(t, "r") or long(t, "--recursive"))) return .judge;
        if (in("grep egrep fgrep zgrep", n)) if (short(t, "d") or long(t, "--directories")) return .judge;
        if (eql(u8, n, "find")) if (in("-exec -execdir -ok -okdir -delete -fprint -fprint0 -fprintf -fls -files0-from", t)) return starts;
        if (in("fd fdfind", n)) if (short(t, "xX") or long(t, "--exec") or long(t, "--exec-batch")) return starts;
        if ((eql(u8, n, "sort") and long(t, "--files0-from")) or (eql(u8, n, "strings") and t[0] == '@')) return .{ .ask = "It reads the files that another file names." };
        if (eql(u8, n, "sort")) if (long(t, "--compress-program") or long(t, "--output") or short(t, "o")) return starts;
        if (eql(u8, n, "date")) if (t[0] != '+' and !in("-u -R -I --utc", t)) return .judge;
        if (eql(u8, n, "jq") and std.ascii.findIgnoreCase(t, "env") != null) return .{ .ask = "It prints variables, logins too." };
        if (eql(u8, n, "jq") and (short(t, "fL") or long(t, "--from-file") or long(t, "--library-path") or std.mem.indexOf(u8, t, "import") != null or std.mem.indexOf(u8, t, "include") != null)) return .judge;
        if (in("grep egrep fgrep zgrep", n)) if (short(t, "rR") or long(t, "--recursive") or long(t, "--dereference-recursive")) return .judge;
    }
    if (eql(u8, n, "uniq") and plain > 1) return starts;
    if (eql(u8, n, "sed")) return if (sedReads(w)) .run else starts;
    if (in("awk gawk mawk", n)) for (w[1..]) |x| {
        for ([_][]const u8{ "system", "|", ">", "getline", "ENVIRON", "PROCINFO", "SYMTAB", "ARG", "@" }) |s| if (std.mem.indexOf(u8, x.text, s) != null) return starts;
        if (x.text.len > 0 and x.text[0] == '-' and !std.mem.startsWith(u8, x.text, "-F")) return starts;
    };
    return .run;
}

/// sed that prints lines (`5,9p`) or changes text on its way through (`s/a/b/g`): its other
/// commands can write files and start programs.
/// `sed -i` and `perl -pi`: the files that stand there are written.
pub fn inPlace(c: *Ctx, w: []const Word) !void {
    for (w) |x| {
        const t = x.text;
        if (t.len > 1 and t[0] == '-' and (std.mem.startsWith(u8, t, "--in-place") or (t[1] != '-' and std.mem.indexOfScalar(u8, t, 'i') != null))) break;
    } else return;
    for (w) |x| {
        if (x.text.len == 0 or x.text[0] == '-') continue;
        const t = if (x.text[0] == '~') try std.mem.concat(c.a, u8, &.{ c.at.home, x.text[1..] }) else x.text;
        if (try c.there(t) and try c.place(t) != .inside) try c.wrote(t);
    }
}

pub fn sedReads(w: []const Word) bool {
    var i: usize = 1;
    while (i < w.len and in("-n -E -r -u", w[i].text)) i += 1;
    if (i >= w.len) return false;
    const s = w[i].text;
    for (w[i + 1 ..]) |x| if (x.text.len > 0 and x.text[0] == '-') return false;
    if (s.len > 0 and std.mem.trimStart(u8, s, "0123456789,$ ").len <= 1) return std.mem.indexOfScalar(u8, "pdq=", s[s.len - 1]) != null;
    if (s.len < 4 or s[0] != 's' or std.ascii.isAlphanumeric(s[1]) or std.mem.indexOfAny(u8, s, ";\n\\{") != null) return false;
    if (std.mem.countScalar(u8, s, s[1]) != 3) return false;
    return std.mem.trim(u8, s[std.mem.lastIndexOfScalar(u8, s, s[1]).? + 1 ..], "gpI0123456789").len == 0;
}
