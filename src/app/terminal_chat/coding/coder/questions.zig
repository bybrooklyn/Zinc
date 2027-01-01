//! May this call run, or is the user asked?
const std = @import("std");
pub const Sink = @import("../../turn.zig").Sink;
pub const once = @import("../../turn.zig").once;
pub const quiet = @import("../../permissions/quiet.zig");
const scratch = @import("../../permissions/scratch.zig");
const rules = @import("../../permissions/rules.zig");
const places = @import("../../permissions/places.zig");
const judge = @import("../../permissions/judge.zig");
const allowed = @import("../../permissions/allowed.zig");
const apart = @import("../../subagents/apart.zig");
const coder = @import("../coder.zig");
pub const Allocator = coder.Allocator;
const mac = coder.mac;
const win = coder.win;
const Coder = coder.Coder;
const Question = Coder.Question;
const Said = Coder.Said;

/// Null: it runs. What always asks has no keys, so "always" is not offered for it, and a
/// saved one does not help it.
pub fn weigh(c: *Coder, a: Allocator, cmd: []const u8, outside: bool, first: []const u8, sink: Sink, at: ?*const places.Places) !?Question {
    // /yolo: no rules, no judge, no saved yes to look for. A command with sudo keeps its
    // question: it is what lets commands.zig ask sudo for the password then.
    if (c.yolo and !(c.root != null and c.root.?.any)) return null;
    if (comptime win) { // (/undo does not see there what a command did)
        const v = (try rules.outside(a, &c.where(false), cmd)).v;
        return if (v == .run and !outside and c.mode != .manual) null else .{ .why = if (v == .ask) v.ask else "On Windows Zinc asks before each command that may change something: /undo cannot take that back." };
    }
    const manual = c.mode == .manual;
    const calm = quiet.on(c, sink);
    var in = c.where(true);
    in.auto = calm;
    const out = if (calm) quiet.look(c, if (at) |x| x.* else c.where(false)) else if (at) |x| x.* else c.where(false);
    if (!outside) {
        const v = (try rules.inside(a, &in, cmd)).v;
        if (v == .ask) return .{ .why = v.ask };
        if (!manual) return null;
    }
    const r = try rules.outside(a, if (outside) &out else &in, cmd);
    if (outside) c.private = c.private or r.home;
    if (outside and r.v == .ask) return .{ .why = try std.mem.concat(a, u8, &.{ r.v.ask, if (r.rights and c.web) " Text from the web is in this chat." else "", if (r.more) rules.unread else "" }), .each = r.rights or r.anew };
    const keys: []const []const u8 = if (r.v == .ask or !r.whole) &.{} else if (r.keys.len == 0) &.{rules.only_reads} else r.keys;
    const said = calm and keys.len > 0 and for (keys) |k| { // yes to the same kind, earlier in this chat
        if (!c.quiet.holds(k, c.web)) break false;
    } else true;
    const saved = said or (keys.len > 0 and try c.isSaved(a, keys, outside));
    if (manual and !saved) return .{ .keys = keys };
    // (what still runs in the project could change what is read between this look and the reading)
    const beside = calm and r.v == .run and r.mine and (if (c.jobs) |s| s.running() > 0 else false) and (try rules.outside(a, &(if (at) |x| x.* else c.where(false)), cmd)).v != .run;
    if (!outside or (r.v == .run and !beside)) return null;
    if (c.web) { // hooks are not in the command, and the agent can have changed them
        var git = false;
        for (r.keys) |k| git = git or std.mem.startsWith(u8, k, "git ");
        if (git and (try @import("../../../../agent_tools/git/gitbox.zig").plan(a, c.project.io, c.project.root, &.{})).hooks_inside)
            return .{ .why = "Git runs hooks from this project, and text from the web is in this chat.", .keys = &.{} };
    }
    // (a program can print what gets it here, and text from the web can have brought the program)
    if (calm and c.quiet.second and c.web and !said) return .{ .why = "It could not work without your logins, and text from the web is in this chat.", .keys = keys };
    const j = try c.judged(a, cmd, null, first, sink);
    return if (j.allow or (saved and !j.told and (said or !c.web))) null else .{ .why = j.why, .keys = keys };
}

/// Auto mode: whether the network is open to a command without a look at each host. It is where its words
/// say that it only gets something, and where nobody else's text is in the chat to steer it.
pub fn opens(c: *Coder, a: Allocator, cmd: []const u8, sink: Sink) !bool {
    if (!quiet.on(c, sink)) return false;
    return !c.web or (try rules.outside(a, &try quiet.apart(c, a), cmd)).v == .run;
}

/// A command with the chat's own folder where it says /tmp, unless it finds that there by itself.
pub fn withTmp(c: *Coder, a: Allocator, cmd: []const u8, outside: bool) ![]const u8 {
    const t = c.tmp orelse return cmd;
    if (win) return cmd;
    if (!outside and !mac) return scratch.here(a, cmd, t);
    try std.Io.Dir.cwd().createDirPath(c.project.io, t);
    return scratch.there(a, c.project.io, cmd, t);
}

pub fn isSaved(c: *Coder, a: Allocator, keys: []const []const u8, outside: bool) !bool {
    if (c.allow_file.len == 0) return false;
    const l = allowed.list(a, c.project.io, c.allow_file, c.project.root) catch return false;
    for (keys) |k| if (!allowed.has(l, k, outside)) return false;
    return true;
}

/// Another program began the exchange that goes on (mcp_server): no yes of the user's, however
/// early, was for it.
pub fn forProgram(c: *const Coder) bool {
    const x = c.chat orelse return false;
    var i = x.convo.msgs.items.len;
    while (i > 0) : (i -= 1) {
        const m = &x.convo.msgs.items[i - 1];
        if (m.words() and !m.aside) return m.ofProgram();
    }
    return false;
}

pub fn judged(c: *Coder, a: Allocator, cmd: []const u8, host: ?[]const u8, first: []const u8, sink: Sink) !judge.Answer {
    const x = c.chat orelse return .{ .why = "The check did not answer." };
    var said: std.ArrayList([]const u8) = .empty;
    for (x.convo.msgs.items) |*m| {
        const own = m.said();
        if (own.len > 0) try said.append(a, try x.pasted.without(a, own));
    }
    // (mcp_server) there is no wish of the user's to weigh this against
    if (c.forProgram() or said.items.len == 0) return .{ .allow = if (host) |h| @import("../../../../agent_tools/permissions/url_out.zig").onlyGives(h) else false, .why = "You did not ask for this." };
    if (x.slots == 1 and x.server.via == null) return .{ .why = "This server holds one chat at a time, so nothing checked this." }; // the check would push this one out
    if (sink.tool_start) |f| try f(sink.ctx, try std.mem.concat(a, u8, &.{ "Checking ", first }));
    const t0 = std.Io.Clock.awake.now(c.project.io).nanoseconds;
    defer c.waited += std.Io.Clock.awake.now(c.project.io).nanoseconds - t0;
    const of: judge.Case = .{ .project = if (c.bare()) "none: the chat is in a folder that is no project, and what lies there is the person's own" else c.project.root, .said = said.items, .command = cmd, .host = host, .web = c.web };
    apart.wait(sink, true);
    defer apart.wait(sink, false); // (before the time is counted: that is this call's)
    return judge.ask(a, x.server, of, sink.ctx, sink.stop);
}

/// A command's seconds, or a wait's.
pub fn limit(c: *const Coder, asked: usize) u32 {
    return c.time.limit(c.project.io, @intCast(std.math.clamp(asked, 1, 1800)));
}

/// `args`: an asks.zig `Say`: why, what "always" covers ("": it is not offered), the command, ...
pub fn question(c: *Coder, a: Allocator, name: []const u8, args: anytype, sink: Sink) !Said {
    if (c.yolo) return .yes; // typed /yolo at the terminal: nothing asks in this chat
    const t0 = std.Io.Clock.awake.now(c.project.io).nanoseconds;
    defer c.waited += std.Io.Clock.awake.now(c.project.io).nanoseconds - t0;
    return answerTo(a, name, args, sink);
}

pub fn answerTo(a: Allocator, name: []const u8, args: anytype, sink: Sink) !Said {
    const f = sink.approve orelse return .{ .no = null }; // nobody there to ask
    const d = try f(sink.ctx, if (args.always.len == 0) once else name, try std.json.Stringify.valueAlloc(a, args, .{}), @import("../../turn.zig").ours);
    if (std.mem.eql(u8, d, "allow")) return .yes;
    if (std.mem.eql(u8, d, "always")) return if (args.always.len > 0) .always else .yes;
    const words = if (std.mem.startsWith(u8, d, "deny:")) std.mem.trim(u8, d[5..], " \t\r\n") else "";
    return .{ .no = if (words.len > 0) try std.fmt.allocPrint(a, "The user said no: {s}\nDo that instead.", .{words}) else null };
}
