//! `zinc replay [ID]`: a chat as its model has it (chat/sent.zig), step by step, with what each
//! step added: where its tokens went.
const std = @import("std");
const config = @import("../../../config.zig");
const cli_io = @import("../cli_io.zig");
const convo = @import("../../terminal_chat/convo.zig");
const text = @import("../../terminal_chat/screen/text.zig");
const js = @import("../../../server/api/formats/json_fast.zig");
const cs = @import("../../../server/chat_history/conv_store.zig");

const usage = "usage: zinc replay [ID]\n  a chat step by step, with what each step added; without ID the latest one\n";
const head = "{\"zinc_sent\":1}\n"; // chat/sent.zig's

pub fn run(io: std.Io, gpa: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    if (args.len > 0 and std.mem.startsWith(u8, args[0], "-")) return cli_io.badFlag(out, "replay", args[0], usage);
    if (args.len > 1) return cli_io.badFlag(out, "replay", args[1], usage);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try cs.Store.defaultDir(a, io, config.homeDir());
    const id = if (args.len == 1) args[0] else try latest(io, a, dir) orelse {
        try err.writeAll("zinc replay: there is no conversation to replay yet\n");
        try err.flush();
        return 1;
    };
    if (!cs.validId(id)) { // (it names a file)
        try err.print("zinc replay: '{f}' is not a conversation's ID\n", .{text.safe(id)});
        try err.flush();
        return @backingInt(config.ExitCode.usage);
    }
    show(io, a, dir, id, out) catch |e| {
        const why = switch (e) {
            error.FileNotFound => "has no .sent file",
            error.Unknown => "was written by another version",
            error.WriteFailed => return 0, // piped into head, which has enough
            else => return e,
        };
        try err.print("zinc replay: {s} {s}\n", .{ id, why });
        try err.flush();
        return 1;
    };
    out.flush() catch {};
    return 0;
}

/// The newest conversation that has a .sent file.
fn latest(io: std.Io, a: std.mem.Allocator, dir: []const u8) !?[]const u8 {
    var store: cs.Store = .{ .io = io, .dir = dir };
    for (try store.list(a, "")) |e| {
        std.Io.Dir.cwd().access(io, try std.fmt.allocPrint(a, "{s}/{s}.sent", .{ dir, e.id }), .{}) catch continue;
        return e.id;
    }
    return null;
}

const Row = struct { size: usize, line: []const u8 };

fn bigger(_: void, x: Row, y: Row) bool {
    return x.size > y.size;
}

fn chars(s: []const u8) usize {
    return std.unicode.utf8CountCodepoints(s) catch s.len;
}

/// `s` safe for the terminal, on one line, and not long.
fn short(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    const clean = try std.fmt.allocPrint(a, "{f}", .{text.safe(s)});
    const n = cs.utf8Cut(clean, 60);
    for (clean[0..n]) |*c| if (c.* == '\n' or c.* == '\t') {
        c.* = ' ';
    };
    return std.mem.concat(a, u8, &.{ clean[0..n], if (n < clean.len) "..." else "" });
}

/// Everything is allocated with `a` (an arena).
fn show(io: std.Io, a: std.mem.Allocator, dir: []const u8, id: []const u8, out: *std.Io.Writer) !void {
    const p = try std.fmt.allocPrint(a, "{s}/{s}.sent", .{ dir, id });
    const all = try std.Io.Dir.cwd().readFileAlloc(io, p, a, .limited(1 << 30));
    if (!std.mem.startsWith(u8, all, head)) return error.Unknown;

    var rows: std.ArrayList(Row) = .empty;
    var names: std.StringHashMapUnmanaged([]const u8) = .empty; // a call's id to its tool
    var by: ?[]const u8 = null;
    var total: usize = 0;
    var tool_ms: u64 = 0;
    var failed: usize = 0;
    var from: usize = 0;
    // what has no newline yet is torn
    while (std.mem.indexOfScalarPos(u8, all, from, '\n')) |end| {
        const l = all[from..end];
        from = end + 1;
        if (std.mem.startsWith(u8, l, "{\"zinc_")) continue;
        const v = js.view(a, l) catch |e| if (e == error.OutOfMemory) return e else continue;
        const m = (convo.Convo.read(a, v) catch |e| if (e == error.OutOfMemory) return e else continue) orelse continue;

        var size = chars(m.content);
        var time: []const u8 = "";
        const what = switch (m.role) {
            .user => try std.fmt.allocPrint(a, "you: {s}", .{try short(a, if (m.words()) m.request() else m.content)}),
            .assistant => what: {
                const thinking = chars(m.reasoning);
                var calls: usize = 0;
                for (m.calls) |c| {
                    calls += chars(c.name) + chars(c.args);
                    try names.put(a, c.id, c.name);
                }
                if (by == null or !std.mem.eql(u8, by.?, m.by)) {
                    by = m.by;
                    try out.print("model: {s}\n", .{if (m.by.len > 0) try short(a, m.by) else "Zinc's own"});
                }
                const line = try std.fmt.allocPrint(a, "reply: text {d}, thinking {d}, calls {d}", .{ size, thinking, calls });
                size += thinking + calls;
                break :what line;
            },
            .tool => what: {
                const name = try short(a, names.get(m.call_id) orelse "tool");
                const step = m.step orelse break :what name;
                const ms: u64 = @intCast(@max(0, step.ms));
                tool_ms +|= ms;
                time = try std.fmt.allocPrint(a, "{d} ms", .{ms});
                if (!step.ok) failed += 1;
                break :what try std.fmt.allocPrint(a, "{s}: {s}{s}", .{ name, try short(a, step.sum), if (step.ok) "" else " (failed)" });
            },
        };
        total += size;
        const line = try std.fmt.allocPrint(a, "{d:>4}  {d:>8} chars  ~{d:>6} tok  {s:>10}  {s}\n", .{ rows.items.len + 1, size, size / 4, time, what });
        try out.writeAll(line);
        try rows.append(a, .{ .size = size, .line = line });
    }

    try out.print("\ntotal: {d} steps, {d} chars, about {d} tokens; tools {d} ms, {d} failed\n", .{ rows.items.len, total, total / 4, tool_ms, failed });
    if (rows.items.len == 0) return;
    std.mem.sort(Row, rows.items, {}, bigger); // stable: of two as large the earlier first
    try out.writeAll("\nbiggest steps:\n");
    for (rows.items[0..@min(5, rows.items.len)]) |r| try out.writeAll(r.line);
}

test "a chat's steps, their sizes, the totals and the biggest" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try tmp.dir.writeFile(io, .{ .sub_path = "c1.sent", .data = head ++
        \\{"role":"user","content":"fix\tthe \u001b[31mbug\u001b[0m\nplease"}
        \\{"zinc_gen":1}
        \\{"role":"assistant","content":"Looking.","reasoning_content":"hmm","tool_calls":[{"id":"a","type":"function","function":{"name":"read_file","arguments":"{\"path\":\"a\"}"}}],"zinc_by":"p/one"}
        \\{"role":"tool","content":"0123456789012345678901234567890123456789","tool_call_id":"a","zinc_step":{"sum":"Read a","show":"","ok":false,"ms":12}}
        \\{"role":"assistant","content":"Done."}
        \\{"zinc_state":{}}
        \\
    ++ "{\"role\":\"user\",\"content\":\"to" });
    var out: std.Io.Writer.Allocating = .init(a);
    try show(io, a, dir, "c1", &out.writer);

    const one = "   1        27 chars  ~     6 tok              you: fix the bug please\n";
    const two = "   2        32 chars  ~     8 tok              reply: text 8, thinking 3, calls 21\n";
    const three = "   3        40 chars  ~    10 tok       12 ms  read_file: Read a (failed)\n";
    const four = "   4         5 chars  ~     1 tok              reply: text 5, thinking 0, calls 0\n";
    try std.testing.expectEqualStrings(one ++ "model: p/one\n" ++ two ++ three ++ "model: Zinc's own\n" ++ four ++
        "\ntotal: 4 steps, 104 chars, about 26 tokens; tools 12 ms, 1 failed\n" ++
        "\nbiggest steps:\n" ++ three ++ two ++ one ++ four, out.written());
}
