//! What the chat shows about the server it talks to: the banner line, /stats, /model.
const std = @import("std");
const Remote = @import("remote.zig").Remote;
const Chat = @import("repl.zig").Chat;
const running = @import("../running.zig");
const files = @import("files.zig");
const text = @import("text.zig");
const count = @import("stats.zig").count;

/// "~/code/app": a path under HOME said shorter.
fn short(buf: []u8, path: []const u8) []const u8 {
    const home = std.mem.span(std.c.getenv("HOME") orelse "");
    if (home.len > 1 and std.mem.eql(u8, path, home)) return "~";
    const in = home.len > 1 and std.mem.startsWith(u8, path, home) and path.len > home.len and path[home.len] == '/';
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

test "chat info: which build it is" {
    var b: [48]u8 = undefined;
    try std.testing.expectEqualStrings("1.1.3", build(&b, "1.1.3", "v1.1.3"));
    try std.testing.expectEqualStrings("1.1.3+346", build(&b, "1.1.3", "v1.1.3-346-gae0e9a87cca4"));
    try std.testing.expectEqualStrings("1.1.3+7", build(&b, "1.1.3", "v1.1.3-7-gae0e9a87-dirty"));
    try std.testing.expectEqualStrings("1.1.3", build(&b, "1.1.3", "unknown"));
}

/// Under the name: the folder, its branch, and whose rules it follows.
pub fn banner(c: *Chat) !void {
    const k = c.coder orelse return c.note("No project here, so only talk: start zinc in a project's folder to work on it.", .{});
    var b: [600]u8 = undefined;
    var g: [80]u8 = undefined;
    if (k.ground) |x| {
        var l: [400]u8 = undefined;
        return c.note("{s}, {s}", .{ short(&b, k.project.root), x.line(&l) });
    }
    const on = files.branch(c.io, k.project.root, &g);
    const rules = c.instructions.labels;
    try c.note("{s}{s}{s}{s}{s}", .{
        short(&b, k.project.root),
        if (on.len > 0) " on " else "",
        on,
        if (rules.len > 0) ", with " else "",
        if (rules.len > 0) std.fs.path.basename(rules[rules.len - 1].path) else "",
    });
}

/// What stands around the line: what goes on over it, where you are under it.
pub const Bar = struct {
    nb: [256]u8 = undefined,
    nn: usize = 0,
    tb: [1536]u8 = undefined,
    tn: usize = 0,
    tokens: usize = 0,
    read: [2]usize = .{ 0, 0 },
    done_at: i64 = 0,
    db: [96]u8 = undefined,
    dn: usize = 0,
    gb: [80]u8 = undefined, // the branch, asked for now and then
    gn: usize = 0,
    g_at: i64 = 0,
    lb: [300]u8 = undefined,
    ln: usize = 0,
    rb: [160]u8 = undefined,
    rn: usize = 0,

    pub fn fill(b: *Bar, c: *Chat, cols: usize) void {
        const n = c.disp.now(&b.nb, &b.tb, cols -| 4);
        b.nn = n.what.len;
        b.tn = n.thought.len;
        b.tokens = n.tokens;
        b.read = n.read;
        b.done_at = n.done_at;
        b.dn = n.done.len;
        @memcpy(b.db[0..b.dn], n.done);
        const d = &c.disp;
        const model_ = c.info.model[0..@min(c.info.model.len, 60)];
        var p: [600]u8 = undefined;
        if (c.coder) |k| {
            const at = @import("term.zig").nowMs();
            if (at - b.g_at > 2000) {
                b.g_at = at;
                b.gn = files.branch(c.io, k.here(), &b.gb).len;
            }
            b.ln = len(std.fmt.bufPrint(&b.lb, "{s}{s}{s}", .{ short(&p, k.here()), if (b.gn > 0) text.sep else "", b.gb[0..b.gn] }));
        } else b.ln = len(std.fmt.bufPrint(&b.lb, "{s}", .{model_}));
        var u: [16]u8 = undefined;
        var l: [16]u8 = undefined;
        var w: std.Io.Writer = .fixed(&b.rb);
        const who = if (c.eng == .remote) c.eng.remote.who else null;
        if (who != null and c.coder != null and c.eng.remote.far() != null) w.print("{s}" ++ text.sep, .{model_[0..@min(model_.len, 40)]}) catch {};
        if (d.ctx_limit > 0 and d.ctx_used > 0) w.print("{s} of {s}", .{ count(&u, d.ctx_used), @import("stats.zig").size(&l, d.ctx_limit) }) catch {} else if (d.ctx_used > 0) w.print("{s} tokens", .{count(&u, d.ctx_used)}) catch {};
        if (who) |x| {
            var m: [24]u8 = undefined;
            const bill = x.bill(&m);
            if (bill.len > 0) w.print("{s}{s}", .{ if (w.end > 0 and !std.mem.endsWith(u8, w.buffered(), text.sep)) text.sep else "", bill }) catch {};
        }
        b.rn = w.end;
    }

    fn len(r: std.fmt.BufPrintError![]u8) usize {
        return if (r) |x| x.len else |_| 0;
    }

    /// The last exchange has just ended.
    pub fn fresh(b: *const Bar, at: i64) bool {
        return at - b.done_at < 1500;
    }

    /// Another one: something in it reads differently now.
    pub fn hash(b: *const Bar, at: i64) u64 {
        var h = std.hash.Wyhash.init(@intFromBool(b.fresh(at)));
        for ([_][]const u8{ b.now(), b.thought(), b.done(), b.left(), b.right(), std.mem.asBytes(&b.tokens), std.mem.asBytes(&b.read) }) |s| {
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
    pub fn done(b: *const Bar) []const u8 {
        return b.db[0..b.dn];
    }
    pub fn left(b: *const Bar) []const u8 {
        return b.lb[0..b.ln];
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

test "chat info: the bar's hash changes with what it says, and once the last exchange is no news" {
    var b: Bar = .{ .done_at = 1000 };
    @memcpy(b.lb[0..3], "~/a");
    b.ln = 3;
    const h = b.hash(1100);
    try std.testing.expectEqual(h, b.hash(2400));
    try std.testing.expect(h != b.hash(2600));
    b.lb[2] = 'b';
    try std.testing.expect(h != b.hash(1100));
}

test "chat info: the model's name and times as people write them" {
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Qwen4-35B-A3B", modelName(&b, "qwen4-35b-a3b"));
    try std.testing.expectEqualStrings("3.2s", took(&b, 3290));
    try std.testing.expectEqualStrings("42s", took(&b, 42_900));
    try std.testing.expectEqualStrings("3m 05s", took(&b, 185_000));
}

fn int(o: std.json.ObjectMap, k: []const u8) i64 {
    const v = o.get(k) orelse return 0;
    return if (v == .integer) v.integer else 0;
}

/// The server's counters from /health.
pub fn stats(r: *Remote, c: *Chat) !void {
    var arena = std.heap.ArenaAllocator.init(r.gpa);
    defer arena.deinit();
    if (r.who) |w| if (w.spent() > 0) {
        var m: [24]u8 = undefined;
        try c.note("paid          {s} in this chat, by the providers' own prices", .{w.bill(&m)});
    };
    if (r.port == 0) return;
    const h = running.probe(arena.allocator(), r.port) orelse return c.fail("the server at port {d} does not answer", .{r.port});
    var live: usize = 0;
    if (h.get("sessions")) |s| if (s == .array) for (s.array.items) |x| {
        if (x != .object) continue;
        if (int(x.object, "tokens") > 0) live += 1;
    };
    var b: [16]u8 = undefined;
    try c.note("the server    {d} conversation{s} held, {s} tokens written since it started", .{ live, if (live == 1) "" else "s", @import("stats.zig").count(&b, @intCast(@max(0, int(h, "tokens_generated")))) });
}

pub fn rate(h: std.json.ObjectMap) f64 {
    const v = h.get("last_tok_s") orelse return 0;
    return switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => 0,
    };
}

pub fn model(r: *Remote, c: *Chat) !void {
    var b: [16]u8 = undefined;
    try c.note("model     {s}", .{r.model_path});
    try c.note("server    http://127.0.0.1:{d}, {d} conversation{s} at once", .{ r.port, r.slots, if (r.slots == 1) "" else "s" });
    try c.note("context   up to {s} tokens, {s}", .{ @import("stats.zig").count(&b, r.n_ctx), if (r.vision) "pictures too" else "no pictures" });
}
