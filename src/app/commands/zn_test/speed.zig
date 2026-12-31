//! `zn test speed`: how fast this Zinc answers real questions, and how many answers are right.
const std = @import("std");
const config = @import("../../../config.zig");
const env = @import("../../../tests/speed/whole_model/perf_env.zig");
const client = @import("../eval/client.zig");
const eval = @import("../eval/eval.zig");
const running = @import("../server/running.zig");
const grade = @import("grade.zig");

const questions = @embedFile("questions.jsonl");
const file_text = @embedFile("../../../tests/speed/whole_model/perf_long.txt");
const chat_text = @import("../../setup/setup_steps.zig").calib_text;

pub const Question = struct { id: []const u8, category: []const u8, tier: ?[]const u8, quick: bool, prompt: []const u8, key: std.json.Value };

const Kind = struct { name: []const u8, label: []const u8 };
const kinds = [_]Kind{
    .{ .name = "math", .label = "Maths" },
    .{ .name = "logic", .label = "Logic" },
    .{ .name = "code", .label = "Code" },
    .{ .name = "bug", .label = "Finding bugs" },
    .{ .name = "multi", .label = "Several files" },
    .{ .name = "format", .label = "Format" },
    .{ .name = "trap", .label = "Trick questions" },
    .{ .name = "chat", .label = "Chat" },
    .{ .name = "file", .label = "File, 8K" },
    .{ .name = "long", .label = "Long chat, 32K" },
};

/// One line of the table. Times are the server's own: writing without reading the prompt.
pub const Row = struct {
    name: []const u8,
    tokens: usize = 0,
    ms: f64 = 0,
    prompt_tokens: usize = 0,
    prompt_ms: f64 = 0,
    asked: usize = 0,
    judged: usize = 0,
    right: usize = 0,
    cut: usize = 0,

    fn add(r: *Row, x: client.Reply) void {
        r.asked += 1;
        r.tokens += x.tokens;
        r.ms += x.predicted_ms;
        r.prompt_tokens += x.prompt_tokens -| x.cached;
        r.prompt_ms += x.prompt_ms;
        if (std.mem.eql(u8, x.finish, "length")) r.cut += 1;
    }
    fn speed(r: Row) f64 {
        return per(r.tokens, r.ms);
    }
};

fn per(tokens: usize, ms: f64) f64 {
    return if (ms <= 0) 0 else @as(f64, @floatFromInt(tokens)) * 1000 / ms;
}

pub const Record = struct {
    time: i64 = 0,
    commit: []const u8 = "",
    host: []const u8 = "",
    model: []const u8 = "",
    serve: []const []const u8 = &.{},
    env: []const []const u8 = &.{},
    questions: []const u8 = "", // a hash of the questions: other questions do not compare
    all: Row = .{ .name = "all" }, // the short questions together
    rows: []const Row = &.{},
};

pub fn parse(a: std.mem.Allocator) ![]const Question {
    var l: std.ArrayList(Question) = .empty;
    var it = std.mem.tokenizeScalar(u8, questions, '\n');
    while (it.next()) |x| try l.append(a, try std.json.parseFromSliceLeaky(Question, a, x, .{}));
    return l.items;
}

const answer_tokens = 2048;

pub fn run(io: std.Io, a: std.mem.Allocator, serve_args: []const []const u8, out: *std.Io.Writer) !u8 {
    const home = config.homeDir();
    const t = running.target(io, a, home);
    if (running.probe(a, t.port) != null) {
        try out.print("zn test: Zinc already runs on port {d}, and two do not fit on the card. Stop it first: zn stop\n", .{t.port});
        try out.flush();
        return 4;
    }
    const dir = try std.fmt.allocPrint(a, "{s}/test", .{t.data});
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ "--conv-budget", "0" }); // the test's chats are not saved
    try argv.appendSlice(a, serve_args);
    var srv = eval.Local.startWith(io, a, "zn test", argv.items, dir, out) catch |e| {
        try out.print("zn test: could not start zn serve: {s} (log: {s}/serve.log)\n", .{ @errorName(e), dir });
        try out.flush();
        return 4;
    };
    defer srv.stop(io);
    var c: client.Client = .{ .port = srv.port, .key = t.key };
    try eval.waitWarm(io, a, &c, out);
    const props = try c.get(a, "/props");

    const Item = struct { row: usize, q: ?Question, id: []const u8, msgs: []const client.Msg, max: usize = answer_tokens };
    var items: std.ArrayList(Item) = .empty;
    for (try parse(a)) |q| if (q.quick) {
        const row = for (kinds, 0..) |k, i| {
            if (std.mem.eql(u8, k.name, q.category)) break i;
        } else return error.BadQuestions;
        try items.append(a, .{ .row = row, .q = q, .id = q.id, .msgs = try one(a, q.prompt) });
    };
    const file = try cut(&c, a, file_text, 8000);
    try items.append(a, .{ .row = 8, .q = null, .id = "FILE-8K", .msgs = try one(a, try std.fmt.allocPrint(a, "{s}\n\nExplain what this file covers, part by part, and name three things you would improve.", .{file})), .max = 512 });
    try items.append(a, .{ .row = 9, .q = null, .id = "LONG-32K", .msgs = try longChat(&c, a, 32000), .max = 512 });

    // not measured: as many other questions of the same kinds. After a start the model's files come
    // from the disk and the card holds no experts yet: the first 30 answers were up to 13% slower.
    const warm = try others(a, try parse(a));
    for (warm, 1..) |q, n| {
        try out.print("\r  warming up, {d} of {d}", .{ n, warm.len });
        try out.flush();
        _ = c.chat(a, try one(a, q.prompt), .{ .max_tokens = answer_tokens }) catch |e| {
            try out.print("\nzn test: {s} got no answer: {s} {s}\n", .{ q.id, @errorName(e), c.last_error });
            try out.flush();
            return 4;
        };
    }
    try out.writeAll("\n");

    var rows: [kinds.len]Row = undefined;
    for (&rows, kinds) |*r, k| r.* = .{ .name = k.name };
    const replies = try a.alloc(client.Reply, items.items.len);
    for (items.items, replies, 1..) |x, *r, n| {
        r.* = c.chat(a, x.msgs, .{ .max_tokens = x.max }) catch |e| {
            try out.print("zn test: {s} got no answer: {s} {s}\n", .{ x.id, @errorName(e), c.last_error });
            try out.flush();
            return 4;
        };
        rows[x.row].add(r.*);
        try out.print("  {d:>2} of {d}  {s:<18}", .{ n, items.items.len, x.id });
        if (r.tokens > 1) try out.print(" {d:>5.0} tok/s, {d} tokens\n", .{ per(r.tokens, r.predicted_ms), r.tokens }) else try out.writeAll("     -        1 token\n"); // (one alone has no time)
        try out.flush();
    }

    // only now: compiling the answers would slow the measurement down
    var trace: std.ArrayList(u8) = .empty;
    for (items.items, replies) |x, r| {
        var g: grade.Result = .{ .r = .skip };
        if (x.q) |q| if (q.key != .null) {
            g = try grade.grade(io, a, q.key, r.content);
            if (g.r != .skip) rows[x.row].judged += 1;
            if (g.r == .pass) rows[x.row].right += 1;
        };
        try trace.appendSlice(a, try std.json.Stringify.valueAlloc(a, .{ .id = x.id, .result = g.r, .why = g.why, .finish = r.finish, .tokens = r.tokens, .ms = r.predicted_ms, .prompt_tokens = r.prompt_tokens, .prompt_ms = r.prompt_ms, .reply = r.content }, .{}));
        try trace.append(a, '\n');
    }

    var rec: Record = .{
        .time = std.Io.Timestamp.now(io, .real).toSeconds(),
        .commit = eval.str(client.field(props, "commit")),
        .host = env.hostName(a, io),
        .model = eval.str(client.field(props, "model_path")),
        .serve = serve_args,
        .env = env.zincEnv(a),
        .questions = try std.fmt.allocPrint(a, "{x:0>16}", .{std.hash.Wyhash.hash(0, questions)}),
        .rows = &rows,
    };
    for (rows[0..8]) |r| {
        rec.all.tokens += r.tokens;
        rec.all.ms += r.ms;
        rec.all.prompt_tokens += r.prompt_tokens;
        rec.all.prompt_ms += r.prompt_ms;
        rec.all.asked += r.asked;
        rec.all.judged += r.judged;
        rec.all.right += r.right;
        rec.all.cut += r.cut;
    }
    const path = try std.fmt.allocPrint(a, "{s}/speed.jsonl", .{dir});
    const answers = try std.fmt.allocPrint(a, "{s}/speed-answers.jsonl", .{dir});
    const old = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 << 20)) catch "";
    try table(a, rec, last(a, old, rec), out);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = answers, .data = trace.items });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = try std.fmt.allocPrint(a, "{s}{s}\n", .{ old, try std.json.Stringify.valueAlloc(a, rec, .{}) }) });
    try out.print("\nEvery answer: {s}\n", .{answers});
    try out.flush();
    return 0;
}

/// For each quick question the next of its kind and tier that is not quick.
fn others(a: std.mem.Allocator, qs: []const Question) ![]const Question {
    var l: std.ArrayList(Question) = .empty;
    for (qs) |k| if (k.quick) for (qs) |q| {
        const tier = if (q.tier) |t| k.tier != null and std.mem.eql(u8, t, k.tier.?) else k.tier == null;
        if (q.quick or !tier or !std.mem.eql(u8, q.category, k.category)) continue;
        const taken = for (l.items) |x| {
            if (std.mem.eql(u8, x.id, q.id)) break true;
        } else false;
        if (taken) continue;
        try l.append(a, q);
        break;
    };
    return l.items;
}

fn one(a: std.mem.Allocator, prompt: []const u8) ![]const client.Msg {
    return a.dupe(client.Msg, &.{.{ .role = "user", .content = prompt }});
}

/// The start of `text`, about `tokens` long, to the end of a line.
fn cut(c: *client.Client, a: std.mem.Allocator, text: []const u8, tokens: usize) ![]const u8 {
    const n = try c.count(a, text);
    if (n <= tokens) return text;
    const most = text.len * tokens / n;
    return text[0 .. std.mem.lastIndexOfScalar(u8, text[0..most], '\n') orelse most];
}

/// A chat of about `tokens`: parts of a text, one a message, with short answers between.
fn longChat(c: *client.Client, a: std.mem.Allocator, tokens: usize) ![]const client.Msg {
    const text = try cut(c, a, chat_text, tokens);
    var l: std.ArrayList(client.Msg) = .empty;
    const parts = 16;
    var at: usize = 0;
    for (1..parts + 1) |i| {
        const end = if (i == parts) text.len else (std.mem.indexOfScalarPos(u8, text, @max(at, text.len * i / parts), '\n') orelse text.len);
        try l.append(a, .{ .role = "user", .content = try std.fmt.allocPrint(a, "Part {d} of {d}. Read it, I ask about it later.\n\n{s}", .{ i, parts, text[at..end] }) });
        try l.append(a, .{ .role = "assistant", .content = try std.fmt.allocPrint(a, "I have read part {d}.", .{i}) });
        at = end;
    }
    try l.append(a, .{ .role = "user", .content = "Now sum up all the parts in ten points, and say which part each point comes from." });
    return l.items;
}

/// The last run with these questions on this computer.
fn last(a: std.mem.Allocator, history: []const u8, r: Record) ?Record {
    var it = std.mem.splitBackwardsScalar(u8, history, '\n');
    while (it.next()) |x| {
        const o = std.json.parseFromSliceLeaky(Record, a, x, .{ .ignore_unknown_fields = true }) catch continue;
        if (std.mem.eql(u8, o.host, r.host) and std.mem.eql(u8, o.questions, r.questions)) return o;
    }
    return null;
}

pub fn table(a: std.mem.Allocator, r: Record, old: ?Record, out: *std.Io.Writer) !void {
    try out.print("\n{s:<18}{s:>8}{s:>11}{s:>9}{s:>9}\n", .{ "", "tok/s", "last time", "change", "right" });
    for (r.rows, kinds) |x, k| {
        const o: ?Row = if (old) |p| for (p.rows) |y| {
            if (std.mem.eql(u8, y.name, x.name)) break y;
        } else null else null;
        try line(a, k.label, x, o, out);
        if (std.mem.eql(u8, x.name, "chat")) try line(a, "All questions", r.all, if (old) |p| p.all else null, out);
    }
    const long = r.rows[r.rows.len - 1];
    try out.print("\nReading: {d:.0} tok/s (the long chat, {d} tokens)\n", .{ per(long.prompt_tokens, long.prompt_ms), long.prompt_tokens });
    if (r.all.cut > 0) try out.print("Cut off at {d} tokens: {d} answers\n", .{ answer_tokens, r.all.cut });
    if (r.all.judged == 0) try out.writeAll("Right or wrong: not checked (this needs bwrap and python3)\n");
    if (old) |p| {
        const day = (std.time.epoch.EpochSeconds{ .secs = @intCast(@max(0, p.time)) }).getEpochDay().calculateYearDay();
        const m = day.calculateMonthDay();
        try out.print("Last time: {d}-{d:0>2}-{d:0>2}, commit {s}\n", .{ day.year, m.month.numeric(), m.day_index + 1, p.commit });
    }
}

fn line(a: std.mem.Allocator, label: []const u8, x: Row, old: ?Row, out: *std.Io.Writer) !void {
    try out.print("{s:<18}{d:>8.1}", .{ label, x.speed() });
    if (old != null and old.?.speed() > 0) {
        const o = old.?.speed();
        try out.print("{d:>11.1}{s:>9}", .{ o, try std.fmt.allocPrint(a, "{s}{d:.1}%", .{ if (x.speed() >= o) "+" else "", 100 * (x.speed() / o - 1) }) });
    } else try out.print("{s:>11}{s:>9}", .{ "-", "-" });
    try out.print("{s:>9}\n", .{if (x.judged == 0) "-" else try std.fmt.allocPrint(a, "{d} of {d}", .{ x.right, x.judged })});
}

test "zn test: 240 questions, 40 of them quick, 5 a kind" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const qs = try parse(arena.allocator());
    try std.testing.expectEqual(@as(usize, 240), qs.len);
    try std.testing.expectEqual(@as(usize, 40), (try others(arena.allocator(), qs)).len);
    for (kinds[0..8]) |k| {
        var all: usize = 0;
        var quick: usize = 0;
        for (qs) |q| if (std.mem.eql(u8, q.category, k.name)) {
            all += 1;
            quick += @intFromBool(q.quick);
        };
        try std.testing.expectEqual(@as(usize, 30), all);
        try std.testing.expectEqual(@as(usize, 5), quick);
    }
}

test "zn test: the table compares with the last run of the same questions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rows: [kinds.len]Row = undefined;
    for (&rows, kinds) |*r, k| r.* = .{ .name = k.name, .tokens = 220, .ms = 1000, .judged = 5, .right = 4 };
    const now: Record = .{ .host = "h", .questions = "q", .rows = &rows, .all = rows[0] };
    var was = now;
    was.commit = "abc";
    was.all.tokens = 200;
    var other = now;
    other.questions = "other";
    const history = try std.fmt.allocPrint(a, "{s}\n{s}\n", .{ try std.json.Stringify.valueAlloc(a, was, .{}), try std.json.Stringify.valueAlloc(a, other, .{}) });
    const old = last(a, history, now).?;
    try std.testing.expectEqualStrings("abc", old.commit);
    var w: std.Io.Writer.Allocating = .init(a);
    try table(a, now, old, &w.writer);
    try std.testing.expect(std.mem.indexOf(u8, w.written(), "All questions        220.0      200.0   +10.0%   4 of 5") != null);
}
