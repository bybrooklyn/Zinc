//! A running exchange on disk, step by step: `<id>.live` beside the stored conversation, one
//! message a line as it goes to the server. The store itself gets the exchange when it is over
//! (saved.zig) and this file goes. Found at a resume, the chat was killed in the middle: what is
//! in it comes back, and the model can go on.
const std = @import("std");
const convo = @import("convo.zig");
const Chat = @import("repl.zig").Chat;
const win = @import("builtin").os.tag == .windows;

fn path(c: *Chat, a: std.mem.Allocator, id: []const u8) !?[]const u8 {
    const st = c.store orelse return null;
    return try std.fmt.allocPrint(a, "{s}/{s}.live", .{ st.dir, id });
}

/// The messages since the last call. The first of an exchange starts the file anew.
pub fn step(c: *Chat, from: usize) void {
    write(c, from) catch {}; // the chat goes on without
}

fn write(c: *Chat, from: usize) !void {
    const id = c.conv_id orelse return;
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const p = try path(c, a, id) orelse return;
    const first = c.journaled < from or c.journaled > c.convo.msgs.items.len; // of this exchange
    const at = if (first) from else c.journaled;
    const f = try std.Io.Dir.cwd().createFile(c.io, p, .{ .truncate = first, .read = true, .permissions = if (win) .default_file else .fromMode(0o600) });
    defer f.close(c.io);
    var out: std.Io.Writer.Allocating = .init(a);
    for (c.convo.msgs.items[at..]) |*m| {
        try convo.writeMsg(&out.writer, m, true);
        try out.writer.writeAll("\n");
    }
    const end = try f.length(c.io);
    try f.writePositionalAll(c.io, out.written(), end);
    c.journaled = c.convo.msgs.items.len;
}

/// The exchange is in the store.
pub fn done(c: *Chat) void {
    c.journaled = 0;
    const id = c.conv_id orelse return;
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const st = c.store orelse return;
    std.Io.Dir.cwd().deleteFile(c.io, std.fmt.bufPrint(&b, "{s}/{s}.live", .{ st.dir, id }) catch return) catch {};
}

/// What a killed chat had done in its last exchange, onto the conversation. The user's message
/// that began it is in the store. How many messages came back.
pub fn recover(c: *Chat, id: []const u8) usize {
    return read(c, id) catch 0;
}

fn read(c: *Chat, id: []const u8) !usize {
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const p = try path(c, a, id) orelse return 0;
    const s = std.Io.Dir.cwd().readFileAlloc(c.io, p, a, .limited(256 << 20)) catch return 0;
    var list: std.Io.Writer.Allocating = .init(a);
    try list.writer.writeAll("{\"messages\":[");
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, s, '\n');
    while (it.next()) |l| {
        if (l.len == 0 or !(std.json.validate(a, l) catch false)) continue; // the last line may be torn
        if (n > 0) try list.writer.writeByte(',');
        try list.writer.writeAll(l);
        n += 1;
    }
    try list.writer.writeAll("]}");
    if (n == 0) return 0;
    var got: convo.Convo = .init(c.gpa);
    defer got.deinit();
    try got.load(list.written());
    const m = got.msgs.items;
    // a call without its result cannot be sent again
    var end = m.len;
    while (end > 0 and m[end - 1].calls.len > 0) end -= 1;
    var open: usize = 0;
    for (m[0..end], 0..) |x, i| if (x.calls.len > 0) {
        var have: usize = 0;
        for (m[i + 1 .. end]) |y| {
            if (y.role != .tool) break;
            have += 1;
        }
        if (have < x.calls.len) {
            open = i;
            break;
        }
    } else {} else open = end;
    for (m[0..open]) |x| try c.convo.add(x);
    return open;
}
