//! Which models the connected providers have, for the Models screen: at once what they had the
//! last time (~/.zinc/cache/models), and each provider's own answer when it comes. Nobody waits
//! for a slow one: all are asked at the same time, on threads, once in a session.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Who = @import("who.zig").Who;
const envKey = @import("who.zig").envKey;
const spend = @import("spend.zig");
const term = @import("../screen/term.zig");
const table = @import("../../other_ai_providers/models/table.zig");
const list = @import("../../other_ai_providers/models/models.zig");
const store = @import("../../other_ai_providers/models/store.zig");
const Model = @import("../../other_ai_providers/models/model.zig").Model;
const ollama = @import("../../other_ai_providers/models/ollama.zig");
const wire = @import("../../other_ai_providers/connection/wire.zig");
const writeAtomic = @import("../../../server/api/settings/settings_api.zig").writeAtomic;

const Key = @FieldType(store.Provider, "key");
pub var patience_ms: i64 = 3000; // then the list of providers says that it has not answered (a test waits shorter)

pub const Group = struct {
    id: []const u8,
    name: []const u8,
    local: bool, // a program of the table on this computer: no key, no prices
    host: []const u8 = "", // of models that a program here only passes on: who runs them (ollama.zig)
    models: []const Model = &.{},
    state: enum { answered, asked, late, failed } = .answered,
    wrong: anyerror = error.Unreachable, // of `failed`
    spent: spend.Spent = .{},
};

/// One provider that is asked, on a thread of its own.
pub const Asked = struct {
    w: *Who,
    e: table.Entry,
    key: Key = .none,
    found: bool = false, // nobody connected it: it is looked whether it is there
    ar: *std.heap.ArenaAllocator,
    th: ?std.Thread = null,
    t0: i64,
    got: anyerror![]const Model = error.Unreachable,
    over: std.atomic.Value(bool) = .init(false),
    taken: bool = false, // `settle` has seen it

    fn run(x: *Asked) void {
        x.got = x.ask();
        x.over.store(true, .release);
        term.ring(); // the screen draws it
    }

    fn ask(x: *Asked) ![]const Model {
        const a = x.ar.allocator();
        const w = x.w;
        const stop: wire.Stop = .{ .ctx = w, .f = closing };
        const key = switch (x.key) {
            .none => "",
            .stored => w.keys.get(a, x.e.id) orelse "",
            .env => envKey(&x.e) orelse "",
            .sign_in => try w.plan.?.token(a, false, stop),
        };
        return fetch(w, a, &x.e, key, if (x.found) 1500 else 20_000, stop);
    }
};

fn closing(ctx: *anyopaque) bool {
    const w: *Who = @ptrCast(@alignCast(ctx));
    return w.closing.load(.acquire);
}

/// A provider's own list, with what the public catalogue knows beside it.
pub fn fetch(w: *Who, a: Allocator, e: *const table.Entry, key: []const u8, ms: i64, stop: ?wire.Stop) ![]const Model {
    const in_table = table.find(e.id) != null and e.sign_in != .local and e.sign_in != .openrouter; // (OpenRouter says it all itself)
    const facts = if (in_table) list.about(a, w.io, &w.wire, try std.fmt.allocPrint(a, "{s}/cache/models.dev", .{w.data}), e.devId(), w.catalogue, stop) else null;
    const l = try ollama.mark(a, &w.wire, e, try list.askWithin(a, &w.wire, e, key, facts, stop, ms), stop, ms);
    for (l) |*m| if (ollama.passed(e, m).len > 0) {
        // (the catalogue is asked only where a model runs elsewhere anyway)
        const f = list.about(a, w.io, &w.wire, try std.fmt.allocPrint(a, "{s}/cache/models.dev", .{w.data}), "ollama-cloud", w.catalogue, stop) orelse break;
        return ollama.known(a, l, f);
    };
    return l;
}

/// Ask everybody whose list this session does not have, and look for servers on this computer.
/// Those that failed before are asked again.
pub fn begin(w: *Who) !void {
    _ = try settle(w);
    var n: usize = 0;
    for (w.asked.items) |x| if (!x.taken) {
        w.asked.items[n] = x;
        n += 1;
    };
    w.asked.items.len = n;
    for (w.s.d.providers) |*p| if (w.listed(p.id) == null and !busy(w, p.id)) {
        if (p.key == .sign_in) _ = try w.holder();
        try ask(w, p.entry(), p.key, false);
    };
    if (w.near) for (table.all) |*e| if (e.sign_in == .local and w.s.d.provider(e.id) == null and !busy(w, e.id)) try ask(w, e.*, .none, true);
}

fn busy(w: *const Who, id: []const u8) bool {
    for (w.asked.items) |x| if (std.mem.eql(u8, x.e.id, id)) return true;
    return false;
}

fn ask(w: *Who, e: table.Entry, key: Key, found: bool) !void {
    const a = w.ar.allocator();
    const x = try a.create(Asked);
    x.* = .{ .w = w, .e = e, .key = key, .found = found, .ar = try w.keepArena(), .t0 = wire.ms(w.io) };
    x.e.id = try a.dupe(u8, e.id); // (the entry may be of a provider that is removed meanwhile)
    x.e.url = try a.dupe(u8, e.url);
    try w.asked.append(a, x);
    x.th = std.Thread.spawn(.{}, Asked.run, .{x}) catch null;
    if (x.th == null) x.run();
}

/// Whether the server of `id` that nobody connected was looked for and has models.
pub fn answers(w: *const Who, id: []const u8) bool {
    for (w.asked.items) |x| if (x.found and x.taken and std.mem.eql(u8, x.e.id, id)) {
        const l = x.got catch return false;
        return l.len > 0;
    };
    return false;
}

/// Take in what has come. True: something has, or somebody is late now.
pub fn settle(w: *Who) !bool {
    var news = false;
    for (w.asked.items) |x| {
        if (x.taken) continue;
        if (!x.over.load(.acquire)) {
            const t = wire.ms(w.io) - x.t0;
            news = news or (t >= patience_ms and t < patience_ms + 1000);
            continue;
        }
        if (x.th) |t| t.join();
        x.th = null;
        x.taken = true;
        news = true;
        const l = x.got catch continue;
        if (!x.found and w.listed(x.e.id) == null) try keep(w, x.e.id, l);
    }
    return news;
}

/// `l` is what `id` has, for this session and the next start.
pub fn keep(w: *Who, id: []const u8, l: []const Model) !void {
    const a = w.ar.allocator();
    w.unlist(id);
    try w.lists.append(a, .{ .id = try a.dupe(u8, id), .models = l });
    var ar: std.heap.ArenaAllocator = .init(w.ar.child_allocator);
    defer ar.deinit();
    const t = ar.allocator();
    const f = try file(t, w, id);
    std.Io.Dir.cwd().createDirPath(w.io, std.fs.path.dirname(f).?) catch return;
    writeAtomic(t, w.io, f, try std.json.Stringify.valueAlloc(t, l, .{ .emit_null_optional_fields = false })) catch {};
}

fn file(a: Allocator, w: *const Who, id: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}/cache/models/{s}.json", .{ w.data, id });
}

/// What it had the last time.
fn stored(a: Allocator, w: *const Who, id: []const u8) []const Model {
    const s = std.Io.Dir.cwd().readFileAlloc(w.io, file(a, w, id) catch return &.{}, a, .limited(16 << 20)) catch return &.{};
    return std.json.parseFromSliceLeaky([]const Model, a, s, .{ .ignore_unknown_fields = true }) catch &.{};
}

/// Every provider with what is known of it now: `new` first, then who answers, then the others.
pub fn groups(w: *Who, a: Allocator, new: []const u8) ![]Group {
    const day = spend.today();
    const paid = spend.month(a, w.io, w.data, day);
    var out: std.ArrayList(Group) = .empty;
    for (w.s.d.providers) |*p| {
        const e = p.entry();
        var g: Group = .{ .id = p.id, .name = e.name, .local = e.sign_in == .local, .spent = spend.of(paid, p.id, day) };
        if (w.listed(p.id)) |l| g.models = l else {
            g.state = .asked;
            for (w.asked.items) |x| if (std.mem.eql(u8, x.e.id, p.id)) {
                if (!x.taken) {
                    if (wire.ms(w.io) - x.t0 >= patience_ms) g.state = .late;
                } else if (x.got) |_| {} else |err| {
                    g.state = .failed;
                    g.wrong = err;
                }
            };
            if (!g.local) g.models = stored(a, w, p.id);
            if (!g.local and g.models.len == 0) { // what was used before is known all the same
                var l: std.ArrayList(Model) = .empty;
                for (w.s.d.used) |u| if (std.mem.eql(u8, u.provider, p.id)) try l.append(a, u.model);
                g.models = l.items;
            }
            // (who answers has its row at once, and the mark can stand there from the beginning)
            if (g.models.len == 0) if (w.now.load(.acquire)) |c| if (std.mem.eql(u8, c.entry.id, p.id)) {
                g.models = try a.dupe(Model, &.{c.model});
            };
        }
        try split(a, &out, &e, g);
    }
    for (w.asked.items) |x| if (x.found and x.taken) if (x.got) |l| {
        if (l.len > 0 and w.s.d.provider(x.e.id) == null) try split(a, &out, &x.e, .{ .id = x.e.id, .name = x.e.name, .local = true, .models = l });
    } else |_| {};
    const now = if (w.now.load(.acquire)) |n| std.mem.sliceTo(n.by, '/') else "";
    var n: usize = 0;
    for ([_][]const u8{ new, now }) |id| for (n..out.items.len) |i| if (id.len > 0 and std.mem.eql(u8, out.items[i].id, id)) {
        const x = out.orderedRemove(i);
        out.insertAssumeCapacity(n, x);
        n += 1;
    };
    return out.items;
}

/// `g`, and in a group of their own those of its models that run elsewhere.
fn split(a: Allocator, out: *std.ArrayList(Group), e: *const table.Entry, g: Group) !void {
    var here = g;
    var far = g;
    var near: std.ArrayList(Model) = .empty;
    var gone: std.ArrayList(Model) = .empty;
    for (g.models) |m| {
        const h = ollama.passed(e, &m);
        if (h.len > 0) far.host = h;
        try (if (h.len > 0) &gone else &near).append(a, m);
    }
    here.models = near.items;
    far.models = gone.items;
    far.local = false;
    far.name = ollama.cloud(far.host);
    // (a server that has only such models has nothing to show for this computer)
    if (gone.items.len == 0 or near.items.len > 0) try out.append(a, here);
    if (gone.items.len > 0) try out.append(a, far);
}

/// Wait until all have answered, or `stop`: for a name that is typed, not picked.
pub fn all(w: *Who, stop: wire.Stop) !void {
    try begin(w);
    while (true) {
        _ = try settle(w);
        for (w.asked.items) |x| {
            if (!x.taken) break;
        } else return;
        if (stop.f(stop.ctx)) return error.Interrupted;
        try std.Io.sleep(w.io, .fromMilliseconds(20), .awake);
    }
}

/// The makers of the models the user picked: "anthropic", also for OpenRouter's Claude.
pub fn makers(a: Allocator, w: *const Who) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (w.s.d.used) |*u| {
        const m = list.maker(u.model.id);
        try out.append(a, if (m.len > 0) m else u.provider);
    }
    return out.items;
}

/// The chat is over. False: a thread still waits (for a keyring, say), and what it uses stays.
pub fn end(w: *Who) bool {
    w.closing.store(true, .release);
    for (0..100) |_| {
        for (w.asked.items) |x| {
            if (!x.over.load(.acquire)) break;
        } else break;
        std.Io.sleep(w.io, .fromMilliseconds(10), .awake) catch break;
    } else return false;
    for (w.asked.items) |x| if (x.th) |t| t.join();
    return true;
}
