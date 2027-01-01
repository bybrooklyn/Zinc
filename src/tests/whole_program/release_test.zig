//! The promises .github/workflows/{ci,release}.yml, build.zig, install.sh and install.ps1
//! make — each asset name, the draft-then-publish ordering, the pinned Zig, the installer's
//! own helpers — checked against the files themselves, so a rename in one place fails here
//! instead of in a release. Files are read at run time (the repo root is the test cwd):
//! @embedFile cannot leave the package, and build.zig.zon's .paths is src-only.
//! dev_tools/release/release_test.sh runs the same helpers for real.
const std = @import("std");
const t = std.testing;

const Files = struct {
    install_sh: []const u8,
    install_ps1: []const u8,
    release_yml: []const u8,
    ci_yml: []const u8,
    verify_sh: []const u8,
    zon: []const u8,
};

fn load(io: std.Io, a: std.mem.Allocator) !Files {
    const rd = struct {
        fn f(io_: std.Io, a_: std.mem.Allocator, p: []const u8) ![]const u8 {
            return std.Io.Dir.cwd().readFileAlloc(io_, p, a_, .limited(1 << 20));
        }
    }.f;
    return .{
        .install_sh = try rd(io, a, "install.sh"),
        .install_ps1 = try rd(io, a, "install.ps1"),
        .release_yml = try rd(io, a, ".github/workflows/release.yml"),
        .ci_yml = try rd(io, a, ".github/workflows/ci.yml"),
        .verify_sh = try rd(io, a, "dev_tools/release/release-verify.sh"),
        .zon = try rd(io, a, "build.zig.zon"),
    };
}

fn has(text: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, text, needle) != null;
}

fn expectHas(text: []const u8, needle: []const u8) !void {
    if (!has(text, needle)) std.debug.print("missing: {s}\n", .{needle});
    try t.expect(has(text, needle));
}

/// The value of `name = "value"` (or `name: "value"`), first occurrence.
fn trimLeft(s: []const u8, cut: []const u8) []const u8 {
    var i: usize = 0;
    while (i < s.len and std.mem.indexOfScalar(u8, cut, s[i]) != null) i += 1;
    return s[i..];
}

fn assignment(text: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        const trim = trimLeft(l, " \t");
        if (!std.mem.startsWith(u8, trim, name)) continue;
        const rest = trimLeft(trim[name.len..], " \t=");
        if (rest.len == 0 or rest[0] != '"') continue;
        return rest[1..][0 .. std.mem.indexOfScalar(u8, rest[1..], '"') orelse continue];
    }
    return null;
}

fn lineEnd(text: []const u8, from: usize) usize {
    if (std.mem.indexOfScalarPos(u8, text, from, '\n')) |p| return p;
    return text.len;
}

/// Run a bash snippet (usually one helper extracted from install.sh): exit code + trimmed stdout.
fn runv(io: std.Io, a: std.mem.Allocator, script: []const u8, cwd: ?[]const u8) !struct { code: u8, out: []const u8 } {
    const r = try std.process.run(a, io, .{
        .argv = &.{ "bash", "-c", script },
        .cwd = if (cwd) |d| .{ .path = d } else .inherit,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } },
    });
    return .{ .code = if (r.term == .exited) r.term.exited else 255, .out = std.mem.trim(u8, r.stdout, " \n") };
}

fn repoRoot(io: std.Io, a: std.mem.Allocator) ![]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    return a.dupe(u8, buf[0..try std.Io.Dir.cwd().realPath(io, &buf)]);
}

fn arena() std.heap.ArenaAllocator {
    return std.heap.ArenaAllocator.init(t.allocator);
}

test "release assets: every name is built, checksummed and listed by check-assets" {
    const io = t.io;
    var ar = arena();
    defer ar.deinit();
    const a = ar.allocator();
    const F = try load(io, a);
    const names = [_][]const u8{
        "zn-x86_64-linux-avx512",       "zn-x86_64-linux-v3",       "zn-x86_64-linux-any",       "zn-aarch64-linux", "zn-aarch64-macos",
        "zn-x86_64-windows-avx512.exe", "zn-x86_64-windows-v3.exe", "zn-x86_64-windows-any.exe",
    };
    for (names) |n| {
        try expectHas(F.verify_sh, n); // check-assets requires it present and non-empty
    }
    // release.yml spells the two Windows names with a $1 loop variable; the rest literally
    try expectHas(F.release_yml, "zn-x86_64-linux-$1");
    try expectHas(F.release_yml, "zn-x86_64-windows-$1.exe");
    try expectHas(F.release_yml, "sha256sum zn-* > SHA256SUMS");
    try expectHas(F.release_yml, "check-assets");
    try expectHas(F.install_sh, "SHA256SUMS");
    try expectHas(F.install_ps1, "SHA256SUMS");
}

test "release: draft first, publish last, only the build job writes" {
    const io = t.io;
    var ar = arena();
    defer ar.deinit();
    const F = try load(io, ar.allocator());
    const create = std.mem.indexOf(u8, F.release_yml, "gh release create").?;
    const win = F.release_yml[create..lineEnd(F.release_yml, create)];
    try expectHas(win, "--draft");
    try t.expect(!has(win, "--draft=false")); // create must not publish
    const publish = std.mem.indexOf(u8, F.release_yml, "gh release edit").?;
    try expectHas(F.release_yml[publish..lineEnd(F.release_yml, publish)], "--draft=false");
    try t.expect(publish > create);
    try t.expect(publish > std.mem.indexOf(u8, F.release_yml, "check-assets").?);
    try t.expect(publish > std.mem.indexOf(u8, F.release_yml, "check-version").?);
    try t.expect(publish > std.mem.indexOf(u8, F.release_yml, "gh release upload").?);
    try expectHas(F.release_yml, "check-tag"); // tag must match build.zig.zon before any build
    try t.expect(std.mem.indexOf(u8, F.release_yml, "check-tag").? < std.mem.indexOf(u8, F.release_yml, "zig build --release").?);
    try expectHas(F.release_yml, "contents: read"); // workflow default: read
    const job = std.mem.indexOf(u8, F.release_yml, "  build:").?;
    const write = std.mem.indexOf(u8, F.release_yml[job..], "contents: write").?;
    try t.expect(job + write < std.mem.indexOf(u8, F.release_yml, "  install-test:").?);
}

test "workflows: the token remote URL is reset right after every fetch" {
    const io = t.io;
    var ar = arena();
    defer ar.deinit();
    const F = try load(io, ar.allocator());
    for ([_][]const u8{ F.ci_yml, F.release_yml }) |wf| {
        var from: usize = 0;
        var n: usize = 0;
        while (std.mem.indexOf(u8, wf[from..], "git fetch")) |hit| {
            const at = from + hit;
            const reset = std.mem.indexOf(u8, wf[at..], "git remote set-url origin \"https://github.com/") orelse
                return error.MissingRemoteReset;
            try t.expect(reset < 500); // reset follows the fetch, before the checkout is used
            try t.expect(has(wf[at -| 400 .. at + reset], "github.token")); // token is on the `add` line just above
            n += 1;
            from = at + reset;
        }
        try t.expect(n >= 1);
        try expectHas(wf, "contents: read");
    }
}

test "the Zig version is one pin everywhere, at or above the zon minimum" {
    const io = t.io;
    var ar = arena();
    defer ar.deinit();
    const a = ar.allocator();
    const F = try load(io, a);
    const pins = [_][]const u8{
        assignment(F.ci_yml, "ZIG_VER:").?,
        assignment(F.release_yml, "ZIG_VER:").?,
        assignment(F.install_sh, "ZIG_VER=").?,
        assignment(F.install_ps1, "$ZigVer").?,
    };
    for (pins) |p| try t.expectEqualStrings(pins[0], p);
    const min = assignment(F.zon, ".minimum_zig_version").?;
    try t.expectEqualStrings(min, assignment(F.install_sh, "ZIG_MIN=").?); // install.sh mirrors the zon
    try t.expect(std.mem.order(u8, pins[0], min) != .lt); // pinned >= minimum (lexical ok for x.y.z)
    try expectHas(F.ci_yml, "sha256sum -c");
    try expectHas(F.release_yml, "sha256sum -c");
    try expectHas(F.install_sh, "sha256_ok");
    try expectHas(F.install_ps1, "Get-FileHash");
    try expectHas(F.install_sh, "zig_new_enough"); // source builds refuse a too-old local zig
}

/// What the avx512 downloads are built for. avx512vbmi: without it kern.zig leaves the Zen 5
/// assembly out; both: gemv_tcq*_avx512.c are empty without them.
const avx512_cpu = "x86_64_v4+avx512vnni+gfni+avx512vbmi+avx512vbmi2";

test "release: the avx512 build and what the installers ask the CPU for are the same features" {
    const io = t.io;
    var ar = arena();
    defer ar.deinit();
    const F = try load(io, ar.allocator());
    try t.expectEqual(2, std.mem.count(u8, F.release_yml, "\"avx512 " ++ avx512_cpu ++ "\"")); // Linux and Windows
    const flags = assignment(F.install_sh, "V4_FLAGS=").?;
    var it = std.mem.splitScalar(u8, avx512_cpu, '+');
    _ = it.next(); // the baseline
    while (it.next()) |f| {
        const spelled = for (@import("../../app/setup/doctor_check.zig").feature_map) |m| {
            if (std.mem.eql(u8, @tagName(m[0]), f)) break m[1]; // as /proc/cpuinfo has it
        } else return error.NoCpuinfoName;
        var have = std.mem.tokenizeScalar(u8, flags, ' ');
        while (have.next()) |h| {
            if (std.mem.eql(u8, h, spelled)) break;
        } else return error.InstallerDoesNotAsk;
    }
    try expectHas(F.install_ps1, "F:1 BW:1 VNNI:1 GFNI:1"); // preflight.zig prints it
    try expectHas(F.install_ps1, "-notmatch \"VBMI2?:0\"");
}

test "installers: checksum formats agree (two spaces, one file per line)" {
    const io = t.io;
    var ar = arena();
    defer ar.deinit();
    const F = try load(io, ar.allocator());
    try expectHas(F.install_sh, "\"^[0-9a-f]{64}  $name\\$\"");
    try expectHas(F.install_ps1, "^([0-9a-f]{64})  $([regex]::Escape($name))$");
    try expectHas(F.release_yml, "x86_64-linux-gnu.2.28"); // glibc 2.28 pin, as the header promises
    try expectHas(F.release_yml, "aarch64-linux-gnu.2.28");
    try expectHas(F.ci_yml, "zig build check -Dcpu=" ++ avx512_cpu ++ "\n");
    try expectHas(F.ci_yml, "pwsh -NoProfile -Command");
}

test "install.sh helpers: release_tag and the .name = .zinc trust predicate" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = t.io;
    var ar = arena();
    defer ar.deinit();
    const a = ar.allocator();
    const root = try repoRoot(io, a);

    { // release_tag: a tagged URL yields its tag; the latest URL yields nothing (rc 1).
        const pre = "eval \"$(sed -n '/^release_tag() {/,/^}/p' install.sh)\"; ";
        const cases = [_]struct { url: []const u8, want: []const u8 }{
            .{ .url = "https://github.com/bybrooklyn/Zinc/releases/download/v1.2.3", .want = "v1.2.3" },
            .{ .url = "https://github.com/bybrooklyn/Zinc/releases/download/v1.2.3/", .want = "v1.2.3" },
            .{ .url = "https://x/releases/download/v2", .want = "v2" },
            .{ .url = "https://github.com/bybrooklyn/Zinc/releases/latest/download", .want = "" },
            .{ .url = "https://x/releases/download/1.2.3", .want = "" },
            .{ .url = "", .want = "" },
        };
        for (cases) |c| {
            const script = try std.fmt.allocPrint(a, "{s}ZINC_RELEASE_URL={s} release_tag", .{ pre, c.url });
            const r = try runv(io, a, script, root);
            try t.expectEqualStrings(c.want, r.out);
            try t.expect((r.code == 0) == (c.want.len != 0));
        }
    }

    { // is_zinc_checkout: trusted only with build.zig AND a zon saying .name = .zinc.
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDir(io, "zc", .default_dir);
        try tmp.dir.writeFile(io, .{ .sub_path = "zc/build.zig", .data = "" });
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const tmp_root = try a.dupe(u8, buf[0..try tmp.dir.realPath(io, &buf)]);
        const cases = [_]struct { zon_text: []const u8, want: bool }{
            .{ .zon_text = ".name = .zinc,\n", .want = true },
            .{ .zon_text = ".name=.zinc\n", .want = true },
            .{ .zon_text = "  .name = .zinc\n", .want = true },
            .{ .zon_text = ".name = .zincx,\n", .want = false },
            .{ .zon_text = ".name = .other,\n", .want = false },
            .{ .zon_text = ".version = \"1.0.0\",\n", .want = false },
        };
        for (cases) |c| {
            try tmp.dir.writeFile(io, .{ .sub_path = "zc/build.zig.zon", .data = c.zon_text });
            const script = try std.fmt.allocPrint(a, "eval \"$(sed -n '/^is_zinc_checkout() {{/,/^}}/p' {s}/install.sh)\"; is_zinc_checkout {s}/zc", .{ root, tmp_root });
            try t.expectEqual(c.want, (try runv(io, a, script, null)).code == 0);
        }
        try tmp.dir.deleteFile(io, "zc/build.zig");
        try tmp.dir.writeFile(io, .{ .sub_path = "zc/build.zig.zon", .data = ".name = .zinc,\n" });
        const script = try std.fmt.allocPrint(a, "eval \"$(sed -n '/^is_zinc_checkout() {{/,/^}}/p' {s}/install.sh)\"; is_zinc_checkout {s}/zc", .{ root, tmp_root });
        try t.expect((try runv(io, a, script, null)).code != 0); // no build.zig: never trusted
    }
}

test "install.sh helpers: backup_zn replaces an old backup, refuses a link or directory" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = t.io;
    var ar = arena();
    defer ar.deinit();
    const a = ar.allocator();
    const root = try repoRoot(io, a);
    const body = try std.fmt.allocPrint(a, "die() {{ exit 1; }}; eval \"$(sed -n '/^backup_zn() {{/,/^}}/p' {s}/install.sh)\"; backup_zn", .{root});
    const run_in = struct {
        fn f(io_: std.Io, a_: std.mem.Allocator, script: []const u8, bin: []const u8) !u8 {
            const full = try std.fmt.allocPrint(a_, "ZINC_BIN_DIR={s}; export ZINC_BIN_DIR; {s}", .{ bin, script });
            return (try runv(io_, a_, full, null)).code;
        }
    }.f;

    { // upgrade: an older regular-file backup is replaced by the current zn.
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDir(io, "bin", .default_dir);
        try tmp.dir.writeFile(io, .{ .sub_path = "bin/zn", .data = "v-new\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "bin/zn.bak", .data = "v-old\n" });
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const bin = try std.fmt.allocPrint(a, "{s}/bin", .{buf[0..try tmp.dir.realPath(io, &buf)]});
        try t.expectEqual(@as(u8, 0), try run_in(io, a, body, bin));
        try t.expectEqualStrings("v-new\n", try tmp.dir.readFileAlloc(io, "bin/zn.bak", a, .limited(64)));
    }
    { // fresh: nothing to back up, no .bak appears.
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDir(io, "bin", .default_dir);
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const bin = try std.fmt.allocPrint(a, "{s}/bin", .{buf[0..try tmp.dir.realPath(io, &buf)]});
        try t.expectEqual(@as(u8, 0), try run_in(io, a, body, bin));
        try t.expectError(error.FileNotFound, tmp.dir.readFileAlloc(io, "bin/zn.bak", a, .limited(64)));
    }
    { // link: the install stops and the link target is untouched (cp would write through it).
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDir(io, "bin", .default_dir);
        try tmp.dir.writeFile(io, .{ .sub_path = "bin/zn", .data = "v1\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "target", .data = "precious\n" });
        try @import("../testkit.zig").symLink(tmp.dir, "../target", "bin/zn.bak");
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const bin = try std.fmt.allocPrint(a, "{s}/bin", .{buf[0..try tmp.dir.realPath(io, &buf)]});
        try t.expect((try run_in(io, a, body, bin)) != 0);
        try t.expectEqualStrings("precious\n", try tmp.dir.readFileAlloc(io, "target", a, .limited(64)));
    }
    { // directory: stops too, directory left in place.
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "bin/zn.bak");
        try tmp.dir.writeFile(io, .{ .sub_path = "bin/zn", .data = "v1\n" });
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const bin = try std.fmt.allocPrint(a, "{s}/bin", .{buf[0..try tmp.dir.realPath(io, &buf)]});
        try t.expect((try run_in(io, a, body, bin)) != 0);
        try tmp.dir.access(io, "bin/zn.bak", .{});
    }
}

test "install.sh helpers: zig_new_enough refuses pre-releases and too-old zigs" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = t.io;
    var ar = arena();
    defer ar.deinit();
    const a = ar.allocator();
    const root = try repoRoot(io, a);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_root = try a.dupe(u8, buf[0..try tmp.dir.realPath(io, &buf)]);
    const cases = [_]struct { ver: []const u8, ok: bool }{
        .{ .ver = "0.17.0", .ok = true },
        .{ .ver = "0.17.1", .ok = true },
        .{ .ver = "0.18.0", .ok = true },
        .{ .ver = "0.17.0-dev.1+abc", .ok = false }, // a prerelease of the minimum is older
        .{ .ver = "0.16.9", .ok = false },
        .{ .ver = "", .ok = false },
    };
    for (cases, 0..) |c, i| {
        const name = try std.fmt.allocPrint(a, "fz{d}", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = try std.fmt.allocPrint(a, "#!/bin/sh\necho \"{s}\"\n", .{c.ver}) });
        {
            const f = try std.fmt.allocPrint(a, "{s}/{s}", .{ tmp_root, name });
            const zf = try a.allocSentinel(u8, f.len, 0);
            @memcpy(zf, f);
            _ = std.c.chmod(zf.ptr, 0o755);
        }
        const script = try std.fmt.allocPrint(a, "eval \"$(sed -n '/^zig_new_enough() {{/,/^}}/p' {s}/install.sh)\"; " ++
            "ZIG_MIN=\"0.17.0\"; zig_new_enough {s}/{s}", .{ root, tmp_root, name });
        try t.expectEqual(c.ok, (try runv(io, a, script, null)).code == 0);
    }
    { // a zig that errors is not new enough either.
        try tmp.dir.writeFile(io, .{ .sub_path = "fzerr", .data = "#!/bin/sh\nexit 3\n" });
        {
            const f = try std.fmt.allocPrint(a, "{s}/fzerr", .{tmp_root});
            const zf = try a.allocSentinel(u8, f.len, 0);
            @memcpy(zf, f);
            _ = std.c.chmod(zf.ptr, 0o755);
        }
        const script = try std.fmt.allocPrint(a, "eval \"$(sed -n '/^zig_new_enough() {{/,/^}}/p' {s}/install.sh)\"; " ++
            "ZIG_MIN=\"0.17.0\"; zig_new_enough {s}/fzerr", .{ root, tmp_root });
        try t.expect((try runv(io, a, script, null)).code != 0);
    }
}

test "install.sh against a made-up release, and signing one (dev_tools/release/install_test.sh, sign_release_test.sh)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = t.io;
    var ar = arena();
    defer ar.deinit();
    const r = try runv(io, ar.allocator(), "{ bash dev_tools/release/install_test.sh && bash dev_tools/release/sign_release_test.sh; } 2>&1", null);
    if (r.code != 0) std.debug.print("{s}\n", .{r.out});
    try t.expectEqual(@as(u8, 0), r.code);
}

test "install.sh on a Mac: a provider's model works, its own is named as a preview, and no setup runs" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = t.io;
    var ar = arena();
    defer ar.deinit();
    const a = ar.allocator();
    const F = try load(io, a);
    const at = std.mem.indexOf(u8, F.install_sh, "\nmac_model() {").? + 1;
    const end = std.mem.indexOfPos(u8, F.install_sh, at, "\n}\n").? + 3;
    const fun = F.install_sh[at..end];
    const small = try runv(io, a, try std.fmt.allocPrint(a, "{s}mac_model 8", .{fun}), null);
    try expectHas(small.out, "/providers");
    try expectHas(small.out, "needs a Mac with 16 GB of memory; this one has 8.");
    const big = try runv(io, a, try std.fmt.allocPrint(a, "{s}mac_model 16", .{fun}), null);
    try expectHas(big.out, "/providers");
    try expectHas(big.out, "run  zn setup  to get it (42 GB)");
    // the Mac's branch ends before the setup step
    const mac = std.mem.indexOf(u8, F.install_sh, "    mac_model \"").?;
    const setup = std.mem.indexOf(u8, F.install_sh, "\"$ZINC_BIN_DIR/zn\" setup </dev/tty").?;
    try t.expect(mac < setup and std.mem.indexOf(u8, F.install_sh[mac..setup], "    exit 0\n  fi\n") != null);
}

test "data dir: install.sh mirrors config.dataDirName (.q4z only when .zinc absent)" {
    const io = t.io;
    var ar = arena();
    defer ar.deinit();
    const F = try load(io, ar.allocator());
    try expectHas(F.install_sh, "DATA_DIR=\"$HOME/.zinc\"");
    try expectHas(F.install_sh, "! -e \"$DATA_DIR\" && -e \"$HOME/.q4z\"");
    try expectHas(F.install_ps1, "Join-Path $env:LOCALAPPDATA \"zinc\"");
}

test "zn --version prints build_info.version, the field check-version parses" {
    const io = t.io;
    var ar = arena();
    defer ar.deinit();
    const F = try load(io, ar.allocator());
    const v = @import("build_info").version;
    try t.expect(has(F.zon, v));
    try expectHas(F.verify_sh, "NR==1{print $2}");
    try expectHas(F.release_yml, "check-version");
}

test "update: the compiled-in release keys mirror install.sh and install.ps1, and the asset names agree" {
    const io = t.io;
    var ar = arena();
    defer ar.deinit();
    const a = ar.allocator();
    const F = try load(io, a);
    const sh_keys = assignment(F.install_sh, "RELEASE_KEYS=") orelse return error.NoReleaseKeys;
    const ps_keys = assignment(F.install_ps1, "$ReleaseKeys") orelse return error.NoReleaseKeys;
    try t.expectEqualStrings(sh_keys, ps_keys);
    const upd = @import("../../app/commands/update.zig");
    for (upd.release_keys) |k| try t.expect(has(sh_keys, k));
    // an empty installer list means update must hold none either (fail closed, both sides);
    // both hold the release key now, and an unsigned release installs nowhere
    try t.expectEqual(sh_keys.len == 0, upd.release_keys.len == 0);
    try t.expect(sh_keys.len > 0 and upd.release_keys.len > 0);
    try t.expect(has(F.install_sh, "has no release key compiled in"));
    try t.expect(!has(F.install_sh, "Signature: not checked"));
    const src = @embedFile("../../app/commands/update.zig");
    for ([_][]const u8{
        "zn-x86_64-linux-avx512",       "zn-x86_64-linux-v3",       "zn-x86_64-linux-any",       "zn-aarch64-linux", "zn-aarch64-macos",
        "zn-x86_64-windows-avx512.exe", "zn-x86_64-windows-v3.exe", "zn-x86_64-windows-any.exe",
    }) |n| try expectHas(src, n);
    try expectHas(src, "zinc-release");
    try expectHas(src, "-Y");
}
