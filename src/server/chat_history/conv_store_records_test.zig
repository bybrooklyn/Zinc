//! Tests of conv_store.zig.
const std = @import("std");
const private = @import("../../operating_systems/private.zig");
const conv_store = @import("conv_store.zig");
const Value = conv_store.Value;
const Conv = conv_store.Conv;
const Fail = conv_store.Fail;
const Store = conv_store.Store;
const replay = conv_store.replay;
const utf8Cut = conv_store.utf8Cut;
const str = conv_store.str;
const validId = conv_store.validId;
const message = conv_store.message;

test "store: create, messages, replace, drop, rename, search, torn line, delete" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = .{ .io = io, .dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/conv", .{tmp.sub_path}) };
    const id = try s.create(a, "");
    try std.testing.expect(validId(id));
    try s.putMsg(a, id, try message(a, "m1", "user", "Hello Zebra"));
    var m2 = try message(a, "m2", "assistant", "partial");
    try s.putMsg(a, id, m2);
    try m2.object.put(a, "content", .{ .string = "done reply" });
    try m2.object.put(a, "tools", try std.json.parseFromSliceLeaky(Value, a, "[{\"id\":\"t1\",\"name\":\"web_search\"}]", .{}));
    try s.putMsg(a, id, m2);
    try s.putMsg(a, id, try message(a, "m3", "user", "gone"));
    try s.dropMsg(a, id, "m3");
    try s.rename(a, id, "Zoo talk");
    var c = try s.load(gpa, id);
    defer c.deinit();
    try std.testing.expectEqual(@as(usize, 2), c.msgs.items.len);
    try std.testing.expectEqualStrings("done reply", str(c.msgs.items[1].object, "content").?);
    try std.testing.expect(c.msgs.items[1].object.get("tools").? == .array);
    try std.testing.expectEqualStrings("Zoo talk", c.title);

    const id2 = try s.create(a, "other");
    try std.testing.expectEqual(@as(usize, 2), (try s.list(a, "")).len);
    try std.testing.expectEqual(@as(usize, 2), (try s.readIndex(a)).items.len); // one entry each
    const hits = try s.list(a, "zebra");
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    try std.testing.expectEqualStrings(id, hits[0].id);
    try std.testing.expectEqualStrings("Hello Zebra", hits[0].preview);
    try std.testing.expectEqual(@as(usize, 1), (try s.list(a, "OTHER")).len);

    // a torn last line is dropped, and the next append still lands on its own line
    const p = try std.fmt.allocPrint(a, "{s}/{s}.jsonl", .{ s.dir, id });
    const f = try std.Io.Dir.cwd().openFile(io, p, .{ .mode = .read_write });
    try f.writePositionalAll(io, "{\"t\":\"msg\",\"msg\":{\"id\":\"m9\",\"ro", try f.length(io));
    f.close(io);
    var torn = try s.load(gpa, id);
    torn.deinit();
    try s.putMsg(a, id, try message(a, "m4", "user", "after"));
    var c2 = try s.load(gpa, id);
    defer c2.deinit();
    try std.testing.expectEqual(@as(usize, 3), c2.msgs.items.len);
    // the index is a cache: lost, it is rebuilt from the files
    try std.Io.Dir.cwd().deleteFile(io, try std.fmt.allocPrint(a, "{s}/index.json", .{s.dir}));
    try std.testing.expectEqual(@as(usize, 1), (try s.list(a, "after")).len);

    try s.delete(a, id2);
    try std.testing.expectEqual(@as(usize, 1), (try s.list(a, "")).len);
    try std.testing.expectError(error.NotFound, s.load(gpa, id2));
    try std.testing.expectError(error.BadId, s.load(gpa, "../etc"));
}

test "store: a new transcript is 0600 in a new 0700 directory, index and rewrite too (#121)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = .{ .io = io, .dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/conv", .{tmp.sub_path}) };
    const id = try s.create(a, "t");
    var c = try s.load(a, id);
    try s.rewrite(&c);
    const d = try std.Io.Dir.cwd().statFile(io, s.dir, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), d.permissions.toMode() & 0o777);
    const p = try std.fmt.allocPrint(a, "{s}/{s}.jsonl", .{ s.dir, id });
    const st = try std.Io.Dir.cwd().statFile(io, p, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), st.permissions.toMode() & 0o777);
    const ix = try std.Io.Dir.cwd().statFile(io, try std.fmt.allocPrint(a, "{s}/index.json", .{s.dir}), .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), ix.permissions.toMode() & 0o777);
}

test "Fail: one line per run of failures, re-armed by a success (#146)" {
    var f: Fail = .{};
    const bad: anyerror!void = error.NoSpaceLeft;
    const good: anyerror!void = {};
    try std.testing.expect(f.check("x", bad));
    try std.testing.expect(!f.check("x", bad));
    try std.testing.expect(!f.check("x", good));
    try std.testing.expect(f.check("x", bad));
}

test "store: two stores appending to one conversation lose no record (#238)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/conv", .{tmp.sub_path});
    try private.dirPath(io, dir);
    const W = struct {
        fn run(d: []const u8, tag: u8) void {
            var st: Store = .{ .io = std.testing.io, .dir = d }; // its own in-process lock: a second process
            var line: [3000]u8 = undefined;
            for (0..60) |i| {
                const n = std.fmt.bufPrint(&line, "{{\"w\":\"{c}\",\"i\":{d},\"pad\":\"", .{ tag, i }) catch return;
                @memset(line[n.len .. line.len - 2], 'x');
                line[line.len - 2] = '"';
                line[line.len - 1] = '}';
                st.appendRaw("c1", &line) catch return;
            }
        }
    };
    const t1 = try std.Thread.spawn(.{}, W.run, .{ dir, 'a' });
    const t2 = try std.Thread.spawn(.{}, W.run, .{ dir, 'b' });
    t1.join();
    t2.join();
    const text = try std.Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/c1.jsonl", .{dir}), a, .limited(1 << 20));
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        if (l.len == 0) continue;
        try std.testing.expect(l[0] == '{' and l[l.len - 1] == '}' and l.len == 3000);
        n += 1;
    }
    try std.testing.expectEqual(@as(usize, 120), n);
}

test "a store that does not wait for the drive writes the same, and settles after" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    var s: Store = .{ .io = io, .dir = dir, .sync = false };
    const id = try s.create(gpa, "a chat");
    defer gpa.free(id);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try s.putMsg(arena.allocator(), id, try message(arena.allocator(), "m1", "user", "hello"));
    s.settle(id);
    while (s.settling.load(.acquire)) std.Thread.yield() catch {};
    var c = try s.load(gpa, id);
    defer c.deinit();
    try std.testing.expectEqual(@as(usize, 1), c.msgs.items.len);
}

test {
    _ = @import("conv_store_test.zig");
}

test "store: validId bounds and utf8Cut never splits a character" {
    try std.testing.expectEqual(@as(usize, 0), utf8Cut("abc", 0));
    try std.testing.expectEqual(@as(usize, 0), utf8Cut("", 0));
    try std.testing.expectEqual(@as(usize, 3), utf8Cut("abc", 99));
    try std.testing.expectEqual(@as(usize, 2), utf8Cut("abc", 2));
    const e = "a\u{00e9}z"; // a + 2-byte é + z
    try std.testing.expectEqual(@as(usize, 1), utf8Cut(e, 2));
    try std.testing.expectEqual(@as(usize, 3), utf8Cut(e, 3));
    try std.testing.expectEqual(@as(usize, 4), utf8Cut(e, 4));
    try std.testing.expect(validId("a"));
    try std.testing.expect(validId("-_9Zz"));
    var long: [64]u8 = @splat('a');
    try std.testing.expect(validId(&long)); // exactly 64 is in
    var v65: [65]u8 = @splat('a');
    try std.testing.expect(!validId(&v65));
    try std.testing.expect(!validId(""));
    for ([_][]const u8{ "../x", "a/b", "a.b", "a\\b", "a b", "a\x00b" }) |bad|
        try std.testing.expect(!validId(bad));
}

test "store: replay skips junk, replaces in place, uncompact keeps the largest hold" {
    const gpa = std.testing.allocator;
    var c: Conv = .{ .arena = .init(gpa), .id = "x" };
    defer c.deinit();
    const a = c.a();
    try replay(&c, "{\"t\":\"conv\",\"id\":\"x\",\"created\":10,\"title\":\"First\"}\n" ++
        "garbage line\n[1,2]\n{\"no_t\":1}\n{\"t\":\"bogus\",\"title\":\"Nope\"}\n" ++
        "{\"t\":\"msg\",\"msg\":{\"role\":\"user\",\"content\":\"no id\"}}\n" ++
        "{\"t\":\"msg\",\"msg\":{\"id\":\"m1\",\"role\":\"user\",\"content\":\"one\",\"time\":20}}\n" ++
        "{\"t\":\"msg\",\"msg\":{\"id\":\"m2\",\"role\":\"user\",\"content\":\"two\"}}\n" ++
        "{\"t\":\"msg\",\"msg\":{\"id\":\"m1\",\"role\":\"user\",\"content\":\"uno\",\"time\":30}}\n" ++
        "{\"t\":\"drop\",\"id\":\"ghost\"}\n" ++
        "{\"t\":\"compact\",\"rec\":{\"id\":\"k1\",\"through\":\"m1\"}}\n" ++
        "{\"t\":\"compact\",\"rec\":{\"id\":\"k2\",\"through\":\"m2\"}}\n" ++
        "{\"t\":\"uncompact\",\"id\":\"k1\",\"hold_until\":5000}\n" ++
        "{\"t\":\"uncompact\",\"id\":\"k2\",\"hold_until\":3000}\n" ++
        "{\"t\":\"uncompact\",\"id\":\"k2\",\"hold_until\":-7}\n" ++
        "{\"t\":\"title\"}\n");
    _ = a;
    try std.testing.expectEqualStrings("First", c.title); // title record without a title keeps it
    try std.testing.expectEqual(@as(i64, 10), c.created);
    try std.testing.expectEqual(@as(i64, 30), c.updated);
    try std.testing.expectEqual(@as(usize, 2), c.msgs.items.len);
    try std.testing.expectEqualStrings("uno", str(c.msgs.items[0].object, "content").?); // replaced, order kept
    try std.testing.expectEqualStrings("two", str(c.msgs.items[1].object, "content").?);
    try std.testing.expectEqual(@as(usize, 5000), c.hold_until); // max, never lowered
    try std.testing.expectEqual(@as(usize, 0), c.compactions.items.len);
}

test "store: grow records append text, parts and steps; stale offsets and torn lines lose nothing" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = .{ .io = io, .dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/conv", .{tmp.sub_path}) };
    const id = try s.create(a, "t");
    var base = try message(a, "r1", "assistant", "");
    try base.object.put(a, "streaming", .{ .bool = true });
    try s.putMsg(a, id, base);
    const delta = struct {
        fn v(al: std.mem.Allocator, json: []const u8) !Value {
            return std.json.parseFromSliceLeaky(Value, al, json, .{});
        }
    };
    try s.growMsg(a, id, "r1", try delta.v(a, "{\"content_at\":0,\"content\":\"Look\",\"content_parts\":[{\"k\":0,\"at\":0,\"text\":\"Look\"}],\"tools_at\":0,\"tools\":[{\"id\":\"t1\",\"name\":\"web_search\",\"text\":\"one\"}],\"set\":{\"tainted\":true}}"));
    try s.growMsg(a, id, "r1", try delta.v(a, "{\"content_at\":4,\"content\":\"ing.\",\"reasoning_at\":0,\"reasoning\":\"hmm\",\"content_parts\":[{\"k\":0,\"at\":4,\"text\":\"ing.\"}],\"reasoning_parts\":[{\"k\":0,\"at\":0,\"text\":\"hmm\"}],\"tools_at\":1,\"tools\":[{\"id\":\"t2\",\"text\":\"two\"}]}"));
    // a resent or stale record (its offset no longer matches) is skipped, never doubled
    try s.growMsg(a, id, "r1", try delta.v(a, "{\"content_at\":0,\"content\":\"DUPE\",\"tools_at\":0,\"tools\":[{\"id\":\"tx\"}]}"));
    // a torn line after them, then growth from the last good offset still lands whole
    const p = try std.fmt.allocPrint(a, "{s}/{s}.jsonl", .{ s.dir, id });
    const f = try std.Io.Dir.cwd().openFile(io, p, .{ .mode = .read_write });
    try f.writePositionalAll(io, "{\"t\":\"grow\",\"id\":\"r1\",\"d\":{\"content_at\":8,\"content\":\"?\"", try f.length(io));
    f.close(io);
    try s.growMsg(a, id, "r1", try delta.v(a, "{\"content_at\":8,\"content\":\"!\",\"content_parts\":[{\"k\":1,\"at\":0,\"text\":\"next\"}],\"tools_at\":2,\"tools\":[{\"id\":\"t3\"}]}"));
    // growth for a message that is not there is skipped on replay
    try s.growMsg(a, id, "ghost", try delta.v(a, "{\"content_at\":0,\"content\":\"boo\"}"));
    var c = try s.load(gpa, id);
    defer c.deinit();
    const m = c.msgs.items[0].object;
    try std.testing.expect(m.get("streaming").?.bool);
    try std.testing.expectEqualStrings("Looking.!", str(m, "content").?);
    try std.testing.expectEqualStrings("hmm", str(m, "reasoning").?);
    try std.testing.expect(m.get("tainted").?.bool);
    const cp = m.get("content_parts").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), cp.len);
    try std.testing.expectEqualStrings("Looking.", cp[0].string);
    try std.testing.expectEqualStrings("next", cp[1].string);
    try std.testing.expectEqualStrings("hmm", m.get("reasoning_parts").?.array.items[0].string);
    const tools = m.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), tools.len);
    try std.testing.expectEqualStrings("t1", str(tools[0].object, "id").?);
    try std.testing.expectEqualStrings("t2", str(tools[1].object, "id").?);
    try std.testing.expectEqualStrings("t3", str(tools[2].object, "id").?);
    // the final whole message replaces the grown one exactly (an old file's shape)
    try s.putMsg(a, id, try message(a, "r1", "assistant", "final"));
    var fin = try s.load(gpa, id);
    defer fin.deinit();
    const fm = fin.msgs.items[0].object;
    try std.testing.expectEqualStrings("final", str(fm, "content").?);
    try std.testing.expect(fm.get("tools") == null);
    try std.testing.expect(fm.get("streaming") == null);
}

test "store: putCompaction is a compare-and-set on the active compaction" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Store = .{ .io = io, .dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/conv", .{tmp.sub_path}) };
    try std.testing.expectError(error.NotFound, s.putMsg(a, "missing1", try message(a, "m1", "user", "x")));
    try std.testing.expectError(error.NotFound, s.delete(a, "missing1"));
    const id = try s.create(a, "t");
    try s.putMsg(a, id, try message(a, "m1", "user", "one"));
    try s.putMsg(a, id, try message(a, "m2", "user", "two"));
    const rec = struct {
        fn v(al: std.mem.Allocator, json: []const u8) !Value {
            return std.json.parseFromSliceLeaky(Value, al, json, .{});
        }
    };
    // every malformed shape is Stale, before any file access
    try std.testing.expectError(error.Stale, s.putCompaction(a, id, .{ .string = "x" }));
    try std.testing.expectError(error.Stale, s.putCompaction(a, id, try rec.v(a, "{\"through\":\"m1\"}")));
    try std.testing.expectError(error.Stale, s.putCompaction(a, id, try rec.v(a, "{\"base\":\"\"}")));
    try std.testing.expectError(error.Stale, s.putCompaction(a, id, try rec.v(a, "{\"base\":\"\",\"through\":\"\"}")));
    // through must name a stored message
    try std.testing.expectError(error.Stale, s.putCompaction(a, id, try rec.v(a, "{\"id\":\"k1\",\"base\":\"\",\"through\":\"ghost\"}")));
    try s.putCompaction(a, id, try rec.v(a, "{\"id\":\"k1\",\"base\":\"\",\"through\":\"m1\"}"));
    var c = try s.load(gpa, id);
    defer c.deinit();
    try std.testing.expectEqual(@as(usize, 1), c.compactions.items.len); // survived the round trip
    // base "" is stale now that k1 is active; k1 as base goes through
    try std.testing.expectError(error.Stale, s.putCompaction(a, id, try rec.v(a, "{\"id\":\"k2\",\"base\":\"\",\"through\":\"m2\"}")));
    try s.putCompaction(a, id, try rec.v(a, "{\"id\":\"k2\",\"base\":\"k1\",\"through\":\"m2\"}"));
    // rewinding k2 (keeping a hold) re-exposes k1, so base k1 is live again
    try s.rewindCompactionHold(a, id, "k2", 9000);
    var d = try s.load(gpa, id);
    defer d.deinit();
    try std.testing.expectEqual(@as(usize, 9000), d.hold_until);
    try std.testing.expectEqual(@as(usize, 1), d.compactions.items.len);
    try std.testing.expectEqualStrings("k1", str(d.compactions.items[0].object, "id").?);
}
