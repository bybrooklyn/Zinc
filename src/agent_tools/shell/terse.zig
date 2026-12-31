//! What nobody reads in the output of a command that went well (docs/29): lines that only say what is
//! being built or fetched, tests that passed, the head of each line of a workflow's log, and in what
//! GitHub's API answers the addresses, numbers and empty fields that stand in every entry. The rest
//! stays as it came, and the first line says what went and where all of it is. One that failed is
//! errors.zig's.
const std = @import("std");
const js = @import("../../server/api/formats/json_fast.zig");
const errors = @import("errors.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const has = std.mem.startsWith;

const short = 1500; // bytes: up to this it stays as it is
const run_min = 5; // so many lines of such a kind, before they are counted
const step_lines = 12; // of a long log's step

/// Null: there is little to leave out. `saved`: where all of it will be.
pub fn shorten(a: Allocator, cmd: []const u8, text: []const u8, saved: []const u8) !?[]const u8 {
    if (text.len <= short or saved.len == 0) return null;
    var why: []const u8 = "";
    var s = text;
    if (try github(a, cmd, text)) |x| {
        s = x;
        why = "GitHub's answer without empty fields, node ids and addresses";
    } else if (try log(a, text, saved)) |x| {
        s = x;
        why = "the log without its times and what sets the runner up, of a long step what failed or its end";
    } else if (errors.saysFailed(text)) return null; // that is not one that went well
    const c = try count(a, s);
    if (c.gone > 0) {
        s = c.text;
        why = try std.fmt.allocPrint(a, "{s}{s}{d} lines that only say what was built, fetched or passed are counted", .{ why, if (why.len > 0) ", and " else "", c.gone });
    }
    if (why.len == 0 or s.len * 10 > text.len * 7) return null;
    const n = std.mem.count(u8, std.mem.trimEnd(u8, text, "\n"), "\n") + 1;
    if (n < 3) return try std.fmt.allocPrint(a, "[Shortened: {s}. All of it: {s}, for jq]\n{s}", .{ why, saved, s });
    return try std.fmt.allocPrint(a, "[Shortened: {s}. All {d} lines: read_file {s}]\n{s}", .{ why, n, saved, s });
}

// --- lines that say it goes on ---

/// How such lines begin, and what they are called when they are counted.
const heads = [_][2][]const u8{
    .{ "   Compiling ", "compiled" },        .{ "    Checking ", "checked" },               .{ "       Fresh ", "fresh" },
    .{ "  Downloaded ", "downloaded" },      .{ " Downloading ", "downloaded" },            .{ "  Downloading ", "downloaded" },
    .{ "      Adding ", "added" },           .{ "   Installing ", "installed" },            .{ "     Locking ", "locked" },
    .{ "go: downloading ", "downloaded" },   .{ "Requirement already satisfied", "there" }, .{ "Collecting ", "collected" },
    .{ "Unpacking ", "unpacked" },           .{ "Setting up ", "set up" },                  .{ "Selecting previously ", "selected" },
    .{ "Preparing to unpack ", "unpacked" }, .{ "Get:", "fetched" },                        .{ "remote: Compressing", "sent" },
    .{ "remote: Counting", "sent" },         .{ "Receiving objects", "sent" },              .{ "Resolving deltas", "sent" },
    .{ "(pass) ", "passed" },                .{ "--- PASS: ", "passed" },                   .{ "    --- PASS: ", "passed" },
    .{ "=== RUN ", "passed" },
    .{ " ✓ ", "passed" },
    .{ "    ✓ ", "passed" },
    .{ "  ✓ ", "passed" },
    .{ "✓ ", "passed" },
    .{ "Test Case '", "passed" },            .{ "ok \t", "passed" },
};
/// xcodebuild and swift build: what they do to a file. The commands under each are indented.
const xcode = "CompileC CompileSwift CompileSwiftSources SwiftCompile SwiftEmitModule SwiftMergeModule SwiftDriver SwiftDriverJobDiscovery Ld Libtool CpResource CopySwiftLibs ProcessInfoPlistFile ProcessPCH PrecompileModule WriteAuxiliaryFile CreateBuildDirectory MkDir Touch CodeSign RegisterExecutionPolicyException Validate PhaseScriptExecution GenerateAssetSymbols CompileAssetCatalogVariant ExtractAppIntentsMetadata ConstructStubExecutorLinkFileList CreateUniversalBinary GenerateDSYMFile Copy Ditto ClangStatCache";
const layers = [_][]const u8{ ": Pulling fs layer", ": Waiting", ": Verifying Checksum", ": Download complete", ": Pull complete", ": Extracting", ": Downloading", ": Already exists", ": Layer already exists", ": Pushed", ": Preparing" };

fn kind(l: []const u8) ?[]const u8 {
    for (heads) |h| if (has(u8, l, h[0])) {
        if (std.mem.eql(u8, h[0], "Test Case '") and std.mem.indexOf(u8, l, "failed") != null) return null;
        return h[1];
    };
    if (has(u8, l, "test ") and std.mem.endsWith(u8, l, " ... ok")) return "passed";
    if (std.mem.endsWith(u8, l, " PASSED") or std.mem.indexOf(u8, l, " PASSED  [") != null or std.mem.indexOf(u8, l, " PASSED [") != null) return "passed"; // pytest -v
    for (layers) |x| if (std.mem.endsWith(u8, l, x) or std.mem.indexOf(u8, l[0..@min(l.len, 60)], x) != null) return "layers";
    if (l.len > 3 and l[0] == '[' and std.ascii.isDigit(std.mem.trimStart(u8, l[1..], " ")[0])) { // [12/340] Compiling x, [ 50%] Building
        const end = std.mem.indexOfScalar(u8, l, ']') orelse return null;
        const n = std.mem.trim(u8, l[1..end], " ");
        if (n.len < 12 and (std.mem.endsWith(u8, n, "%") or std.mem.indexOfScalar(u8, n, '/') != null)) return "built";
    }
    if (l.len > 2 and l[0] == '#' and std.ascii.isDigit(l[1])) if (std.mem.indexOfScalar(u8, l, ' ')) |i| { // docker's own build: "#8 12.34 Get:1 ..."
        const rest = l[i + 1 ..];
        if (rest.len > 0 and std.ascii.isDigit(rest[0])) if (std.mem.indexOfScalar(u8, rest, ' ')) |e| if (std.mem.indexOfScalar(u8, rest[0..e], '.') != null) return "steps of the image";
        if (has(u8, rest, "sha256:") or has(u8, rest, "extracting ") or has(u8, rest, "resolve ") or has(u8, rest, "transferring ")) return "steps of the image";
    };
    const w = l[0 .. std.mem.indexOfScalar(u8, l, ' ') orelse return null];
    if (w.len > 1 and std.ascii.isUpper(w[0]) and std.mem.indexOf(u8, l, "(in target ") != null) return "built";
    var it = std.mem.splitScalar(u8, xcode, ' ');
    while (it.next()) |x| if (std.mem.eql(u8, x, w) and std.mem.indexOfScalar(u8, l, '/') != null) return "built";
    return null;
}

/// Runs of such lines become one that counts them.
fn count(a: Allocator, text: []const u8) !struct { text: []const u8, gone: usize } {
    var out: std.ArrayList(u8) = .empty;
    var gone: usize = 0;
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| try lines.append(a, l);
    var i: usize = 0;
    while (i < lines.items.len) {
        const Tally = struct { what: []const u8, n: usize };
        var kinds: std.ArrayList(Tally) = .empty;
        var end = i;
        var n: usize = 0;
        while (end < lines.items.len) : (end += 1) {
            const l = lines.items[end];
            // (xcodebuild: the command of a step stands indented below it, then an empty line)
            if (n > 0 and std.mem.eql(u8, kinds.items[kinds.items.len - 1].what, "built") and (l.len == 0 or has(u8, l, "    "))) continue;
            const w = kind(std.mem.trimEnd(u8, l, "\r")) orelse break;
            n += 1;
            for (kinds.items) |*k| {
                if (!std.mem.eql(u8, k.what, w)) continue;
                k.n += 1;
                break;
            } else try kinds.append(a, .{ .what = w, .n = 1 });
        }
        if (n < run_min) {
            const to = @max(end, i + 1);
            for (lines.items[i..to]) |l| try out.print(a, "{s}\n", .{l});
            i = to;
            continue;
        }
        gone += end - i;
        try out.appendSlice(a, "[");
        for (kinds.items, 0..) |k, j| try out.print(a, "{s}{d} {s}", .{ if (j == 0) "" else ", ", k.n, k.what });
        try out.appendSlice(a, "]\n");
        i = end;
    }
    if (out.items.len > 0) _ = out.pop();
    return .{ .text = out.items, .gone = gone };
}

// --- gh run view --log ---

/// "job<tab>step<tab>2025-12-25T10:00:00.1234567Z text": a head for each step, and the text. Null: it is no such log.
fn log(a: Allocator, text: []const u8, saved: []const u8) !?[]const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    if (split(it.first()) == null) return null;
    var out: std.ArrayList(u8) = .empty;
    var step: std.ArrayList([]const u8) = .empty;
    var name: [2][]const u8 = .{ "", "" };
    const long = text.len > 24 << 10;
    it.reset();
    while (it.next()) |l| {
        const p = split(l) orelse {
            if (l.len > 0) try step.append(a, l);
            continue;
        };
        if (!std.mem.eql(u8, p[0], name[0]) or !std.mem.eql(u8, p[1], name[1])) {
            try section(a, &out, name, step.items, long, saved);
            step.clearRetainingCapacity();
            name = .{ p[0], p[1] };
        }
        if (has(u8, p[2], "##[endgroup]")) continue;
        try step.append(a, if (has(u8, p[2], "##[group]")) p[2]["##[group]".len..] else p[2]);
    }
    try section(a, &out, name, step.items, long, saved);
    return std.mem.trimEnd(u8, out.items, "\n");
}

fn split(l: []const u8) ?[3][]const u8 {
    const i = std.mem.indexOfScalar(u8, l, '\t') orelse return null;
    const j = std.mem.indexOfScalarPos(u8, l, i + 1, '\t') orelse return null;
    const rest = std.mem.trimStart(u8, l[j + 1 ..], "\xef\xbb\xbf");
    if (rest.len < 20 or rest[4] != '-' or rest[10] != 'T' or !std.ascii.isDigit(rest[0])) return null;
    const z = std.mem.indexOfScalar(u8, rest[0..@min(rest.len, 40)], 'Z') orelse return null;
    return .{ l[0..i], l[i + 1 .. j], std.mem.trimEnd(u8, if (z + 2 <= rest.len) rest[z + 2 ..] else "", "\r") };
}

fn section(a: Allocator, out: *std.ArrayList(u8), name: [2][]const u8, lines: []const []const u8, long: bool, saved: []const u8) !void {
    if (lines.len == 0) return;
    try out.print(a, "== {s} / {s}\n", .{ name[0], name[1] });
    // these are the runner's own
    const own = std.mem.eql(u8, name[1], "Set up job") or std.mem.eql(u8, name[1], "Complete job") or has(u8, name[1], "Post ");
    if (!own and lines.len > step_lines) {
        const text = try std.mem.join(a, "\n", lines);
        if (try errors.shorten(a, text, .{ .root = "", .saved = saved })) |s| return out.print(a, "{s}\n", .{s});
    }
    var from: usize = 0;
    if (own) from = lines.len else if (long and lines.len > step_lines) from = lines.len - step_lines;
    var gone: usize = 0;
    for (lines, 0..) |l, i| {
        const loud = std.mem.indexOf(u8, l, "##[error]") != null or std.mem.indexOf(u8, l, "error:") != null or std.mem.indexOf(u8, l, "##[warning]") != null;
        if (i < from and !loud) {
            gone += 1;
            continue;
        }
        if (gone > 0) try out.print(a, "[{d} lines]\n", .{gone});
        gone = 0;
        try out.print(a, "{s}\n", .{l});
    }
    if (gone > 0) try out.print(a, "[{d} lines]\n", .{gone});
}

// --- gh api ---

/// What the API answers, an entry a line. Null: that is not what it is.
fn github(a: Allocator, cmd: []const u8, text: []const u8) !?[]const u8 {
    if (std.mem.indexOf(u8, cmd, "gh api") == null and std.mem.indexOf(u8, cmd, "api.github.com") == null) return null;
    const t = std.mem.trim(u8, text, " \n\r");
    if (t.len < 2 or (t[0] != '[' and t[0] != '{') or @import("../../server/api/formats/json_deep.zig").tooDeep(t)) return null;
    const v = js.parse(a, t) catch |e| return if (e == error.OutOfMemory) e else null;
    const w = try lean(a, v, 0) orelse return null;
    if (w != .array) return try js.text(a, w);
    var out: std.ArrayList(u8) = .empty;
    for (w.array.items, 0..) |x, i| try out.print(a, "{s}{s}", .{ if (i == 0) "" else "\n", try js.text(a, x) });
    return out.items;
}

/// Null: nothing of it is left.
fn lean(a: Allocator, v: Value, depth: usize) !?Value {
    switch (v) {
        .null => return null,
        .string => |s| return if (s.len == 0) null else v,
        .array => |l| {
            if (l.items.len == 0) return null;
            var out: std.json.Array = .init(a);
            for (l.items) |x| if (try lean(a, x, depth + 1)) |y| try out.append(y);
            return .{ .array = out };
        },
        .object => |o| {
            // a person is a name, a licence too
            if (o.get("login")) |n| if (depth > 0 and o.get("avatar_url") != null) return n;
            if (o.get("spdx_id")) |n| if (n == .string) return n;
            var out: std.json.ObjectMap = .empty;
            var it = o.iterator();
            while (it.next()) |e| {
                const k = e.key_ptr.*;
                const eq = std.mem.eql;
                if (std.mem.endsWith(u8, k, "_url") and !eq(u8, k, "html_url") and !eq(u8, k, "browser_download_url")) continue;
                if (eq(u8, k, "node_id") or eq(u8, k, "_links") or eq(u8, k, "url") or eq(u8, k, "performed_via_github_app") or eq(u8, k, "permissions") or eq(u8, k, "author_association") or eq(u8, k, "verification")) continue;
                if (eq(u8, k, "reactions") or eq(u8, k, "sub_issues_summary") or eq(u8, k, "issue_dependencies_summary")) {
                    if (e.value_ptr.* != .object) continue;
                    var r: std.json.ObjectMap = .empty;
                    var n = e.value_ptr.object.iterator();
                    while (n.next()) |x| if (x.value_ptr.* == .integer and x.value_ptr.integer > 0) try r.put(a, x.key_ptr.*, x.value_ptr.*);
                    if (r.count() > 0) try out.put(a, k, .{ .object = r });
                    continue;
                }
                if (try lean(a, e.value_ptr.*, depth + 1)) |x| try out.put(a, k, x);
            }
            return if (out.count() == 0) null else .{ .object = out };
        },
        else => return v,
    }
}

fn expect(a: Allocator, cmd: []const u8, text: []const u8, parts: []const []const u8, not: []const []const u8) ![]const u8 {
    const s = try shorten(a, cmd, text, "/tmp/out-1.txt") orelse return error.NotShortened;
    for (parts) |p| if (std.mem.indexOf(u8, s, p) == null) {
        std.debug.print("no \"{s}\" in:\n{s}\n", .{ p, s });
        return error.TestUnexpectedResult;
    };
    for (not) |p| if (std.mem.indexOf(u8, s, p) != null) {
        std.debug.print("\"{s}\" in:\n{s}\n", .{ p, s });
        return error.TestUnexpectedResult;
    };
    return s;
}

test "terse: what is built, fetched or passed is counted, and everything else stays" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var t: std.ArrayList(u8) = .empty;
    for (0..60) |i| try t.print(a, "   Compiling some-crate-{d} v1.0.{d}\n", .{ i, i });
    try t.appendSlice(a, "warning: unused variable: `x`\n --> src/main.rs:3:9\n");
    try t.appendSlice(a, "    Finished `test` profile in 4.2s\n     Running unittests src/lib.rs\n\nrunning 40 tests\n");
    for (0..40) |i| try t.print(a, "test store::tests::adds_{d} ... ok\n", .{i});
    try t.appendSlice(a, "\ntest result: ok. 40 passed; 0 failed\n");
    _ = try expect(a, "cargo test", t.items, &.{ "[Shortened: 100 lines that only say what was built, fetched or passed are counted. All 108 lines: read_file /tmp/out-1.txt]\n[60 compiled]\nwarning: unused variable: `x`\n --> src/main.rs:3:9", "running 40 tests\n[40 passed]\n\ntest result: ok. 40 passed" }, &.{"adds_7"});
    // xcodebuild: a step and the command under it
    t.clearRetainingCapacity();
    for (0..9) |i| try t.print(a, "SwiftCompile normal arm64 /p/A{d}.swift (in target 'App' from project 'App')\n    cd /p\n    /Applications/Xcode.app/Contents/Developer/usr/bin/swiftc -module-name App -O -enable-batch-mode -swift-version 6 {d}\n\n", .{ i, i });
    try t.appendSlice(a, "/p/A3.swift:4:9: warning: variable was never used\n** BUILD SUCCEEDED **\n");
    _ = try expect(a, "xcodebuild", t.items, &.{ "[9 built]\n/p/A3.swift:4:9: warning", "** BUILD SUCCEEDED **" }, &.{"swiftc"});
    t.clearRetainingCapacity();
    for (0..30) |i| try t.print(a, "{x:0>12}: Pulling fs layer\n{x:0>12}: Pull complete\n", .{ i, i });
    try t.appendSlice(a, "Digest: sha256:0a1b\nStatus: Downloaded newer image for x:1\n");
    _ = try expect(a, "docker pull x", t.items, &.{"[60 layers]\nDigest: sha256:0a1b"}, &.{});
    // little of it, or something of another kind: as it is
    try std.testing.expect(try shorten(a, "cargo build", "   Compiling a v1\n   Compiling b v1\n", "/tmp/x") == null);
    const code: []const u8 = try std.mem.concat(a, u8, &.{ "fn main() {\n", &@as([3000]u8, @splat('x')), "\n}\n" });
    try std.testing.expect(try shorten(a, "cat a.rs", code, "/tmp/x") == null);
}

test "terse: a workflow's log without its times, and what GitHub's API answers without what every entry has" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var t: std.ArrayList(u8) = .empty;
    const at = "2025-12-25T10:00:00.1234567Z";
    for (0..30) |i| try t.print(a, "build\tSet up job\t{s} Runner image {d}\n", .{ at, i });
    try t.print(a, "build\tRun tests\t{s} ##[group]Run zig build test\nbuild\tRun tests\t{s} ##[endgroup]\nbuild\tRun tests\t{s} 40 passed\n", .{ at, at, at });
    for (0..90) |i| try t.print(a, "build\tLint\t{s} looked at file {d}\n", .{ at, i });
    try t.print(a, "build\tLint\t{0s} src/a.c:3:5: error: unknown type name 'x'\nbuild\tLint\t{0s} ##[error]Process completed with exit code 1.\n", .{at});
    _ = try expect(a, "gh run view 1 --log", t.items, &.{ "== build / Set up job\n[30 lines]\n== build / Run tests\nRun zig build test\n40 passed", "== build / Lint\nlooked at file 0", "src/a.c:3:5: error: unknown type name 'x'", "##[error]Process completed" }, &.{ "T10:00", "endgroup" });
    t.clearRetainingCapacity();
    const user = "{\"login\":\"ann\",\"id\":7,\"node_id\":\"U_1\",\"avatar_url\":\"https://a.example/1\",\"gravatar_id\":\"\",\"url\":\"https://api.github.com/users/ann\",\"html_url\":\"https://github.com/ann\",\"followers_url\":\"https://api.github.com/users/ann/followers\",\"type\":\"User\",\"site_admin\":false}";
    try t.append(a, '[');
    for (0..4) |i| try t.print(a, "{s}{{\"url\":\"https://api.github.com/repos/a/b/issues/{d}\",\"labels_url\":\"https://api.github.com/x\",\"html_url\":\"https://github.com/a/b/issues/{d}\",\"id\":99{d},\"node_id\":\"I_{d}\",\"number\":{d},\"title\":\"It falls over\",\"user\":{s},\"labels\":[],\"state\":\"open\",\"locked\":false,\"assignee\":null,\"assignees\":[{s}],\"comments\":0,\"closed_at\":null,\"body\":\"When I {{\\\"x\\\"}}\",\"reactions\":{{\"url\":\"u\",\"total_count\":2,\"+1\":2,\"-1\":0}}}}", .{ if (i == 0) "" else ",", i, i, i, i, i, user, user });
    try t.append(a, ']');
    const s = try expect(a, "gh api repos/a/b/issues", t.items, &.{"\n{\"html_url\":\"https://github.com/a/b/issues/2\",\"id\":992,\"number\":2,\"title\":\"It falls over\",\"user\":\"ann\",\"state\":\"open\",\"locked\":false,\"assignees\":[\"ann\"],\"comments\":0,\"body\":\"When I {\\\"x\\\"}\",\"reactions\":{\"total_count\":2,\"+1\":2}}"}, &.{ "node_id", "null", "api.github.com" });
    try std.testing.expect(s.len * 3 < t.items.len);
    try std.testing.expect(try shorten(a, "cat x.json", t.items, "/tmp/x") == null);
}

test "terse: all of a command's output is saved, and a failed command's output is not touched" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const shell = @import("shell.zig");
    const io = std.testing.io;
    if (shell.check(std.testing.allocator, io) != null) return error.SkipZigTest;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const u8{ "p", "tmp" }) |d| try t.dir.createDirPath(io, d);
    const top = try t.dir.realPathFileAlloc(io, ".", a);
    const cmd = "for i in $(seq 90); do echo \"   Compiling crate-$i v1.0.$i\"; done; echo '    Finished in 3 s'";
    var o: shell.Options = .{ .root = try std.fs.path.join(a, &.{ top, "p" }), .cache = try std.fs.path.join(a, &.{ top, "cache" }), .tmp = try std.fs.path.join(a, &.{ top, "tmp" }), .command = cmd, .terse = true };
    const r = (try shell.run(a, io, o)).text;
    const at = std.mem.indexOf(u8, r, "read_file /tmp/").? + "read_file /tmp/".len;
    try std.testing.expect(std.mem.endsWith(u8, r, "]\n[90 compiled]\n    Finished in 3 s\n"));
    const name = r[at..std.mem.indexOfScalarPos(u8, r, at, ']').?];
    const all = try t.dir.readFileAlloc(io, try std.fs.path.join(a, &.{ "tmp", name }), a, .limited(1 << 20));
    try std.testing.expectEqual(@as(usize, 91), std.mem.count(u8, all, "\n"));
    o.command = cmd ++ "; exit 1";
    try std.testing.expect(std.mem.indexOf(u8, (try shell.run(a, io, o)).text, "Shortened") == null);
}
