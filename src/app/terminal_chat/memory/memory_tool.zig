//! The model's own tool for what it remembers (memory.zig). One call saves a note, where the file
//! tools would take a read, a write and a second write to an index: Zinc's own model is small, and
//! forgets the third. Nothing here asks the user: a line says what was remembered, it opens, and /undo
//! takes it back.
const std = @import("std");
const tool = @import("../../../agent_tools/tool.zig");
const memory = @import("memory.zig");
const safe = @import("memory_safe.zig");
const coder = @import("../coding/coder.zig");
const Coder = coder.Coder;
const Sink = @import("../turn.zig").Sink;
const Note = memory.Note;
const Result = tool.Result;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const name = "memory";

pub const json =
    \\{"type":"function","function":{"name":"memory","description":"Your notes for later chats with this user. Save one by yourself, without asking, only when a later chat would go wrong or ask again without it: how they want the work done and why, a decision that stays, who they are, where something is. Most chats leave no note. When they say to remember something, save it at once. One fact a note, short, in your own words and not a copy of theirs, with the point of it and not the moment it came up. Look at your notes first: save under the same name to change one, delete one that turned out wrong. Not for what the files, git or AGENTS.md say, what matters only now, a passing remark or a mood, and never for a password or key. Do not announce or explain it: the user sees a line.","parameters":{"type":"object","properties":{"do":{"type":"string","enum":["save","read","delete"]},"name":{"type":"string","description":"two to four words: short-answers"},"fact":{"type":"string","description":"one short sentence in your own words, true also in a month. Later chats see it from the start"},"more":{"type":"string","description":"only if one sentence is too little: the reason, how to apply it, names, a date as 2026-12-25"},"type":{"type":"string","enum":["user","feedback","project","reference"],"description":"user: who they are. feedback: how they want you to work. project: plans and decisions. reference: where things are"},"everywhere":{"type":"boolean","description":"true: it holds in every project, not only in this one"}},"required":["do","name"]}}}
;

/// `tools`, a list as JSON, with this one at its end.
pub fn with(a: Allocator, tools: []const u8) ![]const u8 {
    return std.mem.concat(a, u8, &.{ tools[0 .. tools.len - 1], ",", json, "]" });
}

const remembered = "Remembered: ";
const forgot = "Forgot: ";
const waiting = "Waits for your yes in /memory: ";
const refused = "Not remembered: ";
const kept = "Not forgotten: ";

/// Whether the step has a line of its own on the screen: whatever a later chat will know.
pub fn stands(tool_: []const u8, sum: []const u8) bool {
    if (!eql(u8, tool_, name)) return false;
    for ([_][]const u8{ remembered, forgot, waiting, refused, kept }) |s| if (std.mem.startsWith(u8, sum, s)) return true;
    return false;
}

fn said(a: Allocator, what: []const u8, fact: []const u8, comptime text: []const u8, args: anytype) !Result {
    return .{ .text = try std.fmt.allocPrint(a, text, args), .summary = try std.mem.concat(a, u8, &.{ what, try memory.cut(a, fact, 200) }) };
}

fn quiet(a: Allocator, sum: []const u8, comptime text: []const u8, args: anytype) !Result {
    return .{ .text = try std.fmt.allocPrint(a, text, args), .summary = sum };
}

pub fn call(c: *Coder, a: Allocator, o: std.json.ObjectMap, sink: Sink) !Result {
    const m = c.memory orelse return coder.bad(a, name, "there is none in this chat");
    if (!m.on) return quiet(a, "Read no notes: they are switched off", "The user switched the memory off. Nothing is saved or read.", .{});
    const root = if (c.ground) |g| (if (g.now) |r| r.project.root else null) else c.project.root;
    const key = if (root) |r| try memory.keyOf(a, c.project.io, r, c.home) else "";
    const fact = try memory.flat(a, tool.str(o, "fact") orelse "");
    const more = std.mem.trim(u8, tool.str(o, "more") orelse "", " \t\r\n");
    const do = tool.str(o, "do") orelse if (fact.len + more.len > 0) "save" else "read";
    const id = try memory.slug(a, tool.str(o, "name") orelse "");
    if (eql(u8, do, "read")) return read(m, a, key, id);
    if (c.helper) return .{ .ok = false, .text = "A subagent changes no notes. Put what should be remembered into your answer.", .summary = "Could not save a note: a subagent does not" };
    const f = try m.lock(a) orelse return coder.bad(a, name, "another chat is writing its notes just now: try again");
    defer f.close(c.project.io);
    if (eql(u8, do, "delete")) return delete(c, m, a, key, id);
    if (!eql(u8, do, "save")) return coder.bad(a, name, "do is save, read or delete");
    return save(c, m, a, o, key, id, fact, more, sink);
}

fn find(all: []const Note, id: []const u8, everywhere: ?bool) ?*const Note {
    var got: ?*const Note = null; // (the project's goes before)
    for (all) |*n| if (!n.waits and eql(u8, n.name, id) and (everywhere == null or n.everywhere == everywhere.?)) {
        got = n;
    };
    return got;
}

fn save(c: *Coder, m: *memory.Memory, a: Allocator, o: std.json.ObjectMap, key: []const u8, id_: []const u8, fact_: []const u8, more_: []const u8, sink: Sink) !Result {
    var fact = fact_;
    var more = more_;
    if (fact.len == 0) { // (the first sentence of what there is)
        const i = std.mem.indexOfAny(u8, more, "\n") orelse more.len;
        fact = try memory.flat(a, more[0..i]);
        more = std.mem.trim(u8, more[i..], " \r\n");
    }
    if (fact.len == 0) return coder.bad(a, name, "fact is missing");
    if (fact.len + more.len > memory.most_more) return coder.bad(a, name, "too long: one fact, in a few sentences");
    var id = id_;
    if (id.len == 0) id = try memory.slug(a, fact[0..@min(fact.len, 30)]);
    if (id.len == 0) return coder.bad(a, name, "name is missing");
    if (try safe.login(c, a, try std.mem.concat(a, u8, &.{ fact, "\n", more }), sink)) return said(a, refused, "it holds a login", "Not saved: it holds a login or looks like one. Never save those. You may save where it is kept.", .{});

    const all = try m.list(a, key);
    const known = find(all, id, null);
    var n: Note = .{ .name = id, .fact = fact, .more = more };
    n.kind = if (tool.str(o, "type")) |t| std.meta.stringToEnum(memory.Kind, t) orelse .project else if (known) |k| k.kind else .project;
    n.everywhere = if (o.get("everywhere") != null) tool.yes(o, "everywhere") else if (known) |k| k.everywhere else n.kind == .user;
    if (key.len == 0) n.everywhere = true; // in no project

    // whose words it is
    const whole = if (more.len > 0) try std.mem.concat(a, u8, &.{ fact, " ", more }) else fact;
    const own = !safe.read(c) or (try safe.mine(c, a, fact) and try safe.mine(c, a, whole));
    var narrowed = false;
    if (!own) {
        if (safe.foreign(c) or key.len == 0) n.waits = true else if (n.everywhere) {
            n.everywhere = false;
            narrowed = true;
        }
    }
    if (n.waits) {
        try m.save(a, c.project, key, &n);
        return said(a, waiting, fact, "Kept back: this chat holds text that is not the user's (from the web, a tool or a private file), and this is not in their own words. It counts once they say yes in /memory. Do not save it again.", .{});
    }

    const old = find(all, id, n.everywhere);
    if (old) |x| {
        if (eql(u8, x.fact, fact) and eql(u8, x.more, more) and x.kind == n.kind) return quiet(a, "Read a note: it says so already", "It says so already.", .{});
        if (!m.seen(x)) { // more in it than the model knows, or another chat was here
            try m.knows(x);
            return quiet(a, try std.fmt.allocPrint(a, "Read the note {s}", .{id}), "Nothing is saved yet: there is a note of that name, and you had not seen all of it. It says:\n{s}\nSave again with all that should stay, or take another name.", .{try shown(a, x)});
        }
    }
    try m.save(a, c.project, key, &n);
    // one fact stands in one place
    if (n.everywhere) if (find(all, id, false)) |x| m.forget(a, c.project, key, x) catch {};

    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "Saved as {s}, {s}.", .{ id, if (n.everywhere) "for every project" else "for this project" });
    if (narrowed) try out.appendSlice(a, " Not for every project: that takes the user's own words.");
    if (old) |x| try out.print(a, " Until now it said: {s}", .{x.fact});
    for (all) |*x| if (!x.waits and !eql(u8, x.name, id) and try safe.alike(a, x.fact, fact)) {
        try out.print(a, " Much like {s}: {s} If both say one thing, delete one.", .{ x.name, x.fact });
        break;
    };
    const past = try m.over(a, try m.list(a, key));
    if (past > 0) try out.print(a, " {d} notes are more than a chat is told in full: join or delete what matters no more.", .{past});
    return said(a, remembered, fact, "{s}", .{out.items});
}

fn delete(c: *Coder, m: *memory.Memory, a: Allocator, key: []const u8, id: []const u8) !Result {
    const all = try m.list(a, key);
    const n = find(all, id, null) orelse return none(a, all, id);
    // (a page could want a rule of the user's out of the way; "forget the short answers" may name it only)
    if ((safe.foreign(c) or (n.everywhere and safe.read(c))) and !try safe.mine(c, a, n.fact) and !try safe.mine(c, a, id))
        return said(a, kept, n.fact, "Not deleted: the user did not ask for it in their own words, and this chat holds text that is not theirs. They can delete it in /memory.", .{});
    try m.forget(a, c.project, key, n);
    return said(a, forgot, n.fact, "Deleted {s}.", .{id});
}

fn read(m: *memory.Memory, a: Allocator, key: []const u8, id: []const u8) !Result {
    const all = try m.list(a, key);
    const n = find(all, id, null) orelse return none(a, all, id);
    try m.knows(n);
    return quiet(a, try std.fmt.allocPrint(a, "Read the note {s}", .{id}), "{s}", .{try shown(a, n)});
}

fn none(a: Allocator, all: []const Note, id: []const u8) !Result {
    var out: std.ArrayList(u8) = .empty;
    for (all) |n| if (!n.waits) try out.print(a, "{s}{s}", .{ if (out.items.len > 0) ", " else "", n.name });
    if (out.items.len == 0) return quiet(a, "Read no notes: there are none yet", "There are no notes yet.", .{});
    return quiet(a, try std.fmt.allocPrint(a, "Read the names of {d} notes", .{all.len}), "{s}{s}{s}There are: {s}", .{ if (id.len > 0) "There is no note " else "", id, if (id.len > 0) ". " else "", out.items });
}

fn shown(a: Allocator, n: *const Note) ![]const u8 {
    return std.fmt.allocPrint(a, "{s} ({t}, {s}, saved {s}): {s}{s}{s}", .{ n.name, n.kind, if (n.everywhere) "every project" else "this project", try day(a, n.at), n.fact, if (n.more.len > 0) "\n" else "", n.more });
}

/// "2026-12-25"
pub fn day(a: Allocator, ns: i96) ![]const u8 {
    const e: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, @divFloor(ns, std.time.ns_per_s))) };
    const y = e.getEpochDay().calculateYearDay();
    const d = y.calculateMonthDay();
    return std.fmt.allocPrint(a, "{d}-{d:0>2}-{d:0>2}", .{ y.year, d.month.numeric(), d.day_index + 1 });
}

test {
    _ = safe;
    _ = @import("memory_test.zig");
}
