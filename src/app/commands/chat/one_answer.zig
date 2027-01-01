//! `-p`: one answer without a chat.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const config = @import("../../../config.zig");
const running = @import("../server/running.zig");
const instructions_zig = @import("../../terminal_chat/extensions/instructions.zig");
const headless_zig = @import("../../terminal_chat/headless.zig");
const hc = @import("../server/hclient.zig");
const coder_zig = @import("../../terminal_chat/coding/coder.zig");
const text_mod = @import("../../terminal_chat/screen/text.zig");
const chat_zig = @import("chat.zig");
const chat_context = @import("chat_context.zig");
pub const run = chat_zig.run;
pub const Ctx = chat_context.Ctx;
const whyNot = chat_zig.whyNot;
const remoteRefused = chat_zig.remoteRefused;
const remoteIgnored = chat_zig.remoteIgnored;

/// `zn chat -p` against a running server: one harness turn (the conversations
/// API classifies as harness in server/api/agent/turn_mode.zig, so the server adds its
/// prompt, tools and guard exactly as for a local -p) in the chosen
/// --output-format. The local project instructions fold into the turn's
/// settings.instructions (same harness-only place the web UI puts them). The
/// server's own tool approval mode decides; --allowed-tools and --max-turns are
/// refused for a remote turn.
pub fn remoteHeadless(x: Ctx, t: running.Target) !u8 {
    defer x.stderr.flush() catch {};
    var k: coder_zig.Coder = undefined;
    if (!x.o.no_tools and try x.openProject(&k)) {
        defer k.deinit();
        return projectHeadless(x, t, &k, true);
    }
    const a = x.arena;
    const io = x.io;
    const deadline = headless_zig.Deadline.init(io, x.o.timeout_s);
    // the local instructions, loaded exactly as a local -p loads them;
    // --system prepends to them below
    var instructions: []const u8 = "";
    var from_project = false; // the repo's files (not only the user's own): the turn starts tainted
    {
        const cwd = x.o.cwd orelse blk: {
            var buf: [4096]u8 = undefined;
            _ = libc.getcwd(&buf, buf.len) orelse break :blk x.home;
            break :blk try a.dupe(u8, std.mem.sliceTo(&buf, 0));
        };
        const got = try instructions_zig.load(a, io, config.userHome(x.home), cwd);
        instructions = got.text;
        from_project = instructions_zig.fromProject(got.labels);
    }
    const msg = try x.task();
    if (msg.len == 0) {
        try x.stderr.writeAll(Ctx.no_task);
        return @backingInt(config.ExitCode.usage);
    }
    if (remoteRefused(x.o)) |flag| {
        try x.stderr.print("zinc: the running server cannot apply {s} to a -p turn (it would offer every tool); add --local to run it in this process\n", .{flag});
        try x.stderr.flush();
        return @backingInt(config.ExitCode.usage);
    }
    var ign_buf: [160]u8 = undefined;
    const ign = remoteIgnored(x.o, &ign_buf);
    if (ign.len > 0) try x.stderr.print("zinc: the running server ignores {s} for -p; add --local to run them in this process\n", .{ign});
    // a fresh conversation just for this task (stored server-side, as chat does)
    const created = hc.fetch(a, "POST", t.port, "/zinc/conversations", t.key, "{}", 10) catch |e| {
        try x.stderr.print("zinc: the server refused a new chat: {s}\n", .{@errorName(e)});
        return 1;
    };
    if (created.status == 401) {
        try x.stderr.writeAll("zinc: the server refused: Unauthorized (set ZINC_API_KEY)\n");
        return 1;
    }
    if (created.status != 200) {
        try x.stderr.print("zinc: the server refused a new chat (status {d})\n", .{created.status});
        return 1;
    }
    const cid = blk: {
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, created.body, .{}) catch break :blk null;
        if (v != .object) break :blk null;
        const idv = v.object.get("id") orelse break :blk null;
        break :blk if (idv == .string) idv.string else null;
    } orelse {
        try x.stderr.writeAll("zinc: the server's answer named no chat\n");
        return 1;
    };
    // the turn's settings: the user's flags, the local instructions folded in,
    // tools gated by --no-tools (the server's saved settings still apply)
    var settings: std.json.ObjectMap = .empty;
    if (instructions.len > 0) try settings.put(a, "instructions", .{ .string = instructions });
    if (from_project) try settings.put(a, "project_instructions", .{ .bool = true });
    if (x.o.no_tools) try settings.put(a, "tools", .{ .bool = false });
    if (x.o.system) |s| try settings.put(a, "instructions", .{ .string = try std.fmt.allocPrint(a, "{s}\n\n{s}", .{ s, instructions }) });
    if (x.o.think) |th| {
        // --think maps to the server's thinking names (auto/off/low/medium/high/xhigh)
        const levels = @import("../../../engine/text_generation/thinking/think_level.zig");
        const lv = levels.parse(th) orelse {
            try x.stderr.print("zinc: --think: {s}\n", .{th});
            return @backingInt(config.ExitCode.usage);
        };
        try settings.put(a, "thinking", .{ .string = levels.setting(lv) });
    }
    // stream the turn, rendering in the chosen format; the deadline stops the
    // request by hanging up (the server ends the turn, keeps the partial reply)
    var hl: headless_zig.Headless = .{ .fmt = x.o.out_format, .out = x.stdout, .gpa = x.gpa };
    defer hl.refused.deinit(x.gpa);
    var acc: RemoteAcc = .{ .hl = &hl, .deadline = deadline, .io = io, .port = t.port, .key = t.key };
    defer acc.deinit();
    acc.a = acc.arena_state.allocator();
    const body = blk: {
        var outer: std.json.ObjectMap = .empty;
        try outer.put(a, "content", .{ .string = msg });
        try outer.put(a, "settings", .{ .object = settings });
        break :blk try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = outer }, .{});
    };
    const path = try std.fmt.allocPrint(a, "/zinc/conversations/{s}/messages", .{cid});
    const fd = hc.connect(t.port, 600) orelse {
        try x.stderr.writeAll("zinc: the server stopped answering\n");
        return 1;
    };
    defer _ = libc.close(fd);
    try hc.send(a, fd, "POST", t.port, path, t.key, body);
    acc.run(fd) catch |e| {
        if (deadline.expired(io)) {
            const usage = headless_zig.Usage{ .prompt = acc.prompt, .reused = acc.reused, .tokens = acc.tokens };
            if (hl.refused.items.len > 0) try hl.noteRefused(x.stderr);
            if (x.o.out_format != .text) try hl.finish(acc.text.items, acc.reasoning.items, usage, .timeout) else try printAnswer(x.stdout, acc.text.items);
            try x.stderr.writeAll("zinc: stopped at --timeout\n");
            return 1;
        }
        try x.stderr.print("zinc: {s}\n", .{if (acc.err_msg.len > 0) acc.err_msg else @errorName(e)});
        // json / stream-json callers still get their final object
        if (x.o.out_format != .text) try hl.finish(acc.text.items, acc.reasoning.items, .{ .prompt = acc.prompt, .reused = acc.reused, .tokens = acc.tokens }, .error_reply) else try printAnswer(x.stdout, acc.text.items);
        return 1;
    };
    const oc: headless_zig.Outcome = if (deadline.expired(io)) .timeout else if (acc.truncated) .truncated else if (acc.failed) .error_reply else .ok;
    const usage = headless_zig.Usage{ .prompt = acc.prompt, .reused = acc.reused, .tokens = acc.tokens, .prefill_ns = acc.prefill_ns, .decode_ns = acc.decode_ns, .truncated = oc == .truncated };
    if (hl.refused.items.len > 0) try hl.noteRefused(x.stderr);
    if (acc.err_msg.len > 0) try x.stderr.print("zinc: {s}\n", .{acc.err_msg});
    if (x.o.out_format != .text) try hl.finish(acc.text.items, acc.reasoning.items, usage, oc) else try printAnswer(x.stdout, acc.text.items);
    return if (oc == .ok) 0 else 1;
}

/// -p in a project: the chat's own loop with the terminal's tools (coder.zig) on the
/// running server, in -p's output formats. Nobody can be asked, so Manual changes nothing.
pub fn projectHeadless(x: Ctx, t: running.Target, k: *coder_zig.Coder, server_up: bool) !u8 {
    defer x.stderr.flush() catch {};
    const msg = try x.task();
    if (msg.len == 0) {
        try x.stderr.writeAll(Ctx.no_task);
        return @backingInt(config.ExitCode.usage);
    }
    if (try headless_zig.allowedList(x.arena, x.o.allowed_tools)) |l| {
        if (@import("../../terminal_chat/permissions/only.zig").unknown(k, l)) |n| {
            try x.stderr.print("zinc: --allowed-tools: no tool {s}. There are:", .{n});
            for (coder_zig.taken) |t_| try x.stderr.print(" {s}", .{t_});
            try x.stderr.writeAll(", and mcp__SERVER__NAME\n");
            return @backingInt(config.ExitCode.usage);
        }
        k.only = if (x.o.helper == null) l else try std.mem.concat(x.arena, []const u8, &.{ l, &.{"advice"} });
        k.mode = .auto; // who names a tool there allows it
    }
    if (x.o.no_tools) k.only = &.{};
    var r = x.link(t, server_up, k.project.root) catch |e| {
        try x.stderr.print("zinc: the server at port {d} {s}\n", .{ t.port, whyNot(e) });
        return 1;
    };
    if (r.far()) |f| try x.stderr.print("zinc: {s} from {s} answers\n", .{ f.model.label(), f.entry.name });
    if (k.whole) try x.stderr.print("zinc: {s}\n", .{coder_zig.whole_text});
    if (k.mode == .manual) try x.stderr.writeAll("zinc: Manual mode, and nobody is here to ask: it only reads. --allowed-tools a,b allows tools.\n");
    var c = x.chat(.{ .remote = &r });
    defer c.deinit();
    try x.tellRules(&c, k);
    var hl: headless_zig.Headless = .{ .fmt = x.o.out_format, .out = x.stdout, .gpa = x.gpa, .names = x.arena };
    defer hl.refused.deinit(x.gpa);
    defer hl.whys.deinit(x.gpa);
    var stop: headless_zig.ChatStop = .{ .h = &hl, .d = .init(x.io, x.o.timeout_s), .io = x.io };
    k.time = .of(stop.d.end_ns, x.o.timeout_s);
    stop.time = &k.time;
    c.to = headless_zig.Headless.chatSink(&stop);
    c.max_replies = x.o.max_turns;
    c.notify = false;
    if (try x.applyFlagSettings(&c)) |code| return code;
    try x.loadInstructions(&c);
    if (x.o.image) |path| {
        if (!try c.attach(path)) return @backingInt(config.ExitCode.usage);
    }
    try x.findHooks(&c, k); // (a guard that says no in the chat says it here too)
    if (c.hooks.offered.len > 0) try x.stderr.writeAll("zinc: this project has hooks of its own that nobody allowed, so they do not run; /hooks add in the chat lets them\n");
    try x.startHooks(&c);
    defer x.endHooks(&c, "other");
    const before = if (x.who) |w| w.spent() else 0; // (a chat that goes on has cost something)
    var failed = false;
    if (@import("../../terminal_chat/slash_commands/feedback.zig").isSendMsg(msg)) { // -p: never filed, the link is printed
        try @import("../../terminal_chat/slash_commands/feedback.zig").sendDraft(&c, x.arena);
        return 0;
    }
    const fb = try @import("../../terminal_chat/slash_commands/feedback.zig").expand(x.arena, msg);
    const own = fb orelse try @import("../../terminal_chat/slash_commands/recon.zig").expand(x.arena, x.io, k.project.root, msg);
    const sent = if (own) |expanded| c.send(expanded) else c.sendSkill(msg);
    sent catch |e| if (e == error.ReplyFailed) {
        failed = true;
    } else return e;
    const last: @import("../../terminal_chat/convo.zig").Msg = c.convo.last() orelse .{ .role = .assistant, .content = "" };
    var text = if (last.role == .assistant) last.content else "";
    const oc: headless_zig.Outcome = if (stop.d.expired(x.io)) .timeout else if (failed) .error_reply else if (c.cut or last.role != .assistant) .truncated else .ok;
    if (oc == .timeout and std.mem.trim(u8, text, " \r\n\t").len == 0) text = try @import("../../terminal_chat/time_left.zig").noAnswer(x.arena, k, x.o.timeout_s);
    const s = r.last;
    if (r.far()) |f| {
        hl.model = f.by;
        hl.cost = if (f.model.price != null) x.who.?.spent() - before else null;
    }
    if (x.who) |w| hl.total = w.all.sum();
    hl.chat = c.conv_id;
    if (x.o.out_format == .text) try printAnswer(x.stdout, text) else try hl.finish(try text_mod.utf8Clean(x.arena, text), try text_mod.utf8Clean(x.arena, last.reasoning), .{ .prompt = s.prompt, .reused = s.reused, .tokens = s.tokens, .prefill_ns = s.prefill_ns, .decode_ns = s.decode_ns, .truncated = s.truncated }, oc);
    for (hl.refused.items, hl.whys.items) |what, why| try x.stderr.print("zinc: not done: {f}. {f}\n", .{ text_mod.safe(what), text_mod.safe(why) });
    if (oc == .timeout) try x.stderr.writeAll("zinc: stopped at --timeout\n");
    var b: [24]u8 = undefined;
    if (oc == .timeout or oc == .error_reply) if (x.who) |w| if (w.spent() > 0) try x.stderr.print("zinc: it cost {s}\n", .{w.bill(&b)}); // (else it stands after the answer)
    try x.stderr.flush();
    return if (oc == .ok) 0 else 1;
}

/// --output-format text: the answer on stdout (the sink only streams for stream-json).
pub fn printAnswer(out: *std.Io.Writer, text: []const u8) !void {
    if (text.len == 0) return;
    try out.writeAll(text);
    if (text[text.len - 1] != '\n') try out.writeAll("\n");
    try out.flush();
}

/// Reading a conversations turn's SSE reply for remoteHeadless: deltas to the
/// headless sink, timings/zinc events to the usage and outcome. Hanging up on
/// the deadline ends the turn server-side (its /stop semantics: the partial
/// reply is kept); the client just stops reading.
pub const RemoteAcc = struct {
    hl: *headless_zig.Headless,
    deadline: headless_zig.Deadline,
    io: std.Io,
    arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    a: std.mem.Allocator = undefined,
    text: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    prompt: usize = 0,
    reused: usize = 0,
    tokens: usize = 0,
    prefill_ns: u64 = 0,
    decode_ns: u64 = 0,
    truncated: bool = false,
    failed: bool = false,
    err_msg: []const u8 = "",
    /// The server, for answering a tool_approval (deny: nobody here can ask).
    port: u16 = 0,
    key: ?[]const u8 = null,
    deny: *const fn (r: *RemoteAcc, id: []const u8, conv: []const u8) void = postDeny,

    /// POST /zinc/tools/approve with "deny": the server refuses the call now (the
    /// model sees why) instead of waiting out its approval timeout (10 min). A 404
    /// is a wait not registered yet (the event goes out first): try again shortly.
    fn postDeny(r: *RemoteAcc, id: []const u8, conv: []const u8) void {
        const body = std.json.Stringify.valueAlloc(r.a, .{ .conversation = conv, .id = id, .decision = "deny" }, .{}) catch return;
        for (0..40) |_| {
            const resp = hc.fetch(r.a, "POST", r.port, "/zinc/tools/approve", r.key, body, 10) catch return;
            if (resp.status != 404) return;
            @import("../../../agent_tools/permissions/approvals.zig").sleepMs(50);
        }
    }

    pub fn deinit(r: *RemoteAcc) void {
        r.text.deinit(r.a);
        r.reasoning.deinit(r.a);
        r.arena_state.deinit();
    }

    pub fn run(r: *RemoteAcc, fd: libc.fd_t) !void {
        var pending: std.ArrayList(u8) = .empty;
        defer pending.deinit(r.a);
        var buf: [8192]u8 = undefined;
        var head = false;
        var status: u16 = 0;
        while (true) {
            if (r.deadline.expired(r.io)) return error.Timeout;
            var pfd = [1]libc.pollfd{.{ .fd = fd, .events = libc.POLL.IN, .revents = 0 }};
            if (libc.poll(&pfd, 1, 100) <= 0) continue;
            const n = hc.read(fd, &buf);
            if (n <= 0) break;
            try pending.appendSlice(r.a, buf[0..@intCast(n)]);
            if (!head) {
                const at = std.mem.indexOf(u8, pending.items, "\r\n\r\n") orelse continue;
                status = hc.status(pending.items);
                if (status == 401) return error.Unauthorized;
                if (status != 200) return error.ServerRefused;
                head = true;
                pending.replaceRangeAssumeCapacity(0, at + 4, &.{});
            }
            while (std.mem.indexOf(u8, pending.items, "\n\n")) |end| {
                const done = try r.event(pending.items[0..end]);
                pending.replaceRangeAssumeCapacity(0, end + 2, &.{});
                if (done) return;
            }
        }
        if (!head) return error.ServerRefused;
        return error.StreamEnded;
    }

    pub fn event(r: *RemoteAcc, ev: []const u8) !bool {
        var lines = std.mem.splitScalar(u8, ev, '\n');
        var is_zinc = false;
        while (lines.next()) |l| {
            if (std.mem.startsWith(u8, l, "event: zinc")) is_zinc = true;
            if (std.mem.startsWith(u8, l, "data: ")) {
                const d = l[6..];
                if (std.mem.eql(u8, d, "[DONE]")) return true;
                const v = std.json.parseFromSliceLeaky(std.json.Value, r.a, d, .{}) catch continue;
                if (v != .object) continue;
                if (is_zinc) {
                    // tool_start/tool_end ride as zinc events: forward them in
                    // stream-json (the headless sink writes the line). A
                    // tool_approval (the server's manual mode, or the injection
                    // gate in any mode) nobody here can answer: deny it at once,
                    // as a local headless run refuses such a call, and go on
                    const typ = v.object.get("type") orelse .null;
                    if (typ == .string and std.mem.eql(u8, typ.string, "tool_approval")) {
                        const id = v.object.get("id") orelse .null;
                        const conv = v.object.get("conversation") orelse .null;
                        if (id == .string) r.deny(r, id.string, if (conv == .string) conv.string else "");
                        // named in `refused` and the stderr note, as a local -p does (B6)
                        const name = v.object.get("name") orelse .null;
                        if (name == .string) try r.hl.refused.append(r.hl.gpa, try r.a.dupe(u8, name.string));
                        continue;
                    }
                    if (r.hl.fmt == .stream_json) try r.hl.sink().send(.{ .zinc = d });
                    continue;
                }
                if (v.object.get("error")) |e| {
                    r.failed = true;
                    if (e == .object) if (e.object.get("message")) |m| if (m == .string) {
                        r.err_msg = m.string;
                    };
                    continue;
                }
                if (v.object.get("timings")) |t| if (t == .object) r.timings(t.object);
                const ch = v.object.get("choices") orelse continue;
                if (ch != .array or ch.array.items.len == 0 or ch.array.items[0] != .object) continue;
                const c = ch.array.items[0].object;
                if (c.get("finish_reason")) |f| if (f == .string and std.mem.eql(u8, f.string, "length")) {
                    r.truncated = true;
                };
                const delta = c.get("delta") orelse continue;
                if (delta != .object) continue;
                if (delta.object.get("reasoning_content")) |t| if (t == .string) {
                    try r.reasoning.appendSlice(r.a, t.string);
                    try r.hl.sink().send(.{ .reasoning = t.string });
                };
                if (delta.object.get("content")) |t| if (t == .string) {
                    try r.text.appendSlice(r.a, t.string);
                    if (r.hl.fmt == .stream_json) try r.hl.sink().send(.{ .content = t.string });
                };
            }
        }
        return false;
    }

    fn timings(r: *RemoteAcc, t: std.json.ObjectMap) void {
        const num = struct {
            fn f(v: ?std.json.Value) ?f64 {
                const x = v orelse return null;
                return switch (x) {
                    .float => |fl| fl,
                    .integer => |iv| @floatFromInt(iv),
                    else => null,
                };
            }
            fn asUsize(v: ?std.json.Value) usize {
                const x = f(v) orelse return 0;
                return @intFromFloat(std.math.clamp(x, 0, 1e18));
            }
        };
        const new: usize = num.asUsize(t.get("prompt_n"));
        r.reused = num.asUsize(t.get("cache_n"));
        r.prompt = new + r.reused;
        r.tokens = num.asUsize(t.get("predicted_n"));
        const pms = num.f(t.get("prompt_ms")) orelse 0;
        const dms = num.f(t.get("predicted_ms")) orelse 0;
        r.prefill_ns = @intFromFloat(std.math.clamp(pms * 1e6, 0, 1e18));
        r.decode_ns = @intFromFloat(std.math.clamp(dms * 1e6, 0, 1e18));
    }
};
