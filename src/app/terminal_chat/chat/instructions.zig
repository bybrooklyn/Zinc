//! What the model is told before the chat: the project, the tools, the user's instructions.
const std = @import("std");
const coder_zig = @import("../coding/coder.zig");
const self_zig = @import("../who_answers/self.zig");
const repl = @import("../repl.zig");
const Chat = repl.Chat;
const bare_rules = Chat.bare_rules;

/// Work in this folder: its tools join the server's, their rules the system prompt.
pub fn useProject(c: *Chat, k: *coder_zig.Coder, rules: []const u8) void {
    c.coder = k;
    c.coder_text = rules;
    k.skills = &c.skills;
    k.memory = &c.memory;
    c.memory.home = k.home;
    c.disp.peek = &k.peek;
    c.disp.files = .{ .io = c.io, .root = k.project.root, .home = k.home };
    if (@import("builtin").os.tag != .windows) if (c.store) |s| {
        k.project.undo.pen = s.pen;
    };
    c.setTools();
}

/// Another model answers or helps: the tools, the rules and the name on screen follow.
pub fn changed(c: *Chat) !void {
    const w = c.eng.remote.who orelse return;
    c.info.model = w.label();
    if (c.coder != null) c.setTools();
    try c.setSystemText(c.system_user);
    c.disp.seedMeters(c.eng.last().context, c.eng.limit(), 0);
}

pub fn setTools(c: *Chat) void {
    const k = c.coder.?;
    k.own = c.eng.remote.far() == null;
    if (k.symbol == null) k.symbol = @import("../coding/servers.zig").offered(k, std.heap.page_allocator) catch false;
    var zincs = coder_zig.toolsJson(.{ .run = k.cache != null, .user = k.user, .skill = c.skills.rules.len > 0, .far = c.eng.remote.far() != null, .symbol = k.symbol.?, .screen = @import("../../../agent_tools/permissions/settings.zig").screen(), .whole = k.whole });
    if (c.agents.all.len > 0) zincs = @import("../extensions/claude_agents.zig").with(std.heap.page_allocator, zincs) catch zincs;
    c.memory.offered = c.memory.on and k.user; // (with nobody there to see what it notes, it notes nothing)
    if (c.memory.offered) zincs = @import("../memory/memory_tool.zig").with(std.heap.page_allocator, zincs) catch zincs;
    // (a plugin's tools are commands: without a sandbox there are none; kept as long as the program)
    const own_ = if (k.cache != null) k.plugins.json(std.heap.page_allocator, zincs) catch zincs else zincs;
    c.eng.remote.project = own_;
    c.eng.remote.around = k;
    defer if (k.only) |l| c.eng.remote.offer(l);
    const w = c.eng.remote.who orelse return;
    k.who = w;
    w.base = own_;
    c.eng.remote.project = w.tools(std.heap.page_allocator, c.eng.remote.far() != null) catch own_;
}

/// A chat begins: what is remembered by now stands in its system text, and stays as it is.
pub fn remember(c: *Chat) !void {
    const k = c.coder orelse return;
    if (!c.memory.on and !c.memory.offered) return;
    c.memory.look(if (k.ground != null) null else k.project.root);
    if (c.convo.msgs.items.len == 0) c.convo.notes = null; // (one that goes on has its own)
    if (c.memory.offered != (c.memory.on and k.user)) c.setTools();
    try c.setSystemText(c.system_user);
}

/// The system prompt as sent: the user's part, the project tools' rules, the skills, the project
/// instructions, what is remembered.
pub fn setSystemText(c: *Chat, user: []const u8) !void {
    const duped = try c.gpa.dupe(u8, user);
    c.gpa.free(c.system_user);
    c.system_user = duped;
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    if (c.memory.on and c.convo.notes == null) c.convo.notes = try c.convo.arena.allocator().dupe(u8, c.memory.own);
    try c.convo.setSystem(try c.systemFor(a, c.eng == .remote and c.eng.remote.far() != null, if (c.coder != null) try self_zig.inText(c, a) else ""));
}

/// The same for Zinc's own model or for a provider's (`far`): a subagent may be the other one.
/// `self`: what it is told of itself (self.zig).
pub fn systemFor(c: *const Chat, a: std.mem.Allocator, far: bool, self: []const u8) ![]u8 {
    const u = std.mem.trim(u8, c.system_user, " \t\r\n");
    const p = std.mem.trim(u8, c.instructions.text, " \t\r\n");
    const k = c.coder;
    const own_ = if (far and c.coder_far.len > 0) c.coder_far else c.coder_text;
    const names = if (k != null and (c.skills.rules.len > 0 or c.agents.rules.len > 0 or p.len > 0 or k.?.ground != null)) @import("../prompt.zig").names(k.?.runs()) else "";
    // (Zinc's server adds the guard itself)
    // (last, for it is another one in every chat: all before it has been read)
    const notes = if (k == null or !c.memory.on) "" else if (far) c.memory.far else c.convo.notes orelse c.memory.own;
    const at = if (far) "" else c.coder_here; // (the user's own words are the folder's, or this chat's: behind it)
    const parts = [_][]const u8{ if (c.bare) bare_rules else "", if (at.len > 0) "" else u, own_, c.learn_text, at, if (at.len > 0) u else "", self, if (far and k != null) @import("../../../agent_tools/permissions/guard.zig").short else "", names, if (k != null) c.skills.rules else "", if (k != null) c.agents.rules else "", if (std.mem.indexOf(u8, u, p) != null) "" else p, notes };
    var joined: std.ArrayList(u8) = .empty;
    errdefer joined.deinit(a);
    for (parts) |x| if (x.len > 0) {
        if (joined.items.len > 0) try joined.appendSlice(a, "\n\n");
        try joined.appendSlice(a, x);
    };
    return joined.toOwnedSlice(a);
}
