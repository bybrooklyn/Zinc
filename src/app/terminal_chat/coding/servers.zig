//! The language servers of a chat (agent_tools/code_lookup/lsp.zig): one starts with the first change to a file of its
//! language, and what it finds new goes into that change's own result, so the model mends it without
//! a reply in between. The change waits 1.5 s at the most, and not at all for a server that took
//! longer the last time: then it stands under the next result.
//! They run where run_command does and by its rules: one that runs code of the project (Rust's build
//! scripts) does not start in Manual unless that is allowed for good, none while planning, and none
//! that a plugin or a hook refuses. None starts that would push the model out of memory.
const std = @import("std");
const lsp = @import("../../../agent_tools/code_lookup/lsp.zig");
const table = @import("../../../agent_tools/code_lookup/lsp_servers.zig");
const shell = @import("../../../agent_tools/shell/shell.zig");
const errors = @import("../../../agent_tools/shell/errors.zig");
const asks = @import("../../../agent_tools/code_lookup/lsp_ask.zig");
const listing = @import("../../../agent_tools/undo/listing.zig");
const tool = @import("../../../agent_tools/tool.zig");
const settings = @import("../../../agent_tools/permissions/settings.zig");
const check = @import("check.zig");
const Plan = @import("../../../agent_tools/files/project.zig").Project.Plan;
const Result = @import("../../../agent_tools/tool.zig").Result;
const Coder = @import("coder.zig").Coder;
const bad = @import("coder.zig").bad;
const Sink = @import("../turn.zig").Sink;
const Allocator = std.mem.Allocator;

const wait_ms = 1500;
const most = 3; // at once
const spare_mb = 2048; // stay free for the user's programs

pub const Pool = struct {
    live: std.ArrayList(Live) = .empty,
    n: u32 = 0,

    const Live = struct {
        s: *const table.Server,
        dir: []const u8, // whole
        k: ?*lsp.Client = null,
        fell: u8 = 0, // times it ended by itself
        no: []const u8 = "", // why there is none
        said: bool = false, // the user knows that
        asked: i64 = 0,
    };

    pub fn deinit(p: *Pool, gpa: Allocator) void {
        for (p.live.items) |*x| {
            if (x.k) |k| k.deinit();
            gpa.free(x.dir);
            gpa.free(x.no);
        }
        p.live.deinit(gpa);
        p.* = .{};
    }

    fn refuse(x: *Live, gpa: Allocator, why: []const u8) !void {
        const own = try gpa.dupe(u8, why);
        gpa.free(x.no);
        x.no = own;
    }
};

pub fn on(c: *const Coder) bool {
    return (settings.lsp() orelse (c.lsp or (@import("builtin").is_test and table.stand_in != null))) and !c.helper and c.cache != null and !c.bare() and !c.planning;
}

/// Makes the change as `make` does, and adds what a server finds.
pub fn change(c: *Coder, a: Allocator, plan: Plan, sink: Sink, make: *const fn (*Coder, Allocator, Plan, Sink) anyerror!Result) !Result {
    const s = table.of(plan.rel) orelse return make(c, a, plan, sink);
    const x = try of(c, a, s, plan.rel, sink);
    const k = x.k orelse {
        var r = try make(c, a, plan, sink);
        if (r.ok and x.no.len > 0 and !x.said) {
            x.said = true;
            r.summary = try std.fmt.allocPrint(a, "{s}. {s} did not start: {s}", .{ std.mem.trimEnd(u8, r.summary, "."), s.name, x.no });
        }
        return r;
    };
    const more = check.later(c, a, plan.rel, false); // of the same reply: it may not fit together yet
    const took = k.took();
    const quick = took == null or took.? < wait_ms;
    // when it answers in time the check of the one file says nothing that it does not
    var r = if (took != null and quick and !more) blk: {
        const was = c.project.own_check;
        c.project.own_check = false;
        defer c.project.own_check = was;
        break :blk try c.project.commit(a, plan);
    } else try make(c, a, plan, sink);
    if (!r.ok) return r;
    const seq = try k.change(.{ .path = try std.fs.path.join(a, &.{ c.project.root, plan.rel }), .before = plan.before, .after = plan.after, .said = try lines(c, a, plan.rel, r.text) });
    if (more or !quick or !(k.wait(seq, wait_ms, sink.stop, sink.ctx) or k.some(seq))) return r;
    const n = try k.take(a);
    const text = try say(c, a, s.name, n, false);
    if (text.len == 0) return r;
    r.text = try std.fmt.allocPrint(a, "{s}\n{s}", .{ r.text, text });
    if (n.n > 0) r.summary = try std.fmt.allocPrint(a, "{s}, with {d} new error{s}", .{ std.mem.trimEnd(u8, r.summary, "."), n.n, if (n.n == 1) "" else "s" });
    return r;
}

pub const name = "symbol"; // the tool
pub const json =
    \\{"type":"function","function":{"name":"symbol","description":"Ask the language server about a name in the code: where it is declared, every use of it, its type and comment, or rename it everywhere. It knows scopes and types; search only knows text.","parameters":{"type":"object","properties":{"do":{"type":"string","enum":["definition","references","hover","symbols","rename"]},"name":{"type":"string","description":"total, or Store::total"},"path":{"type":"string","description":"a file it stands in, when the name is common. symbols with a path and no name: what that file declares"},"to":{"type":"string","description":"rename: the new name"}},"required":["do"]}}}
;

/// Whether the tool is offered in this chat: there is a server for a language of the project.
pub fn offered(c: *const Coder, a: Allocator) !bool {
    if (!on(c)) return false;
    for (&table.all) |*s| if (try table.command(a, c.project.io, s) != null and try speaks(c, a, s)) return true;
    return false;
}

/// Whether the project has files of its language.
fn speaks(c: *const Coder, a: Allocator, s: *const table.Server) !bool {
    var it = std.mem.tokenizeScalar(u8, s.marks, ' ');
    while (it.next()) |m| if (c.project.dir.access(c.project.io, m, .{})) |_| return true else |_| {};
    if (comptime !listing.works) return false;
    const list = listing.take(a, c.project.io, c.project.dir, listing.Repo.find(a, c.project.io, c.project.root) catch null, c.home, .{ .files = 5000, .ms = 100 }) catch return false;
    for (list.all.items) |x| if (x.kind == .file and x.out == .no and s.id(x.path) != null) return true;
    return false;
}

/// The tool: a name, and what is asked about it.
pub fn ask(c: *Coder, a: Allocator, o: std.json.ObjectMap, sink: Sink) !Result {
    const q_name = std.mem.trim(u8, tool.str(o, "name") orelse "", " ");
    const what = std.meta.stringToEnum(asks.Do, tool.str(o, "do") orelse "definition") orelse return bad(a, name, "do is definition, references, hover, symbols or rename");
    const given = tool.str(o, "path") orelse "";
    const to = std.mem.trim(u8, tool.str(o, "to") orelse "", " ");
    if (!on(c)) return bad(a, name, "there is no language server here: use search");
    if (q_name.len == 0 and !(what == .symbols and given.len > 0)) return bad(a, name, "name is missing");
    if (what == .rename and !isName(to)) return bad(a, name, "to is missing, or is no name");
    var rel: []const u8 = given;
    if (std.mem.startsWith(u8, rel, c.project.root)) rel = std.mem.trimStart(u8, rel[c.project.root.len..], "/");
    while (std.mem.startsWith(u8, rel, "./")) rel = rel[2..];
    if (rel.len > 0) {
        if (std.fs.path.isAbsolute(rel) or std.mem.indexOf(u8, rel, "..") != null) return bad(a, name, "path is not in the project");
        c.project.dir.access(c.project.io, rel, .{}) catch return bad(a, name, try std.fmt.allocPrint(a, "there is no file {s}", .{rel}));
    }
    var no: []const u8 = "";
    var tried = false;
    for (&table.all) |*s0| {
        const s = if (@import("builtin").is_test and table.stand_in != null) table.stand_in.?.s else s0;
        if (rel.len > 0 and s.id(rel) == null) continue;
        if (rel.len == 0 and !try speaks(c, a, s)) continue;
        const x = try of(c, a, s, if (rel.len > 0) rel else "", sink);
        const k = x.k orelse {
            if (x.no.len > 0) no = try std.fmt.allocPrint(a, "{s} did not start: {s}. ", .{ s.name, x.no });
            continue;
        };
        tried = true;
        const got = try k.question(a, .{ .do = what, .name = q_name, .path = if (rel.len > 0) try std.fs.path.join(a, &.{ c.project.root, rel }) else "", .to = to }, if (k.loaded.load(.acquire)) 15_000 else 60_000, sink.stop, sink.ctx) orelse {
            no = try std.fmt.allocPrint(a, "{s} did not answer in time. ", .{s.name});
            continue;
        };
        if (!got.ok) {
            no = try std.fmt.allocPrint(a, "{s} ", .{got.text});
            if (@import("builtin").is_test and table.stand_in != null) break;
            continue;
        }
        if (what == .rename) return rename(c, a, k, s.name, q_name, to, got, sink);
        return .{ .text = got.text, .summary = try std.fmt.allocPrint(a, "Looked up {s}", .{if (q_name.len > 0) q_name else rel}) };
    }
    if (!tried and no.len == 0) no = "There is no language server for this: use search. ";
    return .{ .ok = false, .text = std.mem.trimEnd(u8, no, " "), .summary = try std.fmt.allocPrint(a, "Nothing found for {s}", .{if (q_name.len > 0) q_name else rel}) };
}

fn isName(s: []const u8) bool {
    if (s.len == 0 or s.len > 200 or std.ascii.isDigit(s[0])) return false;
    for (s) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '$' and ch < 0x80) return false;
    return true;
}

/// Each file goes the way of any change: /undo has it, and Manual asks first.
fn rename(c: *Coder, a: Allocator, k: *lsp.Client, who: []const u8, from: []const u8, to: []const u8, got: asks.Answer, sink: Sink) !Result {
    if (c.planning) return .{ .ok = false, .text = "Plan mode is on: no file is changed. Put this change into the plan.", .summary = "Left the name alone while planning" };
    var plans: std.ArrayList(Plan) = .empty;
    for (got.edits) |e| {
        if (std.mem.eql(u8, e.before, e.after)) continue;
        switch (try c.project.planEdits(a, e.path[c.project.root.len + 1 ..], &.{.{ .old = e.before, .new = e.after }})) {
            .plan => |p| try plans.append(a, p),
            .no => |r| return r,
        }
    }
    const files = plans.items;
    if (files.len == 0) return .{ .ok = false, .text = "Nothing changes.", .summary = "Nothing to rename" };
    if (c.mode == .manual and !c.always and !c.yolo) {
        for (files) |p| if (sink.diff) |f| try f(sink.ctx, try std.mem.concat(a, u8, &.{ "Change ", p.rel }), p.diff);
        switch (try c.question(a, "edit_file", .{ .ask = try std.fmt.allocPrint(a, "Rename {s} to {s} in {d} file{s}?", .{ from, to, files.len, if (files.len == 1) "" else "s" }), .always = "" }, sink)) {
            .yes, .always => {},
            .no => |w| return .{ .ok = false, .text = w orelse "The user said no to this change. Ask what they want instead.", .summary = "Not renamed" },
        }
    }
    const was = c.project.own_check;
    c.project.own_check = false;
    defer c.project.own_check = was;
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "Renamed {s} to {s} in {d} file{s}:", .{ from, to, files.len, if (files.len == 1) "" else "s" });
    var diff: std.ArrayList(u8) = .empty;
    var seq: u64 = 0;
    for (files, 0..) |p, i| {
        const r = try c.project.commit(a, p);
        if (!r.ok) return .{ .ok = false, .text = try std.fmt.allocPrint(a, "{s}\nThe {d} files before it are renamed, the others are not.", .{ r.text, i }), .summary = r.summary };
        try out.print(a, " {s}", .{p.rel});
        try diff.appendSlice(a, p.diff);
        seq = try k.change(.{ .path = try std.fs.path.join(a, &.{ c.project.root, p.rel }), .before = p.before, .after = p.after });
    }
    if (got.text.len > 0) try out.print(a, "\n{s}", .{got.text});
    if (k.wait(seq, wait_ms, sink.stop, sink.ctx) or k.some(seq)) {
        const said = try say(c, a, who, try k.take(a), false);
        if (said.len > 0) try out.print(a, "\n{s}", .{said});
    }
    return .{ .text = out.items, .summary = try std.fmt.allocPrint(a, "Renamed {s} to {s} in {d} file{s}", .{ from, to, files.len, if (files.len == 1) "" else "s" }), .preview = diff.items };
}

/// What came too late for the change it is about. "": nothing.
pub fn news(c: *Coder, a: Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (c.servers.live.items) |x| {
        const k = x.k orelse continue;
        if (!k.waiting()) continue;
        const n = try k.take(a);
        if (n.n > 0) try out.print(a, "{s}\n", .{try say(c, a, x.s.name, n, true)});
    }
    return out.items;
}

/// For /config: "Off", or which ones the user has.
pub fn short(a: Allocator, io: std.Io, wanted: bool) ![]const u8 {
    if (!(settings.lsp() orelse wanted)) return "Off";
    var out: std.ArrayList(u8) = .empty;
    for (&table.all) |*s| if (try table.command(a, io, s)) |_| try out.print(a, "{s}{s}", .{ if (out.items.len > 0) ", " else "", s.name });
    return if (out.items.len > 0) out.items else "On, but none is installed";
}

/// And each language with its server, or how to get one.
pub fn listed(a: Allocator, io: std.Io, c: ?*const Coder) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for ([_]bool{ true, false }) |have| for (&table.all) |*s| {
        if ((try table.command(a, io, s) != null) != have) continue;
        const why = if (c) |k| for (k.servers.live.items) |x| {
            if (x.s == s and x.no.len > 0 and x.k == null) break x.no;
        } else "" else "";
        if (out.items.len > 0) try out.append(a, '\n');
        try out.print(a, "{s: <26}{s}{s}{s}{s}", .{ s.lang, if (have) s.name else "not installed: ", if (have) "" else s.get, if (why.len > 0) ", did not start: " else "", why });
    };
    return out.items;
}

fn say(c: *Coder, a: Allocator, who: []const u8, n: lsp.News, late: bool) ![]const u8 {
    const one = n.n == 1;
    const still = if (n.still_n == 0) "" else try std.fmt.allocPrint(a, "{d} error{s} from before {s} still there: {s}", .{ n.still_n, if (n.still_n == 1) "" else "s", if (n.still_n == 1) "is" else "are", n.still });
    if (n.n > 0) {
        const f = try errors.find(a, n.raw, c.project.root);
        const told = try errors.tell(a, f.lines, f.all, c.project.root, c.project.io);
        return std.fmt.allocPrint(a, "[{s} finds {d} error{s} that {s} not there before{s}]\n{s}{s}{s}{s}", .{ who, n.n, if (one) "" else "s", if (one) "was" else "were", if (late) " your last change" else "", told, if (still.len > 0) "\n[" else "", still, if (still.len > 0) "]" else "" });
    }
    if (late or !n.whole) return "";
    if (still.len > 0) return std.fmt.allocPrint(a, "[{s} finds nothing new. {s}]", .{ who, still });
    return if (n.clear) std.fmt.allocPrint(a, "[{s} finds no errors any more. No test has run]", .{who}) else "";
}

/// The lines of the file whose errors stand in the result already.
fn lines(c: *Coder, a: Allocator, rel: []const u8, text: []const u8) ![]const u32 {
    if (std.mem.indexOf(u8, text, "error") == null) return &.{};
    var out: std.ArrayList(u32) = .empty;
    for ((try errors.find(a, text, c.project.root)).all) |b| if (b.line > 0 and std.mem.eql(u8, b.file, rel)) try out.append(a, b.line);
    return out.items;
}

/// The server for a file: the one that runs, or a new one, or why there is none.
fn of(c: *Coder, a: Allocator, s: *const table.Server, rel: []const u8, sink: Sink) !*Pool.Live {
    const gpa = c.project.gpa;
    const p = &c.servers;
    const dir = try std.fs.path.join(a, &.{ c.project.root, try rootOf(c, a, s, rel) });
    const at = std.mem.trimEnd(u8, dir, "/.");
    const now = shell.ms(c.project.io);
    const x = for (p.live.items) |*x| {
        if (x.s == s and std.mem.eql(u8, x.dir, at)) break x;
    } else blk: {
        const own = try gpa.dupe(u8, at);
        errdefer gpa.free(own);
        try p.live.append(gpa, .{ .s = s, .dir = own });
        break :blk &p.live.items[p.live.items.len - 1];
    };
    defer x.asked = now;
    if (x.k) |k| {
        if (!k.done.load(.acquire)) return x;
        if (!k.idle) {
            x.fell += 1;
            try Pool.refuse(x, gpa, k.why);
        }
        k.deinit();
        x.k = null;
    }
    if (x.fell > 1 or (x.fell == 1 and std.mem.indexOf(u8, x.no, "memory") != null)) return x; // once more, and no third time
    const cmd = try table.command(a, c.project.io, s) orelse return x; // the user has none: nothing to say
    const plain = s.cmds[0][0 .. std.mem.indexOfScalar(u8, s.cmds[0], ' ') orelse s.cmds[0].len];
    if (!try check.mayRun(c, a, plain, s.pure, sink)) return x;
    const free = room(c, a);
    const fit = switch (try table.fit(a, c.project.io, s, x.dir, c.cache.?, c.home, free)) {
        .ok => |f| f,
        .needs => |mb| {
            try Pool.refuse(x, gpa, try std.fmt.allocPrint(a, "it needs some {d} MB of memory here, and {d} MB are free beside the model", .{ mb, free }));
            return x;
        },
    };
    fewer(p, x);
    p.n += 1;
    x.k = lsp.Client.start(gpa, c.project.io, .{
        .server = s,
        .command = cmd,
        .root = c.project.root,
        .dir = x.dir,
        .cache = c.cache.?,
        .tmp = try std.fmt.allocPrint(a, "{s}-lsp-{d}-{d}", .{ c.cache.?, @import("../../../operating_systems/pc.zig").c.getpid(), p.n }),
        .home = c.home,
        .held = c.held,
        .mem_mb = @min(s.most_mb, free, @max(fit.mb * 2, 1024)),
        .init = fit.init,
        .own_crates = fit.own_crates,
    }) catch |e| {
        x.fell += 1;
        try Pool.refuse(x, gpa, @errorName(e));
        return x;
    };
    return x;
}

/// The one that was not needed for longest makes room.
fn fewer(p: *Pool, for_: *const Pool.Live) void {
    var n: usize = 0;
    var old: ?*Pool.Live = null;
    for (p.live.items) |*x| if (x.k != null and x != for_) {
        n += 1;
        if (old == null or x.asked < old.?.asked) old = x;
    };
    if (n < most) return;
    old.?.k.?.deinit();
    old.?.k = null;
}

/// The outermost folder from the project's own down to the file that has a mark of the server's.
fn rootOf(c: *Coder, a: Allocator, s: *const table.Server, rel: []const u8) ![]const u8 {
    var end: usize = 0;
    while (true) {
        const d = if (end == 0) "." else rel[0..end];
        var it = std.mem.tokenizeScalar(u8, s.marks, ' ');
        while (it.next()) |m| if (c.project.dir.access(c.project.io, try std.fs.path.join(a, &.{ d, m }), .{})) |_| return d else |_| {};
        end = std.mem.indexOfScalarPos(u8, rel, if (end == 0) 0 else end + 1, '/') orelse return ".";
    }
}

/// MB that a server may have: what is free without the pages of the model's files, which are free
/// only by name, and without what the user's other programs should find.
fn room(c: *Coder, a: Allocator) u32 {
    const free = (if (@import("../../../operating_systems/os.zig").macMem()) |m| m.avail else shell.available(c.project.io)) >> 20;
    const model = if (c.chat) |x| modelMb(a, c.project.io, x.server.port) else 0;
    return @intCast(@min(free -| model -| spare_mb, std.math.maxInt(u32)));
}

fn modelMb(a: Allocator, io: std.Io, port: u16) u64 {
    const running = @import("../../commands/server/running.zig");
    const h = running.probe(a, port) orelse return 0;
    const pid = h.get("pid") orelse return 0;
    if (pid != .integer or pid.integer <= 0 or pid.integer > std.math.maxInt(i32) or !running.alive(@intCast(pid.integer))) return 0; // on another computer
    if (comptime @import("builtin").os.tag == .macos) return @import("../../../agent_tools/sandbox/mac_procs.zig").filePages(@intCast(pid.integer)) >> 20;
    var b: [4096]u8 = undefined;
    const path = std.fmt.allocPrint(a, "/proc/{d}/status", .{pid.integer}) catch return 0;
    const s = std.Io.Dir.cwd().readFile(io, path, &b) catch return 0;
    return (field(s, "RssFile:") -| field(s, "VmLck:")) >> 10;
}

fn field(s: []const u8, row: []const u8) u64 {
    const at = std.mem.indexOf(u8, s, row) orelse return 0;
    var it = std.mem.tokenizeAny(u8, s[at + row.len ..], " \t");
    return std.fmt.parseInt(u64, it.next() orelse return 0, 10) catch 0;
}

test "servers: what the model hears of what one finds" {
    var h: @import("../permissions/ground_test.zig").House = undefined;
    try h.init();
    defer h.deinit();
    const a = h.ar.allocator();
    const eq = std.testing.expectEqualStrings;
    try eq("[clangd finds nothing new. 1 error from before is still there: a.c:3]", try say(&h.k, a, "clangd", .{ .still = "a.c:3", .still_n = 1, .whole = true }, false));
    try eq("[clangd finds no errors any more. No test has run]", try say(&h.k, a, "clangd", .{ .clear = true, .whole = true }, false));
    for ([_]lsp.News{ .{ .whole = true }, .{ .still = "a.c:3", .still_n = 1 } }) |n| try eq("", try say(&h.k, a, "clangd", n, false));
    const s = try say(&h.k, a, "clangd", .{ .raw = "x.c:2:5: error: no such name\nx.c:9:1: error: too few arguments\n", .n = 2, .still = "a.c:3", .still_n = 1, .whole = true }, true);
    try std.testing.expect(std.mem.startsWith(u8, s, "[clangd finds 2 errors that were not there before your last change]\nx.c:2:5: error: no such name\n"));
    try std.testing.expect(std.mem.endsWith(u8, s, "\n[1 error from before is still there: a.c:3]"));
}

test {
    _ = @import("servers_test.zig");
}
