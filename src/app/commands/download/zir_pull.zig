//! `zn pull [REPO|URL]` of a ZIR package (docs/23 stage 3). `zn pull --run` (the raw
//! checkpoint) and `zn pull --mtp` stay as they were.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const zir = @import("../../../model_files/packages/zir.zig");
const config = @import("../../../config.zig");
const diag = @import("../../../engine/hardware/diag.zig");
const preflight = @import("../../setup/preflight.zig");
const former = @import("../make_models/former.zig");

/// The package repository used by `zn pull` and `zn setup` (docs/23). The former default's
/// is former.zig's, with its lite package.
pub const official_repo = "Zinc-Inference-Runtime/Zinc-Qwen4-35B-A3B-normal";

/// A package variant offered for publication (docs/23, "Published variants"). `bytes`
/// and `min_ram_gib` are modelled from the checkpoint headers and the measured macpkg
/// (lite without its optional MTP slot: 27.12 GiB); the build's own manifest is exact.
pub const PublishedVariant = struct {
    name: []const u8,
    path: []const u8,
    ple_codec: []const u8,
    vision: bool,
    mtp: bool,
    bytes: u64,
    min_ram_gib: f64,
};

const experts_bytes: u64 = 13_925_093_376; // the shared experts file
const ple_default_bytes: u64 = 21_986_780_764; // 160,003,584 rows q8g32 (136 B) + hot rows

/// What `official_repo` holds. No lite package of this model is published.
pub const published_variants = [_]PublishedVariant{
    .{ .name = "default", .path = "default", .ple_codec = "q8g32", .vision = true, .mtp = true, .bytes = 42_299_571_422, .min_ram_gib = zir.pull.minRamGib(experts_bytes, ple_default_bytes) },
};

const usage =
    \\usage: zn pull [REPO|URL] [--revision REV] [--from DIR] [--out DIR] [--variant NAME]
    \\               [--no-vision] [--no-mtp] [--jobs N] [--allow-unsigned] [--allow-older]
    \\  a ZIR package from Hugging Face (owner/name), a URL or a mirror directory; resumable,
    \\  every shard checked against the signed manifest. Default --out ~/.zinc/models/zir.
    \\  The default is Qwen's Qwen4-35B-A3B (42 GB). A folder keeps the model it has until you
    \\  name another one. The former default, with its refusals removed:
    \\    zn pull Zinc-Inference-Runtime/Zinc-Qwen4-35B-A3B
    \\  --variant lite, where a repository has it: 31 GB, the n-gram table in 4 bits, no vision.
    \\  zn pull --run: the raw BF16 checkpoint instead; zn pull --mtp: the MTP head only;
    \\  zn pull --drafter: DSpine2, which makes an NVIDIA card write faster (1.1 GB, by Tencent).
    \\
;

/// Whether these `zn pull` arguments ask for a package rather than the raw checkpoint.
pub fn wanted(args: []const []const u8) bool {
    if (args.len == 0) return official_repo.len > 0;
    for (args) |a| {
        if (std.mem.eql(u8, a, "--run") or std.mem.eql(u8, a, "--repo") or std.mem.eql(u8, a, "--mtp") or std.mem.eql(u8, a, "--drafter")) return false;
    }
    return true;
}

pub fn run(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer) !u8 {
    const home = @import("../../../config.zig").homeDir();
    var named: ?[]const u8 = null;
    var rev: []const u8 = "main";
    var from: ?[]const u8 = null;
    var o: zir.pull.Options = .{ .dest = try std.fmt.allocPrint(arena, "{s}/{s}/models/zir", .{ home, config.dataDirName(io, home) }), .source = undefined, .log = out };
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--no-vision")) o.no_vision = true else if (std.mem.eql(u8, a, "--no-mtp")) o.no_mtp = true else if (std.mem.eql(u8, a, "--allow-unsigned")) o.allow_unsigned = true else if (std.mem.eql(u8, a, "--allow-older")) o.allow_older = true else if (!std.mem.startsWith(u8, a, "--")) named = a else {
            if (i + 1 >= args.len) return badFlag(out, a);
            i += 1;
            const v = args[i];
            if (std.mem.eql(u8, a, "--revision")) rev = v else if (std.mem.eql(u8, a, "--from")) from = v else if (std.mem.eql(u8, a, "--out")) o.dest = v else if (std.mem.eql(u8, a, "--variant")) o.variant = v else if (std.mem.eql(u8, a, "--jobs")) {
                o.jobs = std.math.clamp(std.fmt.parseInt(usize, v, 10) catch return bad(out), 1, 16);
            } else return badFlag(out, a);
        }
    }
    const repo = named orelse former.pick(io, gpa, o.dest);
    if (from) |d| o.source = .{ .dir = d } else {
        if (repo.len == 0) {
            try out.writeAll("zn pull: no package repository is published yet; name one (owner/name or a URL), or `zn pull --run` for the raw checkpoint\n");
            return @backingInt(config.ExitCode.usage);
        }
        o.source = .{ .url = zir.pull.baseUrl(arena, repo, rev) catch return bad(out) };
        if (std.c.getenv("HF_TOKEN")) |t| o.fetch.token = std.mem.span(t);
    }
    const old = from == null and std.mem.eql(u8, repo, former.repo);
    // its packages are numbered apart: going back to it by name is no older package
    if (old and !former.isPackage(io, gpa, o.dest)) o.allow_older = true;
    if (old and named == null) try out.writeAll("zn pull: this folder holds the former default; going on with it.\n" ++ former.line ++ "\n");
    o.keys_file = try zir.trust.keptFile(io, arena);
    o.ram_gib = preflight.probeTotalRamGib(io);
    try out.print("zn pull: {s} -> {s}\n", .{ if (from) |d| d else o.source.url, o.dest });
    try out.flush();
    @import("../../setup/card_ready.zig").start(io, gpa);
    // a Mac drafts with the small head: that alone, if it can be had (small_pull.zig)
    if (comptime @import("../../../operating_systems/os.zig").darwin) if (from == null and !o.no_mtp and o.variant == null and (old or std.mem.eql(u8, repo, official_repo)) and std.mem.eql(u8, rev, "main")) {
        const data = try std.fmt.allocPrint(arena, "{s}/{s}", .{ home, config.dataDirName(io, home) });
        o.small_mtp = try @import("small_pull.zig").instead(io, arena, .{}, home, data, o.dest, out);
    };
    o.note = if (from == null) repo else "-";
    const r = zir.pull.run(io, gpa, &o) catch |e| {
        const gone = e == error.HttpStatus and (std.mem.endsWith(u8, diag.last, "HTTP 401") or std.mem.endsWith(u8, diag.last, "HTTP 404"));
        if (gone) try out.print("\nzn pull: there is no such package on Hugging Face, or it is private ({s}). `zn pull` alone takes the default one.\n", .{diag.last}) else if (e == error.BadSource) try out.print("\nzn pull: that is not a Zinc package: {s}\n", .{diag.last}) else try out.print("\nzn pull: {s}: {s}\n", .{ @errorName(e), diag.last });
        if (e == error.Unsigned) try out.writeAll("  (a local or test package: --allow-unsigned)\n");
        if (o.variant != null and e == error.BadSource and std.mem.eql(u8, repo, official_repo)) try out.writeAll("  the former default has a lite package: zn pull " ++ former.repo ++ " --variant lite\n");
        try out.flush();
        return @backingInt(config.ExitCode.pack_invalid);
    };
    std.Io.Dir.cwd().deleteFile(io, try std.fmt.allocPrint(arena, "{s}/" ++ former.marker, .{o.dest})) catch {};
    try out.print("zn pull: done: {d} shards{s} in {s}{s}. Next: zinc (or zn serve --model {s})\n", .{ r.shards, if (r.variant()) |v| try std.fmt.allocPrint(arena, " (variant {s})", .{v}) else "", o.dest, if (r.absent > 0) " (optional parts left out)" else "", o.dest });
    try out.flush();
    return 0;
}

fn bad(out: *std.Io.Writer) !u8 {
    try out.writeAll(usage);
    try out.flush();
    return @backingInt(config.ExitCode.usage);
}

fn badFlag(out: *std.Io.Writer, flag: []const u8) !u8 {
    return @import("../cli_io.zig").badFlag(out, "pull", flag, usage);
}

test "zir_pull: --help prints usage and returns 0" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(@as(u8, 0), try run(std.testing.io, std.testing.allocator, arena.allocator(), &.{"--help"}, &out.writer));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "usage: zn pull ") != null);
}

test "pull arguments: package or raw checkpoint" {
    try std.testing.expect(wanted(&.{"owner/name"}));
    try std.testing.expect(wanted(&.{ "--from", "/mnt/mirror" }));
    try std.testing.expect(!wanted(&.{"--run"}));
    try std.testing.expect(!wanted(&.{ "--repo", "a/b", "--run" }));
    try std.testing.expectEqual(official_repo.len > 0, wanted(&.{}));
}
