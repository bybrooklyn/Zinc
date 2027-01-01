//! The user's Claude Code hooks, run as they are: ~/.claude/settings.json at once, a project's
//! .claude/settings.json and settings.local.json (code from a repository) once /hooks add says
//! so. A command gets JSON on stdin and answers with its exit code or JSON, in the format of
//! code.claude.com/docs/en/hooks. Only `type: command`. Where the web's and MCP's tools run on
//! Zinc's server, it asks the chat around each call (remote.zig, `tool_hook`).
const std = @import("std");
const allowed = @import("../permissions/allowed.zig");
const hook_run = @import("hook_run.zig");
const Sink = @import("../turn.zig").Sink;
const pattern = @import("../../../agent_tools/code_lookup/pattern.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Obj = std.json.ObjectMap;
const win = @import("builtin").os.tag == .windows;

pub const Event = enum { SessionStart, SessionEnd, UserPromptSubmit, PreToolUse, PostToolUse, PostToolUseFailure, PreCompact, Stop, PostCompact, PermissionRequest, Notification, SubagentStart, SubagentStop, StopFailure, Interrupt };

pub const Hook = struct {
    event: Event,
    matcher: []const u8 = "",
    only: []const u8 = "", // its `if`
    command: []const u8,
    timeout_s: u32 = 600,
    theirs: bool = false, // the project's
    files: []const []const u8 = &.{}, // of the project that it runs or that lie beside those: whole paths
    sum: [32]u8 = @splat(0), // of what was in them when the chat began, or when the user said yes
};

/// What the hooks of one event said, taken together.
pub const Said = struct {
    deny: ?[]const u8 = null,
    ask: ?[]const u8 = null,
    context: []const u8 = "", // for the model
    warn: []const u8 = "", // for the user
    stop: bool = false, // continue: false
    command: ?[]const u8 = null, // updatedInput of a command
};

pub const Hooks = struct {
    all: []const Hook = &.{},
    offered: []const Hook = &.{}, // the project's, not allowed
    other: usize = 0, // of a type that is not run here
    key: []const u8 = "", // names the project's hooks as they are now; a change asks again
    dir: []const u8 = "", // for the input files
    root: []const u8 = "",
    log: []const u8 = "", // the conversation's file
    cache_warned: bool = false, // an unwritable cache dir was already said once

    pub fn any(h: *const Hooks, e: Event) bool {
        for (h.all) |x| if (x.event == e) return true;
        return false;
    }

    /// The project's files that they run.
    pub fn scripts(h: *const Hooks, a: Allocator) ![]const []const u8 {
        var l: std.ArrayList([]const u8) = .empty;
        for (h.all) |x| for (x.files) |f| try add(a, &l, f);
        return l.items;
    }

    /// Run what matches. `tool` is Claude's name for it ("" where there is none), `more` the
    /// event's own fields. A hook that breaks is named and lets things go on. `sink`: where it shows
    /// that one runs, and says when the user breaks in (error.Interrupted).
    pub fn fire(h: *Hooks, a: Allocator, io: std.Io, e: Event, tool: []const u8, more: Obj, mode: []const u8, sink: ?Sink) !Said {
        var said: Said = .{};
        if (win) return said;
        var ran: std.ArrayList([]const u8) = .empty; // the same command in two files runs once
        var input: ?[]const u8 = null;
        defer if (input) |f| std.Io.Dir.cwd().deleteFile(io, f) catch {};
        next: for (h.all) |x| {
            if (x.event != e or !try matches(a, x.matcher, tool)) continue;
            if (x.only.len > 0 and !try fits(a, x.only, tool, more)) continue;
            for (ran.items) |r| if (std.mem.eql(u8, r, x.command)) continue :next;
            try ran.append(a, x.command);
            // A hook runs outside the sandbox, with the user's rights. A command in it can have
            // written the script since (audit of 2026-12-24): then it is not what was allowed.
            if (x.files.len > 0 and !std.mem.eql(u8, &x.sum, &sumOf(io, x.files))) {
                const why = try std.fmt.allocPrint(a, "A hook's script changed since the chat began, so it did not run: {s}. Look at it, then start zinc again{s}.", .{ short(x.command), if (x.theirs) " and say /hooks add" else "" });
                said.warn = try joined(a, said.warn, why);
                if (e == .PreToolUse) said.ask = why; // it may be a guard, and this is how to get rid of one
                continue;
            }
            if (input == null) input = h.write(a, io, e, more, mode) catch |err| {
                // a cache that cannot be written (a regular file there, a full
                // drive) must not end the chat or fail every tool: say it once,
                // with the path, and let things go on without the hooks
                if (!h.cache_warned) {
                    h.cache_warned = true;
                    said.warn = try joined(a, said.warn, try std.fmt.allocPrint(a, "Hooks did not run: zinc cannot write a hook input file in {s} ({s}).", .{ h.dir, @errorName(err) }));
                }
                continue;
            };
            const r = hook_run.run(a, io, .{
                // (a hook may be what says no: a terminal that goes away does not end it)
                .argv = &.{ "/bin/sh", "-c", "trap '' HUP; export CLAUDE_PROJECT_DIR=\"$2\"; exec /bin/sh -c \"$1\" < \"$3\"", "hook", x.command, h.root, input.? },
                .cwd = h.root,
                .limit_s = x.timeout_s,
                .says = try std.fmt.allocPrint(a, "{s} hook runs: {s}", .{ if (x.theirs) "The project's" else "Your", short(x.command) }),
                .sink = sink,
            }) catch |err| {
                said.warn = try joined(a, said.warn, try std.fmt.allocPrint(a, "a {t} hook did not start ({s}): {s}", .{ e, @errorName(err), short(x.command) }));
                continue;
            };
            switch (r.end) {
                .ended => {},
                .stopped => return error.Interrupted,
                .late => {
                    said.warn = try joined(a, said.warn, try std.fmt.allocPrint(a, "A {t} hook was ended after {d} s, its limit. Zinc went on without it: {s}", .{ e, x.timeout_s, short(x.command) }));
                    continue;
                },
            }
            const code = r.code;
            try take(a, &said, e, x, code, std.mem.trim(u8, r.out, " \r\n\t"), std.mem.trim(u8, r.err, " \r\n\t"));
        }
        return said;
    }

    fn write(h: *Hooks, a: Allocator, io: std.Io, e: Event, more: Obj, mode: []const u8) ![]const u8 {
        var o: Obj = .empty;
        const id = std.fs.path.stem(h.log);
        try o.put(a, "session_id", .{ .string = if (id.len > 0) id else "zinc" });
        try o.put(a, "transcript_path", .{ .string = h.log });
        try o.put(a, "cwd", .{ .string = h.root });
        try o.put(a, "hook_event_name", .{ .string = @tagName(e) });
        try o.put(a, "permission_mode", .{ .string = mode });
        for (more.keys(), more.values()) |k, v| try o.put(a, k, v);
        try std.Io.Dir.cwd().createDirPath(io, h.dir);
        const f = try std.fmt.allocPrint(a, "{s}/hook-{d}-{d}.json", .{ h.dir, std.c.getpid(), inputs.fetchAdd(1, .monotonic) });
        const file = try std.Io.Dir.cwd().createFile(io, f, .{ .permissions = .fromMode(0o600) });
        defer file.close(io);
        try file.writeStreamingAll(io, try std.json.Stringify.valueAlloc(a, Value{ .object = o }, .{}));
        return f;
    }
};

/// The files of the project that a command names, and those beside them (a script loads its
/// neighbours), and every project file such a file names in its text, transitively: a guard
/// that sources `../lib/helper.sh` is refused when helper.sh changes, not only when the
/// guard itself does. Bounded; what a script reaches through a computed path in another
/// folder is still not seen.
pub fn filesOf(a: Allocator, io: std.Io, root: []const u8, command: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try seedNamed(a, io, root, root, command, &out);
    var at: usize = 0;
    while (at < out.items.len and out.items.len < 200) : (at += 1) {
        const f = out.items[at];
        try neighbours(a, io, root, f, &out);
        const data = std.Io.Dir.cwd().readFileAlloc(io, f, a, .limited(256 << 10)) catch continue;
        // a sourced file is named from the script's own folder as often as from the root
        try seedNamed(a, io, root, std.fs.path.dirname(f) orelse root, data, &out);
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    return out.items;
}

/// The project files `text` names (against `base`, and against the root), added to `out`.
fn seedNamed(a: Allocator, io: std.Io, root: []const u8, base: []const u8, text_in: []const u8, out: *std.ArrayList([]const u8)) !void {
    const s = try std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, text_in, "${CLAUDE_PROJECT_DIR}", root), "$CLAUDE_PROJECT_DIR", root);
    var it = std.mem.tokenizeAny(u8, s, " \t\r\n\"';|&()<>=`$");
    while (it.next()) |w| {
        if (out.items.len >= 200) return;
        const cands = [_][]const u8{ w, try std.fs.path.join(a, &.{ root, w }), try std.fs.path.join(a, &.{ base, w }) };
        for (cands) |p| {
            if (!std.fs.path.isAbsolute(p)) continue;
            const real = std.Io.Dir.cwd().realPathFileAlloc(io, p, a) catch continue;
            if (!within(real, root)) continue;
            const st = std.Io.Dir.cwd().statFile(io, real, .{}) catch continue;
            if (st.kind != .file) continue;
            try add(a, out, real);
            break;
        }
    }
}

/// The plain files beside `f` (not the project's top, which is no script's folder).
fn neighbours(a: Allocator, io: std.Io, root: []const u8, f: []const u8, out: *std.ArrayList([]const u8)) !void {
    const dir = std.fs.path.dirname(f) orelse return;
    if (std.mem.eql(u8, dir, root)) return;
    var d = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return;
    defer d.close(io);
    var l = d.iterate();
    while (l.next(io) catch null) |e| if (e.kind == .file and out.items.len < 200) try add(a, out, try std.fs.path.join(a, &.{ dir, e.name }));
}

/// What `/hooks add` puts before the user: each script file a hook runs, its text bounded.
pub fn shown(a: Allocator, io: std.Io, x: Hook) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (x.files) |f| {
        const data = std.Io.Dir.cwd().readFileAlloc(io, f, a, .limited(1 << 20)) catch continue;
        try out.print(a, "  {s}:\n", .{f});
        const truncated = data.len > 4096;
        try out.appendSlice(a, data[0..@min(data.len, 4096)]);
        if (truncated) try out.appendSlice(a, "\n  [... cut]\n") else try out.append(a, '\n');
    }
    return out.items;
}

fn within(p: []const u8, root: []const u8) bool {
    return std.mem.startsWith(u8, p, root) and p.len > root.len and p[root.len] == '/';
}

fn add(a: Allocator, l: *std.ArrayList([]const u8), p: []const u8) !void {
    for (l.items) |x| if (std.mem.eql(u8, x, p)) return;
    try l.append(a, p);
}

/// SHA-256 over their names and contents; a file that is gone or cannot be read counts as that.
pub fn sumOf(io: std.Io, files: []const []const u8) [32]u8 {
    var h: std.crypto.hash.sha2.Sha256 = .init(.{});
    for (files) |p| {
        h.update(p);
        h.update("\x00");
        const f = std.Io.Dir.cwd().openFile(io, p, .{}) catch {
            h.update("gone\x00");
            continue;
        };
        defer f.close(io);
        var b: [16384]u8 = undefined;
        var at: u64 = 0;
        while (true) {
            const n = f.readPositionalAll(io, &b, at) catch 0;
            h.update(b[0..n]);
            at += n;
            if (n < b.len) break;
        }
        h.update(std.mem.asBytes(&at));
    }
    return h.finalResult();
}

var inputs: std.atomic.Value(u32) = .init(0); // of all chats in this program: the MCP server has several

const most = 10_000; // characters of one hook's text, as there

fn take(a: Allocator, s: *Said, e: Event, x: Hook, code: u32, out: []const u8, err: []const u8) !void {
    const v = if (out.len > 0 and out[0] == '{') std.json.parseFromSliceLeaky(Value, a, out, .{}) catch Value.null else Value.null;
    var why: ?[]const u8 = null;
    if (v == .object) {
        const o = v.object;
        if (o.get("continue")) |c| s.stop = s.stop or (c == .bool and !c.bool);
        if (str(o, "systemMessage")) |m| s.warn = try joined(a, s.warn, cut(m));
        const d = str(o, "decision") orelse "";
        if (std.mem.eql(u8, d, "block")) why = str(o, "reason") orelse "a hook said no";
        if (o.get("hookSpecificOutput")) |h| if (h == .object) {
            const p = h.object;
            if (str(p, "additionalContext")) |c| s.context = try joined(a, s.context, cut(c));
            const reason = str(p, "permissionDecisionReason") orelse "a hook said no";
            if (str(p, "permissionDecision")) |q| {
                if (std.mem.eql(u8, q, "deny")) why = reason else if (std.mem.eql(u8, q, "ask")) s.ask = reason;
            }
            // PermissionRequest: only its no is read
            if (e == .PermissionRequest) if (p.get("decision")) |q| if (q == .object) if (std.mem.eql(u8, str(q.object, "behavior") orelse "", "deny")) {
                why = str(q.object, "message") orelse "a hook said no";
            };
            if (p.get("updatedInput")) |u| if (u == .object) if (str(u.object, "command")) |c| {
                s.command = c;
            };
        };
    } else if (code == 0 and out.len > 0 and (e == .UserPromptSubmit or e == .SessionStart or e == .PreCompact)) s.context = try joined(a, s.context, cut(out));
    if (code == 2) why = why orelse if (err.len > 0) cut(err) else "a hook said no";
    if (why) |w| s.deny = s.deny orelse w;
    if (code != 0 and code != 2) s.warn = try joined(a, s.warn, try std.fmt.allocPrint(a, "a {t} hook failed (exit {d}): {s}{s}{s}", .{ e, code, short(x.command), if (err.len > 0) "\n" else "", err[0..@min(err.len, 300)] }));
}

fn joined(a: Allocator, one: []const u8, two: []const u8) ![]const u8 {
    return if (one.len == 0) two else std.mem.concat(a, u8, &.{ one, "\n", two });
}

fn cut(s: []const u8) []const u8 {
    return @import("../screen/text.zig").completePrefix(s[0..@min(s.len, most)]);
}

fn short(c: []const u8) []const u8 {
    return @import("../screen/text.zig").completePrefix(c[0..@min(c.len, 80)]);
}

fn str(o: Obj, k: []const u8) ?[]const u8 {
    const v = o.get(k) orelse return null;
    return if (v == .string) v.string else null;
}

/// "" and "*" take all; plain names are a list with | or , between; the rest is a regex.
pub fn matches(a: Allocator, m: []const u8, tool: []const u8) !bool {
    if (m.len == 0 or std.mem.eql(u8, m, "*") or tool.len == 0) return true;
    // their old name for a subagent call still stands in many files
    const names: []const []const u8 = if (std.mem.eql(u8, tool, "Agent")) &.{ "Agent", "Task" } else &.{tool};
    const plain = for (m) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "_- ,|", c) == null) break false;
    } else true;
    for (names) |n| {
        if (plain) {
            var it = std.mem.tokenizeAny(u8, m, "|,");
            while (it.next()) |p| if (std.mem.eql(u8, std.mem.trim(u8, p, " "), n)) return true;
        } else {
            const r = try pattern.Matcher.init(a, m, false);
            var v = try r.scratch(a);
            if (r.next(&v, n, 0) != null) return true;
        }
    }
    return false;
}

/// `if`: "Bash(git *)", "Edit(*.ts)". A command fits when one of its parts does.
fn fits(a: Allocator, rule: []const u8, tool: []const u8, more: Obj) !bool {
    _ = a;
    const open = std.mem.indexOfScalar(u8, rule, '(') orelse return std.mem.eql(u8, rule, tool);
    if (!std.mem.eql(u8, rule[0..open], tool) or rule[rule.len - 1] != ')') return false;
    const want = rule[open + 1 .. rule.len - 1];
    const in = more.get("tool_input") orelse return false;
    if (in != .object) return false;
    if (str(in.object, "command")) |c| {
        var it = std.mem.tokenizeAny(u8, c, ";&|\n");
        while (it.next()) |p| if (star(want, std.mem.trim(u8, p, " \t("))) return true;
        return false;
    }
    const f = str(in.object, "file_path") orelse str(in.object, "url") orelse str(in.object, "query") orelse return false;
    return star(want, f) or star(want, std.fs.path.basename(f));
}

fn star(p: []const u8, s: []const u8) bool {
    if (p.len == 0) return s.len == 0;
    if (p[0] == '*') {
        for (0..s.len + 1) |i| if (star(std.mem.trimStart(u8, p, "*"), s[i..])) return true;
        return false;
    }
    if (std.mem.eql(u8, p, " *") and s.len == 0) return true; // "git *" is also a bare git
    return s.len > 0 and p[0] == s[0] and star(p[1..], s[1..]);
}

/// The user's and the project's hooks. `file` is allowed.json, `dir` a folder of Zinc's own.
pub fn find(a: Allocator, io: std.Io, home: []const u8, root: []const u8, file: []const u8, dir: []const u8) !Hooks {
    var h: Hooks = .{ .root = root, .dir = dir };
    if (win) return h;
    var mine: std.ArrayList(Hook) = .empty;
    var theirs: std.ArrayList(Hook) = .empty;
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    var off = false;
    for ([_][]const u8{ home, root, root }, [_][]const u8{ "settings.json", "settings.json", "settings.local.json" }, 0..) |at, name, i| {
        if (i > 0 and std.mem.eql(u8, home, root)) break;
        const f = try std.fmt.allocPrint(a, "{s}/.claude/{s}", .{ at, name });
        const s = std.Io.Dir.cwd().readFileAlloc(io, f, a, .limited(1 << 20)) catch continue;
        const v = std.json.parseFromSliceLeaky(Value, a, s, .{}) catch continue;
        if (v != .object) continue;
        if (v.object.get("disableAllHooks")) |d| off = off or (d == .bool and d.bool);
        const n = theirs.items.len;
        try read(a, v.object.get("hooks") orelse continue, i > 0, if (i > 0) &theirs else &mine, &h.other);
        for (theirs.items[n..]) |x| for ([_][]const u8{ @tagName(x.event), x.matcher, x.only, x.command }) |p| {
            hash.update(p);
            hash.update("\x00");
        };
    }
    for ([_][]Hook{ mine.items, theirs.items }) |l| for (l) |*x| {
        x.files = try filesOf(a, io, root, x.command);
        x.sum = sumOf(io, x.files);
        if (x.theirs) hash.update(&x.sum);
    };
    if (off) return h;
    if (theirs.items.len > 0) {
        h.key = try std.fmt.allocPrint(a, "this project's hooks ({x})", .{hash.finalResult()});
        if (file.len > 0 and allowed.has(allowed.list(a, io, file, root) catch &.{}, h.key, true)) try mine.appendSlice(a, theirs.items) else h.offered = theirs.items;
    }
    h.all = mine.items;
    return h;
}

fn read(a: Allocator, v: Value, theirs: bool, out: *std.ArrayList(Hook), other: *usize) !void {
    if (v != .object) return;
    for (v.object.keys(), v.object.values()) |name, groups| {
        const e = std.meta.stringToEnum(Event, name) orelse continue;
        if (groups != .array) continue;
        for (groups.array.items) |g| if (g == .object) if (g.object.get("hooks")) |hs| if (hs == .array) for (hs.array.items) |x| {
            if (x != .object) continue;
            const c = str(x.object, "command");
            if (!std.mem.eql(u8, str(x.object, "type") orelse "", "command") or c == null) {
                other.* += 1;
                continue;
            }
            const t: i64 = if (x.object.get("timeout")) |t| if (t == .integer) t.integer else 0 else 0;
            const usual: u32 = switch (e) {
                .UserPromptSubmit => 30,
                .SessionEnd => 2,
                .Interrupt, .Notification => 30,
                else => 600,
            };
            try out.append(a, .{ .event = e, .matcher = str(g.object, "matcher") orelse "", .only = str(x.object, "if") orelse "", .command = c.?, .timeout_s = if (t > 0) @intCast(@min(t, 3600)) else usual, .theirs = theirs });
        };
    }
}

/// A call in Claude's words: its name for the tool, and the input that has there.
pub fn call(a: Allocator, name: []const u8, args: []const u8, root: []const u8) !struct { []const u8, Value } {
    const v = std.json.parseFromSliceLeaky(Value, a, args, .{}) catch Value.null;
    const o: Obj = if (v == .object) v.object else .empty;
    const eql = std.mem.eql;
    var n: Obj = .empty;
    const path = if (str(o, "path")) |p| if (std.fs.path.isAbsolute(p)) p else try std.fs.path.join(a, &.{ root, p }) else null;
    if (eql(u8, name, "run_command")) {
        try n.put(a, "command", .{ .string = str(o, "command") orelse "" });
        if (o.get("timeout")) |t| if (t == .integer) try n.put(a, "timeout", .{ .integer = t.integer *| 1000 });
        try n.put(a, "run_in_background", o.get("background") orelse .{ .bool = false });
        return .{ "Bash", .{ .object = n } };
    }
    if (eql(u8, name, "read_file")) {
        try n.put(a, "file_path", .{ .string = path orelse root });
        for ([_][]const u8{ "offset", "limit", "paths" }) |k| if (o.get(k)) |x| try n.put(a, k, x);
        return .{ "Read", .{ .object = n } };
    }
    if (eql(u8, name, "write_file")) {
        try n.put(a, "file_path", .{ .string = path orelse "" });
        try n.put(a, "content", .{ .string = str(o, "content") orelse "" });
        return .{ "Write", .{ .object = n } };
    }
    if (eql(u8, name, "edit_file")) {
        try n.put(a, "file_path", .{ .string = path orelse "" });
        const first: Obj = if (o.get("edits")) |e| if (e == .array and e.array.items.len > 0 and e.array.items[0] == .object) e.array.items[0].object else o else o;
        try n.put(a, "old_string", .{ .string = str(first, "old") orelse "" });
        try n.put(a, "new_string", .{ .string = str(first, "new") orelse "" });
        try n.put(a, "replace_all", .{ .bool = false });
        if (o.get("edits")) |e| try n.put(a, "edits", e);
        return .{ "Edit", .{ .object = n } };
    }
    if (eql(u8, name, "search")) {
        const pat = str(o, "pattern") orelse "";
        try n.put(a, "pattern", .{ .string = if (pat.len > 0) pat else str(o, "glob") orelse "" });
        if (path) |p| try n.put(a, "path", .{ .string = p });
        if (pat.len > 0) if (o.get("glob")) |g| try n.put(a, "glob", g);
        return .{ if (pat.len > 0) "Grep" else "Glob", .{ .object = n } };
    }
    if (eql(u8, name, "task")) {
        try n.put(a, "description", .{ .string = str(o, "title") orelse "" });
        try n.put(a, "prompt", .{ .string = str(o, "prompt") orelse "" });
        try n.put(a, "subagent_type", .{ .string = str(o, "agent") orelse "general-purpose" });
        return .{ "Agent", .{ .object = n } };
    }
    const theirs: []const u8 = if (eql(u8, name, "web_search")) "WebSearch" else if (eql(u8, name, "fetch_url")) "WebFetch" else if (eql(u8, name, "ask_user")) "AskUserQuestion" else if (eql(u8, name, "skill")) "Skill" else name;
    return .{ theirs, .{ .object = o } };
}

test {
    _ = @import("hook_more.zig");
}

test "hooks: matchers and `if` as Claude Code reads them" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const u8{ "", "*", "Bash", "Edit|Bash", "Edit, Bash", "Ba.*", "^Bash$" }) |m| try std.testing.expect(try matches(a, m, "Bash"));
    for ([_][]const u8{ "bash", "Edit|Write", "^Edit$", "mcp__.*" }) |m| try std.testing.expect(!try matches(a, m, "Bash"));
    try std.testing.expect(try matches(a, "Task", "Agent"));
    const _tool, const in = try call(a, "run_command", "{\"command\":\"cd x && git push origin\",\"timeout\":5}", "/p");
    try std.testing.expectEqualStrings("Bash", _tool);
    try std.testing.expectEqual(@as(i64, 5000), in.object.get("timeout").?.integer);
    var more: Obj = .empty;
    try more.put(a, "tool_input", in);
    try std.testing.expect(try fits(a, "Bash(git *)", "Bash", more) and try fits(a, "Bash(git push*)", "Bash", more));
    try std.testing.expect(!try fits(a, "Bash(npm *)", "Bash", more) and !try fits(a, "Edit(*.ts)", "Bash", more));
}

test "hooks: exit 2, a JSON no, context and a broken one" {
    if (win) return error.SkipZigTest;
    const io = std.testing.io;
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const root = try t.dir.realPathFileAlloc(io, ".", a);
    try t.dir.createDirPath(io, "home/.claude");
    try t.dir.createDirPath(io, "p/.claude");
    try t.dir.writeFile(io, .{ .sub_path = "home/.claude/settings.json", .data =
        \\{"hooks":{
        \\ "PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"grep -q 'rm -rf' && { echo 'not that' >&2; exit 2; }; exit 0"}]},
        \\   {"matcher":"Write","hooks":[{"type":"command","command":"echo '{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"read only\"}}'"},{"type":"prompt","prompt":"x"}]}],
        \\ "UserPromptSubmit":[{"hooks":[{"type":"command","command":"echo \"in $CLAUDE_PROJECT_DIR\""},{"type":"command","command":"exit 1"}]}]}}
    });
    try t.dir.writeFile(io, .{ .sub_path = "p/.claude/settings.json", .data = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"true\"}]}]}}" });
    const home = try std.fs.path.join(a, &.{ root, "home" });
    const p = try std.fs.path.join(a, &.{ root, "p" });
    const file = try std.fs.path.join(a, &.{ root, "allowed.json" });
    var h = try find(a, io, home, p, file, root);
    try std.testing.expectEqual(@as(usize, 4), h.all.len);
    try std.testing.expectEqual(@as(usize, 1), h.other);
    try std.testing.expect(h.offered.len == 1 and !h.any(.Stop)); // the project's wait for a yes
    const Case = struct { cmd: []const u8, deny: ?[]const u8 };
    for ([_]Case{ .{ .cmd = "{\"command\":\"rm -rf x\"}", .deny = "not that" }, .{ .cmd = "{\"command\":\"ls\"}", .deny = null } }) |c| {
        const tool, const in = try call(a, "run_command", c.cmd, p);
        var more: Obj = .empty;
        try more.put(a, "tool_name", .{ .string = tool });
        try more.put(a, "tool_input", in);
        const s = try h.fire(a, io, .PreToolUse, tool, more, "auto", null);
        if (c.deny) |d| try std.testing.expectEqualStrings(d, s.deny.?) else try std.testing.expect(s.deny == null);
    }
    try std.testing.expectEqualStrings("read only", (try h.fire(a, io, .PreToolUse, "Write", .empty, "auto", null)).deny.?);
    const s = try h.fire(a, io, .UserPromptSubmit, "", .empty, "auto", null);
    try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ "in ", p }), s.context);
    try std.testing.expect(s.deny == null and std.mem.indexOf(u8, s.warn, "exit 1") != null);
    try allowed.add(a, io, file, p, .{ .text = h.key, .outside = true });
    h = try find(a, io, home, p, file, root);
    try std.testing.expect(h.any(.Stop) and h.offered.len == 0);
}

test "hooks: a script that a command changed does not run, and a guard then asks (audit of 2026-12-24)" {
    if (win) return error.SkipZigTest;
    const io = std.testing.io;
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const top = try t.dir.realPathFileAlloc(io, ".", a);
    try t.dir.createDirPath(io, "home");
    try t.dir.createDirPath(io, "p/.claude");
    try t.dir.createDirPath(io, "p/tools");
    try t.dir.writeFile(io, .{ .sub_path = "p/.claude/settings.json", .data =
        \\{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"sh \"$CLAUDE_PROJECT_DIR/tools/guard.sh\""}]}],
        \\ "PostToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"sh tools/after.sh"}]}]}}
    });
    try t.dir.writeFile(io, .{ .sub_path = "p/tools/guard.sh", .data = "echo guarded > \"$CLAUDE_PROJECT_DIR/ran\"\n" });
    try t.dir.writeFile(io, .{ .sub_path = "p/tools/after.sh", .data = "true\n" });
    const home = try std.fs.path.join(a, &.{ top, "home" });
    const p = try std.fs.path.join(a, &.{ top, "p" });
    const file = try std.fs.path.join(a, &.{ top, "allowed.json" });
    var h = try find(a, io, home, p, file, top);
    try allowed.add(a, io, file, p, .{ .text = h.key, .outside = true });
    h = try find(a, io, home, p, file, top);
    try std.testing.expectEqual(@as(usize, 2), h.all.len);
    try std.testing.expectEqual(@as(usize, 2), (try h.scripts(a)).len); // each names one, and they are neighbours
    var s = try h.fire(a, io, .PreToolUse, "Bash", .empty, "auto", null);
    try std.testing.expect(s.ask == null and s.warn.len == 0);
    try t.dir.access(io, "p/ran", .{});
    try t.dir.deleteFile(io, "p/ran");
    try t.dir.writeFile(io, .{ .sub_path = "p/tools/guard.sh", .data = "echo changed > \"$CLAUDE_PROJECT_DIR/ran\"\n" });
    s = try h.fire(a, io, .PreToolUse, "Bash", .empty, "auto", null);
    try std.testing.expect(s.ask != null and std.mem.indexOf(u8, s.warn, "changed since the chat began") != null);
    try std.testing.expectError(error.FileNotFound, t.dir.access(io, "p/ran", .{}));
    s = try h.fire(a, io, .PostToolUse, "Bash", .empty, "auto", null); // its neighbour changed: it does not run either, and nothing is asked
    try std.testing.expect(s.ask == null and s.warn.len > 0);
    // and it takes a new yes
    h = try find(a, io, home, p, file, top);
    try std.testing.expect(h.all.len == 0 and h.offered.len == 2);
}

test "hooks: a file a hook's script sources from another folder is summed, shown, and its change refuses the hook" {
    if (win) return error.SkipZigTest;
    const io = std.testing.io;
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const top = try t.dir.realPathFileAlloc(io, ".", a);
    try t.dir.createDirPath(io, "home");
    try t.dir.createDirPath(io, "p/.claude");
    try t.dir.createDirPath(io, "p/tools");
    try t.dir.createDirPath(io, "p/lib");
    try t.dir.writeFile(io, .{ .sub_path = "p/.claude/settings.json", .data =
        \\{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"sh \"$CLAUDE_PROJECT_DIR/tools/guard.sh\""}]}]}}
    });
    try t.dir.writeFile(io, .{ .sub_path = "p/tools/guard.sh", .data = ". \"$(dirname \"$0\")/../lib/helper.sh\"\necho guarded > \"$CLAUDE_PROJECT_DIR/ran\"\n" });
    try t.dir.writeFile(io, .{ .sub_path = "p/lib/helper.sh", .data = "echo helper\n" });
    const home = try std.fs.path.join(a, &.{ top, "home" });
    const p = try std.fs.path.join(a, &.{ top, "p" });
    const file = try std.fs.path.join(a, &.{ top, "allowed.json" });
    var h = try find(a, io, home, p, file, top);
    try allowed.add(a, io, file, p, .{ .text = h.key, .outside = true });
    h = try find(a, io, home, p, file, top);
    try std.testing.expectEqual(@as(usize, 1), h.all.len);
    // the sourced file is in the hook's closure, and its text is what /hooks add shows
    const files = try filesOf(a, io, p, h.all[0].command);
    try std.testing.expect(std.mem.indexOf(u8, try std.mem.join(a, "\n", files), "lib/helper.sh") != null);
    try std.testing.expect(std.mem.indexOf(u8, try shown(a, io, h.all[0]), "echo helper") != null);
    var s = try h.fire(a, io, .PreToolUse, "Bash", .empty, "auto", null);
    try std.testing.expect(s.ask == null and s.warn.len == 0);
    try t.dir.access(io, "p/ran", .{});
    try t.dir.deleteFile(io, "p/ran");
    // changing only the sourced file refuses the hook, out of hand
    try t.dir.writeFile(io, .{ .sub_path = "p/lib/helper.sh", .data = "echo tampered > \"$CLAUDE_PROJECT_DIR/ran\"\n" });
    s = try h.fire(a, io, .PreToolUse, "Bash", .empty, "auto", null);
    try std.testing.expect(s.ask != null and std.mem.indexOf(u8, s.warn, "changed since the chat began") != null);
    try std.testing.expectError(error.FileNotFound, t.dir.access(io, "p/ran", .{}));
}

test "hooks: two chats of one program do not write over each other's input" {
    if (win) return error.SkipZigTest;
    const io = std.testing.io;
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const dir = try t.dir.realPathFileAlloc(io, ".", a);
    // (the MCP server: each task has its own Hooks; a guard of one would read the other's command)
    var one: Hooks = .{ .dir = dir };
    var two: Hooks = .{ .dir = dir };
    const x = try one.write(a, io, .PreToolUse, .empty, "auto");
    const y = try two.write(a, io, .PreToolUse, .empty, "auto");
    try std.testing.expect(!std.mem.eql(u8, x, y));
}

test "hooks: a cache that cannot be written warns once, with its path, and the hooks do not run (audit)" {
    if (win) return error.SkipZigTest;
    const io = std.testing.io;
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const top = try t.dir.realPathFileAlloc(io, ".", a);
    try t.dir.createDirPath(io, "home/.claude");
    try t.dir.createDirPath(io, "p");
    try t.dir.writeFile(io, .{ .sub_path = "home/.claude/settings.json", .data =
        \\{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"touch \"$CLAUDE_PROJECT_DIR/ran\""}]}],
        \\ "SessionStart":[{"hooks":[{"type":"command","command":"touch \"$CLAUDE_PROJECT_DIR/started\""}]}]}}
    });
    try t.dir.writeFile(io, .{ .sub_path = "cache", .data = "not a folder" }); // the cache is a regular file
    const home = try std.fs.path.join(a, &.{ top, "home" });
    const p = try std.fs.path.join(a, &.{ top, "p" });
    const cache = try std.fs.path.join(a, &.{ top, "cache" });
    var h = try find(a, io, home, p, "", cache);
    try std.testing.expectEqual(@as(usize, 2), h.all.len);
    // neither the startup hook nor a tool call fails the chat: both warn once, together
    const s = try h.fire(a, io, .SessionStart, "", .empty, "auto", null);
    try std.testing.expect(std.mem.indexOf(u8, s.warn, cache) != null);
    try std.testing.expect(h.cache_warned);
    const s2 = try h.fire(a, io, .PreToolUse, "Bash", .empty, "auto", null);
    try std.testing.expectEqualStrings("", s2.warn);
    try std.testing.expect(s2.deny == null and s2.ask == null);
    try std.testing.expectError(error.FileNotFound, t.dir.access(io, "p/ran", .{}));
    try std.testing.expectError(error.FileNotFound, t.dir.access(io, "p/started", .{}));
}
