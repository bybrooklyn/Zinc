//! What is connected and who answers, in ~/.zinc/providers.json. No key stands in it, only
//! where one is. A model chosen once is kept with all that is known of it, so that the next
//! start asks nobody.
const std = @import("std");
const table = @import("table.zig");
const Model = @import("model.zig").Model;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

/// A provider the user connected.
pub const Provider = struct {
    id: []const u8, // of the table, or of the user's own address: "at-host"
    name: []const u8 = "", // theirs only
    url: []const u8 = "", // where it differs from the table's
    format: table.Format = .chat, // theirs only
    key: enum { none, stored, env, sign_in } = .none,
    passes: bool = false, // the user said yes to the models that it only passes on (ollama.zig)

    /// The table's line for it, with what is the user's own in place.
    pub fn entry(p: *const Provider) table.Entry {
        var e: table.Entry = if (table.find(p.id)) |x| x.* else .{ .id = p.id, .name = p.name, .url = p.url, .format = p.format, .sign_in = .address };
        if (p.url.len > 0) e.url = p.url;
        return e;
    }
};

pub const Pick = struct { provider: []const u8, model: Model };

pub const most = 12; // models remembered

pub const Data = struct {
    providers: []const Provider = &.{},
    used: []const Pick = &.{}, // the newest first
    main: ?[]const u8 = null, // "provider/model"; null: Zinc's own
    helper: ?[]const u8 = null,
    scout: ?[]const u8 = null, // a smaller one, for subagents that only search
    advice: enum { unasked, yes, no } = .unasked,
    host: []const u8 = "", // this computer's name at OpenAI (chatgpt.zig), random
    gpt: ?@import("chatgpt.zig").Known = null, // Zinc's registration there

    pub fn provider(d: *const Data, id: []const u8) ?*const Provider {
        for (d.providers) |*p| if (eql(u8, p.id, id)) return p;
        return null;
    }

    /// The model "provider/model" names.
    pub fn pick(d: *const Data, name: ?[]const u8) ?*const Pick {
        const n = name orelse return null;
        for (d.used) |*p| if (named(p, n) and d.provider(p.provider) != null) return p;
        return null;
    }
};

pub fn named(p: *const Pick, n: []const u8) bool {
    return n.len == p.provider.len + 1 + p.model.id.len and std.mem.startsWith(u8, n, p.provider) and n[p.provider.len] == '/' and std.mem.endsWith(u8, n, p.model.id);
}

pub const Store = struct {
    a: Allocator, // an arena: what was read stays valid
    io: std.Io,
    file: []const u8,
    d: Data = .{},

    pub fn load(a: Allocator, io: std.Io, file: []const u8) Store {
        var s: Store = .{ .a = a, .io = io, .file = file };
        const text = std.Io.Dir.cwd().readFileAlloc(io, file, a, .limited(4 << 20)) catch return s;
        s.d = std.json.parseFromSliceLeaky(Data, a, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return s;
        // an address with a key must stay the one it was given for: only sound ones are taken
        for (s.d.providers) |*p| if (p.url.len > 0 and (table.address(a, p.url) catch null) == null) {
            s.d.providers = &.{};
            break;
        };
        return s;
    }

    pub fn save(s: *Store) !void {
        try @import("../../server/settings_api.zig").writeAtomic(s.a, s.io, s.file, try std.json.Stringify.valueAlloc(s.a, s.d, .{ .whitespace = .indent_1, .emit_null_optional_fields = false }));
    }

    pub fn connect(s: *Store, p: Provider) !void {
        var l: std.ArrayList(Provider) = .empty;
        for (s.d.providers) |x| if (!eql(u8, x.id, p.id)) try l.append(s.a, x);
        try l.append(s.a, p);
        s.d.providers = l.items;
        try s.save();
    }

    pub fn remove(s: *Store, id: []const u8) !void {
        var l: std.ArrayList(Provider) = .empty;
        for (s.d.providers) |x| if (!eql(u8, x.id, id)) try l.append(s.a, x);
        s.d.providers = l.items;
        var u: std.ArrayList(Pick) = .empty;
        for (s.d.used) |x| if (!eql(u8, x.provider, id)) try u.append(s.a, x);
        s.d.used = u.items;
        if (s.d.pick(s.d.main) == null) s.d.main = null;
        if (s.d.pick(s.d.helper) == null) s.d.helper = null;
        if (s.d.pick(s.d.scout) == null) s.d.scout = null;
        try s.save();
    }

    /// Remember a model; its name for `main` and `helper`.
    pub fn use(s: *Store, provider: []const u8, m: Model) ![]const u8 {
        const name = try std.fmt.allocPrint(s.a, "{s}/{s}", .{ provider, m.id });
        var l: std.ArrayList(Pick) = .empty;
        try l.append(s.a, .{ .provider = provider, .model = m });
        for (s.d.used) |*x| {
            if (named(x, name)) continue;
            // those in use never fall off the end
            const kept = for ([_]?[]const u8{ s.d.main, s.d.helper, s.d.scout }) |n| {
                if (n != null and named(x, n.?)) break true;
            } else false;
            if (l.items.len < most or kept) try l.append(s.a, x.*);
        }
        s.d.used = l.items;
        return name;
    }
};

/// An id for an address of the user's own: "at-box-8000".
pub fn idOf(a: Allocator, url: []const u8) ![]const u8 {
    const s = try std.mem.concat(a, u8, &.{ "at-", table.host(url) });
    for (s) |*c| if (!std.ascii.isAlphanumeric(c.*)) {
        c.* = '-';
    };
    return s;
}

test "the store: connected, chosen, remembered, removed; no key in the file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const file = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "providers.json" });
    var s: Store = .load(a, io, file);
    try std.testing.expect(s.d.providers.len == 0 and s.d.main == null);
    try s.connect(.{ .id = "openrouter", .key = .stored });
    try s.connect(.{ .id = "at-box-8000", .name = "box:8000", .url = "http://box:8000/v1", .format = .messages });
    s.d.main = try s.use("openrouter", .{ .id = "a/b-1", .name = "B 1", .ctx = 5, .efforts = &.{ .low, .max }, .price = .{ .in = 1.5 } });
    s.d.helper = try s.use("at-box-8000", .{ .id = "x" });
    s.d.advice = .yes;
    for (0..20) |i| _ = try s.use("openrouter", .{ .id = try std.fmt.allocPrint(a, "m{d}", .{i}) });
    try s.save();
    var r: Store = .load(a, io, file);
    const m = r.d.pick(r.d.main).?;
    try std.testing.expect(eql(u8, m.model.label(), "B 1") and m.model.efforts.len == 2 and m.model.price.?.in == 1.5 and r.d.advice == .yes and r.d.used.len <= most + 2);
    const e = r.d.provider("at-box-8000").?.entry();
    try std.testing.expect(eql(u8, e.url, "http://box:8000/v1") and e.format == .messages and eql(u8, e.name, "box:8000"));
    try std.testing.expectEqualStrings("https://openrouter.ai/api/v1", r.d.provider("openrouter").?.entry().url);
    try r.remove("openrouter");
    try std.testing.expect(r.d.main == null and r.d.helper != null and r.d.provider("openrouter") == null);
    try std.testing.expectEqualStrings("at-box-8000", try idOf(a, "http://box:8000/v1"));
    try tmp.dir.writeFile(io, .{ .sub_path = "providers.json", .data = "{\"providers\":[{\"id\":\"openrouter\",\"url\":\"ftp://x\"}]}" });
    r = .load(a, io, file);
    try std.testing.expectEqual(@as(usize, 0), r.d.providers.len);
}
