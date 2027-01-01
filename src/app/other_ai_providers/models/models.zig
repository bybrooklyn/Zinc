//! Which models a provider has: its own list, in any of the shapes they come in. What the
//! list does not say (prices, sizes, how it can be told to think) is taken from models.dev, a
//! public catalogue: its file is read once a week, whole, and nothing is sent along.
const std = @import("std");
const got = @import("../formats/got.zig");
const Obj = got.Obj;
const model = @import("model.zig");
const Model = model.Model;
const Effort = model.Effort;
const table = @import("table.zig");
const wire = @import("../connection/wire.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const catalogue = "https://models.dev/api.json";
const fresh_ns = 7 * std.time.ns_per_day;

/// The list in an answer from /models; `facts`: models.dev's part for this provider.
pub fn read(a: Allocator, body: []const u8, facts: ?Obj) ![]const Model {
    if (@import("../../../server/api/formats/json_deep.zig").tooDeep(body)) return error.BadList;
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{}) catch return error.BadList;
    const l = switch (v) {
        .array => |x| x.items,
        .object => |o| if (o.get("data") != null) got.list(o, "data") else got.list(o, "models"),
        else => return error.BadList,
    };
    var out: std.ArrayList(Model) = .empty;
    for (l) |x| if (x == .object) if (try one(a, x.object, facts)) |m| try out.append(a, m);
    return out.items;
}

fn one(a: Allocator, o: Obj, facts: ?Obj) !?Model {
    var id = got.str(o, "id");
    if (id.len == 0) id = got.str(o, "slug");
    if (id.len == 0) id = got.str(o, "name");
    if (std.mem.startsWith(u8, id, "models/")) id = id[7..];
    if (id.len == 0) return null;
    const known = if (facts) |f| got.obj(f, id) else null;
    if (!talks(id, o, known)) return null;
    var m: Model = .{ .id = id, .name = got.str(o, "display_name") };
    const api = got.str(o, "recommended_api"); // OpenCode
    if (api.len > 0) m.speaks = if (eql(u8, api, "chat-completions")) .chat else if (eql(u8, api, "messages")) .messages else if (eql(u8, api, "responses")) .responses else return null;
    if (m.name.len == 0 and !eql(u8, got.str(o, "name"), id)) m.name = got.str(o, "name");
    if (std.mem.indexOf(u8, m.name, ": ")) |i| m.name = m.name[i + 2 ..]; // "Maker: Model"
    m.ctx = size(o, &.{ "context_length", "context_window", "max_context_length", "loaded_context_length", "max_model_len", "max_input_tokens" });
    m.out = size(o, &.{ "max_completion_tokens", "max_output_tokens", "max_output_length", "max_tokens" });
    for ([_][]const u8{ "top_provider", "context_window", "metadata", "meta", "limit" }) |k| if (got.obj(o, k)) |x| {
        if (m.ctx == 0) m.ctx = size(x, &.{ "context_length", "n_ctx", "n_ctx_train", "context" });
        if (m.out == 0) m.out = size(x, &.{ "max_completion_tokens", "max_output_tokens", "max_tokens", "output" });
    };
    m.made = day(got.str(o, "created_at"));
    if (m.made == 0) m.made = since(got.int(o, "created") orelse 0);
    const cap = got.obj(o, "capabilities") orelse Obj.empty;
    m.eyes = yes(o, "supports_vision") or yes(cap, "vision") or on(cap, "image_input") or has(o, "input_modalities", "image");
    // a video or hearing is only believed where a list says so: no name proves it
    m.video = yes(o, "supports_video") or yes(cap, "video") or on(cap, "video_input") or has(o, "input_modalities", "video");
    m.audio = yes(o, "supports_audio") or yes(cap, "audio") or on(cap, "audio_input") or has(o, "input_modalities", "audio");
    for ([_][]const u8{ "architecture", "modalities" }) |k| if (got.obj(o, k)) |x| {
        m.eyes = m.eyes or has(x, "input_modalities", "image") or has(x, "input", "image");
        m.video = m.video or has(x, "input_modalities", "video") or has(x, "input", "video");
        m.audio = m.audio or has(x, "input_modalities", "audio") or has(x, "input", "audio");
    };
    if (got.obj(cap, "server_tools")) |t| m.search = on(t, "web_search");
    if (got.obj(cap, "code_execution") != null) m.sorts = on(cap, "code_execution");
    var es: std.ArrayList(Effort) = .empty;
    if (got.obj(o, "reasoning")) |r| {
        for (got.list(r, "supported_efforts")) |e| try effort(a, &es, e);
        m.can_off = r.get("mandatory") != null and !yes(r, "mandatory");
    }
    for (got.list(o, "supported_reasoning_levels")) |e| try effort(a, &es, e); // ChatGPT's own list
    if (got.obj(cap, "effort")) |e| for (std.enums.values(Effort)) |x| if (on(e, @tagName(x))) try es.append(a, x);
    if (got.obj(cap, "thinking")) |t| if (got.obj(t, "types")) |k| {
        m.adaptive = on(k, "adaptive");
        m.budget = on(k, "enabled") and !m.adaptive;
        m.can_off = on(k, "disabled");
    };
    const told = es.items.len > 0 or m.adaptive or m.budget;
    if (got.obj(o, "pricing")) |p| if (p.get("prompt")) |x| if (x == .string) { // dollars for one token, as text
        m.price = .{ .in = per(p, "prompt"), .out = per(p, "completion"), .read = per(p, "input_cache_read"), .write = per(p, "input_cache_write") };
    };
    if (known) |k| try learn(a, &m, k, &es, told);
    m.efforts = es.items;
    // a server of one's own mostly says nothing but the name
    if (known == null and o.get("architecture") == null and !m.eyes) for ([_][]const u8{ "-vl", "vision", "llava", "gemma-3", "gemma3", "gemma-4", "gemma4", "qwen4", "pixtral", "omni" }) |x| {
        m.eyes = m.eyes or std.ascii.findIgnoreCase(id, x) != null;
    };
    return m;
}

/// What the catalogue has of `m`, where nobody said it nearer. `told`: how it can think is known.
fn learn(a: Allocator, m: *Model, k: Obj, es: *std.ArrayList(Effort), told: bool) !void {
    if (m.name.len == 0) m.name = got.str(k, "name");
    m.family = got.str(k, "family");
    if (day(got.str(k, "release_date")) > 0) m.made = day(got.str(k, "release_date")); // (a list can say when it was added there)
    if (got.obj(k, "limit")) |x| {
        if (m.ctx == 0) m.ctx = got.int(x, "context") orelse 0;
        if (m.out == 0) m.out = got.int(x, "output") orelse 0;
    }
    if (got.obj(k, "modalities")) |x| {
        m.eyes = m.eyes or has(x, "input", "image");
        m.video = m.video or has(x, "input", "video");
        m.audio = m.audio or has(x, "input", "audio");
    }
    if (m.price == null) if (got.obj(k, "cost")) |c| {
        m.price = cost(c);
        for (got.list(c, "tiers")) |t| if (t == .object) if (got.obj(t.object, "tier")) |w| {
            if (m.over == null) if (got.int(w, "size")) |n| {
                m.over = .{ .at = n, .price = cost(t.object) };
            };
        };
    };
    if (!told) for (got.list(k, "reasoning_options")) |r| if (r == .object) {
        const t = got.str(r.object, "type");
        if (eql(u8, t, "toggle")) m.can_off = true;
        if (eql(u8, t, "budget_tokens")) m.budget = true;
        if (eql(u8, t, "effort")) {
            m.adaptive = true;
            for (got.list(r.object, "values")) |e| try effort(a, es, e);
        }
    };
    if (m.budget) m.adaptive = false;
}

/// The same for a model of a list that has only names: Ollama's.
pub fn enrich(a: Allocator, m: *Model, known: Obj) !void {
    var es: std.ArrayList(Effort) = .empty;
    try es.appendSlice(a, m.efforts);
    const own = m.*;
    try learn(a, m, known, &es, m.efforts.len > 0 or m.can_off);
    m.efforts = es.items;
    m.name = own.name; // (it is known by the name it has there)
    m.price = own.price; // (an account at Ollama is no price for each token)
    m.over = own.over;
    if (own.efforts.len > 0) m.adaptive = own.adaptive;
}

/// Whether it is one to talk to with tools, and not one for pictures, sound or search.
fn talks(id: []const u8, o: Obj, known: ?Obj) bool {
    if (eql(u8, got.str(o, "visibility"), "hide") or std.mem.endsWith(u8, id, ":batch")) return false; // (batch: answers hours later)
    if (known) |k| if (k.get("tool_call")) |x| return x == .bool and x.bool;
    const p = got.list(o, "supported_parameters");
    if (p.len > 0) return has(o, "supported_parameters", "tools");
    for ([_][]const u8{ "image", "video", "embedding", "embeddings", "audio", "rerank", "moderation", "transcription", "transcribe", "speech" }) |k| if (eql(u8, got.str(o, "type"), k)) return false;
    for ([_][]const u8{ "architecture", "modalities" }) |k| if (got.obj(o, k)) |x| {
        for ([_][]const u8{ "output_modalities", "output" }) |y| if (got.list(x, y).len > 0 and !has(x, y, "text")) return false;
    };
    for ([_][]const u8{ "embed", "whisper", "tts", "dall-e", "moderation", "transcribe", "rerank", "-image", "realtime", "sora", "imagen", "veo-", "lyria", "guard", "bge-" }) |w| if (std.ascii.findIgnoreCase(id, w) != null) return false;
    return true;
}

/// "2026-12-24T..." -> 20261224
fn day(s: []const u8) u32 {
    if (s.len < 10 or s[4] != '-' or s[7] != '-') return 0;
    const f = std.fmt.parseInt;
    return (f(u32, s[0..4], 10) catch return 0) * 10_000 + (f(u32, s[5..7], 10) catch return 0) * 100 + (f(u32, s[8..10], 10) catch return 0);
}

/// Seconds since 1970; what is before 2015 is no date but a server's 0 or 1.
fn since(s: usize) u32 {
    if (s < 1_420_070_400 or s > 1 << 40) return 0;
    const d = (std.time.epoch.EpochSeconds{ .secs = s }).getEpochDay().calculateYearDay();
    const m = d.calculateMonthDay();
    return @as(u32, d.year) * 10_000 + @as(u32, m.month.numeric()) * 100 + m.day_index + 1;
}

/// The numbers in an id say its version: "claude-opus-5-6" is 5, 6. Dates and sizes are none.
fn version(id: []const u8) [3]u32 {
    var v: [3]u32 = @splat(0);
    var n: usize = 0;
    var i: usize = 0;
    while (i < id.len and n < v.len) {
        if (!std.ascii.isDigit(id[i])) {
            i += 1;
            continue;
        }
        const e = for (i..id.len) |j| {
            if (!std.ascii.isDigit(id[j])) break j;
        } else id.len;
        const size_ = e < id.len and (id[e] == 'b' or id[e] == 'k') and (e + 1 == id.len or !std.ascii.isAlphabetic(id[e + 1]));
        if (e - i < 4 and !size_) {
            v[n] = std.fmt.parseInt(u32, id[i..e], 10) catch 0;
            n += 1;
        }
        i = e;
    }
    return v;
}

/// What stays of an id without its numbers: its family, where nobody names one.
fn stem(a: Allocator, m: *const Model) ![]const u8 {
    if (m.family.len > 0) return m.family;
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeAny(u8, m.id, "-_.:@~"); // ("~google/x-latest" goes with google/x)
    while (it.next()) |w| {
        const t = std.mem.trimEnd(u8, w, "0123456789");
        if (std.ascii.isDigit(w[0]) or eql(u8, w, "latest") or eql(u8, w, "preview")) continue;
        try out.print(a, "{s}-", .{t});
    }
    return out.items;
}

/// Whether `x` takes the place of `y`, of the same family.
fn newer(x: *const Model, y: *const Model) bool {
    const o = std.mem.order(u32, &version(x.id), &version(y.id));
    if (o != .eq) return o == .gt;
    if (std.mem.startsWith(u8, x.id, y.id)) return false; // "gpt-6-x-health" beside "gpt-6-x"
    if (std.mem.startsWith(u8, y.id, x.id)) return true;
    return if (x.made != y.made) x.made > y.made else x.id.len < y.id.len;
}

fn before(l: []const Model, i: usize, j: usize) bool {
    const x = &l[i];
    const y = &l[j];
    if (x.rank != y.rank and x.rank > 0 and y.rank > 0) return x.rank < y.rank;
    if (x.made != y.made) return x.made > y.made;
    const px = if (x.price) |p| p.out else 0;
    const py = if (y.price) |p| p.out else 0;
    return if (px != py) px > py else i < j; // the larger one of a day first
}

/// All of `l`'s numbers, the latest first, or the most used where that is known.
pub fn latest(a: Allocator, l: []const Model) ![]const usize {
    const at = try a.alloc(usize, l.len);
    for (at, 0..) |*x, i| x.* = i;
    std.mem.sort(usize, at, l, before);
    return at;
}

/// "anthropic/claude-x" is Anthropic's, "~google/x" Google's; "": the provider makes its own.
pub fn maker(id: []const u8) []const u8 {
    const i = std.mem.indexOfScalar(u8, id, '/') orelse return "";
    return std.mem.trimStart(u8, id[0..i], "~");
}

/// How near a maker is to the user: `uses` (the makers of the models they picked), then those
/// that are a provider themselves, then the rest.
fn near(m: []const u8, uses: []const []const u8) u8 {
    if (m.len == 0) return 0;
    for (uses) |u| if (eql(u8, u, m)) return 0;
    for (table.all) |*e| if (eql(u8, e.id, m)) return 1;
    return 2;
}

/// Which of a provider's models stand in front: the newest of each family, the latest first, at
/// most `most`. One that sells many makers' models has two of each maker at most, the makers
/// that the user knows first, or the most used first where that is known. In `l`'s numbers.
pub fn front(a: Allocator, l: []const Model, most: usize, uses: []const []const u8) ![]const usize {
    var heads: std.StringArrayHashMapUnmanaged(usize) = .empty;
    for (l, 0..) |*m, i| {
        const e = try heads.getOrPut(a, try stem(a, m));
        if (!e.found_existing or newer(m, &l[e.value_ptr.*])) e.value_ptr.* = i;
    }
    const at = try a.dupe(usize, heads.values());
    std.mem.sort(usize, at, l, before);
    const ranked = l.len > 0 and l[0].rank > 0; // what most people use goes before what they are known for
    var out: std.ArrayList(usize) = .empty;
    for (0..3) |n| for (at) |i| {
        const m = maker(l[i].id);
        if (out.items.len == most) break;
        if (if (ranked) n != 0 else near(m, uses) != n) continue;
        var same: usize = 0;
        for (out.items) |o| same += @intFromBool(m.len > 0 and eql(u8, maker(l[o].id), m));
        if (same < 2) try out.append(a, i);
    };
    return out.items;
}

test "front: each family's newest, by what the provider says and by the numbers" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const l = [_]Model{
        .{ .id = "claude-opus-4-8", .family = "claude-opus", .made = 20260528 },
        .{ .id = "claude-opus-5-6", .family = "claude-opus", .made = 20261221 },
        .{ .id = "claude-haiku-4-5-20251001", .family = "claude-haiku", .made = 20251015 },
        .{ .id = "claude-haiku-5-5", .family = "claude-haiku", .made = 20261007 },
        .{ .id = "claude-opus-5-5", .family = "claude-opus", .made = 20260922 },
        .{ .id = "gpt-6-x-health", .family = "gpt-x", .made = 20261211 },
        .{ .id = "gpt-6-x", .family = "gpt-x", .made = 20260904 },
    };
    try std.testing.expectEqualSlices(usize, &.{ 1, 3, 6 }, try front(a, &l, 8, &.{}));
    // nobody says a family or a date: the ids do
    const m = [_]Model{ .{ .id = "qwen3-32b" }, .{ .id = "qwen4-35b" }, .{ .id = "llama3.3:latest" }, .{ .id = "o3" }, .{ .id = "o4" }, .{ .id = "o4-mini" }, .{ .id = "~llama3.3-latest" } };
    try std.testing.expectEqualSlices(usize, &.{ 1, 2, 4, 5 }, try front(a, &m, 8, &.{}));
    // of many makers: hers first, then those people know, two of each
    const o = [_]Model{ .{ .id = "tencent/hy4.1", .made = 20261224 }, .{ .id = "openai/gpt-6.3", .made = 20261211 }, .{ .id = "anthropic/claude-opus-5.6", .made = 20261221 }, .{ .id = "anthropic/claude-sonnet-5.6", .made = 20261220 }, .{ .id = "anthropic/claude-haiku-5.5", .made = 20261007 }, .{ .id = "~google/gemini-latest", .made = 20261218 } };
    try std.testing.expectEqualSlices(usize, &.{ 2, 3, 5, 1 }, try front(a, &o, 4, &.{"anthropic"}));
    // where the provider says what is used most, that goes first, and still two of each maker at most
    const u = try inOrder(a, &.{ .{ .id = "deepseek/v4.1-flash", .made = 20261017 }, .{ .id = "deepseek/r5", .made = 20260901 }, .{ .id = "deepseek/chat", .made = 20260801 }, .{ .id = "openai/gpt-6-luna", .made = 20260904 }, .{ .id = "tencent/hy4.1", .made = 20261224 } });
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 3, 4 }, try front(a, u, 6, &.{"openai"}));
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 2, 3, 4 }, try latest(a, u));
    try std.testing.expect(near("google", &.{}) == 1 and near("google", &.{"google"}) == 0 and near("tencent", &.{}) == 2);
    try std.testing.expect(day("2026-12-24T00:00:00Z") == 20261224 and day("soon") == 0 and since(1798084902) == 20261224 and since(1) == 0);
}

fn cost(o: Obj) model.Price {
    return .{ .in = got.num(o, "input") orelse 0, .out = got.num(o, "output") orelse 0, .read = got.num(o, "cache_read") orelse 0, .write = got.num(o, "cache_write") orelse 0 };
}

fn per(o: Obj, k: []const u8) f64 {
    return @max(0, got.num(o, k) orelse 0) * 1e6;
}

fn size(o: Obj, keys: []const []const u8) usize {
    for (keys) |k| if (got.int(o, k)) |n| if (n > 0) return n;
    return 0;
}

fn yes(o: Obj, k: []const u8) bool {
    const v = o.get(k) orelse return false;
    return v == .bool and v.bool;
}

/// {"k":{"supported":true}}
fn on(o: Obj, k: []const u8) bool {
    return if (got.obj(o, k)) |x| yes(x, "supported") else false;
}

fn has(o: Obj, k: []const u8, word: []const u8) bool {
    for (got.list(o, k)) |x| if (x == .string and eql(u8, x.string, word)) return true;
    return false;
}

fn effort(a: Allocator, out: *std.ArrayList(Effort), v: std.json.Value) !void {
    const s = switch (v) {
        .string => |s| s,
        .object => |o| got.str(o, "effort"),
        else => return,
    };
    if (std.meta.stringToEnum(Effort, s)) |e| try out.append(a, e);
}

/// The list came with the most used first.
fn inOrder(a: Allocator, l: []const Model) ![]const Model {
    const out = try a.dupe(Model, l);
    for (out, 1..) |*m, i| m.rank = @intCast(i);
    return out;
}

/// Ask the provider. error.Refused: it does not take the key.
pub fn ask(a: Allocator, w: *wire.Wire, e: *const table.Entry, key: []const u8, facts: ?Obj, stop: ?wire.Stop) ![]const Model {
    return askWithin(a, w, e, key, facts, stop, 20_000);
}

pub fn askWithin(a: Allocator, w: *wire.Wire, e: *const table.Entry, key: []const u8, facts: ?Obj, stop: ?wire.Stop, wait_ms: i64) ![]const Model {
    const ranked = e.sign_in == .openrouter; // it has hundreds, and says which are used most
    const more = if (e.format == .messages) "?limit=1000" else if (ranked) "?sort=top-weekly" else ""; // (pages of 20 else)
    const r = try w.fetch(a, .{ .method = .GET, .url = try std.mem.concat(a, u8, &.{ e.url, "/models", more }), .headers = try @import("../connection/conn.zig").headers(a, e, key), .quiet_ms = wait_ms, .connect_ms = @min(10_000, wait_ms), .zip = true, .stop = stop });
    return switch (r.status) {
        200 => if (ranked) inOrder(a, try read(a, r.body, facts)) else read(a, r.body, facts),
        401, 403 => error.Refused,
        404, 405 => error.NoList,
        else => error.BadList,
    };
}

/// Whether the provider takes the key; it is asked where that can be seen (table.Entry.check).
pub fn check(a: Allocator, w: *wire.Wire, e: *const table.Entry, key: []const u8, stop: ?wire.Stop) !void {
    if (eql(u8, e.check, "/models")) return; // `ask` finds out
    const r = try w.fetch(a, .{ .method = .GET, .url = if (std.mem.startsWith(u8, e.check, "https://")) e.check else try std.mem.concat(a, u8, &.{ e.url, e.check }), .headers = try @import("../connection/conn.zig").headers(a, e, key), .quiet_ms = 20_000, .connect_ms = 10_000, .stop = stop });
    if (r.status == 401 or r.status == 403) return error.Refused;
}

/// models.dev's part for `dev`: from `dir` when it is of this week, else read anew (and an
/// old one is better than none). Null: neither, and the list stands alone.
pub fn about(a: Allocator, io: std.Io, w: *wire.Wire, dir: []const u8, dev: []const u8, from: []const u8, stop: ?wire.Stop) ?Obj {
    const file = std.fmt.allocPrint(a, "{s}/{s}.json", .{ dir, dev }) catch return null;
    const old = std.Io.Dir.cwd().readFileAlloc(io, file, a, .limited(16 << 20)) catch "";
    if (old.len > 0) if (std.Io.Dir.cwd().statFile(io, file, .{})) |st| {
        if (std.Io.Clock.real.now(io).nanoseconds - st.mtime.nanoseconds < fresh_ns) return got.parse(a, old);
    } else |_| {};
    var ar: std.heap.ArenaAllocator = .init(w.http.allocator); // (seven megabytes, gone at once)
    defer ar.deinit();
    const r = w.fetch(ar.allocator(), .{ .method = .GET, .url = from, .quiet_ms = 10_000, .connect_ms = 5_000, .zip = true, .stop = stop }) catch return got.parse(a, old);
    const mine = if (r.status == 200) part(ar.allocator(), r.body, dev) catch null else null;
    const s = mine orelse return got.parse(a, old);
    std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = s }) catch {};
    return got.parse(a, s);
}

/// The text of {"dev":{"models":{...}}} that belongs to `dev`, without reading the rest into memory.
fn part(a: Allocator, all: []const u8, dev: []const u8) !?[]const u8 {
    var s: std.json.Scanner = .initCompleteInput(a, all);
    defer s.deinit();
    if (try s.next() != .object_begin) return error.BadList;
    var inside = false;
    while (true) {
        const k = switch (try s.nextAlloc(a, .alloc_if_needed)) {
            .string, .allocated_string => |k| k,
            else => return null,
        };
        if (eql(u8, k, if (inside) "models" else dev)) {
            if (try s.peekNextTokenType() != .object_begin) return null;
            if (!inside) {
                _ = try s.next();
                inside = true;
                continue;
            }
            const from = s.cursor;
            try s.skipValue();
            return std.mem.trimStart(u8, all[from..s.cursor], " \t\r\n:");
        }
        try s.skipValue();
    }
}

test "a provider's list in the shapes they come in" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    // OpenRouter
    const o = try read(a,
        \\{"data":[{"id":"anthropic/c","name":"Anthropic: C 5","context_length":1000000,"architecture":{"input_modalities":["text","image"]},"pricing":{"prompt":"0.000004","completion":"0.00002","input_cache_read":"0.0000002"},"top_provider":{"max_completion_tokens":128000},"supported_parameters":["tools"],"reasoning":{"supported_efforts":["high","low"],"mandatory":false}},
        \\{"id":"x/notools","supported_parameters":["max_tokens"]}]}
    , null);
    try std.testing.expect(o.len == 1 and o[0].ctx == 1_000_000 and o[0].out == 128_000 and o[0].eyes and o[0].can_off and o[0].efforts.len == 2);
    try std.testing.expectEqualStrings("C 5", o[0].label());
    try std.testing.expectApproxEqAbs(@as(f64, 4), o[0].price.?.in, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.2), o[0].price.?.read, 1e-9);
    // OpenAI says no more than the names: the catalogue knows the rest
    const dev = (try part(a,
        \\{"aa":{"models":{"gpt-9":{"name":"wrong"}}},"openai":{"id":"openai","models":{"gpt-9":{"id":"gpt-9","name":"GPT-9","tool_call":true,"reasoning_options":[{"type":"effort","values":["none","low"]}],"modalities":{"input":["text","image","audio"]},"limit":{"context":400000,"output":128000},"cost":{"input":2,"output":8,"cache_read":0.2,"tiers":[{"input":4,"output":16,"tier":{"type":"context","size":272000}}]}},"gpt-image":{"tool_call":false}}},"zz":{}}
    , "openai")).?;
    const f = got.parse(a, dev).?;
    const g = try read(a, "{\"object\":\"list\",\"data\":[{\"id\":\"gpt-9\"},{\"id\":\"gpt-image\"},{\"id\":\"whisper-1\"},{\"id\":\"gpt-new\"}]}", f);
    try std.testing.expect(g.len == 2 and g[0].ctx == 400_000 and g[0].eyes and g[0].efforts.len == 2 and g[0].over.?.at == 272_000 and g[0].price.?.out == 8);
    try std.testing.expect(o[0].video == false and o[0].audio == false); // (its list says image, no more)
    try std.testing.expect(g[0].audio and !g[0].video); // the catalogue's word, for audio
    try std.testing.expectEqualStrings("gpt-new", g[1].label());
    // Anthropic
    const c = try read(a,
        \\{"data":[{"type":"model","id":"claude-x","display_name":"Claude X","max_input_tokens":1000000,"max_tokens":128000,"capabilities":{"image_input":{"supported":true},"effort":{"supported":true,"low":{"supported":true},"max":{"supported":true},"xhigh":null},"thinking":{"supported":true,"types":{"adaptive":{"supported":true},"enabled":{"supported":true},"disabled":{"supported":false}}}}}],"has_more":false}
    , null);
    try std.testing.expect(c[0].adaptive and !c[0].budget and !c[0].can_off and c[0].eyes and c[0].efforts.len == 2 and c[0].out == 128_000 and c[0].ctx == 1_000_000);
    // ChatGPT's own list, vLLM, a bare list, Google
    const p = try read(a, "{\"models\":[{\"slug\":\"gpt-9-sol\",\"display_name\":\"GPT-9 Sol\",\"visibility\":\"list\",\"context_window\":272000,\"supported_reasoning_levels\":[{\"effort\":\"low\"},{\"effort\":\"high\"}],\"input_modalities\":[\"text\",\"image\"]},{\"slug\":\"old\",\"visibility\":\"hide\"}]}", null);
    try std.testing.expect(p.len == 1 and p[0].ctx == 272_000 and p[0].efforts.len == 2 and p[0].eyes);
    try std.testing.expectEqual(@as(usize, 32768), (try read(a, "{\"data\":[{\"id\":\"q\",\"max_model_len\":32768}]}", null))[0].ctx);
    try std.testing.expectEqual(@as(usize, 8192), (try read(a, "[{\"id\":\"q\",\"type\":\"chat\",\"context_length\":8192},{\"id\":\"i\",\"type\":\"image\"}]", null))[0].ctx);
    try std.testing.expect((try read(a, "{\"data\":[{\"id\":\"qwen3-VL:8b\"}]}", null))[0].eyes);
    const vl = (try read(a, "{\"data\":[{\"id\":\"qwen3-VL:8b\"}]}", null))[0];
    try std.testing.expect(!vl.video and !vl.audio); // a name is no word of a list: no video, no hearing believed
    const va = try read(a, "{\"data\":[{\"id\":\"x/va\",\"architecture\":{\"input_modalities\":[\"text\",\"image\",\"video\",\"audio\"]},\"supported_parameters\":[\"tools\"]},{\"id\":\"x/a\",\"capabilities\":{\"audio_input\":{\"supported\":true}},\"supported_parameters\":[\"tools\"]}]}", null);
    try std.testing.expect(va.len == 2 and va[0].video and va[0].audio and va[1].audio and !va[1].video);
    try std.testing.expectEqualStrings("gemini-4", (try read(a, "{\"data\":[{\"id\":\"models/gemini-4\"}]}", null))[0].id);
    try std.testing.expectError(error.BadList, read(a, "<html>", null));
}

test "the catalogue is read once, kept, and does without a network" {
    const io = std.testing.io;
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "cache" });
    var f: @import("../connection/fake.zig").Fake = .{ .a = a, .answers = &.{.{ .path = "/api.json", .kind = "application/json", .body = "{\"p\":{\"models\":{\"m\":{\"name\":\"M\"}}}}" }} };
    try f.start();
    var w: wire.Wire = .init(std.testing.allocator, io);
    defer w.deinit();
    for (0..2) |_| try std.testing.expectEqualStrings("M", got.str(got.obj(about(a, io, &w, dir, "p", f.url("/api.json"), null).?, "m").?, "name"));
    try std.testing.expectEqual(@as(usize, 1), f.seen.items.len);
    try std.testing.expect(about(a, io, &w, dir, "q", f.url("/api.json"), null) == null);
    f.stop();
}
