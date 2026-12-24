//! A running exchange on disk, step by step: `<id>.live` beside the stored conversation, one
//! message a line as it goes to the server. The store itself gets the exchange when it is over
//! (saved.zig) and this file goes. Found at a resume, the chat was killed in the middle: what is
//! in it comes back, and the model can go on. The chat that writes it holds its lock: another
//! window with the same chat neither writes over it nor takes it for what a killed one left.
const std = @import("std");
const convo = @import("convo.zig");
const Chat = @import("repl.zig").Chat;
const win = @import("builtin").os.tag == .windows;

fn path(c: *Chat, a: std.mem.Allocator, id: []const u8) !?[]const u8 {
    const st = c.store orelse return null;
    return try std.fmt.allocPrint(a, "{s}/{s}.live", .{ st.dir, id });
}

/// The file of the running exchange, open and locked, and its path.
pub const Live = struct {
    f: std.Io.File,
    p: []u8,

    fn end(l: Live, c: *Chat) void {
        std.Io.Dir.cwd().deleteFile(c.io, l.p) catch {};
        l.leave(c);
    }

    pub fn leave(l: Live, c: *Chat) void {
        l.f.close(c.io);
        c.gpa.free(l.p);
        c.live = null;
    }
};

/// What the next chat has to know of these messages besides their text, or it would be freer than
/// this one: whether text from the web or a private file came in, and what of the user's was pasted.
const Known = struct { web: bool = false, private: bool = false, pasted: []const []const u8 = &.{} };
const known_head = "{\"zinc_known\":";

fn known(c: *Chat, a: std.mem.Allocator, at: usize, w: *std.Io.Writer) !void {
    var k: Known = .{ .web = c.eng == .remote and c.eng.remote.web };
    if (c.coder) |x| k = .{ .web = k.web or x.web, .private = x.private };
    var l: std.ArrayList([]const u8) = .empty;
    for (c.convo.msgs.items[at..]) |*m| if (m.role == .user) try l.appendSlice(a, try c.pasted.in(a, m.content));
    k.pasted = l.items;
    if (k.web or k.private or l.items.len > 0) try w.print("{s}{f}}}\n", .{ known_head, std.json.fmt(k, .{}) });
}

/// Whether the line `l` is such a one; then it holds here, too.
fn knows(c: *Chat, a: std.mem.Allocator, l: []const u8) bool {
    if (!std.mem.startsWith(u8, l, known_head) or l[l.len - 1] != '}') return false;
    const k = std.json.parseFromSliceLeaky(Known, a, l[known_head.len .. l.len - 1], .{ .ignore_unknown_fields = true }) catch return true;
    if (k.web and c.eng == .remote) c.eng.remote.web = true;
    if (c.coder) |x| x.private = x.private or k.private;
    c.pasted.note(c.gpa, k.pasted) catch {};
    return true;
}

/// The messages since the last call. The first of an exchange starts the file anew.
pub fn step(c: *Chat, from: usize) void {
    write(c, from) catch {}; // the chat goes on without
    @import("sent.zig").sync(c);
}

/// The file, locked for this chat; null: another window is in the middle of an exchange.
pub fn mine(io: std.Io, p: []const u8) !?std.Io.File {
    const f = try std.Io.Dir.cwd().createFile(io, p, .{ .truncate = false, .read = true, .permissions = if (win) .default_file else .fromMode(0o600) });
    if (win or (f.tryLock(io, .exclusive) catch true)) return f; // (a lock there is for reading too; and not every drive has them)
    f.close(io);
    return null;
}

fn write(c: *Chat, from: usize) !void {
    const id = c.conv_id orelse return;
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const p = try path(c, a, id) orelse return;
    // (room was made in the middle, and all until then could not be stored: that file stays)
    if (c.live) |l| if (!std.mem.eql(u8, l.p, p)) l.leave(c);
    const first = c.live == null or c.journaled < from or c.journaled > c.convo.msgs.items.len; // of this exchange
    const at = if (first) from else c.journaled;
    if (c.live == null) {
        const f = try mine(c.io, p) orelse return;
        errdefer f.close(c.io);
        const own = try c.gpa.dupe(u8, p);
        c.live = .{ .f = f, .p = own };
    }
    const f = c.live.?.f;
    if (first) try f.setLength(c.io, 0);
    var out: std.Io.Writer.Allocating = .init(a);
    for (c.convo.msgs.items[at..]) |*m| {
        try convo.writeMsg(&out.writer, m, true);
        try out.writer.writeAll("\n");
    }
    try known(c, a, at, &out.writer);
    const end = try f.length(c.io);
    try f.writePositionalAll(c.io, out.written(), end);
    c.journaled = c.convo.msgs.items.len;
}

/// The exchange is in the store.
pub fn done(c: *Chat) void {
    c.journaled = 0;
    if (c.live) |l| return l.end(c);
    // an exchange without steps: there is at most what a killed chat left, taken in by now
    const id = c.conv_id orelse return;
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const st = c.store orelse return;
    const p = std.fmt.bufPrint(&b, "{s}/{s}.live", .{ st.dir, id }) catch return;
    std.Io.Dir.cwd().access(c.io, p, .{}) catch return;
    const f = (mine(c.io, p) catch return) orelse return;
    defer f.close(c.io);
    std.Io.Dir.cwd().deleteFile(c.io, p) catch {};
}

/// What the store has of the last exchange: how many steps, and the first one's id.
pub const Had = struct { steps: usize = 0, first: []const u8 = "" };

/// What a killed chat had done in its last exchange, onto the conversation. The user's message
/// that began it is in the store, and with a broken request the steps until then as well: they
/// are in both. How many messages came back.
pub fn recover(c: *Chat, id: []const u8, had: Had) usize {
    return read(c, id, had) catch 0;
}

fn read(c: *Chat, id: []const u8, had: Had) !usize {
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const p = try path(c, a, id) orelse return 0;
    std.Io.Dir.cwd().access(c.io, p, .{}) catch return 0;
    const f = try mine(c.io, p) orelse return 0; // it is not dead, it is in another window
    defer f.close(c.io);
    const s = std.Io.Dir.cwd().readFileAlloc(c.io, p, a, .limited(256 << 20)) catch return 0;
    var list: std.Io.Writer.Allocating = .init(a);
    try list.writer.writeAll("{\"messages\":[");
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, s, '\n');
    while (it.next()) |l| {
        if (l.len == 0 or knows(c, a, l) or !(std.json.validate(a, l) catch false)) continue; // the last line may be torn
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
    var steps: usize = 0;
    var first: []const u8 = "";
    for (m[0..open]) |x| {
        if (steps == 0 and x.calls.len > 0) first = x.calls[0].id;
        steps += x.calls.len;
    }
    if (had.steps > 0 and std.mem.eql(u8, had.first, first)) {
        if (had.steps >= steps) return 0;
        c.convo.msgs.shrinkRetainingCapacity((c.lastExchange() orelse return 0) + 1); // here they are whole
    }
    for (m[0..open]) |x| try c.convo.add(x);
    return open;
}
