//! `zn chat` as a client of a running `zn serve`: each turn is one streamed OpenAI chat
//! request with the whole conversation, so the server's slots and prefix cache apply.
const std = @import("std");
const steps = @import("tools.zig");
const libc = @import("../../sys/pc.zig").c;
const sys_pc = @import("../../sys/pc.zig");
const hc = @import("../hclient.zig");
const sampler = @import("../../tok/sampler.zig");
const turn = @import("turn.zig");
const convo_zig = @import("convo.zig");
const Convo = convo_zig.Convo;
const Call = convo_zig.Call;
const wire = @import("wire.zig");
const js = @import("../../sys/json_fast.zig");
const coder = @import("coder.zig");
const think_level = @import("../../tok/think_level.zig");
const Who = @import("who.zig").Who;
const conn = @import("../providers/conn.zig");
const fault = @import("../providers/fault.zig");
const pulse = @import("pulse.zig");
const other_pc = @import("other_pc.zig");

pub const Remote = struct {
    gpa: std.mem.Allocator,
    port: u16,
    key: ?[]const u8 = null,
    params: sampler.SampleParams = .{},
    /// the answer budget (/max); 0: 128K (131072)
    max_tokens: usize = 0,
    whole: bool = true, // it is the user's: with a provider it holds for the thinking too, which costs as much
    seed: ?u64 = null,
    n_ctx: usize = 0,
    card_ctx: usize = 0, // tokens the server keeps at full speed (0: it does not say)
    vision: bool = false,
    model_path: []const u8 = "",
    slots: usize = 0,
    background: bool = false, // the server can hold a request while others are answered
    last: turn.Stats = .{},
    /// Opt in to Zinc's tools (zinc_tools); off for a turn the server's context proved too small for.
    tools: bool = true,
    /// The terminal has a project: its tools, as JSON, go along (coder.zig). Empty: none.
    project: []const u8 = "",
    /// And which of the server's own it may add (only.zig).
    adds: []const u8 = coder.keep,
    /// Whose hooks the server asks about, around the tools that it runs itself.
    around: ?*coder.Coder = null,
    /// Web or MCP text came into this chat.
    web: bool = false,
    /// That, or a private file: from then on pages of hosts nobody named are asked about
    /// (tools/hosts.zig; web_here.zig, `foreign`).
    foreign: bool = false,
    calm: bool = false, // auto mode: a page is asked about only when its address looks like it carries a login
    /// Whose words are the user's, where the messages do not show it: `convo` is the chat that a
    /// subagent works for. The server opens what the user named without a question.
    own: ?struct { pasted: *const @import("convo.zig").Pasted, convo: ?*const Convo = null } = null,
    /// The system text carries AGENTS.md/CLAUDE.md (chat.zig loadInstructions): the
    /// server starts each turn tainted (zinc_project_instructions, the injection gate).
    project_instructions: bool = false,
    /// the server's message for the last failed reply
    err_buf: [700]u8 = undefined,
    err_msg: []const u8 = "",
    lost: bool = false, // it was no answer: the server did not get the request, or went away over it
    full: bool = false, // the server refused it: the conversation is longer than its context
    refused: bool = false, // `lost`: nobody took the request
    begun: bool = false, // words of the reply were shown
    bad: bool = false, // what was sent is refused for what is in it: the same again would be, too
    busy_s: ?u64 = null, // it was too busy for it, and asks to be asked again after so long
    ran: bool = false, // the server ran a tool of its own for it: that is not done twice
    /// The conversation a reply belongs to: what the server's own tools read for it goes in there
    /// step by step, as ordinary calls and results ("zinc_rounds"). Null: that is not wanted.
    keep: ?*Convo = null,
    sources: usize = 0, // the highest number a page has in this chat
    pages: ?*@import("pages.zig").Pages = null, // which pages those are (a subagent's)
    paid: f64 = 0, // dollars, by what this one asked for
    /// How long a server that was there a moment ago is waited for (a restart loads the model).
    patience_ms: usize = 0,
    /// and what went wrong at a provider (its `kind` is null: nothing did)
    wrong: conn.Said = .{},
    /// Stable per-process conversation id sent as zinc_conversation: without
    /// it every harness turn names a fresh workspace/shell and "always"
    /// approvals last one turn. Set lazily by ensureConvId (body() calls it).
    conv_id_buf: [32]u8 = undefined,
    conv_id: []const u8 = "",
    /// Resumed stored conversation id: sent as zinc_conversation instead of the nonce.
    resumed_conv_id: ?[]const u8 = null,
    /// the "context too small for the tool prompt" note was shown (once per process)
    ctx_warned: bool = false,

    /// conv_id's own copy of a resumed id: the Chat frees its conv_id on /clear or /history.
    resumed_buf: [80]u8 = undefined,

    /// Another model answers now, and has not read this chat yet: until it has, nothing in it is cut short.
    moved: bool = false,

    /// The stored chat whose words the requests hold, for the server's mark on what it keeps of them (its own
    /// copy: subagents and /btw go on with it when the chat frees its id). conv_id may be another name.
    kept_buf: [64]u8 = undefined,
    kept_n: usize = 0,

    /// Somebody sits at this chat, and has been away for a while before: a provider is to keep it for
    /// an hour (Convo.hours). Subagents and -p have no pauses.
    hour: bool = false,

    /// this reply may call no tool (shorten.zig)
    no_calls: bool = false,
    /// nobody goes on with this conversation once it is answered: the server need not keep it
    once: bool = false,

    /// Who answers when it is not this server but a provider's model; `as`: this one, for a
    /// subagent, whatever the chat uses. `bare`: conn.Opts.
    who: ?*Who = null,
    as: ?*const conn.Conn = null,
    bare: usize = 0,

    /// The request that `early` sent, until its answer is in.
    ahead: ?*Ahead = null,
    /// The request that `typed` sent: the message as far as it is written.
    writing: ?*Ahead = null,
    /// The server takes one (/props "zinc_typed").
    takes_typed: bool = false,

    // how far the last one of them is, for who draws (it may be gone by then)
    var ahead_at: std.atomic.Value(usize) = .init(0);
    var ahead_of: std.atomic.Value(usize) = .init(0);
    var ahead_on: std.atomic.Value(bool) = .init(false);

    /// A request of its own thread: it connects, sends and reads there. The chat's thread takes the
    /// next message and must wait for none of it, however slow the other end is. It lives until
    /// both have let it go.
    const Ahead = struct {
        port: u16,
        body: []u8, // all of the request
        fd: std.atomic.Value(libc.fd_t) = .init(-1),
        gone: std.atomic.Value(bool) = .init(false), // nobody waits for it any more
        done: std.atomic.Value(bool) = .init(false),
        holders: std.atomic.Value(u8) = .init(2),
        thread: ?std.Thread = null, // Windows only: `end` cancels what it waits for
        /// tokens read, of how many (0: not said yet)
        at: std.atomic.Value(usize) = .init(0),
        of: std.atomic.Value(usize) = .init(0),

        const pages = std.heap.page_allocator;

        /// Send `all` (of `pages`, and its own from now on).
        fn go(port: u16, all: []u8) !*Ahead {
            errdefer pages.free(all);
            const x = try pages.create(Ahead);
            errdefer pages.destroy(x);
            x.* = .{ .port = port, .body = all };
            const th = try std.Thread.spawn(.{}, run, .{x});
            if (sys_pc.windows) x.thread = th else th.detach();
            return x;
        }

        fn run(x: *Ahead) void {
            defer x.drop();
            defer x.done.store(true, .release);
            defer if (!x.gone.load(.acquire)) ahead_on.store(false, .release);
            const fd = hc.connect(x.port, 60) orelse return;
            x.fd.store(fd, .seq_cst); // (closed by who lets go last: until then `end` may shut it)
            if (x.gone.load(.seq_cst)) return;
            hc.writeAll(fd, x.body) catch return;
            var b: [4096]u8 = undefined;
            while (true) {
                const n = hc.read(fd, &b);
                if (n <= 0) break;
                const s = b[0..@intCast(n)];
                const key = "\"reading\",\"done\":";
                if (std.mem.lastIndexOf(u8, s, key)) |i| {
                    var it = std.mem.tokenizeAny(u8, s[i + key.len ..], ",:}\"");
                    x.at.store(std.fmt.parseInt(usize, it.next() orelse "", 10) catch 0, .monotonic);
                    _ = it.next(); // total
                    x.of.store(std.fmt.parseInt(usize, it.next() orelse "", 10) catch 0, .monotonic);
                    if (!x.gone.load(.acquire)) {
                        ahead_at.store(x.at.load(.monotonic), .monotonic);
                        ahead_of.store(x.of.load(.monotonic), .monotonic);
                    }
                }
            }
        }

        /// The server sees its end at once; its thread, wherever it stands, goes by itself.
        fn end(x: *Ahead) void {
            x.gone.store(true, .seq_cst);
            if (x.thread) |t| { // Windows: a shutdown would wait for the thread's own recv or send
                sys_pc.cancelWaits(t, 0);
                t.join();
            } else {
                const fd = x.fd.load(.seq_cst);
                if (fd >= 0) _ = libc.shutdown(fd, libc.SHUT.RDWR);
            }
            x.drop();
        }

        fn drop(x: *Ahead) void {
            if (x.holders.fetchSub(1, .acq_rel) > 1) return;
            const fd = x.fd.load(.acquire);
            if (fd >= 0) _ = libc.close(fd);
            pages.free(x.body);
            pages.destroy(x);
        }
    };

    /// While the user reads or types, the server reads all that stands before their next
    /// message, and keeps it: the message then costs only its own words. Asks for no token.
    pub fn early(r: *Remote, convo: *Convo) !void {
        if (r.far() != null or r.port == 0) return;
        if (r.ahead) |x| {
            if (!x.done.load(.acquire)) return;
            r.settle(0, null);
        }
        var arena: std.heap.ArenaAllocator = .init(r.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        try convo.add(.{ .role = .user, .content = "." });
        defer _ = convo.pop();
        r.keep = convo; // (the same request as the next one, but for the words)
        defer r.keep = null;
        const before = try r.fields(a, convo);
        const all = try wire.whole(Ahead.pages, r.port, r.key, "", try std.mem.concat(a, u8, &.{ "{\"n_predict\":0,\"zinc_read_ahead\":true,", before[1..] }), convo);
        if (other_pc.through(r) != null and all.len > 1 << 20) return Ahead.pages.free(all); // (pictures: a slow line has it twice)
        ahead_of.store(0, .monotonic);
        ahead_on.store(true, .release);
        errdefer ahead_on.store(false, .release);
        r.ahead = try Ahead.go(r.port, all);
    }

    /// Whether `typed` may send now: Zinc's own server on this computer, with nothing else of
    /// this chat on its way. Nothing unsent goes anywhere else.
    pub fn mayType(r: *const Remote) bool {
        if (!r.takes_typed or !r.tools or r.port == 0 or r.far() != null or other_pc.through(r) != null) return false;
        return if (r.ahead) |x| x.done.load(.acquire) else true;
    }

    /// The server reads the next message as far as it is written (`words`, a start of it), in the
    /// request that will carry it. It stays here and there only in memory.
    pub fn typed(r: *Remote, convo: *Convo, words: []const u8) !void {
        r.hushTyped();
        var arena: std.heap.ArenaAllocator = .init(r.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        // (not `add`: that keeps a copy for as long as the chat is)
        try convo.msgs.append(convo.arena.allocator(), .{ .role = .user, .content = words });
        defer _ = convo.pop();
        r.keep = convo;
        defer r.keep = null;
        const before = try r.fields(a, convo);
        const all = try wire.whole(Ahead.pages, r.port, r.key, "X-Zinc-Typed: 1\r\n", try std.mem.concat(a, u8, &.{ "{\"n_predict\":0,\"zinc_typed\":true,", before[1..] }), convo);
        r.writing = try Ahead.go(r.port, all);
    }

    /// What `typed` sent is wanted no more.
    pub fn hushTyped(r: *Remote) void {
        if (r.writing) |x| x.end();
        r.writing = null;
    }

    /// Up to `ms` for it to finish (the message needs the same work done), then it ends.
    pub fn settle(r: *Remote, ms: usize, sink: ?turn.Sink) void {
        r.hushTyped();
        const x = r.ahead orelse return;
        var t: usize = 0;
        var hush: ?pulse.Hush = if (sink != null and other_pc.through(r) == null) .{ .port = r.port, .name = r.name(), .sink = sink.? } else null;
        defer if (hush) |*h| h.over();
        var was: usize = 0;
        while (t < ms and !x.done.load(.acquire)) : (t += 5) {
            if (sink) |s| {
                if (s.stop(s.ctx)) break;
                if (hush) |*h| {
                    if (x.at.load(.monotonic) != was) h.heard() else if (h.tick(false) catch false) break; // (it hangs: the message will say so)
                    was = x.at.load(.monotonic);
                }
                if (s.progress) |f| if (x.of.load(.monotonic) > 0) f(s.ctx, x.at.load(.monotonic), x.of.load(.monotonic));
            }
            const ts: libc.timespec = .{ .sec = 0, .nsec = 5 * std.time.ns_per_ms };
            _ = libc.nanosleep(&ts, null);
        }
        x.end();
        ahead_on.store(false, .release);
        r.ahead = null;
    }

    /// The provider's model that answers; null: this server does.
    /// Only these of all the tools, the project's and the server's.
    pub fn offer(r: *Remote, only: []const []const u8) void {
        const a = std.heap.page_allocator; // (kept as long as the program, as the lists are)
        const o = @import("only.zig");
        r.project = o.offered(a, r.project, only) catch "";
        r.adds = o.ofServer(a, only) catch "[]";
        r.tools = r.project.len > 0 or r.adds.len > "[]".len;
        if (r.project.len == 0 and r.tools) r.project = "[]"; // (the server's alone)
    }

    pub fn far(r: *const Remote) ?*const conn.Conn {
        return r.as orelse if (r.who) |w| w.now.load(.acquire) else null;
    }

    fn elsewhere(r: *Remote, c: *const conn.Conn, convo: *const Convo, sink: turn.Sink) !turn.Reply {
        r.err_msg = "";
        r.lost = false;
        r.full = false;
        r.bad = false;
        r.ensureConvId();
        const said = &r.wrong;
        var cv = convo.*;
        var tools = r.project;
        var began: ?[]const u8 = null;
        var held: ?conn.Held = null;
        if (convo.first(c.by)) |f| {
            held = .{ .all = convo.held.items, .start = f.gen };
            cv.system = f.system;
            tools = f.tools;
            began = f.effort;
        }
        const search = if (convo.first(c.by)) |f| f.search else convo.search;
        const got = c.reply(r.gpa, &cv, .{ .tools = if (r.tools) tools else "", .level = convo.think, .began = began, .held = held, .max = if (r.no_calls) 0 else r.max_tokens, .whole = r.whole, .params = r.params, .seed = r.seed, .no_calls = r.no_calls, .hour = r.hour, .chat = r.conv_id, .search = search, .sources = if (r.who) |w| &w.web.sources else null, .bare = &r.bare }, sink, said) catch |e| {
            if (r.who) |w| w.paid(c.by, r.kept_buf[0..r.kept_n], said.cost);
            r.paid += said.cost;
            r.n_ctx = c.room();
            r.lost = if (said.kind) |k| k.passes() else false;
            r.full = said.kind == .long; // (trim.zig makes room and asks again)
            r.bad = if (said.kind) |k| k == .long or k == .refused or k == .input else false;
            return if (e == error.Server) r.fail("{s}", .{said.text()}) else e;
        };
        r.last = got.stats;
        if (got.searched.len > 0) {
            r.web = true;
            @import("web_here.zig").took(r.gpa, got.searched);
        }
        r.n_ctx = c.room();
        r.moved = false;
        if (r.as == null) if (r.who) |w| if (got.stats.reached()) w.cached.filled(c, Who.wall(w.io) - @as(i64, @intCast((got.stats.prefill_ns + got.stats.decode_ns) / std.time.ns_per_ms)), got.stats.hour or r.hour);
        if (r.who) |w| w.paid(c.by, r.kept_buf[0..r.kept_n], got.stats.cost + said.cost);
        r.paid += got.stats.cost + said.cost;
        return got;
    }

    /// The requests from now on are of stored chat `id` (null: it is not stored yet).
    pub fn keptAs(r: *Remote, id: ?[]const u8) void {
        const x = id orelse "";
        r.kept_n = if (x.len <= r.kept_buf.len) x.len else 0;
        @memcpy(r.kept_buf[0..r.kept_n], x[0..r.kept_n]);
    }

    pub fn ensureConvId(r: *Remote) void {
        if (r.conv_id.len > 0) return;
        if (r.resumed_conv_id) |id| {
            if (id.len > 0 and id.len <= r.resumed_buf.len) {
                @memcpy(r.resumed_buf[0..id.len], id);
                r.conv_id = r.resumed_buf[0..id.len];
                return;
            }
        }
        var seed: [8]u8 = undefined;
        std.Io.Threaded.global_single_threaded.io().random(&seed);
        const n = std.mem.readInt(u64, &seed, .little);
        r.conv_id = convIdFmt(&r.conv_id_buf, n);
    }

    /// "chatremote-" + 16 hex digits: 27 bytes, so the buffer always holds it.
    fn convIdFmt(buf: *[32]u8, n: u64) []const u8 {
        return std.fmt.bufPrint(buf, "chatremote-{x:0>16}", .{n}) catch unreachable;
    }

    /// The server's defaults from /props (sampling, context, images).
    pub fn init(gpa: std.mem.Allocator, arena: std.mem.Allocator, port: u16, key: ?[]const u8) !Remote {
        var r: Remote = .{ .gpa = gpa, .port = port, .key = key };
        var tries: usize = 0;
        const resp = while (true) : (tries += 1) { // one dropped connection says nothing about the server
            break hc.fetch(arena, "GET", port, "/props", key, "", 10) catch |e| {
                if (tries == 2 or (e != error.BadReply and e != error.WriteFailed)) return e;
                const ts: libc.timespec = .{ .sec = 0, .nsec = 100 * std.time.ns_per_ms };
                _ = libc.nanosleep(&ts, null);
                continue;
            };
        };
        if (resp.status == 401) return error.Unauthorized;
        if (resp.status != 200) return error.BadReply;
        try r.read(arena, resp.body);
        return r;
    }

    /// What /props says of the server, in `arena`.
    pub fn read(r: *Remote, arena: std.mem.Allocator, body_: []const u8) !void {
        const v = std.json.parseFromSliceLeaky(std.json.Value, arena, body_, .{}) catch return error.BadReply;
        if (v != .object) return error.BadReply;
        const o = v.object;
        if (o.get("model_path")) |m| if (m == .string) {
            r.model_path = m.string;
        };
        r.slots = @intCast(int(o.get("total_slots")) orelse 0);
        r.background = if (o.get("zinc_background")) |x| x == .bool and x.bool else false;
        r.takes_typed = if (o.get("zinc_typed")) |x| x == .bool and x.bool else false;
        if (o.get("modalities")) |m| if (m == .object) if (m.object.get("vision")) |x| {
            r.vision = x == .bool and x.bool;
        };
        const d = o.get("default_generation_settings") orelse return;
        if (d != .object) return;
        r.n_ctx = @intCast(int(d.object.get("n_ctx")) orelse 0);
        r.card_ctx = @intCast(@max(0, int(d.object.get("card_ctx")) orelse 0));
        const p = d.object.get("params") orelse return;
        if (p != .object) return;
        if (num(p.object.get("temperature"))) |t| r.params.temperature = t;
        if (num(p.object.get("top_p"))) |t| r.params.top_p = t;
        if (num(p.object.get("min_p"))) |t| r.params.min_p = t;
        if (int(p.object.get("top_k"))) |k| r.params.top_k = @intCast(@min(k, 1 << 20)); // a broken server cannot overflow it
    }

    /// The answer budget: /max, else 128K (the server bounds it by its context).
    fn answer(r: *const Remote) usize {
        return if (r.max_tokens > 0) r.max_tokens else 131072;
    }

    pub fn limit(r: *const Remote) usize {
        return r.n_ctx;
    }

    pub fn hasVision(r: *const Remote) bool {
        return r.vision;
    }

    /// A whole request, as wire.send() sends it.
    fn body(r: *Remote, a: std.mem.Allocator, convo: *const Convo) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(a);
        try out.writer.writeAll(try r.fields(a, convo));
        try wire.end(&out.writer, convo);
        return out.written();
    }

    /// A request up to its messages: the sampling settings, then the conversation's own fields.
    fn fields(r: *Remote, a: std.mem.Allocator, convo: *const Convo) ![]const u8 {
        r.ensureConvId();
        var out: std.Io.Writer.Allocating = .init(a);
        const w = &out.writer;
        // max_tokens counts the thinking too: the answer's budget plus the thinking's
        const think = think_level.budget(convo.think, convo.lastUser()) orelse 0;

        try w.print("{{\"stream\":true,{s}\"zinc_conversation\":\"{s}\",\"stream_options\":{{\"include_usage\":true}},\"max_tokens\":{d},", .{ if (!r.tools) "" else if (r.project.len > 0) try std.fmt.allocPrint(a, "\"tools\":{s},\"zinc_tools\":true,\"zinc_tools_only\":{s},", .{ r.project, r.adds }) else "\"zinc_tools\":true,", r.conv_id, r.answer() + think });
        // (a project file read here is as untrusted as AGENTS.md: the server cannot see it come in)
        if (r.project_instructions or r.project.len > 0) try w.writeAll("\"zinc_project_instructions\":true,");
        if (r.foreign or r.web) try w.writeAll("\"zinc_foreign_text\":true,");
        if (r.calm) try w.writeAll("\"zinc_pages_free\":true,");
        if (r.own) |o| if (o.convo != null or o.pasted.list.items.len > 0) {
            try w.writeAll("\"zinc_said\":[");
            var n: usize = 0;
            for ((o.convo orelse convo).msgs.items) |*m| if (m.said().len > 0) {
                try w.print("{s}{f}", .{ if (n == 0) "" else ",", std.json.fmt(try o.pasted.without(a, m.said()), .{}) });
                n += 1;
            };
            try w.writeAll("],");
        };
        if (r.kept_n > 0) try w.print("\"zinc_chat\":\"{s}\",", .{r.kept_buf[0..r.kept_n]});
        if (r.once) try w.writeAll("\"zinc_once\":true,");
        if (r.no_calls) try w.writeAll("\"tool_choice\":\"none\",");
        if (r.keep != null and r.tools) try w.print("\"zinc_rounds\":true,\"zinc_next_source\":{d},", .{r.sources + 1});
        try w.writeAll("\"zinc_no_dash\":true,");
        if (r.tools) if (r.around) |k| if (k.hooks) |h| {
            const before = h.any(.PreToolUse);
            const after = h.any(.PostToolUse) or h.any(.PostToolUseFailure);
            if (before or after) try w.print("\"zinc_hooks\":[{s}{s}{s}],", .{ if (before) "\"before\"" else "", if (before and after) "," else "", if (after) "\"after\"" else "" });
        };
        if (r.seed) |s| try w.print("\"seed\":{d},", .{@as(i64, @bitCast(s))});
        // send only the sampling fields the user set (given bits): per-turn defaults are the server's
        {
            const p = r.params;
            if (p.given & sampler.SampleParams.given_temperature != 0) try w.print("\"temperature\":{d},", .{p.temperature});
            if (p.given & sampler.SampleParams.given_top_p != 0) try w.print("\"top_p\":{d},", .{p.top_p});
            if (p.given & sampler.SampleParams.given_top_k != 0) try w.print("\"top_k\":{d},", .{p.top_k});
            if (p.given & sampler.SampleParams.given_min_p != 0) try w.print("\"min_p\":{d},", .{p.min_p});
            if (p.given & sampler.SampleParams.given_presence != 0) try w.print("\"presence_penalty\":{d},", .{p.presence_penalty});
            if (p.given & sampler.SampleParams.given_frequency != 0) try w.print("\"frequency_penalty\":{d},", .{p.frequency_penalty});
            if (p.given & sampler.SampleParams.given_repetition != 0) try w.print("\"repetition_penalty\":{d},", .{p.repetition_penalty});
        }

        // from here on it is Convo.write's text
        try w.print("\"reasoning_effort\": \"{s}\",\n ", .{Convo.effortName(convo.effort())});
        if (convo.think == .tokens) try w.print("\"thinking_budget\": {d},\n ", .{convo.think.tokens});
        try w.writeAll("\"messages\"");
        return out.written();
    }

    /// One turn. A server whose context cannot hold Zinc's tool prompt refuses the opt-in
    /// turn with the context-limit error: say so once and chat without the tools.
    pub fn reply(r: *Remote, convo: *const Convo, sink: turn.Sink) !turn.Reply {
        r.wrong.kind = null;
        r.hushTyped();
        if (r.far()) |c| return r.elsewhere(c, convo, sink);
        if (r.port == 0) if (r.who) |w| if (other_pc.on(w) and !try other_pc.join(w, r, sink)) return r.fail("{s} /model zinc tries again.", .{w.why});
        const pc = other_pc.through(r);
        if (pc) |t| t.wake(.{ .ctx = sink.ctx, .f = sink.stop });
        if (r.port == 0) if (r.who) |w| if (w.installed and w.why.len > 0) return r.fail("{s} /model tries again, or connects another model.", .{w.why});
        if (r.port == 0) return r.fail("nobody answers here yet: /providers connects a model, zn serve starts Zinc's own", .{});
        if (sink.waits) |f| f(sink.ctx, r.name());
        // (one that is still on its way would hold up the message, and takes the same line)
        r.settle(if (pc != null and r.ahead != null and r.ahead.?.of.load(.monotonic) == 0) 0 else 180_000, sink);
        return r.insist(convo, sink) catch |e| {
            // (with the terminal's own tools it is the chat that is too long, and that has a remedy: trim.zig)
            if (!r.full or !r.tools or r.project.len > 0) return e;
            // only this turn goes without tools: the next one tries them again
            r.tools = false;
            defer r.tools = true;
            if (!r.ctx_warned) std.debug.print("zn: this server's context ({d} tokens) cannot hold Zinc's tool prompt: chatting without tools (start the server with a larger --ctx, 16384 or more, to use them)\n", .{r.n_ctx});
            r.ctx_warned = true;
            return r.replyOnce(convo, sink);
        };
    }

    /// A reply that got lost on its way is asked for again, twice at most, and a server that
    /// restarts is waited for. A long task does not end over it.
    fn insist(r: *Remote, convo: *const Convo, sink: turn.Sink) !turn.Reply {
        const pc = other_pc.through(r) != null;
        var there = r.last.prompt > 0 or pc; // it has answered in this chat
        var told = false;
        var drops: usize = 0;
        var left = r.patience_ms;
        var busy: usize = 0;
        while (true) return r.replyOnce(convo, sink) catch |e| {
            if (e == error.Server and !r.begun and !r.ran and r.patience_ms > 0 and busy < 5) if (r.busy_s) |s| {
                busy += 1;
                try pulse.pause(sink, r.name(), "is busy with other chats", s);
                continue;
            };
            if (e != error.Server or !r.lost or r.patience_ms == 0) return e;
            if (r.refused) {
                if (!there or left == 0) return e;
                if (!told) {
                    const line = other_pc.broken(r);
                    if (line) left = @max(left, 600_000); // a line comes back when it can: the user can break in
                    if (sink.tool_start) |f| try f(sink.ctx, if (line) "Waiting for the connection to come back" else "Waiting for the server to come back");
                    told = true;
                }
                const nap: usize = 200;
                left -|= nap;
                const ts: libc.timespec = .{ .sec = 0, .nsec = nap * std.time.ns_per_ms };
                _ = libc.nanosleep(&ts, null);
                if (sink.stop(sink.ctx)) return error.Interrupted;
                continue;
            }
            there = true;
            told = false;
            drops += 1;
            if (drops > @as(usize, if (pc) 5 else 2) or r.ran or sink.stop(sink.ctx) or (r.begun and sink.again == null)) return e;
            if (r.begun) try sink.again.?(sink.ctx, turn.broke);
            continue;
        };
    }

    fn replyOnce(r: *Remote, convo: *const Convo, sink: turn.Sink) !turn.Reply {
        var arena_state = std.heap.ArenaAllocator.init(r.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        r.err_msg = "";
        r.lost = false;
        r.full = false;
        r.begun = false;
        r.ran = false;
        r.refused = false;
        r.bad = false;
        r.busy_s = null;
        const fd = hc.connect(r.port, 600) orelse {
            r.refused = true;
            var b: [300]u8 = undefined;
            return r.drop("{s}", .{other_pc.gone(r, &b) orelse "Zinc's server does not answer. !zn status shows its state, /retry asks again."});
        };
        defer _ = libc.close(fd);
        if (sink.waits) |f| f(sink.ctx, r.name());
        var s: Stream = .{ .r = r, .sink = sink, .a = a, .ev = .init(r.gpa) };
        wire.send(a, fd, r.port, r.key, try r.fields(a, convo), convo, .{ .ctx = sink.ctx, .f = sink.stop }) catch |e| switch (e) {
            error.Stopped => s.stats.interrupted = true,
            error.WriteFailed => _ = libc.shutdown(fd, libc.SHUT.WR), // it stopped reading: it may have said why
            else => return e,
        };
        defer s.ev.deinit();
        errdefer s.out.deinit(r.gpa);
        errdefer s.think.deinit(r.gpa);
        if (!s.stats.interrupted) try s.run(fd);
        const calls = try s.ownCalls();
        errdefer {
            var none: turn.Reply = .{ .text = &.{}, .reasoning = &.{}, .stats = .{}, .calls = calls };
            none.deinit(r.gpa);
        }
        r.last = s.stats;
        r.moved = false;
        r.last.limit = r.n_ctx;
        r.last.max = r.answer();
        const owned_text = try s.out.toOwnedSlice(r.gpa);
        errdefer r.gpa.free(owned_text);
        const done: []const convo_zig.Msg = if (r.keep != null and calls.len > 0) try r.keep.?.arena.allocator().dupe(convo_zig.Msg, s.beside.items) else &.{};
        return .{ .text = owned_text, .reasoning = try s.think.toOwnedSlice(r.gpa), .stats = r.last, .calls = calls, .done = done };
    }

    /// Who is waited for, in the live line.
    fn name(r: *const Remote) []const u8 {
        const w = r.who orelse return "the model";
        return if (other_pc.through(r) != null) other_pc.which(w) else w.ownName();
    }

    fn fail(r: *Remote, comptime fmt: []const u8, args: anytype) error{Server} {
        r.err_msg = std.fmt.bufPrint(&r.err_buf, fmt, args) catch "server error";
        return error.Server;
    }

    fn drop(r: *Remote, comptime fmt: []const u8, args: anytype) error{Server} {
        r.lost = true;
        return r.fail(fmt, args);
    }

    /// POST /zinc/tools/approve {conversation,id,decision} (docs/29).
    pub fn approve(r: *Remote, id: []const u8, conv: []const u8, decision: []const u8, note: []const u8) !void {
        var arena_state = std.heap.ArenaAllocator.init(r.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const payload = try std.json.Stringify.valueAlloc(a, .{ .conversation = conv, .id = id, .decision = decision, .note = note }, .{});
        const fd = hc.connect(r.port, 10) orelse return r.fail("the server stopped answering", .{});
        defer _ = libc.close(fd);
        try hc.send(a, fd, "POST", r.port, "/zinc/tools/approve", r.key, payload);
        var buf: [512]u8 = undefined;
        var got: usize = 0;
        while (got < 12) { // the status line may come in pieces
            const n = hc.read(fd, buf[got..]);
            if (n <= 0) break;
            got += @intCast(n);
        }
        if (hc.status(buf[0..got]) != 200) return r.fail("the server refused the tool decision", .{});
    }
};

/// What the server reads ahead of the next message, in tokens (`of` 0: it has not said yet).
pub fn reading() struct { on: bool, at: usize, of: usize } {
    return .{ .on = Remote.ahead_on.load(.acquire), .at = Remote.ahead_at.load(.monotonic), .of = Remote.ahead_of.load(.monotonic) };
}

/// Reading the SSE reply: deltas to the sink, timings to the stats.
const Stream = struct {
    r: *Remote,
    sink: turn.Sink,
    a: std.mem.Allocator, // for the reply
    ev: std.heap.ArenaAllocator, // for one event: a long reply has tens of thousands
    out: std.ArrayList(u8) = .empty,
    think: std.ArrayList(u8) = .empty,
    stats: turn.Stats = .{},
    calls: std.ArrayList(Part) = .empty,
    ends: std.ArrayList(End) = .empty, // the server's own steps of this round, as they were shown
    beside: std.ArrayList(convo_zig.Msg) = .empty, // results of such calls that stand among `calls`
    stopped: std.ArrayList(struct { id: []const u8, sum: []const u8, why: []const u8 }) = .empty, // by a hook
    head: bool = false,
    status: u16 = 0,

    /// A call as its pieces arrive.
    const Part = struct { id: []const u8 = "", name: []const u8 = "", args: std.ArrayList(u8) = .empty, here: bool = false };
    const End = struct { id: []const u8, step: convo_zig.Step };
    const max_calls = 64;

    /// The place of the terminal's call `i`: those that the server ran have theirs.
    fn slot(s: *Stream, i: usize) !*Part {
        var n: usize = 0;
        var k: usize = 0;
        while (true) : (k += 1) {
            if (k == s.calls.items.len) try s.calls.append(s.a, .{});
            if (s.calls.items[k].here) continue;
            if (n == i) return &s.calls.items[k];
            n += 1;
        }
    }

    fn addCall(s: *Stream, v: std.json.Value) !void {
        if (v != .object) return;
        const i: usize = @intCast(int(v.object.get("index")) orelse s.calls.items.len);
        if (i >= max_calls) return;
        const p = try s.slot(i);
        if (str(v.object.get("id"))) |x| p.id = try s.a.dupe(u8, x);
        const f = v.object.get("function") orelse return;
        if (f != .object) return;
        if (str(f.object.get("name"))) |x| p.name = try s.a.dupe(u8, x);
        if (str(f.object.get("arguments"))) |x| try p.args.appendSlice(s.a, x);
    }

    /// The finished calls, on the gpa; none when the reply was broken off.
    fn ownCalls(s: *Stream) ![]const Call {
        if (s.stats.interrupted or s.stats.truncated) return &.{};
        const gpa = s.r.gpa;
        var out: std.ArrayList(Call) = .empty;
        errdefer {
            for (out.items) |c| for ([_][]const u8{ c.id, c.name, c.args }) |x| gpa.free(x);
            out.deinit(gpa);
        }
        for (s.calls.items) |p| {
            if (p.name.len == 0) continue;
            try out.ensureUnusedCapacity(gpa, 1);
            const id = try gpa.dupe(u8, p.id);
            errdefer gpa.free(id);
            const name = try gpa.dupe(u8, p.name);
            errdefer gpa.free(name);
            out.appendAssumeCapacity(.{ .id = id, .name = name, .args = try gpa.dupe(u8, @import("../../sys/json_deep.zig").arguments(p.args.items)) });
        }
        return out.toOwnedSlice(gpa);
    }

    fn run(s: *Stream, fd: libc.fd_t) !void {
        var pending: std.ArrayList(u8) = .empty;
        var first_head: std.ArrayList(u8) = .empty;
        var buf: [8192]u8 = undefined;
        const far_ = other_pc.through(s.r) != null; // (over_ssh/ looks after its line itself)
        var hush: pulse.Hush = .{ .port = s.r.port, .name = s.r.name(), .sink = s.sink };
        defer hush.over();
        while (true) {
            if (s.sink.stop(s.sink.ctx)) { // hanging up cancels the request
                s.stats.interrupted = true;
                return;
            }
            var pfd = [1]libc.pollfd{.{ .fd = fd, .events = libc.POLL.IN, .revents = 0 }};
            switch (libc.poll(&pfd, 1, 50)) {
                0 => {
                    if (!far_ and try hush.tick(s.r.begun or s.r.ran)) return s.r.fail("Zinc's server hangs: nothing has come from it for {d} seconds, and it does not say how it is. End it with !zn stop, start it with /model zinc, then /retry.", .{@divTrunc(pulse.hang_ms, 1000)});
                    continue;
                },
                1 => {},
                else => continue, // a signal ended it, and there is nothing to read
            }
            hush.heard();
            const n = hc.read(fd, &buf);
            if (n < 0 and (s.head or other_pc.through(s.r) == null)) return s.r.drop("the connection to the server broke; /retry asks again", .{});
            if (n <= 0) break;
            try pending.appendSlice(s.a, buf[0..@intCast(n)]);
            if (!s.head) {
                const at = std.mem.indexOf(u8, pending.items, "\r\n\r\n") orelse continue;
                s.status = hc.status(pending.items);
                s.head = true;
                try first_head.appendSlice(s.a, pending.items[0..at]);
                pending.replaceRangeAssumeCapacity(0, at + 4, &.{});
            }
            if (s.status != 200 or fault.page(pending.items) != null) { // an error's body, or somebody's page: whole
                if (pending.items.len > 1 << 20) break;
                continue;
            }
            var from: usize = 0;
            while (blank(pending.items, from)) |end| {
                const done = try s.event(pending.items[from..end]);
                _ = s.ev.reset(.{ .retain_with_limit = 64 << 10 });
                from = end + 2;
                if (done or s.stats.interrupted) return;
            }
            pending.replaceRangeAssumeCapacity(0, from, &.{});
        }
        if (!s.head) {
            var b: [300]u8 = undefined;
            const pc = other_pc.gone(s.r, &b) orelse return s.r.drop("the server went away before it answered; /retry asks again", .{});
            s.r.refused = pending.items.len == 0; // (ssh takes every call, also when nobody is there at its other end)
            return s.r.drop("{s}", .{pc});
        }
        if (s.status == 503 and std.mem.indexOf(u8, pending.items, halting) != null) { // it has yet to be gone
            s.r.refused = true;
            return s.r.drop("the server is shutting down; /retry asks again, `zn status` says how it is", .{});
        }
        const why = errorText(s.a, pending.items);
        if (why == null) if (fault.page(pending.items)) |t| return s.r.fail("What answers at port {d} is not Zinc's server: it sent a web page{s}{s}{s}. /model zinc looks for the server, /retry asks again.", .{ s.r.port, if (t.len > 0) " (\"" else "", @import("text.zig").completePrefix(t[0..@min(t.len, 100)]), if (t.len > 0) "\")" else "" });
        if (s.status == 429 or s.status == 503 or s.status == 529) s.r.busy_s = retryAfter(s.a, first_head.items);
        if (s.status != 200) {
            s.r.full = std.mem.indexOf(u8, pending.items, too_long) != null;
            s.r.bad = s.r.full or s.status == 400 or s.status == 413 or s.status == 422;
            if (s.status == 401 or s.status == 403) return s.r.fail("Zinc's server does not let this chat in{s}{s}. Its key goes into \"api_key\" in ~/.zinc/config.json, or into ZINC_API_KEY.", .{ if (why != null) ": " else "", std.mem.trimEnd(u8, why orelse "", ".") });
            const again = if (why) |x| s.status >= 500 and std.mem.indexOf(u8, x, "retry") == null else false;
            return if (why) |x| s.r.fail("{s}{s}", .{ if (again) std.mem.trimEnd(u8, x, ".") else x, if (again) ". /retry asks again." else "" }) else s.r.fail("Zinc's server refused this and does not say why ({d}). /retry asks again, !zn status shows how it is.", .{s.status});
        }
        return s.r.drop("the reply was cut off in the middle; /retry asks again", .{});
    }

    /// The end of the event that starts at `from`: an empty line.
    fn blank(b: []const u8, from: usize) ?usize {
        var i = from;
        while (std.mem.indexOfScalarPos(u8, b, i, '\n')) |at| : (i = at + 1) if (at + 1 < b.len and b[at + 1] == '\n') return at;
        return null;
    }

    /// Whether one of the event's own lines is `event: zinc` (never a data line that quotes it).
    fn isZincEvent(ev: []const u8) bool {
        var it = std.mem.splitScalar(u8, ev, '\n');
        while (it.next()) |l| if (std.mem.eql(u8, std.mem.trimEnd(u8, l, "\r"), "event: zinc")) return true;
        return false;
    }

    /// One SSE event; true at [DONE].
    fn event(s: *Stream, ev: []const u8) !bool {
        if (isZincEvent(ev)) {
            var zl = std.mem.splitScalar(u8, ev, '\n');
            while (zl.next()) |l| if (std.mem.startsWith(u8, l, "data: ")) try s.zincEvent(l[6..]);
            return false;
        }
        var lines = std.mem.splitScalar(u8, ev, '\n');
        while (lines.next()) |l| {
            if (!std.mem.startsWith(u8, l, "data: ")) continue; // keep-alives
            const d = l[6..];
            if (std.mem.eql(u8, d, "[DONE]")) return true;
            const v = js.view(s.ev.allocator(), d) catch continue;
            if (v != .object) continue;
            if (errorIn(v)) |m| {
                if (std.mem.indexOf(u8, d, halting) != null) return s.r.drop("the server stopped in the middle of the reply; /retry asks again", .{});
                s.r.full = std.mem.indexOf(u8, d, too_long) != null;
                s.r.bad = s.r.full;
                return s.r.fail("{s}", .{m});
            }
            if (v.object.get("timings")) |t| if (t == .object) s.timings(t.object);
            const ch = v.object.get("choices") orelse continue;
            if (ch != .array or ch.array.items.len == 0 or ch.array.items[0] != .object) continue;
            const c = ch.array.items[0].object;
            if (c.get("finish_reason")) |f| if (f == .string and std.mem.eql(u8, f.string, "length")) {
                s.stats.truncated = true;
            };
            const delta = c.get("delta") orelse continue;
            if (delta != .object) continue;
            if (str(delta.object.get("reasoning_content"))) |t| {
                s.r.begun = true;
                try s.think.appendSlice(s.r.gpa, t);
                try s.sink.thinking(s.sink.ctx, t);
            }
            if (delta.object.get("tool_calls")) |t| if (t == .array) for (t.array.items) |x| try s.addCall(x);
            if (str(delta.object.get("content"))) |t| {
                s.r.begun = true;
                try s.out.appendSlice(s.r.gpa, t);
                try s.sink.text(s.sink.ctx, t);
            }
        }
        return false;
    }

    /// A zinc event: reading and writing -> how far it is; tool_start -> live line; tool_end -> summary; tool_approval -> prompt + POST.
    fn zincEvent(s: *Stream, json: []const u8) !void {
        const a = s.ev.allocator();
        const v = js.view(a, json) catch return;
        if (v != .object) return;
        const o = v.object;
        const typ = str(o.get("type")) orelse return;
        if (std.mem.eql(u8, typ, "reading")) {
            if (s.sink.progress) |f| f(s.sink.ctx, @intCast(int(o.get("done")) orelse 0), @intCast(int(o.get("total")) orelse 0));
            return;
        }
        if (std.mem.eql(u8, typ, "writing")) {
            if (s.sink.writing) |f| f(s.sink.ctx, str(o.get("name")) orelse "", str(o.get("what")) orelse "", @intCast(int(o.get("lines")) orelse 0), @intCast(int(o.get("tokens")) orelse 0));
            return;
        }
        if (std.mem.eql(u8, typ, "tool_start")) { // live line shows what runs; tool_end clears it
            s.r.ran = true;
            if (str(o.get("name"))) |n| if (!std.mem.eql(u8, n, "tool_search")) {
                s.r.web = true;
            };
            const line = if (mcpOf(a, o)) |m| try std.mem.concat(a, u8, &.{ "Call ", m }) else str(o.get("summary")) orelse "";
            if (line.len > 0) if (s.sink.tool_start) |f| try f(s.sink.ctx, line);
            return;
        }
        if (std.mem.eql(u8, typ, "tool_end")) {
            const ok = if (o.get("ok")) |b| b == .bool and b.bool else true;
            const ms: i64 = if (o.get("ms")) |m| if (m == .integer) m.integer else 0 else 0;
            const stopped = for (s.stopped.items) |x| {
                if (std.mem.eql(u8, x.id, str(o.get("id")) orelse "")) break x;
            } else null; // (a hook's: the line says so, as for the terminal's own tools)
            const sum = if (stopped) |x| x.sum else if (mcpOf(a, o)) |m| try steps.mcpDone(a, m, o.get("args") orelse .null) else str(o.get("summary")) orelse "";
            const show = if (stopped) |x| x.why else str(o.get("preview")) orelse "";
            if (s.sink.tool) |f| try f(s.sink.ctx, json, sum, show, ok, ms);
            if (o.get("sources")) |l| if (l == .array) for (l.array.items) |x| if (x == .object) {
                const n = @min(int(x.object.get("n")) orelse 0, 1 << 20);
                s.r.sources = @max(s.r.sources, n);
                if (s.r.pages) |p| if (n > 0) {
                    const title, const url = .{ str(x.object.get("title")) orelse "", str(x.object.get("url")) orelse "" };
                    try p.put(n, title, url);
                    if (ok and url.len > 0 and std.mem.eql(u8, str(o.get("name")) orelse "", "fetch_url")) try p.opened(title, url);
                };
            };
            if (s.r.keep != null) try s.ends.append(s.a, .{ .id = try s.a.dupe(u8, str(o.get("id")) orelse ""), .step = .{ .sum = try s.a.dupe(u8, sum), .show = try s.a.dupe(u8, show), .ok = ok, .ms = ms } });
            return;
        }
        if (std.mem.eql(u8, typ, "paid")) {
            const d: f64 = switch (o.get("dollars") orelse .null) {
                .float => |f| f,
                .integer => |i| @floatFromInt(i),
                else => 0,
            };
            if (s.r.who) |w| w.searched(str(o.get("by")) orelse "", d, str(o.get("trouble")) orelse "");
            return;
        }
        if (std.mem.eql(u8, typ, "round")) return s.round(o);
        if (std.mem.eql(u8, typ, "looped")) {
            s.stats.looped = true;
            return;
        }
        if (std.mem.eql(u8, typ, "context_full")) { // the stats line says why the turn was cut
            s.stats.context_full = true;
            s.stats.truncated = true;
            return;
        }
        if (std.mem.eql(u8, typ, "tool_hook")) return s.hook(o);
        if (std.mem.eql(u8, typ, "tool_approval")) {
            const id = str(o.get("id")) orelse return;
            const conv = str(o.get("conversation")) orelse "";
            // what it is about stands above the question, as for the terminal's own tools
            if (mcpOf(a, o)) |m| if (s.sink.diff) |f| try f(s.sink.ctx, try steps.mcpAsk(a, m, o.get("args") orelse .null), "");
            const args = if (o.get("args")) |a2| try std.json.Stringify.valueAlloc(a, a2, .{}) else "{}";
            const decision: []const u8 = blk: { // allow / deny / always, as answered
                if (s.sink.approve) |f| break :blk try f(s.sink.ctx, str(o.get("name")) orelse "tool", args, conv);
                if (s.sink.denied) |f| try f(s.sink.ctx, try std.fmt.allocPrint(s.a, "{s} {s}", .{ str(o.get("name")) orelse "tool", args[0..@min(args.len, 300)] }), "It could carry something out, and nobody is here to allow it.");
                break :blk "deny";
            };
            try s.r.approve(id, conv, decision, "");
        }
    }

    /// The server asks the user's hooks about a call of its own, before or after it.
    fn hook(s: *Stream, o: std.json.ObjectMap) !void {
        const id = str(o.get("id")) orelse return;
        const conv = str(o.get("conversation")) orelse "";
        // no hooks to ask here: an empty deny, which the server takes as "could not be asked"
        const k = s.r.around orelse return s.r.approve(id, conv, "deny", "");
        const x: Call = .{ .id = str(o.get("call")) orelse "", .name = str(o.get("name")) orelse return s.r.approve(id, conv, "deny", ""), .args = try std.json.Stringify.valueAlloc(s.a, o.get("args") orelse .null, .{}) };
        if (std.mem.eql(u8, str(o.get("stage")) orelse "", "after")) {
            const text = str(o.get("text")) orelse "";
            const ok = if (o.get("ok")) |b| b == .bool and b.bool else true;
            const all = try k.after(s.a, x, text, ok, s.sink);
            if (s.sink.stop(s.sink.ctx)) return s.hangUp(); // Esc: nothing goes back, and the turn ends
            return s.r.approve(id, conv, "allow", all[@min(text.len, all.len)..]);
        }
        var y = x;
        var quiet = s.sink;
        quiet.tool = null; // (the server's tool_end draws the line)
        const said = try k.beforeTheirs(s.a, &y, quiet);
        if (s.sink.stop(s.sink.ctx) or (said != null and said.?.stop)) return s.hangUp();
        const no = said orelse return s.r.approve(id, conv, "allow", "");
        if (no.step) |st| try s.stopped.append(s.a, .{ .id = try s.a.dupe(u8, x.id), .sum = st.sum, .why = st.show });
        return s.r.approve(id, conv, "deny", no.text);
    }

    /// The user broke in while a hook ran. The reply is left as it is: `run` hangs up, and the
    /// server, which waits for the answer, sees that and frees the turn.
    fn hangUp(s: *Stream) void {
        s.stats.interrupted = true;
    }

    /// The server ran calls of the model's, and this is all that they gave. The words since the last
    /// round came with them; what follows is the next reply. `beside`: they stand in the same reply
    /// as calls that are for the terminal, which come after this.
    fn round(s: *Stream, o: std.json.ObjectMap) !void {
        const cv = s.r.keep orelse return;
        const list = o.get("calls") orelse return;
        if (list != .array or list.array.items.len == 0) return;
        const beside = @import("../../tools/tool.zig").yes(o, "beside");
        const a = if (beside) cv.arena.allocator() else s.a; // (else they are copied as they go in)
        var calls: std.ArrayList(Call) = .empty;
        var results: std.ArrayList(convo_zig.Msg) = .empty;
        for (list.array.items, 0..) |x, i| {
            if (x != .object) continue;
            const id = try std.fmt.allocPrint(a, "zinc_{d}_{d}", .{ cv.msgs.items.len, i });
            const name = try s.a.dupe(u8, str(x.object.get("name")) orelse continue);
            const args = try s.a.dupe(u8, @import("../../sys/json_deep.zig").arguments(str(x.object.get("arguments")) orelse "{}"));
            const was = str(x.object.get("id")) orelse "";
            const step: ?convo_zig.Step = for (s.ends.items) |e| {
                if (std.mem.eql(u8, e.id, was)) break .{ .sum = try a.dupe(u8, e.step.sum), .show = try a.dupe(u8, e.step.show), .ok = e.step.ok, .ms = e.step.ms };
            } else null;
            try results.append(a, .{ .role = .tool, .content = try a.dupe(u8, str(x.object.get("text")) orelse ""), .call_id = id, .step = step });
            if (!beside) {
                try calls.append(a, .{ .id = id, .name = name, .args = args });
                continue;
            }
            // its place in the reply is kept free: the terminal's own calls go round it
            const at: usize = @intCast(@min(int(x.object.get("at")) orelse 0, max_calls - 1));
            while (s.calls.items.len <= at) try s.calls.append(s.a, .{});
            s.calls.items[at] = .{ .id = id, .name = name, .here = true };
            try s.calls.items[at].args.appendSlice(s.a, args);
        }
        s.ends.clearRetainingCapacity();
        s.r.ran = false; // it need not run again: its result is here
        if (beside) return s.beside.appendSlice(s.a, results.items);
        try cv.add(.{ .role = .assistant, .content = s.out.items, .reasoning = s.think.items, .calls = calls.items });
        for (results.items) |m| try cv.add(m);
        s.out.clearRetainingCapacity();
        s.think.clearRetainingCapacity();
        s.r.begun = false;
    }

    fn timings(s: *Stream, t: std.json.ObjectMap) void {
        const most = 1 << 40; // (a broken server cannot overflow the sums)
        const new: usize = @intCast(@min(int(t.get("prompt_n")) orelse 0, most));
        s.stats.reused = @intCast(@min(int(t.get("cache_n")) orelse 0, most));
        s.stats.prompt = new + s.stats.reused;
        s.stats.tokens = @intCast(@min(int(t.get("predicted_n")) orelse 0, most));
        s.stats.prefill_ns = @intFromFloat(std.math.clamp((num(t.get("prompt_ms")) orelse 0) * 1e6, 0, 1e18));
        s.stats.decode_ns = @intFromFloat(std.math.clamp((num(t.get("predicted_ms")) orelse 0) * 1e6, 0, 1e18));
        s.stats.context = s.stats.prompt + s.stats.tokens;
        s.stats.worse = @import("../../server/fallbacks.zig").read(t.get("fallbacks"));
    }
};

fn mcpOf(a: std.mem.Allocator, o: std.json.ObjectMap) ?[]const u8 {
    return steps.mcpName(a, str(o.get("name")) orelse return null);
}

/// Seconds the server asks to wait, when it says so and they are few.
fn retryAfter(a: std.mem.Allocator, head: []const u8) ?u64 {
    const all = std.ascii.allocLowerString(a, head) catch return null;
    const key = "\nretry-after:";
    const at = (std.mem.indexOf(u8, all, key) orelse return null) + key.len;
    const n = fault.seconds(std.mem.sliceTo(all[at..], '\r')) orelse return null;
    return if (n <= 60) @max(1, n) else null;
}

/// {"error":{"message":...}} -> the message.
fn errorText(a: std.mem.Allocator, json: []const u8) ?[]const u8 {
    return errorIn(js.parse(a, json) catch return null);
}

/// The error of a server that stops (server/http.zig, shuttingDown): the same request goes to the next one.
const halting = "\"type\":\"server_shutting_down\"";
/// The code of a chat that does not fit (server/http.zig, tooLong), whatever its message says.
const too_long = "\"context_length_exceeded\"";

fn errorIn(v: std.json.Value) ?[]const u8 {
    if (v != .object) return null;
    const e = v.object.get("error") orelse return null;
    if (e == .string) return e.string;
    if (e != .object) return null;
    return str(e.object.get("message"));
}

fn str(v: ?std.json.Value) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .string) x.string else null;
}

fn int(v: ?std.json.Value) ?u64 {
    const x = v orelse return null;
    return if (x == .integer and x.integer >= 0) @intCast(x.integer) else null;
}

fn num(v: ?std.json.Value) ?f32 {
    const x = v orelse return null;
    return switch (x) {
        .float => |f| @floatCast(f),
        .integer => |i| @floatFromInt(i),
        else => null,
    };
}

test "the request carries the settings and the conversation" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var c = Convo.init(gpa);
    defer c.deinit();
    try c.add(.{ .role = .user, .content = "hi" });
    var r: Remote = .{ .gpa = gpa, .port = 1, .seed = 7, .max_tokens = 99 };
    r.params.top_k = 5;
    r.params.given |= sampler.SampleParams.given_top_k;
    r.params.presence_penalty = 1.5;
    r.params.given |= sampler.SampleParams.given_presence;
    const b = try r.body(a, &c);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, b, .{});
    try std.testing.expect(v.object.get("stream").?.bool);
    // a stable zinc_conversation rides every turn (warm shells + approvals persist)
    try std.testing.expect(v.object.get("zinc_conversation").?.string.len > 0);
    const conv1 = v.object.get("zinc_conversation").?.string;
    // the answer's 99 and an auto thinking budget for a short message
    try std.testing.expectEqual(@as(i64, 99 + 512), v.object.get("max_tokens").?.integer);
    try std.testing.expect(v.object.get("thinking_budget") == null);
    c.think = .{ .tokens = 300 };
    const b2 = try r.body(a, &c);
    const v2 = try std.json.parseFromSliceLeaky(std.json.Value, a, b2, .{});
    try std.testing.expectEqual(@as(i64, 399), v2.object.get("max_tokens").?.integer);
    try std.testing.expectEqualStrings(conv1, v2.object.get("zinc_conversation").?.string); // stable across turns
    try std.testing.expectEqual(@as(i64, 300), v2.object.get("thinking_budget").?.integer);
    try std.testing.expectEqual(@as(i64, 7), v.object.get("seed").?.integer);
    try std.testing.expectEqual(@as(i64, 5), v.object.get("top_k").?.integer);
    try std.testing.expectApproxEqAbs(@as(f64, 1.5), v.object.get("presence_penalty").?.float, 1e-9);
    try std.testing.expect(v.object.get("temperature") == null and v.object.get("top_p") == null); // only user-set fields go out
    try std.testing.expectEqualStrings("Bad", errorText(a, "{\"error\":{\"message\":\"Bad\"}}").?);
    // the conversation in it is Convo.write's, to the byte: the server knows it from the last turn
    for ([_]@TypeOf(c.think){ .auto, .off, .{ .tokens = 300 } }) |t| {
        c.think = t;
        try std.testing.expect(std.mem.endsWith(u8, try r.body(a, &c), (try c.toJson(a))[3..]));
    }
    // what is kept of it has the stored chat's mark, whatever the workspace is called
    try std.testing.expect(v.object.get("zinc_chat") == null);
    r.keptAs("c-1a2b");
    try std.testing.expectEqualStrings("c-1a2b", (try std.json.parseFromSliceLeaky(std.json.Value, a, try r.body(a, &c), .{})).object.get("zinc_chat").?.string);
    r.keptAs(null);
    // a subagent's conversation ends with its answer
    try std.testing.expect(v.object.get("zinc_once") == null);
    r.once = true;
    try std.testing.expect((try std.json.parseFromSliceLeaky(std.json.Value, a, try r.body(a, &c), .{})).object.get("zinc_once").?.bool);
    r.once = false;
    // the opt-in is on by default and off once the context proved too small for it
    try std.testing.expect(v.object.get("zinc_tools").?.bool);
    r.tools = false;
    const b3 = try r.body(a, &c);
    const v3 = try std.json.parseFromSliceLeaky(std.json.Value, a, b3, .{});
    try std.testing.expect(v3.object.get("zinc_tools") == null and v3.object.get("stream").?.bool);
    // repo instructions in the system text: the server must start the turn tainted
    try std.testing.expect(v3.object.get("zinc_project_instructions") == null);
    r.project_instructions = true;
    const b4 = try r.body(a, &c);
    const v4 = try std.json.parseFromSliceLeaky(std.json.Value, a, b4, .{});
    try std.testing.expect(v4.object.get("zinc_project_instructions").?.bool);
}

test "a stream that drops before [DONE] is an error" {
    const gpa = std.testing.allocator;
    var fds: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
    defer _ = libc.close(fds[0]);
    const sse = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\ndata: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\n";
    try std.testing.expectEqual(@as(isize, sse.len), libc.write(fds[1], sse, sse.len));
    _ = libc.close(fds[1]);
    const T = struct {
        fn no(_: *anyopaque) bool {
            return false;
        }
        fn put(_: *anyopaque, _: []const u8) anyerror!void {}
    };
    var dummy: u8 = 0;
    var r: Remote = .{ .gpa = gpa, .port = 1 };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var s: Stream = .{ .r = &r, .sink = .{ .ctx = &dummy, .thinking = T.put, .text = T.put, .stop = T.no }, .a = arena.allocator(), .ev = .init(gpa) };
    defer s.ev.deinit();
    defer s.out.deinit(gpa);
    try std.testing.expectError(error.Server, s.run(fds[0]));
    try std.testing.expect(std.mem.indexOf(u8, r.err_msg, "cut off") != null);
}

test "B7: body() sends the resumed conversation id, not a nonce" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var c = Convo.init(gpa);
    defer c.deinit();
    try c.add(.{ .role = .user, .content = "hi" });
    var r: Remote = .{ .gpa = gpa, .port = 1, .resumed_conv_id = "c-resumed-1" };
    const b = try r.body(a, &c);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, b, .{});
    try std.testing.expectEqualStrings("c-resumed-1", v.object.get("zinc_conversation").?.string);
    // the id is copied: the Chat frees its conv_id on /clear or /history N, and the
    // next turn must not send freed bytes (simulated: the source is overwritten)
    var src = "c-resumed-2".*;
    var r3: Remote = .{ .gpa = gpa, .port = 1, .resumed_conv_id = &src };
    _ = try r3.body(a, &c);
    @memset(&src, 0xaa);
    const b3 = try r3.body(a, &c);
    const v3 = try std.json.parseFromSliceLeaky(std.json.Value, a, b3, .{});
    try std.testing.expectEqualStrings("c-resumed-2", v3.object.get("zinc_conversation").?.string);
    // with conv_id cleared (g5-headless-optional-clear.patch does it in Chat.newConversation),
    // the next turn names the newly resumed conversation
    r3.conv_id = "";
    r3.resumed_conv_id = "c-other";
    const b4 = try r3.body(a, &c);
    const v4 = try std.json.parseFromSliceLeaky(std.json.Value, a, b4, .{});
    try std.testing.expectEqualStrings("c-other", v4.object.get("zinc_conversation").?.string);
    // without a resumed id a per-process nonce is still minted and stable
    var r2: Remote = .{ .gpa = gpa, .port = 1 };
    const b2 = try r2.body(a, &c);
    const v2 = try std.json.parseFromSliceLeaky(std.json.Value, a, b2, .{});
    try std.testing.expect(std.mem.startsWith(u8, v2.object.get("zinc_conversation").?.string, "chatremote-"));
}

test "json helpers, timings clamps, default answer budget, conv-id fallback" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // errorText: both shapes, and everything else is no message
    try std.testing.expectEqualStrings("oops", errorText(a, "{\"error\":\"oops\"}").?);
    try std.testing.expect(errorText(a, "{\"error\":42}") == null);
    try std.testing.expect(errorText(a, "{\"error\":{\"code\":1}}") == null);
    try std.testing.expect(errorText(a, "{}") == null);
    try std.testing.expect(errorText(a, "[1]") == null);
    try std.testing.expect(errorText(a, "{") == null);
    // str/int/num accept only their own JSON type (int also rejects negatives)
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"s\":\"x\",\"i\":5,\"f\":2.5,\"neg\":-1,\"b\":true}", .{});
    try std.testing.expectEqualStrings("x", str(v.object.get("s")).?);
    try std.testing.expect(str(v.object.get("i")) == null and str(null) == null);
    try std.testing.expectEqual(@as(u64, 5), int(v.object.get("i")).?);
    try std.testing.expect(int(v.object.get("neg")) == null and int(v.object.get("f")) == null and int(null) == null);
    try std.testing.expectApproxEqAbs(@as(f32, 5), num(v.object.get("i")).?, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 2.5), num(v.object.get("f")).?, 1e-6);
    try std.testing.expect(num(v.object.get("b")) == null and num(v.object.get("s")) == null and num(null) == null);
    // timings: a negative count reads as 0, a negative time clamps to 0
    var r: Remote = .{ .gpa = gpa, .port = 1 };
    const T = struct {
        fn no(_: *anyopaque) bool {
            return false;
        }
        fn put(_: *anyopaque, _: []const u8) anyerror!void {}
    };
    var dummy: u8 = 0;
    var s: Stream = .{ .r = &r, .sink = .{ .ctx = &dummy, .thinking = T.put, .text = T.put, .stop = T.no }, .a = a, .ev = .init(std.testing.allocator) };
    defer s.ev.deinit();
    const tv = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"prompt_n\":-5,\"cache_n\":30,\"predicted_n\":7,\"prompt_ms\":-2.5,\"predicted_ms\":1.5}", .{});
    s.timings(tv.object);
    try std.testing.expectEqual(@as(usize, 30), s.stats.prompt);
    try std.testing.expectEqual(@as(usize, 30), s.stats.reused);
    try std.testing.expectEqual(@as(usize, 7), s.stats.tokens);
    try std.testing.expectEqual(@as(u64, 0), s.stats.prefill_ns);
    try std.testing.expectEqual(@as(u64, 1_500_000), s.stats.decode_ns);
    try std.testing.expectEqual(@as(usize, 37), s.stats.context);
    // the default answer budget is 128 Ki tokens when /max is unset
    var c = Convo.init(gpa);
    defer c.deinit();
    try c.add(.{ .role = .user, .content = "hi" });
    c.think = .off;
    var r2: Remote = .{ .gpa = gpa, .port = 1 };
    const bv = try std.json.parseFromSliceLeaky(std.json.Value, a, try r2.body(a, &c), .{});
    try std.testing.expectEqual(@as(i64, 131072), bv.object.get("max_tokens").?.integer);
    // a resumed id that does not fit the copy buffer falls back to a nonce;
    // one that exactly fits, and an empty one, follow the same rule
    var long_buf: [81]u8 = @splat('x');
    var fit_buf: [80]u8 = @splat('y');
    var r3: Remote = .{ .gpa = gpa, .port = 1, .resumed_conv_id = &long_buf };
    const v3 = try std.json.parseFromSliceLeaky(std.json.Value, a, try r3.body(a, &c), .{});
    try std.testing.expect(std.mem.startsWith(u8, v3.object.get("zinc_conversation").?.string, "chatremote-"));
    try std.testing.expectEqual(@as(usize, 27), v3.object.get("zinc_conversation").?.string.len);
    var r4: Remote = .{ .gpa = gpa, .port = 1, .resumed_conv_id = &fit_buf };
    const v4 = try std.json.parseFromSliceLeaky(std.json.Value, a, try r4.body(a, &c), .{});
    try std.testing.expectEqualStrings(&fit_buf, v4.object.get("zinc_conversation").?.string);
    var r5: Remote = .{ .gpa = gpa, .port = 1, .resumed_conv_id = "" };
    const v5 = try std.json.parseFromSliceLeaky(std.json.Value, a, try r5.body(a, &c), .{});
    try std.testing.expect(std.mem.startsWith(u8, v5.object.get("zinc_conversation").?.string, "chatremote-"));
}

test "a complete stream delivers deltas, timings and the length flag" {
    const gpa = std.testing.allocator;
    const Acc = struct {
        text: std.ArrayList(u8) = .empty,
        think: std.ArrayList(u8) = .empty,
        fn putText(ctx: *anyopaque, t: []const u8) anyerror!void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            try s.text.appendSlice(std.testing.allocator, t);
        }
        fn putThink(ctx: *anyopaque, t: []const u8) anyerror!void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            try s.think.appendSlice(std.testing.allocator, t);
        }
        fn no(_: *anyopaque) bool {
            return false;
        }
    };
    var acc: Acc = .{};
    defer acc.text.deinit(gpa);
    defer acc.think.deinit(gpa);
    var fds: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
    defer _ = libc.close(fds[0]);
    const sse = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n" ++
        "data: {\"timings\":{\"prompt_n\":10,\"cache_n\":30,\"predicted_n\":7,\"prompt_ms\":2.5,\"predicted_ms\":1000},\"choices\":[{\"delta\":{\"reasoning_content\":\"th\",\"content\":\"hi\"}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"content\":\"!\"},\"finish_reason\":\"length\"}]}\n\n" ++
        "data: [DONE]\n\n";
    try std.testing.expectEqual(@as(isize, sse.len), libc.write(fds[1], sse, sse.len));
    _ = libc.close(fds[1]);
    var r: Remote = .{ .gpa = gpa, .port = 1 };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var s: Stream = .{ .r = &r, .sink = .{ .ctx = &acc, .thinking = Acc.putThink, .text = Acc.putText, .stop = Acc.no }, .a = arena.allocator(), .ev = .init(std.testing.allocator) };
    defer s.ev.deinit();
    defer s.out.deinit(gpa);
    defer s.think.deinit(gpa);
    try s.run(fds[0]);
    try std.testing.expectEqualStrings("hi!", s.out.items);
    try std.testing.expectEqualStrings("th", s.think.items);
    try std.testing.expectEqualStrings("hi!", acc.text.items);
    try std.testing.expectEqualStrings("th", acc.think.items);
    try std.testing.expect(s.stats.truncated);
    try std.testing.expectEqual(@as(usize, 40), s.stats.prompt);
    try std.testing.expectEqual(@as(usize, 7), s.stats.tokens);
    try std.testing.expectEqual(@as(usize, 47), s.stats.context);
    try std.testing.expectEqual(@as(u64, 2_500_000), s.stats.prefill_ns);
}

test "stream refusals surface the server message (error event and HTTP status)" {
    const gpa = std.testing.allocator;
    const T = struct {
        fn no(_: *anyopaque) bool {
            return false;
        }
        fn put(_: *anyopaque, _: []const u8) anyerror!void {}
    };
    var dummy: u8 = 0;
    const cases = [_]struct { payload: []const u8, msg: []const u8 }{
        .{ .payload = "HTTP/1.1 200 OK\r\n\r\ndata: {\"error\":{\"message\":\"boom\"}}\n\n", .msg = "boom" },
        .{ .payload = "HTTP/1.1 500 Nope\r\n\r\n{\"error\":{\"message\":\"kaput\"}}", .msg = "kaput" },
        .{ .payload = "HTTP/1.1 403 Nope\r\n\r\nnot json", .msg = "does not let this chat in. Its key goes into" },
        .{ .payload = "HTTP/1.1 500 Nope\r\n\r\nnot json", .msg = "refused this and does not say why (500). /retry" },
        .{ .payload = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n<!DOCTYPE html><title>Router</title>", .msg = "is not Zinc's server: it sent a web page (\"Router\")." },
    };
    for (cases) |cs| {
        var fds: [2]libc.fd_t = undefined;
        try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
        try std.testing.expectEqual(@as(isize, @intCast(cs.payload.len)), libc.write(fds[1], cs.payload.ptr, cs.payload.len));
        _ = libc.close(fds[1]);
        var r: Remote = .{ .gpa = gpa, .port = 1 };
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var s: Stream = .{ .r = &r, .sink = .{ .ctx = &dummy, .thinking = T.put, .text = T.put, .stop = T.no }, .a = arena.allocator(), .ev = .init(std.testing.allocator) };
        defer s.ev.deinit();
        try std.testing.expectError(error.Server, s.run(fds[0]));
        try std.testing.expect(std.mem.indexOf(u8, r.err_msg, cs.msg) != null);
        s.out.deinit(gpa);
        s.think.deinit(gpa);
        _ = libc.close(fds[0]);
    }
}

test "remote conversation ids are distinct and never the fallback" {
    var b1: [32]u8 = undefined;
    var b2: [32]u8 = undefined;
    const x = Remote.convIdFmt(&b1, 0xffff_ffff_ffff_ffff);
    const y = Remote.convIdFmt(&b2, 1);
    try std.testing.expectEqual(@as(usize, 27), x.len);
    try std.testing.expect(!std.mem.eql(u8, x, y));
    try std.testing.expect(!std.mem.eql(u8, x, "chatremote-0") and !std.mem.eql(u8, y, "chatremote-0"));
}

test "a context-limit refusal drops the tools for that turn only" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const lfd = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
    defer _ = libc.close(lfd);
    var addr: libc.sockaddr.in = .{ .family = libc.AF.INET, .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    try std.testing.expectEqual(@as(c_int, 0), libc.bind(lfd, @ptrCast(&addr), @sizeOf(libc.sockaddr.in)));
    var len: libc.socklen_t = @sizeOf(libc.sockaddr.in);
    _ = libc.getsockname(lfd, @ptrCast(&addr), &len);
    try std.testing.expectEqual(@as(c_int, 0), libc.listen(lfd, 4));
    const Srv = struct {
        seen: [3]bool = .{ false, false, false },
        fn run(s: *@This(), fd: libc.fd_t) void {
            const err = "HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{\"error\":{\"type\":\"invalid_request_error\",\"code\":\"context_length_exceeded\",\"param\":\"messages\",\"message\":\"in other words\"}}";
            const ok = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\ndata: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\ndata: [DONE]\n\n";
            for (0..3) |i| {
                const c = libc.accept(fd, null, null);
                if (c < 0) return;
                var buf: [16384]u8 = undefined;
                var got: usize = 0;
                while (true) {
                    var pfd = [1]libc.pollfd{.{ .fd = c, .events = libc.POLL.IN, .revents = 0 }};
                    if (libc.poll(&pfd, 1, 200) <= 0) break;
                    const n = libc.read(c, buf[got..].ptr, buf.len - got);
                    if (n <= 0) break;
                    got += @intCast(n);
                }
                s.seen[i] = std.mem.indexOf(u8, buf[0..got], "zinc_tools") != null;
                const resp = if (i == 0) err else ok;
                _ = libc.write(c, resp.ptr, resp.len);
                _ = libc.close(c);
            }
        }
    };
    var srv: Srv = .{};
    const th = try std.Thread.spawn(.{}, Srv.run, .{ &srv, lfd });
    defer th.join();
    const T = struct {
        fn no(_: *anyopaque) bool {
            return false;
        }
        fn put(_: *anyopaque, _: []const u8) anyerror!void {}
    };
    var dummy: u8 = 0;
    var c = Convo.init(gpa);
    defer c.deinit();
    try c.add(.{ .role = .user, .content = "hi" });
    var r: Remote = .{ .gpa = gpa, .port = std.mem.bigToNative(u16, addr.port), .ctx_warned = true };
    const sink: turn.Sink = .{ .ctx = &dummy, .thinking = T.put, .text = T.put, .stop = T.no };
    const r1 = try r.reply(&c, sink);
    gpa.free(r1.text);
    gpa.free(r1.reasoning);
    try std.testing.expect(r.tools); // back on for the next turn
    const r2 = try r.reply(&c, sink);
    gpa.free(r2.text);
    gpa.free(r2.reasoning);
    try std.testing.expect(srv.seen[0] and !srv.seen[1] and srv.seen[2]);
}

test "a stream that closes before any response says closed, not refused" {
    const gpa = std.testing.allocator;
    var fds: [2]libc.fd_t = undefined;
    try std.testing.expectEqual(0, libc.socketpair(libc.AF.UNIX, libc.SOCK.STREAM, 0, &fds));
    defer _ = libc.close(fds[0]);
    _ = libc.close(fds[1]);
    const T = struct {
        fn no(_: *anyopaque) bool {
            return false;
        }
        fn put(_: *anyopaque, _: []const u8) anyerror!void {}
    };
    var dummy: u8 = 0;
    var r: Remote = .{ .gpa = gpa, .port = 1 };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var s: Stream = .{ .r = &r, .sink = .{ .ctx = &dummy, .thinking = T.put, .text = T.put, .stop = T.no }, .a = arena.allocator(), .ev = .init(gpa) };
    defer s.ev.deinit();
    defer s.out.deinit(gpa);
    try std.testing.expectError(error.Server, s.run(fds[0]));
    try std.testing.expect(std.mem.indexOf(u8, r.err_msg, "went away") != null);
}

test "a reply that mentions event: zinc is still text" {
    const gpa = std.testing.allocator;
    const T = struct {
        fn no(_: *anyopaque) bool {
            return false;
        }
        fn put(_: *anyopaque, _: []const u8) anyerror!void {}
    };
    var dummy: u8 = 0;
    var r: Remote = .{ .gpa = gpa, .port = 1 };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var s: Stream = .{ .r = &r, .sink = .{ .ctx = &dummy, .thinking = T.put, .text = T.put, .stop = T.no }, .a = arena.allocator(), .ev = .init(gpa) };
    defer s.ev.deinit();
    defer s.out.deinit(gpa);
    try std.testing.expect(!try s.event("data: {\"choices\":[{\"delta\":{\"content\":\"say event: zinc\"}}]}"));
    try std.testing.expectEqualStrings("say event: zinc", s.out.items);
    try std.testing.expect(Stream.isZincEvent("event: zinc\ndata: {}"));
    try std.testing.expect(!Stream.isZincEvent("data: event: zinc"));
}

test "remote: reading ahead never holds the chat, though nobody at the other end takes a byte" {
    const lfd = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
    defer _ = libc.close(lfd);
    var addr: libc.sockaddr.in = .{ .family = libc.AF.INET, .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    try std.testing.expectEqual(@as(c_int, 0), libc.bind(lfd, @ptrCast(&addr), @sizeOf(libc.sockaddr.in)));
    try std.testing.expectEqual(@as(c_int, 0), libc.listen(lfd, 4)); // it answers the door, and that is all
    var len: libc.socklen_t = @sizeOf(libc.sockaddr.in);
    _ = libc.getsockname(lfd, @ptrCast(&addr), &len);
    var r: Remote = .{ .gpa = std.testing.allocator, .port = std.mem.bigToNative(u16, addr.port) };
    var c = Convo.init(std.testing.allocator);
    defer c.deinit();
    const long = try std.testing.allocator.alloc(u8, 16 << 20); // more than the sockets between them hold
    defer std.testing.allocator.free(long);
    @memset(long, 'x');
    try c.add(.{ .role = .user, .content = long });
    const now = @import("term.zig").nowMs;
    const t0 = now();
    try r.early(&c);
    try std.testing.expect(r.ahead != null);
    try r.early(&c); // one at a time
    r.settle(0, null);
    try std.testing.expect(r.ahead == null and now() - t0 < 5000);
    try r.typed(&c, long); // nor the text being written: Enter and a change end it at once
    try std.testing.expect(r.writing != null);
    r.hushTyped();
    try std.testing.expect(r.writing == null and now() - t0 < 5000);
    try std.testing.expectEqual(@as(usize, 1), c.msgs.items.len);
}

test "remote: reading ahead ends at once while it waits for a reply that does not come" {
    const lfd = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
    defer _ = libc.close(lfd);
    var addr: libc.sockaddr.in = .{ .family = libc.AF.INET, .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    try std.testing.expectEqual(@as(c_int, 0), libc.bind(lfd, @ptrCast(&addr), @sizeOf(libc.sockaddr.in)));
    try std.testing.expectEqual(@as(c_int, 0), libc.listen(lfd, 4));
    var len: libc.socklen_t = @sizeOf(libc.sockaddr.in);
    _ = libc.getsockname(lfd, @ptrCast(&addr), &len);
    var r: Remote = .{ .gpa = std.testing.allocator, .port = std.mem.bigToNative(u16, addr.port) };
    var c = Convo.init(std.testing.allocator);
    defer c.deinit();
    try c.add(.{ .role = .user, .content = "hi" });
    try r.early(&c); // the request is small: it goes out whole, and the thread waits in recv
    try std.testing.io.sleep(.fromMilliseconds(300), .awake);
    const t0 = @import("term.zig").nowMs();
    r.settle(0, null);
    try std.testing.expect(r.ahead == null and @import("term.zig").nowMs() - t0 < 5000);
}
