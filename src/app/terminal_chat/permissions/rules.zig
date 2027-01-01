//! What a command may do without a question (docs/29). Outside the sandbox it has the user's
//! logins: a few commands always ask, whatever the model thinks of them, plainly reading ones
//! run at once, and the rest goes to the judge (judge.zig), also what this cannot follow. Inside
//! only what takes work away that /undo cannot bring back asks.
const std = @import("std");
const words_zig = @import("words.zig");
const places = @import("places.zig");
const git = @import("rules_git.zig");
const dots_zig = @import("dots.zig");
const net = @import("rules_net.zig");
const reads_only = @import("rules/only_reads.zig");
const links = @import("rules_links.zig");
pub const auto = @import("rules_auto.zig");
pub const Word = words_zig.Word;
const Cmd = words_zig.Cmd;
pub const Allocator = std.mem.Allocator;
pub const eql = std.mem.eql;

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
    words_ok: bool = false, // this program only reads (cat, rg, ls): an agent's words may be read in auto mode
    depth: usize = 0,
    text: []const u8 = "",
    seen: ?*std.ArrayList([]const u8) = null, // the ordinary files and folders elsewhere that it names
    asked: ?*std.ArrayList(places.Granted.One) = null, // the folders and kinds a yes here would cover
    veiled: ?*std.ArrayList([]const u8) = null, // and the others of the home: the sandbox does not show them
    each: ?*std.ArrayList([]const Word) = null, // its commands, out of their wrappers
    sent: ?*std.ArrayList(Sent) = null, // its git and gh commands, and where each runs

    /// For the judge, and nothing of it can be saved as "always".
    pub fn dim(c: *Ctx) Verdict {
        c.whole = false;
        return .judge;
    }

    pub fn stuck(c: *Ctx) Verdict {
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
            // an agent's words the sandbox shows too, by their real path: links there are followed
            if (c.seen) |l| if (try c.at.real(c.a, b, path)) |x| if (dots_zig.readWords(c.at.home, x)) try l.append(c.a, x);
            // in auto mode what may be read there is shown there, keys and a granted read included;
            // a file directly in the home is not: showing it there would show it to everything that looks
            if (c.at.auto) if (c.seen) |l| if (try c.at.real(c.a, b, path)) |x| {
                const direct = c.at.home.len > 0 and places.within(x, c.at.home) and x.len > c.at.home.len + 1 and std.mem.indexOfScalar(u8, x[c.at.home.len + 1 ..], '/') == null;
                if (((p == .hidden or p == .login) and !direct and !places.hardSecret(c.at.home, x)) or try c.grantedReal(x, .read)) {
                    try l.append(c.a, x);
                    // and by the name the command gives, when a link there is the last step: in
                    // there the folder it lies in may not be (the target alone would not be found)
                    const named = try c.namedPath(b, path);
                    if (!std.mem.eql(u8, named, x) and !places.within(named, c.at.root)) try l.append(c.a, named);
                }
            };
            if (c.veiled) |l| if (p == .hidden or p == .login or p == .secret or p == .above) if (try c.at.real(c.a, b, path)) |x| if (places.within(x, c.at.home) and try c.at.exists(c.a, &.{x})) if (!(c.at.auto and (((p != .secret and p != .above and !places.hardSecret(c.at.home, x)) and !(x.len > c.at.home.len + 1 and std.mem.indexOfScalar(u8, x[c.at.home.len + 1 ..], '/') == null)) or try c.grantedReal(x, .read)))) {
                for (l.items) |y| {
                    if (eql(u8, x, y)) break;
                } else try l.append(c.a, x);
            };
            if (p != .inside and !c.home) c.home = if (try c.at.real(c.a, b, path)) |r| places.within(r, c.at.home) else true;
        }
        return worst;
    }

    /// `path` from `base` with its folder's links followed but its own name as it stands.
    pub fn namedPath(c: *Ctx, base: []const u8, path: []const u8) ![]const u8 {
        const full = if (std.fs.path.isAbsolute(path)) path else try std.fs.path.join(c.a, &.{ base, path });
        const flat = try std.fs.path.resolve(c.a, &.{full});
        const parent = std.fs.path.dirname(flat) orelse return flat;
        const real = try c.at.real(c.a, "/", parent) orelse return flat;
        return std.fs.path.join(c.a, &.{ real, std.fs.path.basename(flat) });
    }

    /// `path` may be written: when it decides over rights, that is remembered.
    pub fn mayWrite(c: *Ctx, path: []const u8) !void {
        const dots = @import("dots.zig");
        if (c.rights == null) for (c.bases.items) |b| {
            const r = try c.at.real(c.a, b, path) orelse continue;
            if (dots.own(c.at.home, r) == .rights) c.rights = try dots.why(c.a, c.at.home, r);
        };
    }

    /// Whether `path` from every base is an agent's words (dots.zig, `readWords`), links and `..` followed.
    pub fn agentRead(c: *Ctx, path: []const u8) !bool {
        if (c.bases.items.len == 0) return false;
        for (c.bases.items) |b| {
            const r = try c.at.real(c.a, b, path) orelse return false;
            if (!dots_zig.readWords(c.at.home, r)) return false;
        }
        return true;
    }

    /// Whether `path` from any base holds a real key (places.zig, `hardSecret`), links followed.
    /// What cannot be told counts as one.
    pub fn hard(c: *Ctx, path: []const u8) !bool {
        if (c.bases.items.len == 0) return places.hardSecret(c.at.home, path);
        for (c.bases.items) |b| {
            const r = try c.at.real(c.a, b, path) orelse return true;
            if (places.hardSecret(c.at.home, r)) return true;
        }
        return false;
    }

    /// The folder a grant for a real path is about: the path itself when it is a folder there.
    pub fn grantDir(c: *Ctx, real: []const u8) []const u8 {
        const st = std.Io.Dir.cwd().statFile(c.at.io, real, .{ .follow_symlinks = false }) catch return std.fs.path.dirname(real) orelse "/";
        return if (st.kind == .directory) real else std.fs.path.dirname(real) orelse "/";
    }

    /// Whether a yes earlier in this chat covers reading or writing `real` (places.zig, `Granted`).
    pub fn grantedReal(c: *Ctx, real: []const u8, kind: places.Granted.Kind) !bool {
        // a real key is asked about each time: a yes for one is not one for its neighbours
        if (!c.at.auto or places.hardSecret(c.at.home, real)) return false;
        const g = c.at.grants orelse return false;
        return g.covers(kind, c.grantDir(real), c.at.web);
    }

    /// The same for `path` as a command names it, from every base.
    pub fn granted(c: *Ctx, path: []const u8, kind: places.Granted.Kind) !bool {
        if (!c.at.auto or c.at.grants == null) return false;
        if (c.bases.items.len == 0) return c.grantedReal(path, kind);
        for (c.bases.items) |b| {
            const r = try c.at.real(c.a, b, path) orelse return false;
            if (!try c.grantedReal(r, kind)) return false;
        }
        return true;
    }

    /// Remember that a yes to asking about `real` would cover its folder and `kind`.
    pub fn noteAsked(c: *Ctx, real: []const u8, kind: places.Granted.Kind) !void {
        const l = c.asked orelse return;
        const dir = c.grantDir(real);
        for (l.items) |x| if (x.kind == kind and std.mem.eql(u8, x.dir, dir)) return;
        try l.append(c.a, .{ .dir = dir, .kind = kind, .web = c.at.web });
    }

    /// The same for `path` as a command names it (the first base that tells it).
    pub fn noteAskedPath(c: *Ctx, path: []const u8, kind: places.Granted.Kind) !void {
        if (c.asked == null) return;
        for (c.bases.items) |b| if (try c.at.real(c.a, b, path)) |r| return c.noteAsked(r, kind);
        try c.noteAsked(path, kind);
    }

    /// A write to `path`, which is outside the project: remembered when it is the user's, and not in a
    /// folder of data that programs make anew.
    pub fn wrote(c: *Ctx, path: []const u8) !void {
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
pub const logins_read = "It reads a place where programs keep logins or settings.";
pub const logins_write = "It changes a place where programs keep logins or settings.";

/// The logins why for a path: only one of reads or changes where the role is known.
fn loginWhy(role: Role) []const u8 {
    return switch (role) {
        .read, .list => logins_read,
        .write => logins_write,
        .other => logins,
    };
}

const on_win = @import("builtin").os.tag == .windows;
const ps_rules = @import("ps_rules.zig"); // the commands there are PowerShell's
const words_zig_zig = @import("rules/words.zig");
const command_lists = @import("rules/command_lists.zig");
const deleting = @import("rules/deleting.zig");
const scripts = @import("rules/scripts.zig");
const hasWord = words_zig_zig.hasWord;
const script = scripts.script;
pub const shells = command_lists.shells;
pub const interpreters = command_lists.interpreters;
pub const never = command_lists.never;
pub const soft = command_lists.soft;
const own_words = command_lists.own_words;
pub const reads = command_lists.reads;
pub const lists = command_lists.lists;
pub const writes = command_lists.writes;
pub const words = words_zig_zig.words;
const inLines = words_zig_zig.inLines;
const in2 = words_zig_zig.in2;
const unwrapped = scripts.unwrapped;
const gone = deleting.gone;
pub const over = deleting.over;
pub const args = words_zig_zig.args;
const interpreter = scripts.interpreter;
const exported = words_zig_zig.exported;
const lines = words_zig_zig.lines;
const reader = scripts.reader;
const inPlace = scripts.inPlace;
pub const sedReads = scripts.sedReads;
pub const in = words_zig_zig.in;
pub const known = words_zig_zig.known;
pub const name = words_zig_zig.name;
pub const long = words_zig_zig.long;
pub const short = words_zig_zig.short;
pub const anyFlag = words_zig_zig.anyFlag;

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
    // (a loop's files are the words it is unrolled with, as only_reads.zig reads them)
    const shown = if (at.auto) (try reads_only.expanded(a, at, text)) orelse text else text;
    _ = try script(&c, shown);
    return l.items;
}

/// What a yes to the question this command asks would cover: the folders and kinds, in full.
pub fn grantsFor(a: Allocator, at: *const places.Places, text: []const u8) ![]const places.Granted.One {
    if (on_win) return &.{};
    var l: std.ArrayList(places.Granted.One) = .empty;
    var c: Ctx = .{ .a = a, .at = at, .outside = true, .text = text, .asked = &l };
    try c.bases.append(a, at.root);
    const shown = if (at.auto) (try reads_only.expanded(a, at, text)) orelse text else text;
    _ = try script(&c, shown);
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

/// A file or folder `read_file` and `search` may open outside the project: an ordinary one, or in
/// auto mode an agent's words (dots.zig, `readWords`).
pub fn readable(a: Allocator, at: *const places.Places, path: []const u8) !bool {
    const p = try at.of(a, at.root, path);
    if (!at.auto) return p == .plain;
    const r = try at.real(a, at.root, path) orelse return p == .plain;
    if (places.hardSecret(at.home, r)) return false; // (an `auth.json`, a browser profile)
    if (at.grants) |g| {
        const folder = if (std.Io.Dir.cwd().statFile(at.io, r, .{ .follow_symlinks = false })) |st| st.kind == .directory else |_| false;
        const dir = if (folder) r else std.fs.path.dirname(r) orelse "/";
        if (g.covers(.read, dir, at.web)) return true;
    }
    return switch (p) {
        .plain, .hidden, .login => true,
        else => dots_zig.readWords(at.home, r),
    };
}

/// In auto mode a loop that only reads is also asked about written out: its bare words can look
/// like a command on other people's files. Written out, every rule looks at it again.
fn check(a: Allocator, at: *const places.Places, text: []const u8, out: bool) !Checked {
    const as_is = try checkOnce(a, at, text, out);
    if (out and at.auto and as_is.v == .ask) if (try reads_only.written(a, at, text)) |wide| {
        const flat = try checkOnce(a, at, wide, out);
        if (flat.v == .run) return flat;
    };
    return as_is;
}

fn checkOnce(a: Allocator, at: *const places.Places, text: []const u8, out: bool) !Checked {
    if (out and text.len > 24 << 10) return .{ .v = .{ .ask = "It is too long to check." } };
    if (out and usesLogin(text)) return .{ .v = .{ .ask = "It uses a login from your environment." } };
    var c: Ctx = .{ .a = a, .at = at, .outside = out, .text = text };
    try c.bases.append(a, at.root);
    var v = try script(&c, text);
    // The parser here is not bash: what bash expands once more (a[$(x)]=1, RANDOM='a[$(x)]', a
    // backslash before a line's end) got past it. So `run` is for text without any of that.
    // In auto mode a text that only reads (only_reads.zig, loops unrolled) needs no check; what
    // it refuses stays as the rules above left it, ask verdicts included.
    if (out and v != .ask and !literal(text, at.auto)) {
        if (at.auto and try reads_only.run(a, at, text)) v = .run else if (v == .run) {
            v = .judge;
            c.whole = false;
        }
    } else if (out and at.auto and v == .judge and try reads_only.run(a, at, text)) v = .run;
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
pub fn literal(text: []const u8, named: bool) bool {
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

pub fn one(c: *Ctx, x: Cmd) !Verdict {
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
pub fn setting(s: words_zig.Set, before: bool) Verdict {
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

pub fn file(c: *Ctx, f: words_zig.File) !Verdict {
    if (f.to.unknown or f.to.glob) return c.dim();
    const p = try c.place(f.to.text);
    if (!f.write and p == .inside) c.mine = true;
    if (f.write and p != .inside) try c.wrote(f.to.text);
    if (f.write) try c.mayWrite(f.to.text);
    if (f.write) if (try auto.write(c, f.to.text, f.add)) |v| return v;
    const kind: places.Granted.Kind = if (f.write) .write else .read;
    if (!f.write and p == .hidden and c.at.auto and !try c.hard(f.to.text)) return .run;
    if (!f.write and c.at.auto and try c.agentRead(f.to.text)) return .run;
    if (try c.granted(f.to.text, kind)) return .run; // a yes earlier covered this folder and kind
    // in auto mode reading runs wherever it is, but for a real key (places.zig, `hardSecret`)
    if (!f.write and c.at.auto and p == .login and !try c.hard(f.to.text)) return .run;
    if (!f.write and c.at.auto and p == .plain and !try c.hard(f.to.text)) return .run;
    switch (p) {
        .login, .secret => if (c.asked != null) try c.noteAskedPath(f.to.text, kind),
        .hidden => if (f.write) try c.noteAskedPath(f.to.text, .write),
        else => {},
    }
    return switch (p) {
        .inside => if (!f.write or device(f.to.text)) .run else if (inGit(f.to.text)) .{ .ask = "It writes into .git." } else .judge,
        .plain => if (f.write) c.dim() else if (c.at.auto and try c.hard(f.to.text)) .{ .ask = logins_read } else .run,
        .hidden => if (f.write and try dot(c, f.to.text, false) == .yes) .run else if (!f.write and c.at.auto) (if (try c.hard(f.to.text)) .{ .ask = logins_read } else .run) else if (!f.write or try c.data(f.to.text)) c.dim() else .{ .ask = logins_write },
        .login, .secret => .{ .ask = if (f.write) logins_write else logins_read },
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

/// The program and what it is told to do: "git push", "gh pr create", "npm run build",
/// "python3 x.py". Null where that would cover too much, or says too little.
pub fn key(c: *Ctx, w: []const Word) !?[]const u8 {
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

/// One command, without what stands around it.
pub fn command(c: *Ctx, w: []const Word) Allocator.Error!Verdict {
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
        var how = reader(w, n);
        // a recursive search in auto mode runs where nothing below it holds a real key
        if (how == .judge and c.at.auto and in("grep egrep fgrep zgrep", n) and (anyFlag(w, "-rR", "--recursive") or anyFlag(w, "-R", "--dereference-recursive")) and !anyFlag(w, "-d", "--directories") and !try links.secretBelow(c, w)) how = .run;
        // (rg leaves hidden folders out by itself, and so the places of logins)
        c.shallow = c.at.auto and eql(u8, n, "rg") and how == .run;
        defer c.shallow = false;
        if (how != .run and c.seen == null) _ = try args(c, w[1..], .other);
        if (links.through(w, n)) switch (try links.below(c, w)) {
            .inside, .plain => {},
            .hidden, .unclear => |p| if (p != .hidden or !c.at.auto) {
                v = v.worse(c.dim());
            },
            else => return .{ .ask = logins_read },
        };
        const was_words = c.words_ok;
        c.words_ok = in("cat head tail wc grep egrep fgrep zgrep rg find fd fdfind", n);
        defer c.words_ok = was_words;
        return v.worse(try args(c, w[1..], if (in("find fd fdfind", n) and how == .run) .list else .read)).worse(how); // (find -exec asks in reader)
    }
    if (in(lists, n)) {
        const was_words = c.words_ok;
        c.words_ok = eql(u8, n, "ls");
        defer c.words_ok = was_words;
        return v.worse(try args(c, w[1..], if (lines(w, n)) .read else .list)).worse(if ((eql(u8, n, "tree") and anyFlag(w, "-oR", "--output")) or (eql(u8, n, "file") and anyFlag(w, "-C", "--compile"))) .judge else .run);
    }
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

fn cd(c: *Ctx, w: []const Word) !Verdict {
    const to = if (w.len > 1) w[w.len - 1] else Word{ .text = c.at.home };
    if (to.unknown or to.glob or w.len > 2 or eql(u8, to.text, "-") or c.bases.items.len > 8) return c.stuck();
    var was = try c.place(to.text);
    var hard_to = false;
    var granted_to = false;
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
        if (p == .login) hard_to = places.hardSecret(c.at.home, r);
        if ((p == .login or p == .secret) and try c.grantedReal(r, .read)) granted_to = true;
        if (@backingInt(p) > @backingInt(was)) was = p;
        try once(c, &c.ways, l);
        try once(c, &c.bases, r);
    }
    return if (!c.outside) .run else switch (was) {
        .inside, .plain => .run,
        .hidden, .above, .unclear => c.stuck(),
        // in auto mode stepping into a folder of logins runs, but into one of real keys it asks
        .login => if (granted_to or (c.at.auto and !hard_to)) .run else .{ .ask = logins },
        .secret => if (granted_to) .run else .{ .ask = logins },
    };
}

fn once(c: *Ctx, l: *std.ArrayList([]const u8), p: []const u8) !void {
    if (!in2(l.items, p)) try l.append(c.a, p);
}

pub const Role = enum { read, list, write, other };

pub fn onePath(c: *Ctx, t_in: []const u8, glob: bool, role: Role) Allocator.Error!Verdict {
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
        if (places.isSecret(t)) return .{ .ask = loginWhy(role) };
        const dots = pattern[0] == '.' or std.mem.indexOf(u8, pattern, "/.") != null; // .env* is one of them
        // a link has a name like any other, and the shell writes it out
        const behind: places.Place = if (role == .list) .inside else try links.pattern(c, t);
        if (role != .list) c.mine = true;
        t = if (s) |i| t[0..@max(i, 1)] else ".";
        const p = try c.place(t);
        // in auto mode a glob over an ordinary login folder reads free, as its files do;
        // over a folder of real keys, or to a secret name through it, it asks as ever
        const gkind: places.Granted.Kind = switch (role) {
            .read, .list => .read,
            .write => .write,
            .other => .read,
        };
        if (@backingInt(behind) > @backingInt(places.Place.plain)) {
            const free = (behind == .hidden and c.at.auto) or (behind == .login and c.at.auto and role == .read and !try c.hard(t)) or (role != .other and try c.granted(t, gkind));
            if (!free) {
                if (behind != .hidden and behind != .unclear and role != .other) try c.noteAskedPath(t, gkind);
                return if (behind == .hidden or behind == .unclear) c.dim() else .{ .ask = loginWhy(role) };
            }
        }
        if (p == .above and role != .list) return .{ .ask = loginWhy(role) };
        if (dots) return if (p == .inside or p == .plain) c.dim() else blk: {
            if (c.at.auto and role != .other and try c.granted(t, gkind)) break :blk .run;
            if (role != .other) try c.noteAskedPath(t, gkind);
            break :blk .{ .ask = loginWhy(role) };
        };
    };
    // (`touch new` names a new file: no path by its look)
    if (std.mem.indexOfScalar(u8, t, '/') == null and t[0] != '.' and (!places.isSecret(t) or (c.at.auto and role != .write)) and !try c.there(t)) { // ("eos_token" is also what grep looks for)
        if (role == .write and c.at.ground) try c.wrote(t);
        return .run;
    }
    const p = try c.place(t);
    if (role == .write and p != .inside) try c.wrote(t);
    if (role == .write or role == .other) try c.mayWrite(t);
    // reading an agent's words in auto mode runs, and the sandbox is shown the file (elsewhere)
    if ((role == .read or role == .list) and c.words_ok and c.at.auto and try c.agentRead(t)) return .run;
    const gkind: places.Granted.Kind = switch (role) {
        .read, .list => .read,
        .write => .write,
        .other => .read,
    };
    if ((role == .read or role == .write) and try c.granted(t, gkind)) return .run; // a yes earlier covered this folder and kind
    if (role == .list) if (c.seen) |l| for (c.bases.items) |b| {
        const r = try c.at.real(c.a, b, t) orelse continue;
        if (dots_zig.memoryProject(c.at.home, r)) try l.append(c.a, r);
    };
    if (p == .inside and role != .list and !device(t)) c.mine = true;
    return switch (p) {
        .inside => if (role == .write and c.at.auto) (try auto.given(c, t) orelse .run) else .run,
        .plain => switch (role) {
            .read, .list => blk: {
                if (c.at.auto and try c.hard(t)) {
                    try c.noteAskedPath(t, .read);
                    break :blk .{ .ask = logins_read };
                }
                break :blk .run;
            },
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
            .write => if (try c.data(t)) c.dim() else blk: {
                try c.noteAskedPath(t, .write);
                break :blk .{ .ask = logins_write };
            },
            else => if (c.at.auto) blk: {
                if (role == .read and try c.hard(t)) {
                    try c.noteAskedPath(t, .read);
                    break :blk .{ .ask = logins_read };
                }
                break :blk .run;
            } else c.dim(),
        },
        // in auto mode reading a folder of logins runs, but for a real key in it (hardSecret)
        .login => if (role == .list) .run else if (role == .read and c.at.auto and !try c.hard(t)) .run else blk: {
            if (role == .read or role == .write) try c.noteAskedPath(t, gkind);
            break :blk .{ .ask = loginWhy(role) };
        },
        .secret => if (role == .list and c.at.auto) .run else blk: {
            if (role == .read or role == .write) try c.noteAskedPath(t, gkind);
            break :blk .{ .ask = loginWhy(role) };
        }, // (a name is no login)
        .unclear => c.dim(),
    };
}

/// A part only the shell will know, but for a quoted one that is a message's text.
pub fn unknown(w: []const Word) bool {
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

// what the rules are made of

fn system(p: []const u8) bool {
    return in("/usr/bin /bin /usr/local/bin /usr/sbin /sbin", std.fs.path.dirnamePosix(p) orelse "");
}

test {
    _ = words_zig;
    _ = places;
    _ = @import("rules_test.zig");
    _ = @import("rules_tricks_test.zig");
    _ = @import("rules_only_reads_test.zig");
    _ = @import("../../../agent_tools/git/git_starts.zig");
    _ = @import("plainly.zig");
    _ = @import("own_path.zig");
    _ = @import("rules_npm.zig");
    _ = ps_rules;
}
