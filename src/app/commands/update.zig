//! `zn update`: a safe auto-update. Once a day, from an interactive chat start only, a
//! background child asks GitHub for the latest release; a newer signed binary is staged
//! under `<data>/update` and swapped in at the next chat start (old kept as `zn.bak`).
//! Fail closed: no compiled-in release key, no ssh-keygen, a bad signature or checksum,
//! or a staged binary that does not report a newer version all stage nothing.
//! The keys here mirror `RELEASE_KEYS` in install.sh/install.ps1. Transport is https
//! (file URLs only where a caller explicitly allows them, for tests); the signature,
//! not the transport, is what is trusted.
const std = @import("std");
const builtin = @import("builtin");
const config = @import("../../config.zig");
const build_info = @import("build_info");
const priv = @import("../../operating_systems/private.zig");
const sums = @import("download/pull_sums.zig");
const preflight = @import("../setup/preflight.zig");
const libc = @import("../../operating_systems/pc.zig").c;

const win = builtin.os.tag == .windows;
const exe_suffix = if (win) ".exe" else "";
pub const check_verb = "__update-check";

/// SSH public keys that may sign a release, one per line as in install.sh (`ssh-...`):
/// the public half of Zinc's release key, the same key zn's packages trust (sign.zig).
pub const release_keys: []const []const u8 = &.{
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPv222oR5J5ads9Jm1FsE6kJ9dbKcpm0P1h0SoXlU26/",
};

pub const default_api_url = "https://api.github.com/repos/bybrooklyn/Zinc/releases/latest";

pub const day_s: i64 = 24 * 60 * 60;
const small_limit = 1 << 20;
const binary_limit: u64 = 256 << 20;

pub const Opts = struct {
    data_dir: []const u8,
    exe: []const u8 = "",
    current: []const u8 = build_info.version,
    api_url: []const u8 = default_api_url,
    download_base: ?[]const u8 = null,
    keys: []const []const u8 = release_keys,
    ssh_keygen: []const u8 = "ssh-keygen",
    /// file:// downloads (tests only; the production paths never set this).
    allow_file: bool = false,
    /// Refuse a version the user rolled back from (automatic checks; `zn update` may retry).
    respect_rollback: bool = true,
    asset: ?[]const u8 = null,
};

pub const Outcome = enum {
    staged,
    up_to_date,
    not_newer,
    rolled_back,
    no_key,
    no_ssh_keygen,
    bad_signature,
    bad_checksum,
    download_failed,
    bad_release,
    no_asset,
    unsupported,
    unusable,
    version_mismatch,
};

pub const Info = struct {
    outcome: Outcome,
    latest: []const u8 = "", // without the "v"
    reported: []const u8 = "", // what a staged binary's --version said
};

// --- versions ---

const Ver = struct { a: u64 = 0, b: u64 = 0, c: u64 = 0, pre: []const u8 = "" };

fn parseVer(raw: []const u8) ?Ver {
    var s = raw;
    if (std.mem.startsWith(u8, s, "v")) s = s[1..];
    if (std.mem.indexOfScalar(u8, s, '+')) |i| s = s[0..i];
    var v: Ver = .{};
    if (std.mem.indexOfScalar(u8, s, '-')) |i| {
        v.pre = s[i + 1 ..];
        s = s[0..i];
        if (v.pre.len == 0) return null;
    }
    if (s.len == 0) return null;
    var parts = std.mem.splitScalar(u8, s, '.');
    const slots = [_]*u64{ &v.a, &v.b, &v.c };
    var n: usize = 0;
    while (parts.next()) |p| {
        if (n >= slots.len or p.len == 0) return null;
        for (p) |ch| if (!std.ascii.isDigit(ch)) return null;
        slots[n].* = std.fmt.parseInt(u64, p, 10) catch return null;
        n += 1;
    }
    return if (n == 0) null else v;
}

fn cmpPart(a: []const u8, b: []const u8) i64 {
    const an = std.fmt.parseInt(u64, a, 10) catch null;
    const bn = std.fmt.parseInt(u64, b, 10) catch null;
    const o = if (an != null and bn != null) std.math.order(an.?, bn.?) else std.mem.order(u8, a, b);
    return switch (o) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}

fn cmpPre(a: []const u8, b: []const u8) i64 {
    var ai = std.mem.splitScalar(u8, a, '.');
    var bi = std.mem.splitScalar(u8, b, '.');
    while (true) {
        const x = ai.next();
        const y = bi.next();
        if (x == null and y == null) return 0;
        if (x == null) return -1;
        if (y == null) return 1;
        const c = cmpPart(x.?, y.?);
        if (c != 0) return c;
    }
}

/// Order like semver: numeric core, then a release outranks its prereleases.
fn cmpVer(a: Ver, b: Ver) i64 {
    const core = std.math.order(a.a, b.a);
    if (core != .eq) return if (core == .lt) -1 else 1;
    const mid = std.math.order(a.b, b.b);
    if (mid != .eq) return if (mid == .lt) -1 else 1;
    const low = std.math.order(a.c, b.c);
    if (low != .eq) return if (low == .lt) -1 else 1;
    if (a.pre.len == 0 and b.pre.len == 0) return 0;
    if (a.pre.len == 0) return 1;
    if (b.pre.len == 0) return -1;
    return cmpPre(a.pre, b.pre);
}

pub fn newerThan(candidate: []const u8, current: []const u8) bool {
    const x = parseVer(candidate) orelse return false;
    const y = parseVer(current) orelse return false;
    return cmpVer(x, y) == 1;
}

/// "zn 1.4.0 (abc123)" -> "1.4.0" (release-verify.sh takes the same second word).
pub fn versionFromOutput(out: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, out, '\n');
    const first = std.mem.trim(u8, lines.next() orelse return null, " \r");
    var it = std.mem.tokenizeAny(u8, first, " \t");
    _ = it.next() orelse return null;
    const w = it.next() orelse return null;
    return if (parseVer(w) != null) w else null;
}

fn runVersion(io: std.Io, a: std.mem.Allocator, exe: []const u8) ?[]const u8 {
    const r = std.process.run(a, io, .{
        .argv = &.{ exe, "--version" },
        .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch return null;
    defer a.free(r.stdout);
    defer a.free(r.stderr);
    if (!r.term.success()) return null;
    const w = versionFromOutput(r.stdout) orelse return null;
    return a.dupe(u8, w) catch null;
}

// --- which release asset this machine takes (install.sh's choice, else -any) ---

pub fn assetFor(tag: std.Target.Os.Tag, arch: std.Target.Cpu.Arch, v4: bool, v3: bool) ?[]const u8 {
    if (arch == .aarch64) {
        if (tag == .linux) return "zn-aarch64-linux";
        if (tag.isDarwin()) return "zn-aarch64-macos";
        return null;
    }
    if (arch != .x86_64) return null;
    if (tag == .linux) {
        if (v4) return "zn-x86_64-linux-avx512";
        if (v3) return "zn-x86_64-linux-v3";
        return "zn-x86_64-linux-any";
    } else if (tag == .windows) {
        if (v4) return "zn-x86_64-windows-avx512.exe";
        if (v3) return "zn-x86_64-windows-v3.exe";
        return "zn-x86_64-windows-any.exe";
    }
    return null;
}

pub const v3_flags = [_][]const u8{ "avx", "avx2", "bmi1", "bmi2", "f16c", "fma", "abm", "movbe", "xsave", "sse4_2", "popcnt" };
pub const v4_extra = [_][]const u8{ "avx512f", "avx512bw", "avx512cd", "avx512dq", "avx512vl", "avx512_vnni", "gfni", "avx512vbmi", "avx512vbmi2" };

/// Whether the `flags` line of a /proc/cpuinfo text holds every wanted flag (install.sh has_flags).
pub fn flagsAll(cpuinfo: []const u8, wanted: []const []const u8) bool {
    var lines = std.mem.splitScalar(u8, cpuinfo, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "flags")) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return false;
        for (wanted) |w| {
            var toks = std.mem.tokenizeAny(u8, line[colon + 1 ..], " \t");
            var have = false;
            while (toks.next()) |t| if (std.mem.eql(u8, t, w)) {
                have = true;
                break;
            };
            if (!have) return false;
        }
        return true;
    }
    return false;
}

/// Whether preflight's cpuid flags hold the whole v3 set (install.sh's V3_FLAGS).
pub fn winV3(f: preflight.CpuFlags) bool {
    return f.has_avx and f.has_avx2 and f.has_bmi1 and f.has_bmi2 and f.has_f16c and f.has_fma and
        f.has_abm and f.has_movbe and f.has_xsave and f.has_sse4_2 and f.has_popcnt;
}

pub fn hostAsset(io: std.Io, a: std.mem.Allocator) ?[]const u8 {
    const tag = builtin.os.tag;
    const arch = builtin.cpu.arch;
    var v4 = false;
    var v3 = false;
    if (arch == .x86_64 and tag == .linux) {
        const info = std.Io.Dir.cwd().readFileAlloc(io, "/proc/cpuinfo", a, .limited(1 << 20)) catch "";
        defer if (info.len > 0) a.free(info);
        v3 = flagsAll(info, &v3_flags);
        v4 = v3 and flagsAll(info, &v4_extra);
    } else if (arch == .x86_64 and tag == .windows) {
        // as install.ps1 asks its preflight: the AVX-512 set, else v3, else the any build
        var pf: preflight.Result = .{};
        preflight.probeHost(io, &pf);
        v4 = pf.flags.has_avx512f and pf.flags.has_avx512bw and pf.flags.has_avx512vnni and pf.flags.has_gfni and
            pf.flags.has_avx512vbmi and pf.flags.has_avx512vbmi2;
        v3 = winV3(pf.flags);
    }
    return assetFor(tag, arch, v4, v3);
}

// --- paths and state ---

pub fn updDir(a: std.mem.Allocator, data_dir: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{s}/update", .{data_dir});
}
pub fn stagedPath(a: std.mem.Allocator, data_dir: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{s}/update/zn.new{s}", .{ data_dir, exe_suffix });
}
/// The signed sums kept beside the staged binary, so the swap re-verifies it (below).
pub fn stagedSumsPath(a: std.mem.Allocator, data_dir: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{s}/update/SHA256SUMS", .{data_dir});
}
fn stagedSigPath(a: std.mem.Allocator, data_dir: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{s}/update/SHA256SUMS.sig", .{data_dir});
}
fn lastCheckPath(a: std.mem.Allocator, data_dir: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{s}/update/last-check", .{data_dir});
}
pub fn rolledBackPath(a: std.mem.Allocator, data_dir: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{s}/update/rolled-back", .{data_dir});
}
fn nowS(io: std.Io) i64 {
    return @intCast(@divFloor(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
}
pub fn readState(io: std.Io, a: std.mem.Allocator, path: []const u8) []const u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(128)) catch "";
}
fn writeState(io: std.Io, path: []const u8, data: []const u8) void {
    const d = std.fs.path.dirname(path) orelse return;
    priv.dirPath(io, d) catch return;
    priv.replace(io, path, data) catch {};
}
fn markChecked(io: std.Io, a: std.mem.Allocator, data_dir: []const u8) void {
    const p = lastCheckPath(a, data_dir) catch return;
    var buf: [32]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d}\n", .{nowS(io)}) catch return;
    writeState(io, p, text);
}
fn lastCheck(io: std.Io, a: std.mem.Allocator, data_dir: []const u8) ?i64 {
    const p = lastCheckPath(a, data_dir) catch return null;
    const raw = readState(io, a, p);
    return std.fmt.parseInt(i64, std.mem.trim(u8, raw, " \n"), 10) catch null;
}
fn rolledBack(io: std.Io, a: std.mem.Allocator, data_dir: []const u8) ?[]const u8 {
    const p = rolledBackPath(a, data_dir) catch return null;
    const raw = std.mem.trim(u8, readState(io, a, p), " \n");
    return if (parseVer(raw) != null) raw else null;
}

/// Due when never checked, or a day has passed (a clock that went backwards is due).
pub fn due(last: ?i64, now: i64) bool {
    const l = last orelse return true;
    return now < l or now - l >= day_s;
}

/// The bin dir install.sh/install.ps1 put zn in (ZINC_BIN_DIR, else the defaults).
fn installBinDir(io: std.Io, a: std.mem.Allocator, home: []const u8) ![]const u8 {
    if (libc.getenv("ZINC_BIN_DIR")) |v| {
        const s = std.mem.span(v);
        if (s.len > 0) return std.mem.trimEnd(u8, s, "/");
    }
    if (win) return std.fmt.allocPrint(a, "{s}/{s}/bin", .{ home, config.dataDirName(io, home) });
    return std.fmt.allocPrint(a, "{s}/.local/bin", .{home});
}

/// True only when `exe` (canonicalised) is the zn/zinc in the installer's bin dir:
/// never a zig-out or other development build.
pub fn installedExe(io: std.Io, a: std.mem.Allocator, home: []const u8, exe: []const u8) bool {
    if (exe.len == 0) return false;
    var segs = std.mem.splitScalar(u8, exe, '/');
    while (segs.next()) |s| if (std.mem.eql(u8, s, "zig-out")) return false;
    const canon = std.Io.Dir.cwd().realPathFileAlloc(io, exe, a) catch return false;
    const dir = std.fs.path.dirname(canon) orelse return false;
    const base = std.fs.path.basename(canon);
    const want_base = std.mem.eql(u8, base, "zn") or std.mem.eql(u8, base, "zinc") or
        std.mem.eql(u8, base, "zn.exe") or std.mem.eql(u8, base, "zinc.exe");
    if (!want_base) return false;
    const bin = installBinDir(io, a, home) catch return false;
    return std.mem.eql(u8, dir, bin);
}

fn defaultOpts(io: std.Io, a: std.mem.Allocator, home: []const u8) !Opts {
    var eb: [std.fs.max_path_bytes]u8 = undefined;
    const exe = if (@import("../../operating_systems/os.zig").selfExe(&eb)) |e| try a.dupe(u8, e) else "";
    const data_dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ home, config.dataDirName(io, home) });
    return .{ .data_dir = data_dir, .exe = exe };
}

fn settingsOn(io: std.Io, a: std.mem.Allocator, home: []const u8) bool {
    return @import("../../server/api/settings/settings_api.zig").load(a, io, home).chat.update;
}

// --- downloads ---

pub fn urlAllowed(url: []const u8, allow_file: bool) bool {
    if (std.mem.startsWith(u8, url, "https://")) return true;
    return allow_file and std.mem.startsWith(u8, url, "file://");
}

fn spawnWait(io: std.Io, argv: []const []const u8) !std.process.Child.Term {
    var proc = try std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    return proc.wait(io);
}

fn fetch(io: std.Io, a: std.mem.Allocator, url: []const u8, dest: []const u8, max: u64, allow_file: bool) !void {
    if (!urlAllowed(url, allow_file)) return error.BadUrl;
    const max_s = try std.fmt.allocPrint(a, "{d}", .{max});
    var v: std.ArrayList([]const u8) = .empty;
    try v.appendSlice(a, &.{ "curl", "-fsSL", "--connect-timeout", "30", "--speed-limit", "1024", "--speed-time", "120", "--max-filesize", max_s, "-H", "User-Agent: zinc" });
    if (std.mem.startsWith(u8, url, "https://")) try v.appendSlice(a, &.{ "--proto", "=https", "--proto-redir", "=https" });
    try v.appendSlice(a, &.{ "-o", dest, url });
    const t = spawnWait(io, v.items) catch return error.DownloadFailed;
    if (t != .exited or t.exited != 0) {
        std.Io.Dir.cwd().deleteFile(io, dest) catch {};
        return error.DownloadFailed;
    }
    const st = std.Io.Dir.cwd().statFile(io, dest, .{}) catch return error.DownloadFailed;
    if (st.kind != .file or st.size > max) {
        std.Io.Dir.cwd().deleteFile(io, dest) catch {};
        return error.DownloadFailed;
    }
}

fn joinUrl(a: std.mem.Allocator, base: []const u8, name: []const u8) ![]u8 {
    if (std.mem.endsWith(u8, base, "/")) return std.fmt.allocPrint(a, "{s}{s}", .{ base, name });
    return std.fmt.allocPrint(a, "{s}/{s}", .{ base, name });
}

fn validTag(tag: []const u8) bool {
    if (!std.mem.startsWith(u8, tag, "v") or parseVer(tag) == null) return false;
    for (tag) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "._-", c) == null) return false;
    return true;
}

/// The SHA256SUMS line for `name` ("<64 hex>␣␣<name>\n"); a differing duplicate refuses.
pub fn sumFor(text: []const u8, name: []const u8) ?[64]u8 {
    var found: ?[64]u8 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len != 66 + name.len) continue;
        if (!std.mem.eql(u8, line[64..66], "  ") or !std.mem.eql(u8, line[66..], name)) continue;
        for (line[0..64]) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return null;
        const sum = line[0..64].*;
        if (found) |f| {
            if (!std.mem.eql(u8, &f, &sum)) return null;
        } else found = sum;
    }
    return found;
}

fn hasKeys(keys: []const []const u8) bool {
    for (keys) |k| if (std.mem.startsWith(u8, std.mem.trim(u8, k, " \t\r\n"), "ssh-")) return true;
    return false;
}

const SigVerdict = enum { ok, bad, no_keygen };

/// install.sh's signed_ok, with a keys file made from the compiled-in keys.
fn verifySignature(io: std.Io, a: std.mem.Allocator, o: *const Opts, sums_path: []const u8, sig_path: []const u8, upd: []const u8) !SigVerdict {
    var keys: std.ArrayList(u8) = .empty;
    for (o.keys) |k| {
        const line = std.mem.trim(u8, k, " \t\r\n");
        if (!std.mem.startsWith(u8, line, "ssh-")) continue;
        try keys.print(a, "zinc namespaces=\"zinc-release\" {s}\n", .{line});
    }
    if (keys.items.len == 0) return .bad;
    const keys_path = try std.fmt.allocPrint(a, "{s}/allowed_keys", .{upd});
    try priv.replace(io, keys_path, keys.items);
    const f = std.Io.Dir.cwd().openFile(io, sums_path, .{}) catch return .bad;
    defer f.close(io);
    var proc = std.process.spawn(io, .{
        .argv = &.{ o.ssh_keygen, "-Y", "verify", "-f", keys_path, "-I", "zinc", "-n", "zinc-release", "-s", sig_path },
        .stdin = .{ .file = f },
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch |e| return if (e == error.FileNotFound) .no_keygen else return e;
    const t = try proc.wait(io);
    return if (t == .exited and t.exited == 0) .ok else .bad;
}

fn cleanupIncoming(io: std.Io, a: std.mem.Allocator, upd: []const u8, asset: []const u8) void {
    for ([_][]const u8{ "latest.json", "SHA256SUMS", "SHA256SUMS.sig", "allowed_keys" }) |n| {
        const p = std.fmt.allocPrint(a, "{s}/incoming/{s}", .{ upd, n }) catch continue;
        std.Io.Dir.cwd().deleteFile(io, p) catch {};
    }
    const p = std.fmt.allocPrint(a, "{s}/incoming/{s}", .{ upd, asset }) catch return;
    std.Io.Dir.cwd().deleteFile(io, p) catch {};
}

/// Ask for the latest release and, when it is newer, stage its signed binary.
/// Expected failures come back as an Outcome; only allocation/IO surprises propagate.
pub fn checkInstall(io: std.Io, a: std.mem.Allocator, o: *const Opts) !Info {
    const asset = o.asset orelse hostAsset(io, a) orelse return .{ .outcome = .unsupported };
    if (!hasKeys(o.keys)) return .{ .outcome = .no_key };

    const upd = try updDir(a, o.data_dir);
    const inc = try std.fmt.allocPrint(a, "{s}/incoming", .{upd});
    try priv.dirPath(io, inc);

    const done = struct {
        fn f(io_: std.Io, a_: std.mem.Allocator, upd_: []const u8, asset_: []const u8, info: Info) Info {
            cleanupIncoming(io_, a_, upd_, asset_);
            return info;
        }
    }.f;

    const latest_path = try std.fmt.allocPrint(a, "{s}/latest.json", .{inc});
    fetch(io, a, o.api_url, latest_path, small_limit, o.allow_file) catch
        return done(io, a, upd, asset, .{ .outcome = .download_failed });
    const raw = std.Io.Dir.cwd().readFileAlloc(io, latest_path, a, .limited(small_limit)) catch
        return done(io, a, upd, asset, .{ .outcome = .bad_release });
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{}) catch
        return done(io, a, upd, asset, .{ .outcome = .bad_release });
    if (root != .object) return done(io, a, upd, asset, .{ .outcome = .bad_release });
    const tag_v = root.object.get("tag_name") orelse return done(io, a, upd, asset, .{ .outcome = .bad_release });
    if (tag_v != .string or !validTag(tag_v.string))
        return done(io, a, upd, asset, .{ .outcome = .bad_release });
    const tag = tag_v.string;
    const latest = tag[1..];
    for ([_][]const u8{ "draft", "prerelease" }) |k| {
        if (root.object.get(k)) |x| if (x == .bool and x.bool)
            return done(io, a, upd, asset, .{ .outcome = .bad_release, .latest = latest });
    }
    const assets_v = root.object.get("assets") orelse return done(io, a, upd, asset, .{ .outcome = .bad_release, .latest = latest });
    if (assets_v != .array) return done(io, a, upd, asset, .{ .outcome = .bad_release, .latest = latest });
    var have_asset = false;
    for (assets_v.array.items) |x| {
        if (x != .object) continue;
        if (x.object.get("name")) |n| if (n == .string and std.mem.eql(u8, n.string, asset)) {
            have_asset = true;
        };
    }
    if (!have_asset) return done(io, a, upd, asset, .{ .outcome = .no_asset, .latest = latest });

    const cur = parseVer(o.current) orelse return done(io, a, upd, asset, .{ .outcome = .bad_release, .latest = latest });
    const lat = parseVer(latest).?;
    const ord = cmpVer(lat, cur);
    if (ord == 0) return done(io, a, upd, asset, .{ .outcome = .up_to_date, .latest = latest });
    if (ord == -1) return done(io, a, upd, asset, .{ .outcome = .not_newer, .latest = latest });
    if (o.respect_rollback) if (rolledBack(io, a, o.data_dir)) |rb| {
        if (parseVer(rb)) |r| if (cmpVer(lat, r) != 1)
            return done(io, a, upd, asset, .{ .outcome = .rolled_back, .latest = latest });
    };

    const base = if (o.download_base) |b| b else try std.fmt.allocPrint(a, "https://github.com/bybrooklyn/Zinc/releases/download/{s}/", .{tag});
    const bin_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ inc, asset });
    const sums_path = try std.fmt.allocPrint(a, "{s}/SHA256SUMS", .{inc});
    const sig_path = try std.fmt.allocPrint(a, "{s}/SHA256SUMS.sig", .{inc});
    const urls = [_]struct { name: []const u8, dest: []const u8, max: u64 }{
        .{ .name = asset, .dest = bin_path, .max = binary_limit },
        .{ .name = "SHA256SUMS", .dest = sums_path, .max = small_limit },
        .{ .name = "SHA256SUMS.sig", .dest = sig_path, .max = small_limit },
    };
    for (urls) |u| {
        const url = try joinUrl(a, base, u.name);
        fetch(io, a, url, u.dest, u.max, o.allow_file) catch
            return done(io, a, upd, asset, .{ .outcome = .download_failed, .latest = latest });
    }

    switch (try verifySignature(io, a, o, sums_path, sig_path, inc)) {
        .ok => {},
        .no_keygen => return done(io, a, upd, asset, .{ .outcome = .no_ssh_keygen, .latest = latest }),
        .bad => return done(io, a, upd, asset, .{ .outcome = .bad_signature, .latest = latest }),
    }

    const sums_text = std.Io.Dir.cwd().readFileAlloc(io, sums_path, a, .limited(small_limit)) catch
        return done(io, a, upd, asset, .{ .outcome = .bad_checksum, .latest = latest });
    const want = sumFor(sums_text, asset) orelse
        return done(io, a, upd, asset, .{ .outcome = .bad_checksum, .latest = latest });
    const got = sums.ofFile(io, a, bin_path) catch
        return done(io, a, upd, asset, .{ .outcome = .bad_checksum, .latest = latest });
    if (!std.mem.eql(u8, &got, &want))
        return done(io, a, upd, asset, .{ .outcome = .bad_checksum, .latest = latest });

    if (!win) std.Io.Dir.cwd().setFilePermissions(io, bin_path, .fromMode(0o755), .{}) catch {};
    const reported = runVersion(io, a, bin_path) orelse
        return done(io, a, upd, asset, .{ .outcome = .unusable, .latest = latest });
    const rep = parseVer(reported) orelse
        return done(io, a, upd, asset, .{ .outcome = .unusable, .latest = latest });
    if (cmpVer(rep, cur) != 1)
        return done(io, a, upd, asset, .{ .outcome = .not_newer, .latest = latest, .reported = reported });
    if (cmpVer(rep, lat) != 0)
        return done(io, a, upd, asset, .{ .outcome = .version_mismatch, .latest = latest, .reported = reported });

    const staged = try stagedPath(a, o.data_dir);
    std.Io.Dir.cwd().rename(bin_path, std.Io.Dir.cwd(), staged, io) catch
        return done(io, a, upd, asset, .{ .outcome = .download_failed, .latest = latest, .reported = reported });
    // kept beside the binary: the swap checks signature and checksum again before
    // it runs anything staged (swapStaged), long after this download is gone
    const keep_sums = try stagedSumsPath(a, o.data_dir);
    const keep_sig = try stagedSigPath(a, o.data_dir);
    const sig_text = std.Io.Dir.cwd().readFileAlloc(io, sig_path, a, .limited(small_limit)) catch
        return done(io, a, upd, asset, .{ .outcome = .download_failed, .latest = latest, .reported = reported });
    priv.replace(io, keep_sums, sums_text) catch
        return done(io, a, upd, asset, .{ .outcome = .download_failed, .latest = latest, .reported = reported });
    priv.replace(io, keep_sig, sig_text) catch
        return done(io, a, upd, asset, .{ .outcome = .download_failed, .latest = latest, .reported = reported });
    cleanupIncoming(io, a, upd, asset);
    return .{ .outcome = .staged, .latest = latest, .reported = reported };
}

// --- swap and rollback ---

pub const SwapOutcome = enum { swapped, nothing, stale, unusable, refused };
pub const SwapInfo = struct { outcome: SwapOutcome, version: []const u8 = "" };

fn isRegular(io: std.Io, path: []const u8, follow: bool) ?bool {
    const st = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = follow }) catch return null;
    return st.kind == .file;
}

fn copyStream(io: std.Io, a: std.mem.Allocator, from: []const u8, to: []const u8) !void {
    const src = try std.Io.Dir.cwd().openFile(io, from, .{});
    defer src.close(io);
    const dst = try std.Io.Dir.cwd().createFile(io, to, .{
        .truncate = true,
        .permissions = if (win) .default_file else .fromMode(0o755),
    });
    defer dst.close(io);
    const buf = try a.alloc(u8, 1 << 20);
    defer a.free(buf);
    var off: u64 = 0;
    while (true) {
        const n = try src.readPositionalAll(io, buf, off);
        if (n == 0) break;
        try dst.writePositionalAll(io, buf[0..n], off);
        off += n;
    }
}

/// Swap the staged binary in beside `o.exe`: copy to `.zn.new` there, check it runs,
/// rename zn to zn.bak, rename `.zn.new` to zn. The caller checks the location is the
/// installer's; this never runs during a chat (its callers are a chat's first moment
/// and the short-lived `zn update`).
pub fn swapStaged(io: std.Io, a: std.mem.Allocator, o: *const Opts) !SwapInfo {
    const cwd = std.Io.Dir.cwd();
    const staged = try stagedPath(a, o.data_dir);
    const kind = isRegular(io, staged, false) orelse return .{ .outcome = .nothing };
    if (!kind) return .{ .outcome = .refused };
    // Re-verify before anything staged is executed: what staging checked is on
    // disk beside it (signed sums), and a same-user hand that rewrites the binary
    // cannot rewrite its signature. A staged binary from before the sums were
    // kept, or with no key to check them against, is refused and deleted.
    const refuse_staged = struct {
        fn f(io_: std.Io, p: []const u8) SwapInfo {
            std.Io.Dir.cwd().deleteFile(io_, p) catch {};
            return .{ .outcome = .refused };
        }
    }.f;
    if (!hasKeys(o.keys)) return refuse_staged(io, staged);
    const asset = o.asset orelse hostAsset(io, a) orelse return refuse_staged(io, staged);
    const upd = try updDir(a, o.data_dir);
    const sums_path = try stagedSumsPath(a, o.data_dir);
    const sig_path = try stagedSigPath(a, o.data_dir);
    switch (try verifySignature(io, a, o, sums_path, sig_path, upd)) {
        .ok => {},
        .no_keygen, .bad => return refuse_staged(io, staged),
    }
    const sums_text = std.Io.Dir.cwd().readFileAlloc(io, sums_path, a, .limited(small_limit)) catch
        return refuse_staged(io, staged);
    const want = sumFor(sums_text, asset) orelse return refuse_staged(io, staged);
    const got = sums.ofFile(io, a, staged) catch return refuse_staged(io, staged);
    if (!std.mem.eql(u8, &got, &want)) return refuse_staged(io, staged);
    const reported = runVersion(io, a, staged) orelse {
        cwd.deleteFile(io, staged) catch {};
        return .{ .outcome = .unusable };
    };
    if (!newerThan(reported, o.current)) {
        cwd.deleteFile(io, staged) catch {};
        return .{ .outcome = .stale };
    }
    if (rolledBack(io, a, o.data_dir)) |rb| if (!newerThan(reported, rb)) {
        cwd.deleteFile(io, staged) catch {};
        return .{ .outcome = .stale };
    };
    if (o.exe.len == 0) return .{ .outcome = .refused };
    const bak = try std.fmt.allocPrint(a, "{s}.bak", .{o.exe});
    if (isRegular(io, bak, false)) |reg| {
        if (!reg) return .{ .outcome = .refused }; // a link or folder zn.bak: leave both alone
    }
    if (isRegular(io, o.exe, false) != true) return .{ .outcome = .refused };
    const dir = std.fs.path.dirname(o.exe) orelse return .{ .outcome = .refused };
    const newp = try std.fmt.allocPrint(a, "{s}/.zn.new", .{dir});
    copyStream(io, a, staged, newp) catch {
        cwd.deleteFile(io, newp) catch {};
        return .{ .outcome = .refused };
    };
    const check = runVersion(io, a, newp);
    if (check == null or !std.mem.eql(u8, check.?, reported)) {
        cwd.deleteFile(io, newp) catch {};
        cwd.deleteFile(io, staged) catch {};
        return .{ .outcome = .unusable };
    }
    cwd.rename(o.exe, cwd, bak, io) catch {
        cwd.deleteFile(io, newp) catch {};
        return .{ .outcome = .refused };
    };
    cwd.rename(newp, cwd, o.exe, io) catch {
        cwd.rename(bak, cwd, o.exe, io) catch {};
        cwd.deleteFile(io, newp) catch {};
        return .{ .outcome = .refused };
    };
    cwd.deleteFile(io, staged) catch {};
    cwd.deleteFile(io, sums_path) catch {};
    cwd.deleteFile(io, sig_path) catch {};
    markChecked(io, a, o.data_dir);
    return .{ .outcome = .swapped, .version = reported };
}

pub const RollbackOutcome = enum { rolled_back, no_backup, refused };
pub const RollbackInfo = struct { outcome: RollbackOutcome, version: []const u8 = "", previous: []const u8 = "" };

pub fn rollback(io: std.Io, a: std.mem.Allocator, o: *const Opts) !RollbackInfo {
    const cwd = std.Io.Dir.cwd();
    if (o.exe.len == 0) return .{ .outcome = .refused };
    const bak = try std.fmt.allocPrint(a, "{s}.bak", .{o.exe});
    const bak_reg = isRegular(io, bak, false) orelse return .{ .outcome = .no_backup };
    if (!bak_reg) return .{ .outcome = .refused };
    if (isRegular(io, o.exe, false) != true) return .{ .outcome = .refused };
    const previous = runVersion(io, a, o.exe) orelse "";
    const dir = std.fs.path.dirname(o.exe) orelse return .{ .outcome = .refused };
    const bad = try std.fmt.allocPrint(a, "{s}/.zn.bad", .{dir});
    if (isRegular(io, bad, false)) |reg| {
        if (!reg) return .{ .outcome = .refused };
        cwd.deleteFile(io, bad) catch {};
    }
    cwd.rename(o.exe, cwd, bad, io) catch return .{ .outcome = .refused };
    cwd.rename(bak, cwd, o.exe, io) catch {
        cwd.rename(bad, cwd, o.exe, io) catch {};
        return .{ .outcome = .refused };
    };
    cwd.deleteFile(io, bad) catch {};
    const staged = try stagedPath(a, o.data_dir);
    cwd.deleteFile(io, staged) catch {};
    const version = runVersion(io, a, o.exe) orelse "";
    if (previous.len > 0) {
        const p = try rolledBackPath(a, o.data_dir);
        var buf: [64]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{s}\n", .{previous}) catch "";
        if (text.len > 0) writeState(io, p, text);
    }
    return .{ .outcome = .rolled_back, .version = version, .previous = previous };
}

// --- the daily background check ---

/// At an interactive chat start: swap in anything staged, then start the check child
/// when a day has passed. Never fails the chat, never waits.
pub fn startup(io: std.Io, a: std.mem.Allocator, home: []const u8, out: *std.Io.Writer) void {
    if (builtin.is_test) return;
    const o = defaultOpts(io, a, home) catch return;
    if (!installedExe(io, a, home, o.exe)) return;
    if (config.envOn("ZINC_NO_UPDATE")) return;
    if (!settingsOn(io, a, home)) return;
    if (swapStaged(io, a, &o)) |sw| {
        if (sw.outcome == .swapped) {
            out.print("zn: updated to {s} at this start (was {s}; zn update rollback restores it)\n", .{ sw.version, o.current }) catch {};
            out.flush() catch {};
        }
    } else |_| {}
    if (!due(lastCheck(io, a, o.data_dir), nowS(io))) return;
    markChecked(io, a, o.data_dir);
    spawnCheck(io, a, &o);
}

fn spawnCheck(io: std.Io, a: std.mem.Allocator, o: *const Opts) void {
    const child_mod = @import("../../operating_systems/child.zig");
    var env = child_mod.environ(a) catch return;
    defer env.deinit();
    _ = env.swapRemove(child_mod.key); // outlive the chat, as card_ready's child does
    _ = std.process.spawn(io, .{
        .argv = &.{ o.exe, check_verb },
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return;
}

/// One check at a time (the lock file is released when the child ends).
fn alone(io: std.Io, a: std.mem.Allocator, data_dir: []const u8) ?std.Io.File {
    const upd = updDir(a, data_dir) catch return null;
    priv.dirPath(io, upd) catch return null;
    const at = std.fmt.allocPrint(a, "{s}/check.lock", .{upd}) catch return null;
    defer a.free(at);
    return std.Io.Dir.cwd().createFile(io, at, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true }) catch null;
}

/// The background child (`zn __update-check`): stage a newer release, say nothing.
pub fn child(gpa: std.mem.Allocator, io: std.Io) u8 {
    if (builtin.is_test) return 0;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const home = config.homeDir();
    const o = defaultOpts(io, a, home) catch return 0;
    if (!installedExe(io, a, home, o.exe)) return 0;
    if (config.envOn("ZINC_NO_UPDATE") or !settingsOn(io, a, home)) return 0;
    const held = alone(io, a, o.data_dir) orelse return 0;
    defer held.close(io);
    _ = checkInstall(io, a, &o) catch {};
    return 0;
}

// --- `zn update` ---

pub const usage =
    \\usage: zn update             check for a newer zn and install it now
    \\       zn update rollback    put back the zn.bak the last update kept
    \\
    \\  Checks GitHub once, downloads the signed release for this machine, verifies
    \\  the signature of SHA256SUMS and the binary's checksum, then swaps it in.
    \\  Automatic checks (once a day, at a chat start) can be turned off in /config
    \\  or with ZINC_NO_UPDATE=1. `zn update` itself still runs when /config is off;
    \\  ZINC_NO_UPDATE=1 stops it too. Nothing is changed when a check fails.
    \\
;

fn refusedCode() u8 {
    return @backingInt(config.ExitCode.refused_resource);
}

pub fn run(io: std.Io, gpa: std.mem.Allocator, home: []const u8, args: []const []const u8, out: *std.Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cli_io = @import("cli_io.zig");
    if (args.len == 1 and std.mem.eql(u8, args[0], "rollback")) {
        if (builtin.is_test) {
            try out.writeAll("zn update: not run in tests\n");
            try out.flush();
            return refusedCode();
        }
        const o = try defaultOpts(io, a, home);
        if (!installedExe(io, a, home, o.exe)) {
            try out.writeAll("zn update rollback: this zn is not where install.sh puts it, so it will not replace itself; nothing was changed\n");
            try out.flush();
            return refusedCode();
        }
        const r = try rollback(io, a, &o);
        switch (r.outcome) {
            .rolled_back => try out.print("zn update: back on {s} (the update from {s} was discarded, and automatic checks will not stage it again)\n", .{ r.version, r.previous }),
            .no_backup => try out.writeAll("zn update: there is no zn.bak to roll back to; nothing was changed\n"),
            .refused => try out.writeAll("zn update: rollback refused (zn or zn.bak is not a plain file, or the swap failed); nothing was changed\n"),
        }
        try out.flush();
        return if (r.outcome == .rolled_back) 0 else refusedCode();
    }
    if (args.len > 1 and std.mem.eql(u8, args[0], "rollback")) return cli_io.badFlag(out, "update rollback", args[1], "usage: zn update rollback\n");
    if (args.len > 0) return cli_io.badFlag(out, "update", args[0], usage);
    if (builtin.is_test) {
        try out.writeAll("zn update: not run in tests\n");
        try out.flush();
        return refusedCode();
    }
    if (config.envOn("ZINC_NO_UPDATE")) {
        try out.writeAll("zn update: ZINC_NO_UPDATE is set, so updates are off; nothing was changed\n");
        try out.flush();
        return refusedCode();
    }
    var o = try defaultOpts(io, a, home);
    if (!installedExe(io, a, home, o.exe)) {
        try out.print("zn update: this zn ({s}) is not where install.sh puts it, so it will not replace itself; nothing was changed\n", .{o.exe});
        try out.flush();
        return refusedCode();
    }
    o.respect_rollback = false; // asked for now, by hand
    const info = checkInstall(io, a, &o) catch |e| {
        if (e == error.OutOfMemory) return e;
        try out.print("zn update: {s}; nothing was changed\n", .{@errorName(e)});
        try out.flush();
        return refusedCode();
    };
    var code: u8 = refusedCode();
    switch (info.outcome) {
        .staged => {
            const sw = try swapStaged(io, a, &o);
            switch (sw.outcome) {
                .swapped => {
                    try out.print("zn update: now {s} (was {s}; the old one is kept as zn.bak, zn update rollback restores it; this running zn is still {s})\n", .{ info.reported, o.current, o.current });
                    code = 0;
                },
                else => try out.print("zn update: staged {s}, but swapping it in was refused; it applies at the next interactive chat start\n", .{info.reported}),
            }
        },
        .up_to_date => {
            try out.print("zn update: zn {s} is the latest release\n", .{o.current});
            code = 0;
        },
        .not_newer => try out.print("zn update: the latest release v{s} is not newer than this zn {s}; nothing was changed\n", .{ info.latest, o.current }),
        .rolled_back => try out.print("zn update: v{s} was rolled back from; not staging it again\n", .{info.latest}),
        .no_key => try out.writeAll("zn update: no release signing key is compiled into this zn, so no update can be trusted; nothing was changed\n"),
        .no_ssh_keygen => try out.writeAll("zn update: ssh-keygen is not available, so the release signature cannot be checked; nothing was changed\n"),
        .bad_signature => try out.print("zn update: the signature of the release v{s} is wrong (or ssh-keygen is older than 8.1); nothing was changed. Please report it: https://github.com/bybrooklyn/Zinc/security\n", .{info.latest}),
        .bad_checksum => try out.print("zn update: the checksum of the download for v{s} is wrong; nothing was changed\n", .{info.latest}),
        .download_failed => try out.writeAll("zn update: the download failed; nothing was changed\n"),
        .bad_release => try out.writeAll("zn update: GitHub's answer was not a release zn can use; nothing was changed\n"),
        .no_asset => try out.print("zn update: release v{s} has no binary for this machine; nothing was changed\n", .{info.latest}),
        .unsupported => try out.writeAll("zn update: there is no release binary for this platform and CPU; nothing was changed\n"),
        .unusable => try out.print("zn update: the downloaded binary for v{s} does not run here; nothing was changed\n", .{info.latest}),
        .version_mismatch => try out.print("zn update: the downloaded binary reports {s}, not the release v{s}; nothing was changed\n", .{ info.reported, info.latest }),
    }
    try out.flush();
    return code;
}

test {
    _ = @import("update_test.zig");
}
