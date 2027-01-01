//! Names, paths, keys and addresses taken out of a text.
const std = @import("std");
const builtin = @import("builtin");

const secret = "<redacted>";

const home_mark = "~";

const user_mark = "<user>";

const host_mark = "<host>";

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
}

fn isHex(c: u8) bool {
    return std.ascii.isDigit(c) or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
}

fn isB64(c: u8) bool {
    return isWord(c) or c == '+' or c == '/' or c == '=';
}

/// A fresh unmirrored writer over `out` (own buffer, stored in `self`).
fn emit(out: *std.ArrayList(u8), a: std.mem.Allocator, bytes: []const u8) !void {
    try out.appendSlice(a, bytes);
}

fn emitSecret(out: *std.ArrayList(u8), a: std.mem.Allocator) !void {
    try out.appendSlice(a, secret);
}

/// `skip` characters of a run of length `n` at `s[i..]`; the caller decides.
fn longRun(s: []const u8, i: usize, pred: fn (u8) bool) usize {
    var j = i;
    while (j < s.len and pred(s[j])) j += 1;
    return j - i;
}

/// The URL `s` starts with: its length, and the part a report may keep. http(s) and ftp, or any
/// scheme that carries a user or password.
fn urlSpan(s: []const u8) ?struct { len: usize, keep: []const u8 } {
    var n: usize = 0;
    while (n < s.len and (std.ascii.isAlphanumeric(s[n]) or s[n] == '+' or s[n] == '-' or s[n] == '.')) n += 1;
    if (!std.mem.startsWith(u8, s[n..], "://")) return null;
    const scheme = s[0..n];
    n += 3;
    // the last '@' before the host ends: a password may hold the marks that end a URL in a log line
    const auth = std.mem.indexOfAnyPos(u8, s, n, "/?# \t\r\n") orelse s.len;
    const at = std.mem.lastIndexOfScalar(u8, s[n..auth], '@');
    const eq = std.ascii.eqlIgnoreCase;
    if (at == null and !eq(scheme, "http") and !eq(scheme, "https") and !eq(scheme, "ftp")) return null;
    if (at) |k| n += k + 1;
    var end = std.mem.indexOfAnyPos(u8, s, n, "?# \t\r\n'\"(),;") orelse s.len;
    const path_end = end;
    if (end < s.len and (s[end] == '?' or s[end] == '#')) end = std.mem.indexOfAnyPos(u8, s, end, " \t\r\n'\"") orelse s.len;
    var cut = path_end;
    // trailing punctuation a log line would not mean here
    while (cut > n and std.mem.indexOfScalar(u8, ".!:", s[cut - 1]) != null) cut -= 1;
    // only the host stays: a path's last segment may be a token, and no shape rule
    // that keeps file names can tell a token from one (scrub.zig's URL rule)
    const host_end = std.mem.indexOfScalar(u8, s[n..cut], '/') orelse cut - n;
    return .{ .len = if (end == path_end) cut else end, .keep = s[n..][0..host_end] };
}

/// A word that names a credential: an exact name, a `..._key`/`...-key` name, or one
/// carrying a credential word (the same rule /feedback's scrubber uses).
fn secretName(word: []const u8) bool {
    for ([_][]const u8{ "authorization", "auth", "cookie", "set-cookie", "session", "sessionid", "session-id", "pin", "otp", "signature", "key", "password", "passwd", "passphrase", "passcode", "token", "secret", "credential" }) |n| if (std.ascii.eqlIgnoreCase(word, n)) return true;
    if (std.ascii.endsWithIgnoreCase(word, "_key") or std.ascii.endsWithIgnoreCase(word, "-key")) return true;
    for ([_][]const u8{ "secret", "password", "passwd", "passphrase", "passcode", "token", "credential", "api_key", "api-key", "apikey" }) |n| {
        if (word.len >= n.len) {
            var at: usize = 0;
            while (at + n.len <= word.len) : (at += 1) if (std.ascii.eqlIgnoreCase(word[at .. at + n.len], n)) return true;
        }
    }
    return false;
}

const ValueSpan = struct { from: usize, to: usize };

/// The value after a secret-named key at `from` (just past the key): `key=value`,
/// `key: value`, `"key": "value"`, `Authorization: Bearer <value>`. The span covers
/// the separator through the value's end (`to` is past it, before a closing quote).
/// Any non-empty value qualifies, however short or plain.
fn secretValueEnd(text: []const u8, from: usize) ?ValueSpan {
    var k = from;
    if (k < text.len and (text[k] == '"' or text[k] == '\'')) k += 1; // a quoted key's close
    while (k < text.len and (text[k] == ' ' or text[k] == '\t')) k += 1;
    if (k >= text.len or (text[k] != '=' and text[k] != ':')) return null;
    k += 1;
    if (k < text.len and text[k] == '=') k += 1; // :=
    while (k < text.len and (text[k] == ' ' or text[k] == '\t')) k += 1;
    if (k >= text.len) return null;
    const vfrom = k;
    var vend: usize = undefined;
    if (text[k] == '"' or text[k] == '\'') {
        const q = text[k];
        var e = k + 1;
        while (e < text.len and text[e] != q and text[e] != '\n') e += 1;
        if (e == k + 1) return null;
        vend = e;
    } else {
        vend = valueBreak(text, k);
        if (vend == k) return null;
        // Authorization: Bearer/Basic <value>: the scheme word is not the secret
        const first = text[k..vend];
        if (std.ascii.eqlIgnoreCase(first, "bearer") or std.ascii.eqlIgnoreCase(first, "basic")) {
            var m = vend;
            while (m < text.len and (text[m] == ' ' or text[m] == '\t')) m += 1;
            if (m > vend and valueBreak(text, m) > m) vend = valueBreak(text, m);
        }
    }
    return .{ .from = vfrom, .to = vend };
}

fn valueBreak(text: []const u8, from: usize) usize {
    var j = from;
    while (j < text.len and std.mem.indexOfScalar(u8, " \t\r\n,\"'<>;)]}", text[j]) == null) j += 1;
    return j;
}

/// Scrub one text the way every report is scrubbed (pure; tests drive it directly).
/// `home` and `data` (absolute) become `~`; the user name becomes `<user>`; the host
/// name becomes `<host>`; any other absolute path keeps only its file name; e-mails, IPs,
/// credentialed URLs and token-looking runs (hf_..., sk-..., long hex/base64) are replaced.
pub fn scrub(alloc: std.mem.Allocator, text: []const u8, home: []const u8, user: []const u8, data: []const u8) ![]u8 {
    return scrubHost(alloc, text, home, user, data, "");
}

pub fn scrubHost(alloc: std.mem.Allocator, text: []const u8, home: []const u8, user: []const u8, data: []const u8, host: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    const win = builtin.os.tag == .windows;
    while (i < text.len) {
        const c = text[i];
        // absolute paths first (longest match wins)
        if (c == '/' or (win and c == '\\') or (win and i + 1 < text.len and std.ascii.isAlphabetic(c) and text[i + 1] == ':') or
            (win and i + 2 < text.len and text[i + 1] == ':' and (text[i + 2] == '\\' or text[i + 2] == '/')))
        {
            if (data.len > 0 and std.mem.startsWith(u8, text[i..], data)) {
                i += data.len;
                try emit(&out, alloc, home_mark);
                // the rest of the path below the data dir is fine to keep
                while (i < text.len and (text[i] == '/' or (win and text[i] == '\\'))) {
                    try emit(&out, alloc, "/");
                    i += 1;
                }
                continue;
            }
            if (home.len > 1 and std.mem.startsWith(u8, text[i..], home) and (i + home.len == text.len or text[i + home.len] == '/' or home[home.len - 1] == '/')) {
                i += home.len;
                try emit(&out, alloc, home_mark);
                continue;
            }
            // some other absolute path: keep only the file name
            var j = i;
            while (j < text.len and text[j] != ' ' and text[j] != '\t' and text[j] != '\n' and text[j] != '\'' and text[j] != '"' and text[j] != '(' and text[j] != ')' and text[j] != ',' and text[j] != ':' and text[j] != ';') j += 1;
            const base = std.fs.path.basename(text[i..j]);
            try emit(&out, alloc, base);
            i = j;
            continue;
        }
        // home given with either separator (logs mix them on Windows)
        if (home.len > 1 and std.mem.startsWith(u8, text[i..], home)) {
            i += home.len;
            try emit(&out, alloc, home_mark);
            continue;
        }
        // URLs: scheme://[user:pass@]host/path?query: only the host stays (a path's last segment may be a token; the host when
        // there is no path), and it goes through the rules below
        if (std.ascii.isAlphabetic(c) and (i == 0 or !isWord(text[i - 1]))) if (urlSpan(text[i..])) |u| {
            const base = try scrubHost(alloc, u.keep, home, user, data, host);
            defer alloc.free(base);
            try emit(&out, alloc, base);
            i += u.len;
            continue;
        };
        // e-mail
        if (isWord(c) and (i == 0 or !isWord(text[i - 1]))) {
            var j = i;
            while (j < text.len and isWord(text[j])) j += 1;
            if (j < text.len and text[j] == '@') {
                var k = j + 1;
                while (k < text.len and isWord(text[k])) k += 1;
                if (k > j + 1 and std.mem.indexOfScalar(u8, text[j + 1 .. k], '.') != null) {
                    i = k;
                    try emitSecret(&out, alloc);
                    continue;
                }
            }
        }
        // a value under a secret-named key goes whatever its shape or length: a short
        // password or a 6-char token is still the credential the shape rules below miss
        if (isWord(c) and (i == 0 or !isWord(text[i - 1]))) {
            const wend = i + longRun(text, i, isWord);
            if (secretName(text[i..wend])) if (secretValueEnd(text, wend)) |v| {
                try emit(&out, alloc, text[i..v.from]);
                try emitSecret(&out, alloc);
                i = v.to;
                continue;
            };
        }
        // tokens with known shapes
        if ((c == 'h' or c == 'H') and std.ascii.startsWithIgnoreCase(text[i..], "hf_") and
            (i == 0 or !isWord(text[i - 1])))
        {
            var j = i + 3;
            while (j < text.len and (isWord(text[j]) or text[j] == '=')) j += 1;
            if (j - (i + 3) >= 8) {
                i = j;
                try emitSecret(&out, alloc);
                continue;
            }
        }
        if (c == 's' and std.mem.startsWith(u8, text[i..], "sk-") and (i == 0 or !isWord(text[i - 1]))) {
            var j = i + 3;
            while (j < text.len and (isWord(text[j]) or text[j] == '=' or text[j] == '+')) j += 1;
            if (j - (i + 3) >= 8) {
                i = j;
                try emitSecret(&out, alloc);
                continue;
            }
        }
        // IPv4 address (alone or after a colon:port)
        if (std.ascii.isDigit(c) and (i == 0 or (!std.ascii.isDigit(text[i - 1]) and text[i - 1] != '.'))) {
            var j = i;
            var ok = true;
            var parts: usize = 0;
            while (true) {
                var n: usize = 0;
                var v: u32 = 0;
                while (j < text.len and std.ascii.isDigit(text[j]) and n < 4) {
                    v = v * 10 + (text[j] - '0');
                    j += 1;
                    n += 1;
                }
                if (n == 0 or n > 3 or v > 255) {
                    ok = false;
                    break;
                }
                parts += 1;
                if (parts == 4) break;
                if (j >= text.len or text[j] != '.') {
                    ok = false;
                    break;
                }
                // a digit right after the dot belongs to the next octet
                j += 1;
            }
            if (ok and parts == 4 and (j >= text.len or (!std.ascii.isDigit(text[j]) and text[j] != '.'))) {
                i = j;
                try emitSecret(&out, alloc);
                continue;
            }
        }
        // the user name as a word (not inside longer log words) — and the host name
        // the same way (`listening on <host>:8080`, `host:port` lines): both are the
        // machine's own names, never diagnostic facts a report needs.
        if (user.len >= 2 and std.mem.startsWith(u8, text[i..], user) and
            (i == 0 or !isWord(text[i - 1])) and
            (i + user.len >= text.len or !isWord(text[i + user.len])))
        {
            i += user.len;
            try emit(&out, alloc, user_mark);
            continue;
        }
        if (host.len >= 2 and std.mem.startsWith(u8, text[i..], host) and
            (i == 0 or !isWord(text[i - 1])) and
            (i + host.len >= text.len or text[i + host.len] == ':' or !isWord(text[i + host.len]) or text[i + host.len] == '.'))
        {
            // `mybox:8080` and `mybox.local`: the name (and a `.local` tail) go whole
            i += host.len;
            if (i < text.len and text[i] == '.' and std.mem.startsWith(u8, text[i..], ".local")) i += ".local".len;
            try emit(&out, alloc, host_mark);
            continue;
        }
        // long hex runs (a bare address or fingerprint), only when not part of a word
        if (isHex(c) and (i == 0 or !isWord(text[i - 1]))) {
            const n = longRun(text, i, isHex);
            if (n >= 32) {
                i += n;
                try emitSecret(&out, alloc);
                continue;
            }
        }
        // long base64-ish runs: letters/digits with at least two of +/=, or a very long one
        if (isWord(c) and (i == 0 or !isWord(text[i - 1]))) {
            const n = longRun(text, i, isB64);
            if (n >= 40) {
                const token_run = text[i .. i + n];
                var special: usize = 0;
                for (token_run) |rc| if (rc == '+' or rc == '/' or rc == '=') {
                    special += 1;
                };
                if (special >= 2 or n >= 64) {
                    i += n;
                    try emitSecret(&out, alloc);
                    continue;
                }
            }
        }
        // one char as-is (the user name inside a longer word also lands here, char by char)
        try emit(&out, alloc, text[i .. i + 1]);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}
