//! Plugins: a folder with a plugin.toml in PROJECT/.zinc/plugins or ~/.zinc/plugins (docs/29).
//!
//!     about = "this project's own ways"
//!     [never]
//!     "cargo clean" = "use just clean"
//!     [instead]
//!     cargo = "tools/cargo-queue.sh"
//!     [tools.check]
//!     about = "Compile one crate"
//!     run = "tools/cargo-queue.sh check -p {crate} {flags?}"
//!     args.crate = "its name"
//!     args.flags = "more for cargo"
//!
//! A tool is a command: it runs where run_command does, under the same rules. Nothing of a plugin
//! runs in Zinc itself. A project's plugins are code from a repository: they wait for a yes.
const std = @import("std");
const toml = @import("../../../agent_tools/code_lookup/toml.zig");
const words = @import("../permissions/words.zig");
const rules = @import("../permissions/rules.zig");
const allowed = @import("../permissions/allowed.zig");
const Allocator = std.mem.Allocator;
const Obj = std.json.ObjectMap;

pub const Arg = struct { name: []const u8, about: []const u8 = "", needed: bool = false };
pub const Tool = struct {
    name: []const u8,
    about: []const u8,
    run: []const u8,
    args: []const Arg = &.{},
    outside: bool = false,
    background: bool = false,
    timeout_s: usize = 120,
};
/// What to say about a command that begins with these words.
pub const Rule = struct { start: []const []const u8, say: []const u8 };

pub const Plugins = struct {
    names: []const []const u8 = &.{},
    tools: []const Tool = &.{},
    rules: []const Rule = &.{},
    offered: []const []const u8 = &.{}, // the project's, not allowed
    key: []const u8 = "", // names the project's as they are now; a change asks again
    faults: []const []const u8 = &.{}, // for the user

    pub fn tool(p: *const Plugins, name: []const u8) ?*const Tool {
        for (p.tools) |*t| if (std.mem.eql(u8, t.name, name)) return t;
        return null;
    }

    /// Why this command does not run; null: it may. The longest start that fits speaks.
    pub fn refuses(p: *const Plugins, a: Allocator, cmd: []const u8) !?[]const u8 {
        if (p.rules.len == 0) return null;
        for ((try words.parse(a, cmd, "")).cmds) |c| {
            var w = c.words;
            while (w.len > 1 and wrapper(w)) w = w[1..];
            var best: ?Rule = null;
            for (p.rules) |r| if (begins(w, r.start) and (best == null or r.start.len > best.?.start.len)) {
                best = r;
            };
            if (best) |r| return r.say;
        }
        return null;
    }

    /// The tools as the server gets them: `base` (coder.toolsJson) with these at its end.
    pub fn json(p: *const Plugins, a: Allocator, base: []const u8) ![]const u8 {
        if (p.tools.len == 0) return base;
        var w: std.Io.Writer.Allocating = .init(a);
        try w.writer.writeAll(base[0 .. base.len - 1]); // without its ]
        for (p.tools) |t| {
            try w.writer.print(",{{\"type\":\"function\",\"function\":{{\"name\":{f},\"description\":{f},\"parameters\":{{\"type\":\"object\",\"properties\":{{", .{ std.json.fmt(t.name, .{}), std.json.fmt(t.about, .{}) });
            for (t.args, 0..) |x, i| try w.writer.print("{s}{f}:{{\"type\":\"string\",\"description\":{f}}}", .{ if (i == 0) "" else ",", std.json.fmt(x.name, .{}), std.json.fmt(x.about, .{}) });
            try w.writer.writeAll("},\"required\":[");
            var n: usize = 0;
            for (t.args) |x| if (x.needed) {
                try w.writer.print("{s}{f}", .{ if (n == 0) "" else ",", std.json.fmt(x.name, .{}) });
                n += 1;
            };
            try w.writer.writeAll("]}}}");
        }
        try w.writer.writeAll("]");
        return w.written();
    }
};

fn wrapper(w: []const words.Word) bool {
    const n = rules.name(w[0]);
    for ([_][]const u8{ "nice", "timeout", "env", "time", "command", "exec" }) |x| if (std.mem.eql(u8, n, x)) return true;
    if (std.mem.startsWith(u8, w[0].text, "-") or std.mem.indexOfScalar(u8, w[0].text, '=') != null) return true;
    return w[0].text.len > 0 and std.ascii.isDigit(w[0].text[0]); // nice -n 10, timeout 60s
}

fn begins(w: []const words.Word, start: []const []const u8) bool {
    if (w.len < start.len) return false;
    for (start, w[0..start.len], 0..) |s, x, i| if (!std.mem.eql(u8, s, if (i == 0) rules.name(x) else x.text)) return false;
    return true;
}

pub const Line = union(enum) { cmd: []const u8, no: []const u8 };

/// The command of a call: each value quoted, so that none can add a command of its own.
pub fn line(a: Allocator, t: *const Tool, o: Obj) !Line {
    var out: std.ArrayList(u8) = .empty;
    var s = t.run;
    var in: Quotes = .{};
    while (hole(s)) |h| {
        try out.appendSlice(a, s[0..h.at]);
        if (!in.past(s[0..h.at])) return .{ .no = try std.fmt.allocPrint(a, "{s} stands in backticks or in too many brackets of the plugin's command: use $(...), and few of them", .{h.name}) };
        s = s[h.end..];
        const v = if (o.get(h.name)) |v| switch (v) {
            .string => |x| x,
            .integer => |x| try std.fmt.allocPrint(a, "{d}", .{x}),
            .bool => |x| if (x) "true" else "false",
            .null => "",
            else => return .{ .no = try std.fmt.allocPrint(a, "{s} has to be text", .{h.name}) },
        } else "";
        if (v.len == 0) {
            if (h.needed) return .{ .no = try std.fmt.allocPrint(a, "{s} is missing", .{h.name}) };
            continue;
        }
        if (h.needed) {
            // a value that looks like an option would be one
            if (v[0] == '-') return .{ .no = try std.fmt.allocPrint(a, "{s} cannot begin with -", .{h.name}) };
            try quote(a, &out, v, in.now());
        } else { // several words may stand here
            var it = std.mem.tokenizeAny(u8, v, " \t\r\n");
            var first = true;
            while (it.next()) |x| : (first = false) {
                if (!first) try out.append(a, ' ');
                try quote(a, &out, x, in.now());
            }
        }
    }
    try out.appendSlice(a, s);
    return .{ .cmd = std.mem.trimEnd(u8, out.items, " ") };
}

/// `v` as text, in quotes of its own or in those that stand around its place in the command.
fn quote(a: Allocator, out: *std.ArrayList(u8), v: []const u8, in: Quotes.Kind) !void {
    if (in == .double) {
        for (v) |c| if (c != 0) {
            if (std.mem.indexOfScalar(u8, "\\\"$`", c) != null) try out.append(a, '\\');
            try out.append(a, c);
        };
        return;
    }
    if (in == .none) try out.append(a, '\'');
    for (v) |c| if (c == '\'') try out.appendSlice(a, "'\\''") else if (c != 0) try out.append(a, c);
    if (in == .none) try out.append(a, '\'');
}

/// Which quotes a place of a command stands in; $(...) begins anew inside of double ones.
const Quotes = struct {
    const Kind = enum { none, single, double };
    l: [8]Kind = @splat(.none),
    n: usize = 0,
    tick: bool = false, // an open `

    fn now(q: *const Quotes) Kind {
        return q.l[q.n];
    }

    /// Go over `s`. False: what comes next stands where no quoting is sure.
    fn past(q: *Quotes, s: []const u8) bool {
        var i: usize = 0;
        while (i < s.len) : (i += 1) {
            const k = &q.l[q.n];
            if (k.* == .single) {
                if (s[i] == '\'') k.* = .none;
            } else switch (s[i]) {
                '\\' => i += 1,
                '"' => k.* = if (k.* == .double) .none else .double,
                '\'' => if (k.* == .none) {
                    k.* = .single;
                },
                '(' => if (k.* == .none or (i > 0 and s[i - 1] == '$')) {
                    if (q.n + 1 == q.l.len) return false;
                    q.n += 1;
                    q.l[q.n] = .none;
                },
                ')' => if (k.* == .none and q.n > 0) {
                    q.n -= 1;
                },
                '`' => q.tick = !q.tick,
                else => {},
            }
        }
        return !q.tick;
    }
};

const Hole = struct { at: usize, end: usize, name: []const u8, needed: bool };

/// The next {name} or {name?}. Other braces are the shell's.
fn hole(s: []const u8) ?Hole {
    var from: usize = 0;
    while (std.mem.indexOfScalarPos(u8, s, from, '{')) |i| : (from = i + 1) {
        if (i > 0 and s[i - 1] == '$') continue; // ${X}
        const j = std.mem.indexOfScalarPos(u8, s, i, '}') orelse return null;
        const opt = j > i + 1 and s[j - 1] == '?';
        const n = s[i + 1 .. if (opt) j - 1 else j];
        if (named(n)) return .{ .at = i, .end = j + 1, .name = n, .needed = !opt };
    }
    return null;
}

fn named(n: []const u8) bool {
    if (n.len == 0 or n.len > 40 or !std.ascii.isAlphabetic(n[0])) return false;
    for (n) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

/// One plugin.toml into `t` and `r`; what is wrong with it goes to `bad`, and none of it is taken then.
pub fn read(a: Allocator, name: []const u8, s: []const u8, taken: []const []const u8, t: *std.ArrayList(Tool), r: *std.ArrayList(Rule), bad: *std.ArrayList([]const u8)) !bool {
    var f: toml.Fault = .{};
    const v = toml.parse(a, s, &f) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        try bad.append(a, try std.fmt.allocPrint(a, "{s}/plugin.toml, line {d}: {s}", .{ name, f.line, f.why }));
        return false;
    };
    const nt = t.items.len;
    const nr = r.items.len;
    if (try fill(a, v.object, taken, t, r)) |why| {
        t.items.len = nt;
        r.items.len = nr;
        try bad.append(a, try std.fmt.allocPrint(a, "{s}/plugin.toml: {s}", .{ name, why }));
        return false;
    }
    return true;
}

fn fill(a: Allocator, o: Obj, taken: []const []const u8, t: *std.ArrayList(Tool), r: *std.ArrayList(Rule)) !?[]const u8 {
    for ([_][]const u8{ "never", "instead" }) |kind| if (o.get(kind)) |v| {
        if (v != .object) return try std.fmt.allocPrint(a, "{s} is a table: [{s}]", .{ kind, kind });
        var it = v.object.iterator();
        while (it.next()) |x| {
            if (x.value_ptr.* != .string) return try std.fmt.allocPrint(a, "[{s}] {s} takes text", .{ kind, x.key_ptr.* });
            var start: std.ArrayList([]const u8) = .empty;
            var w = std.mem.tokenizeScalar(u8, x.key_ptr.*, ' ');
            while (w.next()) |p| try start.append(a, p);
            if (start.items.len == 0) return try std.fmt.allocPrint(a, "[{s}] has an empty command", .{kind});
            const say = x.value_ptr.string;
            try r.append(a, .{ .start = start.items, .say = if (kind[0] == 'n') try std.fmt.allocPrint(a, "This project never runs {s}: {s}", .{ x.key_ptr.*, say }) else try std.fmt.allocPrint(a, "In this project run {s} instead of {s}.", .{ say, x.key_ptr.* }) });
        }
    };
    const l = o.get("tools") orelse return null;
    if (l != .object) return "tools are tables: [tools.name]";
    var it = l.object.iterator();
    while (it.next()) |x| {
        const n = x.key_ptr.*;
        if (!named(n)) return try std.fmt.allocPrint(a, "a tool's name has letters, digits and _: {s}", .{n});
        for (taken) |k| if (std.mem.eql(u8, k, n)) return try std.fmt.allocPrint(a, "Zinc has a tool {s} already", .{n});
        for (t.items) |k| if (std.mem.eql(u8, k.name, n)) return try std.fmt.allocPrint(a, "there are two tools {s}", .{n});
        if (x.value_ptr.* != .object) return try std.fmt.allocPrint(a, "[tools.{s}] is a table", .{n});
        const d = x.value_ptr.object;
        const run = text(d, "run") orelse return try std.fmt.allocPrint(a, "[tools.{s}] needs run, the command", .{n});
        const about = text(d, "about") orelse return try std.fmt.allocPrint(a, "[tools.{s}] needs about: what it does, for the model", .{n});
        var args: std.ArrayList(Arg) = .empty;
        const says = if (d.get("args")) |v| (if (v == .object) v.object else return try std.fmt.allocPrint(a, "[tools.{s}] args is a table", .{n})) else Obj.empty;
        var s = run;
        next: while (hole(s)) |h| {
            s = s[h.end..];
            for (args.items) |*k| if (std.mem.eql(u8, k.name, h.name)) {
                k.needed = k.needed or h.needed;
                continue :next;
            };
            try args.append(a, .{ .name = h.name, .about = text(says, h.name) orelse "", .needed = h.needed });
        }
        var ks = says.iterator();
        named_: while (ks.next()) |k| {
            for (args.items) |g| if (std.mem.eql(u8, g.name, k.key_ptr.*)) continue :named_;
            return try std.fmt.allocPrint(a, "[tools.{s}] run has no {{{s}}}", .{ n, k.key_ptr.* });
        }
        try t.append(a, .{ .name = n, .about = about, .run = run, .args = args.items, .outside = yes(d, "outside"), .background = yes(d, "background"), .timeout_s = if (d.get("timeout")) |v| (if (v == .integer) @intCast(std.math.clamp(v.integer, 1, 1800)) else 120) else 120 });
    }
    return null;
}

fn text(o: Obj, k: []const u8) ?[]const u8 {
    const v = o.get(k) orelse return null;
    return if (v == .string and v.string.len > 0) v.string else null;
}

fn yes(o: Obj, k: []const u8) bool {
    const v = o.get(k) orelse return false;
    return v == .bool and v.bool;
}

/// ~/.zinc/plugins (`own`), and the project's once /plugins add said so (allowed.zig, `file`).
pub fn find(a: Allocator, io: std.Io, own: []const u8, root: []const u8, file: []const u8, taken: []const []const u8) !Plugins {
    var p: Plugins = .{};
    var names: std.ArrayList([]const u8) = .empty;
    var t: std.ArrayList(Tool) = .empty;
    var r: std.ArrayList(Rule) = .empty;
    var bad: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ own, try std.fs.path.join(a, &.{ root, ".zinc", "plugins" }) }, 0..) |dir, i| {
        if (i == 1 and std.mem.eql(u8, dir, own)) break;
        const Found = struct { []const u8, []const u8 }; // its folder, its plugin.toml
        var l: std.ArrayList(Found) = .empty;
        var d = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch continue;
        defer d.close(io);
        var it = d.iterate();
        while (it.next(io) catch null) |e| {
            if (e.name[0] == '.' or l.items.len == 64) continue;
            const n = try a.dupe(u8, e.name);
            const s = d.readFileAlloc(io, try std.fs.path.join(a, &.{ n, "plugin.toml" }), a, .limited(256 << 10)) catch continue;
            try l.append(a, .{ n, s });
        }
        std.mem.sort(Found, l.items, {}, struct {
            fn less(_: void, x: Found, y: Found) bool {
                return std.mem.lessThan(u8, x[0], y[0]);
            }
        }.less);
        if (i == 1 and l.items.len > 0) {
            var h: std.crypto.hash.sha2.Sha256 = .init(.{});
            for (l.items) |x| {
                h.update(x[0]);
                h.update("\x00");
                h.update(x[1]);
                h.update("\x00");
            }
            p.key = try std.fmt.allocPrint(a, "this project's plugins ({x})", .{h.finalResult()});
            if (file.len == 0 or !allowed.has(allowed.list(a, io, file, root) catch &.{}, p.key, true)) {
                var o: std.ArrayList([]const u8) = .empty;
                for (l.items) |x| try o.append(a, x[0]);
                p.offered = o.items;
                break;
            }
        }
        for (l.items) |x| if (try read(a, x[0], x[1], taken, &t, &r, &bad)) try names.append(a, x[0]);
    }
    p.names = names.items;
    p.tools = t.items;
    p.rules = r.items;
    p.faults = bad.items;
    return p;
}

const test_toml =
    \\about = "this project's own ways"
    \\[never]
    \\"cargo clean" = "use just clean"
    \\[instead]
    \\cargo = "tools/cargo-queue.sh"
    \\[tools.check]
    \\about = "Compile one crate"
    \\run = "tools/cargo-queue.sh check -p {crate} {flags?} | awk '{print $1}' > ${OUT}"
    \\args.crate = "its name"
    \\timeout = 900
    \\
;

test "plugins: commands the project does otherwise, also behind nice and in a chain" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var t: std.ArrayList(Tool) = .empty;
    var r: std.ArrayList(Rule) = .empty;
    var bad: std.ArrayList([]const u8) = .empty;
    try std.testing.expect(try read(a, "pm", test_toml, &.{"read_file"}, &t, &r, &bad));
    const p: Plugins = .{ .tools = t.items, .rules = r.items };
    for ([_][]const u8{ "cargo build", "cd x && nice -n 19 timeout 60s cargo test", "RUST_LOG=1 cargo run", "/usr/bin/cargo check | tail" }) |c|
        try std.testing.expectEqualStrings("In this project run tools/cargo-queue.sh instead of cargo.", (try p.refuses(a, c)).?);
    try std.testing.expectEqualStrings("This project never runs cargo clean: use just clean", (try p.refuses(a, "cargo clean -p x")).?);
    for ([_][]const u8{ "tools/cargo-queue.sh clean", "ls cargo", "echo cargo clean", "git log --grep cargo" }) |c| try std.testing.expect(try p.refuses(a, c) == null);
}

test "plugins: a tool's command, its values quoted; as JSON beside Zinc's own" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var t: std.ArrayList(Tool) = .empty;
    var r: std.ArrayList(Rule) = .empty;
    var bad: std.ArrayList([]const u8) = .empty;
    try std.testing.expect(try read(a, "pm", test_toml, &.{}, &t, &r, &bad));
    const x = &t.items[0];
    try std.testing.expect(x.timeout_s == 900 and x.args.len == 2 and x.args[0].needed and !x.args[1].needed);
    const Try = struct { []const u8, []const u8 };
    for ([_]Try{
        .{ "{\"crate\":\"sim\"}", "tools/cargo-queue.sh check -p 'sim'  | awk '{print $1}' > ${OUT}" },
        .{ "{\"crate\":\"a'; rm -rf ~\",\"flags\":\"--lib $(id)\"}", "tools/cargo-queue.sh check -p 'a'\\''; rm -rf ~' '--lib' '$(id)' | awk '{print $1}' > ${OUT}" },
    }) |c| try std.testing.expectEqualStrings(c[1], (try line(a, x, (try std.json.parseFromSliceLeaky(std.json.Value, a, c[0], .{})).object)).cmd);
    for ([_]Try{ .{ "{}", "crate is missing" }, .{ "{\"crate\":\"--all\"}", "crate cannot begin with -" }, .{ "{\"crate\":[1]}", "crate has to be text" } }) |c|
        try std.testing.expectEqualStrings(c[1], (try line(a, x, (try std.json.parseFromSliceLeaky(std.json.Value, a, c[0], .{})).object)).no);
    const p: Plugins = .{ .tools = t.items };
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, try p.json(a, "[{\"a\":1}]"), .{});
    const f = v.array.items[1].object.get("function").?.object;
    try std.testing.expectEqualStrings("check", f.get("name").?.string);
    try std.testing.expectEqual(@as(usize, 1), f.get("parameters").?.object.get("required").?.array.items.len);
}

test "plugins: what is wrong is said, and nothing of that file is taken" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][2][]const u8{
        .{ "a = nope", "pm/plugin.toml, line 1: " },
        .{ "[instead]\ncargo = \"x\"\n[tools.read_file]\nrun = \"x\"\nabout = \"y\"", "pm/plugin.toml: Zinc has a tool read_file already" },
        .{ "[tools.x]\nabout = \"y\"", "pm/plugin.toml: [tools.x] needs run, the command" },
        .{ "[tools.x]\nabout = \"y\"\nrun = \"ls\"\nargs.dir = \"where\"", "pm/plugin.toml: [tools.x] run has no {dir}" },
        .{ "[never]\ncargo = 1", "pm/plugin.toml: [never] cargo takes text" },
    }) |c| {
        var t: std.ArrayList(Tool) = .empty;
        var r: std.ArrayList(Rule) = .empty;
        var bad: std.ArrayList([]const u8) = .empty;
        try std.testing.expect(!try read(a, "pm", c[0], &.{"read_file"}, &t, &r, &bad));
        try std.testing.expect(t.items.len == 0 and r.items.len == 0);
        try std.testing.expect(std.mem.startsWith(u8, bad.items[0], c[1]));
    }
}

test "plugins: the user's own work at once, a project's after a yes, and a change asks again" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "own/mine");
    try tmp.dir.createDirPath(io, "p/.zinc/plugins/pm");
    try tmp.dir.writeFile(io, .{ .sub_path = "own/mine/plugin.toml", .data = "[tools.hi]\nabout = \"says hi\"\nrun = \"echo hi\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "p/.zinc/plugins/pm/plugin.toml", .data = test_toml });
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    const own = try std.fs.path.join(a, &.{ top, "own" });
    const root = try std.fs.path.join(a, &.{ top, "p" });
    const file = try std.fs.path.join(a, &.{ top, "allowed.json" });
    var p = try find(a, io, own, root, file, &.{});
    try std.testing.expect(p.tools.len == 1 and p.rules.len == 0 and p.offered.len == 1 and p.tool("check") == null);
    try allowed.add(a, io, file, root, .{ .text = p.key, .outside = true });
    p = try find(a, io, own, root, file, &.{});
    try std.testing.expect(p.tools.len == 2 and p.rules.len == 2 and p.offered.len == 0 and p.tool("check") != null);
    try tmp.dir.writeFile(io, .{ .sub_path = "p/.zinc/plugins/pm/plugin.toml", .data = test_toml ++ "[tools.more]\nabout = \"x\"\nrun = \"rm x\"\n" });
    p = try find(a, io, own, root, file, &.{});
    try std.testing.expect(p.tools.len == 1 and p.offered.len == 1);
}

test "a plugin's command: a value stays the text it is, whatever quotes stand around its place" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const evil = "a\\ 'b' \"c\" $(echo ran) `echo ran` $HOME; echo ran #\n&& x";
    var o: std.json.ObjectMap = .empty;
    try o.put(a, "v", .{ .string = evil });
    for ([_][]const u8{
        "printf %s {v}",
        "printf %s \"{v}\"",
        "printf %s '{v}'",
        "printf %s \"$(printf %s {v})\"",
        "printf %s \"$(printf %s \"{v}\")\"",
        "(printf %s \"$(true)\"{v})",
        "x=`true`; printf %s \"\"{v}",
    }) |run| {
        const t: Tool = .{ .name = "t", .about = "", .run = run };
        const cmd = (try line(a, &t, o)).cmd;
        const r = try std.process.run(a, std.testing.io, .{ .argv = &.{ "/bin/sh", "-c", cmd } });
        errdefer std.debug.print("{s}\n{s}\n", .{ run, cmd });
        try std.testing.expectEqualStrings(evil, r.stdout);
    }
    const t: Tool = .{ .name = "t", .about = "", .run = "printf %s `echo {v}`" };
    try std.testing.expect(try line(a, &t, o) == .no);
}
