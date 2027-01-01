//! Sign-in for a web remote control of a chat session, with authenticator-app (TOTP) codes:
//! a 20-byte secret in the data folder (`remote-auth.json`, 0600, written by rename through
//! sys/private.zig as keyring.zig and uses.zig save theirs), codes checked here, and session
//! tokens kept only in memory. No network and no UI in this file: the caller passes the time
//! (unix seconds) and the code.
//!
//! make() stores a new secret (replacing any stored one), load() reads it back, and reset()
//! on a live Auth replaces it and clears every session, lock and used step. verify() takes
//! the current 30 s step's code or the one before or after it, but never a step at or before
//! the last one accepted. Five wrong codes lock sign-in for five minutes; each later lock
//! lasts twice as long, to an hour at most, and a success does not shorten that ladder. A
//! token from a success is 32 random bytes in hex, good for 12 hours.
const std = @import("std");
const Allocator = std.mem.Allocator;
const config = @import("../../../config.zig");
const private = @import("../../../operating_systems/private.zig");
const win = @import("builtin").os.tag == .windows;

pub const secret_len = 20;
pub const period_s: i64 = 30;
pub const max_wrong = 5;
pub const first_lock_s: i64 = 5 * 60;
pub const max_lock_s: i64 = 60 * 60;
pub const token_ttl_s: i64 = 12 * 60 * 60;
const max_sessions = 16;
const file_name = "remote-auth.json";

const Disk = struct { // the secret in base32, as otpauth carries it, and the lockout state
    secret: []const u8,
    wrong: u32 = 0,
    locked_until: i64 = 0,
    next_lock_s: i64 = first_lock_s,
    last_step: ?u64 = null,
};

pub const Auth = struct {
    secret: [secret_len]u8,
    last_step: ?u64 = null, // the newest step a code was accepted for; nothing at or before it again
    wrong: u32 = 0, // wrong codes since the last success or lock
    locked_until: i64 = 0, // unix s; 0: not locked
    next_lock_s: i64 = first_lock_s, // the next lock's length; doubles per lock, to max_lock_s
    sessions: [max_sessions]Session = @splat(.{}),
    dirty: bool = false, // wrong, the lock or last_step changed since the file was last saved (saveState)

    pub const Session = struct {
        token: [64]u8 = @splat(0), // the token in hex, as issued
        until: i64 = 0, // unix s; the token stands before it
        active: bool = false,
    };

    /// A new secret, stored in the data folder; any stored one is replaced.
    pub fn make(a: Allocator, io: std.Io, home: []const u8) !Auth {
        var raw: [secret_len]u8 = undefined;
        defer std.crypto.secureZero(u8, &raw);
        try io.randomSecure(&raw);
        const auth: Auth = .{ .secret = raw };
        try save(a, io, home, &auth.secret);
        return auth;
    }

    /// The stored secret; null: none stored. A file that is not one secret is error.Damaged.
    pub fn load(a: Allocator, io: std.Io, home: []const u8) !?Auth {
        const file = try path(a, io, home);
        const s = std.Io.Dir.cwd().readFileAlloc(io, file, a, .limited(1 << 20)) catch |e| return if (e == error.FileNotFound) null else e;
        const disk = std.json.parseFromSliceLeaky(Disk, a, s, .{ .ignore_unknown_fields = true }) catch return error.Damaged;
        var secret: [secret_len]u8 = undefined;
        const got = base32Decode(&secret, disk.secret) orelse return error.Damaged;
        if (got.len != secret_len) return error.Damaged;
        var next_lock = disk.next_lock_s;
        if (next_lock < first_lock_s) next_lock = first_lock_s;
        if (next_lock > max_lock_s) next_lock = max_lock_s;
        return Auth{ .secret = secret, .wrong = @min(disk.wrong, max_wrong), .locked_until = disk.locked_until, .next_lock_s = next_lock, .last_step = disk.last_step };
    }

    /// A new secret in place of this one: the file is rewritten, and sessions, the lock and
    /// used steps are cleared with it. Tokens already handed out no longer check.
    pub fn reset(self: *Auth, a: Allocator, io: std.Io, home: []const u8) !void {
        self.* = try make(a, io, home);
    }

    /// `code` at `now_s`: its token on a success, null on a wrong, used or locked-out try.
    /// While locked, no code is tried and trying does not lengthen the lock. A right code
    /// from a used or older step is refused, but is not counted as a guess.
    pub fn verify(self: *Auth, io: std.Io, code: []const u8, now_s: i64) !?[64]u8 {
        if (now_s < 0 or now_s < self.locked_until) return null;
        if (code.len != 6) return self.wrongNow(now_s);
        const given: [6]u8 = code[0..6].*;
        const step: u64 = @intCast(@divTrunc(now_s, period_s));
        var matched: ?u64 = null;
        const steps = [_]?u64{ if (step > 0) step - 1 else null, step, if (step < std.math.maxInt(u64) - 1) step + 1 else null };
        for (steps) |maybe| {
            const at = maybe orelse continue;
            if (std.crypto.timing_safe.eql([6]u8, codeAtStep(&self.secret, at), given)) matched = at;
        }
        const at = matched orelse return self.wrongNow(now_s);
        if (self.last_step) |last| if (at <= last) return null;
        self.last_step = at;
        self.wrong = 0;
        self.dirty = true;
        return self.issue(io, now_s);
    }

    fn wrongNow(self: *Auth, now_s: i64) !?[64]u8 {
        self.wrong += 1;
        self.dirty = true;
        if (self.wrong >= max_wrong) {
            self.wrong = 0;
            self.locked_until = now_s + self.next_lock_s;
            self.next_lock_s = @min(self.next_lock_s * 2, max_lock_s);
        }
        return null;
    }

    /// The lockout and used-step state beside the secret, so a restart keeps them: a lock
    /// cannot be waited out by restarting the server, and a code accepted before the
    /// restart stays used after it. Sessions are not saved: a restart signs every screen
    /// out, as it did. The caller holds whatever lock serialises verify() and calls this
    /// (while dirty) before letting go of it.
    pub fn saveState(self: *Auth, a: Allocator, io: std.Io, home: []const u8) !void {
        const file = try path(a, io, home);
        defer a.free(file);
        if (std.fs.path.dirname(file)) |d| try private.dirPath(io, d);
        // another program reset the secret while this one ran (`/remote reset`): its new one
        // stands, and this one's sessions end with the old
        var ar: std.heap.ArenaAllocator = .init(a);
        defer ar.deinit();
        if (try load(ar.allocator(), io, home)) |now| if (!std.mem.eql(u8, &now.secret, &self.secret)) {
            self.* = now;
            return;
        };
        var enc: [32]u8 = undefined;
        const stored = base32Encode(&enc, &self.secret);
        const disk = Disk{ .secret = stored, .wrong = self.wrong, .locked_until = self.locked_until, .next_lock_s = self.next_lock_s, .last_step = self.last_step };
        const data = try std.json.Stringify.valueAlloc(a, disk, .{ .whitespace = .indent_2 });
        defer a.free(data);
        try private.replace(io, file, data);
        self.dirty = false;
    }

    fn issue(self: *Auth, io: std.Io, now_s: i64) !?[64]u8 {
        var raw: [32]u8 = undefined;
        defer std.crypto.secureZero(u8, &raw);
        try io.randomSecure(&raw);
        const hex = std.fmt.bytesToHex(raw, .lower);
        var pick: usize = 0;
        var pick_until: i64 = std.math.maxInt(i64);
        for (0..self.sessions.len) |i| {
            const s = &self.sessions[i];
            if (!s.active or now_s >= s.until) {
                pick = i;
                break;
            }
            if (s.until < pick_until) {
                pick_until = s.until;
                pick = i;
            }
        }
        self.sessions[pick] = .{ .token = hex, .until = now_s + token_ttl_s, .active = true };
        return hex;
    }

    /// Whether `token` (as issued, in hex) is one this Auth handed out and has not expired
    /// or been taken back. Every session is compared, in constant time.
    pub fn checkToken(self: *const Auth, token: []const u8, now_s: i64) bool {
        if (token.len != 64) return false;
        const given: [64]u8 = token[0..64].*;
        var ok = false;
        for (self.sessions) |s| {
            const match = std.crypto.timing_safe.eql([64]u8, s.token, given);
            ok = ok or (match and s.active and now_s < s.until);
        }
        return ok;
    }

    /// Every session token is taken back.
    pub fn revokeAll(self: *Auth) void {
        for (&self.sessions) |*s| {
            std.crypto.secureZero(u8, &s.token);
            s.* = .{};
        }
    }

    /// `otpauth://totp/Zinc:<label>?secret=..&issuer=Zinc` for an authenticator app.
    pub fn otpauthUri(self: *const Auth, a: Allocator, label: []const u8) ![]u8 {
        var enc: [32]u8 = undefined; // secret_len bytes in base32
        const secret = base32Encode(&enc, &self.secret);
        var out: std.Io.Writer.Allocating = .init(a);
        try out.writer.writeAll("otpauth://totp/Zinc:");
        try quoted(&out.writer, label);
        try out.writer.print("?secret={s}&issuer=Zinc", .{secret});
        return out.written();
    }

    fn path(a: Allocator, io: std.Io, home: []const u8) ![]u8 {
        return std.fmt.allocPrint(a, "{s}/{s}/{s}", .{ home, config.dataDirName(io, home), file_name });
    }

    fn save(a: Allocator, io: std.Io, home: []const u8, secret: *const [secret_len]u8) !void {
        const file = try path(a, io, home);
        if (std.fs.path.dirname(file)) |d| try private.dirPath(io, d);
        var enc: [32]u8 = undefined;
        const stored = base32Encode(&enc, secret);
        try private.replace(io, file, try std.json.Stringify.valueAlloc(a, Disk{ .secret = stored }, .{ .whitespace = .indent_2 }));
    }
};

/// `s` as a value in an address (oauth.zig's quoted).
fn quoted(w: *std.Io.Writer, s: []const u8) !void {
    for (s) |c| if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') try w.writeByte(c) else try w.print("%{X:0>2}", .{c});
}

pub fn base32EncodedLen(n: usize) usize {
    return (n * 8 + 4) / 5;
}

const b32_alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"; // RFC 4648, no padding

pub fn base32Encode(dst: []u8, src: []const u8) []u8 {
    std.debug.assert(dst.len >= base32EncodedLen(src.len));
    var acc: u32 = 0;
    var nbits: u5 = 0;
    var out_i: usize = 0;
    for (src) |byte| {
        acc = (acc << 8) | byte;
        nbits += 8;
        while (nbits >= 5) {
            nbits -= 5;
            const idx: usize = @intCast((acc >> nbits) & 31);
            dst[out_i] = b32_alphabet[idx];
            out_i += 1;
            acc &= (@as(u32, 1) << nbits) - 1;
        }
    }
    if (nbits > 0) {
        const idx: usize = @intCast((acc << (5 - nbits)) & 31);
        dst[out_i] = b32_alphabet[idx];
        out_i += 1;
    }
    return dst[0..out_i];
}

/// The bytes in `src` (RFC 4648, no padding), or null: a bad character, a length no
/// encoding has, or more bytes than `dst` holds.
pub fn base32Decode(dst: []u8, src: []const u8) ?[]u8 {
    var acc: u32 = 0;
    var nbits: u5 = 0;
    var out_i: usize = 0;
    for (src) |c| {
        const v: u32 = switch (c) {
            'A'...'Z' => @as(u32, c - 'A'),
            '2'...'7' => @as(u32, c - '2') + 26,
            else => return null,
        };
        acc = (acc << 5) | v;
        nbits += 5;
        if (nbits >= 8) {
            nbits -= 8;
            if (out_i >= dst.len) return null;
            dst[out_i] = @truncate(acc >> nbits);
            out_i += 1;
            acc &= (@as(u32, 1) << nbits) - 1;
        }
    }
    if (nbits >= 5) return null; // bits of a character that makes no byte: not an encoding
    return dst[0..out_i];
}

/// The 6-digit code for `now_s` (unix seconds), RFC 6238 over HMAC-SHA1.
pub fn totp(secret: []const u8, now_s: i64) [6]u8 {
    return codeAtStep(secret, @intCast(@divTrunc(@max(now_s, 0), period_s)));
}

pub fn codeAtStep(secret: []const u8, step: u64) [6]u8 {
    var counter: [8]u8 = undefined;
    std.mem.writeInt(u64, &counter, step, .big);
    const mac = hmacSha1(secret, &counter);
    const at: usize = mac[19] & 0x0f;
    const binary = std.mem.readInt(u32, mac[at..][0..4], .big) & 0x7fff_ffff;
    var out: [6]u8 = undefined;
    _ = std.fmt.bufPrint(&out, "{d:0>6}", .{binary % 1_000_000}) catch unreachable;
    return out;
}

fn hmacSha1(key: []const u8, msg: []const u8) [20]u8 {
    var block: [64]u8 = @splat(0);
    if (key.len > block.len) {
        var hk = std.crypto.hash.Sha1.init(.{});
        hk.update(key);
        const hashed = hk.finalResult();
        @memcpy(block[0..20], hashed[0..]);
    } else {
        @memcpy(block[0..key.len], key);
    }
    var inner: [64]u8 = undefined;
    var outer: [64]u8 = undefined;
    for (block, 0..) |b, i| {
        inner[i] = b ^ 0x36;
        outer[i] = b ^ 0x5c;
    }
    var h = std.crypto.hash.Sha1.init(.{});
    h.update(&inner);
    h.update(msg);
    const mid = h.finalResult();
    var h2 = std.crypto.hash.Sha1.init(.{});
    h2.update(&outer);
    h2.update(&mid);
    return h2.finalResult();
}

test "remote_auth: base32 is RFC 4648 without padding" {
    const vectors = [_][2][]const u8{
        .{ "", "" },
        .{ "f", "MY" },
        .{ "fo", "MZXQ" },
        .{ "foo", "MZXW6" },
        .{ "foob", "MZXW6YQ" },
        .{ "fooba", "MZXW6YTB" },
        .{ "foobar", "MZXW6YTBOI" },
    };
    for (vectors) |v| {
        var enc: [16]u8 = undefined;
        try std.testing.expectEqualStrings(v[1], base32Encode(&enc, v[0]));
        var dec: [16]u8 = undefined;
        try std.testing.expectEqualStrings(v[0], base32Decode(&dec, v[1]).?);
    }
    var enc: [32]u8 = undefined;
    try std.testing.expectEqualStrings("GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ", base32Encode(&enc, "12345678901234567890"));
    for ([_][]const u8{ "M", "MZX", "MY======", "mY", "M1" }) |bad| {
        var dec: [16]u8 = undefined;
        try std.testing.expect(base32Decode(&dec, bad) == null);
    }
}

test "remote_auth: TOTP matches the RFC 6238 SHA-1 vectors, at 6 digits" {
    const secret = "12345678901234567890";
    const vectors = [_]struct { at: i64, code: []const u8 }{
        .{ .at = 59, .code = "287082" },
        .{ .at = 1_111_111_109, .code = "081804" },
        .{ .at = 1_111_111_111, .code = "050471" },
        .{ .at = 1_234_567_890, .code = "005924" },
        .{ .at = 2_000_000_000, .code = "279037" },
        .{ .at = 20_000_000_000, .code = "353130" },
    };
    for (vectors) |v| try std.testing.expectEqualStrings(v.code, &totp(secret, v.at));
}

test "remote_auth: a step in the window is accepted once, and no older step after it" {
    const io = std.testing.io;
    const rfc = "12345678901234567890";
    var auth: Auth = .{ .secret = @splat(0) };
    @memcpy(auth.secret[0..rfc.len], rfc);
    const t0: i64 = 1_111_111_109;
    const fwd = totp(&auth.secret, t0 + 30); // one step ahead of now is in the window
    try std.testing.expect((try auth.verify(io, &fwd, t0)) != null);
    try std.testing.expect((try auth.verify(io, &fwd, t0)) == null); // the same again
    const cur = totp(&auth.secret, t0);
    try std.testing.expect((try auth.verify(io, &cur, t0)) == null); // older than the accepted step
    try std.testing.expect((try auth.verify(io, &cur, t0 + 30)) == null); // at its own step, still older
    var fresh: Auth = .{ .secret = @splat(0) }; // and a step back, before anything newer
    @memcpy(fresh.secret[0..rfc.len], rfc);
    const back = totp(&fresh.secret, t0 - 30);
    try std.testing.expect((try fresh.verify(io, &back, t0)) != null);
    try std.testing.expect((try fresh.verify(io, &back, t0 + 30)) == null);
}

test "remote_auth: five wrong codes lock for five minutes, the next lock for ten" {
    const io = std.testing.io;
    const rfc = "12345678901234567890";
    var auth: Auth = .{ .secret = @splat(0) };
    @memcpy(auth.secret[0..rfc.len], rfc);
    const T = struct {
        fn badCode(secret: []const u8, now_s: i64) [6]u8 {
            const near = [_][6]u8{ totp(secret, now_s - 30), totp(secret, now_s), totp(secret, now_s + 30) };
            for ([_][]const u8{ "000000", "111111", "222222", "333333", "444444", "555555" }) |x| {
                var clash = false;
                for (near) |n| {
                    if (std.mem.eql(u8, &n, x)) clash = true;
                }
                if (!clash) return x[0..6].*;
            }
            unreachable;
        }
    };
    const t0: i64 = 2_000_000_000;
    for (0..4) |_| try std.testing.expect((try auth.verify(io, &T.badCode(&auth.secret, t0), t0)) == null);
    try std.testing.expectEqual(@as(i64, 0), auth.locked_until);
    try std.testing.expect((try auth.verify(io, &T.badCode(&auth.secret, t0), t0)) == null); // the fifth
    try std.testing.expectEqual(t0 + first_lock_s, auth.locked_until);
    const still = totp(&auth.secret, t0 + first_lock_s - 1);
    try std.testing.expect((try auth.verify(io, &still, t0 + first_lock_s - 1)) == null); // right code, locked out
    try std.testing.expectEqual(t0 + first_lock_s, auth.locked_until); // and the try lengthened nothing
    const open1 = totp(&auth.secret, t0 + first_lock_s);
    try std.testing.expect((try auth.verify(io, &open1, t0 + first_lock_s)) != null);
    const t1 = t0 + first_lock_s; // the next lock lasts twice as long
    for (0..5) |_| try std.testing.expect((try auth.verify(io, &T.badCode(&auth.secret, t1), t1)) == null);
    try std.testing.expectEqual(t1 + 2 * first_lock_s, auth.locked_until);
    const still2 = totp(&auth.secret, t1 + 2 * first_lock_s - 1);
    try std.testing.expect((try auth.verify(io, &still2, t1 + 2 * first_lock_s - 1)) == null);
    const open2 = totp(&auth.secret, t1 + 2 * first_lock_s);
    try std.testing.expect((try auth.verify(io, &open2, t1 + 2 * first_lock_s)) != null);
}

test "remote_auth: a token stands for 12 hours, and revokeAll takes it back" {
    const io = std.testing.io;
    const rfc = "12345678901234567890";
    var auth: Auth = .{ .secret = @splat(0) };
    @memcpy(auth.secret[0..rfc.len], rfc);
    const t0: i64 = 1_234_567_890;
    const code = totp(&auth.secret, t0);
    const tok = (try auth.verify(io, &code, t0)).?;
    try std.testing.expectEqual(@as(usize, 64), tok.len);
    for (tok) |c| try std.testing.expect((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'));
    try std.testing.expect(auth.checkToken(&tok, t0));
    try std.testing.expect(auth.checkToken(&tok, t0 + token_ttl_s - 1));
    try std.testing.expect(!auth.checkToken(&tok, t0 + token_ttl_s));
    var wrong = tok;
    wrong[0] = if (wrong[0] == '0') '1' else '0';
    try std.testing.expect(!auth.checkToken(&wrong, t0));
    try std.testing.expect(!auth.checkToken(tok[0..63], t0));
    auth.revokeAll();
    try std.testing.expect(!auth.checkToken(&tok, t0));
}

test "remote_auth: the otpauth URI carries issuer, label and the base32 secret" {
    const rfc = "12345678901234567890";
    var auth: Auth = .{ .secret = @splat(0) };
    @memcpy(auth.secret[0..rfc.len], rfc);
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try std.testing.expectEqualStrings("otpauth://totp/Zinc:brook%40example.com?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&issuer=Zinc", try auth.otpauthUri(a, "brook@example.com"));
    try std.testing.expectEqualStrings("otpauth://totp/Zinc:laptop?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&issuer=Zinc", try auth.otpauthUri(a, "laptop"));
}

test "remote_auth: made in the data folder, 0600, loaded back, and reset" {
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const home = try t.dir.realPathFileAlloc(io, ".", a);
    try std.testing.expect((try Auth.load(a, io, home)) == null);
    var auth = try Auth.make(a, io, home);
    const dn = config.dataDirName(io, home);
    const sub = try std.fmt.allocPrint(a, "{s}/{s}", .{ dn, file_name });
    const disk = try std.Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/{s}", .{ home, sub }), a, .limited(1 << 20));
    var enc: [32]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, disk, base32Encode(&enc, &auth.secret)) != null);
    if (!win) {
        try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast((try t.dir.statFile(io, sub, .{})).permissions.toMode())) & 0o777);
        try std.testing.expectEqual(@as(u32, 0o700), @as(u32, @intCast((try t.dir.statFile(io, dn, .{})).permissions.toMode())) & 0o777);
    }
    const loaded = (try Auth.load(a, io, home)).?;
    try std.testing.expectEqualSlices(u8, &auth.secret, &loaded.secret);
    const now: i64 = 2_000_000_000;
    const code = totp(&auth.secret, now);
    const tok = (try auth.verify(io, &code, now)).?;
    try auth.reset(a, io, home);
    try std.testing.expect(!auth.checkToken(&tok, now));
    try std.testing.expect(!std.mem.eql(u8, &auth.secret, &loaded.secret));
    const code2 = totp(&auth.secret, now); // the new secret's codes stand, with a fresh step
    try std.testing.expect((try auth.verify(io, &code2, now)) != null);
    const reloaded = (try Auth.load(a, io, home)).?;
    try std.testing.expectEqualSlices(u8, &auth.secret, &reloaded.secret);
    try t.dir.writeFile(io, .{ .sub_path = sub, .data = "{\"secret\":\"MY\"}" });
    try std.testing.expectError(error.Damaged, Auth.load(a, io, home));
    try t.dir.writeFile(io, .{ .sub_path = sub, .data = "not json" });
    try std.testing.expectError(error.Damaged, Auth.load(a, io, home));
}

test "remote_auth: the wrong count, the lock and a used step survive a reload" {
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const home = try t.dir.realPathFileAlloc(io, ".", a);
    const dn = config.dataDirName(io, home);
    const sub = try std.fmt.allocPrint(a, "{s}/{s}", .{ dn, file_name });
    // a file with only a secret (as older versions wrote) loads with no lock standing
    try t.dir.createDirPath(io, dn);
    try t.dir.writeFile(io, .{ .sub_path = sub, .data = "{\"secret\":\"GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ\"}" });
    var auth = (try Auth.load(a, io, home)).?;
    try std.testing.expectEqual(@as(u32, 0), auth.wrong);
    try std.testing.expectEqual(@as(i64, 0), auth.locked_until);
    try std.testing.expectEqual(@as(i64, first_lock_s), auth.next_lock_s);
    try std.testing.expect(auth.last_step == null);

    const T = struct {
        fn badCode(secret: []const u8, now_s: i64) [6]u8 {
            const near = [_][6]u8{ totp(secret, now_s - 30), totp(secret, now_s), totp(secret, now_s + 30) };
            for ([_][]const u8{ "000000", "111111", "222222", "333333", "444444", "555555" }) |x| {
                var clash = false;
                for (near) |n| {
                    if (std.mem.eql(u8, &n, x)) clash = true;
                }
                if (!clash) return x[0..6].*;
            }
            unreachable;
        }
    };
    const t0: i64 = 2_000_000_000;
    for (0..3) |_| try std.testing.expect((try auth.verify(io, &T.badCode(&auth.secret, t0), t0)) == null);
    try std.testing.expect(auth.dirty);
    try auth.saveState(a, io, home);
    try std.testing.expect(!auth.dirty);
    var loaded = (try Auth.load(a, io, home)).?;
    try std.testing.expectEqual(@as(u32, 3), loaded.wrong); // a restart kept the count
    for (0..2) |_| try std.testing.expect((try loaded.verify(io, &T.badCode(&loaded.secret, t0), t0)) == null);
    try std.testing.expectEqual(t0 + first_lock_s, loaded.locked_until);
    try loaded.saveState(a, io, home);
    var locked = (try Auth.load(a, io, home)).?;
    const right = totp(&locked.secret, t0 + first_lock_s - 1);
    try std.testing.expect((try locked.verify(io, &right, t0 + first_lock_s - 1)) == null); // still locked after the reload
    const open = totp(&locked.secret, t0 + first_lock_s);
    try std.testing.expect((try locked.verify(io, &open, t0 + first_lock_s)) != null);
    try locked.saveState(a, io, home);
    var used = (try Auth.load(a, io, home)).?;
    try std.testing.expect((try used.verify(io, &open, t0 + first_lock_s)) == null); // the step stayed used
    try std.testing.expectEqual(@as(u32, 0), used.wrong);
    try std.testing.expectEqual(@as(i64, 2 * first_lock_s), used.next_lock_s); // and the ladder kept its rung
}

test "remote_auth: a server that still holds the old secret does not write it over a reset one" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const home = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var server: Auth = .{ .secret = @splat(1) };
    try server.saveState(a, io, home);
    var other = (try Auth.load(a, io, home)).?;
    try other.reset(a, io, home);
    server.dirty = true;
    try server.saveState(a, io, home);
    try std.testing.expectEqualSlices(u8, &other.secret, &(try Auth.load(a, io, home)).?.secret);
    try std.testing.expectEqualSlices(u8, &other.secret, &server.secret);
}
