//! The user's hooks and plugins, as the chat shows them.
const std = @import("std");
const text_mod = @import("../screen/text.zig");
pub const turn = @import("../turn.zig");
const theme_zig = @import("../screen/theme.zig");
const hooks_zig = @import("../extensions/hooks.zig");
const repl = @import("../repl.zig");
const Chat = repl.Chat;

/// The hooks are told where this conversation's file is.
pub fn hookLog(c: *Chat) void {
    if (c.store) |s| if (c.conv_id) |id| {
        c.hooks.log = std.fmt.bufPrint(&c.hook_log, "{s}/{s}.jsonl", .{ s.dir, id }) catch "";
    };
}

/// The user's hooks for an event of the chat itself. What they have to tell the user shows.
pub fn hook(c: *Chat, a: std.mem.Allocator, e: hooks_zig.Event, key: []const u8, value: std.json.Value) !hooks_zig.Said {
    if (!c.hooks.any(e)) return .{};
    c.hookLog();
    var more: std.json.ObjectMap = .empty;
    if (key.len > 0) try more.put(a, key, value);
    if (e == .Stop) try more.put(a, "stop_hook_active", .{ .bool = c.nags > 0 });
    const said = c.hooks.fire(a, c.io, e, if (e == .SessionStart or e == .SessionEnd) value.string else "", more, if (c.coder) |k| (if (k.planning) "plan" else if (k.mode == .manual) "default" else "auto") else "default", if (c.to != null or c.disp.docked) (if (e == .SessionEnd) null else c.sink()) else if (c.log_color or c.aloud != null) startSink(c) else null) catch |err| {
        if (err != error.Interrupted) return err;
        if (e == .SessionStart) return .{};
        if (e != .Stop) try c.note("Stopped.", .{});
        return error.ReplyFailed;
    };
    if (c.disp.docked) c.disp.doing("");
    if (said.warn.len > 0) try c.note("{s}", .{said.warn});
    return said;
}

/// Before the box stands, and after it is gone: a line of its own says what is waited for (Ctrl+C
/// ends the program there).
pub fn startSink(c: *Chat) turn.Sink {
    const S = struct {
        fn say(ctx: *anyopaque, line_: []const u8) anyerror!void {
            const x: *Chat = @ptrCast(@alignCast(ctx));
            const w = x.aloud orelse x.disp.out; // (`log` is kept back until the box stands)
            try w.print("  " ++ theme_zig.dim ++ "{f}" ++ theme_zig.reset ++ "\n", .{text_mod.safe(line_)});
            try w.flush();
        }
        fn put(_: *anyopaque, _: []const u8) anyerror!void {}
        fn no(_: *anyopaque) bool {
            return false;
        }
    };
    return .{ .ctx = c, .thinking = S.put, .text = S.put, .stop = S.no, .tool_start = S.say };
}

/// "/plugins": what they add; "/plugins add": the project's too, from the next message on.
pub fn showPlugins(c: *Chat, arg: []const u8) !void {
    const k = c.coder orelse return c.note("Plugins need a project.", .{});
    const p = &k.plugins;
    if (std.mem.eql(u8, arg, "add")) {
        if (p.offered.len == 0) return c.note("No project plugins to turn on.", .{});
        @import("../permissions/allowed.zig").add(c.gpa, c.io, k.allow_file, k.project.root, .{ .text = p.key, .outside = true }) catch |e| return if (e == error.Damaged) c.note("{s}", .{@import("../permissions/allowed.zig").damaged_text}) else e;
        return c.note("On from the next start; zinc -c keeps this chat. If they change, Zinc asks again.", .{});
    }
    for (p.faults) |f| try c.fail("{s}", .{f});
    if (p.names.len == 0 and p.offered.len == 0) return c.note("No plugins. One is a folder with a plugin.toml, in .zinc/plugins here or in ~/.zinc/plugins.", .{});
    for (p.names) |n| try c.note("{s}", .{n});
    for (p.tools) |t| try c.note("  {s: <14} {s}", .{ t.name, t.about });
    for (p.rules) |r| try c.note("  {s}", .{r.say});
    try c.offerPlugins();
}

/// A project's plugins are commands from a repository: named, and used after a yes.
pub fn offerPlugins(c: *Chat) !void {
    const k = c.coder orelse return;
    if (k.plugins.offered.len == 0) return;
    const l = try std.mem.join(c.gpa, ", ", k.plugins.offered);
    defer c.gpa.free(l);
    try c.note("This project has its own plugins: {s}. Off until /plugins add. Read them first: .zinc/plugins.", .{l});
}

/// "/hooks": which run; "/hooks add": the project's too.
pub fn showHooks(c: *Chat, arg: []const u8) !void {
    const h = &c.hooks;
    const k = c.coder orelse return c.note("Hooks need a project.", .{});
    if (std.mem.eql(u8, arg, "add")) {
        if (h.offered.len == 0) return c.note("No project hooks to turn on.", .{});
        // what is being allowed, in full: the command alone does not say what its scripts do
        try c.showHookScripts(h.offered);
        @import("../permissions/allowed.zig").add(c.gpa, c.io, k.allow_file, k.project.root, .{ .text = h.key, .outside = true }) catch |e| return if (e == error.Damaged) c.note("{s}", .{@import("../permissions/allowed.zig").damaged_text}) else e;
        const all = try c.gpa.alloc(hooks_zig.Hook, h.all.len + h.offered.len); // (as long as the chat)
        @memcpy(all[0..h.all.len], h.all);
        @memcpy(all[h.all.len..], h.offered);
        h.all = all;
        h.offered = &.{};
        return c.note("On. If they change, Zinc asks again.", .{});
    }
    if (h.all.len == 0 and h.offered.len == 0) return c.note("No hooks. Zinc runs Claude Code's: ~/.claude/settings.json, and a project's .claude/settings.json.", .{});
    for (h.all) |x| try c.note("{t: <18}{s: <14} {s}{s}", .{ x.event, if (x.matcher.len > 0) x.matcher else "*", x.command, if (x.theirs) "  (this project's)" else "" });
    if (h.offered.len > 0) try c.offerHooks();
    if (h.other > 0) try c.note("{d} of another type than \"command\" are left out: Zinc does not run those.", .{h.other});
}

/// The script files a set of hooks runs, their text bounded, for a yes that knows what it allows.
pub fn showHookScripts(c: *Chat, hooks: []const hooks_zig.Hook) !void {
    for (hooks) |x| {
        const s = try hooks_zig.shown(c.gpa, c.io, x);
        if (s.len > 0) try c.note("{s}", .{std.mem.trimEnd(u8, s, "\n")});
    }
}

/// The project's hooks are code from a repository: shown in full, run after a yes.
pub fn offerHooks(c: *Chat) !void {
    if (c.hooks.offered.len == 0) return;
    try c.note("This project has its own hooks. Off until /hooks add.", .{});
    for (c.hooks.offered) |x| try c.note("  {t} {s}: {s}", .{ x.event, if (x.matcher.len > 0) x.matcher else "*", x.command });
    try c.showHookScripts(c.hooks.offered);
}
