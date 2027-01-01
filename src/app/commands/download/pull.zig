const std = @import("std");
const safetensors = @import("../../../model_files/packages/safetensors.zig");
const sums = @import("pull_sums.zig");
const former = @import("../make_models/former.zig");

pub const default_repo = @import("../../../config.zig").Model.repo_id;

/// Letters, digits, '.', '_', '-': the name goes inside a single-quoted shell word (curl).
pub fn isSafeShardName(name: []const u8) bool {
    if (name.len == 0 or name.len > 255) return false;
    if (std.mem.indexOf(u8, name, "..") != null) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "._-", c) == null) return false;
    return true;
}

/// Parse Hugging Face `model.safetensors.index.json` and return sorted unique shard filenames.
/// Rejects path traversal and absolute paths.
pub fn parseShardIndex(alloc: std.mem.Allocator, index_json: []const u8) ![][]u8 {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, index_json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidIndexJson;
    const wm = parsed.value.object.get("weight_map") orelse return error.InvalidIndexJson;
    if (wm != .object) return error.InvalidIndexJson;

    var seen = std.StringHashMap(void).init(alloc);
    defer seen.deinit();
    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |s| alloc.free(s);
        list.deinit(alloc);
    }

    var it = wm.object.iterator();
    while (it.next()) |entry| {
        const v = entry.value_ptr;
        if (v.* != .string) continue;
        if (!isSafeShardName(v.string)) return error.UnsafeShardPath;
        // a shard is a .safetensors file: never the config or tokenizer the pull also writes
        if (!std.mem.endsWith(u8, v.string, ".safetensors")) return error.UnsafeShardPath;
        if (!seen.contains(v.string)) {
            const dup = try alloc.dupe(u8, v.string);
            try seen.put(dup, {});
            try list.append(alloc, dup);
        }
    }

    std.mem.sort([]u8, list.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    if (list.items.len == 0) return error.InvalidIndexJson; // a pull of zero shards is not a pull
    return list.toOwnedSlice(alloc);
}

/// Repo ids and directories end up inside a single-quoted shell word.
fn isSafeRepo(repo: []const u8) bool {
    if (repo.len == 0 or std.mem.indexOf(u8, repo, "..") != null) return false;
    for (repo) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "._-/", c) == null) return false;
    }
    return true;
}

/// Where a Hugging Face repo's files are fetched from (`file` is appended).
pub fn baseUrl(a: std.mem.Allocator, repo: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "https://huggingface.co/{s}/resolve/main/", .{repo});
}

/// baseUrl at the commit `main` is now: a change over there in the middle of a pull does not
/// mix two versions. A server that names no commit is refused: an unpinned pull would
/// fetch whatever `main` holds at each file's moment, checksummed or not.
pub fn pinned(io: std.Io, a: std.mem.Allocator, repo: []const u8) ![]u8 {
    const base = try baseUrl(a, repo);
    defer a.free(base);
    const commit = (try sums.head(io, a, base, "config.json")).commit orelse return error.DownloadFailed;
    return at(a, base, commit);
}

fn at(a: std.mem.Allocator, base: []const u8, commit: ?[40]u8) ![]u8 {
    const c = commit orelse return a.dupe(u8, base);
    return std.fmt.allocPrint(a, "{s}{s}/", .{ base[0 .. base.len - "main/".len], c });
}

/// curl's argument list for `base` + `file` (no shell: cmd.exe would keep single quotes
/// literally). Bounds make a silent connection end after the stall time instead of hanging;
/// `extra` goes before the URL.
pub fn curlArgvFrom(a: std.mem.Allocator, extra: []const []const u8, base: []const u8, file: []const u8, dest: []const u8) ![]const []const u8 {
    var v: std.ArrayList([]const u8) = .empty;
    try v.appendSlice(a, &.{ "curl", "-fL", "--connect-timeout", "30", "--speed-limit", "1024", "--speed-time", "120" });
    try v.appendSlice(a, extra);
    try v.append(a, try std.fmt.allocPrint(a, "{s}{s}", .{ base, file }));
    try v.appendSlice(a, &.{ "-o", dest });
    return v.items;
}

/// Run `argv` (no shell) and wait; Ctrl-C stops the child, not zn (as system() did).
pub fn runArgv(io: std.Io, argv: []const []const u8) !std.process.Child.Term {
    var child = try std.process.spawn(io, .{ .argv = argv });
    if (@import("builtin").os.tag == .windows) return child.wait(io); // Ctrl+C reaches the child's console group
    const ign: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    var old: std.posix.Sigaction = undefined;
    std.posix.sigaction(.INT, &ign, &old);
    defer std.posix.sigaction(.INT, &old, null);
    return child.wait(io);
}

/// Run curl on `argv`; true when it exited 0 (a curl that cannot start is a failed download).
pub fn runCurl(io: std.Io, argv: []const []const u8) bool {
    const t = runArgv(io, argv) catch return false;
    return t == .exited and t.exited == 0;
}

fn curl(io: std.Io, alloc: std.mem.Allocator, base: []const u8, file: []const u8, dest: []const u8, extra: []const []const u8) !bool {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    return runCurl(io, try curlArgvFrom(arena.allocator(), extra, base, file, dest));
}

/// A shard is complete when its header parses and every tensor it lists fits in the file.
pub fn shardComplete(io: std.Io, alloc: std.mem.Allocator, path: []const u8) bool {
    var idx = safetensors.openIndex(io, alloc, path) catch return false;
    idx.deinit();
    return true;
}

/// Download the checkpoint into `dir`, each shard checked against the SHA-256 Hugging Face
/// names. Resumable; never deletes or overwrites a complete shard it did not fetch in this run.
pub fn executePull(io: std.Io, alloc: std.mem.Allocator, repo: []const u8, dir: []const u8, out: *std.Io.Writer) !void {
    if (!isSafeRepo(repo) or std.mem.indexOfScalar(u8, dir, '\'') != null) return error.UnsafeArgument;

    try out.print("zn pull: {s} -> {s}\n", .{ repo, dir });
    try out.flush();
    const base = try pinned(io, alloc, repo);
    defer alloc.free(base);
    // the real pull is strict: every file checked against what the server named for it
    try pullFromMode(io, alloc, base, dir, out, true);
}

/// How many transfers one shard gets before the pull gives up (each resumes where the last stopped).
pub const shard_tries = 5;

/// Whether `dir` has shards of a checkpoint that the index at `next` does not name, such as the
/// default before Qwen's own. Going on would replace its index and fetch a whole second model.
fn holdsAnother(io: std.Io, gpa: std.mem.Allocator, dir: []const u8, next: []const u8) !bool {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = std.Io.Dir.cwd();
    const raw = cwd.readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/model.safetensors.index.json", .{dir}), a, .limited(32 * 1024 * 1024)) catch return false;
    const old = parseShardIndex(a, raw) catch return false;
    const new = try parseShardIndex(a, try cwd.readFileAlloc(io, next, a, .limited(32 * 1024 * 1024)));
    for (old) |o| {
        for (new) |n| {
            if (std.mem.eql(u8, o, n)) break;
        } else {
            cwd.access(io, try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, o }), .{}) catch continue;
            return true;
        }
    }
    return false;
}

/// executePull's download, from any URL prefix (the tests serve a fake repo on loopback).
/// Lenient about servers that name no hashes (the loopback test server by default);
/// `executePull` uses the strict form, where a file with no named hash is refused.
pub fn pullFrom(io: std.Io, alloc: std.mem.Allocator, base: []const u8, dir: []const u8, out: *std.Io.Writer) !void {
    return pullFromMode(io, alloc, base, dir, out, false);
}

/// Strict pullFrom: for `zn pull` against Hugging Face itself.
pub fn pullFromChecked(io: std.Io, alloc: std.mem.Allocator, base: []const u8, dir: []const u8, out: *std.Io.Writer) !void {
    return pullFromMode(io, alloc, base, dir, out, true);
}

fn pullFromMode(io: std.Io, alloc: std.mem.Allocator, base: []const u8, dir: []const u8, out: *std.Io.Writer, strict: bool) !void {
    try std.Io.Dir.cwd().createDirPath(io, dir);
    // the index first, under another name: nothing is replaced before it is checked
    const idx_path = try std.fmt.allocPrint(alloc, "{s}/model.safetensors.index.json", .{dir});
    defer alloc.free(idx_path);
    const next = try std.fmt.allocPrint(alloc, "{s}.next", .{idx_path});
    defer alloc.free(next);
    defer std.Io.Dir.cwd().deleteFile(io, next) catch {};
    if (!try curl(io, alloc, base, "model.safetensors.index.json", next, &.{"-s"})) return error.DownloadFailed;
    if (strict) try verifiedHead(io, alloc, base, "model.safetensors.index.json", next);
    if (try holdsAnother(io, alloc, dir, next)) {
        try out.print("zn pull: {s} holds another model's checkpoint. Nothing was changed; give --out an empty folder.\n", .{dir});
        if (former.isCheckpoint(io, alloc, dir)) try out.print("  To finish or repair what is there, the former default:\n    zn pull --repo " ++ former.upstream ++ " --out '{s}' --run\n", .{dir});
        try out.flush();
        return error.OtherCheckpoint;
    }
    try std.Io.Dir.cwd().rename(next, std.Io.Dir.cwd(), idx_path, io);
    const cfg_path = try std.fmt.allocPrint(alloc, "{s}/config.json", .{dir});
    defer alloc.free(cfg_path);
    if (!try curl(io, alloc, base, "config.json", cfg_path, &.{"-s"})) return error.DownloadFailed;
    if (strict) try verifiedHead(io, alloc, base, "config.json", cfg_path);
    // not every repo has one
    const gen_dest = try std.fmt.allocPrint(alloc, "{s}/generation_config.json", .{dir});
    defer alloc.free(gen_dest);
    const gen_ok = try curl(io, alloc, base, "generation_config.json", gen_dest, &.{"-s"});
    if (strict and gen_ok) try verifiedHead(io, alloc, base, "generation_config.json", gen_dest);
    const tok_dest = try std.fmt.allocPrint(alloc, "{s}/tokenizer.json", .{dir});
    defer alloc.free(tok_dest);
    const tok_src: []const u8 = if (try curl(io, alloc, base, "tokenizer.json", tok_dest, &.{"-s"}))
        "tokenizer.json"
    else if (try curl(io, alloc, base, "tokenizer-compat/tokenizer.json", tok_dest, &.{"-s"}))
        "tokenizer-compat/tokenizer.json"
    else
        return error.DownloadFailed;
    if (strict) try verifiedHead(io, alloc, base, tok_src, tok_dest);

    const idx_raw = try std.Io.Dir.cwd().readFileAlloc(io, idx_path, alloc, .limited(32 * 1024 * 1024));
    defer alloc.free(idx_raw);
    const shards = try parseShardIndex(alloc, idx_raw);
    defer {
        for (shards) |s| alloc.free(s);
        alloc.free(shards);
    }

    var differ: usize = 0;
    for (shards, 0..) |sh, i| {
        const local = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, sh });
        defer alloc.free(local);
        const want = (try sums.head(io, alloc, base, sh)).sha256; // null: the server names none
        if (strict and want == null) {
            try out.print("  [{d}/{d}] {s}: the server names no checksum for it, so it cannot be checked; nothing was taken on trust\n", .{ i + 1, shards.len, sh });
            try out.flush();
            return error.DownloadFailed;
        }
        if (shardComplete(io, alloc, local)) {
            const good = want == null or sums.known(io, alloc, dir, sh, want.?) or try checked(io, alloc, dir, sh, local, want.?);
            if (good) {
                try out.print("  [{d}/{d}] {s}: already complete\n", .{ i + 1, shards.len, sh });
            } else {
                differ += 1;
                try out.print("  [{d}/{d}] {s}: not the file Hugging Face has now (damaged, or another version). Nothing was deleted: remove it and run this again to fetch it\n", .{ i + 1, shards.len, sh });
            }
            try out.flush();
            continue;
        }
        try out.print("  [{d}/{d}] {s}\n", .{ i + 1, shards.len, sh });
        try out.flush();
        // a dropped connection ends one transfer, not the pull: resume it, a few times
        var tries: usize = 0;
        while (!shardComplete(io, alloc, local)) : (tries += 1) {
            if (tries == shard_tries) return error.DownloadFailed;
            if (tries > 0) {
                try out.print("  [{d}/{d}] {s}: the transfer stopped, resuming\n", .{ i + 1, shards.len, sh });
                try out.flush();
            }
            const finished = try curl(io, alloc, base, sh, local, &.{ "-C", "-", "--progress-bar" });
            // a whole transfer that still has no valid header was corrupt before: fetch it afresh
            if (finished and !shardComplete(io, alloc, local)) {
                std.Io.Dir.cwd().deleteFile(io, local) catch {};
                _ = try curl(io, alloc, base, sh, local, &.{"--progress-bar"});
            }
        }
        if (want) |w| if (!try checked(io, alloc, dir, sh, local, w)) {
            // damaged, or begun by an earlier run from another version: afresh, once
            try out.print("  [{d}/{d}] {s}: the checksum is wrong, fetching it again\n", .{ i + 1, shards.len, sh });
            try out.flush();
            std.Io.Dir.cwd().deleteFile(io, local) catch {};
            if (!try curl(io, alloc, base, sh, local, &.{"--progress-bar"})) return error.DownloadFailed;
            if (!try checked(io, alloc, dir, sh, local, w)) {
                std.Io.Dir.cwd().deleteFile(io, local) catch {}; // else the next run finds it complete
                return error.WrongChecksum;
            }
        };
    }
    if (differ > 0) return error.ShardsDiffer;
    try out.print("zn pull: done. Next: zn serve --model {s}\n", .{dir});
    try out.flush();
}

/// Hash `local` and, when it is what `want` says, note it for the next run.
fn checked(io: std.Io, alloc: std.mem.Allocator, dir: []const u8, name: []const u8, local: []const u8, want: sums.Sum) !bool {
    const got = try sums.ofFile(io, alloc, local);
    if (!std.mem.eql(u8, &got, &want)) return false;
    try sums.add(io, alloc, dir, name, want);
    return true;
}

/// The file at `local` is what the server named for `name`: its SHA-256 when it sent
/// one (the large files), else its git blob hash (the small ones: config, tokenizer).
/// A server naming neither, or unreachable for the asking, fails the pull.
fn verifiedHead(io: std.Io, alloc: std.mem.Allocator, base: []const u8, name: []const u8, local: []const u8) !void {
    const h = sums.head(io, alloc, base, name) catch return error.DownloadFailed;
    if (h.sha256) |w| {
        const got = sums.ofFile(io, alloc, local) catch return error.DownloadFailed;
        if (!std.mem.eql(u8, &got, &w)) return error.WrongChecksum;
        return;
    }
    if (h.blob) |b| {
        if (!blobMatches(io, alloc, local, b)) return error.WrongChecksum;
        return;
    }
    return error.DownloadFailed;
}

/// Whether `local`'s git blob hash (SHA-1 of "blob <len>\0" + content) is `blob` (hex).
fn blobMatches(io: std.Io, alloc: std.mem.Allocator, local: []const u8, blob: [40]u8) bool {
    const data = std.Io.Dir.cwd().readFileAlloc(io, local, alloc, .limited(64 << 20)) catch return false;
    defer alloc.free(data);
    var h = std.crypto.hash.Sha1.init(.{});
    const head = std.fmt.allocPrint(alloc, "blob {d}\x00", .{data.len}) catch return false;
    defer alloc.free(head);
    h.update(head);
    h.update(data);
    const hex = std.fmt.bytesToHex(h.finalResult(), .lower);
    return std.mem.eql(u8, &hex, &blob);
}

/// What to type for `zn pull --run` with this repo and directory (flags only when not the defaults).
fn runLine(buf: []u8, repo: []const u8, dir: []const u8, default_dir: []const u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    try w.writeAll("zn pull");
    if (!std.mem.eql(u8, repo, default_repo)) try w.print(" --repo {s}", .{repo});
    if (!std.mem.eql(u8, dir, default_dir)) try w.print(" --out '{s}'", .{dir});
    try w.writeAll(" --run");
    return w.buffered();
}

pub fn printPullPlan(repo: []const u8, dir: []const u8, default_dir: []const u8, out: *std.Io.Writer) !void {
    var lb: [1024]u8 = undefined;
    const line = runLine(&lb, repo, dir, default_dir) catch "zn pull --run";
    try out.print(
        \\zn pull: would download https://huggingface.co/{s}
        \\  into {s}  (about 112 GB for the default model; resumable, nothing is deleted)
        \\
        \\Run it with:  {s}
        \\
    , .{ repo, dir, line });
    try out.flush();
}

test "parseShardIndex extracts sorted unique safetensors shards" {
    const alloc = std.testing.allocator;
    const idx =
        \\{"weight_map":{
        \\  "model.layers.1.norm.weight":"model-00002-of-00002.safetensors",
        \\  "model.embed_tokens.weight":"model-00001-of-00002.safetensors",
        \\  "model.layers.0.norm.weight":"model-00001-of-00002.safetensors"
        \\}}
    ;
    const shards = try parseShardIndex(alloc, idx);
    defer {
        for (shards) |s| alloc.free(s);
        alloc.free(shards);
    }
    try std.testing.expectEqual(@as(usize, 2), shards.len);
    try std.testing.expectEqualStrings("model-00001-of-00002.safetensors", shards[0]);
    try std.testing.expectEqualStrings("model-00002-of-00002.safetensors", shards[1]);

    // Security: path traversal & absolute shard names must be rejected
    try std.testing.expectError(error.UnsafeShardPath, parseShardIndex(alloc, "{\"weight_map\":{\"a\":\"../../etc/passwd\"}}"));
    try std.testing.expectError(error.UnsafeShardPath, parseShardIndex(alloc, "{\"weight_map\":{\"a\":\"/tmp/evil.safetensors\"}}"));
    // a quote would end the shell word curl's URL is in
    try std.testing.expectError(error.UnsafeShardPath, parseShardIndex(alloc, "{\"weight_map\":{\"a\":\"a'$(id)'.safetensors\"}}"));
}

test "the plan's run line keeps --repo and --out" {
    var b: [256]u8 = undefined;
    try std.testing.expectEqualStrings("zn pull --run", try runLine(&b, default_repo, "/d", "/d"));
    try std.testing.expectEqualStrings("zn pull --repo a/b --out '/x y' --run", try runLine(&b, "a/b", "/x y", "/d"));
}

test "an index with no shards, or a shard that is not .safetensors, is refused" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.InvalidIndexJson, parseShardIndex(alloc, "{\"weight_map\":{}}"));
    try std.testing.expectError(error.UnsafeShardPath, parseShardIndex(alloc, "{\"weight_map\":{\"a\":\"config.json\"}}"));
}

test "curl argv carries stall bounds and keeps odd paths as one argument" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const v = try curlArgvFrom(arena.allocator(), &.{ "-C", "-" }, try baseUrl(arena.allocator(), "a/b"), "f", "C:\\my dir\\it's");
    var n: usize = 0;
    for (v, 0..) |x, i| {
        if (std.mem.eql(u8, x, "--speed-time")) n += 1;
        if (std.mem.eql(u8, x, "--connect-timeout")) n += 1;
        try std.testing.expect(std.mem.indexOfScalar(u8, x, '\'') == null or i == v.len - 1);
    }
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("https://huggingface.co/a/b/resolve/main/f", v[v.len - 3]);
    try std.testing.expectEqualStrings("C:\\my dir\\it's", v[v.len - 1]);
}

test "runCurl is true only for exit 0 (no real download)" {
    const io = std.testing.io;
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    try std.testing.expect(runCurl(io, &.{"true"}));
    try std.testing.expect(!runCurl(io, &.{"false"}));
    try std.testing.expect(!runCurl(io, &.{"zn-no-such-curl"}));
}

test "repo ids that could break out of the shell quoting are rejected" {
    try std.testing.expect(isSafeRepo(default_repo));
    try std.testing.expect(!isSafeRepo("a/b'; rm -rf ~; '"));
    try std.testing.expect(!isSafeRepo("a/../b"));
    try std.testing.expect(!isSafeRepo(""));
}

test "a pull is pinned to the commit main is at" {
    const a = std.testing.allocator;
    const base = try baseUrl(a, "o/n");
    defer a.free(base);
    const p = try at(a, base, @splat('c'));
    defer a.free(p);
    try std.testing.expectEqualStrings("https://huggingface.co/o/n/resolve/cccccccccccccccccccccccccccccccccccccccc/", p);
    const none = try at(a, base, null);
    defer a.free(none);
    try std.testing.expectEqualStrings(base, none);
}

test {
    _ = @import("pull_test.zig");
    _ = @import("pull_sums.zig");
    _ = former;
}

test "shardComplete: a truncated or header-lying file is incomplete, the same file whole is not" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // a safetensors file of `n` F32 values with `payload` bytes behind its header
    const Case = struct { n: u8, payload: usize, whole: bool };
    for ([_]Case{ .{ .n = 2, .payload = 8, .whole = true }, .{ .n = 2, .payload = 7, .whole = false }, .{ .n = 99, .payload = 8, .whole = false } }) |x| {
        const hdr = try std.fmt.allocPrint(a, "{{\"a\":{{\"dtype\":\"F32\",\"shape\":[{d}],\"data_offsets\":[0,{d}]}}}}", .{ x.n, @as(u32, x.n) * 4 });
        var len: [8]u8 = undefined;
        std.mem.writeInt(u64, &len, hdr.len, .little);
        const data = try std.mem.concat(a, u8, &.{ &len, hdr, "12345678"[0..x.payload] });
        try tmp.dir.writeFile(io, .{ .sub_path = "shard", .data = data });
        const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/shard", .{tmp.sub_path});
        try std.testing.expectEqual(x.whole, shardComplete(io, gpa, path));
    }
    try std.testing.expect(!shardComplete(io, gpa, "no-such.safetensors"));
}
