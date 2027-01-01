//! Zinc's own server comes up behind the chat. The chat stands at once; a message waits until the
//! model does (loop.zig holds it and draws the bar), or with a model picked in a running chat that
//! one answers until then. Everything here is for the chat's thread but `Begin.run`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const libc = @import("../../../operating_systems/pc.zig").c;
const Chat = @import("../repl.zig").Chat;
const Who = @import("who.zig").Who;
const State = @import("../../../engine/memory_planner/loading.zig").State;
const engine = @import("../../../engine/models/qwen4/model.zig");
const pm = @import("../../../engine/memory_planner/placement_mac.zig");
const rb = @import("../../../engine/memory_planner/ram_budget.zig");
const running = @import("../../commands/server/running.zig");
const launch = @import("../../commands/server/launch.zig");
const own_start = @import("own_start.zig");
const loading = @import("../screen/loading.zig");
const models = @import("models.zig");
const prefs = @import("../slash_commands/prefs.zig");
const term = @import("../screen/term.zig");
const win = @import("builtin").os.tag == .windows;
const GiB = 1 << 30;

/// How a chat gets Zinc's own model when no server runs: not at all, now, or once the user said yes.
pub const How = enum { no, now, ask };

pub const name = "Qwen4"; // short, for a row
pub var exe: ?[]const u8 = null; // (tests) in place of `zn serve`
/// `zn serve`'s own arguments, for a chat that named its model (chat.zig).
pub var serve_args: []const []const u8 = &.{};

pub const Begin = struct {
    load: loading.Load = .{},
    io: std.Io,
    home: []const u8,
    port: u16,
    always: bool, // it goes on after this chat
    picked: bool, // another model answers until it stands
    force: bool = false, // /model qwen force: skip the soft memory guards (launch.zig)
    state: std.atomic.Value(enum(u8) { loads, up, failed }) = .init(.loads),
    why: []const u8 = "", // it failed: launch.zig's
    told: bool = false, // the chat's thread knows (the composer's)

    fn run(g: *Begin) void {
        var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer ar.deinit();
        var b: [256]u8 = undefined;
        var none: std.Io.Writer.Discarding = .init(&b); // (its words are for a start without a chat)
        var why: []const u8 = "";
        const ok = launch.ensureServerOpts(g.io, ar.allocator(), g.home, g.port, serve_args, &none.writer, .{ .exe_override = exe, .own = true, .poll_ms = 100, .load = &g.load, .why = &why, .force = g.force }) catch false;
        if (why.len == 0 and g.load.quit.load(.acquire)) why = "stopped while it was loading";
        if (why.len == 0 and !ok) why = "no reason was reported by its server";
        g.why = std.heap.page_allocator.dupe(u8, why) catch "";
        if (ok) g.warm(&ar);
        g.state.store(if (ok and !g.load.quit.load(.acquire)) .up else .failed, .release);
        term.ring();
    }

    /// It answers before all of the model is in memory: the first reply would be a slow one.
    fn warm(g: *Begin, ar: *std.heap.ArenaAllocator) void {
        for (0..1200) |_| {
            _ = ar.reset(.retain_capacity);
            if (g.load.quit.load(.acquire)) return;
            const w = (running.probe(ar.allocator(), g.port) orelse return).get("warming") orelse return;
            if (w != .object) return;
            g.load.set(.{ .done = whole(w.object.get("done_bytes")), .total = whole(w.object.get("total_bytes")) });
            std.Io.sleep(g.io, .fromMilliseconds(100), .awake) catch return;
        }
    }

    fn whole(v: ?std.json.Value) u64 {
        const x = v orelse return 0;
        return if (x == .integer) @intCast(@max(0, x.integer)) else 0;
    }
};

/// The one that is on its way, or has come and the chat has not taken it yet. (Never freed: who
/// draws may still look at the last one.)
pub var now: std.atomic.Value(?*Begin) = .init(null);

/// The messages of this chat wait for it.
pub fn holds(c: *const Chat) bool {
    if (now.load(.acquire) == null) return false;
    return c.eng == .remote and c.eng.remote.far() == null;
}

// ---- memory ----

pub const Room = struct {
    takes: u64,
    free: u64,
    no: []const u8 = "", // why it would not start
    hard: bool = false, // a Mac too small for the minimum: force keeps this refusal

    /// "It takes about 14 GB of memory, and 18 GB is free now."
    pub fn line(r: Room, a: Allocator) ![]const u8 {
        const slow = r.free < r.takes;
        return std.fmt.allocPrint(a, "It takes about {d:.0} GB of memory{s} {d:.0} GB is free now{s}.", .{ gib(r.takes), if (slow) "." else ", and", @floor(gib(r.free)), if (slow) ", so it would be slower" else "" });
    }
};

fn gib(n: u64) f64 {
    return @as(f64, @floatFromInt(n)) / GiB;
}

/// Tests set what is free.
pub var free_now: ?u64 = null;

pub fn room(a: Allocator, io: std.Io) !Room {
    const z = engine.placement.qwen4;
    if (@import("builtin").os.tag.isDarwin()) if (@import("../../../operating_systems/os.zig").macMem()) |m| {
        const p = pm.plan(z, .{ .ram = m.total, .working_set = 0 }, engine.placement.working, null);
        const free = free_now orelse m.avail;
        const s = pm.start(m.total, free, null);
        var w: std.Io.Writer.Allocating = .init(a);
        try pm.refuse(s, if (s == .busy) @import("../../setup/mac_start.zig").biggest(a, io) catch "" else "", &w.writer);
        return .{ .takes = p.trunk + p.runtime + p.b.experts + p.b.ple + p.b.kv, .free = free, .no = std.mem.trim(u8, launch.lastWord(w.written()), " "), .hard = s == .small };
    };
    const p: rb.Params = .{};
    const free = free_now orelse @import("../../commands/server/load.zig").availableRam(io);
    return judge(a, z.experts_file + p.ple_max + z.conv_fixed + engine.placement.working * z.conv_tok, rb.minimum(z, p) + rb.ladder_target, free);
}

fn judge(a: Allocator, takes: u64, least: u64, free: u64) !Room {
    return .{ .takes = takes, .free = free, .no = if (free == 0 or free >= least) "" else try std.fmt.allocPrint(a, "{d:.1} GB of memory is free and Qwen4 needs {d:.1}. Close some programs and try again", .{ gib(free), gib(least) }) };
}

// ---- the start ----

/// It starts now. `picked`: another model answers until it stands.
fn go(c: *Chat, w: *Who, picked: bool, force: bool) !void {
    const pa = std.heap.page_allocator;
    const home = try pa.dupe(u8, std.fs.path.dirname(w.data) orelse return error.NoHome);
    const g = try pa.create(Begin);
    g.* = .{ .io = w.io, .home = home, .port = running.target(w.io, w.ar.allocator(), home).port, .always = c.own_always, .picked = picked, .force = force };
    if (c.eng.remote.far() == null) c.eng.remote.port = 0; // (where one was that is gone)
    (try std.Thread.spawn(.{}, Begin.run, .{g})).detach();
    now.store(g, .release);
    term.ring();
}

/// Who else can answer here, by its name in the store.
fn other(w: *Who) ?[]const u8 {
    if (w.s.d.main) |m| if (w.s.d.pick(m) != null) return m;
    return w.fallback();
}

fn labelOf(w: *Who, by: []const u8) []const u8 {
    return if (w.s.d.pick(by)) |p| p.model.label() else by;
}

/// `by` answers in this chat. What the next one begins with stays as it was.
fn give(c: *Chat, w: *Who, by: []const u8) !void {
    w.answers(c.eng.remote, try w.conn(by) orelse return error.NoModel);
    @import("thinks.zig").follow(w, &c.convo);
    try c.changed();
    c.weigh();
}

/// One that is just ending still holds its memory.
fn waitForOld(a: Allocator, w: *Who) void {
    const home = std.fs.path.dirname(w.data) orelse return;
    running.waitForOld(w.io, a, home, running.target(w.io, a, home).port);
}

/// The beginning of a chat that Zinc's own model is to answer.
pub fn first(c: *Chat, how: How) !void {
    if (c.eng != .remote or how == .no) return;
    const w = c.eng.remote.who orelse return;
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    waitForOld(a, w);
    const r = try room(a, w.io);
    const else_ = other(w);
    if (r.no.len > 0) {
        const said = try own_start.sentence(a, w.ownName(), r.no);
        w.why = try w.ar.allocator().dupe(u8, said); // (a message that nobody answers says it again)
        if (else_) |by| {
            try give(c, w, by);
            return c.note("{s}. {s} answers here until then; /model qwen force starts it again, without the memory check.", .{ std.mem.trimEnd(u8, said, "."), labelOf(w, by) });
        }
        return c.note("{s}. /model qwen force starts it again, without the memory check.", .{std.mem.trimEnd(u8, said, ".")});
    }
    if (how == .ask and !c.own_always) if (else_) |by| if (c.disp.panel) |show| {
        const yes = try prefs.pick(c, show, .{
            .text = "Start " ++ name ++ " when you type zn chat?",
            .note = try r.line(a),
            .choices = &.{ .{ .label = "Yes, always" }, .{ .label = "Yes, this time" }, .{ .label = try std.fmt.allocPrint(a, "No, {s} answers", .{labelOf(w, by)}) } },
            .other = "",
        }) orelse 2;
        if (yes == 2) return give(c, w, by);
        if (yes == 0) {
            c.own_always = true;
            prefs.save(a, c, "{\"chat\":{\"own\":\"always\"}}") catch try c.note("That could not be saved, so it is asked again the next time.", .{});
        }
    };
    if (comptime @import("builtin").os.tag == .macos) try headNote(c, a, w);
    try formerNote(c, a, w);
    try go(c, w, false, false);
}

/// The former default is installed: said once, with how to get the new one.
fn formerNote(c: *Chat, a: Allocator, w: *Who) !void {
    const former = @import("../../commands/make_models/former.zig");
    const pkg = try std.fmt.allocPrint(a, "{s}/models/zir", .{w.data});
    if (!former.isPackage(w.io, c.gpa, pkg)) return;
    const told = try std.fmt.allocPrint(a, "{s}/new-model.told", .{w.data});
    const f = std.Io.Dir.cwd().createFile(w.io, told, .{ .exclusive = true }) catch return;
    f.close(w.io);
    try c.note("{s}", .{former.line["zn: ".len..]});
}

/// A Mac without the draft head writes slower, and nothing else would say why.
fn headNote(c: *Chat, a: Allocator, w: *Who) !void {
    const small = @import("../../commands/make_models/small_head.zig");
    const home = std.fs.path.dirname(w.data) orelse return;
    const pkg = try std.fmt.allocPrint(a, "{s}/models/zir", .{w.data});
    if (try small.lack(w.io, a, home, pkg)) |l| try c.note("{s}", .{small.lackLine(l)});
}

/// It was picked in a chat (models.zig). Null: it is on its way; else why it is not.
pub fn pick(c: *Chat, w: *Who, a: Allocator, force: bool) !?[]const u8 {
    if (now.load(.acquire)) |g| {
        g.picked = c.eng.remote.far() != null;
        return null;
    }
    waitForOld(a, w);
    const r = try room(a, w.io);
    // forced: the soft estimate is skipped; a Mac too small for the minimum is kept
    if (r.no.len > 0 and !(force and !r.hard)) return try own_start.sentence(a, w.ownName(), r.no);
    try go(c, w, c.eng.remote.far() != null, force);
    return null;
}

pub fn say(c: *Chat, w: *Who) !void {
    if (c.eng.remote.far() == null) return; // (the bar says it)
    try c.note("{s} is loading. {s} answers until it stands.", .{ w.ownName(), w.label() });
}

/// Another model was chosen meanwhile: it goes on loading, and does not take the chat.
pub fn turned(c: *Chat) void {
    _ = c;
    if (now.load(.acquire)) |g| g.picked = false;
}

pub const End = enum { stands, back }; // back: what waits goes into the line again

/// It stands, or it will not.
pub fn over(c: *Chat) !End {
    const g = now.load(.acquire) orelse return .stands;
    const w = c.eng.remote.who.?;
    const r = c.eng.remote;
    if (g.state.load(.acquire) == .up and try w.look(r)) {
        const takes = g.picked;
        if (r.far() == null) {
            w.fit(r, null);
            @import("thinks.zig").follow(w, &c.convo);
            try c.changed();
            c.weigh();
        }
        now.store(null, .release);
        if (takes and r.far() != null) try models.answersNow(c, w);
        return .stands;
    }
    now.store(null, .release);
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const gw = if (g.why.len > 0) g.why else "it started, but it does not answer";
    w.why = try own_start.sentence(w.ar.allocator(), w.ownName(), gw); // (a message that nobody answers says it again)
    const said = std.mem.trimEnd(u8, w.why, ".");
    const hint = if (g.force) "" else " /model qwen force tries again, skipping the soft memory guards.";
    if (r.far() != null) {
        try c.note("{s}.{s}", .{ said, hint });
        return .stands;
    }
    if (other(w)) |by| if (c.disp.panel) |show| {
        const i = try prefs.pick(c, show, .{ .text = try std.fmt.allocPrint(a, "{s}. Let {s} answer?", .{ said, labelOf(w, by) }), .choices = &.{ .{ .label = "Yes" }, .{ .label = "No", .note = if (g.force) "Your message goes back into the line, and /model starts it again." else "Your message goes back into the line, and /model qwen force starts it again, skipping the soft guards." } }, .other = "" });
        if (i == 0) {
            try give(c, w, by);
            return .stands;
        }
        return .back;
    };
    try c.note("{s}.{s}", .{ said, hint });
    return .back;
}

/// The chat is over while it loads: without "always" the server is not wanted any more.
pub fn leave() void {
    const g = now.load(.acquire) orelse return;
    if (g.always or g.state.load(.acquire) != .loads) return;
    g.load.quit.store(true, .release);
    const pid = g.load.pid.load(.acquire);
    if (!win and pid > 0) _ = libc.kill(pid, .TERM);
    for (0..60) |_| { // (its thread sees it at its next look, and ends one that has only just begun)
        if (g.state.load(.acquire) != .loads) return;
        std.Io.sleep(g.io, .fromMilliseconds(10), .awake) catch return;
    }
}

/// In a terminal without a line editor: as before, with a line that says how long it takes.
pub fn plainly(c: *Chat, how: How) !void {
    if (c.eng != .remote or how == .no) return;
    const r = c.eng.remote;
    const w = r.who orelse return;
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const home = std.fs.path.dirname(w.data) orelse return;
    var why: []const u8 = "";
    const up = try launch.ensureServerOpts(w.io, a, home, running.target(w.io, a, home).port, serve_args, c.disp.out, .{ .exe_override = exe, .own = true, .why = &why });
    if (up and try w.look(r)) {
        w.fit(r, null);
        return c.changed();
    }
    if (why.len == 0) why = if (up) "it started, but it does not answer" else "no reason was reported by its server";
    const said = std.mem.trimEnd(u8, try own_start.sentence(a, w.ownName(), why), ".");
    if (other(w)) |by| {
        try give(c, w, by);
        try c.note("{s}. {s} answers here until then; /model qwen force starts it again.", .{ said, labelOf(w, by) });
    } else try c.note("{s}. /model qwen force tries again, skipping the soft memory guards.", .{said});
}

test "begin: how much memory it takes and what is free, and when it is too little" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try t.expectEqualStrings("It takes about 14 GB of memory, and 18 GB is free now.", try (try judge(a, 14 * GiB, 5 * GiB, 18 * GiB + GiB / 2)).line(a));
    try t.expectEqualStrings("It takes about 14 GB of memory. 9 GB is free now, so it would be slower.", try (try judge(a, 14 * GiB, 5 * GiB, 9 * GiB)).line(a));
    const short = try judge(a, 14 * GiB, 5 * GiB, 3 * GiB);
    const no = short.no;
    try t.expectEqualStrings("3.0 GB of memory is free and Qwen4 needs 5.0. Close some programs and try again", no);
    try t.expect(!short.hard); // (an estimate: /model qwen force skips it)
    try t.expect((try judge(a, 14 * GiB, 5 * GiB, 0)).no.len == 0); // (not known)
    if (@import("builtin").os.tag == .linux) try t.expect(gib((try room(a, t.io)).takes) > 13 and gib((try room(a, t.io)).takes) < 15);
}

test {
    _ = loading;
    _ = @import("begin_test.zig");
}
