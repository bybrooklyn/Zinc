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
pub const Set = struct { by: []const u8, think: []const u8 }; // "anthropic/claude-x", "high"

pub const most = 12; // models remembered

pub const Data = struct {
    providers: []const Provider = &.{},
    used: []const Pick = &.{}, // the newest first
    main: ?[]const u8 = null, // "provider/model"; null: Zinc's own
    helper: ?[]const u8 = null,
    subs: ?[]const u8 = null, // for the subagents of a chat with a provider's model ("zinc": Zinc's own); null: the chat's
    subs_own: ?[]const u8 = null, // and of one with Zinc's own: that is free, and stays on this computer
    advice: enum { unasked, yes, no } = .unasked,
    search: enum { anthropic, zinc } = .anthropic, // whose web search Anthropic's models use
    favorites: []const Pick = &.{}, // in the order they were made
    levels: []const Set = &.{}, // how hard a model thinks, where the user has set it for that model
    host: []const u8 = "", // this computer's name at OpenAI (chatgpt.zig), random
    gpt: ?@import("../sign_in/chatgpt.zig").Known = null, // Zinc's registration there
    ssh: []const u8 = "", // the user's computer that has Zinc's own model, as ssh takes it (over_ssh/); "": this one
    ssh_port: u16 = 0, // its server's, as it was the last time

    pub fn provider(d: *const Data, id: []const u8) ?*const Provider {
        for (d.providers) |*p| if (eql(u8, p.id, id)) return p;
        return null;
    }

    pub fn favorite(d: *const Data, name: []const u8) bool {
        for (d.favorites) |*p| if (named(p, name)) return true;
        return false;
    }

    pub fn level(d: *const Data, name: []const u8) ?[]const u8 {
        for (d.levels) |x| if (eql(u8, x.by, name)) return x.think;
        return null;
    }

    /// One in use, which never falls off the end of `used`.
    fn keeps(d: *const Data, p: *const Pick) bool {
        for ([_]?[]const u8{ d.main, d.helper, d.subs, d.subs_own }) |n| if (n != null and named(p, n.?)) return true;
        return false;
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
    was: Data = .{}, // as it was read, or last saved: what differs is this chat's own (shared.zig)
    damaged: bool = false, // the file is there and cannot be read: it is kept beside before anything is saved

    pub const damaged_text = "~/.zinc/providers.json cannot be read, so no model of a provider is connected. Mend the file and start zinc again, or connect them anew with /providers: the old file then stays beside it as providers.json.damaged.";

    pub fn load(a: Allocator, io: std.Io, file: []const u8) Store {
        var s = read(a, io, file);
        s.was = s.d;
        return s;
    }

    fn read(a: Allocator, io: std.Io, file: []const u8) Store {
        var s: Store = .{ .a = a, .io = io, .file = file };
        const text = std.Io.Dir.cwd().readFileAlloc(io, file, a, .limited(4 << 20)) catch return s;
        s.d = std.json.parseFromSliceLeaky(Data, a, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch {
            s.damaged = std.mem.trim(u8, text, " \t\r\n").len > 0;
            return s;
        };
        // an address with a key must stay the one it was given for: only sound ones are taken
        for (s.d.providers) |*p| if (p.url.len > 0 and (table.address(a, p.url) catch null) == null) {
            s.d.providers = &.{};
            break;
        };
        return s;
    }

    /// Into the file as it is now: another chat may have saved meanwhile.
    pub fn save(s: *Store) !void {
        const now = read(s.a, s.io, s.file);
        const there = if (std.Io.Dir.cwd().access(s.io, s.file, .{})) |_| true else |_| false;
        if (now.damaged) {
            const cwd = std.Io.Dir.cwd();
            try cwd.rename(s.file, cwd, try std.mem.concat(s.a, u8, &.{ s.file, ".damaged" }), s.io);
        }
        const all = if (there and !now.damaged) try @import("shared.zig").over(s.a, s.was, s.d, now.d) else s.d;
        try @import("../../../server/api/settings/settings_api.zig").writeAtomic(s.a, s.io, s.file, try std.json.Stringify.valueAlloc(s.a, all, .{ .whitespace = .indent_1, .emit_null_optional_fields = false }));
        s.was = s.d; // (its lists are never changed in place, only others put there)
        s.damaged = false;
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
        if (s.d.pick(s.d.subs) == null and !eql(u8, s.d.subs orelse "", "zinc")) s.d.subs = null;
        if (s.d.pick(s.d.subs_own) == null) s.d.subs_own = null;
        var f: std.ArrayList(Pick) = .empty;
        for (s.d.favorites) |x| if (!eql(u8, x.provider, id)) try f.append(s.a, x);
        s.d.favorites = f.items;
        try s.save();
    }

    /// Make a model a favorite, or none any more. True: it is one now.
    pub fn favor(s: *Store, provider: []const u8, m: Model) !bool {
        const name = try std.fmt.allocPrint(s.a, "{s}/{s}", .{ provider, m.id });
        const was = s.d.favorite(name);
        var l: std.ArrayList(Pick) = .empty;
        for (s.d.favorites) |*x| if (!named(x, name)) try l.append(s.a, x.*);
        if (!was) try l.append(s.a, .{ .provider = try s.a.dupe(u8, provider), .model = try s.copy(m) });
        s.d.favorites = l.items;
        try s.save();
        return !was;
    }

    /// (what is given here may belong to a list on screen, which is gone soon)
    fn copy(s: *Store, m: Model) !Model {
        return std.json.parseFromSliceLeaky(Model, s.a, try std.json.Stringify.valueAlloc(s.a, m, .{}), .{ .allocate = .alloc_always });
    }

    /// How hard `name` thinks from now on, in every chat.
    pub fn think(s: *Store, name: []const u8, l: []const u8) !void {
        var all: std.ArrayList(Set) = .empty;
        for (s.d.levels) |x| if (!eql(u8, x.by, name)) try all.append(s.a, x);
        try all.append(s.a, .{ .by = try s.a.dupe(u8, name), .think = try s.a.dupe(u8, l) });
        s.d.levels = all.items;
        try s.save();
    }

    /// Remember a model; its name for `main` and `helper`.
    pub fn use(s: *Store, provider: []const u8, m: Model) ![]const u8 {
        const name = try std.fmt.allocPrint(s.a, "{s}/{s}", .{ provider, m.id });
        var l: std.ArrayList(Pick) = .empty;
        try l.append(s.a, .{ .provider = try s.a.dupe(u8, provider), .model = try s.copy(m) });
        for (s.d.used) |*x| {
            if (named(x, name)) continue;
            if (l.items.len < most or s.d.keeps(x)) try l.append(s.a, x.*);
        }
        s.d.used = l.items;
        return name;
    }

    /// The same for one that is needed once: it stands last, and is not the one that was used last.
    pub fn know(s: *Store, provider: []const u8, m: Model) !void {
        const name = try std.fmt.allocPrint(s.a, "{s}/{s}", .{ provider, m.id });
        if (s.d.pick(name) != null) return;
        var l: std.ArrayList(Pick) = .empty;
        for (s.d.used) |*x| if (l.items.len < most - 1 or s.d.keeps(x)) try l.append(s.a, x.*);
        try l.append(s.a, .{ .provider = try s.a.dupe(u8, provider), .model = try s.copy(m) });
        s.d.used = l.items;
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
    // one for a single task is known, and is not the last one used
    try r.know("openrouter", .{ .id = "once" });
    try std.testing.expect(eql(u8, r.d.used[0].model.id, "m19") and eql(u8, r.d.used[r.d.used.len - 1].model.id, "once") and r.d.pick("openrouter/once") != null and r.d.pick(r.d.main) != null);
    try std.testing.expectEqualStrings("https://openrouter.ai/api/v1", r.d.provider("openrouter").?.entry().url);
    try r.remove("openrouter");
    try std.testing.expect(r.d.main == null and r.d.helper != null and r.d.provider("openrouter") == null);
    try std.testing.expectEqualStrings("at-box-8000", try idOf(a, "http://box:8000/v1"));
    try tmp.dir.writeFile(io, .{ .sub_path = "providers.json", .data = "{\"providers\":[{\"id\":\"openrouter\",\"url\":\"ftp://x\"}]}" });
    r = .load(a, io, file);
    try std.testing.expectEqual(@as(usize, 0), r.d.providers.len);
}

test "the store: favorites in their order; a level for one model" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const file = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "providers.json" });
    var s: Store = .load(a, io, file);
    try s.connect(.{ .id = "anthropic" });
    try s.connect(.{ .id = "openai" });
    for ([_][2][]const u8{ .{ "anthropic", "a" }, .{ "openai", "b" }, .{ "anthropic", "c" } }) |x| try std.testing.expect(try s.favor(x[0], .{ .id = x[1] }));
    try s.think("anthropic/a", "high");
    try s.think("anthropic/a", "max");
    var r: Store = .load(a, io, file);
    try std.testing.expectEqualStrings("max", r.d.level("anthropic/a").?);
    try std.testing.expect(r.d.level("openai/b") == null and r.d.levels.len == 1);
    try std.testing.expect(eql(u8, r.d.favorites[1].model.id, "b") and r.d.favorite("anthropic/c"));
    try std.testing.expect(!try r.favor("openai", .{ .id = "b" }) and r.d.favorites.len == 2);
    try r.remove("anthropic");
    try std.testing.expect(r.d.favorites.len == 0);
}
