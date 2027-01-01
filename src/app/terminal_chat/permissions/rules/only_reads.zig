//! Auto mode: a command that only reads, also in a `for` loop with plain words, so the judge is
//! not asked about it. Loops are unrolled with those words, and what is left must pass the usual
//! rules as `run` and every program must be one that only reads. Anything that cannot be read
//! strictly here is false, and the usual rules decide as before.
const std = @import("std");
const rules = @import("../rules.zig");
const places = @import("../places.zig");
const words_zig = @import("../words.zig");
const scripts = @import("scripts.zig");
const git = @import("../rules_git.zig");
const Allocator = std.mem.Allocator;
const Word = rules.Word;
const eql = std.mem.eql;
const in = rules.in;

pub fn run(a: Allocator, at: *const places.Places, text: []const u8) !bool {
    // bash's $'..' and $".." quote by other rules than the walk below knows
    if (badSubst(text) or std.mem.indexOf(u8, text, "$'") != null or std.mem.indexOf(u8, text, "$\"") != null) return false;
    const expanded = (try unroll(a, text)) orelse return false;
    if (expanded.len > 64 << 10 or badSubst(expanded)) return false;
    // what is left once the loops are written out must hold nothing that bash reads a second time
    return rules.literal(expanded, at.auto) and try validate(a, at, expanded);
}

fn validate(a: Allocator, at: *const places.Places, text: []const u8) !bool {
    const s = try words_zig.parse(a, text, at.home);
    if (s.odd != null) return false;
    for (s.cmds) |cmd| {
        if (cmd.texts.len > 0 or cmd.sets.len > 0 or cmd.words.len == 0) return false;
        for (cmd.files) |f| if (f.write or f.to.unknown) return false;
        if (cmd.words[0].unknown or cmd.words[0].glob) return false;
    }
    const eff = try rules.commands(a, at, text);
    if (eff.len == 0) return false;
    for (eff) |w| {
        if (!allowed(w)) return false;
        const n = rules.name(w[0]);
        for (w[1..]) |x| if (x.unknown) {
            if (!((eql(u8, n, "echo") or eql(u8, n, "printf")) and isName(x.name))) return false;
        };
    }
    var c: rules.Ctx = .{ .a = a, .at = at, .outside = true, .text = text };
    try c.bases.append(a, at.root);
    return (try scripts.script(&c, text)) == .run;
}

fn allowed(w: []const Word) bool {
    if (w.len == 0) return false;
    const w0 = w[0];
    if (w0.unknown or w0.glob) return false;
    const n = rules.name(w0);
    if (std.mem.indexOfScalar(u8, w0.text, '/') != null and !systemPath(w0.text)) return false;
    if (in("unset shift return exit wait sleep", n)) return false;
    if (eql(u8, n, "gh")) return ghOk(w);
    if (eql(u8, n, "git")) return gitOk(w);
    if (!in(rules.reads, n) and !in(rules.lists, n)) return false;
    if (eql(u8, n, "sed")) for (w[1..]) |x| {
        const t = x.text;
        if (eql(u8, t, "-i") or std.mem.startsWith(u8, t, "--in-place")) return false;
        if (t.len > 1 and t[0] == '-' and t[1] != '-' and std.mem.indexOfScalar(u8, t[1..], 'i') != null) return false;
    };
    return true;
}

fn systemPath(p: []const u8) bool {
    return in("/usr/bin /bin /usr/local/bin /usr/sbin /sbin", std.fs.path.dirnamePosix(p) orelse "");
}

fn gitOk(w: []const Word) bool {
    const s = git.sub(w);
    if (s.len == 0) return true;
    if (s[0].unknown or s[0].glob or !in(git.reads, s[0].text)) return false;
    for (w) |x| if (std.mem.indexOf(u8, x.text, "ext::") != null) return false;
    return true;
}

fn ghOk(w: []const Word) bool {
    if (w.len == 1) return true;
    const what = w[1].text;
    if (w[1].unknown or w[1].glob) return false;
    if (eql(u8, what, "api")) return apiOk(w);
    if (w.len < 3) return false;
    const act = w[2].text;
    const ok = (eql(u8, what, "repo") and in("list view", act)) or ((eql(u8, what, "pr") or eql(u8, what, "issue")) and in("list view", act));
    if (!ok) return false;
    for (w[3..]) |x| {
        const t = x.text;
        if (x.unknown or x.glob) return false;
        if (shortHas(t, 'w') or std.mem.startsWith(u8, t, "--w")) return false; // (a browser; --watch waits)
        if (std.mem.startsWith(u8, t, "--hostname")) return false;
        if (std.mem.indexOf(u8, t, "://") != null and !std.mem.startsWith(u8, t, "https://github.com/")) return false;
    }
    return true;
}

fn apiOk(w: []const Word) bool {
    var endpoint = false;
    var i: usize = 2;
    while (i < w.len) : (i += 1) {
        const x = w[i];
        const t = x.text;
        if (x.unknown or x.glob) return false;
        if (eql(u8, t, "-X") or eql(u8, t, "--method")) {
            if (i + 1 >= w.len or !in("GET get", w[i + 1].text)) return false;
            i += 1;
        } else if (std.mem.startsWith(u8, t, "--method=")) {
            if (!in("GET get", t["--method=".len..])) return false;
        } else if (std.mem.startsWith(u8, t, "-X") and t.len > 2) {
            if (!in("GET get", t[2..])) return false;
        } else if (eql(u8, t, "-H") or eql(u8, t, "--header")) {
            if (i + 1 >= w.len or !accept(w[i + 1].text)) return false;
            i += 1;
        } else if (std.mem.startsWith(u8, t, "--header=")) {
            if (!accept(t["--header=".len..])) return false;
        } else if (in("-q --jq -t --template", t)) {
            if (i + 1 >= w.len or w[i + 1].unknown) return false;
            if ((eql(u8, t, "-q") or eql(u8, t, "--jq")) and hasEnv(w[i + 1].text)) return false;
            i += 1;
        } else if (std.mem.startsWith(u8, t, "--jq=")) {
            if (hasEnv(t["--jq=".len..])) return false;
        } else if (std.mem.startsWith(u8, t, "--template=")) {
            // a format for what comes back
        } else if (eql(u8, t, "--cache")) {
            if (i + 1 >= w.len or !digits(w[i + 1].text)) return false;
            i += 1;
        } else if (std.mem.startsWith(u8, t, "--cache=")) {
            if (!digits(t["--cache=".len..])) return false;
        } else if (in("--paginate --slurp -i --include", t)) {
            // more of the same answer, or its headers
        } else if (t.len > 0 and t[0] == '-') {
            return false; // -f and -F send something, --input a file; the rest is not known here
        } else {
            if (endpoint) return false;
            endpoint = true;
            if (eql(u8, t, "graphql")) return false;
            if (std.mem.indexOf(u8, t, "://") != null and !std.mem.startsWith(u8, t, "https://api.github.com/")) return false;
            for (t) |ch| if (std.mem.indexOfScalar(u8, "*?[@", ch) != null) return false;
        }
    }
    return endpoint;
}

fn accept(t: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(std.mem.trimStart(u8, t, " \t"), "accept:");
}

fn hasEnv(t: []const u8) bool {
    return std.ascii.findIgnoreCase(t, "env") != null;
}

fn digits(t: []const u8) bool {
    if (t.len == 0) return false;
    for (t) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

fn shortHas(t: []const u8, ch: u8) bool {
    return t.len > 1 and t[0] == '-' and t[1] != '-' and std.mem.indexOfScalar(u8, t[1..], ch) != null;
}

fn isName(s: []const u8) bool {
    if (s.len == 0 or !(std.ascii.isAlphabetic(s[0]) or s[0] == '_')) return false;
    for (s) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '_')) return false;
    return true;
}

/// `$(...)` or a backtick that runs a command, outside single quotes.
fn badSubst(text: []const u8) bool {
    var sq = false;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const ch = text[i];
        if (sq) {
            if (ch == '\'') sq = false;
            continue;
        }
        switch (ch) {
            '\\' => i += 1,
            '\'' => sq = true,
            '`' => return true,
            '$' => if (i + 1 < text.len and text[i + 1] == '(') return true,
            else => {},
        }
    }
    return false;
}

/// One `for NAME in words; do body; done` (also after a `|` or `;`), unrolled with those words.
/// Null: a loop that is not written this plainly. Nested loops are not unrolled.
fn unroll(a: Allocator, text: []const u8) !?[]const u8 {
    var cur = text;
    for (0..5) |iter| {
        const toks = try tokenize(a, cur);
        const fi = findFor(toks) orelse return cur;
        if (iter == 4) return null;
        cur = (try expandOnce(a, cur, toks, fi)) orelse return null;
    }
    return null;
}

const Tok = struct {
    text: []const u8, // without its quotes
    raw: []const u8,
    start: usize,
    end: usize,
    sep: bool = false,
    at_start: bool = false,
    dirty: bool = false, // holds a `$` or a backtick: not a plain word
};

fn findFor(toks: []const Tok) ?usize {
    for (toks, 0..) |t, i| if (!t.sep and t.at_start and !t.dirty and eql(u8, t.raw, t.text) and eql(u8, t.text, "for")) return i;
    return null;
}

fn expandOnce(a: Allocator, text: []const u8, toks: []const Tok, fi: usize) !?[]u8 {
    if (fi + 2 >= toks.len) return null;
    const var_tok = toks[fi + 1];
    if (var_tok.sep or var_tok.dirty or !eql(u8, var_tok.raw, var_tok.text) or !plainName(var_tok.text)) return null;
    const in_tok = toks[fi + 2];
    if (in_tok.sep or in_tok.dirty or !eql(u8, in_tok.raw, in_tok.text) or !eql(u8, in_tok.text, "in")) return null;
    var values: std.ArrayList(Tok) = .empty;
    var j = fi + 3;
    while (j < toks.len and !toks[j].sep) : (j += 1) try values.append(a, toks[j]);
    if (values.items.len == 0 or values.items.len > 16) return null;
    for (values.items) |v| if (v.dirty or !safeValue(v.text)) return null;
    if (j >= toks.len or !(eql(u8, toks[j].text, ";") or eql(u8, toks[j].text, "\n"))) return null;
    while (j < toks.len and toks[j].sep and (eql(u8, toks[j].text, ";") or eql(u8, toks[j].text, "\n"))) j += 1;
    if (j >= toks.len) return null;
    const do_tok = toks[j];
    if (do_tok.sep or do_tok.dirty or !eql(u8, do_tok.raw, do_tok.text) or !eql(u8, do_tok.text, "do")) return null;
    var done_tok: ?Tok = null;
    for (toks[j + 1 ..]) |t| {
        if (t.sep or !t.at_start or t.dirty or !eql(u8, t.raw, t.text)) continue;
        if (eql(u8, t.text, "for")) return null; // nested: not followed here
        if (eql(u8, t.text, "done")) {
            done_tok = t;
            break;
        }
    }
    const done = done_tok orelse return null;
    const body = text[do_tok.end..done.start];
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, text[0..toks[fi].start]);
    for (values.items, 0..) |v, vi| {
        if (vi > 0) try out.append(a, ';');
        try out.appendSlice(a, try subst(a, body, var_tok.text, v.text));
    }
    try out.appendSlice(a, text[done.end..]);
    if (out.items.len > 64 << 10) return null;
    return out.items;
}

/// A loop's own variable. Not one that bash or a program reads (PATH, IFS, https_proxy).
fn plainName(s: []const u8) bool {
    if (!isName(s) or std.mem.indexOf(u8, s, "proxy") != null) return false;
    for (s) |ch| if (std.ascii.isUpper(ch)) return false;
    return true;
}

fn safeValue(s: []const u8) bool {
    if (s.len == 0 or s[0] == '-') return false;
    for (s) |ch| if (!(std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "._-/:@%+=,", ch) != null)) return false;
    return true;
}

/// `body` with `$NAME` and `${NAME}` written as `value`, outside single quotes.
fn subst(a: Allocator, body: []const u8, name: []const u8, value: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var sq = false;
    var dq = false;
    var i: usize = 0;
    while (i < body.len) {
        const ch = body[i];
        if (sq) {
            try out.append(a, ch);
            if (ch == '\'') sq = false;
            i += 1;
            continue;
        }
        if (ch == '\\' and i + 1 < body.len) {
            try out.appendSlice(a, body[i .. i + 2]);
            i += 2;
            continue;
        }
        if (dq and ch == '"') {
            dq = false;
            try out.append(a, ch);
            i += 1;
            continue;
        }
        if (!dq and ch == '\'') {
            sq = true;
            try out.append(a, ch);
            i += 1;
            continue;
        }
        if (!dq and ch == '"') {
            dq = true;
            try out.append(a, ch);
            i += 1;
            continue;
        }
        if (ch == '$' and i + 1 < body.len) {
            const n = body[i + 1];
            if (std.mem.indexOfScalar(u8, "@*#?!$-0123456789", n) != null) {
                try out.appendSlice(a, body[i .. i + 2]);
                i += 2;
                continue;
            }
            if (n == '{') {
                const close = std.mem.indexOfScalarPos(u8, body, i + 2, '}') orelse {
                    try out.appendSlice(a, body[i..]);
                    break;
                };
                if (eql(u8, body[i + 2 .. close], name)) try out.appendSlice(a, value) else try out.appendSlice(a, body[i .. close + 1]);
                i = close + 1;
                continue;
            }
            var k = i + 1;
            while (k < body.len and (std.ascii.isAlphanumeric(body[k]) or body[k] == '_')) k += 1;
            if (k == i + 1) {
                try out.append(a, ch);
                i += 1;
                continue;
            }
            if (eql(u8, body[i + 1 .. k], name)) try out.appendSlice(a, value) else try out.appendSlice(a, body[i..k]);
            i = k;
            continue;
        }
        try out.append(a, ch);
        i += 1;
    }
    return out.items;
}

fn tokenize(a: Allocator, text: []const u8) ![]const Tok {
    var out: std.ArrayList(Tok) = .empty;
    var at_start = true;
    var boundary = true;
    var i: usize = 0;
    while (i < text.len) {
        const ch = text[i];
        if (ch == ' ' or ch == '\t' or ch == '\r') {
            boundary = true;
            i += 1;
            continue;
        }
        if (ch == '#' and boundary) {
            while (i < text.len and text[i] != '\n') i += 1;
            continue;
        }
        if (std.mem.indexOfScalar(u8, ";|&\n()<>", ch) != null) {
            try out.append(a, .{ .text = text[i .. i + 1], .raw = text[i .. i + 1], .start = i, .end = i + 1, .sep = true });
            at_start = true;
            boundary = true;
            i += 1;
            continue;
        }
        const from = i;
        while (i < text.len and std.mem.indexOfScalar(u8, " \t\r\n;|&()<>", text[i]) == null) {
            switch (text[i]) {
                '\'' => {
                    i += 1;
                    while (i < text.len and text[i] != '\'') i += 1;
                    if (i < text.len) i += 1;
                },
                '"' => {
                    i += 1;
                    while (i < text.len and text[i] != '"') {
                        if (text[i] == '\\' and i + 1 < text.len) i += 1;
                        i += 1;
                    }
                    if (i < text.len) i += 1;
                },
                '\\' => i = @min(i + 2, text.len),
                else => i += 1,
            }
        }
        const raw = text[from..i];
        const plain = std.mem.indexOfAny(u8, raw, "'\"\\") == null;
        const t: Tok = .{
            .text = if (plain) raw else try dequote(a, raw),
            .raw = raw,
            .start = from,
            .end = i,
            .at_start = at_start,
            .dirty = std.mem.indexOfAny(u8, raw, "$`") != null,
        };
        try out.append(a, t);
        at_start = t.at_start and !t.dirty and eql(u8, t.raw, t.text) and in("do then else elif if while until !", t.text);
        boundary = false;
    }
    return out.items;
}

fn dequote(a: Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        switch (raw[i]) {
            '\'' => {
                i += 1;
                while (i < raw.len and raw[i] != '\'') : (i += 1) try out.append(a, raw[i]);
                if (i < raw.len) i += 1;
            },
            '"' => {
                i += 1;
                while (i < raw.len and raw[i] != '"') {
                    if (raw[i] == '\\' and i + 1 < raw.len and std.mem.indexOfScalar(u8, "$`\"\\", raw[i + 1]) != null) {
                        try out.append(a, raw[i + 1]);
                        i += 2;
                    } else {
                        try out.append(a, raw[i]);
                        i += 1;
                    }
                }
                if (i < raw.len) i += 1;
            },
            '\\' => {
                if (i + 1 < raw.len) {
                    if (raw[i + 1] != '\n') try out.append(a, raw[i + 1]);
                    i += 2;
                } else i += 1;
            },
            else => |ch| {
                try out.append(a, ch);
                i += 1;
            },
        }
    }
    return out.items;
}
