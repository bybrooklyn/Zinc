//! Tests of update.zig.
const std = @import("std");
const config = @import("../../config.zig");
const sums = @import("download/pull_sums.zig");
const preflight = @import("../setup/preflight.zig");
const upd = @import("update.zig");

const newerThan = upd.newerThan;
const versionFromOutput = upd.versionFromOutput;
const assetFor = upd.assetFor;
const flagsAll = upd.flagsAll;
const v3_flags = upd.v3_flags;
const v4_extra = upd.v4_extra;
const winV3 = upd.winV3;
const due = upd.due;
const day_s = upd.day_s;
const sumFor = upd.sumFor;
const urlAllowed = upd.urlAllowed;
const installedExe = upd.installedExe;
const hostAsset = upd.hostAsset;
const updDir = upd.updDir;
const stagedPath = upd.stagedPath;
const rolledBackPath = upd.rolledBackPath;
const readState = upd.readState;
const Opts = upd.Opts;
const Outcome = upd.Outcome;
const checkInstall = upd.checkInstall;
const SwapOutcome = upd.SwapOutcome;
const swapStaged = upd.swapStaged;
const RollbackOutcome = upd.RollbackOutcome;
const rollback = upd.rollback;
const run = upd.run;

test "the compiled-in release key is the trusted Ed25519 public half, in SSH form" {
    try std.testing.expectEqual(@as(usize, 1), upd.release_keys.len);
    const line = upd.release_keys[0];
    try std.testing.expect(std.mem.startsWith(u8, line, "ssh-ed25519 "));
    const b64 = std.base64.standard.Decoder;
    const raw = try std.testing.allocator.alloc(u8, try b64.calcSizeForSlice(line["ssh-ed25519 ".len..]));
    defer std.testing.allocator.free(raw);
    try b64.decode(raw, line["ssh-ed25519 ".len..]);
    // the SSH wire form: string "ssh-ed25519", string <32-byte key>
    try std.testing.expectEqual(@as(usize, 51), raw.len);
    try std.testing.expectEqualStrings("ssh-ed25519", raw[4..15]);
    try std.testing.expectEqual(@as(u32, 32), std.mem.readInt(u32, raw[15..19][0..4], .big));
    const trusted = @import("../../model_files/packages/sign.zig").trusted;
    try std.testing.expectEqualSlices(u8, &trusted[0], raw[19..51]);
}

test "versions: newer, older, equal, prerelease and junk" {
    try std.testing.expect(newerThan("1.4.0", "1.3.9"));
    try std.testing.expect(newerThan("v2.0.0", "1.3.0"));
    try std.testing.expect(newerThan("1.3.1", "1.3.0"));
    try std.testing.expect(!newerThan("1.3.0", "1.3.0"));
    try std.testing.expect(!newerThan("v1.3.0", "1.3.0"));
    try std.testing.expect(!newerThan("1.2.9", "1.3.0"));
    try std.testing.expect(newerThan("1.3.0", "1.3.0-rc.1"));
    try std.testing.expect(!newerThan("1.3.0-rc.2", "1.3.0"));
    try std.testing.expect(newerThan("1.3.0-rc.10", "1.3.0-rc.2"));
    try std.testing.expect(newerThan("1.3", "1.2.9"));
    try std.testing.expect(!newerThan("1.3", "1.3.0"));
    try std.testing.expect(!newerThan("junk", "1.0.0"));
    try std.testing.expect(!newerThan("1.0.0", "junk"));
    try std.testing.expect(!newerThan("", "1.0.0"));
    try std.testing.expect(!newerThan("1..0", "1.0.0"));
    try std.testing.expect(!newerThan("99999999999999999999999.0.0", "1.0.0"));
    try std.testing.expectEqualStrings("1.4.0", versionFromOutput("zn 1.4.0 (abc123)\n").?);
    try std.testing.expect(versionFromOutput("zn\n") == null);
    try std.testing.expect(versionFromOutput("hello world\n") == null);
}

test "assets: the installers' names for each platform and CPU level" {
    try std.testing.expectEqualStrings("zn-x86_64-linux-avx512", assetFor(.linux, .x86_64, true, true).?);
    try std.testing.expectEqualStrings("zn-x86_64-linux-v3", assetFor(.linux, .x86_64, false, true).?);
    try std.testing.expectEqualStrings("zn-x86_64-linux-any", assetFor(.linux, .x86_64, false, false).?);
    try std.testing.expectEqualStrings("zn-aarch64-linux", assetFor(.linux, .aarch64, false, false).?);
    try std.testing.expectEqualStrings("zn-aarch64-macos", assetFor(.macos, .aarch64, false, false).?);
    try std.testing.expect(assetFor(.macos, .x86_64, true, true) == null);
    try std.testing.expectEqualStrings("zn-x86_64-windows-avx512.exe", assetFor(.windows, .x86_64, true, false).?);
    try std.testing.expectEqualStrings("zn-x86_64-windows-v3.exe", assetFor(.windows, .x86_64, false, true).?);
    try std.testing.expectEqualStrings("zn-x86_64-windows-any.exe", assetFor(.windows, .x86_64, false, false).?);
}

test "cpuinfo flags: install.sh's v3 and v4 lists against a flags line" {
    const info = "flags\t\t: fpu avx avx2 bmi1 bmi2 f16c fma abm movbe xsave sse4_2 popcnt avx512f avx512bw avx512cd avx512dq avx512vl avx512_vnni gfni avx512vbmi avx512vbmi2\n";
    try std.testing.expect(flagsAll(info, &v3_flags));
    try std.testing.expect(flagsAll(info, &v4_extra));
    const no_vbmi2 = "flags : avx avx2 bmi1 bmi2 f16c fma abm movbe xsave sse4_2 popcnt avx512f avx512bw avx512cd avx512dq avx512vl avx512_vnni gfni avx512vbmi\n";
    try std.testing.expect(flagsAll(no_vbmi2, &v3_flags));
    try std.testing.expect(!flagsAll(no_vbmi2, &v4_extra));
    try std.testing.expect(!flagsAll("model name : x\n", &v3_flags));
    // a flag that is only a prefix of another does not count
    try std.testing.expect(!flagsAll("flags : avx512f16c avx\n", &.{"avx512f"}));
}

test "windows v3: preflight's flags must hold the whole v3 set, else the any build" {
    var all = std.mem.zeroes(preflight.CpuFlags);
    all.has_avx = true;
    all.has_avx2 = true;
    all.has_bmi1 = true;
    all.has_bmi2 = true;
    all.has_f16c = true;
    all.has_fma = true;
    all.has_abm = true;
    all.has_movbe = true;
    all.has_xsave = true;
    all.has_sse4_2 = true;
    all.has_popcnt = true;
    try std.testing.expect(winV3(all));
    var no_avx2 = all;
    no_avx2.has_avx2 = false;
    try std.testing.expect(!winV3(no_avx2));
    var only_f16c = std.mem.zeroes(preflight.CpuFlags);
    only_f16c.has_f16c = true;
    try std.testing.expect(!winV3(only_f16c)); // one v3 flag is not the set
    try std.testing.expect(!winV3(std.mem.zeroes(preflight.CpuFlags)));
}

test "due: once a day, never before the first check" {
    try std.testing.expect(due(null, 100));
    try std.testing.expect(!due(0, day_s - 1));
    try std.testing.expect(due(0, day_s));
    try std.testing.expect(due(day_s, 0)); // the clock went backwards
    try std.testing.expect(!due(100, 100));
}

test "SHA256SUMS lines: two spaces, exact name, no differing duplicate" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const aa: [64]u8 = @splat('a');
    const bb: [64]u8 = @splat('b');
    const upper: [64]u8 = @splat('A');
    const text = try std.fmt.allocPrint(a, "{s}  zn-x86_64-linux-v3\n{s}  zn-aarch64-linux\n", .{ &aa, &bb });
    try std.testing.expectEqualStrings(&aa, &sumFor(text, "zn-x86_64-linux-v3").?);
    try std.testing.expect(sumFor(text, "zn-x86_64-linux-v33") == null);
    const one_space = try std.fmt.allocPrint(a, "{s} zn-x\n", .{&aa});
    try std.testing.expect(sumFor(one_space, "zn-x") == null); // one space
    const loud = try std.fmt.allocPrint(a, "{s}  zn-x\n", .{&upper});
    try std.testing.expect(sumFor(loud, "zn-x") == null); // not sha256sum's spelling
    const dup_diff = try std.fmt.allocPrint(a, "{s}  zn-x\n{s}  zn-x\n", .{ &aa, &bb });
    try std.testing.expect(sumFor(dup_diff, "zn-x") == null);
    const dup_same = try std.fmt.allocPrint(a, "{s}  zn-x\n{s}  zn-x\r\n", .{ &aa, &aa });
    try std.testing.expectEqualStrings(&aa, &sumFor(dup_same, "zn-x").?);
}

test "urls: https, or file only where allowed" {
    try std.testing.expect(urlAllowed("https://github.com/x/y", false));
    try std.testing.expect(!urlAllowed("http://127.0.0.1/x", true));
    try std.testing.expect(!urlAllowed("file:///tmp/x", false));
    try std.testing.expect(urlAllowed("file:///tmp/x", true));
    try std.testing.expect(!urlAllowed("ftp://x/y", true));
}

test "installedExe: only the installer's bin dir counts, never zig-out" {
    const un = struct {
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    defer _ = un.unsetenv("ZINC_BIN_DIR");
    _ = un.unsetenv("ZINC_BIN_DIR"); // a developer's ZINC_BIN_DIR is not this test's installer
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    const aa = ar.allocator();
    const home = try tmp.dir.realPathFileAlloc(io, ".", aa);
    try tmp.dir.createDirPath(io, ".local/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = ".local/bin/zn", .data = "x" });
    try tmp.dir.createDirPath(io, "zig-out/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "zig-out/bin/zn", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".local/bin/other", .data = "x" });
    const in_bin = try std.fmt.allocPrint(aa, "{s}/.local/bin/zn", .{home});
    const dev = try std.fmt.allocPrint(aa, "{s}/zig-out/bin/zn", .{home});
    const other = try std.fmt.allocPrint(aa, "{s}/.local/bin/other", .{home});
    if (@import("builtin").os.tag == .windows) return; // the .local/bin default is POSIX
    try std.testing.expect(installedExe(io, aa, home, in_bin));
    try std.testing.expect(!installedExe(io, aa, home, dev));
    try std.testing.expect(!installedExe(io, aa, home, other));
    try std.testing.expect(!installedExe(io, aa, home, ""));
    try std.testing.expect(!installedExe(io, aa, home, "/no/such/zn"));
}

const FakeRel = struct {
    ar: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    root: []const u8, // absolute, no trailing slash
    data_dir: []const u8,
    pubkey: []const u8,

    fn init(e: *FakeRel, tag: []const u8, script_version: []const u8, bad_sum: bool) !void {
        if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
        const probe = std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{"ssh-keygen"}, .stdout_limit = .limited(4096), .stderr_limit = .limited(4096) }) catch return error.SkipZigTest;
        std.testing.allocator.free(probe.stdout);
        std.testing.allocator.free(probe.stderr);
        const curl_probe = std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "curl", "--version" }, .stdout_limit = .limited(4096), .stderr_limit = .limited(4096) }) catch return error.SkipZigTest;
        std.testing.allocator.free(curl_probe.stdout);
        std.testing.allocator.free(curl_probe.stderr);
        e.* = .{ .ar = .init(std.testing.allocator), .tmp = std.testing.tmpDir(.{}), .root = "", .data_dir = "", .pubkey = "" };
        errdefer {
            e.tmp.cleanup();
            e.ar.deinit();
        }
        const a = e.ar.allocator();
        e.root = try e.tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
        e.data_dir = try std.fmt.allocPrint(a, "{s}/data", .{e.root});
        const io = std.testing.io;
        const rel = try std.fmt.allocPrint(a, "{s}/release", .{e.root});
        try std.Io.Dir.cwd().createDirPath(io, rel);
        const asset = hostAsset(io, a) orelse return error.SkipZigTest;
        const script = try std.fmt.allocPrint(a, "#!/bin/sh\necho \"zn {s} (test)\"\n", .{script_version});
        const asset_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ rel, asset });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = asset_path, .data = script, .flags = .{ .permissions = .fromMode(0o755) } });
        var sum = try sums.ofFile(io, a, asset_path);
        if (bad_sum) sum[0] = if (sum[0] == '0') '1' else '0';
        const sums_path = try std.fmt.allocPrint(a, "{s}/SHA256SUMS", .{rel});
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = sums_path, .data = try std.fmt.allocPrint(a, "{s}  {s}\n", .{ &sum, asset }) });
        // a test signing key; the second key signs the bad-signature cases on request
        try e.keyPair("key1");
        try e.sign("key1", sums_path);
        const latest = try std.fmt.allocPrint(a, "{{\"tag_name\":\"{s}\",\"assets\":[{{\"name\":\"{s}\"}}]}}\n", .{ tag, asset });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/latest.json", .{rel}), .data = latest });
    }

    fn deinit(e: *FakeRel) void {
        e.tmp.cleanup();
        e.ar.deinit();
    }

    fn keyPair(e: *FakeRel, name: []const u8) !void {
        const a = e.ar.allocator();
        const p = try std.fmt.allocPrint(a, "{s}/release/{s}", .{ e.root, name });
        const r = std.process.run(a, std.testing.io, .{ .argv = &.{ "ssh-keygen", "-t", "ed25519", "-N", "", "-f", p }, .stdout_limit = .limited(1 << 16), .stderr_limit = .limited(1 << 16) }) catch return error.SkipZigTest;
        a.free(r.stdout);
        a.free(r.stderr);
        if (!r.term.success()) return error.SkipZigTest;
        if (std.mem.eql(u8, name, "key1")) {
            const pub_raw = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fmt.allocPrint(a, "{s}.pub", .{p}), a, .limited(4096));
            e.pubkey = std.mem.trim(u8, pub_raw, " \n");
        }
    }

    fn sign(e: *FakeRel, name: []const u8, sums_path: []const u8) !void {
        const a = e.ar.allocator();
        const p = try std.fmt.allocPrint(a, "{s}/release/{s}", .{ e.root, name });
        // signing again does not replace the signature that is there (install_test.sh removes it
        // too): take it away, or still the old key's signature is the one that gets downloaded
        const sig = try std.fmt.allocPrint(a, "{s}.sig", .{sums_path});
        std.Io.Dir.cwd().deleteFile(std.testing.io, sig) catch {};
        const r = try std.process.run(a, std.testing.io, .{ .argv = &.{ "ssh-keygen", "-Y", "sign", "-f", p, "-n", "zinc-release", sums_path }, .stdout_limit = .limited(1 << 16), .stderr_limit = .limited(1 << 16) });
        a.free(r.stdout);
        a.free(r.stderr);
        try std.testing.expect(r.term.success());
    }

    fn opts(e: *FakeRel, a: std.mem.Allocator) !Opts {
        // (the keys slice must outlive this call: the arena holds it, not a temporary)
        return .{
            .data_dir = e.data_dir,
            .current = "1.0.0",
            .api_url = try std.fmt.allocPrint(a, "file://{s}/release/latest.json", .{e.root}),
            .download_base = try std.fmt.allocPrint(a, "file://{s}/release/", .{e.root}),
            .keys = try a.dupe([]const u8, &.{e.pubkey}),
            .allow_file = true,
        };
    }

    fn staged(e: *FakeRel, a: std.mem.Allocator) ![]u8 {
        return std.Io.Dir.cwd().readFileAlloc(std.testing.io, try stagedPath(a, e.data_dir), a, .limited(4096));
    }

    fn nothingStaged(e: *FakeRel, a: std.mem.Allocator) !bool {
        const p = try stagedPath(a, e.data_dir);
        std.Io.Dir.cwd().access(std.testing.io, p, .{}) catch return true;
        return false;
    }
};

test "update check: a newer signed release is staged, nothing else left behind" {
    var e: FakeRel = undefined;
    try e.init("v2.0.0", "2.0.0", false);
    defer e.deinit();
    const a = e.ar.allocator();
    var o = try e.opts(a);
    const info = try checkInstall(std.testing.io, a, &o);
    try std.testing.expectEqual(Outcome.staged, info.outcome);
    try std.testing.expectEqualStrings("2.0.0", info.latest);
    try std.testing.expect(std.mem.indexOf(u8, try e.staged(a), "zn 2.0.0") != null);
    const inc = try std.fmt.allocPrint(a, "{s}/update/incoming/SHA256SUMS", .{e.data_dir});
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, inc, .{}));
}

test "update check: an older or equal release is refused before any download" {
    for ([_][]const u8{ "v0.9.0", "v1.0.0" }) |tag| {
        var e: FakeRel = undefined;
        try e.init(tag, "0.9.0", false);
        defer e.deinit();
        const a = e.ar.allocator();
        var o = try e.opts(a);
        const info = try checkInstall(std.testing.io, a, &o);
        try std.testing.expect(info.outcome == .not_newer or info.outcome == .up_to_date);
        try std.testing.expect(try e.nothingStaged(a));
    }
}

test "update check: no compiled-in key refuses before the network" {
    var e: FakeRel = undefined;
    try e.init("v2.0.0", "2.0.0", false);
    defer e.deinit();
    const a = e.ar.allocator();
    var o = try e.opts(a);
    o.keys = &.{};
    const info = try checkInstall(std.testing.io, a, &o);
    try std.testing.expectEqual(Outcome.no_key, info.outcome);
    try std.testing.expect(try e.nothingStaged(a));
}

test "update check: a signature by another key and a wrong checksum both stage nothing" {
    var e: FakeRel = undefined;
    try e.init("v2.0.0", "2.0.0", false);
    defer e.deinit();
    const a = e.ar.allocator();
    try e.keyPair("key2");
    const sums_path = try std.fmt.allocPrint(a, "{s}/release/SHA256SUMS", .{e.root});
    try e.sign("key2", sums_path);
    var o = try e.opts(a);
    var info = try checkInstall(std.testing.io, a, &o);
    try std.testing.expectEqual(Outcome.bad_signature, info.outcome);
    try std.testing.expect(try e.nothingStaged(a));
    // signed by the elected key, but the sums name a different binary
    try e.sign("key1", sums_path);
    const asset = hostAsset(std.testing.io, a).?;
    const bin = try std.fmt.allocPrint(a, "{s}/release/{s}", .{ e.root, asset });
    var bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, bin, a, .limited(4096));
    bytes[2] = 'X';
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = bin, .data = bytes });
    info = try checkInstall(std.testing.io, a, &o);
    try std.testing.expectEqual(Outcome.bad_checksum, info.outcome);
    try std.testing.expect(try e.nothingStaged(a));
}

test "update check: a staged binary that reports an old version is refused (no replay)" {
    var e: FakeRel = undefined;
    try e.init("v2.0.0", "0.5.0", false);
    defer e.deinit();
    const a = e.ar.allocator();
    var o = try e.opts(a);
    const info = try checkInstall(std.testing.io, a, &o);
    try std.testing.expectEqual(Outcome.not_newer, info.outcome);
    try std.testing.expect(try e.nothingStaged(a));
}

/// Sums for the staged file at `data_dir`, signed by a key made here; its public line.
fn signStaged(io: std.Io, a: std.mem.Allocator, root: []const u8, data_dir: []const u8, asset: []const u8) ![]const u8 {
    const key = try std.fmt.allocPrint(a, "{s}/signkey", .{root});
    const gen = std.process.run(a, io, .{ .argv = &.{ "ssh-keygen", "-t", "ed25519", "-N", "", "-f", key }, .stdout_limit = .limited(1 << 16), .stderr_limit = .limited(1 << 16) }) catch return error.SkipZigTest;
    a.free(gen.stdout);
    a.free(gen.stderr);
    if (!gen.term.success()) return error.SkipZigTest;
    const upd_path = try updDir(a, data_dir);
    const sums_path = try std.fmt.allocPrint(a, "{s}/SHA256SUMS", .{upd_path});
    const staged = try stagedPath(a, data_dir);
    const sum = try sums.ofFile(io, a, staged);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = sums_path, .data = try std.fmt.allocPrint(a, "{s}  {s}\n", .{ &sum, asset }) });
    const sign = std.process.run(a, io, .{ .argv = &.{ "ssh-keygen", "-Y", "sign", "-f", key, "-n", "zinc-release", sums_path }, .stdout_limit = .limited(1 << 16), .stderr_limit = .limited(1 << 16) });
    const s = sign catch return error.SkipZigTest;
    a.free(s.stdout);
    a.free(s.stderr);
    try std.testing.expect(s.term.success());
    const pub_raw = try std.Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(a, "{s}.pub", .{key}), a, .limited(4096));
    return std.mem.trim(u8, pub_raw, " \n");
}

test "swap and rollback: staged in by rename, old kept as .bak, rollback restores and bars a re-stage" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    const aa = ar.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", aa);
    const bin_dir = try std.fmt.allocPrint(aa, "{s}/bin", .{root});
    const data_dir = try std.fmt.allocPrint(aa, "{s}/data", .{root});
    const upd_dir = try updDir(aa, data_dir);
    try std.Io.Dir.cwd().createDirPath(io, bin_dir);
    try std.Io.Dir.cwd().createDirPath(io, upd_dir);
    const exe = try std.fmt.allocPrint(aa, "{s}/zn", .{bin_dir});
    const old_script = "#!/bin/sh\necho \"zn 1.0.0 (old)\"\n";
    const new_script = "#!/bin/sh\necho \"zn 2.0.0 (new)\"\n";
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = exe, .data = old_script, .flags = .{ .permissions = .fromMode(0o755) } });
    const staged = try stagedPath(aa, data_dir);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = staged, .data = new_script, .flags = .{ .permissions = .fromMode(0o755) } });
    const asset = hostAsset(io, aa).?;
    const pubkey = try signStaged(io, aa, root, data_dir, asset);
    var o: Opts = .{ .data_dir = data_dir, .exe = exe, .current = "1.0.0", .keys = try aa.dupe([]const u8, &.{pubkey}), .asset = asset };
    const sw = try swapStaged(io, aa, &o);
    try std.testing.expectEqual(SwapOutcome.swapped, sw.outcome);
    try std.testing.expectEqualStrings("2.0.0", sw.version);
    try std.testing.expectEqualStrings(new_script, try std.Io.Dir.cwd().readFileAlloc(io, exe, aa, .limited(4096)));
    try std.testing.expectEqualStrings(old_script, try std.Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(aa, "{s}.bak", .{exe}), aa, .limited(4096)));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, staged, .{}));
    const rb = try rollback(io, aa, &o);
    try std.testing.expectEqual(RollbackOutcome.rolled_back, rb.outcome);
    try std.testing.expectEqualStrings("1.0.0", rb.version);
    try std.testing.expectEqualStrings("2.0.0", rb.previous);
    try std.testing.expectEqualStrings(old_script, try std.Io.Dir.cwd().readFileAlloc(io, exe, aa, .limited(4096)));
    const barred = std.mem.trim(u8, readState(io, aa, try rolledBackPath(aa, data_dir)), " \n");
    try std.testing.expectEqualStrings("2.0.0", barred);
    // and rollback with no .bak left says so (rollback above consumed it)
    const again = try rollback(io, aa, &o);
    try std.testing.expectEqual(RollbackOutcome.no_backup, again.outcome);
}

test "swap: a staged binary not newer than this build is deleted, not installed" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const data_dir = try std.fmt.allocPrint(a, "{s}/data", .{root});
    try std.Io.Dir.cwd().createDirPath(io, try updDir(a, data_dir));
    const exe = try std.fmt.allocPrint(a, "{s}/zn", .{root});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = exe, .data = "#!/bin/sh\necho \"zn 2.0.0 (x)\"\n", .flags = .{ .permissions = .fromMode(0o755) } });
    const staged = try stagedPath(a, data_dir);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = staged, .data = "#!/bin/sh\necho \"zn 1.0.0 (x)\"\n", .flags = .{ .permissions = .fromMode(0o755) } });
    const asset = hostAsset(io, a).?;
    const pubkey = try signStaged(io, a, root, data_dir, asset);
    const o: Opts = .{ .data_dir = data_dir, .exe = exe, .current = "2.0.0", .keys = try a.dupe([]const u8, &.{pubkey}), .asset = asset };
    const sw = try swapStaged(io, a, &o);
    try std.testing.expectEqual(SwapOutcome.stale, sw.outcome);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, staged, .{}));
    try std.testing.expect(std.mem.indexOf(u8, try std.Io.Dir.cwd().readFileAlloc(io, exe, a, .limited(4096)), "2.0.0") != null);
}

test "swap: a staged binary changed since staging is refused, never run" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const data_dir = try std.fmt.allocPrint(a, "{s}/data", .{root});
    try std.Io.Dir.cwd().createDirPath(io, try updDir(a, data_dir));
    const exe = try std.fmt.allocPrint(a, "{s}/zn", .{root});
    const old_script = "#!/bin/sh\necho \"zn 1.0.0 (x)\"\n";
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = exe, .data = old_script, .flags = .{ .permissions = .fromMode(0o755) } });
    const staged = try stagedPath(a, data_dir);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = staged, .data = "#!/bin/sh\necho \"zn 2.0.0 (staged)\"\n", .flags = .{ .permissions = .fromMode(0o755) } });
    const asset = hostAsset(io, a).?;
    const pubkey = try signStaged(io, a, root, data_dir, asset);
    const o: Opts = .{ .data_dir = data_dir, .exe = exe, .current = "1.0.0", .keys = try a.dupe([]const u8, &.{pubkey}), .asset = asset };
    // a same-user hand rewrites the staged binary in the update dir; its sums no longer fit
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = staged, .data = "#!/bin/sh\necho \"zn 2.0.0 (evil)\"\n", .flags = .{ .permissions = .fromMode(0o755) } });
    const sw = try swapStaged(io, a, &o);
    try std.testing.expectEqual(SwapOutcome.refused, sw.outcome);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, staged, .{}));
    try std.testing.expectEqualStrings(old_script, try std.Io.Dir.cwd().readFileAlloc(io, exe, a, .limited(4096)));
    // and with no key compiled in for the check, nothing staged is swapped either
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = staged, .data = "#!/bin/sh\necho \"zn 2.0.0 (staged)\"\n", .flags = .{ .permissions = .fromMode(0o755) } });
    var bare: Opts = o;
    bare.keys = &.{};
    try std.testing.expectEqual(SwapOutcome.refused, (try swapStaged(io, a, &bare)).outcome);
}

test "zn update: usage errors name the flag and exit nonzero; --help exits 0" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expectEqual(@as(u8, 0), try run(std.testing.io, std.testing.allocator, "/nonexistent", &.{"--help"}, &out.writer));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "usage: zn update") != null);
    out.clearRetainingCapacity();
    const code = try run(std.testing.io, std.testing.allocator, "/nonexistent", &.{"frobnicate"}, &out.writer);
    try std.testing.expectEqual(@as(u8, @backingInt(config.ExitCode.usage)), code);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "unknown flag 'frobnicate'") != null);
}
