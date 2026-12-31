//! The file that a scenario of the coding agent is about (benchmarks/answer_quality/agent): it stands in the
//! chat as read, the model's edits are applied to it as the agent applies them, and at the
//! end it must be what was asked for. So a copy that is off by one letter counts, and how
//! the change was put (one edit, several, a block by its ends) does not.
const std = @import("std");
const client = @import("client.zig");
const edit = @import("../../../agent_tools/files/edit.zig");
const edits = @import("../../../agent_tools/files/edits.zig");
const coder = @import("../../terminal_chat/coding/coder.zig");
const tools = @import("tools.zig");
const Value = std.json.Value;

pub const system = "You are a coding agent in the user's project folder. Use the tools to look at files, to change them and to run commands. Do what is asked and nothing more, then answer in one or two short sentences.";

pub const File = struct {
    path: []const u8,
    text: []const u8 = "", // "": it is not there yet
    after: []const u8,

    pub fn isDone(f: File) bool {
        return std.mem.eql(u8, std.mem.trimEnd(u8, f.text, "\n"), std.mem.trimEnd(u8, f.after, "\n"));
    }

    fn names(f: File, path: []const u8) bool {
        return std.mem.eql(u8, if (std.mem.startsWith(u8, path, "./")) path[2..] else path, f.path);
    }

    /// The model's call changes the file; false when the agent would have refused it.
    pub fn change(f: *File, a: std.mem.Allocator, call: client.Call) !bool {
        const v = std.json.parseFromSliceLeaky(Value, a, call.arguments, .{}) catch return false;
        if (v != .object) return false;
        const path = client.field(v, "path") orelse return false;
        if (path != .string or !f.names(path.string)) return false;
        if (std.mem.eql(u8, call.name, "write_file")) {
            const c = client.field(v, "content") orelse return false;
            if (c != .string) return false;
            f.text = c.string;
            return true;
        }
        const list = switch (try coder.changes(a, v.object)) {
            .ok => |l| l,
            .no => return false,
        };
        var now = f.text;
        for (list) |e| switch (if (e.until) |u| try edits.between(a, now, e.old, u, e.new) else try edit.apply(a, now, e.old, e.new)) {
            .ok => |r| now = r.text,
            else => return false,
        };
        f.text = now;
        return true;
    }

    /// The chat before the question: the agent has read the file.
    pub fn read(f: File, a: std.mem.Allocator, msgs: *std.ArrayList(client.Msg)) !void {
        if (f.text.len == 0) return;
        const args = try std.json.Stringify.valueAlloc(a, .{ .path = f.path }, .{});
        try msgs.appendSlice(a, &.{
            .{ .role = "user", .content = try std.fmt.allocPrint(a, "Read {s}.", .{f.path}) },
            .{ .role = "assistant", .content = "", .tool_calls = try a.dupe(client.OutCall, &.{.{ .id = "call_read", .function = .{ .name = "read_file", .arguments = args } }}) },
            .{ .role = "tool", .tool_call_id = "call_read", .content = f.text },
            .{ .role = "assistant", .content = "I have read it." },
        });
    }
};

const t = std.testing;

test "agent file: edits land as the agent applies them; a wrong copy or another file does not" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const start: File = .{ .path = "src/a.py", .text = "LIMIT = 30\nre.compile(r\"\\d+\")\n", .after = "LIMIT = 45\nre.compile(r\"\\d{4}\")\n" };
    const Try = struct {
        fn f(al: std.mem.Allocator, file: File, args: []const []const u8) !?bool {
            var x = file;
            for (args) |s| if (!try x.change(al, .{ .name = "edit_file", .arguments = s })) return null;
            return x.isDone();
        }
    };
    const one = "{\"path\":\"./src/a.py\",\"old\":\"LIMIT = 30\",\"new\":\"LIMIT = 45\"}";
    const two = "{\"path\":\"src/a.py\",\"old\":\"\\\\d+\",\"new\":\"\\\\d{4}\"}";
    const both = "{\"path\":\"src/a.py\",\"edits\":[{\"old\":\"30\",\"new\":\"45\"},{\"old\":\"\\\\d+\",\"new\":\"\\\\d{4}\"}]}";
    try t.expectEqual(true, (try Try.f(a, start, &.{ one, two })).?);
    try t.expectEqual(true, (try Try.f(a, start, &.{both})).?);
    try t.expectEqual(false, (try Try.f(a, start, &.{one})).?); // half of it
    try t.expect(try Try.f(a, start, &.{"{\"path\":\"src/a.py\",\"old\":\"LIMIT = 3O\",\"new\":\"LIMIT = 45\"}"}) == null);
    try t.expect(try Try.f(a, start, &.{"{\"path\":\"src/b.py\",\"old\":\"30\",\"new\":\"45\"}"}) == null);
    var new: File = .{ .path = "x.sh", .after = "echo hi\n" };
    try t.expect(try new.change(a, .{ .name = "write_file", .arguments = "{\"path\":\"x.sh\",\"content\":\"echo hi\"}" }) and new.isDone());
}

/// Plays each scenario by its own expected calls; with `slip`, one letter of what it writes is lost.
const Player = struct {
    it: tools.Item,
    at: usize = 0,
    slip: bool,

    pub fn chat(p: *Player, a: std.mem.Allocator, _: []const client.Msg, _: client.Opts) !client.Reply {
        defer p.at += 1;
        const n = p.it.steps.len;
        if (p.at < n) {
            const s = p.it.steps[p.at];
            var o: std.json.ObjectMap = .empty;
            var i = s.args.object.iterator();
            while (i.next()) |e| try o.put(a, e.key_ptr.*, try bare(a, e.value_ptr.*, p.slip));
            return call(a, s.tool, Value{ .object = o });
        }
        if (p.it.file) |f| if (p.at == n) {
            const after = f.after[@intFromBool(p.slip)..];
            if (f.text.len == 0) return call(a, "write_file", .{ .path = f.path, .content = after });
            return call(a, "edit_file", .{ .path = f.path, .edits = [_]struct { old: []const u8, new: []const u8 }{.{ .old = f.text, .new = after }} });
        };
        return .{ .content = if (p.it.answer.len > 0) p.it.answer[0] else "Done." };
    }

    fn call(a: std.mem.Allocator, name: []const u8, args: anytype) !client.Reply {
        return .{ .calls = try a.dupe(client.Call, &.{.{ .name = name, .arguments = try std.json.Stringify.valueAlloc(a, args, .{}) }}) };
    }

    /// An expected value as a model would send it: without the "~" of "contains".
    fn bare(a: std.mem.Allocator, v: Value, slip: bool) !Value {
        switch (v) {
            .string => |s| {
                const b = if (s[0] == '~') s[1..] else s;
                return .{ .string = b[@intFromBool(slip)..] };
            },
            .array => |l| {
                var out: std.json.Array = .init(a);
                for (l.items) |x| try out.append(try bare(a, x, slip));
                return .{ .array = out };
            },
            else => return v,
        }
    }
};

test "agent set: every scenario can be won, and one lost letter loses it" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const set = try @import("bench.zig").agentSet(t.io, a, "benchmarks/answer_quality");
    try t.expect(set.items.len >= 350);
    var lost: usize = 0;
    var tried: usize = 0;
    for (set.items) |it| {
        var log: std.ArrayList(u8) = .empty;
        var p: Player = .{ .it = it, .slip = false };
        const s = try tools.run(a, &p, set.schemas, it, false, 100, &log);
        if (!s.choice or !s.args or !s.answer) std.debug.print("{s}: {any}: {s}\n", .{ it.id, s, log.items });
        try t.expect(s.choice and s.args and s.answer);
        if (it.steps.len == 0 and it.file == null) continue;
        tried += 1;
        p = .{ .it = it, .slip = true };
        const w = try tools.run(a, &p, set.schemas, it, false, 100, &log);
        lost += @intFromBool(!w.args or !w.choice);
    }
    // the few that only name a job have no letters to lose
    try t.expect(lost + 12 >= tried and lost > 300);
}
