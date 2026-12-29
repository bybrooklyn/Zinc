//! Opt-in error/log reports (docs/telemetry.md): off unless `zn telemetry on` (or an explicit
//! yes in `zn setup`); ZINC_TELEMETRY=0 always wins; never in test builds. A report is
//! written to <data>/telemetry/outbox on a crash or fatal error and POSTed (5 s, HTTPS)
//! by a background thread on the next start. `zn telemetry preview` shows the exact JSON.
const std = @import("std");
const builtin = @import("builtin");
const libc = @import("../../../operating_systems/pc.zig").c;
const config = @import("../../../config.zig");
const wizard = @import("../../setup/wizard.zig");
const os = @import("../../../operating_systems/os.zig");

pub const default_url = "https://zinc-stats.bybrooklyn.dev/v1/report";
/// argv[1] values a report may carry verbatim: zn's real subcommands (mirrors the
/// dispatch in main.zig — keep in step; anything else is reported as "other").
pub const known_commands = [_][]const u8{
    "--help",    "--version", "-V",       "-h",      "alloc",       "bench",      "calib",        "calib-gen",     "chat",
    "claude",    "codex",     "compile",  "devices", "doctor",      "draft-dump", "eval",         "expert-ladder", "gate",
    "gen",       "help",      "hermes",   "inspect", "kld",         "mcp",        "metal-check",  "mtp-accept",    "mtp-tune",
    "mtp-small", "opencode",  "pack",     "pause",   "perf",        "pi",         "plan",         "ple-extract",   "preflight",
    "pull",      "qch-train", "quant",    "resume",  "sensitivity", "serve",      "service",      "setup",         "status",
    "stop",      "telemetry", "tokenize", "tune",    "mcp-server",  "version",    "vision-check", "wizard",        "zir",
    // synthetic (previewBody's sample; never a real argv[1])
    "preview",
};

/// The only command name a report may carry: a known subcommand, else "other"
/// (argv[1] is user text when it is not a subcommand: a prompt, a path, a flag value).
pub fn safeCommand(command: []const u8) []const u8 {
    for (known_commands) |k| if (std.mem.eql(u8, command, k)) return k;
    return "other";
}
pub const schema_version = 1;
pub const max_report = 64 << 10;
pub const max_outbox = 20;
pub const max_age_ns: i64 = 7 * std.time.ns_per_day;
pub const send_timeout_ms: i64 = 5000;
pub const keep_lines = 200;
pub const keep_bytes = 32 << 10;

pub const State = struct {
    on: bool,
    /// Config file exists (absent file: never active, whatever the env says).
    present: bool,
    /// ZINC_TELEMETRY=0: hard off, even over `zn telemetry on`.
    hard_off: bool,

    pub fn active(s: State) bool {
        return s.on and s.present and !s.hard_off and !builtin.is_test;
    }
};

fn env(name: [*:0]const u8) ?[]const u8 {
    const v = libc.getenv(name) orelse return null;
    return std.mem.span(v);
}

pub fn state(io: std.Io, home: []const u8) State {
    const zo = env("ZINC_TELEMETRY");
    return .{
        .on = wizard.loadDeviceConfig(io, home).telemetry == .on,
        .present = configPresent(io, home),
        .hard_off = (zo != null and std.mem.eql(u8, zo.?, "0")) or offMarker(io, home),
    };
}

/// `zn telemetry off` leaves this file in the data dir: off holds even when config.json
/// cannot be read or written, or is replaced by one that says "on" (a newer zn's).
pub fn offMarker(io: std.Io, home: []const u8) bool {
    var b: [640]u8 = undefined;
    const p = markerPath(io, home, &b) orelse return false;
    _ = std.Io.Dir.cwd().statFile(io, p, .{}) catch |e| return e != error.FileNotFound; // unsure: off
    return true;
}

fn markerPath(io: std.Io, home: []const u8, b: []u8) ?[]const u8 {
    return std.fmt.bufPrint(b, "{s}/{s}/telemetry.off", .{ home, config.dataDirName(io, home) }) catch null;
}

fn setMarker(io: std.Io, home: []const u8) !void {
    var b: [640]u8 = undefined;
    const p = markerPath(io, home, &b) orelse return error.BadPath;
    if (std.fs.path.dirname(p)) |d| try std.Io.Dir.cwd().createDirPath(io, d);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = "off\n", .flags = .{ .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600) } });
}

pub fn clearMarker(io: std.Io, home: []const u8) !void {
    var b: [640]u8 = undefined;
    const p = markerPath(io, home, &b) orelse return error.BadPath;
    std.Io.Dir.cwd().deleteFile(io, p) catch |e| if (e != error.FileNotFound) return e;
}

fn configPresent(io: std.Io, home: []const u8) bool {
    var b: [640]u8 = undefined;
    const p = std.fmt.bufPrint(&b, "{s}/{s}/config.json", .{ home, config.dataDirName(io, home) }) catch return false;
    _ = std.Io.Dir.cwd().statFile(io, p, .{}) catch return false;
    return true;
}

/// A report URL is usable only over https:, or plain http: to loopback (the mock
/// tests); anything else (http to a host, other schemes, userinfo, no host) is refused.
pub fn urlAllowed(u: []const u8) bool {
    const uri = std.Uri.parse(u) catch return false;
    if (uri.user != null or uri.password != null) return false;
    const hostc = uri.host orelse return false;
    var hb: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = hostc.toRaw(&hb) catch return false;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) return host.len > 0;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http")) return false;
    return std.mem.eql(u8, host, "127.0.0.1") or std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "[::1]") or std.mem.eql(u8, host, "::1");
}

/// ZINC_TELEMETRY_URL: the endpoint override (the test mock, or a server of one's own).
pub fn endpoint() []const u8 {
    const u = env("ZINC_TELEMETRY_URL") orelse return default_url;
    if (u.len == 0) return default_url;
    return if (urlAllowed(u)) u else default_url;
}

/// True when an override was set but refused (status says so).
pub fn endpointRefused() bool {
    const u = env("ZINC_TELEMETRY_URL") orelse return false;
    return u.len > 0 and !urlAllowed(u);
}

pub fn dataDir(io: std.Io, home: []const u8, buf: []u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ home, config.dataDirName(io, home) }) catch null;
}

// ---- the log ring: the last lines of zn's own output, for reports only ----

var ring_spin: std.atomic.Value(bool) = .init(false);
var ring: [keep_lines][1024]u8 = undefined;
var ring_len: [keep_lines]u16 = @splat(0);
pub var ring_pos: usize = 0;
pub var ring_count: usize = 0;
var ring_cur: [1024]u8 = undefined;
pub var ring_cur_len: usize = 0;
pub var ring_cut = false; // ring_cur outgrew its slot: the rest of the line is dropped
const cut_mark = "[cut]";

pub fn ringFeed(bytes: []const u8) void {
    // The ring feeds from stderr writes on any thread; a spinlock (no io needed) is
    // enough: the critical section is a few hundred bytes of copying.
    while (ring_spin.swap(true, .acquire)) std.atomic.spinLoopHint();
    defer ring_spin.store(false, .release);
    ringFeedLocked(bytes);
}

fn ringFeedLocked(bytes: []const u8) void {
    for (bytes) |b| {
        if (b == '\n') {
            ringPush(ring_cur[0..ring_cur_len]);
            ring_cur_len = 0;
            ring_cut = false;
        } else if (ring_cut) {
            continue;
        } else if (ring_cur_len < ring_cur.len) {
            ring_cur[ring_cur_len] = b;
            ring_cur_len += 1;
        } else cutLong();
    }
}

/// A line longer than its slot keeps its start, up to the last blank before any path: scrub()
/// must never get half a path or name, and a home folder's name may hold a blank.
fn cutLong() void {
    const room = ring_cur[0 .. ring_cur.len - cut_mark.len];
    const path = std.mem.indexOfAny(u8, room, "/\\") orelse room.len;
    const keep = if (std.mem.lastIndexOfAny(u8, room[0..path], " \t")) |i| i + 1 else 0;
    @memcpy(ring_cur[keep..][0..cut_mark.len], cut_mark);
    ring_cur_len = keep + cut_mark.len;
    ring_cut = true;
}

fn ringPush(line: []const u8) void {
    // (a long line arrives already cut: only its start is kept, by cutLong)
    @memcpy(ring[ring_pos][0..line.len], line);
    ring_len[ring_pos] = @intCast(line.len);
    ring_pos = (ring_pos + 1) % keep_lines;
    ring_count = @min(ring_count + 1, keep_lines);
}

/// Up to `keep_lines` last lines, oldest first, joined with '\n'.
pub fn ringText(alloc: std.mem.Allocator) ![]u8 {
    while (ring_spin.swap(true, .acquire)) std.atomic.spinLoopHint();
    defer ring_spin.store(false, .release);
    return ringTextLocked(alloc);
}

fn ringTextLocked(alloc: std.mem.Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var total: usize = ring_cur_len;
    var i: usize = 0;
    while (i < ring_count) : (i += 1) total += ring_len[i] + 1;
    if (total > keep_bytes) {
        // keep the tail: it holds the error's context
        const start = (ring_pos + keep_lines - ring_count) % keep_lines;
        var lines: [keep_lines][]const u8 = undefined;
        var kept: usize = 0;
        var used: usize = 0;
        i = ring_count;
        while (i > 0) {
            i -= 1;
            const l = ring[(start + i) % keep_lines][0..ring_len[(start + i) % keep_lines]];
            if (used + l.len + 1 > keep_bytes and kept > 0) break;
            lines[kept] = l;
            kept += 1;
            used += l.len + 1;
        }
        var j = kept;
        while (j > 0) {
            j -= 1;
            try out.appendSlice(alloc, lines[j]);
            try out.append(alloc, '\n');
        }
        if (ring_cur_len > 0 and used + ring_cur_len + 1 <= keep_bytes) {
            try out.appendSlice(alloc, ring_cur[0..ring_cur_len]);
            try out.append(alloc, '\n');
        }
        return out.toOwnedSlice(alloc);
    }
    const start = (ring_pos + keep_lines - ring_count) % keep_lines;
    i = 0;
    while (i < ring_count) : (i += 1) {
        try out.appendSlice(alloc, ring[(start + i) % keep_lines][0..ring_len[(start + i) % keep_lines]]);
        try out.append(alloc, '\n');
    }
    if (ring_cur_len > 0) {
        try out.appendSlice(alloc, ring_cur[0..ring_cur_len]);
        try out.append(alloc, '\n');
    }
    return out.toOwnedSlice(alloc);
}

/// A Writer that forwards everything it receives to `next` (after feeding the ring)
/// and to nobody else. It has its OWN buffer: `next`'s buffered bytes are fed by the
/// final flush, in order, so nothing is ever reordered or duplicated.
pub const Tee = struct {
    w: std.Io.Writer,
    next: *std.Io.Writer,

    fn drainNext(next: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        return next.vtable.drain(next, data, splat);
    }

    fn drain(tw: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Tee = @fieldParentPtr("w", tw);
        const next = self.next;
        // 1) flush our own buffered bytes into next (its drain includes its buffer)
        if (tw.end > 0) {
            const n1 = try drainNext(next, &.{tw.buffered()}, 1);
            if (n1 < tw.end) return error.WriteFailed; // partial: caller keeps its bytes verbatim
            ringFeed(tw.buffered());
            _ = tw.consumeAll();
        }
        // 2) forward the new data (next drains its buffer first, then data). A zero
        //    return means "nothing taken" (next wants a flush/retry): report 0 so the
        //    caller buffers the bytes instead of losing them.
        const n2 = try drainNext(next, data, splat);
        if (n2 == 0) return 0;
        var left = n2;
        for (data) |d| {
            if (left == 0) break;
            const t = @min(d.len, left);
            ringFeed(d[0..t]);
            left -= t;
        }
        if (splat > 1 and left > 0 and data.len > 0) {
            const last = data[data.len - 1];
            var rep: usize = 0;
            while (rep + 1 < splat and left > 0) : (rep += 1) {
                const t = @min(last.len, left);
                ringFeed(last[0..t]);
                left -= t;
            }
        }
        return n2;
    }

    pub fn init(target: *std.Io.Writer, buffer: []u8) Tee {
        return .{ .w = .{ .vtable = &.{ .drain = drain }, .buffer = buffer }, .next = target };
    }
};

/// A Writer that forwards to `next` WITHOUT feeding the ring: for output that can
/// carry user content (a rejected flag/command name, a model path, a server's error
/// text). Callers keep their own buffer, like Tee's. Over a Tee (main's stderr, as
/// badFlag gets it) it writes to the Tee's own target, after flushing the Tee so
/// earlier lines stay first: wrapping the Tee itself would feed the ring anyway.
pub const Unmirrored = struct {
    w: std.Io.Writer,
    next: *std.Io.Writer,
    tee: ?*std.Io.Writer = null,

    // Through `next`'s public write API, not its vtable: a fixed/allocating target
    // buffers via writeAll (Tee's drainNext is only safe on main's file writer).
    fn forward(self: *Unmirrored, bytes: []const u8) std.Io.Writer.Error!void {
        if (self.tee) |t| try t.flush();
        try self.next.writeAll(bytes);
    }

    fn drain(uw: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Unmirrored = @fieldParentPtr("w", uw);
        if (uw.end > 0) {
            try self.forward(uw.buffered());
            _ = uw.consumeAll();
        }
        if (data.len == 0) return 0;
        var total: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            try self.forward(d);
            total += d.len;
        }
        for (0..splat) |_| {
            try self.forward(data[data.len - 1]);
            total += data[data.len - 1].len;
        }
        return total;
    }

    fn flush(uw: *std.Io.Writer) std.Io.Writer.Error!void {
        const self: *Unmirrored = @fieldParentPtr("w", uw);
        if (self.tee) |t| try t.flush();
        if (uw.end > 0) {
            try self.next.writeAll(uw.buffered());
            _ = uw.consumeAll();
        }
        try self.next.flush();
    }

    pub fn init(target: *std.Io.Writer, buffer: []u8) Unmirrored {
        const w: std.Io.Writer = .{ .vtable = &.{ .drain = drain, .flush = flush }, .buffer = buffer };
        if (target.vtable.drain == &Tee.drain) {
            const t: *Tee = @fieldParentPtr("w", target);
            return .{ .w = w, .next = t.next, .tee = target };
        }
        return .{ .w = w, .next = target };
    }
};

/// `out` with the ring bypassed (wraps a target already chained into the Tee).
pub fn unmirrored(out: *std.Io.Writer, buffer: []u8) Unmirrored {
    return Unmirrored.init(out, buffer);
}

// ---- scrubbing ----

const secret = "<redacted>";
const home_mark = "~";
const user_mark = "<user>";
const host_mark = "<host>";

/// The machine's host name (what `listening on <name>` lines and similar can carry),
/// or "" when unknown. Never sent as-is: scrub() replaces it with <host>.
pub fn hostName(buf: []u8) []const u8 {
    if (comptime builtin.os.tag == .windows) return ""; // win_c has no gethostname
    if (buf.len == 0) return "";
    const rc = libc.gethostname(buf.ptr, buf.len);
    if (rc != 0) return "";
    return std.mem.sliceTo(buf, 0);
}

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
}

fn isHex(c: u8) bool {
    return std.ascii.isDigit(c) or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
}

fn isB64(c: u8) bool {
    return isWord(c) or c == '+' or c == '/' or c == '=';
}

/// Writes `line` to `out` through a fresh Unmirrored writer (for a one-line
/// diagnostic that echoes user text: a model path, a server's error text).
pub fn unmirroredPrint(out: *std.Io.Writer, comptime fmt: []const u8, args: anytype) !void {
    var ub: [256]u8 = undefined;
    var un = Unmirrored.init(out, &ub);
    try un.w.print(fmt, args);
    try un.w.flush();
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
    return .{ .len = if (end == path_end) cut else end, .keep = std.fs.path.basenamePosix(s[n..cut]) };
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
        // URLs: scheme://[user:pass@]host/path?query: only the path's file name stays (the host when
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

pub fn userName() []const u8 {
    return env("USER") orelse env("USERNAME") orelse "";
}

// ---- the report ----

pub const Report = struct {
    kind: []const u8, // "error" | "panic"
    command: []const u8, // filtered by safeCommand in buildReport
    error_name: []const u8,
    /// No free text: buildReport sends the error name here too (a panic message can
    /// carry a path or a prompt; the error name cannot). Kept for the wire shape.
    message: []const u8,
    stack: []const []const u8,
    log_lines: []const u8, // already scrubbed
    install_id: []const u8,
    os: []const u8,
    arch: []const u8,
    cpu: []const u8,
    gpu: []const u8,
    ram_bytes: u64,
    zn_version: []const u8,
    zn_commit: []const u8,
    at_ns: i64,
};

fn jsonStr(w: *std.Io.Writer, v: []const u8) !void {
    try std.json.Stringify.value(v, .{}, w);
}

/// The exact bytes POSTed (and printed by `zn telemetry preview`).
/// Free text never leaves here: `command` is filtered to known_commands (else
/// "other") and `message` is replaced by the error name.
pub fn buildReport(a: std.mem.Allocator, r: Report) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("{\"schema\":");
    try w.print("{d}", .{schema_version});
    try w.writeAll(",\"kind\":");
    try jsonStr(w, r.kind);
    try w.writeAll(",\"command\":");
    try jsonStr(w, safeCommand(r.command));
    try w.writeAll(",\"error\":");
    try jsonStr(w, r.error_name);
    try w.writeAll(",\"message\":");
    try jsonStr(w, r.error_name);
    try w.writeAll(",\"zn_version\":");
    try jsonStr(w, r.zn_version);
    try w.writeAll(",\"zn_commit\":");
    try jsonStr(w, r.zn_commit);
    try w.writeAll(",\"os\":");
    try jsonStr(w, r.os);
    try w.writeAll(",\"arch\":");
    try jsonStr(w, r.arch);
    try w.writeAll(",\"cpu\":");
    try jsonStr(w, r.cpu);
    try w.writeAll(",\"gpu\":");
    try jsonStr(w, r.gpu);
    try w.print(",\"ram_bytes\":{d}", .{r.ram_bytes});
    try w.writeAll(",\"install_id\":");
    try jsonStr(w, r.install_id);
    try w.print(",\"at_ns\":{d}", .{r.at_ns});
    try w.writeAll(",\"stack\":[");
    for (r.stack, 0..) |f, idx| {
        if (idx > 0) try w.writeByte(',');
        try jsonStr(w, f);
    }
    try w.writeAll("],\"log\":");
    try jsonStr(w, r.log_lines);
    try w.writeAll("}\n");
    return out.toOwnedSlice();
}

// ---- hardware facts (the same probes `zn preflight` uses) ----

const Hw = struct {
    cpu: [128]u8 = undefined,
    cpu_len: usize = 0,
    gpu: [512]u8 = undefined,
    gpu_len: usize = 0,
    ram: u64 = 0,

    fn cpuText(h: *const Hw) []const u8 {
        return if (h.cpu_len == 0) "unknown" else h.cpu[0..h.cpu_len];
    }
    fn gpuText(h: *const Hw) []const u8 {
        return if (h.gpu_len == 0) "none" else h.gpu[0..h.gpu_len];
    }
};

fn hwProbe(io: std.Io) Hw {
    var h: Hw = .{};
    // RAM total (preflight's probe; a fallback of 0 when it cannot tell)
    h.ram = blk: {
        const g = @import("../../setup/preflight.zig").probeTotalRamGib(io);
        break :blk @intFromFloat(g * (1 << 30));
    };
    // CPU model: /proc/cpuinfo, macOS sysctl, Windows registry; else "unknown".
    if (cpuModel(io, &h)) {}
    // GPU: name + driver version when a driver answers; "none" otherwise.
    if (@import("../../../engine/hardware/hal.zig").Backend.info()) |d| {
        const name = std.mem.sliceTo(&d.name, 0);
        const drv = driverVersion();
        const written = std.fmt.bufPrint(&h.gpu, "{s} (driver {d})", .{ name, drv }) catch h.gpu[0..0];
        h.gpu_len = written.len;
    }
    return h;
}

fn cpuModel(io: std.Io, h: *Hw) bool {
    // Linux /proc/cpuinfo
    var buf: [16384]u8 = undefined;
    if (std.Io.Dir.openFileAbsolute(io, "/proc/cpuinfo", .{})) |f| {
        defer f.close(io);
        const n = f.readPositionalAll(io, &buf, 0) catch 0;
        var lines = std.mem.splitScalar(u8, buf[0..n], '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "model name")) continue;
            if (std.mem.indexOfScalar(u8, line, ':')) |c| {
                const name = std.mem.trim(u8, line[c + 1 ..], " \t\r");
                const len = @min(name.len, h.cpu.len);
                @memcpy(h.cpu[0..len], name[0..len]);
                h.cpu_len = len;
                return true;
            }
        }
    } else |_| {}
    if (os.sysctlStr("machdep.cpu.brand_string", &h.cpu)) |s| {
        h.cpu_len = s.len;
        return true;
    }
    if (builtin.os.tag == .windows) {
        if (winCpuModel(&h.cpu)) |s| {
            h.cpu_len = s.len;
            return true;
        }
    }
    return false;
}

fn driverVersion() u32 {
    // CUDA's driver version code (hw_probe.c's cuDriverGetVersion); 0 = not asked.
    const p = @import("../../setup/preflight.zig");
    return p.driverVersionMaybe();
}

fn winCpuModel(buf: []u8) ?[]const u8 {
    // HKLM\HARDWARE\DESCRIPTION\System\CentralProcessor\0\ProcessorNameString (via the CRT shim's registry-free path is not available; use Advapi32 directly)
    if (builtin.os.tag != .windows) return null;
    const w = std.os.windows;
    const HKEY_LOCAL_MACHINE: w.HKEY = @ptrFromInt(0x80000002);
    var key: w.HKEY = undefined;
    const sub_w = std.unicode.utf8ToUtf16LeAllocZ(std.heap.page_allocator, "HARDWARE\\DESCRIPTION\\System\\CentralProcessor\\0") catch return null;
    defer std.heap.page_allocator.free(sub_w);
    const name_w = std.unicode.utf8ToUtf16LeAllocZ(std.heap.page_allocator, "ProcessorNameString") catch return null;
    defer std.heap.page_allocator.free(name_w);
    const st = RegOpenKeyExW(HKEY_LOCAL_MACHINE, sub_w.ptr, 0, 0x20019, &key); // KEY_QUERY_VALUE|KEY_WOW64_64KEY-ish read
    if (st != 0) return null;
    defer _ = RegCloseKey(key);
    var need: u32 = 0;
    if (RegQueryValueExW(key, name_w.ptr, null, null, null, &need) != 0 or need == 0) return null;
    const vb = std.heap.page_allocator.alloc(u8, need) catch return null;
    defer std.heap.page_allocator.free(vb);
    if (RegQueryValueExW(key, name_w.ptr, null, null, vb.ptr, &need) != 0) return null;
    const wide_ptr: [*]u16 = @ptrCast(@alignCast(vb.ptr));
    const wide = wide_ptr[0 .. need / 2];
    const n = std.unicode.utf16LeToUtf8(buf, wide) catch return null;
    return std.mem.trim(u8, buf[0..n], " \t\r\x00");
}

extern "advapi32" fn RegOpenKeyExW(hkey: std.os.windows.HKEY, sub: [*:0]const u16, options: u32, sam: u32, result: *std.os.windows.HKEY) callconv(.winapi) i32;
extern "advapi32" fn RegCloseKey(hkey: std.os.windows.HKEY) callconv(.winapi) i32;
extern "advapi32" fn RegQueryValueExW(hkey: std.os.windows.HKEY, name: ?[*:0]const u16, reserved: ?*u32, kind: ?*u32, data: ?[*]u8, size: *u32) callconv(.winapi) i32;

/// A random id kept in <data>/telemetry/install_id (not derived from anything).
pub fn installId(io: std.Io, a: std.mem.Allocator, home: []const u8) ![]const u8 {
    var dirb: [640]u8 = undefined;
    const data = dataDir(io, home, &dirb) orelse return error.BadPath;
    const dir = try std.fmt.allocPrint(a, "{s}/telemetry", .{data});
    defer a.free(dir);
    const path = try std.fmt.allocPrint(a, "{s}/install_id", .{dir});
    defer a.free(path);
    var buf: [128]u8 = undefined;
    if (std.Io.Dir.cwd().readFile(io, path, &buf)) |raw| {
        const id = std.mem.trim(u8, raw, " \t\r\n\x00");
        if (id.len >= 8 and id.len < buf.len) return a.dupe(u8, id);
    } else |_| {}
    var rnd: [16]u8 = undefined;
    io.random(&rnd);
    const id = try std.fmt.allocPrint(a, "{x}", .{rnd});
    try std.Io.Dir.cwd().createDirPath(io, dir);
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = id }) catch {};
    return id;
}

// ---- stack traces ----

pub const max_frames = 32;
var trace_addrs: [max_frames + 8]usize = undefined;

/// The current trace as "function (file:line)" lines inside zn (addresses are never sent).
pub fn currentStack(io: std.Io, a: std.mem.Allocator) ![][]const u8 {
    const st = std.debug.captureCurrentStackTrace(.{}, &trace_addrs);
    return stackText(io, a, st.return_addresses);
}

/// Walk the addresses with the debug info; keep at most 32 frames whose source is in src/.
pub fn stackText(io: std.Io, a: std.mem.Allocator, addrs: []const usize) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |s| a.free(s);
        out.deinit(a);
    }
    const di = std.debug.getSelfDebugInfo() catch return out.toOwnedSlice(a);
    var syms: std.ArrayList(std.debug.Symbol) = .empty;
    defer syms.deinit(a);
    var text_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer text_arena.deinit();
    for (addrs) |addr| {
        if (out.items.len >= max_frames) break;
        if (addr < 4096) continue;
        syms.clearRetainingCapacity();
        // std subtracts 1 from a return address before lookup (SPARC excepted)
        const off: usize = if (builtin.cpu.arch == .sparc64 or builtin.cpu.arch == .sparc) 0 else 1;
        di.getSymbols(io, a, text_arena.allocator(), addr -| off, true, &syms) catch continue;
        for (syms.items) |s| {
            if (out.items.len >= max_frames) break;
            const loc = s.source_location orelse continue;
            if (!isZincSource(loc.file_name)) continue;
            const line = try std.fmt.allocPrint(a, "{s} ({s}:{d})", .{ s.name orelse "?", baseName(loc.file_name), loc.line });
            try out.append(a, line);
        }
        _ = text_arena.reset(.retain_capacity);
    }
    return out.toOwnedSlice(a);
}

fn baseName(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse std.mem.lastIndexOfScalar(u8, path, '\\');
    return if (slash) |s| path[s + 1 ..] else path;
}

fn isZincSource(path: []const u8) bool {
    // inside zn's tree: src/... or a path ending /src/...
    if (std.mem.startsWith(u8, path, "src/")) return true;
    return std.mem.indexOf(u8, path, "/src/") != null;
}

// ---- writing the outbox (also from the panic handler) ----

/// Build one report and write it to the outbox; returns the path, or null when off/absent.
/// `a` may be a fixed buffer allocator (the panic path uses stacks, not the heap).
pub fn capture(io: std.Io, a: std.mem.Allocator, home: []const u8, kind: []const u8, command: []const u8, error_name: []const u8, message: []const u8, stack: []const []const u8) ?[]const u8 {
    if (!state(io, home).active()) return null;
    return captureNow(io, a, home, kind, command, error_name, message, stack);
}

pub fn captureNow(io: std.Io, a: std.mem.Allocator, home: []const u8, kind: []const u8, command: []const u8, error_name: []const u8, message: []const u8, stack: []const []const u8) ?[]const u8 {
    var dirb: [640]u8 = undefined;
    const data = dataDir(io, home, &dirb) orelse return null;
    const raw_log = ringText(a) catch return null;
    defer a.free(raw_log);
    const id = installId(io, a, home) catch return null;
    defer a.free(id);
    // scrub the log (home, user, host name); `message` never ships — buildReport
    // sends the error name in its place, so nothing free-text is scrubbed/sent here
    var hostb: [256]u8 = undefined;
    const scrubbed = scrubHost(a, raw_log, home, userName(), data, hostName(&hostb)) catch return null;
    defer a.free(scrubbed);
    const hw = hwProbe(io);
    const at_ns = os.realNs();
    const body = buildReport(a, .{
        .kind = kind,
        .command = command,
        .error_name = error_name,
        .message = message, // dropped by buildReport (error name ships instead)
        .stack = stack,
        .log_lines = scrubbed,
        .install_id = id,
        .os = @tagName(builtin.os.tag),
        .arch = @tagName(builtin.cpu.arch),
        .cpu = hw.cpuText(),
        .gpu = hw.gpuText(),
        .ram_bytes = hw.ram,
        .zn_version = @import("build_info").version,
        .zn_commit = @import("build_info").commit,
        .at_ns = @intCast(@min(at_ns, @as(u64, @intCast(std.math.maxInt(i64))))),
    }) catch return null;
    defer a.free(body);
    if (body.len > max_report) {
        // too big: resend with the log trimmed to fit (stack and facts stay)
        const cut = buildReport(a, .{
            .kind = kind,
            .command = command,
            .error_name = error_name,
            .message = message, // dropped by buildReport (error name ships instead)
            .stack = stack,
            .log_lines = scrubbed[0..scrubbed.len -| (body.len - max_report + 64)],
            .install_id = id,
            .os = @tagName(builtin.os.tag),
            .arch = @tagName(builtin.cpu.arch),
            .cpu = hw.cpuText(),
            .gpu = hw.gpuText(),
            .ram_bytes = hw.ram,
            .zn_version = @import("build_info").version,
            .zn_commit = @import("build_info").commit,
            .at_ns = @intCast(@min(at_ns, @as(u64, @intCast(std.math.maxInt(i64))))),
        }) catch return null;
        defer a.free(cut);
        return writeOutbox(io, a, home, cut);
    }
    return writeOutbox(io, a, home, body);
}

fn writeOutbox(io: std.Io, a: std.mem.Allocator, home: []const u8, body: []const u8) ?[]const u8 {
    var dirb: [640]u8 = undefined;
    const data = dataDir(io, home, &dirb) orelse return null;
    const dir = std.fmt.allocPrint(a, "{s}/telemetry/outbox", .{data}) catch return null;
    defer a.free(dir);
    std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    // filename: the send time + a random tail (no host name, no pid in the report itself)
    var rnd: [4]u8 = undefined;
    io.random(&rnd);
    const name = std.fmt.allocPrint(a, "{s}/{d}-{x}.json", .{ dir, @as(i64, @intCast(os.realNs() / std.time.ns_per_ms)), rnd }) catch return null;
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = name, .data = body }) catch {
        a.free(name);
        return null;
    };
    pruneOutbox(io, a, home);
    return name;
}

fn outboxList(io: std.Io, a: std.mem.Allocator, home: []const u8) ?[][]const u8 {
    var dirb: [640]u8 = undefined;
    const data = dataDir(io, home, &dirb) orelse return null;
    const dirp = std.fmt.allocPrint(a, "{s}/telemetry/outbox", .{data}) catch return null;
    defer a.free(dirp);
    var d = std.Io.Dir.cwd().openDir(io, dirp, .{ .iterate = true }) catch return null;
    defer d.close(io);
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |s| a.free(s);
        out.deinit(a);
    }
    var it = d.iterate();
    while (it.next(io) catch return null) |e| {
        if (e.kind != .file) continue;
        if (!std.mem.endsWith(u8, e.name, ".json")) continue;
        out.append(a, a.dupe(u8, e.name) catch return null) catch return null;
    }
    return out.toOwnedSlice(a) catch return null;
}

const OutFile = struct { name: []const u8, mtime_ns: i64, size: u64 };

fn outboxFiles(io: std.Io, a: std.mem.Allocator, home: []const u8) ?[]OutFile {
    const names = outboxList(io, a, home) orelse return null;
    defer {
        for (names) |n| a.free(n);
        a.free(names);
    }
    var dirb: [640]u8 = undefined;
    const data = dataDir(io, home, &dirb) orelse return null;
    const dirp = std.fmt.allocPrint(a, "{s}/telemetry/outbox", .{data}) catch return null;
    defer a.free(dirp);
    var out: std.ArrayList(OutFile) = .empty;
    errdefer out.deinit(a);
    for (names) |n| {
        const full = std.fmt.allocPrint(a, "{s}/{s}", .{ dirp, n }) catch continue;
        defer a.free(full);
        const st = std.Io.Dir.cwd().statFile(io, full, .{}) catch continue;
        const dup = a.dupe(u8, n) catch continue;
        out.append(a, .{ .name = dup, .mtime_ns = @intCast(st.mtime.nanoseconds), .size = st.size }) catch {
            a.free(dup);
            return null;
        };
    }
    return out.toOwnedSlice(a) catch return null;
}

fn lessOld(_: void, a: OutFile, b: OutFile) bool {
    return a.mtime_ns < b.mtime_ns;
}

/// At most `max_outbox` files, none older than 7 days.
pub fn pruneOutbox(io: std.Io, a: std.mem.Allocator, home: []const u8) void {
    const files = outboxFiles(io, a, home) orelse return;
    defer {
        for (files) |f| a.free(f.name);
        a.free(files);
    }
    std.mem.sort(OutFile, files, {}, lessOld);
    const now: i64 = @intCast(os.realNs());
    var dirb: [640]u8 = undefined;
    const data = dataDir(io, home, &dirb) orelse return;
    const dirp = std.fmt.allocPrint(a, "{s}/telemetry/outbox", .{data}) catch return;
    defer a.free(dirp);
    for (files, 0..) |f, idx| {
        const too_many = idx < files.len -| max_outbox;
        const too_old = now - f.mtime_ns > max_age_ns;
        if (too_many or too_old) {
            const p = std.fmt.allocPrint(a, "{s}/{s}", .{ dirp, f.name }) catch continue;
            defer a.free(p);
            std.Io.Dir.deleteFileAbsolute(io, p) catch {};
        }
    }
}

fn outboxPath(io: std.Io, a: std.mem.Allocator, home: []const u8, name: []const u8) ?[]const u8 {
    var dirb: [640]u8 = undefined;
    const data = dataDir(io, home, &dirb) orelse return null;
    return std.fmt.allocPrint(a, "{s}/telemetry/outbox/{s}", .{ data, name }) catch null;
}

// ---- sending (background thread on the next start) ----

const SendCtx = struct {
    io: std.Io,
    a: std.mem.Allocator,
    home: []u8,
    url: []u8,
};

var send_started: std.atomic.Value(bool) = .init(false);

/// On the next `zn` start: when on, hand the outbox to a background thread (5 s timeout,
/// at most 5 reports, each <= 64 KB). Never blocks the caller; a no-op when off or absent.
pub fn maybeSend(io: std.Io, a: std.mem.Allocator, home: []const u8) void {
    if (!state(io, home).active()) return;
    if (send_started.swap(true, .acq_rel)) return;
    const h = a.dupe(u8, home) catch return;
    const u = a.dupe(u8, endpoint()) catch {
        a.free(h);
        return;
    };
    const th = std.Thread.spawn(.{}, sendLoop, .{SendCtx{ .io = io, .a = a, .home = h, .url = u }}) catch {
        a.free(h);
        a.free(u);
        return;
    };
    th.detach();
}

fn sendLoop(ctx: SendCtx) void {
    defer {
        ctx.a.free(ctx.home);
        ctx.a.free(ctx.url);
    }
    _ = drainOutbox(ctx.io, ctx.a, ctx.home, ctx.url);
}

const Watchdog = struct {
    fd: libc.fd_t,
    deadline: i64,
    done: std.atomic.Value(bool) = .init(false),
    fired: std.atomic.Value(bool) = .init(false),
    fn run(d: *Watchdog) void {
        while (!d.done.load(.acquire)) {
            if (nowMs() >= d.deadline) {
                d.fired.store(true, .release);
                @import("../../../operating_systems/pc.zig").cut(d.fd);
                return;
            }
            var ts: libc.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
            _ = libc.nanosleep(&ts, null);
        }
    }
};

/// One POST with a 5 s deadline, over ONE socket we open ourselves: the watchdog
/// can then shut down that fd while connect, the TLS handshake, or the read is
/// blocked (std.http.Client's own connect+handshake happens inside `request`,
/// before any socket is visible to us — a watchdog started there cannot help).
/// Plain http writes the request by hand; https wraps the same socket in
/// std.crypto.tls.Client (system CA bundle, host verified) and writes through it.
pub fn postReport(io: std.Io, a: std.mem.Allocator, url: []const u8, body: []const u8) !u16 {
    const deadline = nowMs() + send_timeout_ms;
    const uri = try std.Uri.parse(url);
    var hb: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = try std.Io.net.HostName.fromUri(uri, &hb);
    const is_tls = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    if (!is_tls and !std.ascii.eqlIgnoreCase(uri.scheme, "http")) return error.UnsupportedProtocol;
    const port = uri.port orelse @as(u16, if (is_tls) 443 else 80);
    try reachDeadline(io, host, port, deadline);
    var raw = try host.connect(io, port, .{ .mode = .stream });
    // watchdog first, on THE socket (see above); joined before the socket closes
    const dog_fd = @import("../../../operating_systems/pc.zig").fdOf(raw.socket.handle);
    var dog: Watchdog = .{ .fd = dog_fd, .deadline = deadline };
    const th = try std.Thread.spawn(.{}, Watchdog.run, .{&dog});
    defer {
        dog.done.store(true, .release);
        th.join();
        raw.close(io);
    }
    var wbuf: [8192]u8 = undefined;
    // the TLS client asserts the underlying input reader's buffer is at least
    // min_buffer_len; the plain path needs far less
    var rbuf: [std.crypto.tls.Client.min_buffer_len]u8 = undefined;
    var sw = raw.writer(io, &wbuf);
    var sr = raw.reader(io, &rbuf);
    // the request head (Host carries the port only when the URL named one)
    var headbuf: [1024]u8 = undefined;
    var pb: [512]u8 = undefined;
    const path = blk: {
        const p = uri.path.toRaw(&pb) catch break :blk "/";
        break :blk if (p.len == 0) "/" else p;
    };
    const head = try std.fmt.bufPrint(&headbuf, "POST {s} HTTP/1.1\r\nHost: {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ path, host.bytes, body.len });
    if (is_tls) {
        var bundle: std.crypto.Certificate.Bundle = .empty;
        defer bundle.deinit(a);
        try loadRoots(&bundle, a, io);
        var lock: std.Io.RwLock = .init;
        var ent: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined;
        io.random(&ent);
        var tlsrb: [std.crypto.tls.Client.min_buffer_len]u8 = undefined;
        var tlswb: [std.crypto.tls.Client.min_buffer_len]u8 = undefined;
        var tls: std.crypto.tls.Client = try std.crypto.tls.Client.init(&sr.interface, &sw.interface, .{
            .host = .{ .explicit = host.bytes },
            .ca = .{ .bundle = .{ .gpa = a, .io = io, .lock = &lock, .bundle = &bundle } },
            .read_buffer = &tlsrb,
            .write_buffer = &tlswb,
            .entropy = &ent,
            .realtime_now = std.Io.Timestamp.now(io, .real),
            .allow_truncation_attacks = true,
        });
        try tls.writer.writeAll(head);
        try tls.writer.writeAll(body);
        try tls.writer.flush();
        return statusLine(&tls.reader);
    }
    try sw.interface.writeAll(head);
    try sw.interface.writeAll(body);
    try sw.interface.flush();
    return statusLine(&sr.interface);
}

/// The system's CA roots, loaded as std.http.Client loads them before a TLS connect.
/// An empty bundle verifies nothing, and only Windows has an OS fallback: on Linux and
/// macOS every https report failed with TlsCertificateNotVerified.
pub fn loadRoots(bundle: *std.crypto.Certificate.Bundle, a: std.mem.Allocator, io: std.Io) !void {
    bundle.rescan(a, io, std.Io.Clock.real.now(io)) catch |e| switch (e) {
        error.Canceled => return e,
        else => return error.CertificateBundleLoadFailure,
    };
}

/// The status code from an HTTP response's first line ("HTTP/1.1 200 OK").
fn statusLine(r: *std.Io.Reader) !u16 {
    var line: [256]u8 = undefined;
    const got = try r.readSliceShort(&line);
    var it = std.mem.tokenizeScalar(u8, line[0..got], ' ');
    _ = it.next();
    const code_s = it.next() orelse return error.BadResponse;
    return std.fmt.parseInt(u16, code_s, 10) catch return error.BadResponse;
}

pub fn nowMs() i64 {
    const t = os.realNs();
    return @intCast(t / std.time.ns_per_ms);
}

fn reachDeadline(io: std.Io, host: std.Io.net.HostName, port: u16, deadline: i64) !void {
    const Probe = union(enum) { conn: anyerror!void, tick: anyerror!void };
    const left = deadline - nowMs();
    if (left <= 0) return error.Timeout;
    var buf: [2]Probe = undefined;
    var sel = std.Io.Select(Probe).init(io, &buf);
    const connFn = struct {
        fn go(i: std.Io, h: std.Io.net.HostName, p: u16) anyerror!void {
            var s = try h.connect(i, p, .{ .mode = .stream });
            s.close(i);
        }
        fn tick(i: std.Io, ms: i64) anyerror!void {
            try i.sleep(.fromMilliseconds(ms), .awake);
        }
    };
    sel.async(.conn, connFn.go, .{ io, host, port });
    sel.async(.tick, connFn.tick, .{ io, left });
    defer sel.cancelDiscard();
    switch (try sel.await()) {
        .conn => |r| try r,
        .tick => return error.Timeout,
    }
}

/// Send at most 5 reports, oldest first; delete each after a 2xx (and prune the rest).
/// The outbox is also pruned by age/count. Returns how many were sent.
pub fn drainOutbox(io: std.Io, a: std.mem.Allocator, home: []const u8, url: []const u8) usize {
    if (!state(io, home).active()) return 0;
    const files = outboxFiles(io, a, home) orelse return 0;
    defer {
        for (files) |f| a.free(f.name);
        a.free(files);
    }
    std.mem.sort(OutFile, files, {}, lessOld);
    var sent: usize = 0;
    for (files) |f| {
        if (sent >= 5) break;
        // stale or oversized entries go without a send attempt
        const now: i64 = @intCast(os.realNs());
        if (now - f.mtime_ns > max_age_ns or f.size > max_report) {
            const p = outboxPath(io, a, home, f.name) orelse continue;
            defer a.free(p);
            std.Io.Dir.deleteFileAbsolute(io, p) catch {};
            continue;
        }
        const p = outboxPath(io, a, home, f.name) orelse continue;
        defer a.free(p);
        var body_buf: [70 << 10]u8 = undefined;
        const body = std.Io.Dir.cwd().readFile(io, p, &body_buf) catch continue;
        const st = postReport(io, a, url, body) catch continue;
        if (st >= 200 and st < 300) {
            std.Io.Dir.deleteFileAbsolute(io, p) catch {};
            sent += 1;
            stampLastSend(io, home) catch {};
        }
    }
    pruneOutbox(io, a, home);
    return sent;
}

fn lastSendFile(io: std.Io, a: std.mem.Allocator, home: []const u8) ?[]const u8 {
    var dirb: [640]u8 = undefined;
    const data = dataDir(io, home, &dirb) orelse return null;
    return std.fmt.allocPrint(a, "{s}/telemetry/last_send", .{data}) catch null;
}

fn stampLastSend(io: std.Io, home: []const u8) !void {
    var a = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer a.deinit();
    const alloc = a.allocator();
    const p = lastSendFile(io, alloc, home) orelse return error.BadPath;
    var b: [32]u8 = undefined;
    const text = try std.fmt.bufPrint(&b, "{d}", .{@as(i64, @intCast(os.realNs()))});
    const dir = std.fs.path.dirname(p) orelse return error.BadPath;
    std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = text });
}

pub fn lastSendNs(io: std.Io, home: []const u8) ?i64 {
    var a = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer a.deinit();
    const p = lastSendFile(io, a.allocator(), home) orelse return null;
    var buf: [64]u8 = undefined;
    const raw = std.Io.Dir.cwd().readFile(io, p, &buf) catch return null;
    return std.fmt.parseInt(i64, std.mem.trim(u8, raw, " \t\r\n"), 10) catch null;
}

pub fn outboxCount(io: std.Io, a: std.mem.Allocator, home: []const u8) usize {
    const files = outboxFiles(io, a, home) orelse return 0;
    defer {
        for (files) |f| a.free(f.name);
        a.free(files);
    }
    return files.len;
}

// ---- `zn telemetry on|off|status|preview` ----

pub fn run(io: std.Io, a: std.mem.Allocator, home: []const u8, args: []const []const u8, out: *std.Io.Writer) !u8 {
    // no subcommand: status
    const sub = if (args.len > 0) args[0] else "status";
    if (std.mem.eql(u8, sub, "on")) {
        if (builtin.is_test) {
            try out.print("zn telemetry: never active in test builds; nothing changed\n", .{});
            try out.flush();
            return 0;
        }
        var cfg = wizard.loadDeviceConfig(io, home);
        cfg.telemetry = .on;
        clearMarker(io, home) catch {
            try out.print("zn telemetry: could not remove the off marker in the data directory; still off\n", .{});
            try out.flush();
            return 1;
        };
        _ = installId(io, a, home) catch {};
        wizard.saveDeviceConfig(io, home, cfg) catch |e| {
            var mb: [1024]u8 = undefined;
            try out.print("{s}\n", .{wizard.configProblem(io, home, &mb) orelse @errorName(e)});
            try out.flush();
            return 1;
        };
        try out.print("zn telemetry: on (endpoint {s}; `zn telemetry preview` shows a report)\n", .{endpoint()});
        try out.flush();
        return 0;
    }
    if (std.mem.eql(u8, sub, "off")) {
        var cfg = wizard.loadDeviceConfig(io, home);
        cfg.telemetry = .off;
        // the marker always: off must last past a config that cannot be written or is replaced
        const marked = if (setMarker(io, home)) |_| true else |_| false;
        var stored = true;
        wizard.saveDeviceConfig(io, home, cfg) catch |e| switch (e) {
            error.BadConfig, error.NewerConfig => stored = false,
            else => return e,
        };
        if (!marked and !stored) {
            try out.print("zn telemetry: could not store off anywhere (config.json is unreadable and the marker file cannot be written): telemetry may come back on\n", .{});
            try out.flush();
            return 1;
        }
        try out.print("zn telemetry: off (nothing is collected or sent)\n", .{});
        try out.flush();
        return 0;
    }
    if (std.mem.eql(u8, sub, "status")) {
        const st = state(io, home);
        const where = if (!st.present) "not set up yet" else if (st.hard_off) "by ZINC_TELEMETRY=0, or the telemetry.off file in the data folder; `zn telemetry on` removes that" else "in config.json";
        try out.print("zn telemetry: {s} ({s})\n", .{ if (st.active()) "on" else "off", where });
        try out.print("  endpoint: {s}\n", .{endpoint()});
        if (endpointRefused()) try out.print("  note: ZINC_TELEMETRY_URL refused (only https, or http to loopback); using the default\n", .{});
        if (lastSendNs(io, home)) |ns| {
            try out.print("  last send: {d} (unix ns)\n", .{ns});
        } else {
            try out.print("  last send: never\n", .{});
        }
        try out.print("  outbox: {d} report(s) waiting\n", .{outboxCount(io, a, home)});
        try out.flush();
        return 0;
    }
    if (std.mem.eql(u8, sub, "preview")) {
        const body = previewBody(io, a, home) orelse {
            try out.print("zn telemetry preview: could not build a report\n", .{});
            try out.flush();
            return 1;
        };
        defer a.free(body);
        try out.writeAll(body);
        try out.flush();
        return 0;
    }
    try out.print("usage: zn telemetry on|off|status|preview     (preview: what it would send)\n", .{});
    try out.flush();
    return if (@import("../cli_io.zig").wantsHelp(sub)) 0 else @backingInt(config.ExitCode.usage);
}

/// The exact JSON the next report would contain (sample error, nothing sent).
pub fn previewBody(io: std.Io, a: std.mem.Allocator, home: []const u8) ?[]u8 {
    var dirb: [640]u8 = undefined;
    const data = dataDir(io, home, &dirb) orelse return null;
    const raw_log = ringText(a) catch return null;
    defer a.free(raw_log);
    const sample = "zn: sample error (preview)\n";
    const combined = std.fmt.allocPrint(a, "{s}{s}", .{ raw_log, sample }) catch return null;
    defer a.free(combined);
    var hostb: [256]u8 = undefined; // as capture() scrubs: the preview is the report
    const clean = scrubHost(a, combined, home, userName(), data, hostName(&hostb)) catch return null;
    defer a.free(clean);
    const id = installId(io, a, home) catch return null;
    defer a.free(id);
    const hw = hwProbe(io);
    var stack_lines: [1][]const u8 = .{"preview (telemetry.zig:0)"};
    return buildReport(a, .{
        .kind = "error",
        .command = "preview",
        .error_name = "SampleError",
        .message = "sample error (preview)",
        .stack = &stack_lines,
        .log_lines = clean,
        .install_id = id,
        .os = @tagName(builtin.os.tag),
        .arch = @tagName(builtin.cpu.arch),
        .cpu = hw.cpuText(),
        .gpu = hw.gpuText(),
        .ram_bytes = hw.ram,
        .zn_version = @import("build_info").version,
        .zn_commit = @import("build_info").commit,
        .at_ns = @intCast(@min(os.realNs(), @as(u64, @intCast(std.math.maxInt(i64))))),
    }) catch null;
}

// ---- setup's one question ----

/// Asked once by `zn setup`: remember the answer in the config. `--yes` never turns it on:
/// only an explicit yes (or `zn telemetry on`) does. No terminal / EOF / Enter = No.
pub fn setupAsk(ask: wizard_setupAsk, out: *std.Io.Writer, home: []const u8, io: std.Io, a: std.mem.Allocator, default_on: bool) !bool {
    _ = &default_on; // the recorded answer wins; never re-asks
    _ = a;
    var pm: [1024]u8 = undefined;
    if (wizard.configProblem(io, home, &pm) != null) return false; // the answer could not be kept: do not ask
    const cfg = wizard.loadDeviceConfig(io, home);
    // already answered (either way): keep it, do not ask again
    if (cfg.telemetry_asked) return cfg.telemetry == .on;
    if (ask.auto or !ask.tty) {
        // --yes, or no terminal (a pipe's `y` is not a person's answer: `yes | zn
        // setup` is --yes), takes No and records NOTHING: asked stays false, so the
        // next interactive setup still asks once (and keeps it off)
        return false;
    }
    const ans = try askYesNo(ask, out, "Send anonymous error reports and logs to help fix bugs? (you can see exactly what is sent with `zn telemetry preview`)", false);
    var next = cfg;
    next.telemetry = if (ans) .on else .off;
    next.telemetry_asked = true;
    wizard.saveDeviceConfig(io, home, next) catch {};
    return ans;
}

const wizard_setupAsk = @import("../../setup/setup.zig").Ask;

fn askYesNo(ask: wizard_setupAsk, out: *std.Io.Writer, q: []const u8, default: bool) !bool {
    if (ask.auto) return default;
    try out.print("{s} [{s}]: ", .{ q, if (default) "Y/n" else "y/N" });
    try out.flush();
    var buf: [16]u8 = undefined;
    const ans = ask.line(&buf);
    if (ans.len == 0) return default;
    return ans[0] == 'y' or ans[0] == 'Y';
}

/// The setup question as a pure decision (tests): explicit yes only; --yes and EOF are No.
pub fn setupDecision(auto: bool, raw: []const u8) bool {
    if (auto) return false;
    return raw.len > 0 and (raw[0] == 'y' or raw[0] == 'Y');
}

// ---- panic path: synchronous write, no heap, no locks held across it ----

var panic_home_buf: [512]u8 = undefined;
var panic_home_len: usize = 0;
var panic_cmd_buf: [64]u8 = undefined;
var panic_cmd_len: usize = 0;
/// The panic path's heap: a full log ring (32 KiB) is held raw, scrubbed and in the body, and a
/// fixed buffer never reclaims; 80 KiB failed silently with a ring of about 24 KiB.
pub const crash_heap = 256 << 10;
var panic_in_handler: std.atomic.Value(bool) = .init(false);

/// From main, early: remembers home + command name for the panic handler, and starts the
/// background sender. No-ops when off.
pub fn initFor(io: std.Io, a: std.mem.Allocator, home: []const u8, command: []const u8) void {
    const n = @min(home.len, panic_home_buf.len - 1);
    @memcpy(panic_home_buf[0..n], home[0..n]);
    panic_home_len = n;
    const m = @min(command.len, panic_cmd_buf.len - 1);
    @memcpy(panic_cmd_buf[0..m], command[0..m]);
    panic_cmd_len = m;
    if (sendOnStart(command)) maybeSend(io, a, home);
}

/// `zn telemetry ...` never drains the outbox: `off` must not send on its way out.
pub fn sendOnStart(command: []const u8) bool {
    return !std.mem.eql(u8, command, "telemetry");
}

/// The panic handler's report (called from main's onPanic, before the default print).
/// Everything runs on fixed buffers (no GPA allocation).
pub fn onCrash(msg: []const u8, addr: ?usize) void {
    if (panic_in_handler.swap(true, .acq_rel)) return;
    if (panic_home_len == 0) return;
    const home = panic_home_buf[0..panic_home_len];
    const command = if (panic_cmd_len > 0) panic_cmd_buf[0..panic_cmd_len] else "zn";
    var heap_buf: [crash_heap]u8 align(8) = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&heap_buf);
    const fa = fba.allocator();
    var threaded: std.Io.Threaded = .init(fa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const stack = currentStack(io, fa) catch &.{};
    _ = capture(io, fa, home, "panic", command, "Panic", msg, stack);
    _ = addr;
}

// ---- the fatal-error path (main) ----

/// A fatal error exit also leaves a report in the outbox (when on).
pub fn captureError(io: std.Io, a: std.mem.Allocator, home: []const u8, command: []const u8, err: anyerror) void {
    if (!state(io, home).active()) return;
    const stack = currentStack(io, a) catch &.{};
    defer {
        for (stack) |s| a.free(s);
        a.free(stack);
    }
    _ = capture(io, a, home, "error", command, @errorName(err), @errorName(err), stack);
}

// ---- tests ----

// ---- the sender against a loopback mock (exactly one report, outbox emptied) ----

// ---- privacy: command, URL, ring leaks, --yes ----

test {
    _ = @import("telemetry_test.zig");
}
