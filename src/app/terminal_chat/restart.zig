//! The program on disk is not the one running here: say so once, between turns, and
//! `/restart` starts the new one with this chat, its mode and its model. Only at rest:
//! typed or queued text is never taken away by it.
const std = @import("std");
const builtin = @import("builtin");
const config = @import("../../config.zig");
const os = @import("../../operating_systems/os.zig");
const Chat = @import("repl.zig").Chat;
const start = @import("saved_chats/start.zig");
const Row = start.Row;

/// What the executable file was when this chat began: replaced means another inode,
/// or another size or time at the same path.
pub const Stamp = struct {
    inode: std.Io.File.INode = 0,
    size: u64 = 0,
    mtime: i96 = 0,
    ok: bool = false,
    path: []const u8 = "", // the file that was stamped (owned by the chat, when set there)

    pub fn of(io: std.Io, path: []const u8) Stamp {
        const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return .{};
        return .{ .inode = st.inode, .size = st.size, .mtime = st.mtime.nanoseconds, .ok = true, .path = path };
    }

    pub fn same(a: Stamp, b: Stamp) bool {
        return a.ok and b.ok and a.inode == b.inode and a.size == b.size and a.mtime == b.mtime;
    }
};

/// This executable's path as it stands on disk now: what /proc/self/exe names after the
/// file was replaced is the old path with " (deleted)" on it, and the path itself is the new one.
pub fn pathOf(buf: []u8) ?[]const u8 {
    return stripDeleted(os.selfExe(buf) orelse return null);
}

pub fn stripDeleted(p: []const u8) []const u8 {
    const gone = " (deleted)";
    return if (std.mem.endsWith(u8, p, gone)) p[0 .. p.len - gone.len] else p;
}

/// Remember the executable as it is now, once: this chat began with it.
pub fn begin(c: *Chat) void {
    if (c.exe_stamp != null) return;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const p = pathOf(&buf) orelse return;
    const own = c.gpa.dupe(u8, p) catch return;
    c.exe_stamp = Stamp.of(c.io, own);
}

/// Whether the file on disk is another one than the stamp, or gone.
pub fn replaced(c: *Chat) bool {
    const was = c.exe_stamp orelse {
        begin(c);
        return false;
    };
    if (!was.ok) return false;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = if (was.path.len > 0) was.path else pathOf(&buf) orelse return false;
    const now = Stamp.of(c.io, path);
    return !now.ok or !was.same(now);
}

/// Between turns, once: the running program is not the one on disk any more.
pub fn check(c: *Chat) !void {
    if (c.exe_told or !replaced(c)) return;
    c.exe_told = true;
    try c.note("Zinc on disk has changed since this chat began. /restart starts the new one and goes on with this chat.", .{});
}

/// What mode the new program starts in, in the words --restart-mode takes.
pub fn modeOf(c: *const Chat) []const u8 {
    const k = c.coder orelse return "auto";
    return if (k.yolo) "yolo" else if (k.planning) "plan" else if (k.mode == .manual) "manual" else "auto";
}

/// `/restart`. True: stay in this chat. False: leave it; the program starts anew on
/// the new file (chat.zig's deferred `then`), resuming this conversation.
pub fn run(c: *Chat) !bool {
    if (builtin.os.tag == .windows or !start.Then.can) {
        try c.note("/restart is not available on this system. Leave with /exit and start zinc again to use the new program.", .{});
        return true;
    }
    if (!c.typed) {
        try c.note("/restart only at this terminal, between turns. Nothing was restarted.", .{});
        return true;
    }
    if (c.refill != null or (if (c.held) |h| h.f(h.ctx) else false)) {
        try c.note("Text waits to be sent, so nothing is restarted. Send it, or clear the line, then /restart.", .{});
        return true;
    }
    if (!replaced(c)) {
        try c.note("Zinc on disk is the one running here. Nothing to restart.", .{});
        return true;
    }
    c.exe_told = true;
    try c.save(); // the older saved copy is what a failure would resume
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    // a learn chat's folder is the learning one the coder works in, not where `zinc learn`
    // was typed; without a coder it is the one under this home's data folder (learn.zig).
    const learn = c.learn_text.len > 0;
    const folder = blk: {
        if (learn) {
            if (c.coder) |k| break :blk k.project.root;
            if (c.home.len > 0) break :blk std.fmt.allocPrint(a, "{s}/{s}/learning/lang/java", .{ c.home, config.dataDirName(c.io, c.home) }) catch {
                try c.note("/restart: the learning folder could not be told. Stay here, or leave with /exit and start zinc again in it.", .{});
                return true;
            };
        }
        break :blk std.Io.Dir.cwd().realPathFileAlloc(c.io, ".", a) catch {
            try c.note("/restart: this folder could not be told. Stay here, or leave with /exit and start zinc again in it.", .{});
            return true;
        };
    };
    var t = start.Then.of(&.{ .folder = folder, .id = c.conv_id orelse "" }) orelse {
        try c.note("/restart: this folder or chat name does not fit. Stay here, or leave with /exit and start zinc again.", .{});
        return true;
    };
    t.setMode(modeOf(c));
    t.learn = learn;
    start.then = t;
    try c.note("Restarting with the new Zinc. This chat goes on there, with its mode and model.", .{});
    return false;
}

test "restart: a replaced program is told once, and a restart keeps folder, chat, mode and model by resuming it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "zn", .data = "old program" });
    var ar: std.heap.ArenaAllocator = .init(a);
    defer ar.deinit();
    const aa = ar.allocator();
    const exe = try tmp.dir.realPathFileAlloc(io, "zn", aa);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var r: @import("who_answers/remote.zig").Remote = .{ .gpa = a, .port = 0 };
    var c = Chat.init(a, io, .{ .remote = &r }, &out.writer, false);
    defer c.deinit();
    c.typed = true;
    c.exe_stamp = Stamp.of(io, exe);
    defer c.exe_stamp.?.path = ""; // the arena's slice: Chat.deinit must not free it
    try check(&c);
    try t.expect(std.mem.indexOf(u8, out.written(), "has changed") == null); // not replaced yet
    try tmp.dir.writeFile(io, .{ .sub_path = "zn", .data = "new program, longer" });
    // a file at the same path that is another one: replaced, said once
    try check(&c);
    try t.expect(std.mem.indexOf(u8, out.written(), "has changed") != null and std.mem.indexOf(u8, out.written(), "/restart") != null);
    const said = out.written().len;
    try check(&c);
    try t.expectEqual(said, out.written().len); // and not again
    // queued text: nothing restarts, and the chat stays
    const Held = struct {
        fn yes(_: *anyopaque) bool {
            return true;
        }
    };
    var dummy: u8 = 0;
    c.held = .{ .ctx = &dummy, .f = Held.yes };
    try t.expect(try run(&c));
    try t.expect(start.then == null);
    try t.expect(std.mem.indexOf(u8, out.written(), "waits to be sent") != null);
    c.held = null;
    // at rest: it leaves this chat, and the new program is to resume it (no id here: none saved yet)
    defer start.then = null;
    try t.expect(!try run(&c));
    try t.expect(start.then != null and !start.then.?.chat);
    try t.expectEqualStrings("auto", start.then.?.modeText());
    try t.expectEqualStrings("/tmp", stripDeleted("/tmp (deleted)")[0..4]);
    try t.expectEqualStrings("/tmp", stripDeleted("/tmp"));
}

test "restart: a learn chat restarts in its learning folder, as a learn chat" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "h/.zinc/learning/lang/java");
    try tmp.dir.writeFile(io, .{ .sub_path = "zn", .data = "old program" });
    var ar: std.heap.ArenaAllocator = .init(a);
    defer ar.deinit();
    const aa = ar.allocator();
    const home = try tmp.dir.realPathFileAlloc(io, "h", aa);
    const exe = try tmp.dir.realPathFileAlloc(io, "zn", aa);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var r: @import("who_answers/remote.zig").Remote = .{ .gpa = a, .port = 0 };
    var c = Chat.init(a, io, .{ .remote = &r }, &out.writer, false);
    defer c.deinit();
    c.typed = true;
    c.learn_text = "TEACH: one idea, then the learner does something."; // what `zinc learn` set (chat.zig)
    c.home = home;
    c.conv_id = try a.dupe(u8, "c9");
    const Project = @import("../../agent_tools/files/project.zig").Project;
    var k: @import("coding/coder.zig").Coder = .{ .project = try Project.onHeap(a, io, try std.fs.path.join(aa, &.{ home, ".zinc/learning/lang/java" })) };
    k.mode = .auto;
    defer k.deinit();
    c.coder = &k;
    defer c.coder = null; // before Chat.deinit, which does not own the coder
    c.exe_stamp = Stamp.of(io, exe);
    defer c.exe_stamp.?.path = ""; // the arena's slice: Chat.deinit must not free it
    try tmp.dir.writeFile(io, .{ .sub_path = "zn", .data = "new program, longer" });
    defer start.then = null;
    try t.expect(!try run(&c)); // it leaves this chat for the new program
    try t.expect(start.then != null);
    try t.expect(start.then.?.learn);
    try t.expectEqualStrings(k.project.root, std.mem.sliceTo(&start.then.?.folder, 0));
    try t.expect(std.mem.endsWith(u8, k.project.root, "/learning/lang/java"));
    // without a coder, the learning folder is the one under the home's data folder
    c.coder = null;
    try tmp.dir.writeFile(io, .{ .sub_path = "zn", .data = "newer program, longer still" });
    try t.expect(!try run(&c));
    try t.expect(start.then.?.learn);
    try t.expectEqualStrings(try std.fs.path.join(aa, &.{ home, ".zinc/learning/lang/java" }), std.mem.sliceTo(&start.then.?.folder, 0));
}

test "restart: the stamp tells a rewritten file from the same one" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try tmp.dir.writeFile(io, .{ .sub_path = "zn", .data = "one" });
    const exe = try tmp.dir.realPathFileAlloc(io, "zn", a);
    const first = Stamp.of(io, exe);
    try t.expect(first.ok and first.same(Stamp.of(io, exe)));
    try tmp.dir.writeFile(io, .{ .sub_path = "zn", .data = "one, but longer" });
    try t.expect(!first.same(Stamp.of(io, exe)));
    try t.expect(!Stamp.of(io, exe).same(.{}));
}
