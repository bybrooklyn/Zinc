//! What another program can ask Zinc for over MCP: do a task, look and answer, go on with a
//! session. Three tools in few words: the other program pays for them in every chat it has.
const std = @import("std");
const wire = @import("wire.zig");
const Allocator = std.mem.Allocator;

pub const max_prompt = 256 << 10;

pub const Ask = struct {
    kind: enum { task, look, reply },
    folder: []const u8 = "", // of a task or a look
    session: []const u8 = "", // of a reply
    prompt: []const u8,
    change: bool = false, // a reply that may change files though the session only looked
};

const folder = "\"folder\":{\"type\":\"string\",\"description\":\"the project's folder, a full path\"}";
const shape = "\"inputSchema\":{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{";

/// The result of tools/list, without its braces. Always the same bytes.
pub const list = "\"tools\":[" ++
    "{\"name\":\"task\",\"title\":\"Give Zinc a task\",\"description\":\"Zinc works on a task in a project folder: it edits files and runs commands, kept to that folder, until it is done. That can take many minutes. It knows only the folder and what you write here. It does not push, publish or change anything elsewhere: it says what is left for you. You get its answer, the changed files, the commands with their exit codes, and a session to go on with.\"," ++
    shape ++ folder ++ ",\"prompt\":{\"type\":\"string\",\"description\":\"the whole task, and how to check it\"}},\"required\":[\"folder\",\"prompt\"]},\"annotations\":{\"readOnlyHint\":false,\"destructiveHint\":true,\"idempotentHint\":false,\"openWorldHint\":true}}," ++
    "{\"name\":\"look\",\"title\":\"Ask Zinc\",\"description\":\"Zinc reads a project folder and answers: a review, a search, an explanation. It changes nothing.\"," ++
    shape ++ folder ++ ",\"prompt\":{\"type\":\"string\"}},\"required\":[\"folder\",\"prompt\"]},\"annotations\":{\"readOnlyHint\":true,\"openWorldHint\":true}}," ++
    "{\"name\":\"reply\",\"title\":\"Go on with a session\",\"description\":\"Go on with a session of task or look. Zinc still knows what it did there.\"," ++
    shape ++ "\"session\":{\"type\":\"string\"},\"prompt\":{\"type\":\"string\"},\"change\":{\"type\":\"boolean\",\"description\":\"true: from now on a session of look may change files\"}},\"required\":[\"session\",\"prompt\"]},\"annotations\":{\"readOnlyHint\":false,\"destructiveHint\":true,\"idempotentHint\":false,\"openWorldHint\":true}}]";

pub const Read = union(enum) {
    ask: Ask,
    unknown, // no such tool
    wrong: []const u8, // for the model that asked: it can mend this
};

pub fn read(a: Allocator, r: *const wire.Request) Allocator.Error!Read {
    const o = r.args();
    var x: Ask = .{ .kind = std.meta.stringToEnum(@FieldType(Ask, "kind"), r.name()) orelse return .unknown, .prompt = "" };
    for (o.keys(), o.values()) |k, v| {
        const text: ?*[]const u8 = if (std.mem.eql(u8, k, "prompt")) &x.prompt else if (x.kind != .reply and std.mem.eql(u8, k, "folder")) &x.folder else if (x.kind == .reply and std.mem.eql(u8, k, "session")) &x.session else null;
        if (text) |t| {
            if (v != .string) return .{ .wrong = try std.fmt.allocPrint(a, "{s} has to be a string.", .{k}) };
            t.* = v.string;
        } else if (x.kind == .reply and std.mem.eql(u8, k, "change")) {
            if (v != .bool) return .{ .wrong = "change has to be true or false." };
            x.change = v.bool;
        } else return .{ .wrong = try std.fmt.allocPrint(a, "{s} takes no argument of this name: {s}", .{ @tagName(x.kind), k[0..@min(k.len, 60)] }) };
    }
    if (std.mem.trim(u8, x.prompt, " \t\r\n").len == 0) return .{ .wrong = "prompt is missing: say what Zinc should do." };
    if (x.prompt.len > max_prompt) return .{ .wrong = "prompt is too long: at most 256 KB. Put long text into a file of the project and name it." };
    if (std.mem.indexOfScalar(u8, x.prompt, 0) != null) return .{ .wrong = "prompt holds a NUL byte." };
    if (x.kind == .reply) {
        if (x.session.len == 0) return .{ .wrong = "session is missing: task and look give one with their answer." };
    } else if (x.folder.len == 0) return .{ .wrong = "folder is missing: the full path of the project." };
    return .{ .ask = x };
}

test "mcp server: the tools are valid JSON, few and short; their arguments are checked" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, "{" ++ list ++ "}", .{});
    const l = v.object.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), l.len);
    try std.testing.expect(list.len < 2600); // about 600 tokens in every chat of the other program
    try std.testing.expect(l[1].object.get("annotations").?.object.get("readOnlyHint").?.bool);
    const T = struct { []const u8, []const u8, ?[]const u8 };
    for ([_]T{
        .{ "task", "{\"folder\":\"/p\",\"prompt\":\"x\"}", null },
        .{ "reply", "{\"session\":\"c1\",\"prompt\":\"x\",\"change\":true}", null },
        .{ "task", "{\"folder\":\"/p\"}", "prompt is missing" },
        .{ "task", "{\"prompt\":\"x\"}", "folder is missing" },
        .{ "look", "{\"folder\":3,\"prompt\":\"x\"}", "folder has to be a string" },
        .{ "reply", "{\"prompt\":\"x\"}", "session is missing" },
        // nothing here says yes to a risky step
        .{ "task", "{\"folder\":\"/p\",\"prompt\":\"x\",\"allow_push\":true}", "no argument of this name: allow_push" },
        .{ "task", "{\"folder\":\"/p\",\"prompt\":\"x\",\"change\":true}", "no argument of this name" },
    }) |t| {
        const r: wire.Request = .{ .id = .{ .integer = 1 }, .method = "tools/call", .era = .modern, .params = (try std.json.parseFromSliceLeaky(std.json.Value, a, try std.fmt.allocPrint(a, "{{\"name\":\"{s}\",\"arguments\":{s}}}", .{ t[0], t[1] }), .{})).object };
        const got = try read(a, &r);
        if (t[2]) |w| try std.testing.expect(std.mem.indexOf(u8, got.wrong, w) != null) else try std.testing.expect(got == .ask);
    }
    try std.testing.expect(try read(a, &.{ .id = .{ .integer = 1 }, .method = "tools/call", .era = .modern }) == .unknown);
}
