//! What a command may do without a question (docs/29). Outside the sandbox it has the user's
//! logins: a few commands always ask, whatever the model thinks of them, plainly reading ones
//! run at once, and the rest goes to the judge (judge.zig), also what this cannot follow. Inside
//! only what takes work away that /undo cannot bring back asks.
const std = @import("std");
const words_zig = @import("words.zig");
const places = @import("places.zig");
const git = @import("rules_git.zig");
const net = @import("rules_net.zig");
const links = @import("rules_links.zig");
const auto = @import("rules_auto.zig");
pub const Word = words_zig.Word;
const Cmd = words_zig.Cmd;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const Verdict = union(enum) {
    run,
    judge,
    ask: []const u8, // why, as a sentence

    pub fn worse(a: Verdict, b: Verdict) Verdict {
        return if (@backingInt(std.meta.activeTag(b)) > @backingInt(std.meta.activeTag(a))) b else a;
    }
};

/// What a check found: `keys` name the commands a judge would see ("git push"), as "always"
/// saves them; not `whole`: something in it has no such name. `more`: beside what asks there is
/// something that a judge would have looked at, and nobody did. `mine`: it reads files of the
/// project; `far`: and it does what only works outside.
pub const Checked = struct { v: Verdict, keys: []const []const u8 = &.{}, whole: bool = true, home: bool = false, into: []const u8 = "", rights: bool = false, more: bool = false, mine: bool = false, far: bool = false, needs: auto.Needs = .none, anew: bool = false };
pub const unread = " It does more than that, and nothing has checked the rest.";
pub const only_reads = "commands that only read";

pub const Ctx = struct {
    a: Allocator,
    keys: std.ArrayList([]const u8) = .empty,
    whole: bool = true,
    home: bool = false, // it names something of the user's outside the project
    into: []const u8 = "", // a file or folder of the user's elsewhere that it writes
    rights: ?[]const u8 = null, // why one that it may write is asked about (dots.zig, `own`)
    system: []const u8 = "", // a place of the system's own that it writes
    more: bool = false,
    mine: bool = false,
    far: bool = false,
    needs: auto.Needs = .none,
    anew: bool = false, // it changes what others see: a yes is for this one time
    named: usize = 0, // the judged commands that went into the two above
    at: *const places.Places,
    outside: bool,
    bases: std.ArrayList([]const u8) = .empty, // the folders a path may be seen from (`cd` can fail)
    ways: std.ArrayList([]const u8) = .empty, // the same as bash calls them, with the links on the way there
    sets: std.ArrayList(words_zig.Set) = .empty,
    temp: bool = false, // `mktemp` runs in it
    shallow: bool = false, // the program leaves hidden folders out
    depth: usize = 0,
    text: []const u8 = "",
    seen: ?*std.ArrayList([]const u8) = null, // the ordinary files and folders elsewhere that it names
    veiled: ?*std.ArrayList([]const u8) = null, // and the others of the home: the sandbox does not show them
    each: ?*std.ArrayList([]const Word) = null, // its commands, out of their wrappers
    sent: ?*std.ArrayList(Sent) = null, // its git and gh commands, and where each runs

    /// For the judge, and nothing of it can be saved as "always".
    pub fn dim(c: *Ctx) Verdict {
        c.whole = false;
        return .judge;
    }

    fn stuck(c: *Ctx) Verdict {
        return if (c.outside) c.dim() else .run;
    }

    /// In the sandbox, or in auto mode: whether /undo has all of the project, so that nothing can get lost in it.
    pub fn covered(c: *Ctx) bool {
        if (c.outside and !c.at.auto) return false;
        if (c.outside) for (c.bases.items) |b| if (!places.within(b, c.at.root)) return false;
        const u = c.at.undo orelse return false;
        return u.covers(c.at.root, "*") catch false;
    }

    /// In a folder where programs keep their data, not their settings.
    fn data(c: *Ctx, path: []const u8) !bool {
        for (c.bases.items) |b| {
            const p = try c.at.real(c.a, b, path) orelse return false;
            for ([_][]const u8{ ".local/share", ".local/state", ".cache", ".var" }) |d| {
                if (places.within(p, try std.fs.path.join(c.a, &.{ c.at.home, d }))) break;
            } else return false;
        }
        return true;
    }

    pub fn place(c: *Ctx, path: []const u8) !places.Place {
        var worst: places.Place = .inside;
        for (c.bases.items) |b| {
            const p = try c.at.of(c.a, b, path);
            if (@backingInt(p) > @backingInt(worst)) worst = p;
            // (of the folders for scratch files only the chat's own shows from inside)
            if (c.at.auto and p == .inside) if (try c.at.real(c.a, b, path)) |r| if (c.at.temp(r) and !places.within(r, c.at.root) and !(@import("builtin").os.tag == .linux and places.within(r, "/tmp"))) auto.needs(c, .user);
            if (@backingInt(p) > @backingInt(places.Place.plain) or (places.within(path, "/tmp") and !places.within(path, c.at.root))) c.far = true;
            if (p == .plain) if (c.seen) |l| if (try c.at.real(c.a, b, path)) |x| try l.append(c.a, x);
            if (c.veiled) |l| if (p == .hidden or p == .login or p == .secret or p == .above) if (try c.at.real(c.a, b, path)) |x| if (places.within(x, c.at.home) and try c.at.exists(c.a, &.{x})) {
                for (l.items) |y| {
                    if (eql(u8, x, y)) break;
                } else try l.append(c.a, x);
            };
            if (p != .inside and !c.home) c.home = if (try c.at.real(c.a, b, path)) |r| places.within(r, c.at.home) else true;
        }
        return worst;
    }

    /// `path` may be written: when it decides over rights, that is remembered.
    pub fn mayWrite(c: *Ctx, path: []const u8) !void {
        const dots = @import("dots.zig");
        if (c.rights == null) for (c.bases.items) |b| {
            const r = try c.at.real(c.a, b, path) orelse continue;
            if (dots.own(c.at.home, r) == .rights) c.rights = try dots.why(c.a, c.at.home, r);
        };
    }

    /// A write to `path`, which is outside the project: remembered when it is the user's, and not in a
    /// folder of data that programs make anew.
    fn wrote(c: *Ctx, path: []const u8) !void {
        for (c.bases.items) |b| {
            const r = try c.at.real(c.a, b, path) orelse continue;
            if (c.system.len == 0 and ofSystem(r)) c.system = r;
            if (!places.within(r, c.at.home)) continue;
            if (c.into.len == 0 and !try c.data(path)) c.into = r;
        }
    }

    /// Whether a pattern can become an option: there is a file whose name begins with "-".
    fn dashes(c: *Ctx, t: []const u8) !bool {
        if (t[0] == '-') return true;
        if (std.mem.indexOfScalar(u8, "*?[", t[0]) == null) return false;
        for (c.bases.items) |b| {
            var d = std.Io.Dir.cwd().openDir(c.at.io, b, .{ .iterate = true }) catch continue;
            defer d.close(c.at.io);
            var it = d.iterate();
            while (it.next(c.at.io) catch return true) |e| if (e.name[0] == '-') return true;
        }
        return false;
    }

    /// Whether a word names something that is there.
    pub fn there(c: *Ctx, path: []const u8) !bool {
        var it = std.mem.splitScalar(u8, path, '/');
        while (it.next()) |x| if (x.len > places.longest) return false;
        for (c.bases.items) |b| {
            const p = try std.fs.path.join(c.a, &.{ if (std.fs.path.isAbsolute(path)) "/" else b, path });
            // (also a link to nothing: what is behind it can be there for the command)
            _ = std.Io.Dir.cwd().statFile(c.at.io, p, .{ .follow_symlinks = false }) catch continue;
            return true;
        }
        return false;
    }
};

pub const logins = "It reads or changes a place where programs keep logins or settings.";

const on_win = @import("builtin").os.tag == .windows;
const ps_rules = @import("ps_rules.zig"); // the commands there are PowerShell's

/// Only what plainly reads in the project runs without a question.
fn powershell(a: Allocator, text: []const u8) !Checked {
    const r = try ps_rules.check(a, text);
    return .{ .v = if (r.why) |w| .{ .ask = w } else if (r.reads) .run else .judge, .whole = false };
}

/// A command outside the sandbox.
pub fn outside(a: Allocator, at: *const places.Places, text: []const u8) !Checked {
    if (on_win) return powershell(a, text);
    return check(a, at, text, true);
}

/// A command inside it: `run`, or `ask`.
pub fn inside(a: Allocator, at: *const places.Places, text: []const u8) !Checked {
    if (on_win) return powershell(a, text);
    return check(a, at, text, false);
}

/// The ordinary files and folders outside the project that a command names: the sandbox shows
/// them to it, to read.
pub fn elsewhere(a: Allocator, at: *const places.Places, text: []const u8) ![]const []const u8 {
    if (on_win) return &.{};
    var l: std.ArrayList([]const u8) = .empty;
    var c: Ctx = .{ .a = a, .at = at, .outside = true, .text = text, .seen = &l };
    try c.bases.append(a, at.root);
    _ = try script(&c, text);
    return l.items;
}

/// What is there of the home that a command names, and that the sandbox does not show to it: to the
/// command it looks as if it were not there.
pub fn veiled(a: Allocator, at: *const places.Places, text: []const u8) ![]const []const u8 {
    var l: std.ArrayList([]const u8) = .empty;
    var c: Ctx = .{ .a = a, .at = at, .outside = true, .text = text, .veiled = &l };
    try c.bases.append(a, at.root);
    _ = try script(&c, text);
    return l.items;
}

/// Every command in it, also those behind env, timeout or bash -c, as far as it can be followed.
pub fn commands(a: Allocator, at: *const places.Places, text: []const u8) ![]const []const Word {
    if (on_win) return &.{};
    var l: std.ArrayList([]const Word) = .empty;
    var c: Ctx = .{ .a = a, .at = at, .outside = true, .text = text, .each = &l };
    try c.bases.append(a, at.root);
    _ = try script(&c, text);
    return l.items;
}

pub const Sent = struct { words: []const Word, dir: []const u8 };

/// The git and gh commands in it, each with the folder it runs in (github.zig).
pub fn sent(a: Allocator, at: *const places.Places, text: []const u8) ![]const Sent {
    if (on_win) return &.{};
    var l: std.ArrayList(Sent) = .empty;
    var c: Ctx = .{ .a = a, .at = at, .outside = true, .text = text, .sent = &l };
    try c.bases.append(a, at.root);
    _ = try script(&c, text);
    return l.items;
}

/// Whether a command can have brought in other people's text: from GitHub outside the sandbox;
/// inside, from whatever it reached, unless only package managers and builds ran. A clone's files
/// are somebody's too, and are read after it.
pub fn foreign(a: Allocator, text: []const u8, out: bool) !bool {
    if (on_win) return (try ps_rules.check(a, text)).foreign;
    const own = "npm pnpm yarn bun cargo rustup go pip pip3 uv zig gem bundle composer mvn gradle dotnet swift mix make just cmake ninja meson git cd mkdir";
    const s = try words_zig.parse(a, text, "");
    for (s.cmds) |x| {
        if (x.words.len == 0) continue;
        const n = name(x.words[0]);
        if (eql(u8, n, "git")) for (x.words[1..]) |w| if (eql(u8, w.text, "clone")) return true;
        if (!out) {
            if (!in(own, n) and !in(reads, n) and !in(lists, n)) return true;
        } else if (in("curl wget aria2c bash sh env timeout nohup nice ionice setsid stdbuf time exec", n) or (eql(u8, n, "command") and x.words.len > 2 and !in("-v -V", x.words[1].text))) {
            return true;
        } else if (eql(u8, n, "gh") and x.words.len > 1 and !eql(u8, x.words[1].text, "auth") and !(x.words.len > 2 and eql(u8, x.words[2].text, "create"))) return true;
    }
    if (s.odd == null) return false;
    if (!out) return true;
    // (as the user: a loop over files is no page. What could have fetched one stands in it by name)
    for ([_][]const u8{ "gh", "curl", "wget", "aria2c", "http", "https", "clone", "ssh", "ftp", "urllib", "requests", "fetch" }) |x| if (hasWord(text, x)) return true;
    return false;
}

/// A file or folder `read_file` may open outside the project.
pub fn readable(a: Allocator, at: *const places.Places, path: []const u8) !bool {
    return try at.of(a, at.root, path) == .plain;
}

fn check(a: Allocator, at: *const places.Places, text: []const u8, out: bool) !Checked {
    if (out and text.len > 24 << 10) return .{ .v = .{ .ask = "It is too long to check." } };
    if (out and usesLogin(text)) return .{ .v = .{ .ask = "It uses a login from your environment." } };
    var c: Ctx = .{ .a = a, .at = at, .outside = out, .text = text };
    try c.bases.append(a, at.root);
    var v = try script(&c, text);
    // The parser here is not bash: what bash expands once more (a[$(x)]=1, RANDOM='a[$(x)]', a
    // backslash before a line's end) got past it. So `run` is for text without any of that.
    if (out and v == .run and !literal(text, at.auto)) {
        v = .judge;
        c.whole = false;
    }
    // more rights, somewhere in what it cannot follow
    if (out and v == .judge and !c.whole) for ([_][]const u8{ "sudo", "doas", "pkexec" }) |x| if (hasWord(text, x) and !(x[0] == 's' and at.sudo != null and at.sudo.?.on)) { // (with /sudo each one is looked at when it starts)
        v = .{ .ask = never[0].why };
    };
    // what decides over an agent's rights: never by the judge, nor by an "always" for something else
    if (out) if (c.rights) |why| {
        v = .{ .ask = why };
    };
    // nor does the judge decide over the system's own files, and the question says which one it is
    if (out and c.system.len > 0 and v != .ask) v = .{ .ask = try std.fmt.allocPrint(a, "It changes the system: {s}.", .{c.system}) };
    return .{ .v = v, .keys = c.keys.items, .whole = c.whole, .home = c.home, .into = c.into, .rights = out and c.rights != null, .more = out and c.more, .mine = c.mine, .far = c.far, .needs = c.needs, .anew = out and c.anew };
}

/// What the system is made of and set up with. (/usr/local and Homebrew's folder are the user's.)
pub fn ofSystem(p: []const u8) bool {
    for ([_][]const u8{ "/usr/local", "/opt/homebrew", "/var/tmp", "/private/var/folders", "/private/var/tmp" }) |d| if (places.within(p, d)) return false;
    for ([_][]const u8{ "/etc", "/usr", "/bin", "/sbin", "/lib", "/lib64", "/boot", "/efi", "/opt", "/var", "/sys", "/System", "/Library", "/private/etc", "/private/var" }) |d| if (places.within(p, d)) return true;
    return false;
}

/// Text that bash takes as it stands: no variable, no command in a command, no assignment, one
/// line. In single quotes a backslash and a lone $ are letters ('foo$'), but $( ${ $[ and ` are
/// not even there: test -v, unset, printf -v, let and read expand a name that holds them.
/// `named`: x=1 as an argument is only text, where no word of the shell's own makes a variable of it.
fn literal(text: []const u8, named: bool) bool {
    const args_ = named and for ([_][]const u8{ "export", "declare", "typeset", "readonly", "local", "let", "eval", "alias", "env" }) |x| {
        if (hasWord(text, x)) break false;
    } else true;
    var start = true; // of a word
    var first = true; // of a command
    var i: usize = 0;
    while (i < text.len) : (i += 1) switch (text[i]) {
        '\'' => {
            const end = std.mem.indexOfScalarPos(u8, text, i + 1, '\'') orelse return false;
            const s = text[i + 1 .. end];
            if (std.mem.indexOfScalar(u8, s, '`') != null) return false;
            for (s, 0..) |ch, k| if (ch == '$' and k + 1 < s.len and in("( { [", s[k + 1 ..][0..1])) return false;
            start = false;
            i = end;
        },
        '"' => {
            const end = std.mem.indexOfScalarPos(u8, text, i + 1, '"') orelse return false;
            const s = text[i + 1 .. end];
            if (std.mem.indexOfAny(u8, s, "`\\") != null) return false;
            for (s, 0..) |ch, k| if (ch == '$' and !std.mem.startsWith(u8, s[k..], "$?") and !(named and ownHome(s[k..]) > 0)) return false;
            start = false;
            i = end;
        },
        '$' => { // $? is a number
            const n = if (named) ownHome(text[i..]) else 0;
            if (n == 0 and !std.mem.startsWith(u8, text[i..], "$?")) return false;
            start = false;
            i += @max(n, 2) - 1;
        },
        '`', '\\', '\r' => return false,
        '\n' => {
            if (!named) return false;
            start = true;
            first = true;
        },
        '<' => {
            if (i + 1 < text.len and text[i + 1] == '<') return false;
            start = true;
        },
        ' ', '\t', '|', '&', ';', '(', ')', '>' => |ch| {
            if (ch == ' ' or ch == '\t' or ch == '>') first = first and start else first = true;
            start = true;
        },
        else => |ch| {
            if (start) if (looksOnly(text[i..])) |n| {
                i += n - 1;
                continue;
            };
            if (start and (std.ascii.isAlphabetic(ch) or ch == '_')) {
                var k = i;
                while (k < text.len and (std.ascii.isAlphanumeric(text[k]) or text[k] == '_')) k += 1;
                if (k < text.len and ((text[k] == '=' and (first or !args_)) or text[k] == '[' or (text[k] == '+' and k + 1 < text.len and text[k + 1] == '='))) return false;
            }
            start = false;
        },
    };
    return true;
}

/// The length of $HOME or ${HOME} at the start of `s`: the parser has written it out.
fn ownHome(s: []const u8) usize {
    if (std.mem.startsWith(u8, s, "${HOME}")) return 7;
    return if (std.mem.startsWith(u8, s, "$HOME") and (s.len == 5 or !(std.ascii.isAlphanumeric(s[5]) or s[5] == '_'))) 5 else 0;
}

/// The length of a setting at the start of `s` that is only about looks.
fn looksOnly(s: []const u8) ?usize {
    for ([_][]const u8{ "NO_COLOR=1", "GIT_PAGER=cat", "GH_PAGER=cat", "PAGER=cat", "LC_ALL=C" }) |x|
        if (std.mem.startsWith(u8, s, x) and s.len > x.len and s[x.len] == ' ') return x.len;
    return null;
}

fn hasWord(text: []const u8, x: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, text, i, x)) |at| {
        i = at + x.len;
        if ((at == 0 or !std.ascii.isAlphanumeric(text[at - 1])) and (i == text.len or !std.ascii.isAlphanumeric(text[i]))) return true;
    }
    return false;
}

/// $GH_TOKEN, ${API_KEY}: a variable that by its name holds a login.
fn usesLogin(text: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, i, '$')) |at| {
        i = at + 1;
        if (i < text.len and text[i] == '{') i += 1;
        const from = i;
        while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '_')) i += 1;
        var it = std.mem.tokenizeScalar(u8, text[from..i], '_');
        while (it.next()) |x| for ([_][]const u8{ "TOKEN", "TOKENS", "SECRET", "SECRETS", "PASSWORD", "PASSWD", "PASSPHRASE", "APIKEY", "CREDENTIALS", "PAT" }) |k| if (eql(u8, x, k)) return true;
        if (std.mem.endsWith(u8, text[from..i], "API_KEY") or std.mem.endsWith(u8, text[from..i], "ACCESS_KEY") or std.mem.endsWith(u8, text[from..i], "PRIVATE_KEY")) return true;
    }
    return false;
}

fn script(c: *Ctx, text: []const u8) Allocator.Error!Verdict {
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

fn one(c: *Ctx, x: Cmd) !Verdict {
    var v: Verdict = .run;
    if (c.outside) {
        for (x.sets) |s| v = v.worse(setting(s, x.words.len > 0));
        for (x.files) |f| v = v.worse(try file(c, f));
        if (v != .run) c.whole = false;
    } else for (x.files) |f| if (f.write and !f.add) if (try over(c, f.to)) |why| return .{ .ask = why };
    if (x.words.len == 0) return v;
    return v.worse(try words(c, x.words));
}

/// X=1: some names change which programs run, or what they run.
fn setting(s: words_zig.Set, before: bool) Verdict {
    const quiet = eql(u8, s.value.text, "cat") or s.value.text.len == 0 or eql(u8, s.value.text, "true");
    if (in("LANG LANGUAGE TZ TERM NO_COLOR FORCE_COLOR CLICOLOR CI COLUMNS LINES GIT_TERMINAL_PROMPT GH_PROMPT_DISABLED", s.name) or std.mem.startsWith(u8, s.name, "LC_")) return .run;
    if (std.mem.endsWith(u8, s.name, "PAGER") and quiet) return .run;
    if (in("GIT_SSH GIT_SSH_COMMAND GIT_ASKPASS SSH_ASKPASS SUDO_ASKPASS GIT_PROXY_COMMAND GIT_EXTERNAL_DIFF BASH_ENV ENV PROMPT_COMMAND LD_PRELOAD DYLD_INSERT_LIBRARIES", s.name)) return .{ .ask = "It sets a variable that decides which programs run or which login is used." };
    const why: Verdict = .judge;
    for ([_][]const u8{ "GIT_", "GH_", "LD_", "DYLD_", "SSH", "BASH", "NPM_CONFIG", "npm_config", "PIP_", "UV_", "CARGO_", "RUSTC", "XDG_", "GPG" }) |p| if (std.mem.startsWith(u8, s.name, p)) return why;
    if (in("PATH HOME PWD CDPATH ENV IFS SHELL SHELLOPTS PROMPT_COMMAND PS4 EDITOR VISUAL PAGER BROWSER NODE_OPTIONS PYTHONPATH PYTHONSTARTUP PYTHONHOME PERL5LIB PERL5OPT RUBYOPT RUBYLIB JAVA_TOOL_OPTIONS CC CXX MAKEFLAGS RIPGREP_CONFIG_PATH LESSOPEN", s.name)) return why;
    return if (before) .judge else .run; // alone it does nothing: using $x asks
}

/// One of the devices that keep nothing, by its own name: /dev/../x is a file like any other.
fn device(t: []const u8) bool {
    return in("/dev/null /dev/stdin /dev/stdout /dev/stderr /dev/zero", t);
}

fn file(c: *Ctx, f: words_zig.File) !Verdict {
    if (f.to.unknown or f.to.glob) return c.dim();
    const p = try c.place(f.to.text);
    if (!f.write and p == .inside) c.mine = true;
    if (f.write and p != .inside) try c.wrote(f.to.text);
    if (f.write) try c.mayWrite(f.to.text);
    if (f.write) if (try auto.write(c, f.to.text, f.add)) |v| return v;
    if (!f.write and p == .hidden and c.at.auto) return .run;
    return switch (p) {
        .inside => if (!f.write or device(f.to.text)) .run else if (inGit(f.to.text)) .{ .ask = "It writes into .git." } else .judge,
        .plain => if (f.write) c.dim() else .run,
        .hidden => if (f.write and try dot(c, f.to.text, false) == .yes) .run else if (!f.write or try c.data(f.to.text)) c.dim() else .{ .ask = logins },
        .login, .secret => .{ .ask = logins },
        .above, .unclear => c.dim(),
    };
}

/// Whether the user's yes covers a write to this dot file of theirs (dots.zig). A yes that could be
/// had is noted there.
fn dot(c: *Ctx, path: []const u8, folder: bool) !enum { never, wants, yes } {
    const d = c.at.dots orelse return .never;
    var ok = c.bases.items.len > 0;
    for (c.bases.items) |b| {
        const r = try c.at.real(c.a, b, path) orelse return .never;
        const kind = if (std.Io.Dir.cwd().statFile(c.at.io, r, .{ .follow_symlinks = false })) |st| st.kind else |_| null;
        if (kind == .directory and !folder) return .never; // into a folder that is there: not looked at here
        const own = folder and eql(u8, r, try std.fs.path.join(c.a, &.{ c.at.home, ".config" })); // (it lies over logins, and a new home has none)
        if ((!own and try c.at.of(c.a, "/", r) != .hidden) or !d.could(r)) return .never;
        ok = try d.may(r) and ok;
    }
    return if (ok) .yes else .wants;
}

pub fn isFolder(c: *Ctx, path: []const u8) !bool {
    for (c.bases.items) |b| {
        const r = try c.at.real(c.a, b, path) orelse continue;
        if ((std.Io.Dir.cwd().statFile(c.at.io, r, .{}) catch continue).kind == .directory) return true;
    }
    return false;
}

/// `ln -s ~/utils/zshrc ~/.zshrc` and the like: files brought to the home as dot files. Null: it
/// is something else, or the user has not said yes, and the usual rules hold.
fn toDots(c: *Ctx, w: []const Word, n: []const u8) !?Verdict {
    const d = c.at.dots orelse return null;
    if (!in("ln cp mv mkdir touch", n)) return null;
    const had = .{ d.writes.items.len, d.wants.items.len };
    var all = false; // only when a yes covers the whole command is it asked for
    defer if (!all) {
        d.writes.shrinkRetainingCapacity(had[0]);
        d.wants.shrinkRetainingCapacity(had[1]);
    };
    const flags = if (eql(u8, n, "ln")) "sfnvrT" else if (eql(u8, n, "cp")) "rRafvpnuTi" else if (eql(u8, n, "mv")) "fnvuTi" else if (eql(u8, n, "mkdir")) "pv" else "c";
    var l: std.ArrayList([]const u8) = .empty;
    for (w[1..]) |x| {
        if (x.unknown or x.glob or x.text.len == 0) return null;
        if (x.text[0] == '-') {
            if (x.text.len < 2 or std.mem.indexOfNone(u8, x.text[1..], flags) != null) return null;
        } else try l.append(c.a, if (x.text[0] == '~' and !x.quoted) try std.mem.concat(c.a, u8, &.{ c.at.home, x.text[1..] }) else x.text);
    }
    if (in("mkdir touch", n)) {
        if (l.items.len == 0) return null;
        var ok = true;
        for (l.items) |t| if (eql(u8, n, "mkdir") and try isFolder(c, t)) continue else switch (try dot(c, t, eql(u8, n, "mkdir"))) {
            .never => return null,
            .wants => ok = false,
            .yes => {},
        };
        all = true;
        return if (ok) .run else null;
    }
    if (l.items.len < 2) return null;
    const to = l.pop().?;
    const dir = try isFolder(c, to);
    if (l.items.len > 1 and !dir) return null;
    if (dir) for (w[1..]) |x| if (short(x.text, "nT")) return null; // then it can be the folder's own name that changes
    var ok = true;
    for (l.items) |from| {
        // (`cp -r x/ to` copies what is in x on macOS, and x itself on Linux)
        if (from[from.len - 1] == '/' or in(". ..", std.fs.path.basename(from))) return null;
        if (eql(u8, n, "mv")) {
            // it goes away there; never a whole folder: /undo has a copy of a file, not of all that is in one
            switch (try dot(c, from, false)) {
                .never => return null,
                .wants => ok = false,
                .yes => {},
            }
        } else switch (try c.place(from)) {
            .inside, .plain => {},
            else => return null,
        }
        switch (try dot(c, if (dir) try std.fs.path.join(c.a, &.{ to, std.fs.path.basename(from) }) else to, false)) {
            .never => return null,
            .wants => ok = false,
            .yes => {},
        }
    }
    all = true;
    return if (ok) .run else null;
}

pub fn inGit(p: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, p, '/');
    while (it.next()) |x| if (std.ascii.eqlIgnoreCase(x, ".git")) return true;
    return false;
}

const shells = "bash sh zsh dash ksh fish mksh ash csh tcsh";
const interpreters = " python python2 python3 pypy pypy3 node nodejs deno bun perl ruby php lua luajit tclsh Rscript julia";

const Kind = struct { list: []const u8, why: []const u8 };
/// Programs that always ask. (What changes the computer, or reaches another one, is for the
/// judge: `soft`.)
const never = [_]Kind{
    .{ .list = "sudo su doas pkexec run0 runuser sudoedit gosu su-exec machinectl systemd-run systemd-nspawn chroot unshare nsenter setpriv capsh visudo flatpak-spawn toolbox distrobox", .why = "It asks for more rights than you have here." },
    .{ .list = "dd fdisk sfdisk gdisk sgdisk parted wipefs cryptsetup zpool zfs btrfs lvremove vgremove pvremove mkswap diskutil asr newfs_apfs newfs_hfs", .why = "It can wipe a disk." },
    .{ .list = "kill pkill killall killall5 skill snice xkill fuser", .why = "It ends running programs." },
    .{ .list = "mail mailx sendmail mutt neomutt msmtp swaks telegram-send slack slackcat signal-cli wall write matrix-commander aerc himalaya", .why = "It sends a message to somebody." },
    .{ .list = "secret-tool pass gopass gpg gpg2 gpgconf security keyctl kwallet-query kwalletcli bw op lpass rbw age sops vault ssh-keygen ssh-add ssh-agent ssh-copy-id printenv xclip xsel wl-paste wl-copy pbpaste pbcopy cliphist", .why = "It reads or changes passwords, keys or the clipboard." },
    .{ .list = "reboot shutdown poweroff halt init telinit chsh chfn passwd useradd usermod userdel groupadd groupmod dscl sysadminctl csrutil nvram bless fdesetup spctl tccutil systemsetup kmutil", .why = "It changes how this computer is set up." },
    .{ .list = "claude codex gemini aider opencode cursor-agent amp goose", .why = "It starts another agent with your logins." },
};

/// Programs for the judge that no "always" covers.
const soft =
    \\systemctl loginctl crontab at batch anacron update-alternatives sysctl mount umount modprobe insmod rmmod iptables ip6tables nft ufw firewall-cmd ip ifconfig route hostnamectl timedatectl localectl nmcli gsettings dconf kwriteconfig5 kwriteconfig6 defaults launchctl pmset networksetup scutil tmutil softwareupdate profiles installer pkgutil xcode-select brew port mas shortcuts automator screencapture pacman yay paru apt apt-get aptitude dpkg dnf yum rpm rpm-ostree zypper apk emerge xbps-install nix-env snap flatpak tailscale wg wg-quick xdg-mime xdg-settings ldconfig setcap setfacl chattr direnv
    \\ssh scp sftp mosh telnet nc ncat netcat socat ftp lftp tftp rclone rsh rlogin
    \\aws gcloud gsutil bq az kubectl oc helm terraform tofu terragrunt pulumi ansible ansible-playbook flyctl fly heroku vercel netlify wrangler firebase supabase doctl hcloud linode-cli stripe psql mysql mariadb mongosh mongo redis-cli railway eas twine hub glab tea ibmcloud oci scw
    \\eval source . trap alias bind enable hash read mapfile readarray compgen complete fc history let coproc shopt pushd popd parallel xargs watch expect script gdb lldb strace ltrace busybox toybox osascript powershell pwsh entr
    \\vi vim nvim view ex ed emacs emacsclient nano micro hx less more most man info top htop btop
    \\http https xh
;

/// Those of them that are the shell's own words or only show a text: they work without the user's computer.
const own_words = "eval source . trap alias bind enable hash read mapfile readarray compgen complete fc history let coproc shopt pushd popd parallel xargs watch expect script less more most man info view ex ed busybox toybox entr gdb lldb strace ltrace";

/// Programs that only read what they are given; the paths are looked at too.
pub const reads = " cat head tail wc nl tac cut tr rev fold fmt grep egrep fgrep zgrep diff cmp comm cksum md5sum sha1sum sha256sum sha512sum b2sum strings od hexdump column paste join expand rg find fd fdfind sort uniq jq sed awk gawk mawk date ";
pub const lists = " ls dir du df stat file tree realpath readlink basename dirname which whereis type test [ echo printf true false : pwd whoami id uname nproc free uptime lscpu lsblk groups sleep wait exit unset shift return seq ";
/// ... and these change it.
const writes = " mv ln install truncate touch mkdir rmdir chmod chown chgrp rsync tar unzip zip gzip gunzip xz unxz zstd bzip2 7z patch tee split csplit mktemp mkfifo rm unlink trash trash-put gio ";

fn words(c: *Ctx, w: []const Word) Allocator.Error!Verdict {
    const n = c.named;
    const v = try command(c, w);
    if (v == .judge and c.named == n) { // not one with the command inside it
        c.named += 1;
        if (try key(c, w)) |k| {
            if (!in2(c.keys.items, k)) try c.keys.append(c.a, k);
        } else c.whole = false;
    }
    return v;
}

/// The program and what it is told to do: "git push", "gh pr create", "npm run build",
/// "python3 x.py". Null where that would cover too much, or says too little.
fn key(c: *Ctx, w: []const Word) !?[]const u8 {
    const n = name(w[0]);
    if (in(writes, n) or in(reads, n) or in("cp curl wget aria2c export set", n)) return null;
    if (in("docker podman nerdctl", n) and w.len > 1 and in("run exec cp create", w[1].text)) return null;
    const nested = in("npm pnpm yarn bun cargo pip pip3 uv go docker podman nerdctl zig make just deno poetry gem bundle composer mvn gradle dotnet swift mix rake nx turbo", n);
    const file_first = in(shells ++ interpreters, n) and !in("bun deno", n);
    var k: std.ArrayList([]const u8) = .empty;
    try k.append(c.a, if (system(w[0].text)) n else w[0].text);
    for (w[1..], 1..) |x, i| {
        const t = x.text;
        const plain = t.len > 0 and t[0] != '-' and !x.unknown and !x.glob and std.mem.indexOfAny(u8, t, " \n\t") == null;
        if (eql(u8, n, "git") or nested or file_first or eql(u8, n, "gh")) {
            if (!plain and !(file_first and eql(u8, t, "-m") and i == 1)) return if (eql(u8, n, "gh") and i == 2) try std.mem.join(c.a, " ", k.items) else null;
            try k.append(c.a, t);
            const more = (eql(u8, n, "gh") and i == 1) or (file_first and eql(u8, t, "-m")) or (nested and i == 1 and in("run run-script compose tool pip", t));
            if (more) continue;
        } else if (plain and std.ascii.isAlphabetic(t[0]) and std.mem.indexOfNone(u8, t, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789:_-") == null and !try c.there(t)) try k.append(c.a, t);
        break;
    } else if (w.len == 1 and (eql(u8, n, "git") or file_first)) return null;
    return try std.mem.join(c.a, " ", k.items);
}

fn inLines(list: []const u8, x: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, list, " \n");
    while (it.next()) |w| if (eql(u8, w, x)) return true;
    return false;
}

fn in2(list: []const []const u8, x: []const u8) bool {
    for (list) |y| if (eql(u8, x, y)) return true;
    return false;
}

/// One command, without what stands around it.
fn command(c: *Ctx, w: []const Word) Allocator.Error!Verdict {
    c.depth += 1;
    defer c.depth -= 1;
    if (c.depth > 8 or w.len == 0) return c.dim();
    const n = name(w[0]);
    if (c.outside and (eql(u8, n, "gh") or (inLines(soft, n) and !in(own_words, n)))) auto.needs(c, if (eql(u8, n, "gh")) .login else .computer);
    // (./env and bin/cd are files of the project that only have such a name)
    const file_ = std.mem.indexOfScalar(u8, w[0].text, '/') != null and !system(w[0].text);
    if (try unwrapped(c, w, n)) |v| return if (file_) v.worse(c.stuck()) else v;
    if (c.each) |l| try l.append(c.a, w);
    if (c.sent) |l| if (eql(u8, n, "gh") or eql(u8, n, "git")) try l.append(c.a, .{ .words = w, .dir = c.bases.items[c.bases.items.len - 1] });
    if (eql(u8, n, "cd") and !file_) return cd(c, w);
    if (try gone(c, w, n)) |why| return .{ .ask = why };
    if (!c.outside) {
        if (eql(u8, n, "xargs")) for (w[1..], 1..) |x, i| if (in("rm git unlink shred", name(x))) {
            const more = try std.mem.concat(c.a, Word, &.{ w[i..], &.{.{ .text = "\x00", .unknown = true, .loose = true }} });
            return words(c, more);
        };
        return .run;
    }
    if (w[0].unknown or w[0].glob) return c.dim();
    if (eql(u8, n, "sudo")) {
        auto.needs(c, .computer);
        return if (std.mem.indexOfScalar(u8, w[0].text, '/') == null or system(w[0].text)) @import("rules_sudo.zig").verdict(c, w) else .{ .ask = never[0].why };
    }
    if (c.at.auto and !file_) {
        if (eql(u8, n, "dd")) if (try auto.dd(c, w)) |v| return v;
        if (in("kill pkill killall wl-copy pbcopy", n)) { // no work of the user's goes by itself: the judge looks whose it is
            auto.needs(c, .computer);
            return c.dim();
        }
        if (eql(u8, n, "diskutil") and w.len > 1 and in("list info", w[1].text)) return .run;
        if (auto.looks(c, w, n)) |v| return v;
    }
    for (never) |k| if (in(k.list, n)) {
        if (!in("printenv", n)) auto.needs(c, .computer);
        return .{ .ask = k.why };
    };
    if (std.mem.startsWith(u8, n, "mkfs")) return .{ .ask = "It can wipe a disk." };
    for (w[0].text) |ch| if (ch > 0x7e) return .{ .ask = "The program's name has unusual letters in it." };
    var v: Verdict = .run;
    if (file_) { // not from PATH
        if (std.mem.startsWith(u8, w[0].text, "/tmp")) return c.dim();
        v = switch (try c.place(w[0].text)) {
            .inside, .plain => .judge,
            .hidden, .above, .unclear => c.dim(),
            .login, .secret => return .{ .ask = logins },
        };
    }
    if (inLines(soft, n)) return v.worse(try args(c, w[1..], .other)).worse(net.others(c, w, n)).worse(c.dim());
    if (unknown(w)) v = v.worse(c.dim());
    for (w[1..]) |x| if (x.glob and try c.dashes(x.text)) {
        v = v.worse(c.dim()); // a file's name can be read as an option there
    };
    if (in("test [ printf unset wait export declare typeset readonly local exit return shift", n)) for (w[1..]) |x| {
        // bash looks into a[$(...)] here, also when it is quoted
        if (std.mem.indexOfScalar(u8, x.text, '[') != null and std.mem.indexOfAny(u8, x.text, "$`") != null) return c.dim();
        if (eql(u8, n, "printf") and short(x.text, "v")) return c.dim();
    };
    if (eql(u8, n, "git")) {
        const s = git.sub(w);
        if (s.len > 0 and in(git.reads, s[0].text)) c.mine = true else c.far = true;
        return v.worse(try git.outside(c, w));
    }
    if (!in(reads, n) and !in(lists, n) and !eql(u8, n, "set")) c.far = true;
    if (in("rg grep egrep fgrep zgrep find fd fdfind", n)) c.mine = true; // (without a path it is this folder)
    if (in("sed gsed perl", n)) try inPlace(c, w[1..]);
    if (eql(u8, n, "gh")) return v.worse(try args(c, w[1..], .other)).worse(net.gh(c, w));
    if (in("curl wget aria2c", n)) return v.worse(try args(c, w[1..], .write)).worse(net.fetch(c, w, n));
    if (in(shells ++ interpreters, n)) return v.worse(try args(c, w[1..], .other)).worse(interpreter(c, w, n));
    if (c.at.ground and (eql(u8, n, "rg") or (in("grep egrep fgrep zgrep", n) and (anyFlag(w, "-rR", "--recursive") or anyFlag(w, "-r", "--dereference-recursive"))))) {
        // no project's folder: without a path it reads all there is
        var words_: usize = 0;
        var last: []const u8 = "";
        for (w[1..]) |x| if (x.text.len > 0 and x.text[0] != '-') {
            words_ += 1;
            last = x.text;
        };
        if (words_ < 2 or !try c.there(last)) v = v.worse(try onePath(c, ".", false, .read));
    }
    if (in(reads, n)) { // (sed -i, find -exec, sort -o: one that does more than read may write what it names)
        if (eql(u8, n, "sed")) if (try auto.sed(c, w)) |x| return v.worse(x);
        const how = reader(w, n);
        // (rg leaves hidden folders out by itself, and so the places of logins)
        c.shallow = c.at.auto and eql(u8, n, "rg") and how == .run;
        defer c.shallow = false;
        if (how != .run and c.seen == null) _ = try args(c, w[1..], .other);
        if (links.through(w, n)) switch (try links.below(c, w)) {
            .inside, .plain => {},
            .hidden, .unclear => |p| if (p != .hidden or !c.at.auto) {
                v = v.worse(c.dim());
            },
            else => return .{ .ask = logins },
        };
        return v.worse(try args(c, w[1..], if (in("find fd fdfind", n) and how == .run) .list else .read)).worse(how); // (find -exec asks in reader)
    }
    if (in(lists, n)) return v.worse(try args(c, w[1..], if (lines(w, n)) .read else .list)).worse(if ((eql(u8, n, "tree") and anyFlag(w, "-oR", "--output")) or (eql(u8, n, "file") and anyFlag(w, "-C", "--compile"))) .judge else .run);
    if (eql(u8, n, "set")) {
        if (w.len == 1) return .{ .ask = "It prints every variable, logins too." };
        for (w[1..]) |x| if (!in("pipefail", x.text) and (x.text.len < 2 or (x.text[0] != '-' and x.text[0] != '+') or std.mem.indexOfNone(u8, x.text[1..], "euxo") != null)) return c.dim(); // -a sends each variable to the programs
        return v;
    }
    if (in("export declare typeset readonly local", n)) return exported(w, v);
    if (try toDots(c, w, n)) |x| return v.worse(x);
    if (try auto.writer(c, w, n)) |x| return v.worse(x);
    if (eql(u8, n, "cp")) {
        const to = if (anyFlag(w, "-t", "--target-directory")) 1 else w.len - 1;
        return v.worse(try args(c, w[1..@max(to, 1)], .other)).worse(try args(c, w[@max(to, 1)..], .write)).worse(.judge);
    }
    if (eql(u8, n, "rsync")) for (w[1..]) |x| if (std.mem.indexOfScalar(u8, x.text, ':') != null or short(x.text, "e") or long(x.text, "--rsh")) return c.dim();
    if (eql(u8, n, "tar")) for (w[1..], 1..) |x, i| for ([_][]const u8{ "--to-command", "--checkpoint-action", "--use-compress-program", "--rsh-command", "--info-script", "--new-volume-script" }) |f| if (long(x.text, f) or short(x.text, "IF") or (i == 1 and x.text.len > 0 and x.text[0] != '-' and std.mem.indexOfAny(u8, x.text, "IF") != null)) return c.dim(); // (`tar xIf`: its first word needs no dash)
    if (in(writes, n)) return v.worse(try args(c, if (eql(u8, n, "rsync")) try auto.copied(c, w[1..]) else w[1..], .write)).worse(.judge);
    return v.worse(try args(c, w[1..], .other)).worse(net.others(c, w, n)).worse(.judge);
}

/// Programs that start the command after them, with their options: without a value, with one.
const wrappers = [_]struct { []const u8, []const u8, []const u8 }{
    .{ "env", "-i -0 -v - --ignore-environment", "-u" },
    .{ "nohup", "", "" },
    .{ "time", "-p -v", "" },
    .{ "!", "", "" },
    .{ "timeout", "-v -f -p --foreground --preserve-status --verbose", "-s -k" },
    .{ "nice", "", "-n" },
    .{ "ionice", "-t", "-c -n" },
    .{ "setsid", "-w -f --wait --fork", "" },
    .{ "stdbuf", "", "-i -o -e" },
    .{ "command", "-p", "" },
    .{ "builtin", "", "" },
    .{ "exec", "-c -l", "-a" },
    .{ "arch", "-x86_64 -x86_64h -arm64 -arm64e -i386 -32 -64 -c", "-arch -d -e" }, // (macOS; alone it tells the processor)
};

/// `env X=1 cmd`, `timeout 5 cmd`, `bash -c '...'`: what counts is the command in it.
fn unwrapped(c: *Ctx, w: []const Word, n: []const u8) !?Verdict {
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

fn cd(c: *Ctx, w: []const Word) !Verdict {
    const to = if (w.len > 1) w[w.len - 1] else Word{ .text = c.at.home };
    if (to.unknown or to.glob or w.len > 2 or eql(u8, to.text, "-") or c.bases.items.len > 8) return c.stuck();
    var was = try c.place(to.text);
    const n = c.bases.items.len;
    for (0..n) |i| {
        const r = try c.at.real(c.a, c.bases.items[i], to.text) orelse return c.stuck();
        try once(c, &c.bases, r);
    }
    // bash goes up by the names: `cd link/..`, or a `cd ..` after it, is where the link lies
    if (c.ways.items.len == 0) try c.ways.append(c.a, c.at.root);
    const m = c.ways.items.len;
    for (0..m) |i| {
        const l = try std.fs.path.resolve(c.a, &.{ c.ways.items[i], to.text });
        const r = try c.at.real(c.a, "/", l) orelse return c.stuck();
        const p = try c.at.of(c.a, "/", r);
        if (@backingInt(p) > @backingInt(was)) was = p;
        try once(c, &c.ways, l);
        try once(c, &c.bases, r);
    }
    return if (!c.outside) .run else switch (was) {
        .inside, .plain => .run,
        .hidden, .above, .unclear => c.stuck(),
        .login, .secret => .{ .ask = logins },
    };
}

fn once(c: *Ctx, l: *std.ArrayList([]const u8), p: []const u8) !void {
    if (!in2(l.items, p)) try l.append(c.a, p);
}

/// What takes away work. /undo brings most of it back, but not what git ignores.
fn gone(c: *Ctx, w: []const Word, n: []const u8) !?[]const u8 {
    if (eql(u8, n, "git")) return git.undoes(c, w);
    if (in("rm unlink shred", n)) {
        for (w[1..]) |x| if (x.text.len > 0 and (x.text[0] != '-' or x.unknown)) if (try deletes(c, x)) |why| return why;
        return null;
    }
    if (in("find fd fdfind", n)) {
        var cut = false;
        for (w[1..], 1..) |x, i| cut = cut or eql(u8, x.text, "-delete") or (i + 1 < w.len and in("-exec -execdir -ok -okdir -x -X --exec --exec-batch", x.text) and in("rm unlink shred git sh bash", name(w[i + 1])));
        if (!cut) return null;
        if (w.len < 2 or w[1].text.len == 0 or w[1].text[0] == '-') return "It deletes files it finds.";
        return deletes(c, .{ .text = try std.mem.concat(c.a, u8, &.{ w[1].text, "/*" }), .glob = true, .unknown = w[1].unknown });
    }
    if (in("mv rmdir", n)) for (w[1..]) |x| if (inGit(x.text)) return "It takes part of the repository away.";
    return if (c.outside and !c.at.auto) null else overwrites(c, w, n);
}

/// What a command of the sandbox writes over by its name.
fn overwrites(c: *Ctx, w: []const Word, n: []const u8) !?[]const u8 {
    if (eql(u8, n, "dd")) for (w[1..]) |x| if (std.mem.startsWith(u8, x.text, "of=")) return over(c, .{ .text = x.text[3..], .unknown = x.unknown, .glob = x.glob });
    if (!in("mv cp install tee truncate", n) or anyFlag(w, "-n", "--no-clobber") or (eql(u8, n, "tee") and anyFlag(w, "-a", "--append"))) return null;
    var l: std.ArrayList(Word) = .empty;
    for (w[1..]) |x| if (x.text.len > 0 and x.text[0] != '-') try l.append(c.a, x);
    if (in("tee truncate", n)) {
        for (l.items) |x| if (try over(c, x)) |why| return why;
        return null;
    }
    if (l.items.len < 2) return null;
    const to = l.pop().?;
    if (try over(c, to)) |why| return why;
    for (l.items) |x| if (!x.unknown and !x.glob and !to.unknown) if (try over(c, .{ .text = try std.fs.path.join(c.a, &.{ to.text, std.fs.path.basename(x.text) }), .glob = to.glob })) |why| return why; // into a folder
    return null;
}

/// Writing over a file so large that perhaps nobody has a copy.
pub fn over(c: *Ctx, x: Word) !?[]const u8 {
    if (x.unknown or x.glob or x.text.len == 0) return null;
    for (c.bases.items) |b| {
        const r = try c.at.real(c.a, b, x.text) orelse continue;
        if (!places.within(r, c.at.root)) continue;
        const st = std.Io.Dir.cwd().statFile(c.at.io, r, .{ .follow_symlinks = false }) catch continue;
        if (st.kind != .file or st.size <= @import("../../tools/undo.zig").max_file or !try c.at.old(c.a, r)) continue;
        const u = c.at.undo orelse return large;
        if (!(u.covers(r, null) catch false)) return large;
    }
    return null;
}

const large = "It writes over a large file, and /undo could not bring the old one back.";

const lost = "It deletes files that were here before this chat.";

fn deletes(c: *Ctx, x: Word) !?[]const u8 {
    var t = x.text;
    // whatever it is, /undo has it; but for the repository and the project themselves
    if (x.unknown) for ([_][]const u8{ "git", "pwd", "PWD", "toplevel" }) |k| {
        if (std.mem.indexOf(u8, c.text, k) != null) break;
    } else if (!c.outside and c.covered()) return null; // (outside it can name anything)
    if (x.unknown) {
        const named = "It deletes what a variable names.";
        var value: ?Word = null;
        for (c.sets.items) |s| if (x.name.len > 0 and eql(u8, s.name, x.name)) {
            if (value != null) return named;
            value = s.value;
        };
        const v = value orelse return named;
        if (v.unknown) return if (c.temp and v.name.len == 0 and eql(u8, v.text, "\x00")) null else named; // t=$(mktemp -d)
        t = v.text;
    }
    if (inGit(t)) return "It deletes part of the repository.";
    if (!c.outside and (places.within(t, "/tmp") or places.within(t, c.at.home))) return null; // the sandbox's own
    var like: ?[]const u8 = null;
    if (x.glob) {
        for (@import("../../tools/listing.zig").build_ends) |e| if (std.mem.endsWith(u8, t, e)) return null;
        const g = std.mem.indexOfAny(u8, t, "*?[") orelse return lost;
        const cut = std.mem.lastIndexOfScalar(u8, t[0..g], '/');
        like = t[if (cut) |i| i + 1 else 0..];
        t = t[0 .. cut orelse 0];
    }
    for (c.bases.items) |b| {
        const r = try c.at.real(c.a, b, t) orelse return lost;
        if (places.within(c.at.root, r) and !x.glob) return if (c.at.ground) "It deletes this whole folder." else "It deletes the whole project.";
        if (c.at.auto and c.outside and c.at.temp(r)) continue;
        if (!try c.at.old(c.a, r)) continue;
        const u = c.at.undo orelse return lost;
        if (!(u.covers(r, like) catch false)) return "It deletes files that /undo cannot bring back.";
    }
    return null;
}

pub const Role = enum { read, list, write, other };

/// The paths among a command's words.
pub fn args(c: *Ctx, w: []const Word, role: Role) !Verdict {
    var v: Verdict = .run;
    for (w) |x| {
        if (x.unknown) continue; // unknown() let it through: a message
        const t = x.text;
        if (std.mem.indexOf(u8, t, "://") != null and !std.mem.startsWith(u8, t, "file:")) continue;
        var from: usize = 0;
        while (true) { // --file=/x, @/x, host:/x
            const lone = c.at.auto and from > 0 and role != .write and eql(u8, t[from..], "/"); // (awk '/a:/', not a folder)
            if (!lone) v = v.worse(try onePath(c, t[from..], x.glob, role));
            from = (std.mem.indexOfAnyPos(u8, t, from, "=:@,") orelse break) + 1;
        }
        if (t.len > 2 and t[0] == '-') if (std.mem.indexOfAny(u8, t, "/~.")) |i| { // -C/x
            v = v.worse(try onePath(c, t[i..], x.glob, role));
        };
    }
    return v;
}

fn onePath(c: *Ctx, t_in: []const u8, glob: bool, role: Role) Allocator.Error!Verdict {
    var t = t_in;
    if (t.len == 0 or t[0] == '-') return .run;
    if (t[0] == '~') {
        // (the parser has written out the others: in quotes it is a folder of that name)
        if (try c.there("./~")) switch (try onePath(c, try std.mem.concat(c.a, u8, &.{ "./", t }), glob, role)) {
            .run => {},
            else => |v| return v,
        };
        t = try std.mem.concat(c.a, u8, &.{ c.at.home, t[1..] });
    }
    if (!glob and std.mem.indexOfAny(u8, t, " \n\t") != null and !try c.there(t)) return .run; // a message
    if (glob) if (std.mem.indexOfAny(u8, t, "*?[")) |g| {
        const s = std.mem.lastIndexOfScalar(u8, t[0..g], '/');
        const pattern = t[if (s) |i| i + 1 else 0..];
        if (places.isSecret(t)) return .{ .ask = logins };
        const dots = pattern[0] == '.' or std.mem.indexOf(u8, pattern, "/.") != null; // .env* is one of them
        // a link has a name like any other, and the shell writes it out
        const behind: places.Place = if (role == .list) .inside else try links.pattern(c, t);
        if (role != .list) c.mine = true;
        if (@backingInt(behind) > @backingInt(places.Place.plain) and !(behind == .hidden and c.at.auto)) return if (behind == .hidden or behind == .unclear) c.dim() else .{ .ask = logins };
        t = if (s) |i| t[0..@max(i, 1)] else ".";
        const p = try c.place(t);
        if (p == .above and role != .list) return .{ .ask = logins };
        if (dots) return if (p == .inside or p == .plain) c.dim() else .{ .ask = logins };
    };
    // (`touch new` names a new file: no path by its look)
    if (std.mem.indexOfScalar(u8, t, '/') == null and t[0] != '.' and (!places.isSecret(t) or (c.at.auto and role != .write)) and !try c.there(t)) { // ("eos_token" is also what grep looks for)
        if (role == .write and c.at.ground) try c.wrote(t);
        return .run;
    }
    const p = try c.place(t);
    if (role == .write and p != .inside) try c.wrote(t);
    if (role == .write or role == .other) try c.mayWrite(t);
    if (p == .inside and role != .list and !device(t)) c.mine = true;
    return switch (p) {
        .inside => if (role == .write and c.at.auto) (try auto.given(c, t) orelse .run) else .run,
        .plain => switch (role) {
            .read, .list => .run,
            .write => try auto.given(c, t) orelse c.dim(),
            .other => .judge,
        },
        .above => if (c.shallow) .run else switch (role) {
            .list => .run,
            .other => c.dim(),
            else => .{ .ask = "It works on your whole home folder, logins too." },
        },
        .hidden => switch (role) {
            .list => .run,
            .write => if (try c.data(t)) c.dim() else .{ .ask = logins },
            else => if (c.at.auto) .run else c.dim(),
        },
        .login => if (role == .list) .run else .{ .ask = logins },
        .secret => if (role == .list and c.at.auto) .run else .{ .ask = logins }, // (a name is no login)
        .unclear => c.dim(),
    };
}

/// A part only the shell will know, but for a quoted one that is a message's text.
fn unknown(w: []const Word) bool {
    const free = in("echo printf", name(w[0]));
    for (w[1..], 1..) |x, i| {
        if (!x.unknown) continue;
        if (x.loose or x.env) return true; // (a variable can hold a login)
        if (free or in("-m --message -b --body -t --title --notes", w[i - 1].text)) continue;
        for ([_][]const u8{ "--message=", "--body=", "--title=", "--notes=" }) |f| {
            if (std.mem.startsWith(u8, x.text, f)) break;
        } else return true;
    }
    return false;
}

fn interpreter(c: *Ctx, w: []const Word, n: []const u8) Verdict {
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

fn exported(w: []const Word, v_in: Verdict) Verdict {
    var v = v_in;
    var any = false;
    for (w[1..]) |x| if (std.mem.indexOfScalar(u8, x.text, '=')) |e| {
        any = true;
        v = v.worse(setting(.{ .name = x.text[0..e], .value = .{ .text = x.text[e + 1 ..] } }, true));
    };
    return if (any) v else .{ .ask = "It prints every variable, logins too." };
}

/// Whether one that only tells of files prints the lines of one, too: `file -f x` and `du
/// --files0-from=x` say of each line that there is no such file.
fn lines(w: []const Word, n: []const u8) bool {
    for (w[1..]) |x| {
        const t = x.text;
        if (eql(u8, n, "file") and (short(t, "fm") or long(t, "--files-from") or long(t, "--magic-file"))) return true;
        if (eql(u8, n, "du") and long(t, "--files0-from")) return true;
        if (eql(u8, n, "tree") and in("--fromfile --fromtabfile --gitfile --infofile", std.mem.sliceTo(t, '='))) return true;
    }
    return false;
}

/// The readers with an option that writes or starts something.
fn reader(w: []const Word, n: []const u8) Verdict {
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
fn inPlace(c: *Ctx, w: []const Word) !void {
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

// what the rules are made of

pub fn in(list: []const u8, x: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, list, ' ');
    while (it.next()) |w| if (eql(u8, w, x)) return true;
    return false;
}

/// Whether a program is judged here by its name: the system's or the user's of that name is meant.
pub fn known(n: []const u8) bool {
    for (never) |k| if (in(k.list, n)) return true;
    for (wrappers) |x| if (eql(u8, x[0], n)) return true;
    return in(reads, n) or in(lists, n) or in(writes, n) or in(shells, n) or in("git gh cp curl wget aria2c", n) or inLines(soft, n);
}

/// The program a word names, wherever it stands.
pub fn name(w: Word) []const u8 {
    return std.fs.path.basenamePosix(w.text);
}

fn system(p: []const u8) bool {
    return in("/usr/bin /bin /usr/local/bin /usr/sbin /sbin", std.fs.path.dirnamePosix(p) orelse "");
}

/// A long option, also cut short as git takes it ("--forc"), or with its value.
pub fn long(w: []const u8, full: []const u8) bool {
    return w.len > 2 and w[2] != '=' and std.mem.startsWith(u8, w, "--") and std.mem.startsWith(u8, full, std.mem.sliceTo(w, '='));
}

/// One of `letters` among one-letter options ("-xzf").
pub fn short(w: []const u8, letters: []const u8) bool {
    return w.len > 1 and w[0] == '-' and w[1] != '-' and std.mem.indexOfAny(u8, w[1..], letters) != null;
}

pub fn anyFlag(w: []const Word, s: []const u8, l: []const u8) bool {
    for (w[1..]) |x| if (short(x.text, s[1..]) or long(x.text, l)) return true;
    return false;
}

test {
    _ = words_zig;
    _ = places;
    _ = @import("rules_test.zig");
    _ = @import("rules_tricks_test.zig");
    _ = @import("../../tools/git_starts.zig");
    _ = @import("plainly.zig");
    _ = @import("own_path.zig");
    _ = @import("rules_npm.zig");
    _ = ps_rules;
}
