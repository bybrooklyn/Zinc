//! A tool call: which tool it is, what goes before and after it.
const std = @import("std");
pub const Project = @import("../../../../agent_tools/files/project.zig").Project;
pub const Result = @import("../../../../agent_tools/tool.zig").Result;
const tool = @import("../../../../agent_tools/tool.zig");
pub const Call = @import("../../convo.zig").Call;
pub const Sink = @import("../../turn.zig").Sink;
const ask_zig = @import("../../permissions/ask.zig");
const agent_dirs = @import("../../../../agent_tools/permissions/agent_dirs.zig");
const new_dirs = @import("../../permissions/new_dirs.zig");
const hooks_zig = @import("../../extensions/hooks.zig");
const plugins_zig = @import("../../extensions/plugins.zig");
const check = @import("../check.zig");
pub const servers = @import("../servers.zig");
const settings = @import("../../../../agent_tools/permissions/settings.zig");
const apart = @import("../../subagents/apart.zig");
const js = @import("../../../../server/api/formats/json_fast.zig");
const coder = @import("../coder.zig");
pub const Allocator = coder.Allocator;
const nobody = coder.nobody;
const Coder = coder.Coder;
const changes = coder.changes;
const couldNot = coder.couldNot;
const answerTo = @import("questions.zig").answerTo;
pub const bad = coder.bad;
pub const Answer = Coder.Answer;
const agent_file = Coder.agent_file;

/// Run one call and show it. `stop`: the model is stuck, so the exchange ends.
pub fn call(c: *Coder, a: Allocator, x: Call, sink: Sink) !Answer {
    var y = x;
    y.args = try @import("../../permissions/arg_names.zig").right(a, x.name, x.args);
    return if (c.ground) |g| g.call(c, a, y, sink) else c.callHere(a, y, sink);
}

pub fn callHere(c: *Coder, a: Allocator, x_: Call, sink: Sink) !Answer {
    var x = x_;
    if (c.held) |h| if (!h.still(c.project.io, c.project.root)) return .{ .text = "The project's folder was moved or replaced meanwhile. Nothing more is done here.", .stop = true };
    if (c.time.closing(c.project.io)) return .{ .text = try std.mem.concat(a, u8, &.{ "Not run. ", try c.time.late(a, c.project.io) }) };
    if (c.only) |l| if (!@import("../../permissions/only.zig").has(l, x.name)) {
        if (sink.denied) |f| try f(sink.ctx, x.name, "It is not among --allowed-tools.");
        return .{ .text = "This tool is not allowed in this run. Do without it, and say what you could not do." };
    };
    if (try c.before(a, &x, sink)) |no| return no;
    const h = std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, x.name), x.args);
    c.again = if (h == c.last and !std.mem.eql(u8, x.name, "background")) c.again + 1 else 1; // (waiting once more is no mistake)
    c.last = h;
    if (c.again == 3) return .{ .text = "You made this same call three times. Its result will not change: do something else, or say what is in the way." };
    if (c.again > 4) return .{ .text = "Stopped: the same call again.", .stop = true };
    if (!c.ahead and c.cache != null and !c.bare()) @import("../../../../agent_tools/undo/undo_copies.zig").readAhead(&c.project.undo); // a command may come next
    c.ahead = true;
    const t0 = std.Io.Clock.awake.now(c.project.io).nanoseconds;
    var shown = false;
    c.waited = 0;
    const was = c.sink;
    c.sink = sink;
    defer c.sink = was;
    var r = try c.run(a, x, sink, &shown);
    if (c.ground) |g| try g.rename(a, x, &r);
    if (!r.ok and r.summary.ptr == r.text.ptr) r.summary = try couldNot(a, x.name, r.summary);
    const ms: i64 = @intCast(@divTrunc(std.Io.Clock.awake.now(c.project.io).nanoseconds - t0 - c.waited, std.time.ns_per_ms));
    const json = try std.mem.concat(a, u8, &.{ "{\"name\":", try js.text(a, .{ .string = x.name }), ",\"arguments\":", try js.text(a, .{ .string = x.args }), "}" });
    if (sink.tool) |f| try f(sink.ctx, json, r.summary, if (shown) "" else r.preview, r.ok, ms);
    r.text = try c.after(a, x, r.text, r.ok, sink);
    const late = try servers.news(c, a);
    if (late.len > 0) r.text = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ r.text, if (r.text.len > 0 and r.text[r.text.len - 1] != '\n') "\n" else "", late });
    const hint = c.enough(x.name);
    if (hint.len > 0) r.text = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ r.text, if (r.text.len > 0 and r.text[r.text.len - 1] != '\n') "\n" else "", hint });
    if (!c.helper) if (c.jobs) |s| if (s.running() == 0 or s.news() != null) {
        r.text = try std.mem.concat(a, u8, &.{ r.text, try new_dirs.turn(c, a, sink) });
    };
    const more = if (c.helper) "" else try c.news(a);
    if (more.len > 0) r.text = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ r.text, if (r.text.len > 0 and r.text[r.text.len - 1] != '\n') "\n" else "", more });
    if (sink.tool_all) |f| try f(sink.ctx, r.text);
    return .{ .text = r.text, .picture = r.picture, .pics = r.pics, .step = .{ .sum = r.summary, .show = r.preview, .ok = r.ok, .ms = ms } };
}

/// Under the line, by the name that /config and Shift+Tab use too.
pub fn modeShown(c: *const Coder) []const u8 {
    const root = c.sudo.lit.load(.acquire);
    if (c.yolo) return if (root) "YOLO   sudo" else "YOLO";
    return if (c.planning) (if (root) "plan   sudo" else "plan") else if (c.mode == .manual) (if (root) "manual   sudo" else "manual") else if (root) "auto   sudo" else "auto";
}

/// The same for the user's hooks, in Claude Code's words.
/// Whether the model has run_command: there is a sandbox, and nobody left it out.
pub fn runs(c: *const Coder) bool {
    return c.cache != null and if (c.only) |l| @import("../../permissions/only.zig").has(l, "run_command") else true;
}

pub fn modeName(c: *const Coder) []const u8 {
    return if (c.yolo) "bypass" else if (c.planning) "plan" else if (c.mode == .manual) "default" else "auto";
}

/// It is not the usual one: it changes nothing, or it no longer asks about changes.
pub fn modeOdd(c: *const Coder) bool {
    return c.yolo or c.planning or (c.mode == .manual and c.always);
}

/// The call as the hooks know it: a plugin's tool is the command that it runs.
pub fn asCommand(c: *const Coder, a: Allocator, x: Call) !Call {
    const t = c.plugins.tool(x.name) orelse return x;
    const v = js.parse(a, x.args) catch return x;
    if (v != .object) return x;
    return switch (try ofPlugin(a, t, v.object)) {
        .run => |o| .{ .id = x.id, .name = "run_command", .args = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = o }, .{}) },
        .no => x, // it does not run at all
    };
}

pub fn ofPlugin(a: Allocator, t: *const plugins_zig.Tool, o: std.json.ObjectMap) !union(enum) { run: std.json.ObjectMap, no: []const u8 } {
    const cmd = switch (try plugins_zig.line(a, t, o)) {
        .cmd => |s| s,
        .no => |w| return .{ .no = w },
    };
    var q: std.json.ObjectMap = .empty;
    try q.put(a, "command", .{ .string = cmd });
    try q.put(a, "outside", .{ .bool = t.outside });
    try q.put(a, "background", .{ .bool = t.background });
    try q.put(a, "timeout", .{ .integer = @intCast(t.timeout_s) });
    return .{ .run = q };
}

/// The user's PreToolUse hooks. An answer: the call does not run. They may change a command.
pub fn before(c: *Coder, a: Allocator, x: *Call, sink: Sink) !?Answer {
    return c.vet(a, x, sink, true);
}

/// `before` for a call that the server runs. It comes while a reply streams, outside the
/// subagents' lock: `waited` is then another call's, and is left alone.
pub fn beforeTheirs(c: *Coder, a: Allocator, x: *Call, sink: Sink) !?Answer {
    x.args = try @import("../../permissions/arg_names.zig").right(a, x.name, x.args);
    return c.vet(a, x, sink, false);
}

pub fn vet(c: *Coder, a: Allocator, x: *Call, sink: Sink, ours: bool) !?Answer {
    const h = c.hooks orelse return null;
    if (!h.any(.PreToolUse)) return null;
    const y = try c.asCommand(a, x.*);
    const name, const in = try hooks_zig.call(a, y.name, y.args, c.project.root);
    var more: std.json.ObjectMap = .empty;
    try more.put(a, "tool_name", .{ .string = name });
    try more.put(a, "tool_input", in);
    try more.put(a, "tool_use_id", .{ .string = x.id });
    const s = h.fire(a, c.project.io, .PreToolUse, name, more, c.modeName(), sink) catch |e| return if (e == error.Interrupted) .{ .text = "Not run: the user broke in.", .stop = true } else e;
    var no = s.deny; // (a hook that says no still stops the call under /yolo; one that only asks does not)
    if (no == null and !c.yolo) if (s.ask) |why| switch (try if (ours) c.question(a, x.name, .{ .why = why, .always = "" }, sink) else answerTo(a, x.name, .{ .why = why, .always = "" }, sink)) {
        .no => |w| no = w orelse if (sink.approve == null) try std.fmt.allocPrint(a, "it wants the user asked first, and nobody is here ({s})", .{why}) else "The user said no.",
        else => {},
    };
    if (no) |why| {
        const sum = try std.fmt.allocPrint(a, "A hook stopped {s}", .{name});
        const json = try std.json.Stringify.valueAlloc(a, .{ .name = x.name, .arguments = x.args }, .{});
        if (sink.tool) |f| try f(sink.ctx, json, sum, why, false, 0);
        if (sink.denied) |f| try f(sink.ctx, sum, why);
        return .{ .text = try std.fmt.allocPrint(a, "Not run: a hook of the user's stopped it: {s}", .{why}), .step = .{ .sum = sum, .show = why, .ok = false, .ms = 0 } };
    }
    if (s.command) |cmd| if (std.mem.eql(u8, y.name, "run_command")) {
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, y.args, .{}) catch return null;
        if (v != .object) return null;
        var o = v.object;
        try o.put(a, "command", .{ .string = cmd });
        x.name = y.name;
        x.args = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = o }, .{});
    };
    return null;
}

/// The hooks after a call: what they say goes under its result.
pub fn after(c: *Coder, a: Allocator, x: Call, text: []const u8, ok: bool, sink: Sink) ![]const u8 {
    const h = c.hooks orelse return text;
    const e: hooks_zig.Event = if (ok) .PostToolUse else .PostToolUseFailure;
    if (!h.any(e)) return text;
    const y = try c.asCommand(a, x);
    const name, const in = try hooks_zig.call(a, y.name, y.args, c.project.root);
    var more: std.json.ObjectMap = .empty;
    try more.put(a, "tool_name", .{ .string = name });
    try more.put(a, "tool_input", in);
    try more.put(a, "tool_use_id", .{ .string = x.id });
    var out: std.json.ObjectMap = .empty;
    if (ok and std.mem.eql(u8, name, "Bash")) {
        try out.put(a, "stdout", .{ .string = text });
        try out.put(a, "stderr", .{ .string = "" });
        try out.put(a, "interrupted", .{ .bool = false });
        try out.put(a, "isImage", .{ .bool = false });
    }
    try more.put(a, if (ok) "tool_response" else "error", if (out.count() > 0) .{ .object = out } else .{ .string = text });
    const s = h.fire(a, c.project.io, e, name, more, c.modeName(), sink) catch |err| return if (err == error.Interrupted) text else err;
    const add = if (s.deny != null and s.context.len > 0) try std.mem.concat(a, u8, &.{ s.deny.?, "\n", s.context }) else s.deny orelse s.context;
    return if (add.len == 0) text else std.fmt.allocPrint(a, "{s}{s}[A hook of the user's says: {s}]", .{ text, if (text.len > 0 and text[text.len - 1] != '\n') "\n" else "", add });
}

pub fn run(c: *Coder, a: Allocator, x: Call, sink: Sink, shown: *bool) !Result {
    const v = js.parse(a, x.args) catch std.json.Value.null;
    if (v != .object) return bad(a, x.name, "its arguments are not a JSON object");
    const o = v.object;
    if (std.mem.eql(u8, x.name, "run_command")) {
        if (try c.plugins.refuses(a, tool.str(o, "command") orelse "")) |why| return .{ .ok = false, .text = why, .summary = "Not run", .preview = why };
        return if (c.whole and !c.planning) c.anywhere(a, o, sink) else c.shell(a, o, sink);
    }
    if (std.mem.eql(u8, x.name, "background")) return c.background(a, o, sink);
    if (std.mem.eql(u8, x.name, ask_zig.name)) {
        const f = sink.questions orelse return bad(a, x.name, "nobody is here to answer: decide yourself and say what you chose");
        const t0 = std.Io.Clock.awake.now(c.project.io).nanoseconds;
        defer c.waited += std.Io.Clock.awake.now(c.project.io).nanoseconds - t0;
        return ask_zig.run(a, o, sink.ctx, f, &c.wish);
    }
    if (std.mem.eql(u8, x.name, "skill")) return c.skill(a, o);
    if (std.mem.eql(u8, x.name, "memory")) return @import("../../memory/memory_tool.zig").call(c, a, o, sink);
    if (std.mem.eql(u8, x.name, "search")) return if (c.bare()) c.ground.?.search(c, a, o, sink) else blk: {
        const p = c.project;
        apart.wait(sink, true);
        defer apart.wait(sink, false);
        break :blk @import("../../../../agent_tools/code_lookup/search_out.zig").call(a, p, o, .{ .f = sink.stop, .ctx = sink.ctx });
    };
    if (std.mem.eql(u8, x.name, "read_file")) return c.readFiles(a, o);
    if (std.mem.eql(u8, x.name, @import("../../../../agent_tools/show/show.zig").name)) return c.show(a, o, sink);
    if (std.mem.eql(u8, x.name, servers.name)) return servers.ask(c, a, o, sink);
    if (c.plugins.tool(x.name)) |t| {
        return switch (try ofPlugin(a, t, o)) {
            .run => |q| {
                c.by_plugin = true;
                defer c.by_plugin = false;
                return c.shell(a, q, sink);
            },
            .no => |w| bad(a, x.name, w),
        };
    }
    if (c.who) |w| if (try w.tool(c, a, x.name, o, sink)) |r| return r;
    const path_ = tool.str(o, "path") orelse return bad(a, x.name, "path is missing");
    if (try @import("../../permissions/own_tmp.zig").change(c, a, x.name, path_, o)) |r| return r;
    if (c.planning and (std.mem.eql(u8, x.name, "edit_file") or std.mem.eql(u8, x.name, "write_file")))
        return .{ .ok = false, .text = "Plan mode is on: no file is changed. Put this change into the plan.", .summary = try std.fmt.allocPrint(a, "Left {s} alone while planning", .{path_}) };
    var path = path_;
    if (c.bare()) if (try c.ground.?.open(c, a, path_, &path, sink)) |no| return no;
    const planned = if (std.mem.eql(u8, x.name, "edit_file")) blk: {
        const ch = switch (try changes(a, o)) {
            .ok => |l| l,
            .no => |w| return bad(a, x.name, w),
        };
        break :blk try c.project.planEdits(a, path, ch);
    } else if (std.mem.eql(u8, x.name, "write_file"))
        try c.project.planWrite(a, path, tool.str(o, "content") orelse return bad(a, x.name, "content is missing"))
    else
        return bad(a, x.name, "there is no such tool");
    const plan = switch (planned) {
        .plan => |p| p,
        .no => |r| return r,
    };
    if (c.ground) |g| if (try g.may(c, a, sink)) |no| return no;
    // (skills, hooks and settings are loaded from these: asked each time, in every mode)
    const guarded = !c.bare() and try c.ofAnAgent(a, plan);
    if (guarded or (c.mode == .manual and !c.always)) {
        shown.* = true;
        if (sink.diff) |f| try f(sink.ctx, try std.mem.concat(a, u8, &.{ if (plan.before == null) "Create " else "Change ", plan.rel }), plan.diff);
        const said = if (guarded)
            try c.question(a, "", .{ .ask = try std.fmt.allocPrint(a, "Change {s}?", .{plan.rel}), .why = agent_file, .always = "" }, sink)
        else
            try c.question(a, x.name, .{ .path = plan.rel, .always = "changes to files in this project" }, sink);
        switch (said) {
            .yes => if (guarded) try c.folders.accept(c.project.gpa, try std.fs.path.join(a, &.{ c.project.root, plan.rel })),
            .always => c.always = true,
            .no => |w| if (sink.approve == null) {
                if (sink.denied) |f| try f(sink.ctx, try std.mem.concat(a, u8, &.{ if (plan.before == null) "create " else "change ", plan.rel }), if (guarded) agent_file else "Zinc is set to Manual: it asks before each change.");
                return .{ .ok = false, .text = nobody, .summary = try std.fmt.allocPrint(a, "Not changed: {s}", .{plan.rel}) };
            } else return .{ .ok = false, .text = w orelse "The user said no to this change. Ask what they want instead, or do it another way.", .summary = try std.fmt.allocPrint(a, "Not changed: {s}", .{plan.rel}) },
        }
    }
    return if (servers.on(c)) servers.change(c, a, plan, sink, make) else make(c, a, plan, sink);
}

/// Whether the change is to what an agent loads: by its name, by where it lies, or a loaded skill.
pub fn ofAnAgent(c: *Coder, a: Allocator, plan: Project.Plan) !bool {
    if (agent_dirs.of(plan.rel) or agent_dirs.of(plan.at)) return true;
    const full = try std.fs.path.join(a, &.{ c.project.root, plan.at });
    if (try c.skills.holding(a, full)) |in| if (c.skills.all[in.i].project) return true;
    return agent_dirs.holds(a, c.project.io, c.project.root, full);
}

pub fn make(c: *Coder, a: Allocator, plan: Project.Plan, sink: Sink) !Result {
    return if (settings.errors() and !c.bare()) check.change(c, a, plan, sink) else c.project.commit(a, plan);
}

pub fn skill(c: *Coder, a: Allocator, o: std.json.ObjectMap) !Result {
    const name = std.mem.trim(u8, tool.str(o, "name") orelse "", " /");
    const i = c.skills.find(name) orelse return bad(a, "skill", "there is no skill of that name");
    if (!c.skills.all[i].model) return bad(a, "skill", "only the user can run that one");
    const text = c.skills.load(a, i, "") catch |e| return bad(a, "skill", @errorName(e));
    return .{ .text = text, .summary = try std.mem.concat(a, u8, &.{ "Loaded the skill ", name }) };
}
