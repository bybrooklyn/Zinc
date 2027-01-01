//! One prompt in one folder, through the chat's own agent (app/terminal_chat/coding/coder.zig),
//! as the terminal and -p drive it, but with the editor's sink: questions go to the client
//! (serve.zig), so `approve` is set and what Zinc would ask is asked there. Nothing here
//! widens that: the mode is the saved one (`openProject` reads it), the folder is the
//! session's checked root, and a prompt is a message, never a slash command, so no setting
//! of the chat (its mode, /sudo, a whole-machine run) can be turned on through it.
const std = @import("std");
const config = @import("../../config.zig");
const chat = @import("../commands/chat/chat.zig");
const convo = @import("../terminal_chat/convo.zig");
const coder = @import("../terminal_chat/coding/coder.zig");
const saved = @import("../terminal_chat/saved_chats/saved.zig");
const events = @import("../terminal_chat/events.zig");
const places = @import("../terminal_chat/permissions/places.zig");
const text = @import("../terminal_chat/screen/text.zig");
const Sink = @import("../terminal_chat/turn.zig").Sink;
const Remote = @import("../terminal_chat/who_answers/remote.zig").Remote;
const running = @import("../commands/server/running.zig");
const Held = @import("../../agent_tools/files/held.zig").Held;
const cs = @import("../../server/chat_history/conv_store.zig");
const Allocator = std.mem.Allocator;

pub const Env = struct {
    gpa: Allocator,
    io: std.Io,
    home: []const u8,
    log: *std.Io.Writer, // stderr, through serve.zig's locking writer
    server: ?struct { port: u16, key: ?[]const u8 = null } = null, // tests: there, and it runs
};

pub const Stop = enum { end_turn, cancelled, max_tokens, failed };

pub const Outcome = struct {
    stop: Stop,
    why: []const u8 = "", // stop == .failed: plainly, for the caller
    stored_id: ?[]const u8 = null, // the saved chat this prompt went into
    plan: []const []const u8 = &.{}, // a plan the reply gave, one entry a line
};

/// The folder a client names, looked at anew: a full path to a folder that is there, not
/// the home folder or one above it, and no place where programs keep settings or logins.
/// Null: `why` says so, for the client. The returned root is in `a`, links followed.
pub fn checkRoot(a: Allocator, env: *const Env, cwd: []const u8, why: *[]const u8) !?[]const u8 {
    const io = env.io;
    why.* = "";
    if (!std.fs.path.isAbsolute(cwd)) {
        why.* = try std.fmt.allocPrint(a, "cwd has to be a full path, such as /home/me/project.", .{});
        return null;
    }
    const root = std.Io.Dir.realPathFileAbsoluteAlloc(io, cwd, a) catch {
        why.* = try std.fmt.allocPrint(a, "There is no folder {s} on this computer.", .{reportShort(cwd, 300)});
        return null;
    };
    if ((std.Io.Dir.cwd().statFile(io, root, .{}) catch {
        why.* = try std.fmt.allocPrint(a, "{s} cannot be opened.", .{root});
        return null;
    }).kind != .directory) {
        why.* = try std.fmt.allocPrint(a, "{s} is a file. Give the folder it is in.", .{root});
        return null;
    }
    const home = std.Io.Dir.cwd().realPathFileAlloc(io, env.home, a) catch env.home;
    if (!coder.isProject(root, env.home) or !coder.isProject(root, home)) {
        why.* = try std.fmt.allocPrint(a, "{s} is no project: it is the user's home folder, or one above it. Give the project's own folder.", .{root});
        return null;
    }
    const at: places.Places = .{ .io = io, .root = "/dev/null/none", .home = home };
    switch (try at.of(a, "/", root)) {
        .plain, .inside => {},
        else => {
            why.* = try std.fmt.allocPrint(a, "{s} is a place where programs keep settings or logins. Zinc does not work there.", .{root});
            return null;
        },
    }
    return root;
}

fn reportShort(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    return s[0..cs.utf8Cut(s, max)];
}

/// One prompt. `a` is the prompt's arena: what the outcome hands back lives there.
pub fn run(a: Allocator, env: *const Env, given_root: []const u8, stored_id: ?[]const u8, prompt: []const u8, sink: Sink) !Outcome {
    const io = env.io;
    const gpa = env.gpa;
    var why: []const u8 = "";
    const root = (try checkRoot(a, env, given_root, &why)) orelse return .{ .stop = .failed, .why = why };
    if (!std.mem.eql(u8, root, given_root)) {
        return .{ .stop = .failed, .why = try std.fmt.allocPrint(a, "{s} was moved or replaced meanwhile, so nothing is done there.", .{given_root}) };
    }
    const held = Held.of(io, root) catch return .{ .stop = .failed, .why = try std.fmt.allocPrint(a, "{s} was moved or replaced. Nothing is done there.", .{root}) };
    const t = (try server(a, env, &why)) orelse return .{ .stop = .failed, .why = why };
    var r = Remote.init(gpa, a, t.port, t.key) catch return .{ .stop = .failed, .why = try std.fmt.allocPrint(a, "Zinc's server at port {d} does not answer.", .{t.port}) };
    r.patience_ms = 90_000;
    var sunk: std.Io.Writer.Discarding = .init(&.{});
    var x: chat.Ctx = .{ .io = io, .gpa = gpa, .arena = a, .home = env.home, .o = .{ .cwd = root, .via_dash_p = true, .no_color = true }, .one_shot = true, .out_tty = false, .message = "", .stdout = &sunk.writer, .stderr = env.log, .grounds = false };
    var k: coder.Coder = undefined;
    const has_coder = try x.openProject(&k);
    defer if (has_coder) k.deinit();
    var c = x.chat(.{ .remote = &r });
    defer c.deinit(); // before the project's: it still uses it
    c.by = .agent;
    c.last_file = "";
    if (c.store) |s| { // (a question here is answered over the protocol, and what was done has to be on the drive)
        s.sync = true;
        s.pen = null;
    }
    if (r.who) |w_| w_.pen = null;
    if (has_coder) {
        if (!std.mem.eql(u8, k.project.root, root) or !held.is(io, k.project.dir)) {
            return .{ .stop = .failed, .why = try std.fmt.allocPrint(a, "{s} was moved or replaced meanwhile, so nothing is done there.", .{root}) };
        }
        k.held = held;
        try x.tellRules(&c, &k);
        x.findHooks(&c, &k) catch {};
        k.hooks = &c.hooks;
    } else {
        c.bare = true; // tools off in the saved settings, or no project: a plain chat, as the terminal's
    }
    // the remote control's events (permissions/remote_ctl.zig): the ask is written down whole
    // and goes to the editor's sink unchanged, diff above it included
    const log = try gpa.create(events.Log);
    defer gpa.destroy(log);
    log.* = .{ .gpa = gpa, .io = io };
    defer log.deinit();
    const tee = try gpa.create(events.Tee);
    defer gpa.destroy(tee);
    tee.* = .{ .log = log, .to = sink };
    defer tee.deinit();
    c.to = tee.sink();
    c.tee = tee;
    c.notify = false;
    if (stored_id) |id| {
        if (id.len > 0) saved.resumeFrom(&c, id) catch return .{ .stop = .failed, .why = "This session cannot be read any more." };
    }
    try x.loadInstructions(&c);
    if (has_coder) x.startHooks(&c) catch {};
    if (!held.still(io, root)) {
        return .{ .stop = .failed, .why = try std.fmt.allocPrint(a, "{s} was moved or replaced meanwhile, so nothing is done there.", .{root}) };
    }
    const failed: ?anyerror = if (c.send(prompt)) |_| null else |e| e;
    var out: Outcome = .{ .stop = .end_turn };
    if (c.conv_id) |id| out.stored_id = try a.dupe(u8, id);
    const stopped = sink.stop(sink.ctx);
    if (stopped) {
        out.stop = .cancelled;
    } else if (failed) |e| {
        out.stop = .failed;
        out.why = try std.fmt.allocPrint(a, "the reply failed ({s}); the reason stands in zinc's log", .{@errorName(e)});
    } else if (!held.still(io, root)) {
        out.stop = .failed;
        out.why = try std.fmt.allocPrint(a, "the folder {s} was moved or replaced while it worked.", .{root});
    } else if (c.cut) {
        out.stop = .max_tokens;
    }
    if (out.stop == .end_turn or out.stop == .max_tokens) {
        const last = c.convo.last() orelse return out;
        if (last.plans()) out.plan = try planEntries(a, last.content);
    }
    return out;
}

/// The server with the model, started when there is none (as app/mcp_server/work.zig).
fn server(a: Allocator, env: *const Env, why: *[]const u8) !?running.Target {
    const io = env.io;
    if (env.server) |s| return .{ .port = s.port, .key = s.key, .data = "", .unit = "" };
    const t = running.target(io, a, env.home);
    if (running.probe(a, t.port) != null) return t;
    const dir = @import("../commands/server/load.zig").defaultModelDir(io, a, env.home) catch {
        why.* = "Zinc has no model on this computer yet. The user can run: zn setup";
        return null;
    };
    var err: std.Io.Writer.Allocating = .init(a);
    if (!try @import("../commands/server/autostart.zig").ensureServer(io, a, env.home, t, dir, env.log, &err.writer, .{})) {
        why.* = try std.fmt.allocPrint(a, "Zinc's server did not start.\n{s}", .{try text.utf8Clean(a, err.written())});
        return null;
    }
    return t;
}

/// A plan the reply gave ("## Plan" and its lines, convo.zig): one entry a line, the list
/// lines whole here, a paragraph as one entry while there is no list yet.
pub fn planEntries(a: Allocator, body: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var in_plan = false;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (!in_plan) {
            const head = std.mem.trimStart(u8, line, "# *");
            if (head.len >= 4 and std.ascii.startsWithIgnoreCase(head, "plan") and (head.len == 4 or head[4] == ':' or head[4] == ' ' or head[4] == '*')) in_plan = true;
            continue;
        }
        if (line.len == 0) continue;
        if (out.items.len >= 64) break;
        const item = listItem(line) orelse blk: {
            if (out.items.len > 0) { // a paragraph after the list: not part of an entry
                try out.append(a, try a.dupe(u8, line[0..cs.utf8Cut(line, 400)]));
                break :blk null;
            }
            break :blk line;
        };
        if (item) |s| {
            if (out.items.len >= 64) break;
            try out.append(a, try a.dupe(u8, s[0..cs.utf8Cut(s, 400)]));
        }
    }
    return out.items;
}

fn listItem(line: []const u8) ?[]const u8 {
    if ((std.mem.startsWith(u8, line, "- ") or std.mem.startsWith(u8, line, "* ") or std.mem.startsWith(u8, line, "+ "))) {
        const s = std.mem.trimStart(u8, line[2..], " ");
        return if (s.len > 0) s else null;
    }
    var i: usize = 0;
    while (i < line.len and std.ascii.isDigit(line[i])) i += 1;
    if (i == 0 or i >= line.len) return null;
    if (line[i] != '.' and line[i] != ')') return null;
    const s = std.mem.trimStart(u8, line[i + 1 ..], " ");
    return if (s.len > 0) s else null;
}

test "acp work: a plan's lines are its entries, and only after its heading" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const got = try planEntries(a, "I looked.\n\n## Plan\n1. Change a.txt, then run the tests.\n- Read b.txt\n\nDone when green.\n");
    try std.testing.expectEqual(@as(usize, 3), got.len);
    try std.testing.expectEqualStrings("Change a.txt, then run the tests.", got[0]);
    try std.testing.expectEqualStrings("Read b.txt", got[1]);
    try std.testing.expectEqualStrings("Done when green.", got[2]);
    try std.testing.expectEqual(@as(usize, 0), (try planEntries(a, "no heading\n- not a plan")).len);
    try std.testing.expectEqual(@as(usize, 1), (try planEntries(a, "# **Plan: x**\nDo the thing.")).len);
}
