//! A quick check right after a file was changed (docs/29): errors that were not there before go
//! into the change's own result, so the model mends them without a reply in between (3 s each).
//! `files` read only the one file, in some 20 ms, after each change. `projects` see the whole
//! project (cargo, go, tsc): only once the model itself ran the tool in this chat and it was
//! quick, and after the last change of a reply, for those before it may not fit together yet.
//! All run in run_command's sandbox and by its rules: what would ask there does not run here,
//! but for Manual, where `files` go on: they only read.
const std = @import("std");
const shell = @import("../../../agent_tools/shell/shell.zig");
const errors = @import("../../../agent_tools/shell/errors.zig");
const tools = @import("../../../agent_tools/shell/errors_tools.zig");
const undo_watch = @import("../../../agent_tools/undo/undo_watch.zig");
const which = @import("../../../agent_tools/sandbox/sandbox.zig").which;
const Plan = @import("../../../agent_tools/files/project.zig").Project.Plan;
const Result = @import("../../../agent_tools/tool.zig").Result;
const Coder = @import("coder.zig").Coder;
const Call = @import("../convo.zig").Call;
const Sink = @import("../turn.zig").Sink;
const hooks = @import("../extensions/hooks.zig");
const Allocator = std.mem.Allocator;

const mac = @import("builtin").os.tag == .macos;
const One = struct { ends: []const u8, needs: []const u8, cmd: []const u8, then: []const u8 = "", pure: bool = true };
/// The first whose program is there. The project is read-only for them, and there is no network.
/// `pure`: it reads the file and runs nothing of the project's; those run in Manual too.
const files = [_]One{
    .{ .ends = "zig zon", .needs = "zig", .cmd = "zig ast-check" },
    .{ .ends = "py", .needs = "ruff", .cmd = "ruff check --select E9,F82 --no-cache --output-format concise" },
    .{ .ends = "py", .needs = "python3", .cmd = "python3 -I -X pycache_prefix=" ++ shell.own_tmp ++ "/pycache -m py_compile" },
    .{ .ends = "js mjs cjs", .needs = "node", .cmd = "node --check" },
    .{ .ends = "ts tsx mts cts jsx", .needs = "bun", .cmd = "bun build --no-bundle --no-macros --outfile=/dev/null" },
    .{ .ends = "go", .needs = "gofmt", .cmd = "gofmt -e -l" },
    .{ .ends = "rs", .needs = "rustfmt", .cmd = "rustfmt --emit stdout --edition", .then = " >/dev/null" },
    .{ .ends = "c", .needs = "cc", .cmd = "cc -fsyntax-only -I. -Iinclude -Isrc" },
    .{ .ends = "sh bash", .needs = "bash", .cmd = "bash -n" },
    .{ .ends = "gd", .needs = "godot", .cmd = "godot --headless --check-only --script", .pure = false },
    .{ .ends = "lua", .needs = "luac", .cmd = "luac -p" },
    .{ .ends = "rb", .needs = "ruby", .cmd = "ruby -c" },
    .{ .ends = "php", .needs = "php", .cmd = "php -l" },
    .{ .ends = "toml", .needs = "python3", .cmd = "python3 -I -c 'import sys, tomllib\ntry: tomllib.load(open(sys.argv[1], \"rb\"))\nexcept ValueError as e: print(sys.argv[1] + \": error: \" + str(e))'" },
};
const quick_ms = 1500; // one that took longer twice is left alone in this chat (a first start can be slow)

const Big = struct { ends: []const u8, mark: []const u8, seen: []const []const u8 };
const projects = [_]Big{
    .{ .ends = "rs", .mark = "Cargo.toml", .seen = &.{ "cargo check", "cargo clippy", "cargo build", "cargo run", "cargo test" } },
    .{ .ends = "go", .mark = "go.mod", .seen = &.{ "go vet", "go build", "go run", "go test" } },
    .{ .ends = "ts tsx mts cts", .mark = "tsconfig.json", .seen = &.{"tsc"} },
};
const big_ms = 2500; // a reply of the model costs about 3 s

/// What a chat has learned of them.
pub const State = struct {
    slow: [files.len]u8 = @splat(0),
    big: [projects.len]Ran = @splat(.{}),

    const Ran = struct { ms: ?i64 = null, how: usize = 0, late: u8 = 0, known: ?[]const []const u8 = null };

    /// The model ran a command in the sandbox: was it one of `projects`, and how long did it take?
    pub fn saw(s: *State, cmd: []const u8, ms: u64) void {
        if (std.mem.indexOf(u8, cmd, "--release") != null) return; // that one builds apart
        for (projects, &s.big) |p, *b| for (p.seen, 0..) |w, i| if (named(cmd, w)) {
            b.ms = @intCast(ms);
            b.how = i;
        };
    }

    pub fn deinit(s: *State, gpa: Allocator) void {
        for (&s.big) |*b| forget(gpa, b);
    }

    fn forget(gpa: Allocator, b: *Ran) void {
        const l = b.known orelse return;
        for (l) |x| gpa.free(x);
        gpa.free(l);
        b.known = null;
    }
};

fn named(cmd: []const u8, w: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, cmd, from, w)) |i| : (from = i + 1) {
        const end = i + w.len;
        if ((i == 0 or !std.ascii.isAlphanumeric(cmd[i - 1])) and (end == cmd.len or !std.ascii.isAlphanumeric(cmd[end]))) return true;
    }
    return false;
}

fn ofKind(ends: []const u8, path: []const u8) bool {
    const e = std.fs.path.extension(path);
    if (e.len < 2) return false;
    var it = std.mem.tokenizeScalar(u8, ends, ' ');
    while (it.next()) |x| if (std.ascii.eqlIgnoreCase(x, e[1..])) return true;
    return false;
}

/// Makes the change, and says in its result what it broke.
pub fn change(c: *Coder, a: Allocator, plan: Plan, sink: Sink) !Result {
    if (c.cache == null) return c.project.commit(a, plan); // no sandbox on this system: diagnose.zig checks
    c.project.own_check = false;
    var big = try bigOf(c, a, plan.rel);
    // the state before is known from the last run; the first time it has to be looked at
    if (big) |b| if (c.checks.big[b.i].known == null) if (try runBig(c, a, b, sink)) |f| {
        try know(c, b.i, a, f.all);
    } else {
        big = null;
    };
    const old = if (mac) try before(c, a, plan, sink) else null;
    var r = try c.project.commit(a, plan);
    if (!r.ok) return r;
    var said: ?[]const u8 = null;
    var n: usize = 0;
    if (!later(c, a, plan.rel, true)) if (try one(c, a, plan, old, sink)) |x| {
        said, n = x;
    };
    if (n == 0) if (big) |b| if (!later(c, a, plan.rel, false)) {
        const f = try runBig(c, a, b, sink) orelse return r;
        const known = c.checks.big[b.i].known orelse &.{};
        const new = try fresh(a, f.all, known);
        const still = f.all.len - new.len;
        try know(c, b.i, a, f.all);
        n = new.len;
        said = if (n > 0)
            try std.fmt.allocPrint(a, "[{s} finds {d} error{s} that {s} not there before]\n{s}", .{ b.name, n, if (n == 1) "" else "s", if (n == 1) "was" else "were", try errors.tell(a, f.lines, new, c.project.root, c.project.io) })
        else if (still > 0)
            try std.fmt.allocPrint(a, "[{s} finds nothing new. {d} error{s} from before {s} still there: {s}]", .{ b.name, still, if (still == 1) "" else "s", if (still == 1) "is" else "are", try places(a, f.all) })
        else
            try std.fmt.allocPrint(a, "[{s} finds no errors. No test has run]", .{b.name});
    };
    const s = said orelse return r;
    r.text = try std.fmt.allocPrint(a, "{s}\n{s}", .{ r.text, s });
    if (n > 0) r.summary = try std.fmt.allocPrint(a, "{s}, with {d} new error{s}", .{ std.mem.trimEnd(u8, r.summary, "."), n, if (n == 1) "" else "s" });
    return r;
}

/// A later call of the same reply changes this file (`same`), or any that the project's check sees.
pub fn later(c: *const Coder, a: Allocator, rel: []const u8, same: bool) bool {
    for (c.rest) |x| {
        if (!std.mem.eql(u8, x.name, "edit_file") and !std.mem.eql(u8, x.name, "write_file")) continue;
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, x.args, .{}) catch continue;
        const p = if (v == .object) @import("../../../agent_tools/tool.zig").str(v.object, "path") orelse continue else continue;
        if (same) {
            if (std.mem.eql(u8, p, rel) or std.mem.endsWith(u8, p, std.mem.concat(a, u8, &.{ "/", rel }) catch rel)) return true;
        } else if (std.ascii.eqlIgnoreCase(std.fs.path.extension(p), std.fs.path.extension(rel))) return true;
    }
    return false;
}

const Said = struct { []const u8, usize };
var olds: std.atomic.Value(u32) = .init(0); // (one MCP server does several tasks at once)

/// macOS cannot lay the old text over the file, as `one` does it: it is checked while it still
/// stands there.
fn before(c: *Coder, a: Allocator, plan: Plan, sink: Sink) !?[]const errors.Block {
    if (plan.before == null or std.mem.endsWith(u8, plan.rel, ".json") or later(c, a, plan.rel, true)) return null;
    const x = try single(c, a, plan) orelse return null;
    if (!try mayRun(c, a, x.cmd, files[x.i].pure and !try ownRust(c, a, plan.rel), sink)) return null;
    return (try see(c, a, x.cmd, .{ .look = true, .limit_s = 3 }, sink) orelse return null).all;
}

const Single = struct { i: usize, cmd: []const u8 };

/// The check for a file of this kind.
fn single(c: *Coder, a: Allocator, plan: Plan) !?Single {
    const i = for (files, 0..) |f, i| {
        if (ofKind(f.ends, plan.rel) and which(a, c.project.io, f.needs) != null) break i;
    } else return null;
    if (c.checks.slow[i] > 1) return null;
    const f = files[i];
    const gd = std.mem.eql(u8, f.ends, "gd");
    // (Godot knows the project's classes only once the editor has listed them)
    if (gd) c.project.dir.access(c.project.io, ".godot/global_script_class_cache.cfg", .{}) catch return null;
    const cmd = try std.fmt.allocPrint(a, "{s} {s}{s}{s}{s}", .{ f.cmd, if (std.mem.eql(u8, f.ends, "rs")) try edition(c, a, plan.rel) else "", if (gd) "res://" else if (plan.rel[0] == '-') "./" else "", try word(a, plan.rel), f.then });
    return .{ .i = i, .cmd = cmd };
}

/// The one file: the errors the old text did not have (`had`, where they are known).
fn one(c: *Coder, a: Allocator, plan: Plan, had: ?[]const errors.Block, sink: Sink) !?Said {
    if (std.mem.endsWith(u8, plan.rel, ".json")) return json(c, a, plan);
    const x = try single(c, a, plan) orelse return null;
    const i = x.i;
    const f = files[i];
    const cmd = x.cmd;
    if (!try mayRun(c, a, cmd, f.pure and !try ownRust(c, a, plan.rel), sink)) return null;
    const now = try see(c, a, cmd, .{ .look = true, .limit_s = 3 }, sink) orelse {
        c.checks.slow[i] += @intFromBool(!sink.stop(sink.ctx));
        return null;
    };
    if (now.ms > quick_ms) c.checks.slow[i] += 1;
    const got = try real(a, now.all, plan.rel);
    if (got.len == 0) return null;
    var was: []const errors.Block = &.{};
    if (mac and plan.before != null) was = had orelse return null else if (plan.before) |old| {
        const at = try std.fmt.allocPrint(a, "{s}-was-{d}-{d}", .{ c.cache.?, @import("../../../operating_systems/pc.zig").c.getpid(), olds.fetchAdd(1, .monotonic) });
        std.Io.Dir.cwd().writeFile(c.project.io, .{ .sub_path = at, .data = old, .flags = .{ .exclusive = true, .permissions = @import("../../../operating_systems/private.zig").file_perm } }) catch return null;
        defer std.Io.Dir.cwd().deleteFile(c.project.io, at) catch {};
        const path = try std.fs.path.join(a, &.{ c.project.root, plan.rel });
        was = (try see(c, a, cmd, .{ .look = true, .limit_s = 3, .over = .{ at, path } }, sink) orelse return null).all;
    }
    const new = try fresh(a, got, try keys(a, was));
    if (new.len == 0) return null;
    return .{ try std.fmt.allocPrint(a, "[{s} finds {d} error{s} that {s} not there before]\n{s}", .{ name(f.cmd), new.len, if (new.len == 1) "" else "s", if (new.len == 1) "was" else "were", try errors.tell(a, now.lines, new, c.project.root, c.project.io) }), new.len };
}

/// Rust's syntax differs between editions: the nearest Cargo.toml has it, or the one at the top.
fn edition(c: *Coder, a: Allocator, rel: []const u8) ![]const u8 {
    for ([_]?[]const u8{ try up(c, a, rel, "Cargo.toml"), "." }) |d| {
        const text = c.project.loadMax(a, try std.fs.path.join(a, &.{ d orelse continue, "Cargo.toml" }), 1 << 20) catch continue;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |l| if (std.mem.startsWith(u8, l, "edition")) if (std.mem.indexOf(u8, l, "\"20")) |i| if (l.len >= i + 6)
            return std.fmt.allocPrint(a, "{s} ", .{try word(a, l[i + 1 ..][0..4])});
    }
    return "2021 ";
}

/// Whether rustup would take rustfmt out of the project itself.
fn ownRust(c: *Coder, a: Allocator, rel: []const u8) !bool {
    if (!std.mem.endsWith(u8, rel, ".rs")) return false;
    for ([_][]const u8{ "rust-toolchain.toml", "rust-toolchain" }) |n| {
        const d = try up(c, a, rel, n) orelse continue;
        const text = c.project.loadMax(a, try std.fs.path.join(a, &.{ d, n }), 1 << 16) catch return true;
        if (std.mem.indexOf(u8, text, "path") != null) return true;
    }
    return false;
}

/// Without what a look at one file alone gets wrong.
fn real(a: Allocator, all: []const errors.Block, rel: []const u8) ![]errors.Block {
    var out: std.ArrayList(errors.Block) = .empty;
    for (all) |b| {
        if (b.kind != .err or b.file.len == 0) continue;
        // C without its flags: nothing after this can be trusted
        if (std.mem.endsWith(u8, rel, ".c") and tools.isMissing(b.msg)) return &.{};
        if (std.mem.eql(u8, b.msg, "Macros are disabled")) continue; // bun's would run code of the project
        if (std.mem.endsWith(u8, rel, ".js") and std.mem.indexOf(u8, b.msg, "token '<'") != null) return &.{}; // React in .js
        // Godot: classes made since the editor's list, and autoloads. By custom they begin with a capital
        if (std.mem.endsWith(u8, rel, ".gd")) if (for ([_][]const u8{ "Identifier \"", "Identifier not found: ", "find type \"", "resolve class \"" }) |x| {
            if (std.mem.indexOf(u8, b.msg, x)) |k| break k + x.len;
        } else null) |k| if (k < b.msg.len and std.ascii.isUpper(b.msg[k])) continue;
        try out.append(a, b);
    }
    return out.items;
}

fn json(c: *Coder, a: Allocator, plan: Plan) !?Said {
    const base = std.fs.path.basename(plan.rel);
    if (std.mem.startsWith(u8, base, "tsconfig") or std.mem.startsWith(u8, base, "jsconfig") or std.mem.indexOf(u8, plan.rel, ".vscode") != null) return null; // these have comments
    const at = badJson(a, plan.after) orelse return null;
    if (plan.before) |b| if (badJson(a, b) != null) return null;
    const text = try std.fmt.allocPrint(a, "{s}:{d}:{d}: error: this is no valid JSON from here on", .{ plan.rel, at[0], at[1] });
    const f = try errors.find(a, text, c.project.root);
    return .{ try std.fmt.allocPrint(a, "[An error that was not there before]\n{s}", .{try errors.tell(a, f.lines, f.all, c.project.root, c.project.io)}), 1 };
}

fn badJson(a: Allocator, s: []const u8) ?[2]u64 {
    var d: std.json.Diagnostics = .{};
    var x = std.json.Scanner.initCompleteInput(a, s);
    x.enableDiagnostics(&d);
    while (true) if ((x.next() catch return .{ d.getLine(), d.getColumn() }) == .end_of_document) return null;
}

const Which = struct { i: usize, cmd: []const u8, name: []const u8 };

/// The project's check for this file, if it has shown itself quick.
fn bigOf(c: *Coder, a: Allocator, rel: []const u8) !?Which {
    for (projects, c.checks.big, 0..) |p, s, i| {
        if (!ofKind(p.ends, rel) or s.late > 1 or (s.ms orelse continue) > big_ms) continue;
        const dir = try up(c, a, rel, p.mark) orelse return null;
        const how = p.seen[s.how];
        const here = std.mem.eql(u8, dir, ".");
        switch (i) {
            0 => { // what the model ran is what is built already
                const with = std.mem.eql(u8, how, "cargo test");
                const run_ = if (std.mem.eql(u8, how, "cargo run")) "cargo build" else how;
                return .{ .i = i, .name = if (with) "cargo test --no-run" else run_, .cmd = try std.fmt.allocPrint(a, "{s} -q --manifest-path {s}{s}", .{ run_, try word(a, try std.fs.path.join(a, &.{ dir, "Cargo.toml" })), if (with) " --no-run" else "" }) };
            },
            1 => {
                const vet = std.mem.endsWith(u8, rel, "_test.go") or std.mem.eql(u8, how, "go test") or std.mem.eql(u8, how, "go vet");
                const pkg = std.fs.path.dirname(rel) orelse ".";
                const in = if (here) pkg else if (pkg.len > dir.len) pkg[dir.len + 1 ..] else ".";
                const at = if (here) "" else try std.fmt.allocPrint(a, " -C {s}", .{try word(a, dir)});
                return .{ .i = i, .name = if (vet) "go vet" else "go build", .cmd = try std.fmt.allocPrint(a, "go{s} {s} ./{s}", .{ at, if (vet) "vet" else "build -o /dev/null", try word(a, in) }) };
            },
            else => {
                const bin = try up(c, a, rel, "node_modules/.bin/tsc") orelse return null;
                return .{ .i = i, .name = "tsc", .cmd = try std.fmt.allocPrint(a, "{s} --noEmit --pretty false -p {s}", .{ try word(a, try std.fs.path.join(a, &.{ bin, "node_modules/.bin/tsc" })), try word(a, dir) }) };
            },
        }
    }
    return null;
}

/// The nearest folder over `rel` that holds `what`; the project's own is ".".
fn up(c: *Coder, a: Allocator, rel: []const u8, what: []const u8) Allocator.Error!?[]const u8 {
    var d: []const u8 = std.fs.path.dirname(rel) orelse ".";
    while (true) : (d = std.fs.path.dirname(d) orelse ".") {
        if (c.project.dir.access(c.project.io, try std.fs.path.join(a, &.{ d, what }), .{})) |_| return d else |_| {}
        if (std.mem.eql(u8, d, ".")) return null;
    }
}

fn runBig(c: *Coder, a: Allocator, b: Which, sink: Sink) !?Seen {
    if (!try mayRun(c, a, b.cmd, false, sink)) return null;
    if (sink.tool_start) |f| try f(sink.ctx, try std.mem.concat(a, u8, &.{ "Check with ", b.name }));
    const s = &c.checks.big[b.i];
    // a build script may write anywhere, so /undo has to know
    const watch = undo_watch.beginUntil(&c.project.undo, .{ .ctx = sink.ctx, .f = sink.stop }) catch null;
    defer if (watch) |w| undo_watch.end(&c.project.undo, w, &.{}) catch {};
    var got = try see(c, a, b.cmd, .{ .look = false, .limit_s = 4, .net = true }, sink) orelse {
        s.late += @intFromBool(!sink.stop(sink.ctx));
        s.ms = null; // until the model ran it again, quicker
        return null;
    };
    s.ms = got.ms;
    var out: std.ArrayList(errors.Block) = .empty;
    for (got.all) |x| if (x.kind == .err and x.file.len > 0) try out.append(a, x);
    if (out.items.len == 0 and got.code != 0) return null; // it failed in a way of its own: say nothing
    got.all = out.items;
    return got;
}

fn know(c: *Coder, i: usize, a: Allocator, all: []const errors.Block) !void {
    const gpa = c.project.gpa;
    const l = try keys(a, all);
    const own = try gpa.alloc([]const u8, l.len);
    for (own, l, 0..) |*x, k, n| x.* = gpa.dupe(u8, k) catch |e| {
        for (own[0..n]) |y| gpa.free(y);
        gpa.free(own);
        return e;
    };
    State.forget(gpa, &c.checks.big[i]);
    c.checks.big[i].known = own;
}

const Seen = struct { lines: []const []const u8, all: []errors.Block, ms: i64, code: i32 };
const How = struct { look: bool, limit_s: u32, over: ?[2][]const u8 = null, net: bool = false };

/// Runs it. Null: it did not get to its end.
fn see(c: *Coder, a: Allocator, cmd: []const u8, h: How, sink: Sink) !?Seen {
    const t0 = std.Io.Clock.awake.now(c.project.io).nanoseconds;
    const r = shell.run(a, c.project.io, .{
        .root = c.project.root,
        .command = cmd,
        .cache = c.cache.?,
        .tmp = c.tmp,
        .look = h.look,
        .over = h.over,
        .out = .all,
        .held = c.held,
        .fixed = if (c.hooks) |x| try x.scripts(a) else &.{},
        .net = if (!h.net) .none else if (c.web or c.private) .ask else .open, // as there: it decides which crates cargo sees
        .timeout_s = h.limit_s,
        .stop = sink.stop,
        .stop_ctx = sink.ctx,
    }) catch |e| return if (e == error.OutOfMemory) e else null;
    if (r.end != .exited or r.code == 127) return null;
    const f = try errors.find(a, r.text, c.project.root);
    return .{ .lines = f.lines, .all = f.all, .code = r.code, .ms = @intCast(@divTrunc(std.Io.Clock.awake.now(c.project.io).nanoseconds - t0, std.time.ns_per_ms)) };
}

/// As run_command would without a question. Manual asks about every command, but not about a
/// `pure` one: the user said yes to the change, and this only reads it.
pub fn mayRun(c: *Coder, a: Allocator, cmd: []const u8, pure: bool, sink: Sink) !bool {
    if (c.planning or c.cache == null) return false;
    if (try c.plugins.refuses(a, cmd) != null) return false;
    if (try c.weigh(a, cmd, false, "", sink, null)) |q| if (!pure or q.why.len > 0) return false;
    const h = c.hooks orelse return true;
    if (!h.any(.PreToolUse)) return true;
    var args: std.json.ObjectMap = .empty;
    try args.put(a, "command", .{ .string = cmd });
    const as, const in = try hooks.call(a, "run_command", try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = args }, .{}), c.project.root);
    var more: std.json.ObjectMap = .empty;
    try more.put(a, "tool_name", .{ .string = as });
    try more.put(a, "tool_input", in);
    const s = h.fire(a, c.project.io, .PreToolUse, as, more, c.modeName(), sink) catch |e| return if (e == error.Interrupted) false else e;
    return s.deny == null and (s.ask == null or c.yolo) and s.command == null;
}

fn keys(a: Allocator, all: []const errors.Block) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (all) |*b| if (b.kind == .err) try out.append(a, try b.key(a));
    return out.items;
}

/// Those that are not in `was`; one that is there twice now is new once.
fn fresh(a: Allocator, all: []const errors.Block, was: []const []const u8) ![]errors.Block {
    const used = try a.alloc(bool, was.len);
    @memset(used, false);
    var out: std.ArrayList(errors.Block) = .empty;
    next: for (all) |b| {
        const k = try b.key(a);
        for (was, used) |w, *u| if (!u.* and std.mem.eql(u8, w, k)) {
            u.* = true;
            continue :next;
        };
        try out.append(a, b);
    }
    return out.items;
}

fn places(a: Allocator, all: []const errors.Block) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (all[0..@min(all.len, 8)], 0..) |*b, i| try out.print(a, "{s}{s}", .{ if (i == 0) "" else ", ", try b.place(a) });
    if (all.len > 8) try out.appendSlice(a, ", ...");
    return out.items;
}

/// "zig ast-check", "gofmt": without its options.
fn name(cmd: []const u8) []const u8 {
    return cmd[0 .. std.mem.indexOf(u8, cmd, " -") orelse cmd.len];
}

fn word(a: Allocator, s: []const u8) ![]const u8 {
    for (s) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "_./-+@%", ch) == null)
        return std.mem.concat(a, u8, &.{ "'", try std.mem.replaceOwned(u8, a, s, "'", "'\\''"), "'" });
    return s;
}

test {
    _ = @import("check_test.zig");
}
