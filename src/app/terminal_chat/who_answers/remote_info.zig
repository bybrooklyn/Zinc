//! What the chat shows about the server it talks to: the banner line, /stats, /model.
const std = @import("std");
const Remote = @import("remote.zig").Remote;
const Chat = @import("../repl.zig").Chat;
const running = @import("../../commands/server/running.zig");
const text = @import("../screen/text.zig");
const status = @import("../permissions/status.zig");
const count = @import("../screen/stats.zig").count;
const quota_zig = @import("../../other_ai_providers/formats/quota.zig");
const who_zig = @import("who.zig");
const term = @import("../screen/term.zig");

/// "~/code/app": a path under HOME said shorter.
pub fn short(buf: []u8, path: []const u8) []const u8 {
    const home = @import("../../../config.zig").userHome(std.mem.span(@import("../../../operating_systems/pc.zig").c.getenv("HOME") orelse ""));
    if (home.len > 1 and std.mem.eql(u8, path, home)) return "~";
    const in = home.len > 1 and std.mem.startsWith(u8, path, home) and path.len > home.len and std.fs.path.isSep(path[home.len]);
    return if (in) std.fmt.bufPrint(buf, "~{s}", .{path[home.len..]}) catch path else path;
}

/// "1.1.3"; a build between two releases says how many commits it is past the last: "1.1.3+346".
/// `commit`: what git describe gave ("v1.1.3-346-gae0e9a87cca4").
pub fn build(buf: []u8, version: []const u8, commit: []const u8) []const u8 {
    var it = std.mem.splitBackwardsScalar(u8, if (std.mem.endsWith(u8, commit, "-dirty")) commit[0 .. commit.len - 6] else commit, '-');
    const hash = it.first();
    const n = it.next() orelse return version;
    if (hash.len < 5 or hash[0] != 'g' or it.next() == null) return version;
    _ = std.fmt.parseInt(u32, n, 10) catch return version;
    return std.fmt.bufPrint(buf, "{s}+{s}", .{ version, n }) catch version;
}

/// Under the name and the folder: that there is no work on files here.
pub fn banner(c: *Chat) !void {
    if (c.coder == null) try c.note("No project here, so no work on files. Start zinc in one.", .{});
}

/// What stands around the line: what goes on over it, where you are under it.
pub const Bar = struct {
    nb: [256]u8 = undefined,
    nn: usize = 0,
    tb: [1536]u8 = undefined,
    tn: usize = 0,
    tokens: usize = 0,
    read: [2]usize = .{ 0, 0 },
    since: i64 = 0, // the step that runs
    qb: [1200]u8 = undefined,
    qn: usize = 0,
    ab: [1200]u8 = undefined, // rows over the live line: the steps of this turn
    an: usize = 0,
    rb: [700]u8 = undefined,
    line: status.Line = .{},
    rn: usize = 0,
    wn: usize = 0, // so much of it is who answers

    /// `of`: whose work shows, the chat's own or a subagent's (pane.zig).
    pub fn fill(b: *Bar, c: *Chat, of: *@import("../screen/display.zig").Display, cols: usize) void {
        const wide = @min(cols, @import("../screen/screen.zig").cap) -| 4;
        const n = of.now(&b.nb, &b.tb, &b.qb, wide);
        b.an = of.stepsAbove(&b.ab, wide).len;
        b.nn = n.what.len;
        b.tn = n.thought.len;
        b.tokens = n.tokens;
        b.read = n.read;
        b.qn = n.tail.len;
        b.since = n.since;
        const d = &c.disp;
        const who = if (c.eng == .remote) c.eng.remote.who else null;
        const root = if (c.coder) |k| k.project.root else "";
        b.line.look(c.gpa, c.io, if (who) |x| x.data else "", root, if (c.coder) |k| k.allow_file else "", term.nowMs());
        b.line.mine.take();
        var w: std.Io.Writer = .fixed(&b.rb);
        b.wn = 0;
        for (b.line.parts()) |p| {
            var pb: [600]u8 = undefined;
            var part: std.Io.Writer = .fixed(&pb);
            var u: [16]u8 = undefined;
            var l: [16]u8 = undefined;
            var l_name: [160]u8 = undefined;
            var u_ram: [32]u8 = undefined;
            switch (p) {
                .model => part.writeAll(@import("../screen/wrap.zig").truncate(&l_name, if (who) |x| x.label() else c.info.model, 40)) catch {},
                .speed => if (d.rate > 0) speed(&part, d.rate),
                .context => if (d.ctx_limit > 0 and d.ctx_used > 0) {
                    part.print("{s} of {s}", .{ count(&u, d.ctx_used), @import("../screen/stats.zig").size(&l, d.ctx_limit) }) catch {};
                } else if (d.ctx_used > 0) part.print("{s} tokens", .{count(&u, d.ctx_used)}) catch {},
                .cost => if (who) |x| {
                    var m: [96]u8 = undefined;
                    const gone = x.forgotten(&m, d.ctx_used, cols);
                    part.writeAll(if (gone.len > 0) gone else x.bill(&m)) catch {};
                },
                .folder => if (root.len > 0) {
                    var sb: [600]u8 = undefined;
                    var cut: [200]u8 = undefined;
                    const at = short(&sb, root);
                    const shown = if (text.width(at) <= 30) at else std.fmt.bufPrint(&cut, "…/{s}", .{std.fs.path.basename(at)}) catch at;
                    part.print("{f}", .{text.safe(shown)}) catch {};
                },
                .branch => if (b.line.branch().len > 0) part.print("branch {f}", .{text.safe(b.line.branch())}) catch {},
                .ram => if (b.line.ram > 0) part.writeAll(status.free(&u_ram, "RAM", b.line.ram)) catch {},
                .vram => if (status.vram.free() > 0) part.writeAll(status.free(&u_ram, "VRAM", status.vram.free() << 20)) catch {},
                .own1, .own2, .own3, .own4 => b.line.mine.write(&part, p),
            }
            const s = part.buffered();
            if (s.len == 0) continue;
            if (w.end == 0 and p == .model) b.wn = s.len;
            w.print("{s}{s}", .{ if (w.end > 0 and !std.mem.endsWith(u8, w.buffered(), text.sep)) text.sep else "", s }) catch {};
        }
        b.rn = std.mem.trimEnd(u8, w.buffered(), " ").len;
    }

    /// Another one: something in it reads differently now.
    pub fn hash(b: *const Bar) u64 {
        var h = std.hash.Wyhash.init(0);
        for ([_][]const u8{ b.now(), b.thought(), b.tail(), b.steps(), b.right(), std.mem.asBytes(&b.tokens), std.mem.asBytes(&b.read) }) |s| {
            h.update(s);
            h.update("\x00");
        }
        return h.final();
    }

    pub fn now(b: *const Bar) []const u8 {
        return b.nb[0..b.nn];
    }
    pub fn thought(b: *const Bar) []const u8 {
        return b.tb[0..b.tn];
    }
    pub fn tail(b: *const Bar) []const u8 {
        return b.qb[0..b.qn];
    }
    pub fn steps(b: *const Bar) []const u8 {
        return b.ab[0..b.an];
    }
    pub fn right(b: *const Bar) []const u8 {
        return b.rb[0..b.rn];
    }
};

/// "3.2s", "42s", "3m 05s".
pub fn took(buf: []u8, ms: i64) []const u8 {
    const s: u64 = @intCast(@max(0, @divTrunc(ms, 1000)));
    return (if (s < 10) std.fmt.bufPrint(buf, "{d}.{d}s", .{ s, @as(u64, @intCast(@max(0, @mod(ms, 1000)))) / 100 }) else if (s < 60) std.fmt.bufPrint(buf, "{d}s", .{s}) else std.fmt.bufPrint(buf, "{d}m {d:0>2}s", .{ s / 60, s % 60 })) catch "";
}

/// "qwen4-35b-a3b" as people write it: Qwen4-35B-A3B.
pub fn modelName(buf: []u8, id: []const u8) []const u8 {
    if (id.len > buf.len) return id;
    for (id, 0..) |b, i| {
        const first = i == 0 or id[i - 1] == '-';
        const size = b == 'b' and i > 0 and std.ascii.isDigit(id[i - 1]) and (i + 1 == id.len or id[i + 1] == '-');
        buf[i] = if (first or size) std.ascii.toUpper(b) else b;
    }
    return buf[0..id.len];
}

fn int(o: std.json.ObjectMap, k: []const u8) i64 {
    const v = o.get(k) orelse return 0;
    return if (v == .integer) v.integer else 0;
}

pub fn cost(r: *Remote, c: *Chat) !void {
    const w = r.who orelse return;
    if (w.spent() == 0) return;
    var m: [24]u8 = undefined;
    var l: [24]u8 = undefined;
    const last = if (c.times.paid > 0) w.price(&l, c.times.paid) else "";
    try c.note("cost          {s}, by the providers' own prices{s}{s}", .{ w.bill(&m), if (last.len > 0) "; the last answer " else "", last });
}

/// Subscription use, asked only here, when /usage (/cost) is run: one line per connected
/// provider that has such a plan, and a plain word where it could not be read.
pub fn quota(r: *Remote, c: *Chat) !void {
    const w = r.who orelse return;
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const now_s: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(c.io).nanoseconds, std.time.ns_per_s));
    for (w.s.d.providers) |*p| {
        if (std.mem.eql(u8, p.id, "opencode-go")) {
            const entry = p.entry();
            const key: ?[]const u8 = switch (p.key) {
                .stored => w.keys.get(a, p.id),
                .env => who_zig.envKey(&entry),
                else => null,
            };
            const k = key orelse continue;
            if (k.len == 0) continue;
            switch (try quota_zig.go(a, &w.wire, &entry, k, null)) {
                .plan => |plan| try c.note("{s}", .{try quota_zig.line(a, entry.name, plan, now_s, w.planSpent())}),
                .no_plan => {},
                .failed => try c.note("OpenCode Go: usage could not be read", .{}),
            }
        } else if (std.mem.eql(u8, p.id, "chatgpt")) {
            if (p.key != .sign_in) continue;
            if (w.keys.get(a, p.id) == null) continue; // nobody is signed in
            const h = try w.holder();
            const token = h.token(a, false, null) catch {
                try c.note("ChatGPT: usage could not be read", .{});
                continue;
            };
            switch (try quota_zig.chatgpt(a, &w.wire, token, null)) {
                .plan => |plan| try c.note("{s}", .{try quota_zig.line(a, "ChatGPT", plan, now_s, 0)}),
                .no_plan, .failed => try c.note("ChatGPT: usage could not be read", .{}),
            }
        }
    }
}

/// How much of a plan one provider has used, short: "38% used", "used up"; "": it has no such
/// plan, or it could not be read. Asked when the Models screen opens, as quota() asks for /usage.
pub fn shortUse(w: *who_zig.Who, a: std.mem.Allocator, id: []const u8) []const u8 {
    if (std.mem.eql(u8, id, "opencode-go")) {
        const p = w.s.d.provider(id) orelse return "";
        const entry = p.entry();
        const key: ?[]const u8 = switch (p.key) {
            .stored => w.keys.get(a, p.id),
            .env => who_zig.envKey(&entry),
            else => null,
        };
        const k = key orelse return "";
        if (k.len == 0) return "";
        switch (quota_zig.go(a, &w.wire, &entry, k, null) catch return "") {
            .plan => |plan| return firstMeter(a, plan),
            else => return "",
        }
    }
    if (std.mem.eql(u8, id, "chatgpt")) {
        const p = w.s.d.provider(id) orelse return "";
        if (p.key != .sign_in) return "";
        if (w.keys.get(a, p.id) == null) return "";
        const h = w.holder() catch return "";
        const token = h.token(a, false, null) catch return "";
        switch (quota_zig.chatgpt(a, &w.wire, token, null) catch return "") {
            .plan => |plan| return firstMeter(a, plan),
            else => return "",
        }
    }
    return "";
}

fn firstMeter(a: std.mem.Allocator, plan: quota_zig.Plan) []const u8 {
    if (plan.meters.len == 0) return "";
    const m = plan.meters[0];
    return if (m.limited) "used up" else std.fmt.allocPrint(a, "{d:.0}% used", .{m.percent}) catch "";
}

/// The server's counters from /health.
pub fn stats(r: *Remote, c: *Chat) !void {
    var arena = std.heap.ArenaAllocator.init(r.gpa);
    defer arena.deinit();
    if (r.port == 0) return;
    const h = running.probe(arena.allocator(), r.port) orelse return if (@import("other_pc.zig").through(r) != null) c.fail("Zinc's server on {s} does not answer", .{@import("other_pc.zig").place(r.who.?)}) else c.fail("the server at port {d} does not answer", .{r.port});
    var live: usize = 0;
    if (h.get("sessions")) |s| if (s == .array) for (s.array.items) |x| {
        if (x != .object) continue;
        if (int(x.object, "tokens") > 0) live += 1;
    };
    var b: [16]u8 = undefined;
    try c.note("the server    {d} chat{s} held, {s} tokens written since it started", .{ live, if (live == 1) "" else "s", @import("../screen/stats.zig").count(&b, @intCast(@max(0, int(h, "tokens_generated")))) });
}

pub fn rate(h: std.json.ObjectMap) f64 {
    const v = h.get("last_tok_s") orelse return 0;
    return switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => 0,
    };
}

test "rate and int read only the numeric counters they promise" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const pa = arena.allocator();
    const obj = struct {
        fn of(pa2: std.mem.Allocator, js: []const u8) std.json.ObjectMap {
            const v = std.json.parseFromSliceLeaky(std.json.Value, pa2, js, .{}) catch unreachable;
            return if (v == .object) v.object else .empty;
        }
    };
    try std.testing.expectEqual(@as(f64, 12.5), rate(obj.of(pa, "{\"last_tok_s\":12.5}")));
    try std.testing.expectEqual(@as(f64, 7), rate(obj.of(pa, "{\"last_tok_s\":7}")));
    try std.testing.expectEqual(@as(f64, 0), rate(obj.of(pa, "{}")));
    try std.testing.expectEqual(@as(f64, 0), rate(obj.of(pa, "{\"last_tok_s\":\"fast\"}")));
    try std.testing.expectEqual(@as(f64, 0), rate(obj.of(pa, "{\"last_tok_s\":true}")));
    try std.testing.expectEqual(@as(f64, 0), rate(obj.of(pa, "{\"last_tok_s\":null}")));
    // int: integers pass (sign included), everything else reads as 0
    try std.testing.expectEqual(@as(i64, 42), int(obj.of(pa, "{\"n\":42}"), "n"));
    try std.testing.expectEqual(@as(i64, -3), int(obj.of(pa, "{\"n\":-3}"), "n"));
    try std.testing.expectEqual(@as(i64, 0), int(obj.of(pa, "{\"n\":1.9}"), "n"));
    try std.testing.expectEqual(@as(i64, 0), int(obj.of(pa, "{\"n\":\"42\"}"), "n"));
    try std.testing.expectEqual(@as(i64, 0), int(obj.of(pa, "{}"), "n"));
}

pub fn model(r: *Remote, c: *Chat) !void {
    var b: [16]u8 = undefined;
    try c.note("model     {s}", .{r.model_path});
    try c.note("server    http://127.0.0.1:{d}, {d} chat{s} at once", .{ r.port, r.slots, if (r.slots == 1) "" else "s" });
    try c.note("context   up to {s} tokens, {s}", .{ @import("../screen/stats.zig").count(&b, r.n_ctx), if (r.vision) "pictures too" else "no pictures" });
}

/// "84 tok/s ": three places for the number, so that what stands behind it stays where it is.
fn speed(w: *std.Io.Writer, a_second: f64) void {
    const n: u32 = @round(std.math.clamp(a_second, 0, 999));
    const room: usize = if (n < 10) 2 else if (n < 100) 1 else 0;
    w.print("{d} tok/s{s}" ++ text.sep, .{ n, "  "[0..room] }) catch {};
}
