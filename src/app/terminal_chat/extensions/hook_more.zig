//! Claude Code's other hook events where Zinc has a place for them. None of them can allow anything:
//! PermissionRequest is read for a no only, and the rest say or add something.
const std = @import("std");
const hooks = @import("hooks.zig");
const Sink = @import("../turn.zig").Sink;
const Chat = @import("../repl.zig").Chat;
const Coder = @import("../coding/coder.zig").Coder;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// One that can change nothing: StopFailure, Interrupt, PostCompact. What it warns of shows.
pub fn tell(c: *Chat, e: hooks.Event, match: []const u8, fields: []const [2][]const u8) void {
    if (!c.hooks.any(e)) return;
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    var more: std.json.ObjectMap = .empty;
    for (fields) |f| more.put(a, f[0], .{ .string = f[1] }) catch return;
    c.hookLog();
    // (no sink: it runs when the user has just stopped something, and that must not end it)
    const said = c.hooks.fire(a, c.io, e, match, more, if (c.coder) |k| k.modeName() else "default", null) catch return;
    if (said.warn.len > 0) c.note("{s}", .{said.warn}) catch {};
}

pub fn interrupted(c: *Chat) void {
    tell(c, .Interrupt, "user", &.{ .{ "source", "user" }, .{ "reason", "stop" }, .{ "via", "terminal" } });
}

/// The turn ended because the model could not be had.
pub fn failed(c: *Chat, err: anyerror) void {
    const why = if (err == error.Server and c.eng == .remote) c.eng.remote.err_msg else @errorName(err);
    tell(c, .StopFailure, "unknown", &.{ .{ "error", "unknown" }, .{ "error_details", why }, .{ "last_assistant_message", why } });
}

/// Before the user is asked about a call: Notification hooks hear of it, and a PermissionRequest
/// hook may say no for them. `args`: an asks.zig `Say`. An answer: why not.
pub fn question(c: *Coder, a: Allocator, name: []const u8, args: anytype, sink: Sink) !?[]const u8 {
    const h = c.hooks orelse return null;
    if (sink.approve == null or (!h.any(.PermissionRequest) and !h.any(.Notification))) return null;
    const say = std.json.parseFromSliceLeaky(@import("../permissions/asks.zig").Say, a, try std.json.Stringify.valueAlloc(a, args, .{}), .{ .ignore_unknown_fields = true }) catch return null;
    var in: std.json.ObjectMap = .empty;
    if (say.cmd.len > 0) try in.put(a, "command", .{ .string = say.cmd });
    if (say.path.len > 0) try in.put(a, "file_path", .{ .string = say.path });
    const tool = if (say.cmd.len > 0) "Bash" else (try hooks.call(a, name, "{}", c.project.root))[0];
    if (h.any(.PermissionRequest)) {
        var more: std.json.ObjectMap = .empty;
        try more.put(a, "tool_name", .{ .string = tool });
        try more.put(a, "tool_input", .{ .object = in });
        const s = try h.fire(a, c.project.io, .PermissionRequest, tool, more, c.modeName(), sink);
        if (s.deny) |why| return try std.fmt.allocPrint(a, "Not run: a hook of the user's said no: {s}", .{why});
    }
    if (h.any(.Notification)) {
        var more: std.json.ObjectMap = .empty;
        try more.put(a, "message", .{ .string = try std.fmt.allocPrint(a, "Zinc needs your permission to use {s}", .{tool}) });
        try more.put(a, "title", .{ .string = "Zinc" });
        try more.put(a, "notification_type", .{ .string = "permission_prompt" });
        _ = try h.fire(a, c.project.io, .Notification, "permission_prompt", more, c.modeName(), sink);
    }
    return null;
}

/// SubagentStart and SubagentStop. `kind`: the agent's name. For a stop, `last` is its report:
/// an answer is why it has to go on.
pub fn subagent(c: *Chat, a: Allocator, e: hooks.Event, id: u32, kind: []const u8, last: []const u8, again: bool, sink: Sink) !?[]const u8 {
    if (!c.hooks.any(e)) return null;
    var more: std.json.ObjectMap = .empty;
    try more.put(a, "agent_id", .{ .string = try std.fmt.allocPrint(a, "agent-{d}", .{id}) });
    try more.put(a, "agent_type", .{ .string = kind });
    if (e == .SubagentStop) {
        try more.put(a, "last_assistant_message", .{ .string = last });
        try more.put(a, "stop_hook_active", .{ .bool = again });
    }
    const s = c.hooks.fire(a, c.io, e, kind, more, if (c.coder) |k| k.modeName() else "default", sink) catch |err| return if (err == error.Interrupted) null else err;
    if (s.stop) return null;
    return s.deny orelse if (s.context.len > 0) s.context else null;
}

test "hooks: the other events; a PermissionRequest can only say no" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const root = try t.dir.realPathFileAlloc(io, ".", a);
    try t.dir.createDirPath(io, "home/.claude");
    try t.dir.writeFile(io, .{ .sub_path = "home/.claude/settings.json", .data =
        \\{"hooks":{
        \\ "PermissionRequest":[{"matcher":"Bash","hooks":[{"type":"command","command":"echo '{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"deny\",\"message\":\"not now\"}}}'"}]},
        \\   {"matcher":"Write","hooks":[{"type":"command","command":"echo '{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"allow\"}}}'"}]}],
        \\ "SubagentStart":[{"matcher":"reviewer","hooks":[{"type":"command","command":"echo '{\"hookSpecificOutput\":{\"additionalContext\":\"be brief\"}}'"}]}],
        \\ "Interrupt":[{"matcher":"user","hooks":[{"type":"command","command":"cat >/dev/null"}]}]
        \\}}
    });
    var h = try hooks.find(a, io, try std.fs.path.join(a, &.{ root, "home" }), root, "", root);
    try std.testing.expect(h.any(.PermissionRequest) and h.any(.SubagentStart) and h.any(.Interrupt) and !h.any(.SubagentStop));
    const no = try h.fire(a, io, .PermissionRequest, "Bash", .empty, "default", null);
    try std.testing.expectEqualStrings("not now", no.deny.?);
    const yes = try h.fire(a, io, .PermissionRequest, "Write", .empty, "default", null);
    try std.testing.expect(yes.deny == null and yes.ask == null and yes.command == null);
    try std.testing.expectEqualStrings("be brief", (try h.fire(a, io, .SubagentStart, "reviewer", .empty, "default", null)).context);
    try std.testing.expectEqualStrings("", (try h.fire(a, io, .SubagentStart, "writer", .empty, "default", null)).context);
}
