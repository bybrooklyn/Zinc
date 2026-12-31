//! "/superverify count [model]": false alarms, counted over the stored chats before the model
//! pass is ever on. Each lead and finding is a line of audit-count.jsonl; write true or false
//! into its "right" by hand (or have it judged), then count again for the figures.
const std = @import("std");
const audit = @import("audit.zig");
const asks = @import("audit_ask.zig");
const proof = @import("audit_proof.zig");
const convo = @import("../convo.zig");
const Chat = @import("../repl.zig").Chat;
const Allocator = std.mem.Allocator;

const Line = struct { chat: []const u8, kind: []const u8, at: usize, what: []const u8, key: u64, right: ?bool = null };

fn str(o: std.json.ObjectMap, k: []const u8) []const u8 {
    const v = o.get(k) orelse return "";
    return if (v == .string) v.string else "";
}

/// A stored chat as messages: a reply's row holds its steps, each with where in the text it came.
pub fn fromStored(a: Allocator, rows: []const std.json.Value) ![]convo.Msg {
    var out: std.ArrayList(convo.Msg) = .empty;
    for (rows) |row| {
        if (row != .object) continue;
        const o = row.object;
        const role = std.meta.stringToEnum(convo.Role, str(o, "role")) orelse continue;
        const content = str(o, "content");
        const tools = if (o.get("tools")) |t| (if (t == .array) t.array.items else &.{}) else &.{};
        var from: usize = 0;
        for (tools) |t| {
            if (t != .object) continue;
            const s = t.object;
            const at = if (s.get("at")) |v| (if (v == .integer) std.math.cast(usize, v.integer) orelse 0 else 0) else 0;
            const cut = std.math.clamp(at, from, content.len);
            const args = try std.json.Stringify.valueAlloc(a, s.get("args") orelse .null, .{});
            const calls = try a.dupe(convo.Call, &.{.{ .id = str(s, "id"), .name = str(s, "name"), .args = args }});
            try out.append(a, .{ .role = .assistant, .content = content[from..cut], .calls = calls });
            const good = if (s.get("ok")) |v| v == .bool and v.bool else true;
            try out.append(a, .{ .role = .tool, .call_id = str(s, "id"), .content = str(s, "preview"), .step = .{ .sum = str(s, "summary"), .show = "", .ok = good, .ms = 0 } });
            from = cut;
        }
        if (tools.len == 0 or from < content.len) try out.append(a, .{ .role = role, .content = content[from..], .aside = o.get("aside") != null });
    }
    return out.items;
}

pub fn run(c: *Chat, model: bool) !void {
    const store = c.store orelse return c.note("No stored chats.", .{});
    var keep: std.heap.ArenaAllocator = .init(c.gpa);
    defer keep.deinit();
    const a = keep.allocator();
    const path = try std.fmt.allocPrint(a, "{s}/audit-count.jsonl", .{store.dir});
    var lines: std.AutoArrayHashMapUnmanaged(u64, Line) = .empty;
    const old = std.Io.Dir.cwd().readFileAlloc(c.io, path, a, .limited(64 << 20)) catch "";
    var it = std.mem.tokenizeScalar(u8, old, '\n');
    while (it.next()) |l| {
        const x = std.json.parseFromSliceLeaky(Line, a, l, .{ .ignore_unknown_fields = true }) catch continue;
        try lines.put(a, x.key, x);
    }
    const sink = c.sink();
    var chats: usize = 0;
    for (try store.list(a, "")) |e| {
        if (sink.stop(sink.ctx)) break;
        var conv = store.load(c.gpa, e.id) catch continue;
        defer conv.deinit();
        var ar: std.heap.ArenaAllocator = .init(c.gpa);
        defer ar.deinit();
        const x = ar.allocator();
        const msgs = try fromStored(x, conv.msgs.items);
        const leads = try audit.leads(x, msgs);
        chats += 1;
        for (leads) |l| try add(a, &lines, e.id, @tagName(l.kind), l.at, l.what, l.key);
        if (!model or c.eng != .remote or c.eng.remote.far() != null) continue;
        for (try audit.pieces(x, msgs)) |p| {
            const body = try asks.request(x, try asks.question(x, msgs, p, leads), null, c.eng.remote.background);
            const found = try asks.ask(x, c.eng.remote.port, c.eng.remote.key, body, sink.ctx, sink.stop) orelse break;
            for (found) |f| {
                // (a command needs its project as it was: it is listed, and judged by hand)
                if (f.command.len == 0 and !proof.quoted(msgs, f.quote)) continue;
                const what = try std.fmt.allocPrint(x, "{s} | {s}{s}", .{ f.place, f.command, f.quote });
                try add(a, &lines, e.id, if (f.command.len > 0) "finding-command" else "finding-quote", p.from, what, std.hash.Wyhash.hash(p.from, what));
            }
        }
    }
    var w: std.Io.Writer.Allocating = .init(a);
    for (lines.values()) |l| try w.writer.print("{s}\n", .{try std.json.Stringify.valueAlloc(a, l, .{})});
    try std.Io.Dir.cwd().writeFile(c.io, .{ .sub_path = path, .data = w.written() }); // (the store is the user's alone)
    try c.note("{d} chats, {d} lines in {s}", .{ chats, lines.count(), path });
    for ([_][]const u8{ "unproven", "failed", "finding-command", "finding-quote" }) |k| {
        var all: usize = 0;
        var yes: usize = 0;
        var no: usize = 0;
        for (lines.values()) |l| if (std.mem.eql(u8, l.kind, k)) {
            all += 1;
            if (l.right) |r| {
                if (r) yes += 1 else no += 1;
            }
        };
        if (all > 0) try c.note("{s}: {d}, judged {d}, false {d}", .{ k, all, yes + no, no });
    }
}

fn add(a: Allocator, lines: *std.AutoArrayHashMapUnmanaged(u64, Line), chat: []const u8, kind: []const u8, at: usize, what: []const u8, key: u64) !void {
    const k = std.hash.Wyhash.hash(key, chat);
    const g = try lines.getOrPut(a, k);
    if (g.found_existing) return; // (its mark stays)
    g.value_ptr.* = .{ .chat = try a.dupe(u8, chat), .kind = try a.dupe(u8, kind), .at = at, .what = try proof.line(a, try a.dupe(u8, what)), .key = k };
}

test "superverify: a stored chat becomes messages again" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const v = try std.json.parseFromSliceLeaky([]const std.json.Value, a,
        \\[{"role":"user","content":"go"},{"role":"assistant","content":"firstthen","tools":[{"at":0,"id":"0","name":"edit_file","args":{"path":"a.c"},"ok":true,"preview":"Changed a.c"},{"at":5,"id":"1","name":"run_command","args":{"command":"make test"},"ok":false,"preview":"[exit 1]"}]}]
    , .{});
    const m = try fromStored(a, v);
    try std.testing.expectEqual(@as(usize, 6), m.len);
    try std.testing.expectEqualStrings("then", m[5].content);
    try std.testing.expectEqual(audit.Kind.failed, (try audit.leads(a, m))[0].kind);
}
