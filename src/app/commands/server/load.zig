const std = @import("std");
const vmem = @import("../../../operating_systems/vmem.zig");
const libc = @import("../../../operating_systems/pc.zig").c;
const config = @import("../../../config.zig");
const engine = @import("../../../engine/models/qwen4/model.zig");
pub const Format = engine.qmat.Format;
const mount = @import("../../../model_files/packages/mount.zig");
const ple = @import("../../../engine/engram/ple.zig");
const ple_file = @import("../../../engine/engram/ple_file.zig");
const rowq = @import("../../../model_files/quantization/formats/rowq.zig");
const cgroup = @import("../../../operating_systems/linux/cgroup.zig");
const resid = @import("../../../operating_systems/resid.zig");
const psi = @import("../../../engine/memory_planner/psi.zig");

pub fn readFirst(io: std.Io, alloc: std.mem.Allocator, dir: []const u8, names: []const []const u8) ?[]u8 {
    for (names) |n| {
        const path = std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, n }) catch return null;
        if (std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(256 * 1024 * 1024))) |raw| return raw else |_| {}
    }
    return null;
}

/// The model `--model` defaults to: the package `zn pull` installs (models/zir), if there is
/// one, else the raw checkpoint (models/raw).
/// "Qwen3.6-35B" from ".../models--org--Qwen3.6-35B/snapshots/<hash>", else the last directory.
pub fn modelName(dir: []const u8) []const u8 {
    const d = std.mem.trimEnd(u8, dir, "/");
    var it = std.mem.splitScalar(u8, d, '/');
    while (it.next()) |part| if (std.mem.startsWith(u8, part, "models--")) return part[(std.mem.lastIndexOf(u8, part, "--") orelse 0) + 2 ..];
    return d[(std.mem.lastIndexOfScalar(u8, d, '/') orelse return d) + 1 ..];
}

pub fn defaultModelDir(io: std.Io, arena: std.mem.Allocator, home: []const u8) ![]const u8 {
    const data = config.dataDirName(io, home);
    const pkg = try std.fmt.allocPrint(arena, "{s}/{s}/models/zir", .{ home, data });
    if (mount.isPackage(io, pkg)) return pkg;
    return std.fmt.allocPrint(arena, "{s}/{s}/models/raw", .{ home, data });
}

/// The weights in `dir`: a ZIR package (it has a manifest.json) or a safetensors directory.
pub fn open(io: std.Io, gpa: std.mem.Allocator, dir: []const u8) !engine.Checkpoint {
    return if (mount.isPackage(io, dir)) mount.open(io, gpa, dir) else engine.Checkpoint.openDir(io, gpa, dir);
}

/// Whether `ckpt` came from a package (no BF16 routed experts).
pub fn isPackage(ckpt: *const engine.Checkpoint) bool {
    return ckpt.experts != null;
}

/// The first of `names` (config.json, tokenizer.json, ...): a package's file entry, or the
/// file in `dir`.
pub fn modelFile(io: std.Io, alloc: std.mem.Allocator, dir: []const u8, ckpt: *const engine.Checkpoint, names: []const []const u8) ?[]const u8 {
    if (!isPackage(ckpt)) return readFirst(io, alloc, dir, names);
    for (names) |n| if (ckpt.files.get(n)) |b| return b;
    return null;
}

/// For commands that read the BF16 experts (quant, calib, mtp-accept).
pub fn needRaw(ckpt: *const engine.Checkpoint, what: []const u8, out: *std.Io.Writer) !void {
    if (ckpt.absent.len > 0) {
        try out.print("zn {s}: needs every file of the checkpoint; {d} {s} not there, the first is '{s}'\n", .{ what, ckpt.absent.len, if (ckpt.absent.len == 1) "is" else "are", ckpt.absent[0] });
        return error.NeedsRawCheckpoint;
    }
    if (!isPackage(ckpt)) return;
    try out.print("zn {s}: needs the raw checkpoint (BF16 experts), not a ZIR package\n", .{what});
    return error.NeedsRawCheckpoint;
}

/// Open the checkpoint in `dir` and build the model; on failure says why on `out`.
/// A missing model points at `zn pull` (the ready-made package), not only at `zn setup`.
pub fn model(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, dir: []const u8, ckpt: *engine.Checkpoint, out: *std.Io.Writer) !engine.Model {
    ckpt.* = open(io, gpa, dir) catch |e| {
        const absent = !mount.isPackage(io, dir);
        if (absent and e == error.FileNotFound) try @import("../../setup/friendly.zig").explain(out, e, "", dir) else try out.print("zn: cannot open the model in '{s}' ({s}) {s}\n", .{ dir, @errorName(e), engine.diag.last });
        return e;
    };
    errdefer ckpt.deinit();
    const cfg = modelFile(io, arena, dir, ckpt, &.{"config.json"}) orelse {
        try out.print("zn: no config.json in '{s}'\n", .{dir});
        return error.FileNotFound;
    };
    var m = engine.Model.init(gpa, ckpt, cfg) catch |e| {
        try out.print("zn: cannot load the model: {s} ({s})\n", .{ @errorName(e), engine.diag.last });
        return e;
    };
    errdefer m.deinit();
    engine.trunk_cache.source = ckpt; // after init: a failed load leaves no pointer to the freed checkpoint
    try pleSetup(io, arena, ckpt, &m, out);
    const former = @import("../make_models/former.zig");
    if (isPackage(ckpt) and former.isPackage(io, gpa, dir)) try out.writeAll(former.line ++ "\n");
    if (isPackage(ckpt)) for ([_][]const u8{ "vision", "mtp" }) |c| {
        if (!mount.present(ckpt, c)) try out.print("zn: the package has no {s} component\n", .{c});
    };
    return m;
}

/// Where the n-gram rows come from and how they are kept: an extract, ZINC_PLE_CODEC,
/// the row cache and read-ahead threads.
pub fn pleSetup(io: std.Io, arena: std.mem.Allocator, ckpt: *engine.Checkpoint, m: *engine.Model, out: *std.Io.Writer) !void {
    try pleParts(arena, ckpt, m);
    try pleExtract(io, arena, ckpt, m, out);
    try pleCodecEnv(m, out);
    try pleCache(io, m, out);
}

/// ZINC_PLE_CODEC=q8|q8g128|q4 (q8 is q8g32): BF16 PLE rows go through that codec as read,
/// the values a package with those tables gives (so zn kld can compare without one).
fn pleCodecEnv(m: *engine.Model, out: *std.Io.Writer) !void {
    const v = std.mem.span(libc.getenv("ZINC_PLE_CODEC") orelse return);
    if (v.len == 0 or std.mem.eql(u8, v, "bf16")) return;
    const codec = rowq.Codec.parse(v) orelse {
        try out.print("zn: ZINC_PLE_CODEC={s}: use q8, q4 or bf16\n", .{v});
        return error.InvalidArgument;
    };
    for (m.layers) |*l| if (l.ple) |*p| {
        if (p.tables.len != 0 and p.tables[0].codec == codec) continue; // already (an extract)
        ple.setRecode(p, codec) catch |e| {
            try out.print("zn: ZINC_PLE_CODEC: {s} (a package's PLE tables are used as they are)\n", .{@errorName(e)});
            if (e == error.HasTables) continue; // coded tables stay as they are
            return e;
        };
        try out.print("zn: PLE rows re-encoded as {s} when read (ZINC_PLE_CODEC)\n", .{@tagName(codec)});
    };
}

/// Set before loading by commands that need the exact PLE rows (references, calibration):
/// with ZINC_PLE_CODEC unset they take the BF16 extract, not the q8 one.
pub var ple_exact = false;

/// The extracts to look for, best first: ZINC_PLE_CODEC's codec (else q8g32), then BF16
/// (re-encoded as read when a codec was asked for). ZINC_PLE_CODEC=bf16: BF16 only.
pub fn extractCodecs(buf: *[2]?rowq.Codec, env: []const u8) []const ?rowq.Codec {
    buf.* = .{ if (env.len == 0) (if (ple_exact) null else .q8g32) else rowq.Codec.parse(env), null };
    return if (buf[0] == null) buf[1..] else buf;
}

/// Where `zn ple-extract` writes: ~/.zinc/cache/ple.
pub fn pleDir(io: std.Io, a: std.mem.Allocator) ![]const u8 {
    const home = @import("../../../config.zig").homeDir();
    return std.fmt.allocPrint(a, "{s}/{s}/cache/ple", .{ home, config.dataDirName(io, home) });
}

/// Read the n-gram rows from an uncompressed extract (`zn ple-extract`) when there is one
/// for these rows (extractCodecs).
fn pleExtract(io: std.Io, arena: std.mem.Allocator, ckpt: *engine.Checkpoint, m: *engine.Model, out: *std.Io.Writer) !void {
    var buf: [2]?rowq.Codec = undefined;
    const codecs = extractCodecs(&buf, std.mem.span(libc.getenv("ZINC_PLE_CODEC") orelse ""));
    const dir = pleDir(io, arena) catch return;
    std.Io.Dir.cwd().access(io, dir, .{}) catch return; // (the fingerprint reads 16 rows)
    for (m.layers) |*l| if (l.ple) |*p| for (codecs) |codec| {
        if (p.tables.len != 0) break;
        const want = ple_file.header(p, codec);
        const path = try ple_file.path(arena, dir, want.fingerprint, codec);
        std.Io.Dir.cwd().access(io, path, .{}) catch continue;
        const bytes = ckpt.mapFile(io, path) catch |e| {
            try out.print("zn: cannot map PLE extract '{s}' ({s}); reading the checkpoint\n", .{ path, @errorName(e) });
            continue;
        };
        ple_file.use(m.arena.allocator(), p, bytes, want) catch |e| {
            try out.print("zn: PLE extract '{s}' does not fit ({s}); reading the checkpoint\n", .{ path, @errorName(e) });
            continue;
        };
        try out.print("zn: PLE rows from {s}{s}\n", .{ path, if (p.tables.len != 0 and p.tables[0].hot.len != 0) " (hot rows BF16)" else "" });
        p.file = try arena.dupeSentinel(u8, path, 0);
        break;
    };
}

/// A package's row tables: where each lies in its shards, for direct reads.
fn pleParts(arena: std.mem.Allocator, ckpt: *const engine.Checkpoint, m: *engine.Model) !void {
    if (!isPackage(ckpt)) return;
    for (m.layers) |*l| if (l.ple) |*p| {
        const parts = try arena.alloc(@import("../../../engine/engram/ple_direct.zig").Part, p.tables.len);
        for (parts, p.tables) |*x, t| {
            const f = ckpt.fileOf(t.data) orelse break;
            x.* = .{ .path = f.path, .off = f.off };
        } else p.parts = parts;
    };
}

/// Bytes of row cache for each of `layers` PLE layers sharing `mb` MiB.
pub fn perLayerCache(mb: usize, layers: usize) usize {
    return (mb << 20) / @max(1, layers);
}

/// ZINC_PLE_CACHE_MB (default 8% of total RAM, max 4 GiB, 512 MB if unknown; 0: off) of
/// n-gram rows kept in RAM, and decode's read-ahead threads.
fn pleCache(io: std.Io, m: *engine.Model, out: *std.Io.Writer) !void {
    var mb: usize = 512;
    if (libc.getenv("ZINC_PLE_CACHE_MB")) |v| {
        mb = std.fmt.parseInt(usize, std.mem.span(v), 10) catch {
            try out.print("zn: ZINC_PLE_CACHE_MB={s}: not a number\n", .{v});
            return error.InvalidArgument;
        };
    } else if (engine.ram_budget.effective() != null) {
        mb = try plePlanned(out);
    } else {
        const total = totalRam(io);
        if (total == 0) {
            try out.writeAll("zn: PLE row cache 512 MB (MemTotal unknown)\n");
        } else {
            mb = @min(4096, (total / 100 * 8) >> 20);
            try out.print("zn: PLE row cache {d} MB (8% of {d} GB RAM, max 4096)\n", .{ mb, total >> 30 });
        }
    }
    if (mb == 0) return;
    var n_ple: usize = 0;
    for (m.layers) |*l| n_ple += @intFromBool(l.ple != null);
    const per = perLayerCache(mb, n_ple); // the budget is for all PLE layers together
    for (m.layers) |*l| if (l.ple) |*p| try ple.attachCache(io, &m.cfg, p, per);
    for (m.layers) |*l| if (l.ple) |*p| if (p.direct) |d| {
        const pr = @import("../../../operating_systems/dio.zig").probe(d.files[0], d.files[0].size, 256, 16) catch break;
        try out.print("zn: PLE rows read directly{s} (4 KiB random reads {d:.0} MB/s, p99 {d:.0} us; ZINC_PLE_IO=mmap maps them)\n", .{ if (!d.files[0].direct) " (buffered: no O_DIRECT here)" else if (d.files[0].leaky) " (this filesystem caches direct reads, e.g. compressed btrfs: pages dropped after each read)" else "", pr.mb_s, pr.p99_us });
        if (pr.slow()) try out.writeAll("zn: WARNING: slow drive for PLE rows: with RAM to spare, a larger ZINC_PLE_CACHE_MB keeps more of them in memory\n");
        break;
    };
}

/// The experts file to use: `flag` if given ("none" means the original BF16 experts),
/// else ~/.zinc/models/experts.q4x when it exists.
pub fn expertsPath(io: std.Io, arena: std.mem.Allocator, flag: ?[]const u8) ?[]const u8 {
    if (flag) |f| return if (std.mem.eql(u8, f, "none")) null else f;
    const home = config.homeDir();
    const p = std.fmt.allocPrint(arena, "{s}/{s}/models/experts.q4x", .{ home, config.dataDirName(io, home) }) catch return null;
    std.Io.Dir.cwd().access(io, p, .{}) catch return null;
    return p;
}

/// Attach the experts: the file `flag` names, else a package's own, else
/// ~/.zinc/models/experts.q4x if it exists. Null: the BF16 experts stay ("none"; a package
/// has none, so it refuses that).
pub fn useExperts(io: std.Io, arena: std.mem.Allocator, ckpt: *engine.Checkpoint, m: *engine.Model, flag: ?[]const u8, out: *std.Io.Writer) !?[]const u8 {
    const saved_ram = engine.placement.ram_free;
    defer engine.placement.ram_free = saved_ram;
    if (engine.placement.ram_free == null) engine.placement.ram_free = nonZero(availableRam(io));
    if (ckpt.experts) |e| {
        const f = flag orelse return try attach(io, ckpt, m, e.bytes, "the package", out);
        if (std.mem.eql(u8, f, "none")) {
            try out.writeAll("zn: a ZIR package has no BF16 experts (--experts none needs the raw checkpoint)\n");
            return error.NoBf16Experts;
        }
        return try experts(io, ckpt, m, f, out);
    }
    const path = expertsPath(io, arena, flag);
    if (ckpt.absent.len > 0) try absentExperts(ckpt.absent, flag, path, out);
    return try experts(io, ckpt, m, path orelse return null, out);
}

/// Files of the checkpoint that hold only routed experts are missing: fine with an experts file, but zn cannot compare
/// it with weights it does not have, so only one the user names will do (the default file may be another model's).
pub fn absentExperts(absent: []const []const u8, flag: ?[]const u8, path: ?[]const u8, out: *std.Io.Writer) !void {
    const n = absent.len;
    const of = if (n == 1) "file of the model is not there. It holds" else "files of the model are not there. They hold";
    if (path == null) {
        try out.print("zn: {d} {s} only routed experts: name an experts file with --experts FILE, or download what is missing (the first is '{s}')\n", .{ n, of, absent[0] });
        return error.ExpertsMissing;
    }
    if (flag == null) {
        try out.print("zn: {d} {s} only routed experts, so an experts file can replace what is missing (the first is '{s}'), but zn cannot check that '{s}' was made from this model. If it was, name it: --experts '{s}'\n", .{ n, of, absent[0], path.?, path.? });
        return error.ExpertsUnchecked;
    }
    try out.print("zn: {d} {s} only routed experts, which come from '{s}'; zn cannot check that it was made from this model\n", .{ n, of, path.? });
}

/// Map an experts file from `zn quant` and use it for every layer.
/// Returns the file's bytes (its header identifies it, e.g. for cache keys).
pub fn experts(io: std.Io, ckpt: *engine.Checkpoint, m: *engine.Model, path: []const u8, out: *std.Io.Writer) ![]const u8 {
    const mapped = ckpt.mapFileExperts(io, path) catch |e| {
        try out.print("zn: cannot open experts file '{s}' ({s})\n", .{ path, @errorName(e) });
        return e;
    };
    const bytes = try attach(io, ckpt, m, mapped, path, out);
    try useQch(io, ckpt, m, path, mapped, out);
    return bytes;
}

/// Map several bitplane experts files (`list`, comma-separated) and build every layer's
/// experts in memory from the formats `plan_spec` asks for (engine.bpx.attachMix). No file
/// is written. Mapped only: no lock, RAM copy, tier or correction head. Returns the first
/// file's bytes (its header identifies the mix's base).
pub fn mixExperts(io: std.Io, arena: std.mem.Allocator, ckpt: *engine.Checkpoint, m: *engine.Model, list: []const u8, plan_spec: []const u8, out: *std.Io.Writer) ![]const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    var total: usize = 0;
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |path| {
        const mapped = ckpt.mapFileExperts(io, path) catch |e| {
            try out.print("zn: cannot open experts file '{s}' ({s})\n", .{ path, @errorName(e) });
            return e;
        };
        try files.append(arena, mapped);
        total += mapped.len;
    }
    const want = try plan(io, arena, plan_spec, m.layers.len, m.cfg.num_experts, out);
    engine.bpx.attachMix(m, files.items, want) catch |e| {
        try out.print("zn: cannot mix experts from '{s}': {s}\n", .{ list, engine.diag.last });
        return e;
    };
    m.qch = null;
    engine.placement.experts_file = total;
    experts_mode = "mapped";
    experts_bytes = &.{};
    engine.warm.fully_resident = false;
    @import("../../../engine/memory_planner/mem.zig").probe.set(.experts, expertsHeld);
    try out.print("zn: experts mixed from {d} files ({s}), {d:.2} GiB mapped in all\n", .{ files.items.len, list, @as(f64, @floatFromInt(total)) / (1 << 30) });
    try out.print("zn: experts residency: {s}\n", .{experts_mode});
    try out.print("\n{s}\n\n", .{engine.placement.not_resident});
    return files.items[0];
}

/// qch-train sets it: the experts' own outputs, without a correction head.
pub var qch_off = false;

/// The correction head `<experts>.qch` (model_files/quantization/fitting/qch.zig) beside the experts, when present.
/// Loaded whenever present (except qch-train's qch_off): ZINC_QCH is read per forward
/// (qch.zig enabled()), so kld paired mode can flip it between candidates.
fn useQch(io: std.Io, ckpt: *engine.Checkpoint, m: *engine.Model, path: []const u8, xbytes: []const u8, out: *std.Io.Writer) !void {
    m.qch = null;
    if (qch_off) return;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const qp = std.fmt.bufPrint(&buf, "{s}.qch", .{path}) catch return;
    std.Io.Dir.cwd().access(io, qp, .{}) catch return;
    const b = ckpt.mapFile(io, qp) catch |e| {
        try out.print("zn: cannot open '{s}' ({s})\n", .{ qp, @errorName(e) });
        return e;
    };
    m.qch = try parseHead(@alignCast(b), m.cfg.hidden_size, xbytes, qp, out) orelse return;
    try out.print("zn: correction head from {s}: rank {d}{s}{s}\n", .{ qp, m.qch.?.r, if (m.qch.?.act) ", SiLU" else "", if (engine.qch_mod.enabled()) "" else " (ZINC_QCH=0: off)" });
}

/// The head in `b` for these experts. Null (with a note) when it was made for other experts
/// (stale after a re-quantize) or when ZINC_QCH=0 asks to run without it; a damaged file is an error.
pub fn parseHead(b: []align(4) const u8, hidden: usize, xbytes: []const u8, qp: []const u8, out: *std.Io.Writer) !?engine.qch_mod.Qch {
    return engine.qch_mod.parse(b, hidden, engine.qch_mod.filePrint(xbytes)) catch |e| {
        if (e == error.QchOtherExperts or !engine.qch_mod.enabled()) {
            try out.print("zn: '{s}' is not a correction head for these experts ({s}); ignoring it (remove it to silence this)\n", .{ qp, @errorName(e) });
            return null;
        }
        try out.print("zn: '{s}' is damaged ({s}); remove it or set ZINC_QCH=0\n", .{ qp, @errorName(e) });
        return e;
    };
}

/// Where the last attached experts live: none, locked, cgroup (a floor), ram (copied) or
/// mapped (zn bench model).
pub var experts_mode: []const u8 = "none";
pub var experts_bytes: []const u8 = &.{};

/// The ledger's `experts` row (mem.zig): the RAM tier's resident part (a whole copy has
/// tiers too), what a copy without them has moved, or locked file pages (not anonymous).
pub fn expertsHeld() @import("../../../engine/memory_planner/mem.zig").Held {
    const w = engine.warm;
    const copying = w.busy(); // (a background copy: done_bytes have moved so far)
    const moved = w.done_bytes.load(.acquire);
    if (engine.xtier.current) |t| {
        const r = t.resident.load(.acquire);
        if (t.paged != null) return .{ .bytes = r, .anon = false, .note = "pages of the model file" };
        return .{ .bytes = if (copying) @min(r, moved) else r, .note = "RAM tier" };
    }
    if (std.mem.eql(u8, experts_mode, "ram")) return .{ .bytes = if (copying) moved else experts_bytes.len, .note = "copied" };
    if (std.mem.eql(u8, experts_mode, "locked")) return .{ .bytes = experts_bytes.len, .anon = false, .note = "locked file pages" };
    return .{ .bytes = 0, .anon = false, .note = "file-mapped: the page cache" };
}

/// serve and chat set it: the experts copy into RAM (or fault in under their lock) after
/// startup, in the background (engine/experts/loading/warm.zig); until then they are read from the file.
/// ZINC_WARM=0 copies them before serving, as other commands do.
pub var background = false;

/// Lock or copy `mapped` into RAM, then point every layer at it.
fn attach(io: std.Io, ckpt: *engine.Checkpoint, m: *engine.Model, mapped: []const u8, path: []const u8, out: *std.Io.Writer) ![]const u8 {
    engine.placement.experts_file = mapped.len;
    try ramBudget(m, mapped.len, out, true);
    // A package's windowed experts (mount.zig): the plan is now known, so hand
    // back whatever page past the budget a stray touch faulted in. Nothing is
    // read or copied here; uncapped (no --ram), the window stays demand-faulted.
    if (ckpt.experts_window) |w| {
        var cw = w;
        if (engine.ram_budget.current) |b| cw.budget = @intCast(b.experts);
        mount.capResident(cw);
    }
    const partial = if (engine.ram_budget.current) |b| b.experts < mapped.len else false; // no lock or floor over the budget
    const bg = background and builtinLinux() and !envIs("ZINC_WARM", "0");
    // (a chip that shares the RAM holds the experts itself: a locked or copied set would be a second one)
    const shares = engine.placement_shared.chip != null and !envIs("ZINC_EXPERTS_RAM", "1");
    // (Linux: what would leave little RAM free stays file pages, which the kernel can take back)
    const room = !builtinLinux() or engine.ram_budget.mayHold(availableRam(io) -| doubtfulRam(io), mapped.len);
    if (!room and !partial and !shares) try out.print("zn: experts not locked: {d:.1} GiB of RAM to count on, and 4 GiB are to stay free beside them\n", .{@as(f64, @floatFromInt(availableRam(io) -| doubtfulRam(io))) / (1 << 30)});
    const locked = room and !partial and !shares and try lockExperts(mapped, out);
    const floored = room and !locked and !partial and !shares and bg and try floorHere(mapped.len, out);
    const ram = mayCopy(room, envIs("ZINC_EXPERTS_RAM", "1")) and !locked and !floored and !shares and wantRam(io, mapped.len, out);
    const later = ram and bg;
    const bytes = if (ram and !later) toRam(ckpt, mapped, out) catch mapped else mapped;
    if (bg and (locked or floored)) engine.warm.plan(mapped, if (floored) .charge else .populate);
    if (later) {
        engine.warm.plan(mapped, .copy);
        try out.writeAll("zn: experts copy to RAM in the background once serving starts\n");
    }
    experts_mode = if (locked) "locked" else if (floored) "cgroup" else if (later or bytes.ptr != mapped.ptr) "ram" else "mapped";
    engine.warm.fully_resident = !std.mem.eql(u8, experts_mode, "mapped");
    experts_bytes = bytes;
    @import("../../../engine/memory_planner/mem.zig").probe.set(.experts, expertsHeld);
    try out.print("zn: experts residency: {s}\n", .{if (shares) "chip" else experts_mode});
    // (on a Mac file pages are the plan, not a fallback: load_tier says what stays)
    if (shares) try out.writeAll("zn: the graphics chip uses the PC's memory: it holds the experts, and there is no copy beside it\n");
    if (std.mem.eql(u8, experts_mode, "mapped") and !onMac() and !shares) try out.print("\n{s}\n\n", .{engine.placement.not_resident});
    if (bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "Q4ZB")) {
        engine.bpx.attach(m, bytes) catch |e| {
            try out.print("zn: cannot use '{s}': {s}\n", .{ path, engine.diag.last });
            return e;
        };
        if (bg or engine.ram_budget.current != null) try @import("load_tier.zig").setup(io, m, bytes, out);
        const ver = std.mem.readInt(u32, bytes[4..8], .little);
        const kern = @import("../../../engine/hardware/cpu/kern.zig");
        try bitplaneLine(out, path, ver, bytes.len, kern.label(kern.active()));
        for ([_]engine.bpx.Kind{ .tcq3, .tcq3r, .tcq4 }) |k| try slowLine(out, k, layersWith(m, k), m.layers.len, kern.active());
        return bytes;
    }
    const l = engine.xfile.attach(m, bytes) catch |e| {
        try out.print("zn: cannot use '{s}': {s}\n", .{ path, engine.diag.last });
        return e;
    };
    try out.print("zn: experts from {s}: gate_up {s}, down {s}, {d:.2} GiB\n", .{ path, name(l.gate_up), name(l.down), @as(f64, @floatFromInt(bytes.len)) / (1 << 30) });
    return bytes;
}

/// "t" (ternary), "2", "3" or "4", optionally "/128" for the group size.
pub fn parseFormat(s: []const u8) ?Format {
    var it = std.mem.splitScalar(u8, s, '/');
    const w = it.first();
    var f: Format = if (std.mem.eql(u8, w, "t")) .{ .bits = 2, .levels = 3 } else blk: {
        const b = std.fmt.parseInt(u8, w, 10) catch return null;
        if (b < 2 or b > 4) return null;
        break :blk .{ .bits = b, .levels = @as(u8, 1) << @intCast(b) };
    };
    if (it.next()) |g| {
        f.group = std.fmt.parseInt(u16, g, 10) catch return null;
        if (it.next() != null) return null; // "4/128/junk" is not a format
    }
    return if (f.valid()) f else null;
}

/// Per-layer bitplane formats: a `zn alloc` plan file, or "GU,DN" for every layer.
pub fn plan(io: std.Io, arena: std.mem.Allocator, spec: []const u8, layers: usize, n_experts: usize, out: *std.Io.Writer) !engine.bpx.Plan {
    const text = std.Io.Dir.cwd().readFileAlloc(io, spec, arena, .limited(1 << 20)) catch spec;
    return engine.xalloc.parsePlan(arena, text, layers, n_experts) catch |e| {
        try out.print("zn: '{s}' is neither a plan for {d} layers nor GU,DN (bp2|bp3|q4|q8|tcq3|q6|q8s)\n", .{ spec, layers });
        return e;
    };
}

pub fn name(f: Format) []const u8 {
    return switch (f.levels) {
        3 => "ternary",
        4 => "2-bit",
        8 => "3-bit",
        else => "4-bit",
    };
}

/// The bitplane experts line, naming the kernel family actually dispatched (kern.label).
pub fn bitplaneLine(out: *std.Io.Writer, path: []const u8, ver: u32, len: usize, kernels: []const u8) !void {
    const fmt = if (ver == 4) "per-expert formats" else if (ver == 3) "per-layer formats (tcq3)" else if (ver == 2) "per-layer formats" else "gate_up 3-bit, down 4-bit";
    try out.print("zn: experts from {s}: bitplane ({s}, {s} kernels), {d:.2} GiB\n", .{ path, fmt, kernels, @as(f64, @floatFromInt(len)) / (1 << 30) });
}

/// Layers with a matrix of kind k.
fn layersWith(m: *const engine.Model, k: engine.bpx.Kind) usize {
    var n: usize = 0;
    for (m.layers) |l| if (l.moe.bp) |b| for (b.gu, b.dn) |g, d| if (g.kind == k or d.kind == k) {
        n += 1;
        break;
    };
    return n;
}

/// A trellis kind this CPU's table has no kernel for (kern.slowKind): those layers run the oracle there.
pub fn slowLine(out: *std.Io.Writer, k: engine.bpx.Kind, n: usize, layers: usize, t: *const @import("../../../engine/hardware/cpu/kern.zig").Table) !void {
    const kern = @import("../../../engine/hardware/cpu/kern.zig");
    if (n == 0 or !kern.slowKind(t, k)) return;
    try out.print("zn: WARNING: {d} of {d} expert layers are {t}, which has no {s} kernel: they run on the scalar path (slow)\n", .{ n, layers, k, kern.label(t) });
}

/// When the lock fails: copy the experts into anonymous memory (2 MB pages where the kernel has
/// them) and drop the file's page cache. File pages get unmapped and dropped under memory
/// pressure, thousands of refaults a token; hot anonymous pages stay (decode 4-8 -> 12-23
/// tok/s on the loaded desktop, 6 s at startup). ZINC_EXPERTS_RAM=0 keeps the file mapping,
/// =1 copies even on a small machine; by default as placement.zig plans: when available RAM
/// (cgroup limit included) plus some swap (ramSlack) holds the file + 2 GB. Unlike a lock or
/// a cgroup floor, the copy can itself be swapped out under extreme pressure.
/// The whole mapping goes to `ckpt`, which unmaps it with the file mappings.
fn toRam(ckpt: *engine.Checkpoint, file: []const u8, out: *std.Io.Writer) ![]const u8 {
    const huge = 2 << 20;
    const len = std.mem.alignForward(usize, file.len, huge);
    const raw = try vmem.mmap(null, len + huge, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    errdefer vmem.munmap(raw);
    const base = std.mem.alignForward(usize, @intFromPtr(raw.ptr), huge);
    const dst: [*]align(huge) u8 = @ptrFromInt(base);
    @import("../../../operating_systems/os.zig").adviseLinux(dst, len, "HUGEPAGE");
    vmem.madvise(@ptrCast(@alignCast(@constCast(file.ptr))), file.len, vmem.MADV.SEQUENTIAL) catch {};
    const t0 = monoSecs();
    // 8 threads take 64 MB chunks in turn: parallel faults keep the disk busy
    const Copy = struct {
        fn run(src: []const u8, d: [*]u8, first: usize, step: usize) void {
            const chunk = 64 << 20;
            var off = first * chunk;
            while (off < src.len) : (off += step * chunk) {
                const n = @min(chunk, src.len - off);
                @memcpy(d[off..][0..n], src[off..][0..n]);
                // the copied part of the file's page cache is no longer needed
                vmem.madvise(@ptrCast(@alignCast(@constCast(src.ptr + off))), n, 21) catch {}; // MADV_PAGEOUT
            }
        }
    };
    const nt = 8;
    var ts: [nt]?std.Thread = @splat(null);
    for (&ts, 0..) |*t, i| t.* = std.Thread.spawn(.{}, Copy.run, .{ file, dst, i, nt }) catch blk: {
        Copy.run(file, dst, i, nt);
        break :blk null;
    };
    for (ts) |t| if (t) |th| th.join();
    try out.print("zn: experts copied to RAM on 2 MB pages in {d:.1}s\n", .{monoSecs() - t0});
    try ckpt.mappings.append(ckpt.arena.allocator(), raw); // last: nothing fails after it
    return dst[0..file.len];
}

/// `--ram` / `--lite`: split the budget for an experts file of `len` bytes and say how
/// (with the context it holds for `m`'s KV, when the model is known).
pub fn ramBudget(m: ?*const engine.Model, len: usize, out: *std.Io.Writer, say: bool) !void {
    const n = engine.ram_budget.effective() orelse return;
    var z = engine.placement.qwen4;
    z.experts_file = len;
    const b = engine.ram_budget.split(z, n, engine.placement.want.ctx, .{}) catch {
        try engine.ram_budget.refusal(z, n, .{}, out);
        return error.RamBudgetTooSmall;
    };
    engine.ram_budget.current = b;
    if (say) try engine.ram_budget.format(b, if (m) |mm| engine.kv_room.budgetFit(mm) else null, out);
}

/// The trunk is in VRAM and its host copy released (gpu_opt.setup): re-split the
/// budget without it so the freed bytes go to the experts share — now the tier
/// (mapped tiers only; a copied set is whole already, setBudget would demote it)
/// and the KV fit (kv_room.budgetFit reads `current`). Prints the new line.
pub fn trunkReleased(out: *std.Io.Writer, m: *const engine.Model) !void {
    if (engine.placement_shared.chip != null) return; // (its trunk is in the same RAM)
    if (!builtinLinux()) return; // Mat.dontNeed is Linux/mmap only: no pages freed elsewhere
    const rb = engine.ram_budget;
    const old = rb.current orelse return;
    var z = engine.placement.qwen4;
    z.experts_file = old.experts_file;
    const b = rb.split(z, old.total, engine.placement.want.ctx, .{ .trunk_on_gpu = true }) catch return;
    if (b.fixed == old.fixed) return;
    rb.current = b;
    if (std.mem.eql(u8, experts_mode, "mapped")) {
        if (engine.xtier.current) |t| if (b.experts > old.experts) t.setBudget(b.experts);
        try rb.format(b, engine.kv_room.budgetFit(m), out);
    }
}

/// The PLE tables moved to mapped VRAM (ple_vram.zig), until deinit (before the GPU's).
pub const PleVram = struct {
    held: std.ArrayList(engine.ple_vram.Held) = .empty,
    embed: ?engine.ple_vram.Embed = null, // the token embedding rows, moved with them
    gpa: std.mem.Allocator,

    pub fn deinit(v: *PleVram) void {
        if (v.embed) |*e| e.deinit();
        for (v.held.items) |*h| h.deinit();
        v.held.deinit(v.gpa);
    }
};

/// After the weights and the device step have their VRAM (it takes what is spare). A table
/// that does not go stays a mapped file, as without it.
pub fn pleVram(gpa: std.mem.Allocator, io: std.Io, pool: *engine.Pool, m: *engine.Model, gpu: ?*engine.Gpu, out: *std.Io.Writer) !PleVram {
    var v: PleVram = .{ .gpa = gpa };
    errdefer v.deinit();
    const g = gpu orelse return v;
    if (!engine.ple_vram.wanted()) return v;
    for (m.layers) |*l| if (l.ple) |*p| {
        try v.held.ensureUnusedCapacity(gpa, 1);
        const t0 = std.Io.Timestamp.now(io, .awake).nanoseconds;
        const h = engine.ple_vram.move(gpa, io, pool, &m.cfg, p, g.freeVram()) catch |e| {
            try out.print("zn: PLE rows stay in the file ({s} moving them to VRAM)\n", .{@errorName(e)});
            continue;
        } orelse {
            try out.print("zn: PLE rows stay in the file (not row-encoded, no row cache, or under {d} GiB of VRAM would be left)\n", .{engine.ple_vram.spare >> 30});
            continue;
        };
        v.held.appendAssumeCapacity(h);
        const s = @as(f64, @floatFromInt(std.Io.Timestamp.now(io, .awake).nanoseconds - t0)) / 1e9;
        try out.print("zn: PLE rows in VRAM: {d:.2} GiB in {d:.1} s\n", .{ @as(f64, @floatFromInt(h.bytes)) / (1 << 30), s });
    };
    v.embed = engine.ple_vram.moveEmbed(pool, m, g.freeVram()) catch |e| blk: {
        try out.print("zn: token embeddings stay in the file ({s} moving them to VRAM)\n", .{@errorName(e)});
        break :blk null;
    };
    if (v.embed) |e| try out.print("zn: token embeddings in VRAM: {d:.2} GiB\n", .{@as(f64, @floatFromInt(e.was.data.len)) / (1 << 30)});
    try out.flush();
    return v;
}

/// `--ram`'s PLE share in MB. serve attaches the experts first: their file's plan stays;
/// gen and chat come here first and plan for the usual file (attach plans again).
pub fn plePlanned(out: *std.Io.Writer) !usize {
    if (engine.ram_budget.current == null) try ramBudget(null, engine.placement.qwen4.experts_file, out, false);
    return engine.ram_budget.current.?.ple >> 20;
}


/// Whether the plan copies an experts file of `len` bytes into RAM (else it says why).
fn wantRam(io: std.Io, len: usize, out: *std.Io.Writer) bool {
    if (onMac()) return envIs("ZINC_EXPERTS_RAM", "1"); // a copy is memory macOS can only swap
    if (pagedTier()) return false;
    // (an anonymous copy cannot be taken back: the kernel has killed for 13 GiB of it)
    if (builtinLinux() and !envIs("ZINC_EXPERTS_RAM", "1")) return false;
    if (engine.ram_budget.current) |b| return b.experts >= len;
    var z = std.mem.zeroes(engine.placement.Sizes);
    z.experts_file = len;
    const avail = availableRam(io);
    engine.placement.ram_slack = ramSlack(io, avail);
    if (engine.placement.plan(z, null, avail, engine.placement.want.fromEnv()).experts_ram) return true;
    if (libc.getenv("ZINC_EXPERTS_RAM") == null) out.print("zn: experts stay file-mapped: {d:.1} GiB of RAM available (ZINC_EXPERTS_RAM=1 copies anyway)\n", .{@as(f64, @floatFromInt(avail)) / (1 << 30)}) catch {};
    return false;
}

/// min(SwapFree, MemTotal/8): cold pages of other programs the copy may push to swap. None
/// when a cgroup limit is what caps `avail`.
fn ramSlack(io: std.Io, avail: u64) u64 {
    var buf: [8192]u8 = undefined;
    const m = psi.meminfo(std.Io.Dir.cwd().readFile(io, "/proc/meminfo", &buf) catch return 0) orelse return 0;
    return slackOf(m, avail);
}

pub fn slackOf(m: psi.Mem, avail: u64) u64 {
    if (avail + engine.warm.pendingBytes() + (256 << 20) < m.avail) return 0; // (two reads apart)
    return @min(m.swap_free, m.total / 8);
}

/// Our cgroup, when its floor (memory.min/low) keeps the experts (serve, chat).
pub var floor_cg: ?cgroup.Cg = null;
pub var floor_bytes: u64 = 0;

/// Set our cgroup's floor if the route says so: writable, zn alone in it, the ancestors
/// grant it (a `zn service` unit with MemoryMin=, or the scope main.zig re-ran us in).
fn floorHere(len: usize, out: *std.Io.Writer) !bool {
    if (!builtinLinux() or libc.getenv("ZINC_NO_FLOOR") != null) return false;
    const g = cgroup.Cg.self("") orelse return false;
    var f: resid.Facts = .{ .need = resid.need(len) };
    resid.here(&g, &f);
    if (resid.route(f) != .floor_here or !g.setFloor(f.need)) return false;
    floor_cg = g;
    floor_bytes = f.need;
    try out.print("zn: experts kept in RAM by a cgroup floor: memory.min {d:.1} GiB on {s}\n", .{ @as(f64, @floatFromInt(f.need)) / (1 << 30), g.path() });
    return true;
}

pub fn builtinLinux() bool {
    return @import("builtin").os.tag == .linux;
}

fn onMac() bool {
    return @import("../../../operating_systems/os.zig").darwin;
}

/// ZINC_XTIER=paged: a Mac's tier (load_tier.zig), which needs the experts file-mapped.
fn pagedTier() bool {
    return builtinLinux() and envIs("ZINC_XTIER", "paged");
}

fn envIs(key: [*:0]const u8, v: []const u8) bool {
    return std.mem.eql(u8, std.mem.span(libc.getenv(key) orelse return false), v);
}

fn nonZero(x: u64) ?u64 {
    return if (x == 0) null else x;
}

/// MemAvailable, capped by the cgroup v2 headroom of our cgroup and its ancestors; 0 if unknown.
pub fn availableRam(io: std.Io) u64 {
    if (@import("../../../operating_systems/os.zig").macMem()) |m| return m.avail -| engine.warm.pendingBytes();
    const cwd = std.Io.Dir.cwd();
    var buf: [8192]u8 = undefined;
    var avail = parseMemAvailable(cwd.readFile(io, "/proc/meminfo", &buf) catch return 0) orelse return 0;
    avail -|= engine.warm.pendingBytes(); // the background experts copy will take it
    // at most what our cgroup and every ancestor still allow (each level's memory.max is
    // enforced; reclaimable page cache counted free, as MemAvailable counts it)
    return engine.kv_room.capped(avail, "");
}

/// The part of MemAvailable not to lock or copy experts into (psi.Mem.doubtful); 0 if unknown.
fn doubtfulRam(io: std.Io) u64 {
    var buf: [8192]u8 = undefined;
    const text = std.Io.Dir.cwd().readFile(io, "/proc/meminfo", &buf) catch return 0;
    return (psi.meminfo(text) orelse return 0).doubtful();
}

/// A copy of the experts needs the room a lock needs, or ZINC_EXPERTS_RAM=1: asking for a copy
/// never gets the pages locked or floored.
fn mayCopy(room: bool, asked: bool) bool {
    return room or asked;
}

test "mayCopy: ZINC_EXPERTS_RAM=1 passes the room check for the copy only" {
    try std.testing.expect(mayCopy(false, true));
    try std.testing.expect(!mayCopy(false, false));
    try std.testing.expect(mayCopy(true, false));
}

/// MemTotal from /proc/meminfo; 0 if unknown.
fn totalRam(io: std.Io) u64 {
    var buf: [8192]u8 = undefined;
    const text = std.Io.Dir.cwd().readFile(io, "/proc/meminfo", &buf) catch return 0;
    return parseMeminfo(text, "MemTotal:") orelse 0;
}

/// Bytes from the "MemAvailable: N kB" line of /proc/meminfo.
pub fn parseMemAvailable(text: []const u8) ?u64 {
    return parseMeminfo(text, "MemAvailable:");
}

/// Bytes from the `key` ("Name: N kB") line of /proc/meminfo.
fn parseMeminfo(text: []const u8, key: []const u8) ?u64 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        if (!std.mem.startsWith(u8, l, key)) continue;
        var it = std.mem.tokenizeScalar(u8, l[key.len..], ' ');
        const kb = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null;
        return std.math.mul(u64, kb, 1024) catch null;
    }
    return null;
}

fn monoSecs() f64 {
    return @as(f64, @floatFromInt(engine.Gpu.now())) / 1e9;
}

/// Lock the experts in RAM as they are first touched (mlock2 MLOCK_ONFAULT), so under memory
/// pressure the kernel swaps other programs instead of evicting experts mid-token.
/// ZINC_NO_MLOCK=1 skips it.
fn lockExperts(bytes: []const u8, out: *std.Io.Writer) !bool {
    // Windows has no memlock limit to opt in with: ZINC_MLOCK=1 asks for VirtualLock
    if (@import("builtin").os.tag == .windows) {
        if (libc.getenv("ZINC_MLOCK") == null) return false;
        const ok = @import("../../../operating_systems/windows/win_mem.zig").lock(@constCast(bytes.ptr), bytes.len);
        try out.writeAll(if (ok) "zn: experts locked in RAM (VirtualLock)\n" else "zn: experts not locked (VirtualLock refused)\n");
        try out.flush();
        return ok;
    }
    if (@import("builtin").os.tag != .linux or libc.getenv("ZINC_NO_MLOCK") != null) return false;
    const MLOCK_ONFAULT = 1;
    const rc = std.os.linux.syscall3(.mlock2, @intFromPtr(bytes.ptr), bytes.len, MLOCK_ONFAULT);
    if (std.os.linux.errno(rc) == .SUCCESS) {
        try out.writeAll("zn: experts locked in RAM as they load\n");
        try out.flush();
        return true;
    }
    try out.print("zn: experts not locked ({s}: memlock limit; raising it is optional, see `zn doctor`)\n", .{@tagName(std.os.linux.errno(rc))});
    try out.flush();
    return false;
}

test {
    _ = @import("load_test.zig");
}
