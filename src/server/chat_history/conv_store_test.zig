//! What must never go wrong with a stored chat: a save that ends in the middle, and the files
//! of older versions.
const std = @import("std");
const cs = @import("conv_store.zig");
const turn_lock = @import("../../operating_systems/turn_lock.zig");
const Store = cs.Store;
const Value = std.json.Value;
const t = std.testing;

const Dir = struct {
    tmp: t.TmpDir,
    ar: std.heap.ArenaAllocator,
    s: Store,

    fn init() !Dir {
        var d: Dir = .{ .tmp = t.tmpDir(.{}), .ar = .init(t.allocator), .s = undefined };
        d.s = .{ .io = t.io, .dir = try std.fmt.allocPrint(d.ar.allocator(), ".zig-cache/tmp/{s}/conv", .{d.tmp.sub_path}) };
        return d;
    }

    fn deinit(d: *Dir) void {
        d.ar.deinit();
        d.tmp.cleanup();
    }

    fn file(d: *Dir, id: []const u8) ![]const u8 {
        return std.fmt.allocPrint(d.ar.allocator(), "{s}/{s}.jsonl", .{ d.s.dir, id });
    }
};

fn said(c: *const cs.Conv, i: usize) []const u8 {
    return cs.str(c.msgs.items[i].object, "content") orelse "";
}

test "store: a save cut off at any byte costs nothing that was there before" {
    var d: Dir = try .init();
    defer d.deinit();
    const a = d.ar.allocator();
    const id = try d.s.create(a, "a chat");
    try d.s.putMsg(a, id, try cs.message(a, "m1", "user", "one"));
    try d.s.putMsg(a, id, try cs.message(a, "m2", "assistant", "first try"));
    const p = try d.file(id);
    const before = try std.Io.Dir.cwd().readFileAlloc(t.io, p, a, .limited(1 << 20));
    // the reply once more, and what comes after it: both are written behind the old text
    try d.s.putMsg(a, id, try cs.message(a, "m2", "assistant", "second \"try\"\n\té"));
    try d.s.putMsg(a, id, try cs.message(a, "m3", "user", "three"));
    const all = try std.Io.Dir.cwd().readFileAlloc(t.io, p, a, .limited(1 << 20));
    try t.expectEqualStrings(before, all[0..before.len]);
    const second = std.mem.indexOfScalarPos(u8, all, before.len, '\n').?; // the end of the first of them
    for (before.len..all.len + 1) |cut| {
        // also as a drive leaves it when the power goes: the length is there, the bytes are not
        for ([_]usize{ 0, 40 }) |zeros| {
            const left = try t.allocator.alloc(u8, cut + zeros);
            defer t.allocator.free(left);
            @memset(left, 0);
            @memcpy(left[0..cut], all[0..cut]);
            try std.Io.Dir.cwd().writeFile(t.io, .{ .sub_path = p, .data = left });
            var c = try d.s.load(t.allocator, id);
            defer c.deinit();
            try t.expect(c.msgs.items.len >= 2);
            try t.expectEqualStrings("a chat", c.title);
            try t.expectEqualStrings("one", said(&c, 0));
            // (a whole line with zeros right behind it is lost with them)
            try t.expectEqualStrings(if (cut >= second + @intFromBool(zeros > 0)) "second \"try\"\n\té" else "first try", said(&c, 1));
            // and the chat goes on
            try d.s.putMsg(t.allocator, id, c.msgs.items[0]);
            var more = try d.s.load(t.allocator, id);
            defer more.deinit();
            try t.expectEqual(c.msgs.items.len, more.msgs.items.len);
        }
    }
}

test "store: a message is the line that 1.1.3 wrote" {
    var d: Dir = try .init();
    defer d.deinit();
    const a = d.ar.allocator();
    const id = try d.s.create(a, "");
    const m = try std.json.parseFromSliceLeaky(Value, a,
        \\{"id":"m1","role":"assistant","content":"a\n\t\"b\" \\ \u001b[0m \u0008 é 日本 😀","time":1798132194714,"tools":[{"at":0,"args":{"n":1.5,"x":null,"l":[]},"ok":true,"ms":-3}],"stats":{}}
    , .{});
    try d.s.putMsg(a, id, m);
    const all = try std.Io.Dir.cwd().readFileAlloc(t.io, try d.file(id), a, .limited(1 << 20));
    const line = try std.json.Stringify.valueAlloc(a, .{ .t = "msg", .msg = m }, .{ .emit_null_optional_fields = false });
    try t.expectEqualStrings(line, std.mem.trimEnd(u8, all[std.mem.indexOfScalar(u8, all, '\n').? + 1 ..], "\n"));
}

/// A chat as 1.1.3 left it: a reply stored twice, a dropped message, a torn line, its index.
const of_113 =
    \\{"t":"conv","id":"c1a2a907dd9a4cf9d6f87a140108","created":1798132194714,"title":"fix the slug test"}
    \\{"t":"msg","msg":{"id":"s1","role":"system","content":"be brief","time":1798132194714}}
    \\{"t":"msg","msg":{"id":"m1","role":"user","content":"fix the \"slug\" test\nplease","time":1798132194714,"settings":{"thinking":"high"}}}
    \\{"t":"msg","msg":{"id":"m2","role":"assistant","content":"I look.","time":1798132194801}}
    \\{"t":"msg","msg":{"id":"m2","role":"assistant","content":"I look.\n\nDone: \u001b[1m3\u001b[0m tests pass. \ud83d\ude00 日本","time":1798132194999,"reasoning":"why\n\tso","tools":[{"at":7,"id":"call_1","name":"read_file","args":{"path":"a.py"},"ok":true,"ms":0,"summary":"Read a.py, 3 lines","show":"","preview":"a.py, 3 lines:\n\tx = 1\n"}]}}
    \\{"t":"msg","msg":{"id":"m3","role":"user","content":"gone","time":1798132195000}}
    \\{"t":"drop","id":"m3"}
    \\{"t":"msg","msg":{"id":"m4","ro
;

test "store: a chat of 1.1.3 opens, is found, and goes on" {
    var d: Dir = try .init();
    defer d.deinit();
    const a = d.ar.allocator();
    const id = "c1a2a907dd9a4cf9d6f87a140108";
    try std.Io.Dir.cwd().createDirPath(t.io, d.s.dir);
    try std.Io.Dir.cwd().writeFile(t.io, .{ .sub_path = try d.file(id), .data = of_113 });
    const index = try std.fmt.allocPrint(a, "[{{\"id\":\"{s}\",\"title\":\"fix the slug test\",\"created\":1798132194714,\"updated\":1798132195000,\"messages\":3,\"preview\":\"be brief\",\"text\":\"be brief\\nfix\\n\",\"bytes\":{d}}}]", .{ id, of_113.len });
    try std.Io.Dir.cwd().writeFile(t.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/index.json", .{d.s.dir}), .data = index });
    const l = try d.s.list(a, "SLUG");
    try t.expectEqual(@as(usize, 1), l.len);
    try t.expectEqual(@as(usize, 3), l[0].messages);
    var c = try d.s.load(t.allocator, id);
    defer c.deinit();
    try t.expectEqual(@as(usize, 3), c.msgs.items.len);
    try t.expectEqualStrings("fix the \"slug\" test\nplease", said(&c, 1));
    try t.expectEqualStrings("I look.\n\nDone: \x1b[1m3\x1b[0m tests pass. 😀 日本", said(&c, 2));
    const step = c.msgs.items[2].object.get("tools").?.array.items[0].object;
    try t.expectEqualStrings("a.py, 3 lines:\n\tx = 1\n", cs.str(step, "preview").?);
    try t.expectEqual(@as(i64, 1798132194714), c.created);
    try d.s.putMsg(a, id, try cs.message(a, "m5", "user", "and now?"));
    var more = try d.s.load(t.allocator, id);
    defer more.deinit();
    try t.expectEqual(@as(usize, 4), more.msgs.items.len);
    try t.expectEqualStrings("and now?", said(&more, 3));
    // the list sees the new message, though only the chat's own file was written
    const again = try d.s.list(a, "and now");
    try t.expectEqual(@as(usize, 1), again.len);
    try t.expectEqual(@as(usize, 4), again[0].messages);
}

test "store: the drive is full in the middle of a save: what was stored stays, and the next save goes on" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const posix = std.posix;
    var d: Dir = try .init();
    defer d.deinit();
    const a = d.ar.allocator();
    const id = try d.s.create(a, "a chat");
    try d.s.putMsg(a, id, try cs.message(a, "m1", "user", "one"));
    try d.s.putMsg(a, id, try cs.message(a, "m2", "assistant", "first try"));
    const p = try d.file(id);
    const size = (try std.Io.Dir.cwd().statFile(t.io, p, .{})).size;
    // no file may grow past a place in the next line: the kernel writes that far, then says no
    var was: posix.Sigaction = undefined;
    posix.sigaction(.XFSZ, &.{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 }, &was);
    defer posix.sigaction(.XFSZ, &was, null);
    const free = try posix.getrlimit(.FSIZE);
    defer posix.setrlimit(.FSIZE, free) catch {};
    for ([_]usize{ 0, 1, 40, 95 }) |more| {
        const before = (try std.Io.Dir.cwd().statFile(t.io, p, .{})).size;
        try posix.setrlimit(.FSIZE, .{ .cur = before + more, .max = free.max });
        const r = d.s.putMsg(a, id, try cs.message(a, "m2", "assistant", "second try, and it is a long one, longer than the places at which the drive is full: xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"));
        try posix.setrlimit(.FSIZE, free);
        try t.expect(if (r) |_| false else |_| true); // the chat hears of it, and tries again at its next save
        var c = try d.s.load(t.allocator, id);
        defer c.deinit();
        try t.expectEqual(@as(usize, 2), c.msgs.items.len);
        try t.expectEqualStrings("one", said(&c, 0));
        try t.expectEqualStrings("first try", said(&c, 1));
    }
    try t.expect((try std.Io.Dir.cwd().statFile(t.io, p, .{})).size > size);
    try d.s.putMsg(a, id, try cs.message(a, "m2", "assistant", "second try"));
    try d.s.putMsg(a, id, try cs.message(a, "m3", "user", "three"));
    var c = try d.s.load(t.allocator, id);
    defer c.deinit();
    try t.expectEqual(@as(usize, 3), c.msgs.items.len);
    try t.expectEqualStrings("second try", said(&c, 1));
    try t.expectEqualStrings("three", said(&c, 2));
}

test "store: an append waits for a program of 1.1.2 or later that writes the same chat, and who reads does not" {
    var d: Dir = try .init();
    defer d.deinit();
    const a = d.ar.allocator();
    const id = try d.s.create(a, "a chat");
    try d.s.putMsg(a, id, try cs.message(a, "m1", "user", "one"));
    const p = try d.file(id);
    const before = (try std.Io.Dir.cwd().statFile(t.io, p, .{})).size;
    // the other program: it has read where the file ends, and has not written there yet
    const f = try std.Io.Dir.cwd().openFile(t.io, p, .{ .mode = .read_write });
    defer f.close(t.io);
    const windows = @import("builtin").os.tag == .windows;
    if (windows) try t.expect(turn_lock.take(t.io, f)) else try f.lock(t.io, .exclusive); // (as those versions take it)
    const W = struct {
        fn run(dir: []const u8, chat: []const u8, ok: *bool) void {
            var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
            defer ar.deinit();
            var s: Store = .{ .io = t.io, .dir = dir };
            const m = cs.message(ar.allocator(), "m2", "assistant", "two") catch return;
            s.putMsg(ar.allocator(), chat, m) catch return;
            ok.* = true;
        }
    };
    var ok = false;
    const th = try std.Thread.spawn(.{}, W.run, .{ d.s.dir, id, &ok });
    std.Io.sleep(t.io, .fromMilliseconds(100), .awake) catch {};
    const waits = (try std.Io.Dir.cwd().statFile(t.io, p, .{})).size == before;
    const read = if (d.s.load(t.allocator, id)) |c0| blk: {
        var c = c0;
        defer c.deinit();
        break :blk c.msgs.items.len;
    } else |_| 0;
    const line = "{\"t\":\"title\",\"title\":\"theirs\"}\n";
    try f.writePositionalAll(t.io, line, before);
    if (windows) turn_lock.drop(t.io, f) else f.unlock(t.io);
    th.join();
    try t.expect(ok and waits);
    try t.expectEqual(@as(usize, 1), read);
    var c = try d.s.load(t.allocator, id);
    defer c.deinit();
    try t.expectEqualStrings("theirs", c.title);
    try t.expectEqual(@as(usize, 2), c.msgs.items.len);
}
