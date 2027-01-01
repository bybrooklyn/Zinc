//! Zinc's own model on another computer of the user's (over_ssh/). The chat, its files and its tools
//! stay here; what the model reads goes there through ssh. While one is connected, that is where
//! Zinc's own model is: there is one at a time.
const std = @import("std");
const Allocator = std.mem.Allocator;
const libc = @import("../../../operating_systems/pc.zig").c;
const Chat = @import("../repl.zig").Chat;
const Remote = @import("remote.zig").Remote;
const Who = @import("who.zig").Who;
const panel = @import("../screen/panel.zig");
const pick = @import("../slash_commands/prefs.zig").pick;
const turn = @import("../turn.zig");
const hc = @import("../../commands/server/hclient.zig");
const wire = @import("../../other_ai_providers/connection/wire.zig");
const names = @import("../../remote_ssh/names.zig");
const tunnel = @import("../../remote_ssh/tunnel.zig");
const Tunnel = tunnel.Tunnel;
const End = tunnel.End;

pub const id = "ssh"; // of its line in the list of providers

/// ZINC_PORT names a server by hand, and goes first.
pub fn on(w: *const Who) bool {
    return w.s.d.ssh.len > 0 and !by_hand();
}
fn by_hand() bool {
    return libc.getenv("ZINC_PORT") != null;
}

/// The one that is connected; "": none is.
pub fn which(w: *const Who) []const u8 {
    return names.short(w.s.d.ssh);
}

/// Where Zinc's own model runs, for people.
pub fn place(w: *const Who) []const u8 {
    return if (on(w)) which(w) else "this computer";
}

/// Which of the server's tools `r` may add. Its MCP servers stay out from here: they work on that
/// computer's files.
pub fn suit(w: *const Who, r: *Remote) void {
    r.adds = if (on(w)) "[\"web_search\",\"fetch_url\"]" else @import("../coding/coder.zig").keep;
}

/// The tunnel that the requests of `r` go through.
pub fn through(r: *const Remote) ?*Tunnel {
    return if (r.far() != null) null else (r.who orelse return null).tunnel;
}

/// ssh is not there now: the line is broken, or it is being opened.
pub fn broken(r: *const Remote) bool {
    return if (through(r)) |t| t.view().state != .in else false;
}

/// Why nothing of `r` gets there, when the server it had a moment ago does not answer.
pub fn gone(r: *const Remote, buf: []u8) ?[]const u8 {
    const t = through(r) orelse return null;
    const pc = names.short(t.name());
    return (if (t.view().state == .in) std.fmt.bufPrint(buf, "{s} does not run on {s} any more. /model zinc starts it there, /retry asks again.", .{ r.who.?.ownName(), pc }) else std.fmt.bufPrint(buf, "The connection to {s} is broken. Zinc opens it again as soon as it can; /retry asks again.", .{pc})) catch null;
}

/// What is in the way, as a sentence. Words of the other end are in it: no byte of them moves the cursor.
fn why(a: Allocator, w: *const Who, t: *Tunnel, e: End) ![]const u8 {
    return std.fmt.allocPrint(a, "{f}", .{@import("../screen/text.zig").safe(try raw(a, w, t, e))});
}

fn raw(a: Allocator, w: *const Who, t: *Tunnel, e: End) ![]const u8 {
    const pc = names.short(t.name());
    const of = t.said(a);
    return switch (e) {
        .up, .left => "",
        .stopped => std.fmt.allocPrint(a, "{s} does not run on {s}.", .{ w.ownName(), pc }),
        .no_model => std.fmt.allocPrint(a, "Zinc has no model on {s} yet. zn setup gets it there.", .{pc}),
        .failed => std.fmt.allocPrint(a, "{s} did not start on {s}{s}{s}", .{ w.ownName(), pc, if (of.why.len > 0) ": " else ". Its serve.log there has the last lines.", of.why }),
        .old_server => std.fmt.allocPrint(a, "The server that runs on {s} is from an older Zinc, and cannot work for a chat on another computer. End it there with zn stop, then try again.", .{pc}),
        .old_zinc => std.fmt.allocPrint(a, "The Zinc on {s} is older than this one, and does not know how to work for it. Update it there.", .{pc}),
        .no_zinc => std.fmt.allocPrint(a, "ssh got to {s}, but there is no zn. Zinc has to be on both computers.", .{pc}),
        .lost => names.why(a, t.name(), t.view().missing, t.trouble(a)),
    };
}

/// `w.tunnel` and how it stands at its other end; `w.why` says it in words.
fn reach(w: *Who, stop: ?tunnel.Stop, tick: ?tunnel.Tick, start: bool) !End {
    const t = w.tunnel orelse try Tunnel.open(w.io, w.s.d.ssh, w.s.d.ssh_port);
    w.tunnel = t;
    const e = if (start) t.start(stop, tick) else t.reach(stop, tick);
    w.why = try why(w.ar.allocator(), w, t, e);
    if (e == .up and w.s.d.ssh_port != t.there) {
        w.s.d.ssh_port = t.there;
        w.s.save() catch {};
    }
    // (one that has never worked is not tried again by itself)
    if (!t.stays.load(.acquire) and t.view().state == .over) close(w);
    return e;
}

/// The tunnel ends, and with it what ssh started at the other end.
pub fn close(w: *Who) void {
    const t = w.tunnel orelse return;
    t.close();
    w.tunnel = null;
    hc.line_s.store(0, .monotonic);
}

/// `r` uses the server there. What it is like came with the word that it runs: over a slow line each
/// question of its own would cost seconds.
pub fn adopt(w: *Who, r: *Remote) !bool {
    const t = w.tunnel orelse return false;
    if (!t.stays.load(.acquire)) return false;
    const a = w.ar.allocator();
    const of = t.said(a);
    var x: Remote = .{ .gpa = r.gpa, .port = t.here };
    x.read(a, of.props) catch {
        x = Remote.init(r.gpa, a, t.here, null) catch return false;
    };
    r.port = x.port;
    @import("../permissions/here.zig").at(w.io, t.here);
    r.key = null;
    r.model_path = x.model_path;
    if (r.params.given == 0) r.params = x.params;
    suit(w, r);
    hc.line_s.store(20, .monotonic);
    w.found(&x, if (of.model.len > 0) @import("remote_info.zig").modelName(try a.alloc(u8, of.model.len), of.model) else w.ownName());
    if (r.far() == null) w.fit(r, null);
    return true;
}

/// For Who.look.
pub fn look(w: *Who, r: *Remote) !bool {
    return try reach(w, null, null, false) == .up and try adopt(w, r);
}

pub var early_ms: i64 = 4000; // a chat begins after that, also when the line is slower

/// Before the chat has a screen. `.left`: it is not known yet, and the first message waits for it.
/// `say`: a terminal, for when it takes a while. `all`: there is no chat, so it is waited for.
pub fn begin(w: *Who, say: ?*std.Io.Writer, all: bool) !End {
    const Slow = struct {
        out: ?*std.Io.Writer,
        io: std.Io,
        pc: []const u8,
        end: i64,
        said: bool = false,
        fn f(ctx: *anyopaque, secs: i64) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            const o = s.out orelse return;
            if (s.said or secs < 1) return;
            s.said = true;
            o.print("Connecting to {s}", .{s.pc}) catch {};
            o.flush() catch {};
        }
        fn stop(ctx: *anyopaque) bool {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            return @import("../../../operating_systems/shutdown.zig").requested() or wire.ms(s.io) > s.end;
        }
    };
    var s: Slow = .{ .out = say, .io = w.io, .pc = place(w), .end = if (all) std.math.maxInt(i64) else wire.ms(w.io) + early_ms };
    const e = try reach(w, .{ .ctx = &s, .f = Slow.stop }, .{ .ctx = &s, .f = Slow.f }, false);
    if (s.said) {
        try say.?.writeAll("\r\x1b[K");
        try say.?.flush();
    }
    return e;
}

/// What a chat says of a server that it cannot reach, and what helps; "": nothing is wrong.
pub fn trouble(a: Allocator, w: *const Who) ![]const u8 {
    if (!on(w)) return "";
    if (w.why.len == 0) return if (w.tunnel != null) std.fmt.allocPrint(a, "Zinc is still connecting to {s}. Your first message waits for it.", .{which(w)}) else "";
    return std.mem.concat(a, u8, &.{ w.why, " /model zinc tries again." });
}

/// A message, and no server yet: now is the time. False: `w.why`.
pub fn join(w: *Who, r: *Remote, sink: turn.Sink) !bool {
    var x: Wait = .{ .sink = sink, .pc = place(w) };
    const stop, const tick = x.how();
    const e = try reach(w, stop, tick, false);
    if (e == .left) w.why = try std.fmt.allocPrint(w.ar.allocator(), "Zinc was still connecting to {s}.", .{which(w)});
    return e == .up and try adopt(w, r);
}

/// The live line while the chat waits.
const Wait = struct {
    sink: turn.Sink,
    pc: []const u8,
    model: []const u8 = "", // it is being started
    last: i64 = -1,

    fn tick(ctx: *anyopaque, secs: i64) void {
        const x: *Wait = @ptrCast(@alignCast(ctx));
        if (secs == x.last or (x.model.len == 0 and x.last >= 0)) return;
        x.last = secs;
        const f = x.sink.tool_start orelse return;
        var b: [240]u8 = undefined;
        f(x.sink.ctx, (if (x.model.len > 0) std.fmt.bufPrint(&b, "Starting {s} on {s}, {d} s", .{ x.model, x.pc, secs }) else std.fmt.bufPrint(&b, "Connecting to {s}", .{x.pc})) catch return) catch {};
    }

    fn how(x: *Wait) struct { tunnel.Stop, tunnel.Tick } {
        return .{ .{ .ctx = x.sink.ctx, .f = x.sink.stop }, .{ .ctx = x, .f = tick } };
    }
};

/// Zinc's own model answers there, started now if the user wants it. False: it was said why not.
pub fn ready(c: *Chat, w: *Who) !bool {
    var x: Wait = .{ .sink = c.sink(), .pc = place(w) };
    var e = e: {
        defer c.disp.stopLive();
        const stop, const tick = x.how();
        break :e try reach(w, stop, tick, false);
    };
    if (e == .stopped) if (c.disp.panel) |show| {
        const i = try pick(c, show, .{
            .text = try std.fmt.allocPrint(w.ar.allocator(), "{s} does not run on {s}. Start it there?", .{ w.ownName(), x.pc }),
            .choices = &.{ .{ .label = "Start it", .note = "It takes up to 22 GB of memory there, and goes on running after this chat. zn stop ends it there." }, .{ .label = "Not now" } },
            .other = "",
        });
        if (i != 0) return false;
        x.model = w.ownName();
        x.last = -1;
        defer c.disp.stopLive();
        const stop, const tick = x.how();
        e = try reach(w, stop, tick, true);
    };
    if (e == .up and try adopt(w, c.eng.remote)) return true;
    if (w.why.len > 0) try c.note("{s}", .{w.why});
    return false;
}

/// The line in /providers. `given`: a name that is known already. Its id: Zinc's own model answers there.
pub fn connect(c: *Chat, w: *Who, a: Allocator, show: anytype, given: []const u8) !?[]const u8 {
    if (w.s.d.ssh.len > 0 and given.len == 0) switch (try pick(c, show, .{
        .text = try std.fmt.allocPrint(a, "{s} on {s}", .{ w.ownName(), which(w) }),
        .choices = &.{ .{ .label = "Use it" }, .{ .label = "Another computer" }, .{ .label = "Remove it", .note = "Zinc's own model is looked for on this computer again." }, .{ .label = "Back" } },
        .other = "",
    }) orelse 3) {
        0 => return if (try ready(c, w)) id else null,
        1 => {},
        2 => {
            try remove(c, w);
            return null;
        },
        else => return null,
    };
    if (by_hand()) {
        try c.note("ZINC_PORT is set, and names the server by hand. Start zinc without it to connect another computer.", .{});
        return null;
    }
    var wrong: []const u8 = "";
    var s = given;
    while (true) {
        if (s.len == 0) {
            const q = [_]panel.Question{.{ .text = "Which computer has Qwen4?", .note = if (wrong.len > 0) wrong else "As you type it after ssh. Zinc uses ssh's own keys, and asks for no password.", .choices = &.{}, .other = "you@computer" }};
            var p: panel.Panel = .init(c.gpa, "", &q);
            p.own = true;
            defer p.deinit();
            show.f(show.ctx, &p);
            if (p.state != .done or p.words(0).len == 0) return null;
            s = try a.dupe(u8, p.words(0));
        }
        const to = try names.computer(a, s) orelse {
            wrong = "That is not a name ssh can use. It looks like this: you@computer";
            s = "";
            continue;
        };
        s = "";
        const t = try Tunnel.open(w.io, to, 0);
        const e = e: {
            var x: Wait = .{ .sink = c.sink(), .pc = names.short(to) };
            defer c.disp.stopLive();
            const stop, const tick = x.how();
            break :e t.reach(stop, tick);
        };
        switch (e) {
            .left, .lost, .old_zinc, .no_zinc => {
                const said = why(a, w, t, e) catch "";
                t.close();
                if (said.len > 0) try c.note("{s}", .{said});
                return null; // (to the list, which has room for it)
            },
            else => {},
        }
        leave(c, w);
        w.tunnel = t;
        w.s.d.ssh = try w.ar.allocator().dupe(u8, to);
        w.s.d.ssh_port = t.there;
        w.installed = true;
        try w.s.save();
        return if (try ready(c, w)) id else null;
    }
}

/// The server that the chat had is not Zinc's own any more.
fn leave(c: *Chat, w: *Who) void {
    const r = c.eng.remote;
    r.settle(0, null);
    close(w);
    w.zinc = false;
    w.home = .{};
    w.why = "";
    r.port = 0;
    r.key = null;
}

fn remove(c: *Chat, w: *Who) !void {
    const pc = which(w);
    leave(c, w);
    w.s.d.ssh = "";
    w.s.d.ssh_port = 0;
    w.installed = w.local;
    try w.s.save();
    suit(w, c.eng.remote);
    const own = w.now.load(.acquire) == null;
    if (try w.look(c.eng.remote) and own) w.fit(c.eng.remote, null);
    try c.changed();
    try c.note("{s} is removed.{s}", .{ pc, if (!own) "" else if (w.zinc) " Zinc's own model answers on this computer again." else " Nobody answers now: /model picks one." });
}

test {
    _ = tunnel;
    _ = @import("other_pc_test.zig");
}
