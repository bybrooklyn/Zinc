//! Tools zn runs itself (docs/29): the interface, a call's result, the registry.
const std = @import("std");
const files = @import("files/files.zig");
const web = @import("web/web.zig");
const Domains = @import("web/domains.zig").Domains;

const cites = @import("web/cites.zig");
pub const Source = cites.Source;
pub const Cites = cites.Cites;
/// Normalized search query (cites.normQuery): near-duplicates fold together.
pub const normQuery = cites.normQuery;
pub const FileOut = struct { name: []const u8, url: []const u8 };
/// One picture `show` put in front of the person: served by Zinc (url), what it is (name,
/// caption, label), where it came from (source: a workspace path or the page's address),
/// and, for draw, the chart block or mermaid source instead of a picture.
pub const Shown = struct {
    url: ?[]const u8 = null,
    name: []const u8 = "",
    caption: []const u8 = "",
    label: []const u8 = "",
    source: []const u8 = "",
    mime: []const u8 = "",
    chart: ?[]const u8 = null,
    mermaid: ?[]const u8 = null,
    title: []const u8 = "",
};
/// What write_file and edit_file did to a file: lines added, taken out, and now in it.
pub const FileChange = struct { path: []const u8, added: usize, removed: usize, lines: usize };

/// What a call returns, allocated from the call's arena.
pub const Result = struct {
    text: []const u8, // for the model
    ok: bool = true,
    summary: []const u8 = "", // one line for the UI
    sources: []const Source = &.{},
    /// fetch_url: the page's links, for hosts.zig.
    links: []const []const u8 = &.{},
    files: []const FileOut = &.{},
    /// write_file, edit_file: the change, and its unified diff.
    file: ?FileChange = null,
    diff: []const u8 = "",
    /// tool_end's preview, if not the text's head.
    preview: []const u8 = "",
    /// web_search: what it cost, at whom, and what the user has to put right (engines.Found).
    dollars: f64 = 0,
    by: []const u8 = "",
    trouble: []const u8 = "",
    /// web_search's query, recorded in the turn's table when the result is merged.
    search: []const u8 = "",
    /// A picture that was read: the model gets it with the text, the user sees it.
    picture: ?@import("files/picture.zig").Picture = null,
    /// Pictures `show` put in front of the person (gallery, compare, choose, draw): the
    /// page and the terminal read these, the model reads `text`.
    shown: []const Shown = &.{},
    /// fetch_url: the page's image addresses, for hosts.zig (show's web pictures).
    images: []const []const u8 = &.{},
    /// Pictures for the terminal to draw (kitty), beside the list in `text`.
    pics: []const @import("files/picture.zig").Picture = &.{},
};

/// What every call can reach.
pub const Env = struct {
    io: ?std.Io = null,
    store: ?*files.Store = null,
    /// Warm run_code shells (warm.zig), owned by serve; null: one-shot runs.
    /// Harness turns only: loop.Outcome.harness_warm tells handlers so (the pool
    /// never serves API turns, whatever this points at).
    warm: ?*@import("shell/warm.zig").Pool = null,
    web: web.Options = .{},
    /// web_search's backends (<data>/search.json; DuckDuckGo when unset).
    search: @import("web/engines.zig").Config = .{},
    /// Search-while-thinking off switch (prefetch.zig): no speculative search.
    search_off: bool = false,
    /// The turn's speculative search, when wired by serve (prefetch.zig).
    /// Null (default): inert — no thread, nothing fires.
    prefetch: ?*@import("web/prefetch.zig").Prefetch = null,
    /// A tool result's cap, in bytes (about 4 per token).
    max_result: usize = 32 * 1024,
    /// Site icons cached from fetched pages (docs/29); null: sources get no icon.
    favicons: ?*@import("web/favicons.zig").Cache = null,
    /// Optional CPU embedding encoder for hybrid RAG inside search_files.
    embed_lazy: ?*@import("document_search/embed.zig").Lazy = null,
    embed_model: ?*const @import("document_search/embed.zig").Model = null,
};

pub const Ctx = struct {
    arena: std.mem.Allocator,
    env: *const Env,
    conversation: []const u8,
    /// Number this call's sources from here ([n] in the text, n in Result.sources).
    first_source: usize = 1,
    /// The pages web_search may show and fetch_url may read (a server-tool entry's lists).
    domains: ?*const Domains = null,
    /// The turn's sources and searches so far, read only: calls may run at once, and the
    /// loop merges each result into it after (Cites.merge, in call order).
    turn: ?*const Cites = null,
    /// The turn's speculative search results, for web_search (prefetch.zig).
    prefetch: ?*@import("web/prefetch.zig").Prefetch = null,
    local: Cites = .{},
    /// The registry this call runs in (loop sets it): a handler that loads
    /// deferred tools (tool_search) marks them loaded here, per turn.
    reg: ?*const Registry = null,
    /// Progress lines while a call runs; null when parallel off (/v1). Set only
    /// together with progress_ctx; thread-safe via loop's SinkGuard.
    progress: ?*const fn (ctx: *anyopaque, line: []const u8) void = null,
    progress_ctx: ?*anyopaque = null,
    /// This call runs beside others: what it would write to the workspace it leaves in `spill`.
    in_order: bool = false,
    spill: ?struct { name: []const u8, data: []const u8 } = null,
    /// Harness turn: warm shells may serve run_code. False (API): one-shot only.
    harness_warm: bool = false,
    /// Partial output, in model-text order, as it arrives (streamed prefill):
    /// the loop prefills its stable token prefix while the tool runs. Null: no sink.
    emit: ?Emit = null,
    /// The run_code half of this call came from a warm shell (its output did
    /// not stream): the loop must not begin a stream for it.
    warm: bool = false,
    /// This call's id as the page sees it ("": none, as in tests calling a tool bare).
    call_id: []const u8 = "",
    /// `show` choose on the web chat: put `event` (a show_ask JSON) to the person and
    /// wait; the answer is their choice's label (or number, or their words), null when
    /// nobody answered. Set by the loop only where a client can be asked (can_ask).
    ask: ?Ask = null,

    pub const Emit = struct {
        ctx: *anyopaque,
        f: *const fn (ctx: *anyopaque, bytes: []const u8) void,
        pub fn put(e: Emit, bytes: []const u8) void {
            e.f(e.ctx, bytes);
        }
    };

    pub const Ask = struct {
        ctx: *anyopaque,
        f: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, id: []const u8, event: []const u8) anyerror!?[]const u8,
    };

    pub fn send(c: *Ctx, bytes: []const u8) void {
        if (c.emit) |e| e.put(bytes);
    }

    /// This call's own numbering, from first_source (one number per page within the call).
    pub fn table(c: *Ctx) *Cites {
        if (c.local.list.items.len == 0) c.local.base = c.first_source;
        return &c.local;
    }
};

pub const stub_schema = "{\"type\":\"object\",\"additionalProperties\":true}";

pub const Tool = struct {
    name: []const u8,
    description: []const u8,
    schema: []const u8, // the arguments' JSON schema
    /// tool_start's summary: `verb “args[subject]”`.
    verb: []const u8 = "Running",
    subject: []const u8 = "",
    /// Its output is untrusted (web pages, files, MCP results): see Loop's injection policy.
    untrusted: bool = false,
    /// Never asks for approval, in any mode (web_search, fetch_url). Still logged and untrusted.
    free: bool = false,
    /// Deferred (lazy) MCP tool: only a stub (name + one line) is in the
    /// prompt head until `tool_search` loads it; then its full schema joins
    /// as an append (prompts re-render this tail, never the head).
    deferred: bool = false,
    /// A loaded deferred tool (its full schema is in the tail).
    loaded: bool = false,
    /// The same tool's full schema, used once `loaded` (else `schema`, the stub).
    full_schema: []const u8 = "",
    /// Runs one at a time even in a parallel round: shared workspace or server state
    /// (run_code, MCP calls). See loop.runRound.
    serial: bool = false,
    /// Offered to Zinc's own chats only (agent.zig): no API client sees it unless it names it.
    chat: bool = false,
    /// Deferred, and named only in tool_search's description: too many to list.
    unlisted: bool = false,
    ctx: ?*anyopaque = null,
    call: *const fn (t: *const Tool, c: *Ctx, args: std.json.ObjectMap) anyerror!Result,
};

pub const Registry = struct {
    gpa: std.mem.Allocator,
    list: std.ArrayList(Tool) = .empty,

    pub fn deinit(r: *Registry) void {
        r.list.deinit(r.gpa);
    }

    pub fn add(r: *Registry, t: Tool) !void {
        try r.list.append(r.gpa, t);
    }

    pub fn find(r: *const Registry, name: []const u8) ?*const Tool {
        for (r.list.items) |*t| if (std.mem.eql(u8, t.name, name)) return t;
        return null;
    }

    /// The tools in the OpenAI shape, parsed into `arena` (for the prompt and the grammar).
    /// Deferred tools render as stubs (name + one line, open schema) until loaded:
    /// the head's bytes never change when one loads — `tail()` appends its real
    /// schema after everything already sent.
    pub fn values(r: *const Registry, arena: std.mem.Allocator) ![]std.json.Value {
        const out = try arena.alloc(std.json.Value, r.list.items.len);
        for (r.list.items, out) |t, *v| v.* = try value(arena, t);
        return out;
    }
    fn value(arena: std.mem.Allocator, t: Tool) !std.json.Value {
        var f: std.json.ObjectMap = .empty;
        try f.put(arena, "name", .{ .string = t.name });
        try f.put(arena, "description", .{ .string = t.description });
        const schema = if (t.deferred) stub_schema else t.schema;
        try f.put(arena, "parameters", try std.json.parseFromSliceLeaky(std.json.Value, arena, schema, .{}));
        var o: std.json.ObjectMap = .empty;
        try o.put(arena, "type", .{ .string = "function" });
        try o.put(arena, "function", .{ .object = f });
        return .{ .object = o };
    }
    /// The append-only tail: full values of deferred tools just loaded. Bytes
    /// already rendered for the head never change; the new entries simply
    /// extend the list (each uses its real name and full schema).
    pub fn tail(r: *const Registry, arena: std.mem.Allocator) ![]std.json.Value {
        var out: std.ArrayList(std.json.Value) = .empty;
        for (r.list.items) |t| if (t.deferred and t.loaded) try out.append(arena, try valueFull(arena, t));
        return out.items;
    }
    fn valueFull(arena: std.mem.Allocator, t: Tool) !std.json.Value {
        var f: std.json.ObjectMap = .empty;
        try f.put(arena, "name", .{ .string = t.name });
        try f.put(arena, "description", .{ .string = t.description });
        const schema = if (t.full_schema.len > 0) t.full_schema else t.schema;
        try f.put(arena, "parameters", try std.json.parseFromSliceLeaky(std.json.Value, arena, schema, .{}));
        var o: std.json.ObjectMap = .empty;
        try o.put(arena, "type", .{ .string = "function" });
        try o.put(arena, "function", .{ .object = f });
        return .{ .object = o };
    }
    /// Mark one of this registry's tools loaded (a fresh list, so a turn's
    /// registry never changes another turn's); returns the new tail.
    pub fn markLoadedInto(r: *Registry, a: std.mem.Allocator, name: []const u8) ![]std.json.Value {
        for (r.list.items) |*t| if (t.deferred and std.mem.eql(u8, t.name, name)) {
            t.loaded = true;
        };
        return r.tail(a);
    }
};

/// `r` with its own source numbers made the turn's (Cites.merge): after each call, in call order.
pub fn intoTurn(turn: *Cites, a: std.mem.Allocator, r: Result) !Result {
    var o = r;
    const m = try turn.merge(a, r.text, r.preview, r.sources, r.search);
    o.text = m.text;
    o.preview = m.preview;
    o.sources = m.sources;
    return o;
}

/// `s` cut to `max` bytes on a UTF-8 boundary, with a note when cut.
pub fn clip(arena: std.mem.Allocator, s: []const u8, max: usize) ![]const u8 {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1;
    return std.fmt.allocPrint(arena, "{s}\n[... cut: {d} of {d} bytes shown]", .{ s[0..n], n, s.len });
}

/// How many bytes of `s` stay under the clip cap, before the cut note exists
/// (streamed prefill: bytes past the cap never reach the model).
pub fn capBytes(s: []const u8, max: usize) usize {
    var n = @min(s.len, max);
    while (n > 0 and n < s.len and (s[n] & 0xC0) == 0x80) n -= 1;
    return n;
}

/// `emit` capped at `cap` bytes on a UTF-8 boundary (as capBytes), so streamed
/// stdout stays a prefix of the clipped result; null when `cap` is 0. Once the
/// cap binds (a sequence straddling it included) nothing more is emitted: a
/// later chunk would leave a hole. Lives in `arena` (the call's).
pub fn capEmit(arena: std.mem.Allocator, emit: ?Ctx.Emit, cap: usize) ?Ctx.Emit {
    const e = emit orelse return null;
    if (cap == 0) return null;
    const C = struct {
        inner: Ctx.Emit,
        cap: usize,
        fed: usize = 0,
        fn put(ctx: *anyopaque, bytes: []const u8) void {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            if (c.fed >= c.cap) return;
            const room = c.cap - c.fed;
            const n = capBytes(bytes, room);
            if (n > 0) c.inner.put(bytes[0..n]);
            c.fed = if (bytes.len >= room) c.cap else c.fed + n;
        }
    };
    const c = arena.create(C) catch return null;
    c.* = .{ .inner = e, .cap = cap };
    return .{ .ctx = c, .f = C.put };
}

pub fn str(args: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = args.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

/// A yes or no. A model may well write it as text: Qwen4 sends "True" for `outside` every time.
pub fn yes(args: std.json.ObjectMap, key: []const u8) bool {
    return switch (args.get(key) orelse return false) {
        .bool => |b| b,
        .integer => |i| i == 1,
        .string => |s| for ([_][]const u8{ "true", "yes", "1" }) |y| {
            if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, s, " \t\r\n"), y)) break true;
        } else false,
        else => false,
    };
}

test "yes and no, as text too" {
    const p = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"a\":true,\"b\":\"True\",\"c\":\" yes\\n\",\"d\":1,\"n\":false,\"o\":\"False\",\"p\":\"\",\"q\":null,\"r\":\"no\",\"s\":0,\"t\":[true]}", .{});
    defer p.deinit();
    for ("abcdnopqrstu", 0..) |k, i| try std.testing.expectEqual(i < 4, yes(p.value.object, &.{k}));
}

pub fn int(args: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = args.get(key) orelse return null;
    return switch (v) {
        .integer => |i| i,
        .string => |s| std.fmt.parseInt(i64, std.mem.trim(u8, s, " "), 10) catch null,
        else => null,
    };
}

test "capEmit: a sequence straddling the cap ends emission, no hole after it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Sink = struct {
        fn f(ctx: *anyopaque, bytes: []const u8) void {
            const b: *std.ArrayList(u8) = @ptrCast(@alignCast(ctx));
            b.appendSlice(std.testing.allocator, bytes) catch {};
        }
    };
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(std.testing.allocator);
    const e = capEmit(arena.allocator(), .{ .ctx = &got, .f = Sink.f }, 4).?;
    e.put("abc");
    e.put("\xc3\xa9x"); // room 1 lands inside the 2-byte sequence: cut before it
    e.put("yz"); // past the cut: emitting it would skip the sequence
    try std.testing.expectEqualStrings("abc", got.items);
    try std.testing.expect(capEmit(arena.allocator(), .{ .ctx = &got, .f = Sink.f }, 0) == null);
}

test "registry values carry the schema" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var r: Registry = .{ .gpa = std.testing.allocator };
    defer r.deinit();
    const S = struct {
        fn call(_: *const Tool, _: *Ctx, _: std.json.ObjectMap) anyerror!Result {
            return .{ .text = "x" };
        }
    };
    try r.add(.{ .name = "a", .description = "d", .schema = "{\"type\":\"object\"}", .call = S.call });
    const v = try r.values(arena.allocator());
    try std.testing.expectEqualStrings("a", v[0].object.get("function").?.object.get("name").?.string);
    try std.testing.expect(r.find("a") != null and r.find("b") == null);
    try std.testing.expectEqualStrings("ab\n[... cut: 2 of 3 bytes shown]", try clip(arena.allocator(), "abc", 2));
}
