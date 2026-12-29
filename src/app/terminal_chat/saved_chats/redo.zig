//! What /undo took, on disk: `<id>.redo` beside the conversation, a line for each exchange, so that
//! /redo has it also when Zinc was closed in between. The files' contents lie with /undo's own
//! (agent_tools/undo/undo.zig); here stand the messages, and which files go back to what. It goes as soon as
//! the chat goes on, like the list itself.
const std = @import("std");
const convo = @import("../convo.zig");
const saved = @import("saved.zig");
const takeback = @import("takeback.zig");
const private = @import("../../../operating_systems/private.zig");
const Item = @import("../../../agent_tools/undo/undo_apply.zig").Item;
const State = @import("../../../agent_tools/undo/undo.zig").State;
const Project = @import("../../../agent_tools/files/project.zig").Project;
const Chat = @import("../repl.zig").Chat;
const Allocator = std.mem.Allocator;
const cwd = std.Io.Dir.cwd;

const To = struct { path: []const u8, from: State, to: State };
const Part = struct { root: []const u8, steps: usize, back: []const To };
const Line = struct { row: usize, files: []const Part, msgs: std.json.Value = .null };

fn path(c: *const Chat, b: []u8, id: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(b, "{s}/{s}.redo", .{ (c.store orelse return null).dir, id }) catch null;
}

/// As the list is now. (Without it /redo works all the same until the chat ends.)
pub fn keep(c: *Chat) void {
    write(c) catch {};
}

fn write(c: *Chat) !void {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const p = path(c, &b, c.conv_id orelse return) orelse return;
    if (c.back.taken.items.len == 0) return gone(c);
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    var out: std.Io.Writer.Allocating = .init(a);
    var row = saved.rowOf(c.convo.msgs.items, c.convo.msgs.items.len);
    var i = c.back.taken.items.len;
    while (i > 0) { // the one that comes back first stands first
        i -= 1;
        const t = &c.back.taken.items[i];
        const parts = try a.alloc(Part, t.files.len);
        for (t.files, parts) |f, *x| {
            const l = try a.alloc(To, f.t.back.len);
            for (f.t.back, l) |y, *z| z.* = .{ .path = y.path, .from = y.from, .to = y.to };
            x.* = .{ .root = f.part.p.root, .steps = f.t.steps, .back = l };
        }
        const head = try std.json.Stringify.valueAlloc(a, .{ .row = row, .files = parts }, .{ .emit_null_optional_fields = false });
        try out.writer.print("{s},\"msgs\":[", .{head[0 .. head.len - 1]});
        for (t.msgs, 0..) |*m, n| {
            if (n > 0) try out.writer.writeByte(',');
            try convo.writeMsg(&out.writer, m, true);
        }
        try out.writer.writeAll("]}\n");
        row += saved.rowOf(t.msgs, t.msgs.len);
    }
    give(c, put, p, out.written());
    c.back.kept = true;
}

/// The chat went on, or the list is empty.
pub fn gone(c: *Chat) void {
    if (!c.back.kept) return;
    c.back.kept = false;
    var b: [std.fs.max_path_bytes]u8 = undefined;
    give(c, delete, path(c, &b, c.conv_id orelse return) orelse return, "");
}

fn give(c: *Chat, do: @import("../../../operating_systems/pen.zig").Do, p: []const u8, bytes: []const u8) void {
    if (c.store) |s| if (s.pen) |x| return x.give(do, p, bytes);
    do(c.gpa, c.io, p, bytes) catch {};
}

fn put(_: Allocator, io: std.Io, p: []const u8, bytes: []const u8) !void {
    private.replace(io, p, bytes) catch {};
}

fn delete(_: Allocator, io: std.Io, p: []const u8, _: []const u8) !void {
    cwd().deleteFile(io, p) catch {};
}

/// The chat `id` goes on: the list as it was. The words of what /redo brings back first; "": nothing.
pub fn restore(c: *Chat, id: []const u8) []const u8 {
    read(c, id) catch c.back.forget(c.gpa);
    if (c.back.taken.items.len == 0) return "";
    const m = &c.back.taken.items[c.back.taken.items.len - 1].msgs[0];
    return std.mem.trim(u8, std.mem.sliceTo(m.request(), '\n'), " \t\r");
}

fn read(c: *Chat, id: []const u8) !void {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const p = path(c, &b, id) orelse return;
    const k = c.coder orelse return;
    const s = cwd().readFileAlloc(c.io, p, c.gpa, .limited(256 << 20)) catch return;
    defer c.gpa.free(s);
    c.back.kept = true;
    var at = c.convo.msgs.items.len;
    var row = saved.rowOf(c.convo.msgs.items, at);
    var it = std.mem.tokenizeScalar(u8, s, '\n');
    while (it.next()) |l| {
        var ar: std.heap.ArenaAllocator = .init(c.gpa);
        errdefer ar.deinit();
        const a = ar.allocator();
        const x = try std.json.parseFromSliceLeaky(Line, a, l, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        if (x.row != row or x.msgs != .array or x.msgs.array.items.len == 0) return error.NotThis; // the chat went on elsewhere
        const msgs = try a.alloc(convo.Msg, x.msgs.array.items.len);
        for (x.msgs.array.items, msgs) |v, *m| m.* = try convo.Convo.read(a, v) orelse return error.NotThis;
        const files = try a.alloc(takeback.Files, x.files.len);
        const parts = try k.parts(a);
        for (x.files, files) |f, *y| {
            const part = for (parts) |q| {
                if (std.mem.eql(u8, q.p.root, f.root)) break q;
            } else return error.NotThis;
            var have = part.p.undo.undone.items.len; // its account has to be there
            for (c.back.taken.items) |t| for (t.files) |z| if (z.part.p == part.p) {
                have -|= z.t.steps;
            };
            if (f.steps > have) return error.NotThis;
            const back = try a.alloc(Item, f.back.len);
            for (f.back, back) |z, *w| w.* = .{ .path = z.path, .from = z.from, .to = z.to };
            y.* = .{ .part = part, .t = .{ .items = &.{}, .back = back, .steps = f.steps } };
        }
        try c.back.taken.insert(c.gpa, 0, .{ .ar = ar, .msgs = msgs, .files = files, .at = at, .read = true });
        at += msgs.len;
        row += saved.rowOf(msgs, msgs.len);
    }
}
