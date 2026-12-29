//! What a command may touch on Windows, in the form its CreateProcessSecurityEnvironment takes
//! (processmodel.dll, Windows 11 24H2 and newer with the updates since August 2026): a
//! FlatBuffer with the identifier "PSEC". The schema is Microsoft's, from github.com/microsoft/mxc
//! (MIT), external/windows-sdk/ProcessSecurityEnvironment.fbs; only its fields 0 to 7 are used,
//! version 1.0. Nothing is allowed but what stands here: files by folder, and one proxy or no
//! network at all. Only bytes are made here (shell_win.zig uses them), so this is tested anywhere.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Spec = struct {
    write: []const []const u8 = &.{}, // whole folders
    read: []const []const u8 = &.{}, // the nearer path counts: a folder in one of `write` is read-only
    shut: []const []const u8 = &.{},
    ui: u64 = 0, // JOB_OBJECT_UILIMIT_*
    proxy: ?[]const u8 = null, // "http://127.0.0.1:PORT"; null: no network
};

pub fn encode(a: Allocator, s: Spec) ![]const u8 {
    var b: Buf = .{ .a = a };
    try b.out.appendSlice(a, &.{ 0, 0, 0, 0, 'P', 'S', 'E', 'C' });
    const caps: ?[]const u8 = if (s.proxy != null) "privateNetworkClientServer,networkLoopback" else null;
    const top = try b.table(&.{
        .{ .slot = 0, .v = .{ .version = .{ 1, 0 } } },
        .{ .slot = 1, .v = if (caps != null) .offset else .none },
        .{ .slot = 3, .v = .{ .long = s.ui } },
        .{ .slot = 4, .v = if (s.write.len > 0) .offset else .none },
        .{ .slot = 5, .v = if (s.read.len > 0) .offset else .none },
        .{ .slot = 6, .v = if (s.shut.len > 0) .offset else .none },
        .{ .slot = 7, .v = .offset },
    });
    b.point(0, top.at);
    if (caps) |c| b.point(top.field[1], try b.string(c));
    for ([_][]const []const u8{ s.write, s.read, s.shut }, 4..) |l, slot| if (l.len > 0) b.point(top.field[slot], try b.strings(l));
    // NetworkPolicy: proxy 0, egress 1, allowed_appcontainer_peer 2
    const net = try b.table(&.{
        .{ .slot = 0, .v = if (s.proxy != null) .offset else .none },
        .{ .slot = 1, .v = if (s.proxy == null) .offset else .none },
        .{ .slot = 2, .v = if (s.proxy != null) .offset else .none },
    });
    b.point(top.field[7], net.at);
    if (s.proxy) |url| {
        const p = try b.table(&.{.{ .slot = 0, .v = .offset }});
        b.point(net.field[0], p.at);
        b.point(p.field[0], try b.string(url));
        b.point(net.field[2], try b.string("MXC-Loopback")); // a proxy that is no app of its own
    } else b.point(net.field[1], (try b.table(&.{})).at); // EndpointPolicy: "deny" is the default
    return b.out.items;
}

const Value = union(enum) { none, offset, version: [2]u16, long: u64 };
const Field = struct { slot: usize, v: Value };

/// Written from front to back: a table, then what it points to.
const Buf = struct {
    a: Allocator,
    out: std.ArrayList(u8) = .empty,

    const Table = struct { at: usize, field: [8]usize };

    fn pad(b: *Buf, to: usize, ahead: usize) !void {
        while ((b.out.items.len + ahead) % to != 0) try b.out.append(b.a, 0);
    }

    fn put(b: *Buf, comptime T: type, v: T) !void {
        try b.out.appendSlice(b.a, std.mem.asBytes(&std.mem.nativeToLittle(T, v)));
    }

    /// The offset at `from` leads to `to`.
    fn point(b: *Buf, from: usize, to: usize) void {
        std.mem.writeInt(u32, b.out.items[from..][0..4], @intCast(to - from), .little);
    }

    /// Its description (where each field is), then itself: the way back to that, the fields.
    fn table(b: *Buf, fields: []const Field) !Table {
        var slots: usize = 0;
        var size: usize = 4;
        var where: [8]u16 = @splat(0);
        // the widest ones first, after 4 bytes that make the 8 of a `long` come out even
        for ([_]std.meta.Tag(Value){ .version, .offset, .long }) |kind| for (fields) |f| if (std.meta.activeTag(f.v) == kind) {
            const n: usize = if (kind == .long) 8 else 4;
            size = std.mem.alignForward(usize, size, n);
            where[f.slot] = @intCast(size);
            size += n;
            slots = @max(slots, f.slot + 1);
        };
        try b.pad(8, 4 + 2 * slots);
        const desc = b.out.items.len;
        try b.put(u16, @intCast(4 + 2 * slots));
        try b.put(u16, @intCast(size));
        for (where[0..slots]) |x| try b.put(u16, x);
        const at = b.out.items.len;
        try b.out.appendNTimes(b.a, 0, size);
        std.mem.writeInt(i32, b.out.items[at..][0..4], @intCast(at - desc), .little);
        var t: Table = .{ .at = at, .field = @splat(0) };
        for (fields) |f| {
            const p = at + where[f.slot];
            switch (f.v) {
                .none => continue,
                .offset => {},
                .version => |v| for (v, 0..) |x, i| std.mem.writeInt(u16, b.out.items[p + 2 * i ..][0..2], x, .little),
                .long => |v| std.mem.writeInt(u64, b.out.items[p..][0..8], v, .little),
            }
            t.field[f.slot] = p;
        }
        return t;
    }

    fn string(b: *Buf, s: []const u8) !usize {
        try b.pad(4, 0);
        const at = b.out.items.len;
        try b.put(u32, @intCast(s.len));
        try b.out.appendSlice(b.a, s);
        try b.out.append(b.a, 0);
        return at;
    }

    fn strings(b: *Buf, l: []const []const u8) !usize {
        try b.pad(4, 0);
        const at = b.out.items.len;
        try b.put(u32, @intCast(l.len));
        try b.out.appendNTimes(b.a, 0, 4 * l.len);
        for (l, 0..) |s, i| b.point(at + 4 + 4 * i, try b.string(s));
        return at;
    }
};

/// Reads it as the FlatBuffers documentation says, and checks what a verifier checks.
const Reader = struct {
    s: []const u8,

    fn int(r: Reader, comptime T: type, at: usize) !T {
        if (at + @sizeOf(T) > r.s.len or at % @sizeOf(T) != 0) return error.BadOffset;
        return std.mem.readInt(T, r.s[at..][0..@sizeOf(T)], .little);
    }
    fn go(r: Reader, at: usize) !usize {
        const to = at + try r.int(u32, at);
        return if (to >= r.s.len or to == at) error.BadOffset else to;
    }
    fn field(r: Reader, t: usize, slot: usize) !?usize {
        const d: usize = @intCast(@as(i64, @intCast(t)) - try r.int(i32, t));
        const n = try r.int(u16, d);
        if (t + try r.int(u16, d + 2) > r.s.len) return error.BadTable;
        if (4 + 2 * slot >= n) return null;
        const o = try r.int(u16, d + 4 + 2 * slot);
        return if (o == 0) null else t + o;
    }
    fn text(r: Reader, at: usize) ![]const u8 {
        const p = try r.go(at);
        const n = try r.int(u32, p);
        if (r.s[p + 4 + n] != 0) return error.NoEnd;
        return r.s[p + 4 ..][0..n];
    }
};

test "psec: every field reads back, by the format's own rules" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const eq = std.testing.expectEqualStrings;
    const w = [_][]const u8{ "C:\\Users\\a b\\p", "C:\\t" };
    const ro = [_][]const u8{"C:\\Users\\a b\\p\\.git\\hooks"};
    for ([_]?[]const u8{ "http://127.0.0.1:61080", null }) |proxy| {
        const r: Reader = .{ .s = try encode(a, .{ .write = &w, .read = &ro, .ui = 0x1ff, .proxy = proxy }) };
        try eq("PSEC", r.s[4..8]);
        const top = try r.go(0);
        const v = (try r.field(top, 0)).?;
        try std.testing.expect(try r.int(u16, v) == 1 and try r.int(u16, v + 2) == 0);
        try std.testing.expectEqual(@as(u64, 0x1ff), try r.int(u64, (try r.field(top, 3)).?));
        for ([_]struct { usize, []const []const u8 }{ .{ 4, &w }, .{ 5, &ro } }) |x| {
            const l = try r.go((try r.field(top, x[0])).?);
            try std.testing.expectEqual(x[1].len, try r.int(u32, l));
            for (x[1], 0..) |s, i| try eq(s, try r.text(l + 4 + 4 * i));
        }
        try std.testing.expect(try r.field(top, 2) == null and try r.field(top, 6) == null and try r.field(top, 9) == null);
        const net = try r.go((try r.field(top, 7)).?);
        if (proxy) |u| {
            try eq("privateNetworkClientServer,networkLoopback", try r.text((try r.field(top, 1)).?));
            try eq(u, try r.text((try r.field(try r.go((try r.field(net, 0)).?), 0)).?));
            try eq("MXC-Loopback", try r.text((try r.field(net, 2)).?));
            try std.testing.expect(try r.field(net, 1) == null);
        } else {
            try std.testing.expect(try r.field(top, 1) == null and try r.field(net, 0) == null and try r.field(net, 2) == null);
            const out = try r.go((try r.field(net, 1)).?);
            try std.testing.expect(try r.field(out, 0) == null); // default_action: deny
        }
    }
}
