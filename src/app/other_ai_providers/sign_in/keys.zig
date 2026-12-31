//! Where the keys are: the system's own keyring (the Secret Service on Linux, the Keychain on
//! a Mac), else a file only the user can read. A key goes to the keyring's program through its
//! input, never as an argument, where every program could see it.
const std = @import("std");
const builtin = @import("builtin");
const got = @import("../formats/got.zig");
const Allocator = std.mem.Allocator;
const writeAtomic = @import("../../../server/api/settings/settings_api.zig").writeAtomic;

pub const Place = enum { keyring, file };

pub const Keys = struct {
    io: std.Io,
    file: []const u8, // ~/.zinc/provider-keys.json (keys.json is the MCP server's)
    /// the keyring's program; "": none (tests use one of their own)
    tool: []const u8 = if (builtin.is_test) "" else switch (builtin.os.tag) {
        .linux, .freebsd, .openbsd, .netbsd => "secret-tool",
        .macos => "security",
        else => "",
    },
    mac: bool = builtin.os.tag == .macos,
    /// a keyring that asks for a password on a screen nobody sees must not hang the chat
    wait_ms: u32 = 60_000,
    stop: ?@import("../connection/wire.zig").Stop = null, // the user breaks in: the keyring's program is ended

    /// The keys in `data`, ~/.zinc. For a day this file was called keys.json: one that is ours by
    /// its shape is taken over, any other is somebody else's and stays as it is.
    pub fn of(a: Allocator, io: std.Io, data: []const u8) !Keys {
        const k: Keys = .{ .io = io, .file = try std.fmt.allocPrint(a, "{s}/provider-keys.json", .{data}) };
        const old = try std.fmt.allocPrint(a, "{s}/keys.json", .{data});
        if (std.Io.Dir.cwd().access(io, k.file, .{})) |_| return k else |_| {}
        const s = std.Io.Dir.cwd().readFileAlloc(io, old, a, .limited(1 << 20)) catch return k;
        const o = got.parse(a, s) orelse return k;
        if (o.count() == 0) return k;
        for (o.values()) |v| if (v != .string) return k;
        writeAtomic(a, io, k.file, s) catch return k;
        std.Io.Dir.cwd().deleteFile(io, old) catch {};
        return k;
    }

    /// Keep it, and read it back: a keyring can take a key and not have it.
    pub fn put(k: *const Keys, a: Allocator, id: []const u8, key: []const u8) !Place {
        if (k.tool.len > 0) if (k.ringPut(a, id, key)) |_| {
            if (k.ringGet(a, id)) |x| if (std.mem.eql(u8, x, key)) {
                k.fileSet(a, id, null) catch {}; // an older one
                return .keyring;
            };
        } else |_| {};
        try k.fileSet(a, id, key);
        return .file;
    }

    pub fn get(k: *const Keys, a: Allocator, id: []const u8) ?[]const u8 {
        const f = k.load(a) catch null;
        if (f) |o| if (got.str(o, id).len > 0) return got.str(o, id);
        return if (k.tool.len > 0) k.ringGet(a, id) else null;
    }

    /// For the search engines that want one (agent_tools/web/engines.zig). It holds as long as `k` does.
    pub fn forSearch(k: *const Keys) @import("../../../agent_tools/web/engines.zig").Keys {
        const F = struct {
            fn f(ctx: *const anyopaque, a: Allocator, id: []const u8) ?[]const u8 {
                return @as(*const Keys, @ptrCast(@alignCast(ctx))).get(a, id);
            }
        };
        return .{ .ctx = k, .f = F.f };
    }

    pub fn drop(k: *const Keys, a: Allocator, id: []const u8) void {
        k.fileSet(a, id, null) catch {};
        if (k.tool.len == 0) return;
        if (k.mac) {
            const parts = k.partsOf(a, id);
            k.macDrop(a, id);
            if (parts) |p| k.dropParts(a, id, p);
        } else _ = k.run(a, &.{ k.tool, "clear", "service", "zinc", "provider", id }, "") catch {};
    }

    fn ringPut(k: *const Keys, a: Allocator, id: []const u8, key: []const u8) !void {
        if (k.mac) return k.macPut(a, id, key);
        const r = try k.run(a, &.{ k.tool, "store", try std.mem.concat(a, u8, &.{ "--label=Zinc: ", id }), "service", "zinc", "provider", id }, key);
        if (!r.ok) return error.Refused;
    }

    fn ringGet(k: *const Keys, a: Allocator, id: []const u8) ?[]const u8 {
        if (k.mac) return k.macGet(a, id);
        return found(k.run(a, &.{ k.tool, "lookup", "service", "zinc", "provider", id }, "") catch return null);
    }

    fn found(r: Ran) ?[]const u8 {
        const s = std.mem.trimEnd(u8, r.out, "\r\n");
        return if (r.ok and s.len > 0) s else null;
    }

    // The Mac's `security -i` reads commands from its input, a line of at most 4,096 bytes each. A
    // sign-in is longer: it goes in as parts of its own, and under the id stands how many and which.
    const part_len = 1800; // (each byte can become two)
    const parts_mark = "zinc parts "; // "zinc parts 3 9f1c03aa"

    const Parts = struct { n: usize, mark: []const u8 };

    fn macPut(k: *const Keys, a: Allocator, id: []const u8, key: []const u8) !void {
        for (key) |c| if (c < 0x20 or c > 0x7e) return error.Refused; // (it would come back as hex)
        const old = k.partsOf(a, id);
        try k.macPutNew(a, id, key);
        if (old) |p| k.dropParts(a, id, p);
    }

    fn macPutNew(k: *const Keys, a: Allocator, id: []const u8, key: []const u8) !void {
        if (key.len <= part_len) return k.macAdd(a, id, key);
        var r: [4]u8 = undefined;
        k.io.random(&r);
        const new: Parts = .{ .n = (key.len + part_len - 1) / part_len, .mark = try std.fmt.allocPrint(a, "{x}", .{r}) };
        errdefer k.dropParts(a, id, new);
        for (0..new.n) |i| try k.macAdd(a, try partName(a, id, new, i), key[i * part_len .. @min(key.len, (i + 1) * part_len)]);
        try k.macAdd(a, id, try std.fmt.allocPrint(a, parts_mark ++ "{d} {s}", .{ new.n, new.mark })); // the new ones count from here on
    }

    fn macAdd(k: *const Keys, a: Allocator, name: []const u8, v: []const u8) !void {
        var l: std.ArrayList(u8) = .empty;
        try l.print(a, "add-generic-password -U -s zinc -a {s} -w \"", .{name});
        for (v) |c| {
            if (c == '"' or c == '\\') try l.append(a, '\\');
            try l.append(a, c);
        }
        try l.appendSlice(a, "\"\n");
        if (!(try k.run(a, &.{ k.tool, "-i" }, l.items)).ok) return error.Refused;
    }

    fn macGet(k: *const Keys, a: Allocator, id: []const u8) ?[]const u8 {
        for (0..2) |_| { // (another chat can put a new one in its place meanwhile)
            const v = k.macFind(a, id) orelse return null;
            const p = partsIn(v) orelse return v;
            var all: std.ArrayList(u8) = .empty;
            for (0..p.n) |i| {
                all.appendSlice(a, k.macFind(a, partName(a, id, p, i) catch return null) orelse break) catch return null;
            } else return all.items;
        }
        return null;
    }

    fn macFind(k: *const Keys, a: Allocator, name: []const u8) ?[]const u8 {
        return found(k.run(a, &.{ k.tool, "find-generic-password", "-w", "-s", "zinc", "-a", name }, "") catch return null);
    }

    fn macDrop(k: *const Keys, a: Allocator, name: []const u8) void {
        _ = k.run(a, &.{ k.tool, "delete-generic-password", "-s", "zinc", "-a", name }, "") catch {};
    }

    fn dropParts(k: *const Keys, a: Allocator, id: []const u8, p: Parts) void {
        for (0..p.n) |i| k.macDrop(a, partName(a, id, p, i) catch return);
    }

    fn partsOf(k: *const Keys, a: Allocator, id: []const u8) ?Parts {
        return partsIn(k.macFind(a, id) orelse return null);
    }

    fn partsIn(v: []const u8) ?Parts {
        if (!std.mem.startsWith(u8, v, parts_mark)) return null;
        const e = std.mem.indexOfScalarPos(u8, v, parts_mark.len, ' ') orelse return null;
        const n = std.fmt.parseInt(usize, v[parts_mark.len..e], 10) catch return null;
        return if (n > 64) null else .{ .n = n, .mark = v[e + 1 ..] };
    }

    fn partName(a: Allocator, id: []const u8, p: Parts, i: usize) ![]const u8 {
        return std.fmt.allocPrint(a, "{s}.{s}.{d}", .{ id, p.mark, i });
    }

    const Ran = struct { ok: bool, out: []const u8 };

    fn run(k: *const Keys, a: Allocator, argv: []const []const u8, in: []const u8) !Ran {
        var p = try std.process.spawn(k.io, .{ .argv = try @import("../../../agent_tools/permissions/apart.zig").argv(a, argv), .stdin = .pipe, .stdout = .pipe, .stderr = .ignore });
        var dog: Dog = .{ .io = k.io, .p = &p, .ms = k.wait_ms, .stop = k.stop };
        const th = std.Thread.spawn(.{}, Dog.run, .{&dog}) catch null;
        defer if (th) |t| t.join();
        defer dog.done.store(true, .release);
        p.stdin.?.writeStreamingAll(k.io, in) catch {};
        p.stdin.?.close(k.io);
        p.stdin = null;
        var b: [4096]u8 = undefined;
        var r = p.stdout.?.reader(k.io, &b);
        const out = r.interface.allocRemaining(a, .limited(1 << 20)) catch "";
        dog.done.store(true, .release); // (its pid is the system's again after wait)
        dog.lock.lockUncancelable(k.io);
        defer dog.lock.unlock(k.io);
        const t = try p.wait(k.io);
        return .{ .ok = t == .exited and t.exited == 0, .out = out };
    }

    const Dog = struct {
        io: std.Io,
        p: *std.process.Child,
        ms: u32,
        stop: ?@import("../connection/wire.zig").Stop = null,
        done: std.atomic.Value(bool) = .init(false),
        lock: std.Io.Mutex = .init,

        fn run(d: *Dog) void {
            var t: u32 = 0;
            while (t < d.ms) : (t += 20) {
                if (d.done.load(.acquire)) return;
                if (d.stop) |s| if (s.now()) break;
                std.Io.sleep(d.io, .fromMilliseconds(20), .awake) catch return;
            }
            d.lock.lockUncancelable(d.io);
            defer d.lock.unlock(d.io);
            if (d.done.load(.acquire)) return;
            if (comptime builtin.os.tag != .windows) if (d.p.id) |id| std.posix.kill(id, .KILL) catch {};
        }
    };

    fn load(k: *const Keys, a: Allocator) !?got.Obj {
        const s = std.Io.Dir.cwd().readFileAlloc(k.io, k.file, a, .limited(1 << 20)) catch |e| return if (e == error.FileNotFound) null else e;
        return got.parse(a, s) orelse error.BrokenFile; // never written over
    }

    fn fileSet(k: *const Keys, a: Allocator, id: []const u8, key: ?[]const u8) !void {
        var o = try k.load(a) orelse blk: {
            if (key == null) return;
            break :blk got.Obj.empty;
        };
        if (key) |x| try o.put(a, id, .{ .string = x }) else if (!o.orderedRemove(id)) return;
        try writeAtomic(a, k.io, k.file, try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = o }, .{ .whitespace = .indent_1 }));
    }
};

/// A key as it was pasted, or null when it cannot be one.
pub fn tidy(s: []const u8) ?[]const u8 {
    var t = std.mem.trim(u8, s, " \t\r\n\"'");
    if (std.mem.startsWith(u8, t, "Bearer ")) t = t[7..];
    if (std.mem.indexOfScalar(u8, t, '=')) |i| if (std.mem.endsWith(u8, t[0..i], "_KEY") or std.mem.endsWith(u8, t[0..i], "_TOKEN")) { // the whole line of a .env
        t = std.mem.trim(u8, t[i + 1 ..], "\"' ");
    };
    if (t.len < 4 or t.len > 4096) return null;
    for (t) |c| if (c <= 0x20 or c > 0x7e) return null;
    return t;
}

test "keys: without a keyring in a file for the user alone, and gone again" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    const k: Keys = .{ .io = io, .file = try std.fs.path.join(a, &.{ dir, "provider-keys.json" }), .tool = "" };
    try std.testing.expect(k.get(a, "x") == null);
    try std.testing.expectEqual(Place.file, try k.put(a, "x", "sk-1234"));
    _ = try k.put(a, "y", "sk-5678");
    try std.testing.expectEqualStrings("sk-1234", k.get(a, "x").?);
    if (builtin.os.tag != .windows) try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast((try tmp.dir.statFile(io, "provider-keys.json", .{})).permissions.toMode())) & 0o777);
    k.drop(a, "x");
    try std.testing.expect(k.get(a, "x") == null and k.get(a, "y") != null);
    // a keyring's program that is not there, or takes keys and has none: the file
    var m = k;
    m.tool = "/nonexistent/secret-tool";
    try std.testing.expectEqual(Place.file, try m.put(a, "z", "sk-9"));
}

test "keys: a keyring gets the key through its input, not as an argument" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    const sh = try std.fmt.allocPrint(a,
        \\#!/bin/sh
        \\echo "$@" >> "{s}/args"
        \\last=; for x in "$@"; do last=$x; done
        \\case "$1" in
        \\  store) cat > "{s}/ring-$last";;
        \\  lookup) cat "{s}/ring-$last" 2>/dev/null || exit 1;;
        \\  clear) rm -f "{s}/ring-$last";;
        \\esac
        \\
    , .{ dir, dir, dir, dir });
    try tmp.dir.writeFile(io, .{ .sub_path = "tool", .data = sh, .flags = .{ .permissions = .fromMode(0o700) } });
    const k: Keys = .{ .io = io, .file = try std.fs.path.join(a, &.{ dir, "keys.json" }), .tool = try std.fs.path.join(a, &.{ dir, "tool" }), .mac = false };
    try std.testing.expectEqual(Place.keyring, try k.put(a, "openrouter", "sk-or-SECRET"));
    try std.testing.expectEqualStrings("sk-or-SECRET", k.get(a, "openrouter").?);
    try std.testing.expect(k.get(a, "other") == null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "keys.json", .{}));
    const args = try tmp.dir.readFileAlloc(io, "args", a, .limited(1 << 16));
    try std.testing.expect(std.mem.indexOf(u8, args, "SECRET") == null and std.mem.indexOf(u8, args, "Zinc: openrouter") != null);
    k.drop(a, "openrouter");
    try std.testing.expect(k.get(a, "openrouter") == null);
    // one that never answers is given up
    try tmp.dir.writeFile(io, .{ .sub_path = "slow", .data = "#!/bin/sh\nexec sleep 30\n", .flags = .{ .permissions = .fromMode(0o700) } });
    const s: Keys = .{ .io = io, .file = k.file, .tool = try std.fs.path.join(a, &.{ dir, "slow" }), .mac = false, .wait_ms = 100 };
    try std.testing.expectEqual(Place.file, try s.put(a, "x", "sk-1"));
}

test "keys: a Mac's Keychain gets a whole sign-in, in lines its program can read, and never as an argument" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    // as `security` does it: a quoted word with \" and \\ in it, and of a line only 4,096 bytes
    const sh = try std.fmt.allocPrint(a,
        \\#!/bin/sh
        \\echo "$@" >> "{s}/args"
        \\for x in "$@"; do last=$x; done
        \\case "$1" in
        \\  -i) while IFS= read -r l; do [ ${{#l}} -lt 4096 ] || exit 1; eval "set -- $l"; [ "$1" = add-generic-password ] || exit 1; printf '%s\n' "$8" > "{s}/ring-$6"; done;;
        \\  find-generic-password) cat "{s}/ring-$last" 2>/dev/null || exit 44;;
        \\  delete-generic-password) rm "{s}/ring-$last" 2>/dev/null;;
        \\esac
        \\
    , .{ dir, dir, dir, dir });
    try tmp.dir.writeFile(io, .{ .sub_path = "security", .data = sh, .flags = .{ .permissions = .fromMode(0o700) } });
    const k: Keys = .{ .io = io, .file = try std.fs.path.join(a, &.{ dir, "keys.json" }), .tool = try std.fs.path.join(a, &.{ dir, "security" }), .mac = true };
    const long = try std.fmt.allocPrint(a, "{{\"access_token\":\"{s}\",\"b\":\"\\\\ \\\" SECRET\"}}", .{&@as([5000]u8, @splat('t'))});
    for ([_][]const u8{ "sk-or-SECRET", long, long[0..4000], "sk-or-SECRET", long }) |v| {
        try std.testing.expectEqual(Place.keyring, try k.put(a, "chatgpt", v));
        try std.testing.expectEqualStrings(v, k.get(a, "chatgpt").?);
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "keys.json", .{}));
    }
    const args = try tmp.dir.readFileAlloc(io, "args", a, .limited(1 << 16));
    try std.testing.expect(std.mem.indexOf(u8, args, "SECRET") == null and std.mem.indexOf(u8, args, "ttt") == null);
    k.drop(a, "chatgpt");
    try std.testing.expect(k.get(a, "chatgpt") == null);
    var d = try tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |e| try std.testing.expect(!std.mem.startsWith(u8, e.name, "ring-")); // no part is left
    // what would come back in another form goes to the file
    try std.testing.expectEqual(Place.file, try k.put(a, "chatgpt", "{\"name\":\"é\"}"));
}

test "keys: the MCP server's keys.json is another's file; our own of that name is taken over" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    const theirs = "{\n  \"keys\": [\n    {\n      \"name\": \"laptop\",\n      \"sha256\": \"ab\",\n      \"right\": \"mcp\"\n    }\n  ]\n}";
    try tmp.dir.writeFile(io, .{ .sub_path = "keys.json", .data = theirs });
    var k: Keys = try .of(a, io, dir);
    k.tool = "";
    _ = try k.put(a, "openrouter", "sk-or-1");
    try std.testing.expectEqualStrings(theirs, try tmp.dir.readFileAlloc(io, "keys.json", a, .limited(1 << 16)));
    // and what they write takes none of ours
    try tmp.dir.writeFile(io, .{ .sub_path = "keys.json", .data = "{\"keys\":[]}" });
    k = try .of(a, io, dir);
    k.tool = "";
    try std.testing.expectEqualStrings("sk-or-1", k.get(a, "openrouter").?);
    k.drop(a, "openrouter");
    try std.testing.expectEqualStrings("{\"keys\":[]}", try tmp.dir.readFileAlloc(io, "keys.json", a, .limited(1 << 16)));
    // ours, from before
    try tmp.dir.deleteFile(io, "provider-keys.json");
    try tmp.dir.writeFile(io, .{ .sub_path = "keys.json", .data = "{\"openrouter\":\"sk-or-2\"}" });
    k = try .of(a, io, dir);
    k.tool = "";
    try std.testing.expectEqualStrings("sk-or-2", k.get(a, "openrouter").?);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "keys.json", .{}));
    if (builtin.os.tag != .windows) try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast((try tmp.dir.statFile(io, "provider-keys.json", .{})).permissions.toMode())) & 0o777);
}

test "keys: as they are pasted" {
    for ([_][2][]const u8{ .{ " sk-1234\n", "sk-1234" }, .{ "\"sk-1234\"", "sk-1234" }, .{ "Bearer abcd", "abcd" }, .{ "OPENROUTER_API_KEY=sk-or-1", "sk-or-1" }, .{ "abc=def==", "abc=def==" } }) |x| try std.testing.expectEqualStrings(x[1], tidy(x[0]).?);
    for ([_][]const u8{ "", "abc", "two words here", "sk-\u{e9}\u{e9}" }) |x| try std.testing.expect(tidy(x) == null);
}
