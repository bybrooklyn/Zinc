//! What only Ollama's own API says. Under one address on this computer it lists models of two
//! kinds: those it runs here, and those it passes on to Ollama's cloud. A model of the second kind
//! is far away in all that Zinc does (`away`, Conn.far): the user is asked before it gets a chat,
//! and logins are held back.
const std = @import("std");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const got = @import("../formats/got.zig");
const table = @import("table.zig");
const wire = @import("../connection/wire.zig");
const Model = @import("model.zig").Model;
const Effort = @import("model.zig").Effort;
const list = @import("models.zig");
const Fault = @import("../connection/fault.zig").Fault;
const Kind = @import("../connection/fault.zig").Kind;

const home = "ollama.com";

/// Where its own API is; null: it is no Ollama, or none on this computer. Under an address that
/// the user typed one can be, too.
fn api(e: *const table.Entry) ?[]const u8 {
    if (!table.here(e.url) or !(eql(u8, e.id, "ollama") or e.sign_in == .address)) return null;
    return if (std.mem.endsWith(u8, e.url, "/v1")) e.url[0 .. e.url.len - 3] else e.url;
}

/// Ollama's rule for names (its internal/modelref): "gemma4:cloud", "gemma4:31b-cloud". The other
/// way does not hold: what `ollama cp` made of one has any name (`mark` asks).
fn named(id: []const u8) bool {
    const i = std.mem.lastIndexOfScalar(u8, id, ':') orelse return false;
    const tag = std.mem.trim(u8, id[i + 1 ..], " ");
    if (std.ascii.eqlIgnoreCase(tag, "cloud")) return true;
    return std.mem.indexOfScalar(u8, tag, '/') == null and std.ascii.endsWithIgnoreCase(tag, "-cloud");
}

/// Whether a chat with `m` leaves this computer.
pub fn away(e: *const table.Entry, m: *const Model) bool {
    return !table.here(e.url) or passed(e, m).len > 0;
}

/// Who runs `m`, when `e` is on this computer and only passes it on: "ollama.com"; else "".
pub fn passed(e: *const table.Entry, m: *const Model) []const u8 {
    if (!table.here(e.url)) return "";
    return if (m.host.len > 0) m.host else if (api(e) != null and named(m.id)) home else "";
}

/// "Ollama", or the host it is.
pub fn who(host: []const u8) []const u8 {
    return if (eql(u8, host, home)) "Ollama" else host;
}

/// The name of a group of such models.
pub fn cloud(host: []const u8) []const u8 {
    return if (eql(u8, host, home)) "Ollama Cloud" else host;
}

/// What its local server answers for a model of the cloud, where the status alone would mislead
/// (its document "Errors", and server/cloud_proxy.go): what is wrong, and what the user can do.
pub fn trouble(f: *const Fault) ?struct { Kind, []const u8 } {
    if (f.status == 401) return .{ .key, "Ollama wants you to sign in for its cloud models: run ollama signin in a terminal, then /retry." };
    if (f.status == 403 and std.ascii.findIgnoreCase(f.say, "disabled") != null) return .{ .key, "Ollama's cloud is turned off in the settings of Ollama on this computer. /model picks another model." };
    if (f.status == 403) return .{ .key, "Ollama does not let your account use this model. /model picks another one." };
    if (f.status == 402 or (f.status == 429 and std.ascii.findIgnoreCase(f.say, "usage") != null)) return .{ .credit, "Your Ollama account does not have this model, or its limit is reached. /model picks another one, your plan is here: https://ollama.com/settings" };
    if (f.status == 502) return .{ .line, "Ollama does not reach its cloud. Is there a network? /retry asks again." };
    return null;
}

/// Below this a model reads one file and has no room left.
pub const enough = 16 * 1024;

/// What the user reads of so little (its documents "Context length" and "FAQ").
pub fn little(buf: []u8, label: []const u8, n: usize) []const u8 {
    var b: [16]u8 = undefined;
    return std.fmt.bufPrint(buf, "Ollama gives {s} {s} tokens, too few for work on files. OLLAMA_CONTEXT_LENGTH=65536 ollama serve gives it more, or the settings of the Ollama app.", .{ label, @import("../../terminal_chat/screen/stats.zig").count(&b, n) }) catch "";
}

/// The context that `id` really has here. Ollama gives it what its settings and the memory allow,
/// says how much only of a model that is loaded, and cuts a longer chat without a word.
/// `load`: it is loaded for that, which can take a minute. 0: nobody knows.
pub fn room(a: Allocator, w: *wire.Wire, e: *const table.Entry, id: []const u8, load: bool, stop: ?wire.Stop) usize {
    if (load) _ = ask(a, w, e, "/api/generate", std.json.Stringify.valueAlloc(a, .{ .model = id }, .{}) catch return 0, stop, 600_000);
    const o = ask(a, w, e, "/api/ps", "", stop, 2000) orelse return 0;
    return got.int(find(got.list(o, "models"), id) orelse return 0, "context_length") orelse 0;
}

/// The list again, with what Ollama's own API says of each: where it runs, how long its context
/// is. What is no model to talk to is left out.
pub fn mark(a: Allocator, w: *wire.Wire, e: *const table.Entry, l: []const Model, stop: ?wire.Stop, ms: i64) ![]const Model {
    // (another server under an address of the user's is not asked: Ollama's names all have a tag)
    if (l.len == 0) return l;
    for (l) |*m| if (std.mem.indexOfScalar(u8, m.id, ':') == null) return l;
    const all = tags(a, w, e, stop, ms) orelse return l;
    const live = ask(a, w, e, "/api/ps", "", stop, 2000);
    const end = wire.ms(w.http.io) + @min(ms, 4000);
    var out: std.ArrayList(Model) = .empty;
    for (l) |m_| {
        var m = m_;
        if (find(all, m.id)) |t| {
            m.host = remote(t);
        }
        // (its cloud's own name for it, where no other one here has that)
        const s = stem(m.id);
        if (s.len < m.id.len and passed(e, &m).len > 0) m.name = for (l) |*x| {
            if (eql(u8, x.id, s)) break m.name;
        } else s;
        const left = end - wire.ms(w.http.io); // (a list with less in it is better than none)
        if (left > 0) if (ask(a, w, e, "/api/show", try std.json.Stringify.valueAlloc(a, .{ .model = m.id }, .{}), stop, left)) |o| if (!shown(a, &m, o, passed(e, &m).len > 0)) continue;
        // (one that is loaded has the context that it has)
        if (live) |o| if (find(got.list(o, "models"), m.id)) |x| {
            m.ctx = got.int(x, "context_length") orelse m.ctx;
        };
        try out.append(a, m);
    }
    return out.items;
}

/// What /api/show has for `m`. False: it is not one to talk to.
fn shown(a: Allocator, m: *Model, o: got.Obj, cloudy: bool) bool {
    const can = got.list(o, "capabilities");
    if (can.len > 0 and !holds(can, "completion")) return false;
    m.eyes = m.eyes or holds(can, "vision");
    m.video = m.video or holds(can, "video");
    m.audio = m.audio or holds(can, "audio");
    if (got.obj(o, "thinking")) |x| m.efforts = levels(a, got.list(x, "values")) catch m.efforts;
    const info = got.obj(o, "model_info") orelse return true;
    var b: [120]u8 = undefined;
    m.most = got.int(info, std.fmt.bufPrint(&b, "{s}.context_length", .{got.str(info, "general.architecture")}) catch return true) orelse 0;
    // Its cloud gives a model all of it. On this computer Ollama gives it what the memory allows,
    // and says how much only when that is set by hand, or once it runs.
    m.ctx = if (cloudy) m.most else got.int(o, "serving_context_length") orelse m.ctx;
    return true;
}

/// How a model can be told to think: names of levels, or only on and off.
fn levels(a: Allocator, l: []const std.json.Value) ![]const Effort {
    var out: std.ArrayList(Effort) = .empty;
    var on = false;
    for (l) |x| switch (x) {
        .bool => |b| if (b) {
            on = true;
        } else try out.append(a, .none),
        .string => |s| if (std.meta.stringToEnum(Effort, s)) |e| try out.append(a, e),
        else => {},
    };
    const named_ = for (out.items) |e| {
        if (e != .none) break true;
    } else false;
    // (its OpenAI side takes any level as "on")
    if (!named_) if (on) try out.append(a, .medium) else out.clearRetainingCapacity();
    return out.items;
}

/// What the catalogue has of the models that run in its cloud, under their names there.
pub fn known(a: Allocator, l: []const Model, facts: got.Obj) ![]const Model {
    const out = try a.dupe(Model, l);
    for (out) |*m| if (m.host.len > 0 or named(m.id)) {
        const k = got.obj(facts, stem(m.id)) orelse continue;
        try list.enrich(a, m, k);
        if (m.can_off and std.mem.indexOfScalar(Effort, m.efforts, .none) == null) {
            m.efforts = try std.mem.concat(a, Effort, &.{ &.{.none}, if (m.efforts.len > 0) m.efforts else &.{.medium} });
        }
    };
    return out;
}

/// "gemma4:31b-cloud" -> "gemma4:31b", "glm-5.2:cloud" -> "glm-5.2"
fn stem(id: []const u8) []const u8 {
    for ([_][]const u8{ ":cloud", "-cloud" }) |x| if (std.ascii.endsWithIgnoreCase(id, x)) return id[0 .. id.len - x.len];
    return id;
}

fn holds(l: []const std.json.Value, w: []const u8) bool {
    for (l) |x| if (x == .string and eql(u8, x.string, w)) return true;
    return false;
}

/// The same for one model, before the first words go to it: since it was listed, its name can
/// have become another's. "": it runs here, or nobody says so.
pub fn look(a: Allocator, w: *wire.Wire, e: *const table.Entry, id: []const u8, stop: ?wire.Stop) []const u8 {
    if (!eql(u8, e.id, "ollama")) return "";
    const all = tags(a, w, e, stop, 2000) orelse return "";
    return if (find(all, id)) |t| remote(t) else "";
}

fn remote(t: got.Obj) []const u8 {
    const h = got.str(t, "remote_host");
    if (h.len == 0) return if (got.str(t, "remote_model").len > 0) home else "";
    const s = table.host(h);
    return if (std.mem.lastIndexOfScalar(u8, s, ':')) |i| s[0..i] else s;
}

fn tags(a: Allocator, w: *wire.Wire, e: *const table.Entry, stop: ?wire.Stop, ms: i64) ?[]const std.json.Value {
    return got.list(ask(a, w, e, "/api/tags", "", stop, ms) orelse return null, "models");
}

fn ask(a: Allocator, w: *wire.Wire, e: *const table.Entry, path: []const u8, body: []const u8, stop: ?wire.Stop, ms: i64) ?got.Obj {
    const at = api(e) orelse return null;
    const r = w.fetch(a, .{ .method = if (body.len > 0) .POST else .GET, .url = std.mem.concat(a, u8, &.{ at, path }) catch return null, .body = body, .quiet_ms = ms, .connect_ms = @min(ms, 2000), .stop = stop }) catch return null;
    return if (r.status == 200) got.parse(a, r.body) else null;
}

/// ("gemma4" and "gemma4:latest" are one)
fn find(all: []const std.json.Value, id: []const u8) ?got.Obj {
    for (all) |x| if (x == .object) {
        const n = got.str(x.object, "name");
        const long = if (n.len > id.len) n else id;
        const short = if (n.len > id.len) id else n;
        if (short.len > 0 and std.mem.startsWith(u8, long, short) and (long.len == short.len or eql(u8, long[short.len..], ":latest"))) return x.object;
    };
    return null;
}

test "ollama: which of its models leave this computer, by its own word and its own rule for names" {
    const t = std.testing;
    const here = table.find("ollama").?.*;
    for ([_]struct { []const u8, bool }{
        .{ "gemma4:31b-cloud", true }, .{ "glm-5.2:cloud", true },    .{ "x/y:7b-CLOUD", true },
        .{ "gemma4:31b", false },      .{ "cloud", false },           .{ "cloud-9:7b", false },
        .{ "my-cloud", false },        .{ "host:80/a-cloud", false },
    }) |x| try t.expectEqual(x[1], away(&here, &.{ .id = x[0] }));
    try t.expect(away(&here, &.{ .id = "mine", .host = "ollama.com" }));
    try t.expectEqualStrings("ollama.com", passed(&here, &.{ .id = "glm-5.2:cloud" }));
    // the name says it for Ollama alone, and a server elsewhere is far with all it has
    try t.expect(!away(table.find("lmstudio").?, &.{ .id = "a:cloud" }));
    const box: table.Entry = .{ .id = "at-box", .name = "Box", .url = "http://192.168.1.4:11434/v1", .sign_in = .address };
    try t.expect(away(&box, &.{ .id = "gemma4:31b" }) and passed(&box, &.{ .id = "gemma4:31b" }).len == 0);
    // what /api/tags says
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const all = got.list(got.parse(ar.allocator(),
        \\{"models":[{"name":"mine:latest","remote_model":"gemma4:31b","remote_host":"https://ollama.com:443","size":380},
        \\{"name":"gemma4:31b","size":19872345678},{"name":"odd:1b","remote_model":"x"}]}
    ).?, "models");
    try t.expectEqualStrings("ollama.com", remote(find(all, "mine").?));
    try t.expectEqualStrings("", remote(find(all, "gemma4:31b").?));
    try t.expectEqualStrings("ollama.com", remote(find(all, "odd:1b").?));
    try t.expect(find(all, "gemma4") == null and find(all, "min") == null);
}

test "ollama: the levels of thinking, and what the catalogue knows of a model of the cloud" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]struct { []const u8, []const Effort }{
        .{ "[false,true]", &.{ .none, .medium } },                        .{ "[false]", &.{} },
        .{ "[\"low\",\"medium\",\"high\"]", &.{ .low, .medium, .high } }, .{ "[false,\"high\",\"max\"]", &.{ .none, .high, .max } },
    }) |x| try t.expectEqualSlices(Effort, x[1], try levels(a, (try std.json.parseFromSliceLeaky(std.json.Value, a, x[0], .{})).array.items));
    const f = got.parse(a,
        \\{"glm-5.2":{"name":"GLM-5.2","family":"glm","limit":{"context":976000},"cost":{"input":1.4,"output":4.4},
        \\"reasoning_options":[{"type":"toggle"},{"type":"effort","values":["high","max"]}],"modalities":{"input":["text"]}}}
    ).?;
    const l = try known(a, &.{ .{ .id = "glm-5.2:cloud" }, .{ .id = "glm-5.2" }, .{ .id = "gemma4:31b-cloud" } }, f);
    try t.expect(l[0].ctx == 976_000 and l[0].price == null and l[0].name.len == 0);
    try t.expectEqualSlices(Effort, &.{ .none, .high, .max }, l[0].efforts);
    try t.expect(l[1].ctx == 0 and l[2].ctx == 0); // one that runs here is not that one
}
