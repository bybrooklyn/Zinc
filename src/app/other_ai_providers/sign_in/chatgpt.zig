//! Sign in with ChatGPT, as OpenAI offers it to open-source programs that run on the user's
//! computer (developers.openai.com/siwc/token-sharing-open-source): Zinc registers itself
//! while the user signs in, and uses their plan through the public Responses API. Nothing of
//! Codex or its login is touched.
const std = @import("std");
const oauth = @import("oauth.zig");
const wire = @import("../connection/wire.zig");
const got = @import("../formats/got.zig");
const Keys = @import("keys.zig").Keys;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const b64 = std.base64.url_safe_no_pad;

pub const issuer = "https://auth.openai.com";
pub const path = "/auth/callback"; // only the port may ever change
const resource = "https://api.openai.com/v1";
const scopes = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct";
const use_plan = "chatgpt.tokens.use.direct";
const first_time = "dynamic_agent_client";

/// Where OpenAI is; the tests have their own.
pub const At = struct {
    token: []const u8 = issuer ++ "/api/accounts/oauth/token",
    revoke: []const u8 = issuer ++ "/api/accounts/oauth/revoke",
    keys: []const u8 = issuer ++ "/.well-known/jwks.json",
};

/// What Zinc keeps of an account when nobody is signed in: the registration is used again.
pub const Known = struct { client_id: []const u8, subject: []const u8 };

/// A session; it is kept where keys are kept (keys.zig), as JSON.
pub const Session = struct {
    client_id: []const u8,
    subject: []const u8 = "",
    email: []const u8 = "",
    access_token: []const u8,
    refresh_token: []const u8,
    until: i64, // when the access token ends, in seconds

    pub fn read(a: Allocator, s: []const u8) ?Session {
        return std.json.parseFromSliceLeaky(Session, a, s, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch null;
    }
};

/// This computer's name at OpenAI: random, and the same from then on.
pub fn hostId(a: Allocator, io: std.Io) ![]const u8 {
    var r: [16]u8 = undefined;
    io.random(&r);
    r[6] = r[6] & 0x0f | 0x40;
    r[8] = r[8] & 0x3f | 0x80;
    return std.fmt.allocPrint(a, "urn:uuid:{x}-{x}-{x}-{x}-{x}", .{ r[0..4], r[4..6], r[6..8], r[8..10], r[10..16] });
}

pub const Try = struct {
    verifier: [43]u8,
    state: [43]u8,
    nonce: [43]u8,
    host: []const u8,
    known: ?Known,
    back: []const u8, // the address the browser comes back to

    pub fn init(a: Allocator, io: std.Io, host: []const u8, known: ?Known, port: u16) !Try {
        return .{ .verifier = oauth.random(io), .state = oauth.random(io), .nonce = oauth.random(io), .host = host, .known = known, .back = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}" ++ path, .{port}) };
    }

    pub fn page(t: *const Try, a: Allocator) ![]const u8 {
        const c = oauth.challenge(&t.verifier);
        var f: std.ArrayList([2][]const u8) = .empty;
        try f.append(a, .{ "client_id", if (t.known) |k| k.client_id else first_time });
        if (t.known == null) try f.append(a, .{ "agent_name_hint", "Zinc" });
        try f.appendSlice(a, &.{
            .{ "ext_agent_host_id", t.host }, .{ "response_type", "code" },         .{ "redirect_uri", t.back },
            .{ "scope", scopes },             .{ "resource", resource },            .{ "state", &t.state },
            .{ "nonce", &t.nonce },           .{ "code_challenge_method", "S256" }, .{ "code_challenge", &c },
        });
        return std.mem.concat(a, u8, &.{ issuer ++ "/api/accounts/authorize?", try oauth.form(a, f.items) });
    }

    /// The session for the answer the browser came back with (its whole address, or the part
    /// from the "?" on).
    pub fn finish(t: *const Try, a: Allocator, io: std.Io, w: *wire.Wire, at: At, answer: []const u8, stop: ?wire.Stop) !Session {
        if (!eql(u8, try oauth.param(a, answer, "state") orelse "", &t.state)) return error.NotOurs;
        if (try oauth.param(a, answer, "iss")) |i| if (!eql(u8, i, issuer)) return error.NotOurs;
        if (try oauth.param(a, answer, "error")) |e| return if (eql(u8, e, "access_denied")) error.Declined else error.Refused;
        const code = try oauth.param(a, answer, "code") orelse return error.Refused;
        const given = try oauth.param(a, answer, "client_id");
        const client = if (t.known) |k| blk: {
            if (given) |g| if (!eql(u8, g, k.client_id)) return error.NotOurs;
            break :blk k.client_id;
        } else given orelse return error.Refused; // not registered: nothing to go on with
        if (eql(u8, client, first_time)) return error.Refused;
        const r = try post(a, w, at.token, &.{ .{ "grant_type", "authorization_code" }, .{ "client_id", client }, .{ "code", code }, .{ "code_verifier", &t.verifier }, .{ "redirect_uri", t.back }, .{ "resource", resource } }, stop);
        if (r.status != 200) return error.Refused;
        const o = got.parse(a, r.body) orelse return error.Refused;
        const now = seconds(io);
        const claims = try identity(a, w, at, got.str(o, "id_token"), client, &t.nonce, now, stop);
        const sub = got.str(claims, "sub");
        if (sub.len == 0) return error.NotOurs;
        if (t.known) |k| if (!eql(u8, k.subject, sub)) return error.OtherAccount;
        var it = std.mem.tokenizeScalar(u8, got.str(o, "scope"), ' ');
        while (it.next()) |s| {
            if (eql(u8, s, use_plan)) break;
        } else return error.NoPlan;
        return session(o, .{ .client_id = client, .subject = sub, .email = got.str(claims, "email"), .access_token = "", .refresh_token = "", .until = 0 }, now) orelse error.Refused;
    }
};

fn seconds(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
}

fn session(o: got.Obj, old: Session, now: i64) ?Session {
    var s = old;
    if (got.str(o, "access_token").len == 0) return null;
    s.access_token = got.str(o, "access_token");
    if (got.str(o, "refresh_token").len > 0) s.refresh_token = got.str(o, "refresh_token");
    s.until = now + @as(i64, @intCast(@min(got.int(o, "expires_in") orelse 3600, 86400)));
    return s;
}

fn post(a: Allocator, w: *wire.Wire, url: []const u8, fields: []const [2][]const u8, stop: ?wire.Stop) !wire.Whole {
    return w.fetch(a, .{ .url = url, .body = try oauth.form(a, fields), .kind = "application/x-www-form-urlencoded", .quiet_ms = 30_000, .stop = stop });
}

/// The claims of an ID token that is really OpenAI's, for this client and this attempt.
fn identity(a: Allocator, w: *wire.Wire, at: At, token: []const u8, client: []const u8, nonce: []const u8, now: i64, stop: ?wire.Stop) !got.Obj {
    const r = try w.fetch(a, .{ .method = .GET, .url = at.keys, .quiet_ms = 20_000, .stop = stop });
    if (r.status != 200) return error.BrokenOff;
    return verify(a, r.body, token, client, nonce, now) catch |e| if (e == error.OutOfMemory) error.OutOfMemory else error.NotOurs;
}

pub fn verify(a: Allocator, keys: []const u8, token: []const u8, client: []const u8, nonce: []const u8, now: i64) !got.Obj {
    var it = std.mem.splitScalar(u8, token, '.');
    const h64 = it.next() orelse return error.Bad;
    const c64 = it.next() orelse return error.Bad;
    const s64 = it.next() orelse return error.Bad;
    if (it.next() != null) return error.Bad;
    const head = got.parse(a, try plain(a, h64)) orelse return error.Bad;
    if (!eql(u8, got.str(head, "alg"), "RS256")) return error.Bad;
    const sign = try plain(a, s64);
    const root = got.parse(a, keys) orelse return error.Bad;
    const rsa = std.crypto.Certificate.rsa;
    for (got.list(root, "keys")) |k| {
        if (k != .object or !eql(u8, got.str(k.object, "kid"), got.str(head, "kid"))) continue;
        const n = try plain(a, got.str(k.object, "n"));
        const key: rsa.PublicKey = try .fromBytes(try plain(a, got.str(k.object, "e")), n);
        const said = token[0 .. h64.len + 1 + c64.len];
        switch (n.len) {
            inline 256, 384, 512 => |len| {
                if (sign.len != len) return error.Bad;
                try rsa.PKCS1v1_5Signature.verify(len, sign[0..len], said, key, std.crypto.hash.sha2.Sha256);
            },
            else => return error.Bad,
        }
        break;
    } else return error.Bad;
    const c = got.parse(a, try plain(a, c64)) orelse return error.Bad;
    if (!eql(u8, got.str(c, "iss"), issuer) or !eql(u8, got.str(c, "nonce"), nonce)) return error.Bad;
    for (got.list(c, "aud")) |x| {
        if (x == .string and eql(u8, x.string, client)) break;
    } else if (!eql(u8, got.str(c, "aud"), client)) return error.Bad;
    if ((got.int(c, "exp") orelse 0) + 60 < now) return error.Bad;
    return c;
}

fn plain(a: Allocator, s: []const u8) ![]u8 {
    const out = try a.alloc(u8, try b64.Decoder.calcSizeForSlice(s));
    try b64.Decoder.decode(out, s);
    return out;
}

/// Keeps a session alive and hands out its token: for conn.zig's Keyer.
pub const Holder = struct {
    a: Allocator, // an arena
    io: std.Io,
    wire: *wire.Wire,
    keys: Keys,
    id: []const u8 = "chatgpt",
    at: At = .{},
    lock_file: []const u8, // two chats must not use up one refresh token
    mu: std.Io.Mutex = .init,
    now: ?Session = null,

    pub fn token(h: *Holder, a: Allocator, stale: bool, stop: ?wire.Stop) ![]const u8 {
        h.mu.lockUncancelable(h.io);
        defer h.mu.unlock(h.io);
        if (h.now == null) h.now = .read(h.a, h.keys.get(h.a, h.id) orelse return error.SignIn);
        if (h.now == null) return error.SignIn;
        if (stale or h.now.?.until - seconds(h.io) < 120) try h.renew(stop);
        return a.dupe(u8, h.now.?.access_token);
    }

    fn renew(h: *Holder, stop: ?wire.Stop) !void {
        const f = std.Io.Dir.cwd().createFile(h.io, h.lock_file, .{ .truncate = false, .lock = .exclusive }) catch null;
        defer if (f) |x| x.close(h.io);
        // another chat may have done it meanwhile
        if (h.keys.get(h.a, h.id)) |s| if (Session.read(h.a, s)) |x| {
            const other = !eql(u8, x.access_token, h.now.?.access_token);
            h.now = x;
            if (other and x.until - seconds(h.io) >= 120) return;
        };
        const s = h.now.?;
        const r = try post(h.a, h.wire, h.at.token, &.{ .{ "grant_type", "refresh_token" }, .{ "client_id", s.client_id }, .{ "refresh_token", s.refresh_token }, .{ "resource", resource } }, stop);
        if (r.status >= 500 or r.status == 429) return error.BrokenOff;
        const o = got.parse(h.a, r.body) orelse return error.BrokenOff;
        if (r.status != 200) return error.SignIn; // it was used, revoked or is too old
        h.now = session(o, s, seconds(h.io)) orelse return error.BrokenOff;
        _ = try h.keys.put(h.a, h.id, try std.json.Stringify.valueAlloc(h.a, h.now.?, .{}));
    }

    /// Sign out: OpenAI is told, too. False: it could not be told.
    pub fn leave(h: *Holder, stop: ?wire.Stop) bool {
        h.mu.lockUncancelable(h.io);
        defer h.mu.unlock(h.io);
        const s = h.now orelse Session.read(h.a, h.keys.get(h.a, h.id) orelse return true) orelse return true;
        h.now = null;
        const r = post(h.a, h.wire, h.at.revoke, &.{ .{ "token", s.refresh_token }, .{ "token_type_hint", "refresh_token" }, .{ "client_id", s.client_id } }, stop) catch return false;
        return r.status == 200;
    }

    pub fn keyer(h: *Holder) @import("../connection/conn.zig").Keyer {
        return .{ .ctx = h, .f = give };
    }
    fn give(ctx: *anyopaque, a: Allocator, stale: bool, stop: ?wire.Stop) anyerror![]const u8 {
        const h: *Holder = @ptrCast(@alignCast(ctx));
        return h.token(a, stale, stop);
    }
};

test {
    _ = @import("chatgpt_test.zig");
}
