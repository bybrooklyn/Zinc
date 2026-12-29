//! Two chats that are open at once share ~/.zinc/providers.json (store.zig): what one of them saves
//! is its own changes, put into the file as it is now. The whole file was written as it had been when
//! that chat began, and what the other had connected meanwhile was gone.
const std = @import("std");
const store = @import("store.zig");
const Data = store.Data;
const Allocator = std.mem.Allocator;

/// `ours`, made from `was`, over the file's `theirs`.
pub fn over(a: Allocator, was: Data, ours: Data, theirs: Data) !Data {
    var out = theirs;
    inline for (@typeInfo(Data).@"struct".field_names) |f| {
        const T = @FieldType(Data, f);
        const mine = @field(ours, f);
        if (!try same(a, @field(was, f), mine)) @field(out, f) = if (comptime listed(T)) try list(a, @field(was, f), mine, @field(theirs, f)) else mine;
    }
    return out;
}

fn listed(comptime T: type) bool {
    return T == []const store.Provider or T == []const store.Pick or T == []const store.Set;
}

/// In our order; what they added stands behind it, and what they took away, and we did not touch, goes.
fn list(a: Allocator, was: anytype, ours: @TypeOf(was), theirs: @TypeOf(was)) !@TypeOf(was) {
    var out: std.ArrayList(std.meta.Elem(@TypeOf(was))) = .empty;
    for (ours) |x| {
        const old = find(was, x) orelse {
            try out.append(a, x);
            continue;
        };
        if (!try same(a, old, x)) try out.append(a, x) else if (find(theirs, x)) |y| try out.append(a, y);
    }
    for (theirs) |y| if (find(was, y) == null and find(ours, y) == null) try out.append(a, y);
    return out.items;
}

fn find(l: anytype, x: std.meta.Elem(@TypeOf(l))) ?@TypeOf(x) {
    const eql = std.mem.eql;
    for (l) |y| if (switch (@TypeOf(x)) {
        store.Provider => eql(u8, x.id, y.id),
        store.Pick => eql(u8, x.provider, y.provider) and eql(u8, x.model.id, y.model.id),
        store.Set => eql(u8, x.by, y.by),
        else => comptime unreachable,
    }) return y;
    return null;
}

fn same(a: Allocator, x: anytype, y: @TypeOf(x)) !bool {
    return std.mem.eql(u8, try std.json.Stringify.valueAlloc(a, x, .{}), try std.json.Stringify.valueAlloc(a, y, .{}));
}

test "the store: two open chats do not write over each other's; a damaged file is kept beside, and said" {
    const Store = store.Store;
    const io = std.testing.io;
    const eql = std.testing.expectEqualStrings;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const file = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "providers.json" });
    var first: Store = .load(a, io, file);
    try first.connect(.{ .id = "openai", .key = .stored });
    try first.connect(.{ .id = "groq", .key = .stored });
    var one: Store = .load(a, io, file);
    var two: Store = .load(a, io, file);
    try one.connect(.{ .id = "anthropic", .key = .stored });
    one.d.main = try one.use("anthropic", .{ .id = "claude" });
    try one.save();
    try two.think("openai/x", "high"); // it knows nothing of the first one's
    try two.remove("groq");
    try two.connect(.{ .id = "openai", .key = .env }); // changed here only
    var r: Store = .load(a, io, file);
    try std.testing.expect(r.d.provider("anthropic") != null and r.d.provider("groq") == null and r.d.provider("openai").?.key == .env);
    try eql("anthropic/claude", r.d.main.?);
    try eql("high", r.d.level("openai/x").?);
    try one.remove("anthropic"); // and it stays away
    try two.think("openai/x", "low");
    r = .load(a, io, file);
    try std.testing.expect(r.d.provider("anthropic") == null and r.d.main == null and !r.damaged);
    // cut in the middle, as by a full disk or a slip of the hand
    try tmp.dir.writeFile(io, .{ .sub_path = "providers.json", .data = "{\"providers\":[{\"id\":\"openr" });
    r = .load(a, io, file);
    try std.testing.expect(r.damaged and r.d.providers.len == 0);
    try eql("{\"providers\":[{\"id\":\"openr", try tmp.dir.readFileAlloc(io, "providers.json", a, .unlimited)); // (as it was, until something is saved)
    try r.connect(.{ .id = "openai", .key = .stored });
    try eql("{\"providers\":[{\"id\":\"openr", try tmp.dir.readFileAlloc(io, "providers.json.damaged", a, .unlimited));
    r = .load(a, io, file);
    try std.testing.expect(!r.damaged and r.d.provider("openai") != null);
}
