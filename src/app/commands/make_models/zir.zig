//! `zn zir build|verify|sign|keygen|keys|publish`: make, check, sign and publish a package (docs/23).
const std = @import("std");
const shutdown = @import("../../../operating_systems/shutdown.zig");
const zir = @import("../../../model_files/packages/zir.zig");
const diag = @import("../../../engine/hardware/diag.zig");
const ExitCode = @import("../../../config.zig").ExitCode;

const usage =
    \\usage: zn zir build --model DIR --experts FILE --out DIR [--mtp FILE] [--mtp-vocab FILE]
    \\                     [--no-vision] [--ple-codec q8g32|q8g128|q4g32|bf16] [--ple-hot N|0]
    \\                     [--hot-text FILE] [--ple-q8] [--shard-mib N] [--repo ID] [--revision SHA]
    \\       zn zir verify [--allow-missing-optional] [--allow-unsigned] DIR
    \\       zn zir sign --key FILE [--release N] DIR
    \\       zn zir keygen FILE
    \\       zn zir keys --key ROOTFILE --serial N [--oldest N] [--out FILE] PUBLICKEY...
    \\       zn zir publish --repo ID [--variant NAME] [--private] [--yes] DIR
    \\  build: PLE q8g32 with 1% hot rows BF16 by default; --mtp FILE takes FILE.vocab, else
    \\  makes the draft vocabulary as gen does.
    \\  verify re-hashes every shard, checks the signature (manifest.json.sig) against the keys
    \\  zn trusts and writes the stamp loading checks. --allow-unsigned: a local build.
    \\  keygen writes a private key (0600; keep it out of any repository); sign signs DIR.
    \\  --release N: the package's number, one more than the last published; `zn pull` puts no
    \\  lower one over a higher one. It goes into the manifest, so verify DIR again after it.
    \\  publish prints the Hugging Face upload steps; --yes runs them with `hf`.
    \\
;

pub fn run(io: std.Io, gpa: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer) !u8 {
    if (args.len == 0) return bad(out);
    const rest = args[1..];
    if (std.mem.eql(u8, args[0], "build")) return build(io, gpa, rest, out);
    if (std.mem.eql(u8, args[0], "verify")) return verify(io, gpa, rest, out);
    if (std.mem.eql(u8, args[0], "sign")) return signCmd(io, gpa, rest, out);
    if (std.mem.eql(u8, args[0], "keygen")) return keygen(io, gpa, rest, out);
    if (std.mem.eql(u8, args[0], "keys")) return @import("zir_keys.zig").run(io, gpa, rest, out);
    if (std.mem.eql(u8, args[0], "publish")) return @import("zir_publish.zig").run(io, gpa, rest, out);
    return bad(out);
}

fn build(io: std.Io, gpa: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer) !u8 {
    var o: zir.build.Options = .{ .model_dir = "", .experts = "", .out_dir = "", .ple_rows = .q8g32, .ple_hot = zir.hot.auto, .make_vocab = true };
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--no-vision")) {
            o.vision = false;
            continue;
        }
        if (std.mem.eql(u8, a, "--ple-q8")) { // the old q8r64 tables
            o.ple_q8 = true;
            o.ple_rows = null;
            continue;
        }
        if (i + 1 >= args.len) return badFlag(out, a);
        i += 1;
        const v = args[i];
        if (std.mem.eql(u8, a, "--model")) o.model_dir = v else if (std.mem.eql(u8, a, "--experts")) o.experts = v else if (std.mem.eql(u8, a, "--out")) o.out_dir = v else if (std.mem.eql(u8, a, "--mtp")) o.mtp = v else if (std.mem.eql(u8, a, "--mtp-vocab")) o.mtp_vocab = v else if (std.mem.eql(u8, a, "--hot-text")) o.hot_text = v else if (std.mem.eql(u8, a, "--repo")) o.upstream_repo = v else if (std.mem.eql(u8, a, "--revision")) o.revision = v else if (std.mem.eql(u8, a, "--ple-codec")) {
            o.ple_rows = if (std.mem.eql(u8, v, "bf16")) null else std.meta.stringToEnum(zir.rowq.Codec, v) orelse return bad(out);
            if (o.ple_rows == null) o.ple_q8 = false; // bf16 means bf16, not the q8r64 an earlier --ple-q8 asked for
        } else if (std.mem.eql(u8, a, "--ple-hot")) {
            const n = std.fmt.parseInt(usize, v, 10) catch return bad(out);
            o.ple_hot = if (n == 0) null else n;
        } else if (std.mem.eql(u8, a, "--shard-mib")) {
            const n = std.fmt.parseInt(u64, v, 10) catch return bad(out);
            if (n == 0 or n > 1 << 20) return bad(out);
            o.shard_max = n << 20;
        } else return badFlag(out, a);
    }
    if (o.model_dir.len == 0 or o.experts.len == 0 or o.out_dir.len == 0) return bad(out);
    if (o.ple_rows == null) o.ple_hot = null;
    try out.print("zn zir build: {s} + {s} -> {s} (PLE {s}{s})\n", .{ o.model_dir, o.experts, o.out_dir, if (o.ple_rows) |r| @tagName(r) else if (o.ple_q8) "q8r64" else "bf16", if (o.ple_hot != null) ", hot rows BF16" else "" });
    try out.flush();
    try shutdown.install();
    defer shutdown.uninstall();
    const s = zir.build.build(io, gpa, &o, out) catch |e| {
        if (e == error.Interrupted) return e;
        return fail(out, "build", e);
    };
    for (zir.manifest.components, s.comp_bytes) |k, b| {
        if (b > 0) try out.print("  {s:<10} {d:>8.2} GiB\n", .{ k[0], gib(b) });
    }
    try out.print("{d} shards, {d:.2} GiB in {s}\nNext: zn zir verify --allow-unsigned {s} (before signing: once signed, verify needs the key built into zn)\n", .{ s.shards, gib(s.bytes), o.out_dir, o.out_dir });
    try out.flush();
    return 0;
}

fn verify(io: std.Io, gpa: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer) !u8 {
    var o: zir.verify.Options = .{};
    var allow_unsigned = false;
    var dir: ?[]const u8 = null;
    for (args) |a| {
        if (std.mem.eql(u8, a, "--allow-missing-optional")) o.allow_missing = true else if (std.mem.eql(u8, a, "--allow-unsigned")) allow_unsigned = true else if (dir == null and !std.mem.startsWith(u8, a, "--")) dir = a else return badFlag(out, a);
    }
    const d = dir orelse return bad(out);
    const signer = checkSig(io, gpa, d, allow_unsigned) catch |e| {
        // no earlier stamp may stay: mount loads on the stamp alone
        zir.stamp.remove(io, d) catch |x| return fail(out, "verify", x);
        return fail(out, "verify", e);
    };
    const r = zir.verify.verifyWith(io, gpa, d, o, out) catch |e| return fail(out, "verify", e);
    for (r.absent[0..r.n_absent]) |c| try out.print("  {s}: not installed (off)\n", .{c});
    if (signer) |k| try out.print("  signed by {x}\n", .{k}) else try out.writeAll("  unsigned (allowed)\n");
    try out.print("ok: {d} shards, {d:.2} GiB; manifest sha256 {s}\n", .{ r.shards, gib(r.bytes), &r.manifest_sha256 });
    try out.flush();
    return 0;
}

/// The package's signature against the keys that count now.
pub fn checkSig(io: std.Io, gpa: std.mem.Allocator, dir: []const u8, allow_unsigned: bool) !?[32]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const kept = try zir.trust.keptFile(io, arena.allocator());
    return checkSigBy(io, gpa, dir, allow_unsigned, zir.trust.built_in, &zir.trust.roots, kept);
}

/// checkSig with the built-in list, the root keys and the kept list named (tests use their own).
pub fn checkSigBy(io: std.Io, gpa: std.mem.Allocator, dir: []const u8, allow_unsigned: bool, base: zir.trust.List, roots: []const [32]u8, kept: ?[]const u8) !?[32]u8 {
    const raw = try readIn(io, gpa, dir, "manifest.json", zir.manifest.max_manifest);
    defer if (raw) |x| gpa.free(x);
    const sig = try readIn(io, gpa, dir, zir.sign.sig_name, 4096);
    defer if (sig) |x| gpa.free(x);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const list = try zir.trust.newest(io, a, base, roots, kept, null);
    const bytes = raw orelse return error.NoManifest;
    const signer = try zir.sign.require(bytes, sig, list.keys, allow_unsigned);
    if (signer != null and list.oldest > 0) {
        const p = try zir.manifest.parse(gpa, bytes);
        defer p.deinit();
        const n = p.value.release orelse 0;
        if (n < list.oldest) {
            diag.set("this package was withdrawn (release {d}, the oldest good one is {d})", .{ n, list.oldest });
            return error.Withdrawn;
        }
    }
    return signer;
}

pub fn readIn(io: std.Io, gpa: std.mem.Allocator, dir: []const u8, name: []const u8, max: usize) !?[]u8 {
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const p = try std.fmt.bufPrint(&pb, "{s}/{s}", .{ dir, name });
    return std.Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(max)) catch |e| switch (e) {
        error.FileNotFound => null,
        else => e,
    };
}

fn signCmd(io: std.Io, gpa: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer) !u8 {
    if ((args.len != 3 and args.len != 5) or !std.mem.eql(u8, args[0], "--key")) return bad(out);
    const dir = args[args.len - 1];
    const release: ?u32 = if (args.len == 5) blk: {
        if (!std.mem.eql(u8, args[2], "--release")) return badFlag(out, args[2]);
        break :blk std.fmt.parseInt(u32, args[3], 10) catch return bad(out);
    } else null;
    const kt = std.Io.Dir.cwd().readFileAlloc(io, args[1], gpa, .limited(4096)) catch |e| return fail(out, "sign", e);
    defer {
        std.crypto.secureZero(u8, kt);
        gpa.free(kt);
    }
    const kp = zir.sign.readKey(kt) catch |e| return fail(out, "sign", e);
    var pkg = zir.verify.open(io, gpa, dir) catch |e| return fail(out, "sign", e); // a valid manifest
    defer pkg.deinit();
    var numbered: ?[]u8 = null;
    defer if (numbered) |x| gpa.free(x);
    if (release) |n| numbered = withRelease(gpa, &pkg, n) catch |e| return fail(out, "sign", e);
    const s = try zir.sign.sign(gpa, kp, numbered orelse pkg.raw);
    defer gpa.free(s);
    var d = try std.Io.Dir.cwd().openDir(io, dir, .{});
    defer d.close(io);
    if (numbered) |x| {
        zir.stamp.remove(io, dir) catch |e| return fail(out, "sign", e); // it was for the manifest without the number
        try d.writeFile(io, .{ .sub_path = "manifest.json", .data = x });
    }
    try d.writeFile(io, .{ .sub_path = zir.sign.sig_name, .data = s });
    const pk = kp.public_key.toBytes();
    try out.print("signed {s}/manifest.json with key {x}\n", .{ dir, pk });
    const known = for (zir.sign.trusted) |k| {
        if (std.mem.eql(u8, &k, &pk)) break true;
    } else false;
    if (!known) try out.writeAll("note: this zn does not trust that key yet (add it to src/model_files/packages/sign.zig `trusted`)\n");
    if (release) |n| try out.print("release {d}. Next: zn zir verify {s}\n", .{ n, dir }) else if (pkg.manifest().release == null)
        try out.writeAll("note: no release number: once published, `zn pull` cannot tell it from an older package (--release N)\n");
    try out.flush();
    return 0;
}

/// The manifest's text with this release number. One this zn would not write the same way
/// (a newer zn's) is refused: fields it does not know would be lost.
fn withRelease(gpa: std.mem.Allocator, pkg: *const zir.verify.Package, n: u32) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(gpa);
    defer w.deinit();
    var m = pkg.manifest().*;
    try zir.manifest.write(&m, &w.writer);
    if (!std.mem.eql(u8, w.written(), pkg.raw)) {
        diag.set("this manifest was written by another zn: number it with that one", .{});
        return error.OtherWriter;
    }
    w.clearRetainingCapacity();
    m.release = n;
    try zir.manifest.write(&m, &w.writer);
    return w.toOwnedSlice();
}

fn keygen(io: std.Io, gpa: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer) !u8 {
    // a flag is never a file name (`zn zir keygen --help` once wrote a key named "--help")
    if (args.len != 1 or std.mem.startsWith(u8, args[0], "-")) return bad(out);
    const pk = zir.sign.keygen(io, gpa, args[0]) catch |e| {
        if (e == error.PathAlreadyExists) diag.set("'{s}' exists; keygen never overwrites a key", .{args[0]});
        return fail(out, "keygen", e);
    };
    try out.print(
        \\wrote the private key to {s} (mode 0600). Keep it offline and out of any repository.
        \\public key: {x}
        \\to trust it, add this line to `trusted` in src/model_files/packages/sign.zig:
        \\    .{{ {s} }},
        \\
    , .{ args[0], pk, zigBytes(&pk) });
    try out.flush();
    return 0;
}

fn zigBytes(pk: *const [32]u8) [32 * 6]u8 {
    var b: [32 * 6]u8 = undefined;
    for (pk, 0..) |x, i| _ = std.fmt.bufPrint(b[i * 6 ..][0..6], "0x{x:0>2}, ", .{x}) catch unreachable;
    return b;
}

fn gib(b: u64) f64 {
    return @as(f64, @floatFromInt(b)) / (1 << 30);
}

fn fail(out: *std.Io.Writer, what: []const u8, e: anyerror) !u8 {
    try out.print("\nzn zir {s}: {s}: {s}\n", .{ what, @errorName(e), diag.last });
    if (e == error.Unsigned) try out.writeAll("  (a local build: --allow-unsigned)\n");
    try out.flush();
    return @backingInt(ExitCode.pack_invalid);
}

fn bad(out: *std.Io.Writer) !u8 {
    try out.writeAll(usage);
    try out.flush();
    return @backingInt(ExitCode.usage);
}

fn badFlag(out: *std.Io.Writer, flag: []const u8) !u8 {
    return @import("../cli_io.zig").badFlag(out, "zir", flag, usage);
}

test "a failed verify removes the earlier stamp" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try tmp.dir.writeFile(io, .{ .sub_path = "verified.stamp", .data = "x" });
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var out: std.Io.Writer.Allocating = .init(a);
    try std.testing.expectEqual(@as(u8, @backingInt(ExitCode.pack_invalid)), try verify(io, std.testing.allocator, &.{dir}, &out.writer));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "verified.stamp", .{}));
}
