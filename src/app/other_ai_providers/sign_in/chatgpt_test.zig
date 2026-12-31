//! The ChatGPT sign-in against a small OpenAI of our own: register, sign in again, renew, leave.
const std = @import("std");
const t = std.testing;
const io = t.io;
const chatgpt = @import("chatgpt.zig");
const oauth = @import("oauth.zig");
const fake = @import("../connection/fake.zig");
const wire = @import("../connection/wire.zig");
const Keys = @import("keys.zig").Keys;

// A key pair made for this file with openssl, its private half thrown away.
const modulus = "xaMUASzgH0ca9yYVytKrLPbL54GCpTdd8_aO0R_6m6WXkd5mmlcoFLN66t4XCia6UImcFq2u9f32AH1LWuil8-FrfrUDxTaVZ0khQxMRQkri8T4raEJHJancHA9IYwZoXDAULwjCbsTGydMCaI4TPT" ++
    "m8qp3pKT3euJaBWOI7lKRLehJw5ioChOKvGVqvUzXy5d2we2ZZXHDG2U_UVd3oEy20pHdLXpdmmkrWWXApHrpOVCOxGyQ1CjNVaOyu83tMJGLkqnpRAdIeBEAjynOdUgYjNDDqVfdxoeXcohAXBNqc" ++
    "pz7Jq_zFgf_Ey2y2-PyYkT-vRPjMyqY42upmYolBVw";
const id_token = "eyJhbGciOiJSUzI1NiIsImtpZCI6ImsxIn0.eyJpc3MiOiJodHRwczovL2F1dGgub3BlbmFpLmNvbSIsImF1ZCI6WyJvYWlhcHBfMSJdLCJzdWIiOiJ1c2VyLTEiLCJlbWFpbCI6Im1lQHguZXhhbX" ++
    "BsZSIsIm5vbmNlIjoiTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTk5OTiIsImV4cCI6NDAwMDAwMDAwMH0.mqNlPq2_d3M8z33ER6i0fLQtrlxip0R18PTrV-w7i15emHdg" ++
    "yh6ly8odtqdxuMCk7TEViouBHZ7tU5QW0xMTDo0K2HYfLdSVVOnYssrpmhjUfzVPiDTFmPqySgr5UvIrgYEpceT4ejd6J3EPjI4wgCGTPmbwl3mtWoSMBP90X-RtYy4auThanx5mZmeW2N4SYALfYc" ++
    "r95OyrtUcLYxMpeBxD7vkZeu3tDzBOpmC3Q1HrfQ8487AugLvy1wE7KNQpjCLBmHOmMqp4-LIEZU-32NNewUlc6MYMa92FnjXkSu8f5RzsYIUVQs1az9Dz_PKB1r9w1xpgTc-3r_AVajJfyQ";
const jwks = "{\"keys\":[{\"kid\":\"k0\"},{\"kty\":\"RSA\",\"kid\":\"k1\",\"e\":\"AQAB\",\"n\":\"" ++ modulus ++ "\"}]}";
const all = "chatgpt.tokens.use.direct email offline_access openid profile resource.invoke";

fn tokens(comptime access: []const u8, comptime refresh: []const u8, comptime scope: []const u8) []const u8 {
    return "{\"access_token\":\"" ++ access ++ "\",\"refresh_token\":\"" ++ refresh ++ "\",\"id_token\":\"" ++ id_token ++ "\",\"expires_in\":3600,\"scope\":\"" ++ scope ++ "\"}";
}

fn at(f: *const fake.Fake) chatgpt.At {
    return .{ .token = f.url("/token"), .revoke = f.url("/revoke"), .keys = f.url("/jwks") };
}

test "chatgpt: an ID token counts only when all of it is right" {
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const n: [43]u8 = @splat('N');
    const c = try chatgpt.verify(a, jwks, id_token, "oaiapp_1", &n, 1_800_000_000);
    try t.expectEqualStrings("user-1", c.get("sub").?.string);
    try t.expectError(error.Bad, chatgpt.verify(a, jwks, id_token, "oaiapp_2", &n, 1_800_000_000));
    try t.expectError(error.Bad, chatgpt.verify(a, jwks, id_token, "oaiapp_1", "other", 1_800_000_000));
    try t.expectError(error.Bad, chatgpt.verify(a, jwks, id_token, "oaiapp_1", &n, 4_100_000_000));
    try t.expectError(error.Bad, chatgpt.verify(a, "{\"keys\":[]}", id_token, "oaiapp_1", &n, 1_800_000_000));
    const bent = try a.dupe(u8, id_token);
    bent[60] = if (bent[60] == 'A') 'B' else 'A';
    try t.expect(std.meta.isError(chatgpt.verify(a, jwks, bent, "oaiapp_1", &n, 1_800_000_000)));
}

test "chatgpt: the first sign-in registers Zinc, a later one uses that again" {
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var f: fake.Fake = .{ .a = a, .answers = &.{
        .{ .path = "/jwks", .body = jwks, .stays = true },
        .{ .path = "/token", .body = tokens("at-1", "rt-1", all) },
        .{ .path = "/token", .body = tokens("at-2", "rt-2", "openid email") },
        .{ .path = "/token", .body = tokens("at-3", "rt-3", all) },
    } };
    try f.start();
    defer f.stop();
    var w: wire.Wire = .init(t.allocator, io);
    defer w.deinit();
    var x: chatgpt.Try = try .init(a, io, "urn:uuid:1", null, 1455);
    x.nonce = @splat('N');
    const p = try x.page(a);
    for ([_][2][]const u8{ .{ "client_id", "dynamic_agent_client" }, .{ "agent_name_hint", "Zinc" }, .{ "ext_agent_host_id", "urn:uuid:1" }, .{ "redirect_uri", "http://127.0.0.1:1455/auth/callback" }, .{ "resource", "https://api.openai.com/v1" }, .{ "code_challenge_method", "S256" } }) |k| try t.expectEqualStrings(k[1], (try oauth.param(a, p, k[0])).?);
    try t.expect(std.mem.indexOf(u8, p, &x.verifier) == null);
    const good = try std.fmt.allocPrint(a, "?code=c1&state={s}&client_id=oaiapp_1&scope=openid", .{x.state});
    const s = try x.finish(a, io, &w, at(&f), good, null);
    try t.expect(std.mem.eql(u8, s.access_token, "at-1") and std.mem.eql(u8, s.client_id, "oaiapp_1") and std.mem.eql(u8, s.email, "me@x.example"));
    const sent = f.seen.items[0].body;
    try t.expect(std.mem.indexOf(u8, sent, "grant_type=authorization_code&client_id=oaiapp_1&code=c1&code_verifier=") != null);
    // not allowed to use the plan
    try t.expectError(error.NoPlan, x.finish(a, io, &w, at(&f), good, null));
    // again, on the same registration: the answer names none, or the same
    var y: chatgpt.Try = try .init(a, io, "urn:uuid:1", .{ .client_id = "oaiapp_1", .subject = "user-1" }, 99);
    y.nonce = @splat('N');
    try t.expect(std.mem.indexOf(u8, try y.page(a), "client_id=oaiapp_1") != null and std.mem.indexOf(u8, try y.page(a), "agent_name_hint") == null);
    try t.expectEqualStrings("at-3", (try y.finish(a, io, &w, at(&f), try std.fmt.allocPrint(a, "http://127.0.0.1:99/auth/callback?code=c2&state={s}", .{y.state}), null)).access_token);
    const seen = f.seen.items.len;
    const E = struct { []const u8, anyerror };
    for ([_]E{
        .{ "?code=c&state=wrong", error.NotOurs },
        .{ try std.fmt.allocPrint(a, "?error=access_denied&state={s}", .{y.state}), error.Declined },
        .{ try std.fmt.allocPrint(a, "?code=c&state={s}&client_id=oaiapp_9", .{y.state}), error.NotOurs },
        .{ try std.fmt.allocPrint(a, "?code=c&state={s}&iss=https://evil.example", .{y.state}), error.NotOurs },
    }) |e| try t.expectError(e[1], y.finish(a, io, &w, at(&f), e[0], null));
    try t.expectError(error.Refused, x.finish(a, io, &w, at(&f), try std.fmt.allocPrint(a, "?code=c&state={s}", .{x.state}), null)); // no registration in it
    try t.expectEqual(seen, f.seen.items.len); // nothing was asked with those
}

test "chatgpt: the session is renewed in time, once for two chats, and ended" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var f: fake.Fake = .{ .a = a, .answers = &.{
        .{ .path = "/token", .body = tokens("at-2", "rt-2", all) },
        .{ .path = "/token", .status = "400 Bad Request", .body = "{\"error\":\"invalid_grant\"}" },
        .{ .path = "/revoke" },
    } };
    try f.start();
    defer f.stop();
    var w: wire.Wire = .init(t.allocator, io);
    defer w.deinit();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    const keys: Keys = .{ .io = io, .file = try std.fs.path.join(a, &.{ dir, "keys.json" }), .tool = "" };
    const old: chatgpt.Session = .{ .client_id = "oaiapp_1", .access_token = "at-1", .refresh_token = "rt-1", .until = 5 };
    _ = try keys.put(a, "chatgpt", try std.json.Stringify.valueAlloc(a, old, .{}));
    const lock = try std.fs.path.join(a, &.{ dir, "lock" });
    var h: chatgpt.Holder = .{ .a = a, .io = io, .wire = &w, .keys = keys, .at = at(&f), .lock_file = lock, .now = old };
    var h2 = h;
    try t.expectEqualStrings("at-2", try h.token(a, false, null));
    try t.expectEqualStrings("at-2", try h2.token(a, false, null)); // it finds the other's
    try t.expectEqualStrings("at-2", try h.token(a, false, null));
    try t.expectEqual(@as(usize, 1), f.seen.items.len);
    try t.expect(std.mem.indexOf(u8, f.seen.items[0].body, "grant_type=refresh_token&client_id=oaiapp_1&refresh_token=rt-1") != null);
    try t.expectError(error.SignIn, h.token(a, true, null)); // refused, and it cannot be renewed
    try t.expect(h.leave(null) and std.mem.indexOf(u8, f.seen.items[2].body, "token=rt-2") != null);
    keys.drop(a, "chatgpt");
    try t.expectError(error.SignIn, h.token(a, false, null));
    const id = try chatgpt.hostId(a, io);
    try t.expect(id.len == 45 and id[23] == '4' and std.mem.startsWith(u8, id, "urn:uuid:"));
}
