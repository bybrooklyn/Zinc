//! Headless mode's output (harness-only, never on /v1 turns): `zn chat -p` with
//! --output-format text|json|stream-json. Text and json print only the final answer on
//! stdout (json as one object); stream-json writes one event per line as the turn runs:
//! reasoning and content deltas, tool calls, tool results, and a final usage line. A
//! deadline (--timeout) turns into a non-zero exit; see chat.zig's driveHeadless.
const std = @import("std");
const loop = @import("../../agent_tools/loop.zig");
const turn = @import("turn.zig");
const text_mod = @import("screen/text.zig");
const shutdown = @import("../../operating_systems/shutdown.zig");
const agent_turn = @import("agent_turn.zig");
const tools_mod = @import("../../agent_tools/tools.zig");
const vocab_zig = @import("../../engine/text_generation/answer_format/grammar_vocab.zig");
const config = @import("../../config.zig");
const tools_settings = @import("../../agent_tools/permissions/settings.zig");

pub const Format = enum { text, json, stream_json };

pub fn parseFormat(s: []const u8) ?Format {
    if (std.mem.eql(u8, s, "text")) return .text;
    if (std.mem.eql(u8, s, "json")) return .json;
    if (std.mem.eql(u8, s, "stream-json")) return .stream_json;
    return null;
}

/// The deadline for a headless run, from --timeout SEC (0: none). `now` is a monotonic
/// timestamp in nanoseconds (std.Io.Timestamp.now(io, .awake)).
pub const Deadline = struct {
    end_ns: ?i64 = null,

    pub fn init(io: std.Io, timeout_s: f64) Deadline {
        if (!(timeout_s > 0)) return .{};
        const now: i64 = @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds);
        const add: i64 = @intFromFloat(@min(timeout_s * 1e9, 9.0e18));
        return .{ .end_ns = now +| add };
    }

    pub fn expired(d: Deadline, io: std.Io) bool {
        const end = d.end_ns orelse return false;
        return std.Io.Timestamp.now(io, .awake).nanoseconds >= end;
    }
};

/// The time limit, and a signal, as a chat's stop.
pub const ChatStop = struct {
    h: *Headless,
    d: Deadline,
    io: std.Io,
    time: ?*const @import("time_left.zig").Time = null, // the chat's
    thinks: bool = false, // the reply's last piece was thinking

    pub fn over(ctx: *anyopaque) bool {
        const s: *ChatStop = @ptrCast(@alignCast(ctx));
        if (s.time) |t| if (s.thinks and t.asks and !t.last and t.closing(s.io)) return true; // (it is asked for its answer then)
        return s.d.expired(s.io) or shutdown.requested();
    }
};

/// Why a headless run ended the way it did, for the exit code (0 final answer,
/// non-zero error/timeout; chat.zig maps it).
pub const Outcome = enum { ok, error_reply, timeout, truncated };

/// The final numbers: the last generation's stats, as JSON usage fields.
pub const Usage = struct {
    prompt: usize = 0,
    reused: usize = 0,
    tokens: usize = 0,
    prefill_ns: u64 = 0,
    decode_ns: u64 = 0,
    truncated: bool = false,
};

/// The same of all replies of the run together: `prompt_tokens` holds the cached ones and those written to the cache.
pub const Total = struct { prompt_tokens: u64 = 0, cached_tokens: u64 = 0, cache_write_tokens: u64 = 0, completion_tokens: u64 = 0, replies: u64 = 0 };

/// Rendering a headless reply. `text` is the plain one-shot display (chat.zig's
/// Display); here only the JSON shapes live, plus the stream-json event sink.
pub const Headless = struct {
    fmt: Format,
    out: *std.Io.Writer,
    gpa: std.mem.Allocator,
    /// the last sink event's error line, for the stderr note on failure
    err_msg: []const u8 = "",
    /// names of tool calls refused this run (approval needed / tainted gate)
    refused: std.ArrayList([]const u8) = .empty,
    /// (from a chat with a project: commands and files, their text kept here)
    names: ?std.mem.Allocator = null,
    whys: std.ArrayList([]const u8) = .empty, // of each
    /// Who answered, "provider/model" ("zinc": its own), and what all of it cost in dollars; null: nobody knows.
    model: []const u8 = "zinc",
    cost: ?f64 = 0,
    total: ?Total = null,
    chat: ?[]const u8 = null, // its id, for --resume

    /// stream-json: like text, but each delta and tool step is one JSON line.
    pub fn sink(h: *Headless) loop.Sink {
        return .{ .ctx = h, .f = onEvent, .can_ask = false }; // headless: nobody can approve
    }

    /// The same events from a chat with a project (coder.zig): its replies and tool steps.
    /// `stop` is the time limit's; the other formats print the answer whole at the end.
    pub fn chatSink(d: *ChatStop) turn.Sink {
        const F = struct {
            fn of(ctx: *anyopaque) *Headless {
                return @as(*ChatStop, @ptrCast(@alignCast(ctx))).h;
            }
            fn thinking(ctx: *anyopaque, s: []const u8) !void {
                if (s.len > 0) @as(*ChatStop, @ptrCast(@alignCast(ctx))).thinks = true;
                if (s.len > 0 and of(ctx).fmt == .stream_json) try of(ctx).line(.{ .type = "reasoning_delta", .text = s });
            }
            fn text(ctx: *anyopaque, s: []const u8) !void {
                if (s.len > 0) @as(*ChatStop, @ptrCast(@alignCast(ctx))).thinks = false;
                if (of(ctx).fmt == .stream_json) try of(ctx).line(.{ .type = "text_delta", .text = s });
            }
            fn denied(ctx: *anyopaque, what: []const u8, why: []const u8) !void {
                const x = of(ctx);
                try x.whys.ensureUnusedCapacity(x.gpa, 1);
                try x.refused.append(x.gpa, try x.names.?.dupe(u8, what));
                x.whys.appendAssumeCapacity(try x.names.?.dupe(u8, why));
            }
            fn again(ctx: *anyopaque, s: []const u8) !void {
                if (of(ctx).fmt == .stream_json) try of(ctx).line(.{ .type = "again", .text = s });
            }
            fn tool(ctx: *anyopaque, call: []const u8, sum: []const u8, preview: []const u8, ok: bool, ms: i64) !void {
                const x = of(ctx);
                if (x.fmt != .stream_json) return;
                var ar: std.heap.ArenaAllocator = .init(x.gpa);
                defer ar.deinit();
                const C = struct { name: []const u8 = "tool", arguments: []const u8 = "" };
                const c = std.json.parseFromSliceLeaky(C, ar.allocator(), call, .{ .ignore_unknown_fields = true }) catch C{};
                try x.line(.{ .type = "tool_result", .name = c.name, .arguments = c.arguments, .ok = ok, .summary = sum, .preview = preview, .ms = @intCast(@max(ms, 0)) });
            }
        };
        return .{ .ctx = d, .thinking = F.thinking, .text = F.text, .stop = ChatStop.over, .tool = F.tool, .again = F.again, .denied = if (d.h.names != null) F.denied else null };
    }

    fn onEvent(ctx: *anyopaque, ev: loop.Event) anyerror!void {
        const h: *Headless = @ptrCast(@alignCast(ctx));
        if (ev == .step) {
            const s = ev.step;
            if (!s.ok) _ = collectRefused(h, s.name, s.summary);
        }
        if (h.fmt != .stream_json) return; // text/json: the final answer is printed whole
        switch (ev) {
            .reasoning => |s| try h.line(.{ .type = "reasoning_delta", .text = s }),
            .content => |s| try h.line(.{ .type = "text_delta", .text = s }),
            .zinc => |z| try h.zinc(z),
            .client_call => |c| try h.line(.{ .type = "tool_call", .name = c.name, .arguments = c.arguments }),
            .step => |s| try h.line(.{ .type = "tool_result", .name = s.name, .ok = s.ok, .summary = s.summary, .preview = s.preview, .ms = s.ms }),
            .round_start, .round_end, .answer_now, .zinc_progress, .reading, .writing => {},
        }
    }

    const Ev = struct {
        type: []const u8,
        text: ?[]const u8 = null,
        name: ?[]const u8 = null,
        arguments: ?[]const u8 = null,
        ok: ?bool = null,
        summary: ?[]const u8 = null,
        preview: ?[]const u8 = null,
        ms: ?u64 = null,
        usage: ?Usage = null,
        outcome: ?[]const u8 = null,
        model: ?[]const u8 = null,
        total: ?Total = null,
        conversation_id: ?[]const u8 = null,
        cost: ?f64 = null, // (left out where nobody knows it)
        refused: ?[]const []const u8 = null,
    };

    fn line(h: *Headless, ev_in: Ev) !void {
        // binary tool output must stay a JSON string (not an array of numbers)
        var ar = std.heap.ArenaAllocator.init(h.gpa);
        defer ar.deinit();
        var ev = ev_in;
        inline for (.{ "text", "name", "arguments", "summary", "preview" }) |f| if (@field(ev, f)) |v| {
            @field(ev, f) = try text_mod.utf8Clean(ar.allocator(), v);
        };
        const s = try std.json.Stringify.valueAlloc(h.gpa, ev, .{ .emit_null_optional_fields = false });
        defer h.gpa.free(s);
        try h.out.writeAll(s);
        try h.out.writeAll("\n");
        try h.out.flush();
    }

    /// A zinc tool event (tool_start/tool_end/tool_approval) as its own stream-json line.
    pub fn zinc(h: *Headless, z: []const u8) !void {
        // tool_start/tool_end already arrive verbatim; approvals are surfaced as errors
        // in headless mode (nobody can answer), which the caller turns into an exit code.
        // the event's own type, the first field: a tool argument that says "tool_approval" is not one
        if (std.mem.startsWith(u8, z, "{\"type\":\"tool_approval\"")) {
            // unreachable in auto mode with can_ask=false (the loop refuses the call
            // itself); kept so a future askable sink surfaces it instead of hanging
            h.err_msg = "a tool call needs approval; headless mode cannot ask";
            return error.ToolApproval;
        }
        const kind = if (std.mem.startsWith(u8, z, "{\"type\":\"tool_start\"")) "tool_call" else if (std.mem.startsWith(u8, z, "{\"type\":\"context_full\"")) "context_full" else if (std.mem.startsWith(u8, z, "{\"type\":\"looped\"")) "looped" else "tool_result";
        try h.out.writeAll("{\"type\":\"");
        try h.out.writeAll(kind);
        try h.out.writeAll("\",\"zinc\":");
        try h.out.writeAll(z);
        try h.out.writeAll("}\n");
        try h.out.flush();
    }

    /// The final line of a stream-json run; also the whole --output-format json object.
    pub fn finish(h: *Headless, text: []const u8, reasoning: []const u8, u: Usage, outcome: Outcome) !void {
        switch (h.fmt) {
            .text => {},
            .stream_json => try h.line(.{ .type = "final", .text = text, .model = h.model, .cost = h.cost, .total = h.total, .conversation_id = h.chat, .usage = u, .outcome = @tagName(outcome), .refused = h.refused.items }),
            .json => {
                const doc = .{
                    .answer = text,
                    .reasoning = reasoning,
                    .model = h.model,
                    .cost = h.cost,
                    .total = h.total,
                    .conversation_id = h.chat,
                    .usage = .{ .prompt_tokens = u.prompt, .cached_tokens = u.reused, .completion_tokens = u.tokens, .total_tokens = u.prompt + u.tokens },
                    .truncated = u.truncated,
                    .outcome = @tagName(outcome),
                    .refused = h.refused.items,
                };
                const s = try std.json.Stringify.valueAlloc(h.gpa, doc, .{});
                defer h.gpa.free(s);
                try h.out.writeAll(s);
                try h.out.writeAll("\n");
                try h.out.flush();
            },
        }
    }

    /// One stderr line naming refused calls; silent when none (exit code is 0, D5a).
    pub fn noteRefused(h: *Headless, w: *std.Io.Writer) !void {
        if (h.refused.items.len == 0) return;
        try w.print("zinc: {d} tool call(s) were refused (nobody can approve in -p): ", .{h.refused.items.len});
        for (h.refused.items, 0..) |n, i| {
            if (i > 0) try w.writeAll(", ");
            try w.print("{f}", .{text_mod.safe(n)});
        }
        try w.writeAll(". --allowed-tools pre-approves tools; MCP calls after AGENTS.md or web content, and pages of sites nobody named after web content, still need approval.\n");
        try w.flush();
    }
};

/// Collect a refused step: a failed step whose summary is an approval/gate refusal.
pub fn collectRefused(h: *Headless, name: []const u8, summary: []const u8) bool {
    if (!std.mem.startsWith(u8, summary, "Needs approval") and !std.mem.startsWith(u8, summary, "Blocked")) return false;
    h.refused.append(h.gpa, name) catch return false;
    return true;
}

/// Split `--allowed-tools a,b` (commas and spaces separate; "" is the empty list).
pub fn allowedList(a: std.mem.Allocator, spec: ?[]const u8) !?[][]const u8 {
    const s = spec orelse return null;
    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, s, ", \t");
    while (it.next()) |t| if (t.len > 0) try list.append(a, t);
    return list.items;
}

/// The saved tools switch and approval mode, as `zn serve` loads them: -p honours them
/// (a saved "manual" denies what nobody can approve; a saved off offers no tools).
/// Returns the switch; the mode is read through tools_settings.get().
pub fn useSavedTools(io: std.Io, home: []const u8) bool {
    const api = @import("../../server/api/settings/settings_api.zig");
    api.loadTools(io, home);
    tools_settings.source = api.toolSettings;
    return tools_settings.get().enabled;
}

pub const ToolsPlan = struct { on: bool, note: ?[]const u8 = null };

/// What -p does with the saved tools switch and mode: --no-tools wins; --allowed-tools names
/// the tools this command line approves even when the saved switch is off; otherwise the
/// saved setting rules, and says so on stderr when it takes something away.
pub fn toolsPlan(enabled: bool, mode: tools_settings.Mode, no_tools: bool, allowed_given: bool) ToolsPlan {
    if (no_tools) return .{ .on = false };
    if (!enabled) {
        if (allowed_given) return .{ .on = true };
        return .{ .on = false, .note = "zinc: tools are off in the saved settings, so -p runs without them; turn them on in the Settings page of `zn serve`, or name tools with --allowed-tools" };
    }
    if (mode == .manual and !allowed_given)
        return .{ .on = true, .note = "zinc: the saved tool mode asks before non-free calls and -p cannot ask, so those are refused; --allowed-tools NAME pre-approves tools, or set the mode to auto in the Settings page" };
    return .{ .on = true };
}

/// One headless task (chat.zig's driveHeadless calls this): the message goes in as a
/// user turn, the agent loop runs it with zn's tools, and the reply is rendered in the
/// chosen --output-format. Exit 0 on a final answer, non-zero on error/timeout.
pub fn run(x: anytype, c: anytype, eng: *turn.Engine) !u8 {
    const a = x.arena;
    const io = x.io;
    const gpa = x.gpa;
    const deadline = Deadline.init(io, x.o.timeout_s);
    const allowed = try allowedList(a, x.o.allowed_tools);
    const plan = toolsPlan(useSavedTools(io, x.home), tools_settings.get().mode, x.o.no_tools, allowed != null);
    if (plan.note) |n| { // best effort: the run does not depend on stderr
        x.stderr.print("{s}\n", .{n}) catch {};
        x.stderr.flush() catch {};
    }
    const tools_on = plan.on;
    // the built-ins (and the user's MCP servers), as serve registers them
    const data = try std.fmt.allocPrint(a, "{s}/{s}", .{ x.home, config.dataDirName(io, x.home) });
    var store: tools_mod.files.Store = .{ .root = data, .io = io };
    const search_keys: @import("../other_ai_providers/sign_in/keys.zig").Keys = try .of(a, io, data);
    const search: tools_mod.engines.Config = .{ .file = try std.fmt.allocPrint(a, "{s}/search.json", .{data}), .keys = search_keys.forSearch() };
    var reg: tools_mod.tool.Registry = .{ .gpa = gpa };
    defer reg.deinit();
    if (tools_on) try tools_mod.builtins.addAll(&reg);
    var mcps: ?tools_mod.builtins.mcp.Manager = null;
    defer if (mcps) |*m| m.deinit();
    if (tools_on) {
        const mcp = tools_mod.builtins.mcp;
        const cfgs = try mcp.config.load(a, io, try std.fmt.allocPrint(a, "{s}/mcp.json", .{data}));
        if (cfgs.len > 0) {
            mcps = try mcp.Manager.init(gpa, io, cfgs);
            try tools_mod.builtins.addMcp(&reg, a, &mcps.?);
        }
    }
    // the grammar trie for tool calls, built once; null: a fresh one per step
    var gv: ?vocab_zig.Vocab = null;
    if (reg.list.items.len > 0) gv = vocab_zig.Vocab.init(gpa, eng.tok, eng.session.model.cfg.vocab_size) catch null;
    defer if (gv) |*v| v.deinit();

    // the message run() already assembled: -p - arrives here as the piped stdin text
    // (chat.zig skips its own stdin read for "-"), and -p TEXT with piped stdin has
    // both joined. Only a bare "-" reaching here means stdin was never read.
    var message: []const u8 = x.message;
    if (std.mem.eql(u8, message, "-")) { // fallback: the prompt is all of stdin
        var buf: [4096]u8 = undefined;
        var r = std.Io.File.stdin().reader(io, &buf);
        message = try r.interface.allocRemaining(a, .limited(64 << 20));
    }
    const msg = std.mem.trim(u8, message, " \t\r\n");
    if (msg.len == 0) {
        try x.stderr.writeAll("zinc: an empty message\n");
        return @backingInt(config.ExitCode.usage);
    }
    const root: []const u8 = if (c.coder) |k| k.project.root else x.o.cwd orelse ".";
    if (@import("slash_commands/feedback.zig").isSendMsg(msg)) { // -p has no terminal to ask in: never filed, the link is printed
        @import("slash_commands/feedback.zig").sendDraft(c, a) catch |e| {
            try x.stderr.print("zinc: /feedback send: {s}\n", .{@errorName(e)});
            try x.stderr.flush();
            return 1;
        };
        return 0;
    }
    const fb = @import("slash_commands/feedback.zig").expand(a, msg) catch |e| {
        try x.stderr.print("zinc: /feedback: {s}\n", .{@errorName(e)});
        try x.stderr.flush();
        return 1;
    };
    const recon = @import("slash_commands/recon.zig").expand(a, io, root, msg) catch |e| {
        try x.stderr.print("zinc: /recon: git could not be read ({s})\n", .{@errorName(e)});
        try x.stderr.flush();
        return 1;
    };
    try c.addUser(fb orelse recon orelse msg, false, false);

    var agent: agent_turn.Agent = .{
        .gpa = gpa,
        .io = io,
        .eng = eng,
        .reg = &reg,
        .conversation = c.conv_id,
        .allowed = allowed,
        .project_instructions = @import("extensions/instructions.zig").fromProject(c.instructions.labels), // the repo's files, not the user's own
        .tenv = .{ .io = io, .store = &store, .search = search },
        .grammar_vocab = if (gv) |*v| v else null,
    };
    // the deadline as the generation's stop hook (checked between tokens)
    const StopCtx = struct {
        d: Deadline,
        io: std.Io,
        fn f(ctx: *anyopaque) bool {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            return s.d.expired(s.io);
        }
    };
    var stop_ctx: StopCtx = .{ .d = deadline, .io = io };
    agent.stop_requested = StopCtx.f;
    agent.stop_ctx = &stop_ctx;

    var hl: Headless = .{ .fmt = x.o.out_format, .out = x.stdout, .gpa = gpa };
    defer hl.refused.deinit(gpa);
    c.headless_refused = &hl;
    defer c.headless_refused = null;
    // text still streams through the display; json/stream-json go through the sink only
    const sink: loop.Sink = if (x.o.out_format == .text) .{ .ctx = c, .f = textSink, .can_ask = false } else hl.sink();
    if (x.o.out_format == .text) c.disp.begin();
    var failed_oc: ?Outcome = null;
    var disp_ended = false;
    const outcome = agent.runMax(&c.convo, sink, x.o.max_turns) catch |e| blk: {
        if (x.o.out_format == .text) {
            c.disp.end() catch {};
            disp_ended = true;
        }
        const oc: Outcome = if (deadline.expired(io)) .timeout else .error_reply;
        failed_oc = oc;
        x.stderr.print("zinc: {s}{f}\n", .{ @errorName(e), text_mod.safe(if (hl.err_msg.len > 0) hl.err_msg else "") }) catch {};
        x.stderr.flush() catch {};
        break :blk loop.Outcome{ .arena = .init(gpa) };
    };
    var o = outcome;
    defer o.deinit();
    if (x.o.out_format == .text and !disp_ended) c.disp.end() catch {};
    const timed_out = deadline.expired(io);
    const oc: Outcome = failed_oc orelse if (timed_out) .timeout else if (o.truncated) .truncated else .ok;
    // the reply joins the conversation (and the store, as a saved chat does); a failed run adds none
    if (failed_oc == null) {
        try c.convo.add(.{ .role = .assistant, .content = o.content, .reasoning = o.reasoning });
        try c.persist();
    }
    if (hl.refused.items.len > 0) hl.noteRefused(x.stderr) catch {}; // best effort: the answer below still goes out
    const usage = Usage{ .prompt = agent.last.prompt, .reused = agent.last.reused, .tokens = agent.last.tokens, .prefill_ns = agent.last.prefill_ns, .decode_ns = agent.last.decode_ns, .truncated = oc == .truncated };
    if (x.o.out_format != .text) {
        try hl.finish(try text_mod.utf8Clean(a, o.content), try text_mod.utf8Clean(a, o.reasoning), usage, oc);
    }
    return if (oc == .ok) 0 else 1;
}

/// Text format: the reply through the chat's own display (markdown, thinking aside).
fn textSink(ctx: *anyopaque, ev: loop.Event) anyerror!void {
    const c: *@import("repl.zig").Chat = @ptrCast(@alignCast(ctx));
    switch (ev) {
        .reasoning => |s| try c.disp.sink().thinking(c.disp.sink().ctx, s),
        .content => |s| try c.disp.sink().text(c.disp.sink().ctx, s),
        .step => |s| {
            if (c.headless_refused) |h| {
                if (!s.ok) _ = collectRefused(h, s.name, s.summary);
            }
        },
        .zinc, .client_call, .round_start, .round_end, .answer_now, .zinc_progress, .reading, .writing => {}, // tool chatter belongs on stderr; the status line covers it
    }
}

test {
    _ = @import("headless_test.zig");
}
