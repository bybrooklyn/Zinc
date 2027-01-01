//! Where a path leads, for rules.zig: into the project, to a place that holds logins, or
//! elsewhere. Links are followed: a link in the project can point anywhere.
const std = @import("std");
const builtin = @import("builtin");
const linux = if (builtin.os.tag == .macos) @import("../../../operating_systems/mac/mac_linux.zig") else std.os.linux;
const listing = @import("../../../agent_tools/undo/listing.zig");
const Allocator = std.mem.Allocator;

pub const Place = enum {
    inside, // the project, /tmp, /dev/null
    plain, // an ordinary file or folder elsewhere
    hidden, // in a hidden folder of HOME: a program's own files, perhaps logins; the names alone give nothing away
    login, // such a folder that is known to hold a login: its names are only names, too
    above, // HOME itself or a folder over it: reading all of it reads the logins too
    secret, // hidden in HOME, a known name for a login, the system's own
    unclear,
};

/// Folders and files in HOME that hold logins, private messages or what was typed and visited.
const logins = [_][]const u8{
    ".config/gh",              ".config/hub",           ".config/glab-cli",             ".config/gcloud",              ".config/rclone",         ".config/op",                ".config/sops",        ".config/github-copilot",
    ".config/google-chrome",   ".config/chromium",      ".config/BraveSoftware",        ".config/vivaldi",             ".config/microsoft-edge", ".config/discord",           ".config/Signal",      ".config/Slack",
    ".config/Element",         ".config/Bitwarden",     ".config/1Password",            ".mozilla",                    ".zen",                   ".thunderbird",              ".docker",             ".terraform.d",
    ".local/share/keyrings",   ".local/share/kwalletd", ".local/share/TelegramDesktop", ".claude",                     ".codex",                 ".gemini",                   ".pi",                 ".bash_history",
    ".zsh_history",            ".local/share/fish",     ".python_history",              ".node_repl_history",          ".psql_history",          ".local/share/Steam/config", ".zinc/conversations", ".q4z/conversations",
    ".cargo/credentials.toml", ".gem/credentials",      ".config/configstore",          ".config/fish/fish_variables",
};

/// The same on macOS, besides those.
const mac_logins = [_][]const u8{
    "Library/Keychains",                    "Library/Cookies",                           "Library/Mail",                               "Library/Messages",                      "Library/Safari",                            "Library/Calendars",
    "Library/Accounts",                     "Library/Passwords",                         "Library/Contacts",                           "Library/HTTPStorages",                  "Library/Application Support/AddressBook",   "Library/Application Support/Google/Chrome",
    "Library/Application Support/Chromium", "Library/Application Support/BraveSoftware", "Library/Application Support/Microsoft Edge", "Library/Application Support/Vivaldi",   "Library/Application Support/Firefox",       "Library/Application Support/discord",
    "Library/Application Support/Slack",    "Library/Application Support/Signal",        "Library/Application Support/1Password",      "Library/Application Support/Bitwarden", "Library/Application Support/com.apple.TCC", "Library/Application Support/Claude",
    "Library/Application Support/gcloud",   "Library/Group Containers",
};
const mac = builtin.os.tag == .macos;
const win = builtin.os.tag == .windows;
const on_win = @import("places_win.zig");
pub const longest = 255; // a name in a folder: a longer word is text, and the system is not asked for it

pub const Places = struct {
    io: std.Io,
    root: []const u8, // absolute, links followed
    home: []const u8,
    ground: bool = false, // `root` is no project (ground.zig): nothing in it counts as inside
    since: i96 = 0, // when the chat began, on the real clock
    undo: ?*@import("../../../agent_tools/undo/undo.zig").Undo = null, // of a command in the sandbox: what it deletes may come back
    dots: ?*@import("dots.zig").Seen = null, // the dot files of the home that the user said yes to
    sudo: ?*@import("rules_sudo.zig").Seen = null, // /sudo is on, for this command
    chat: ?*const @import("../../../agent_tools/undo/undo.zig").Undo = null, // it knows which files this chat found here
    auto: bool = false, // auto mode: only real damage is asked about (rules_auto.zig)
    kept: bool = false, // and /undo gets a copy of what a command changes in `root`
    tmp: []const []const u8 = &.{}, // Zinc's own folders for scratch files, links followed
    grants: ?*Granted = null, // a yes in this chat: same folder, same kind (rules.zig)
    web: bool = false, // other people's text is in the chat

    /// The real path behind `path` as seen from `base`; null: it cannot be told.
    pub fn real(p: *const Places, a: Allocator, base: []const u8, path: []const u8) Allocator.Error!?[]const u8 {
        if (win) return on_win.real(p.io, a, base, path);
        var at: []const u8 = if (std.fs.path.isAbsolute(path)) "/" else base;
        var there = true; // `at` exists
        var rest: std.ArrayList([]const u8) = .empty; // the last one is next
        try names(a, &rest, path);
        var said: usize = 0; // so many of them, from the end, are what a link says
        var links: usize = 0;
        while (rest.pop()) |x| {
            const by_link = said > 0;
            said -|= 1;
            if (std.mem.eql(u8, x, ".")) continue;
            if (std.mem.eql(u8, x, "..")) {
                if (!there) return null; // a link made meanwhile would lead elsewhere
                at = std.fs.path.dirname(at) orelse "/";
                continue;
            }
            if (x.len > longest) return null;
            const next = try std.fs.path.join(a, &.{ at, x });
            if (!there) {
                at = next;
                continue;
            }
            // /proc/self is this program here and another one there, and so is /dev/stdin
            if (within(next, "/proc/self") or within(next, "/proc/thread-self") or within(next, "/dev/fd")) return next;
            for ([_][]const u8{ "/dev/stdin", "/dev/stdout", "/dev/stderr" }) |d| if (std.mem.eql(u8, next, d)) return next;
            var b: [std.fs.max_path_bytes]u8 = undefined;
            if (std.Io.Dir.cwd().readLink(p.io, next, &b)) |n| { // one by one: any of them can lead there
                links += 1;
                if (links > 40) return null;
                const to = try a.dupe(u8, b[0..n]);
                const had = rest.items.len;
                try names(a, &rest, to);
                said += rest.items.len - had;
                if (std.fs.path.isAbsolute(to)) at = "/";
                continue;
            } else |_| {}
            at = std.Io.Dir.realPathFileAbsoluteAlloc(p.io, next, a) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.FileNotFound => blk: {
                    if (by_link) return null; // a link to nothing yet
                    there = false;
                    break :blk next;
                },
                else => return null,
            };
        }
        return at;
    }

    fn names(a: Allocator, rest: *std.ArrayList([]const u8), path: []const u8) !void {
        var it = std.mem.splitBackwardsScalar(u8, path, '/');
        while (it.next()) |x| if (x.len > 0) try rest.append(a, x);
    }

    pub fn of(p: *const Places, a: Allocator, base: []const u8, path: []const u8) Allocator.Error!Place {
        if (win and std.ascii.eqlIgnoreCase(path, "nul")) return .inside;
        const r = plainName(try p.real(a, base, path) orelse return .unclear) orelse return .secret;
        if (win and on_win.shut(r)) return .secret;
        if (isSecret(r)) return .secret;
        if ((!p.ground and within(r, p.root)) or p.scratch(r)) return .inside;
        if (p.home.len > 0 and within(r, p.home)) {
            if (r.len == p.home.len) return .above;
            const top = r[p.home.len + 1 ..];
            for ([_][]const u8{ ".local/share/Steam/steamapps", ".local/bin", ".local/lib", ".cargo/bin", ".cargo/registry", ".rustup/toolchains", ".nvm/versions", ".pyenv/versions" }) |d| if (within(top, d)) return .plain; // programs, not their settings
            if (win) for (on_win.programs) |d| if (within(top, d)) return .plain;
            for (logins) |d| if (within(top, d) or within(d, top)) return .login; // (or a folder over one)
            if (win) for (on_win.logins) |d| if (within(top, d)) return .login;
            if (mac) for (mac_logins) |d| if (within(top, d) or within(d, top)) return .login;
            const own = for ([_][]const u8{ "snap", "Library", "AppData" }) |d| { // programs' own data
                if (within(top, d)) break true;
            } else top[0] == '.';
            return if (!own) .plain else if (keeps(top)) .login else .hidden;
        }
        if (within(p.home, r)) return .above;
        for ([_][]const u8{ "/dev/null", "/dev/stdin", "/dev/stdout", "/dev/stderr", "/dev/zero" }) |d| if (std.mem.eql(u8, r, d)) return .inside;
        if (within(r, "/run/media")) return .plain; // a drive of the user's
        if (within(r, "/proc") and ofKernel(r)) return .plain;
        for ([_][]const u8{ "/dev", "/proc", "/run", "/var/run", "/root", "/etc/shadow", "/etc/gshadow", "/etc/sudoers", "/etc/sudoers.d", "/etc/ssh", "/etc/NetworkManager" }) |d| if (within(r, d)) return .secret;
        if (mac) for ([_][]const u8{ "/private/etc/ssh", "/private/etc/sudoers", "/private/etc/sudoers.d", "/private/etc/master.passwd", "/private/var/db", "/private/var/root", "/private/var/run", "/private/var/folders", "/Library/Keychains" }) |d| if (within(r, d)) return .secret;
        return .plain;
    }

    /// A folder for scratch files, or something in it.
    fn scratch(p: *const Places, r: []const u8) bool {
        for (if (mac) &[_][]const u8{ "/private/tmp", "/private/var/tmp" } else &[_][]const u8{ "/tmp", "/var/tmp" }) |d| if (within(r, d)) return true;
        for (p.tmp) |d| if (within(r, d)) return true;
        if (mac and within(r, "/private/var/folders")) { // each user has one of their own: /private/var/folders/ab/xyz/T
            var it = std.mem.tokenizeScalar(u8, r["/private/var/folders".len..], '/');
            for (0..2) |_| _ = it.next() orelse return false;
            return std.mem.eql(u8, it.next() orelse "", "T");
        }
        return false;
    }

    /// Something in such a folder, which may be written over and deleted; not the folder itself.
    pub fn temp(p: *const Places, r: []const u8) bool {
        return p.scratch(r) and p.scratch(std.fs.path.dirname(r) orelse "/");
    }

    pub fn exists(p: *const Places, a: Allocator, parts: []const []const u8) Allocator.Error!bool {
        std.Io.Dir.cwd().access(p.io, try std.fs.path.join(a, parts), .{}) catch return false;
        return true;
    }

    /// Whether deleting `path` takes something that was there before this chat, or that this
    /// cannot tell. Build folders do not count: they are made again.
    pub fn old(p: *const Places, a: Allocator, path: []const u8) Allocator.Error!bool {
        const rel = if (!p.ground and within(path, p.root)) std.mem.trim(u8, path[p.root.len..], "/") else "";
        var at: usize = 0;
        while (at < rel.len) : (at += 1) {
            at = std.mem.indexOfScalarPos(u8, rel, at, '/') orelse rel.len;
            if (try listing.again(a, p.io, p.root, if (p.chat) |u| u.home else p.home, rel[0..at])) return false;
        }
        if (p.chat) |u| if (within(path, p.root) and u.had(std.mem.trim(u8, path[p.root.len..], "/"))) return p.exists(a, &.{path});
        var left: usize = 5000;
        return p.anyOld(a, path, &left);
    }

    fn anyOld(p: *const Places, a: Allocator, path: []const u8, left: *usize) Allocator.Error!bool {
        if (left.* == 0) return true;
        left.* -= 1;
        const t = born(try a.dupeSentinel(u8, path, 0)) orelse return true;
        if (t == 0) return false; // nothing there
        if (t < p.since - 20 * std.time.ns_per_ms) return true;
        var d = std.Io.Dir.cwd().openDir(p.io, path, .{ .iterate = true, .follow_symlinks = false }) catch return false;
        defer d.close(p.io);
        var it = d.iterate();
        while (it.next(p.io) catch return true) |e| if (try p.anyOld(a, try std.fs.path.join(a, &.{ path, e.name }), left)) return true;
        return false;
    }
};

/// When a file was made (0: there is none; null: unknown).
fn born(path: [:0]const u8) ?i96 {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return null;
    var st: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, path, linux.AT.SYMLINK_NOFOLLOW, .{ .BTIME = true }, &st);
    return switch (linux.errno(rc)) {
        .SUCCESS => bornIn(&st),
        .NOENT, .NOTDIR => 0,
        else => null,
    };
}

/// A disk image can have 1970 for all that came with it. That is no time, and must not read as "there is none".
fn bornIn(st: *const linux.Statx) ?i96 {
    return if (st.mask.BTIME and st.btime.sec > 0) @as(i96, st.btime.sec) * std.time.ns_per_s + st.btime.nsec else null;
}

test "places: a file from a disk image that has no real times is old, not absent" {
    var st: linux.Statx = std.mem.zeroes(linux.Statx);
    try std.testing.expectEqual(null, bornIn(&st));
    st.mask.BTIME = true;
    try std.testing.expectEqual(null, bornIn(&st));
    st.btime.sec = 5;
    st.btime.nsec = 7;
    try std.testing.expectEqual(5 * std.time.ns_per_s + 7, bornIn(&st));
}

/// macOS has more names for each file: /System/Volumes/Data/Users is /Users, and /.vol goes by
/// numbers. Null: it says nothing of where it leads.
fn plainName(p: []const u8) ?[]const u8 {
    if (!mac) return p;
    for ([_][]const u8{ "/.vol", "/.nofollow", "/.resolve", "/.file" }) |d| if (within(p, d)) return null;
    const data = "/System/Volumes/Data";
    return if (within(p, data) and p.len > data.len) p[data.len..] else p;
}

test "places: macOS' other names for a file" {
    if (!mac) return error.SkipZigTest;
    try std.testing.expectEqualStrings("/Users/u/.zsh_history", plainName("/System/Volumes/Data/Users/u/.zsh_history").?);
    try std.testing.expectEqualStrings("/Users/u", plainName("/Users/u").?);
    try std.testing.expect(plainName("/.vol/16777220/2") == null);
}

/// What the kernel says of itself in /proc, and of a program what `ps` says of it too: no environment, no
/// memory, no open files.
fn ofKernel(r: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, r["/proc".len..], '/');
    const top = it.next() orelse return false;
    for ([_][]const u8{ "meminfo", "cpuinfo", "loadavg", "uptime", "version", "stat", "vmstat", "swaps", "modules", "locks", "filesystems", "partitions", "diskstats", "interrupts", "mounts", "zoneinfo", "buddyinfo", "sys", "driver", "pressure", "cmdline" }) |n| if (std.mem.eql(u8, top, n)) return true;
    if (std.mem.indexOfNone(u8, top, "0123456789") != null) return false;
    var x = it.next() orelse return false;
    if (std.mem.eql(u8, x, "task")) { // the same of one of its threads
        if (std.mem.indexOfNone(u8, it.next() orelse return true, "0123456789") != null) return false;
        x = it.next() orelse return true;
    }
    if (it.next() != null) return false;
    for ([_][]const u8{ "cmdline", "stack", "syscall", "status", "stat", "statm", "comm", "cgroup", "limits", "io", "oom_score", "wchan", "sched" }) |n| if (std.mem.eql(u8, x, n)) return true;
    return false;
}

/// Whether it is in the folder of a program that keeps logins, passwords or messages, wherever that
/// lies: ~/snap/firefox, ~/.var/app/com.slack.Slack, ~/.local/share/evolution.
fn keeps(top: []const u8) bool {
    for ([_][]const u8{
        "firefox", "mozilla",  "librewolf", "chrome",    "chromium",  "brave",   "vivaldi", "opera",   "edge",   "safari",  "thunderbird", "evolution", "geary", "mail",   "discord", "vesktop", "slack",
        "signal",  "telegram", "whatsapp",  "bitwarden", "1password", "keepass", "keyring", "kwallet", "wallet", "cookies", "password",    "passwords", "oauth", "gcloud", "rclone",  "ngrok",   "anthropic",
        "openai",  "element",  "teams",     "zoom",      "claude",    "ollama",
    }) |n| {
        var it = std.mem.tokenizeAny(u8, top, "/.-_ ");
        while (it.next()) |x| if (std.ascii.eqlIgnoreCase(x, n) or (n.len > 6 and std.ascii.startsWithIgnoreCase(x, n))) return true;
    }
    return false;
}

pub fn within(p: []const u8, dir: []const u8) bool {
    if (win) return on_win.within(p, dir);
    const d = if (dir.len > 1) std.mem.trimEnd(u8, dir, "/") else dir;
    return std.mem.startsWith(u8, p, d) and (p.len == d.len or p[d.len] == '/' or std.mem.eql(u8, d, "/"));
}

/// A folder of Windows itself. (Those of the others are known by their names, near.zig.)
pub fn ofSystem(p: []const u8) bool {
    return win and on_win.ofSystem(p);
}

/// Folders in HOME whose files hold keys or tokens, even when the names say nothing:
/// browsers, keyrings, the CLIs of GitHub and the clouds, messaging apps' own data.
/// The rest of `logins` (chats, histories, an agent's notes) reads free in auto mode.
const hard_logins = [_][]const u8{
    ".config/gh",            ".config/hub",               ".config/glab-cli",         ".config/gcloud",              ".config/rclone",               ".config/op",                ".config/sops",            ".config/github-copilot",
    ".config/google-chrome", ".config/chromium",          ".config/BraveSoftware",    ".config/vivaldi",             ".config/microsoft-edge",       ".config/discord",           ".config/Signal",          ".config/Slack",
    ".config/Element",       ".config/Bitwarden",         ".config/1Password",        ".config/configstore",         ".config/fish/fish_variables",  ".mozilla",                  ".zen",                    ".thunderbird",
    ".docker",               ".terraform.d",              ".local/share/keyrings",    ".local/share/kwalletd",       ".local/share/TelegramDesktop", ".local/share/Steam/config", ".cargo/credentials.toml", ".gem/credentials",
    // files with keys in them whatever they are called; a folder over one counts as well
    ".zinc/providers.json",  ".q4z/providers.json",       ".zinc/provider-keys.json", ".q4z/provider-keys.json",     ".zinc/remote-auth.json",       ".q4z/remote-auth.json",     ".zinc/mcp.json",          ".q4z/mcp.json",
    ".claude.json",          ".claude/.credentials.json", ".claude/settings.json",    ".claude/settings.local.json",
};

/// Whether `path` holds a real key, token or login: a known secret name (`isSecret`), an
/// `auth.json`, or in a folder of `hard_logins` or a browser or keyring profile, wherever
/// it lies under HOME (snap, flatpak). A folder over such a folder counts too: reading all
/// of it reads that too. Only auto mode asks by this alone; other modes keep `of`.
pub fn hardSecret(home: []const u8, path: []const u8) bool {
    if (isSecret(path)) return true;
    const base = std.fs.path.basename(path);
    if (std.ascii.eqlIgnoreCase(base, "auth.json") or std.ascii.eqlIgnoreCase(base, ".auth.json")) return true;
    // "anthropic-key", "zone-token": a bare name that says what it holds
    if (std.mem.indexOfScalar(u8, std.mem.trimStart(u8, base, "."), '.') == null) {
        var said = std.mem.tokenizeAny(u8, base, "-_ ");
        while (said.next()) |w| for ([_][]const u8{ "key", "token", "secret", "apikey" }) |n| if (std.ascii.eqlIgnoreCase(w, n)) return true;
    }
    if (home.len == 0 or !within(path, home) or path.len < home.len) return false;
    if (path.len == home.len) return true; // all of it, logins too
    const rel = path[home.len + 1 ..];
    for (hard_logins) |d| if (within(rel, d) or within(d, rel)) return true;
    if (mac) for (mac_logins) |d| if (within(rel, d) or within(d, rel)) return true;
    var segs = std.mem.tokenizeScalar(u8, rel, '/');
    while (segs.next()) |seg| {
        var words = std.mem.tokenizeAny(u8, seg, ".-_ ");
        while (words.next()) |w| for ([_][]const u8{ "firefox", "mozilla", "librewolf", "chrome", "chromium", "brave", "vivaldi", "opera", "safari", "keyrings", "keyring", "kwalletd", "kwallet" }) |n| {
            if (std.ascii.eqlIgnoreCase(w, n)) return true;
        };
        if (std.ascii.eqlIgnoreCase(seg, "google-chrome") or std.ascii.eqlIgnoreCase(seg, "microsoft-edge")) return true;
    }
    return false;
}

/// What a yes was given for: one kind of action in one folder, for the rest of the chat.
pub const Granted = struct {
    pub const Kind = enum { read, write, delete };
    pub const One = struct { dir: []const u8, kind: Kind, web: bool };
    items: std.ArrayList(One) = .empty, // owned

    pub fn deinit(g: *Granted, a: Allocator) void {
        for (g.items.items) |x| a.free(x.dir);
        g.items.deinit(a);
        g.* = .{};
    }

    /// A yes from before other people's text came into the chat does not hold for what it may want.
    pub fn covers(g: *const Granted, kind: Kind, dir: []const u8, web: bool) bool {
        for (g.items.items) |x| if (x.kind == kind and std.mem.eql(u8, x.dir, dir) and (x.web or !web)) return true;
        return false;
    }

    pub fn allow(g: *Granted, a: Allocator, kind: Kind, dir: []const u8, web: bool) !void {
        if (g.covers(kind, dir, web)) return;
        try g.items.append(a, .{ .dir = try a.dupe(u8, dir), .kind = kind, .web = web });
    }
};

/// Names that hold a login wherever they are.
pub fn isSecret(path: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, path, if (win) "/\\" else "/");
    var name: []const u8 = "";
    while (it.next()) |x| {
        name = x;
        for ([_][]const u8{ ".ssh", ".aws", ".gnupg", ".kube", ".azure", ".password-store", ".netrc", "_netrc", ".git-credentials", ".npmrc", ".pypirc", ".pgpass", ".vault-token", "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519", "provider-keys.json", "remote-auth.json" }) |s| if (std.ascii.eqlIgnoreCase(x, s)) return true;
    }
    if (std.mem.endsWith(u8, path, "/.git/config") or (win and std.mem.endsWith(u8, path, "\\.git\\config"))) return true; // a token can be in an address
    if (std.ascii.startsWithIgnoreCase(name, ".env") and (name.len == 4 or name[4] == '.')) {
        for ([_][]const u8{ ".example", ".sample", ".template", ".dist" }) |s| if (std.ascii.endsWithIgnoreCase(name, s)) return false;
        return true;
    }
    for ([_][]const u8{ ".pem", ".key", ".p12", ".pfx", ".kdbx", ".jks", ".keystore", ".ovpn" }) |s| if (std.ascii.endsWithIgnoreCase(name, s)) return true;
    // api_token, secrets.json: by the words in the name, but not a source file about them
    const bare = std.mem.trimStart(u8, name, ".");
    const dot = std.mem.indexOfScalar(u8, bare, '.') orelse bare.len;
    if (dot < bare.len) for ([_][]const u8{ ".txt", ".json", ".yml", ".yaml", ".toml", ".ini", ".cfg", ".conf", ".env", ".gpg", ".enc", ".bak" }) |s| {
        if (std.ascii.eqlIgnoreCase(bare[dot..], s)) break;
    } else return false;
    var words = std.mem.tokenizeAny(u8, bare[0..dot], "-_ ");
    while (words.next()) |x| for ([_][]const u8{ "token", "tokens", "secret", "secrets", "credential", "credentials", "password", "passwords", "passwd", "apikey", "netrc" }) |s| if (std.ascii.eqlIgnoreCase(x, s)) return !std.mem.eql(u8, path, if (mac) "/private/etc/passwd" else "/etc/passwd") and !std.mem.eql(u8, path, "/etc/passwd");
    return false;
}

test "places: a real key is hard, a chat and a history are not" {
    for ([_][]const u8{
        "/h/auth.json",                      "/h/.ssh/id_ed25519",                "/h/.gnupg/private-keys-v1.d/k", "/h/.claude/.credentials.json", "/h/.zinc/provider-keys.json",            "/h/.zinc/remote-auth.json",
        "/h/.config/gh/hosts.yml",           "/h/.config/gcloud/credentials.db",  "/h/.aws/credentials",           "/h/.docker/config.json",       "/h/.local/share/keyrings/login.keyring", "/h/.config/google-chrome/Default/Cookies",
        "/h/.mozilla/firefox/x/logins.json", "/h/snap/firefox/common/.mozilla/x", "/h/.config",                    "/h/.env",                      "/h/notes/.env.local",                    "/h/.zinc/providers.json",
        "/h/.q4z/providers.json",            "/h/.q4z",                           "/h/.claude.json",               "/h/.claude/settings.json",     "/h/notes/zone-token",                    "/h/.config/x/anthropic-key",
        "/h",
    }) |p| {
        errdefer std.debug.print("{s}\n", .{p});
        try std.testing.expect(hardSecret("/h", p));
    }
    for ([_][]const u8{
        "/h/.claude/projects/P/x.jsonl", "/h/.claude/projects/P/memory/MEMORY.md", "/h/.zinc/conversations/a.jsonl", "/h/.zsh_history",
        "/h/.config/nvim/init.lua",      "/h/notes/a.txt",                         "/h/.claude/CLAUDE.md",
    }) |p| {
        errdefer std.debug.print("{s}\n", .{p});
        try std.testing.expect(!hardSecret("/h", p));
    }
}

test {
    _ = on_win;
}

test "places: by name and by where links lead" {
    for ([_][]const u8{ "/h/.ssh/config", "/p/.env", "/p/.env.local", "/p/x.pem", "/p/api_token.txt", "/p/secrets.yml", "/x/.NPMRC", "/x/credentials", "/b/home/.aws/config", "/h/.zinc/provider-keys.json", "/h/.zinc/remote-auth.json" }) |s| try std.testing.expect(isSecret(s));
    for ([_][]const u8{ "/p/src/tokenizer.zig", "/p/token.zig", "/p/.env.example", "/p/.envrc", "/etc/passwd", "/p/tokenizer.json", "/p/keys.md" }) |s| try std.testing.expect(!isSecret(s));
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const u8{ "h/p/src", "h/.ssh", "h/data/other", "h/data/deep/er" }) |d| try t.dir.createDirPath(io, d);
    for ([_][2][]const u8{ .{ "../.ssh", "h/p/keys" }, .{ "../data/deep/er", "h/p/far" }, .{ "../.ssh/new", "h/p/soon" } }) |l| try t.dir.symLink(io, l[0], l[1], .{});
    const h = try std.fs.path.join(a, &.{ try t.dir.realPathFileAlloc(io, ".", a), "h" });
    const root = try std.fs.path.join(a, &.{ h, "p" });
    const p: Places = .{ .io = io, .root = root, .home = h };
    const T = struct { []const u8, Place };
    for ([_]T{ .{ "src/x", .inside }, .{ "keys/id", .secret }, .{ "far/x", .plain }, .{ "far/../x", .plain }, .{ "soon", .unclear }, .{ "new/../x", .unclear }, .{ "../data/other", .plain }, .{ "..", .above }, .{ "/", .above }, .{ "../.zinc/x", .hidden }, .{ "/dev/null", .inside }, .{ "/proc/self/environ", .secret }, .{ "/usr/share/x", .plain }, .{ "/tmp/x", .inside }, .{ "/proc/self/cwd/src/x", .secret }, .{ "/dev/stdin", .inside }, .{ "far/new", .plain } }) |x|
        std.testing.expectEqual(x[1], try p.of(a, root, x[0])) catch |e| {
            std.debug.print("{s}\n", .{x[0]});
            return e;
        };
}
