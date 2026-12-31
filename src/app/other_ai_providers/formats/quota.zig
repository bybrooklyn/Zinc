//! How much of a subscription has been used, for the two providers that say: OpenCode Go
//! (a key) and ChatGPT (the sign-in's plan). Asked only when the user runs /usage (/cost),
//! never at start and never in a loop. Nothing from a server is shown as text: its numbers
//! become ours, and its words only pick a fixed word here, so nothing can drive the
//! terminal. A key is sent in the header and never printed, nor is a response body.
const std = @import("std");
const got = @import("got.zig");
const wire = @import("../connection/wire.zig");
const table = @import("../models/table.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const b64 = std.base64.url_safe_no_pad;

const quiet_ms = 10_000; // as models.about asks
const connect_ms = 5_000;

/// One measured window of a plan.
pub const Meter = struct {
    label: []const u8, // ours: "5 hours", "week", ...
    percent: f64,
    reset_s: ?i64 = null, // when the window starts anew, in unix seconds
    limited: bool = false, // used up
};

pub const Plan = struct { meters: []const Meter };

/// What a fetch came to. `no_plan`: the provider says this key or account has no such
/// plan (403 at OpenCode Go), so there is nothing to show. `failed`: say so in plain
/// words, without the body or the key.
pub const Outcome = union(enum) { plan: Plan, no_plan, failed };

// ---- parsing (pure) ----

/// OpenCode Go: {"usage":{"rolling":{"status":"ok","percent":12,"resetsAt":"...Z"},
/// "weekly":{...},"monthly":{...}}}. `rolling` is the five-hour meter. Null: not so.
pub fn parseGo(a: Allocator, body: []const u8) ?Plan {
    const root = got.parse(a, body) orelse return null;
    const usage = got.obj(root, "usage") orelse return null;
    var out: std.ArrayList(Meter) = .empty;
    for ([_][2][]const u8{ .{ "rolling", "5 hours" }, .{ "weekly", "week" }, .{ "monthly", "month" } }) |spec| {
        const o = got.obj(usage, spec[0]) orelse continue;
        const limited = eql(u8, got.str(o, "status"), "rate-limited");
        var pct = got.num(o, "percent");
        if (pct == null and limited) pct = 100;
        const percent = pct orelse continue;
        const reset_s: ?i64 = if (got.int(o, "resetsAt")) |n| @as(i64, @intCast(n)) else parseTime(got.str(o, "resetsAt"));
        out.append(a, .{ .label = spec[1], .percent = @min(@max(percent, 0), 100), .reset_s = reset_s, .limited = limited }) catch return null;
    }
    if (out.items.len == 0) return null;
    return .{ .meters = out.toOwnedSlice(a) catch return null };
}

/// ChatGPT: {"rate_limit":{"primary_window":{...},"secondary_window":{...}}}, each
/// {used_percent, limit_window_seconds, reset_at}. Null: not so.
pub fn parseChatgpt(a: Allocator, body: []const u8) ?Plan {
    const root = got.parse(a, body) orelse return null;
    const limit = got.obj(root, "rate_limit") orelse return null;
    var out: std.ArrayList(Meter) = .empty;
    for ([_][]const u8{ "primary_window", "secondary_window" }) |key| {
        const o = got.obj(limit, key) orelse continue;
        const pct = got.num(o, "used_percent") orelse continue;
        const secs = got.int(o, "limit_window_seconds") orelse 0;
        const reset_s: ?i64 = if (got.int(o, "reset_at")) |n| @as(i64, @intCast(n)) else null;
        out.append(a, .{ .label = windowName(a, secs) catch return null, .percent = @min(@max(pct, 0), 100), .reset_s = reset_s }) catch return null;
    }
    if (out.items.len == 0) return null;
    return .{ .meters = out.toOwnedSlice(a) catch return null };
}

/// A window's length as people name it: 18000 -> "5 hours", 604800 -> "week".
fn windowName(a: Allocator, secs: usize) ![]const u8 {
    if (secs == 0) return "window";
    const week = 7 * 24 * 3600;
    if (secs > 0 and secs % week == 0) {
        if (secs == week) return "week";
        return std.fmt.allocPrint(a, "{d} weeks", .{secs / week});
    }
    if (secs > 0 and secs % (24 * 3600) == 0) {
        if (secs == 24 * 3600) return "day";
        return std.fmt.allocPrint(a, "{d} days", .{secs / (24 * 3600)});
    }
    if (secs > 0 and secs % 3600 == 0) {
        if (secs == 3600) return "1 hour";
        return std.fmt.allocPrint(a, "{d} hours", .{secs / 3600});
    }
    if (secs < 3600) {
        const m = @max(secs / 60, 1);
        if (m == 1) return "1 minute";
        return std.fmt.allocPrint(a, "{d} minutes", .{m});
    }
    return std.fmt.allocPrint(a, "{d} hours", .{(secs + 1800) / 3600}); // the nearest hour
}

/// "2026-12-31T12:00:00Z" (and with an offset) in unix seconds; null: not a time.
fn parseTime(s: []const u8) ?i64 {
    if (s.len < 19) return null;
    if (s[4] != '-' or s[7] != '-' or (s[10] != 'T' and s[10] != ' ') or s[13] != ':' or s[16] != ':') return null;
    const year = std.fmt.parseInt(i64, s[0..4], 10) catch return null;
    const month = std.fmt.parseInt(i64, s[5..7], 10) catch return null;
    const day = std.fmt.parseInt(i64, s[8..10], 10) catch return null;
    const hour = std.fmt.parseInt(i64, s[11..13], 10) catch return null;
    const min = std.fmt.parseInt(i64, s[14..16], 10) catch return null;
    const sec = std.fmt.parseInt(i64, s[17..19], 10) catch return null;
    if (month < 1 or month > 12 or day < 1 or day > 31 or hour > 23 or min > 59 or sec > 60) return null;
    var out = daysFromCivil(year, month, day) * 86_400 + hour * 3600 + min * 60 + sec;
    var i: usize = 19;
    if (i < s.len and s[i] == '.') { // a fraction of a second, not counted
        i += 1;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    }
    if (i >= s.len or (s[i] == 'Z' and i + 1 == s.len)) return out;
    if ((s[i] == '+' or s[i] == '-') and i + 6 == s.len and s[i + 3] == ':') {
        const oh = std.fmt.parseInt(i64, s[i + 1 .. i + 3], 10) catch return null;
        const om = std.fmt.parseInt(i64, s[i + 4 .. i + 6], 10) catch return null;
        const off = oh * 3600 + om * 60;
        out += if (s[i] == '+') -off else off;
        return out;
    }
    return null;
}

/// Days since 1970-01-01 for a date (Howard Hinnant's counting, truncating division is
/// enough for the years a server sends).
fn daysFromCivil(year: i64, month: i64, day: i64) i64 {
    var y = year;
    if (month <= 2) y -= 1;
    const era = @divTrunc(y, 400);
    const yoe = y - era * 400;
    const mp = @mod(month + 9, 12);
    const doy = @divTrunc(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy;
    return era * 146_097 + doe - 719_468;
}

// ---- the one line ----

/// "OpenCode Go: 5 hours 12% used (resets in 3 h), week 40%, month 8%"; with `allowance`
/// (dollars of the plan this chat used, 0 for none): ", this chat: $0.42 of the plan".
pub fn line(a: Allocator, name: []const u8, plan: Plan, now_s: i64, allowance: f64) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    for (plan.meters, 0..) |m, i| {
        var text: []const u8 = if (m.limited)
            try std.fmt.allocPrint(a, "{s} used up", .{m.label})
        else if (i == 0)
            try std.fmt.allocPrint(a, "{s} {d:.0}% used", .{ m.label, m.percent })
        else
            try std.fmt.allocPrint(a, "{s} {d:.0}%", .{ m.label, m.percent });
        if (i == 0) if (m.reset_s) |rs| {
            text = try std.mem.concat(a, u8, &.{ text, try std.fmt.allocPrint(a, " (resets in {s})", .{try resetsIn(a, rs - now_s)}) });
        };
        try parts.append(a, text);
    }
    var out = try std.fmt.allocPrint(a, "{s}: {s}", .{ name, try std.mem.join(a, ", ", parts.items) });
    if (allowance > 0) out = try std.mem.concat(a, u8, &.{ out, try std.fmt.allocPrint(a, ", this chat: {s} of the plan", .{try money(a, allowance)}) });
    return out;
}

fn resetsIn(a: Allocator, diff: i64) ![]const u8 {
    if (diff <= 0) return "soon";
    if (diff >= 86_400) return std.fmt.allocPrint(a, "{d} d", .{@divTrunc(diff, 86_400)});
    if (diff >= 3600) return std.fmt.allocPrint(a, "{d} h", .{@divTrunc(diff, 3600)});
    if (diff >= 60) return std.fmt.allocPrint(a, "{d} min", .{@divTrunc(diff, 60)});
    return std.fmt.allocPrint(a, "{d} s", .{diff});
}

/// Dollars as people write them, as who.zig's money does.
fn money(a: Allocator, d: f64) ![]const u8 {
    if (d < 0.00005) return "under $0.0001";
    if (d < 0.001) return std.fmt.allocPrint(a, "${d:.4}", .{d});
    if (d < 0.1) return std.fmt.allocPrint(a, "${d:.3}", .{d});
    return std.fmt.allocPrint(a, "${d:.2}", .{d});
}

// ---- asking (only ever from /usage) ----

/// OpenCode Go's use of the plan, with its key.
pub fn go(a: Allocator, w: *wire.Wire, e: *const table.Entry, key: []const u8, stop: ?wire.Stop) !Outcome {
    if (key.len == 0) return .no_plan;
    const url = try goUrl(a, e);
    const headers = [_]std.http.Header{
        .{ .name = "Authorization", .value = try std.mem.concat(a, u8, &.{ "Bearer ", key }) },
        .{ .name = "Accept", .value = "application/json" },
    };
    const r = w.fetch(a, .{ .method = .GET, .url = url, .headers = headers[0..], .quiet_ms = quiet_ms, .connect_ms = connect_ms, .stop = stop }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .failed;
    };
    if (r.status == 403) return .no_plan; // the key has no Go plan
    if (r.status != 200) return .failed;
    return if (parseGo(a, r.body)) |p| Outcome{ .plan = p } else .failed;
}

/// Where OpenCode Go says its use. For the table's own address that is the full one in
/// list.zon (`check`, as models.check already asks it there): the entry's url itself
/// ends in its format's /v1 (".../go/openai/v1"), which is not where the use stands.
/// Any other base url of one's own ends in /v1 and is asked at <url>/usage, with a
/// format segment ("/openai/v1", "/anthropic/v1") taken out first.
fn goUrl(a: Allocator, e: *const table.Entry) ![]const u8 {
    if (std.mem.startsWith(u8, e.check, "https://") and table.opencode(e.url)) return a.dupe(u8, e.check);
    var base = e.url;
    if (std.mem.indexOf(u8, base, "/openai/v1")) |i| {
        base = try std.mem.concat(a, u8, &.{ base[0..i], "/v1" });
    } else if (std.mem.indexOf(u8, base, "/anthropic/v1")) |i| {
        base = try std.mem.concat(a, u8, &.{ base[0..i], "/v1" });
    }
    return std.mem.concat(a, u8, &.{ base, "/usage" });
}

/// The ChatGPT plan's use, with the sign-in's token (chatgpt.zig's Holder gives it). A
/// plain OpenAI API key has no such address and is never asked: there is nothing here
/// for it. The account id, when the token carries one, goes along as Zinc's other
/// ChatGPT requests are answered.
pub fn chatgpt(a: Allocator, w: *wire.Wire, token: []const u8, stop: ?wire.Stop) !Outcome {
    if (token.len == 0) return .failed;
    var headers: std.ArrayList(std.http.Header) = .empty;
    try headers.append(a, .{ .name = "Authorization", .value = try std.mem.concat(a, u8, &.{ "Bearer ", token }) });
    if (accountId(a, token)) |id| try headers.append(a, .{ .name = "ChatGPT-Account-Id", .value = id });
    try headers.append(a, .{ .name = "Accept", .value = "application/json" });
    const r = w.fetch(a, .{ .method = .GET, .url = "https://chatgpt.com/backend-api/wham/usage", .headers = headers.items, .quiet_ms = quiet_ms, .connect_ms = connect_ms, .stop = stop }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .failed;
    };
    if (r.status != 200) return .failed;
    return if (parseChatgpt(a, r.body)) |p| Outcome{ .plan = p } else .failed;
}

/// The account a ChatGPT access token was issued for, from the token itself; null: it
/// carries none (or is not a token of three pieces). Only a plain printable id is
/// ever put in a header.
fn accountId(a: Allocator, token: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, token, '.');
    _ = it.next() orelse return null;
    const payload = it.next() orelse return null;
    if (it.next() == null or it.next() != null) return null;
    const raw = a.alloc(u8, b64.Decoder.calcSizeForSlice(payload) catch return null) catch return null;
    b64.Decoder.decode(raw, payload) catch return null;
    const o = got.parse(a, raw) orelse return null;
    if (got.obj(o, "https://api.openai.com/auth")) |auth| if (clean(got.str(auth, "chatgpt_account_id"))) return got.str(auth, "chatgpt_account_id");
    for ([_][]const u8{ "chatgpt_account_id", "account_id" }) |k| if (clean(got.str(o, k))) return got.str(o, k);
    return null;
}

fn clean(s: []const u8) bool {
    if (s.len == 0 or s.len > 128) return false;
    for (s) |c| if (c <= 0x20 or c > 0x7e) return false;
    return true;
}

test "opencode go: rolling, weekly and monthly, with a used-up month" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const p = parseGo(a, "{\"usage\":{\"rolling\":{\"status\":\"ok\",\"percent\":12,\"resetsAt\":\"2026-12-31T12:00:00Z\"},\"weekly\":{\"status\":\"ok\",\"percent\":40,\"resetsAt\":\"2027-01-04T12:00:00Z\"},\"monthly\":{\"status\":\"rate-limited\",\"percent\":100,\"resetsAt\":\"2027-01-01T00:00:00Z\"}}}").?;
    try std.testing.expectEqual(3, p.meters.len);
    try std.testing.expectEqualStrings("5 hours", p.meters[0].label);
    try std.testing.expectApproxEqAbs(@as(f64, 12), p.meters[0].percent, 1e-9);
    try std.testing.expectEqual(@as(?i64, 1_798_718_400), p.meters[0].reset_s);
    try std.testing.expect(!p.meters[0].limited);
    try std.testing.expectEqualStrings("week", p.meters[1].label);
    try std.testing.expectApproxEqAbs(@as(f64, 40), p.meters[1].percent, 1e-9);
    try std.testing.expectEqual(@as(?i64, 1_799_064_000), p.meters[1].reset_s);
    try std.testing.expectEqualStrings("month", p.meters[2].label);
    try std.testing.expect(p.meters[2].limited);
    try std.testing.expectEqualStrings("OpenCode Go: 5 hours 12% used (resets in 3 h), week 40%, month used up, this chat: $0.42 of the plan", try line(a, "OpenCode Go", p, 1_798_718_400 - 3 * 3600, 0.42));
    try std.testing.expect(parseGo(a, "{}") == null);
    try std.testing.expect(parseGo(a, "not json") == null);
}

test "chatgpt: the two windows are named by their length" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const p = parseChatgpt(a, "{\"rate_limit\":{\"primary_window\":{\"used_percent\":12,\"limit_window_seconds\":18000,\"reset_at\":1798718400},\"secondary_window\":{\"used_percent\":40,\"limit_window_seconds\":604800,\"reset_at\":1799064000}}}").?;
    try std.testing.expectEqual(2, p.meters.len);
    try std.testing.expectEqualStrings("5 hours", p.meters[0].label);
    try std.testing.expectApproxEqAbs(@as(f64, 12), p.meters[0].percent, 1e-9);
    try std.testing.expectEqual(@as(?i64, 1_798_718_400), p.meters[0].reset_s);
    try std.testing.expectEqualStrings("week", p.meters[1].label);
    try std.testing.expectApproxEqAbs(@as(f64, 40), p.meters[1].percent, 1e-9);
    try std.testing.expectEqual(@as(?i64, 1_799_064_000), p.meters[1].reset_s);
    try std.testing.expectEqualStrings("ChatGPT: 5 hours 12% used (resets in 3 h), week 40%", try line(a, "ChatGPT", p, 1_798_718_400 - 3 * 3600, 0));
    try std.testing.expect(parseChatgpt(a, "{}") == null);
    try std.testing.expect(parseChatgpt(a, "not json") == null);
}
