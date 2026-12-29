//! OpenRouter's sign-in: the user allows Zinc a key of its own in the browser, which they can
//! take back there. With a door on this computer the answer comes by itself; over ssh the page
//! shows a code to paste.
const std = @import("std");
const oauth = @import("oauth.zig");
const wire = @import("../connection/wire.zig");
const got = @import("../formats/got.zig");
const Allocator = std.mem.Allocator;

pub const site = "https://openrouter.ai";
pub const path = "/callback";

/// The page to open. `port`: of the door; null: the page shows the code.
pub fn page(a: Allocator, verifier: *const [43]u8, port: ?u16, state: []const u8) ![]const u8 {
    const c = oauth.challenge(verifier);
    const back = if (port) |p| try std.fmt.allocPrint(a, "http://localhost:{d}" ++ path, .{p}) else "";
    const q = try oauth.form(a, if (port != null) &.{ .{ "callback_url", back }, .{ "code_challenge", &c }, .{ "code_challenge_method", "S256" }, .{ "key_label", "Zinc" }, .{ "state", state } } else &.{ .{ "code_challenge", &c }, .{ "code_challenge_method", "S256" }, .{ "key_label", "Zinc" } });
    return std.mem.concat(a, u8, &.{ site ++ "/auth?", q });
}

/// The code in what came back or was pasted: the address with it, or the code alone.
pub fn codeOf(a: Allocator, s: []const u8) !?[]const u8 {
    const t = std.mem.trim(u8, s, " \t\r\n\"'");
    if (try oauth.param(a, t, "code")) |c| return if (c.len > 0) c else null;
    if (t.len < 8 or std.mem.indexOfAny(u8, t, " \t\r\n/?&=") != null) return null;
    return t;
}

/// The key for the code.
pub fn exchange(a: Allocator, w: *wire.Wire, at: []const u8, code: []const u8, verifier: *const [43]u8, stop: ?wire.Stop) ![]const u8 {
    const body = try std.json.Stringify.valueAlloc(a, .{ .code = code, .code_verifier = @as([]const u8, verifier), .code_challenge_method = "S256" }, .{});
    const r = try w.fetch(a, .{ .url = try std.mem.concat(a, u8, &.{ at, "/api/v1/auth/keys" }), .body = body, .quiet_ms = 20_000, .stop = stop });
    if (r.status == 400 or r.status == 403) return error.Refused; // used already, or older than ten minutes
    if (r.status != 200) return error.BrokenOff;
    const o = got.parse(a, r.body) orelse return error.BrokenOff;
    const key = got.str(o, "key");
    return @import("keys.zig").tidy(key) orelse error.BrokenOff;
}

test "openrouter: the page, the code, the key" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const v = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
    const p = try page(a, v, 4321, "st");
    try std.testing.expectEqualStrings("https://openrouter.ai/auth?callback_url=http%3A%2F%2Flocalhost%3A4321%2Fcallback&code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM&code_challenge_method=S256&key_label=Zinc&state=st", p);
    const far = try page(a, v, null, "st");
    try std.testing.expect(std.mem.indexOf(u8, far, "callback_url") == null and std.mem.indexOf(u8, far, v) == null);
    try std.testing.expectEqualStrings("auth_code_1", (try codeOf(a, " auth_code_1\n")).?);
    try std.testing.expectEqualStrings("c-2", (try codeOf(a, "http://localhost:4321/callback?code=c-2&state=st")).?);
    for ([_][]const u8{ "", "short", "http://localhost/callback?error=denied", "two words" }) |x| try std.testing.expect(try codeOf(a, x) == null);

    var f: @import("../connection/fake.zig").Fake = .{ .a = a, .answers = &.{ .{ .path = "/api/v1/auth/keys", .kind = "application/json", .body = "{\"key\":\"sk-or-v1-new\",\"user_id\":null}" }, .{ .status = "403 Forbidden", .body = "{\"error\":\"expired\"}" } } };
    try f.start();
    defer f.stop();
    var w: wire.Wire = .init(std.testing.allocator, std.testing.io);
    defer w.deinit();
    try std.testing.expectEqualStrings("sk-or-v1-new", try exchange(a, &w, f.url(""), "c-2", v, null));
    try std.testing.expect(std.mem.indexOf(u8, f.seen.items[0].body, "\"code_verifier\":\"" ++ v ++ "\"") != null);
    try std.testing.expectError(error.Refused, exchange(a, &w, f.url(""), "c-2", v, null));
}
