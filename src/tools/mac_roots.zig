//! The certificates https needs in the sandbox. macOS' own programs ask a service whom to trust
//! (trustd), and a command reaches no service (seatbelt.zig): that one also fetches addresses that
//! stand in a certificate, so it would be a way around the web gate. The list in /etc/ssl is old and
//! lacks many. So Apple's list of roots, which is no secret, is written out once, beside the
//! commands' HOME where they cannot change it, and the environment names it to the tools that take one.
//! A Go program takes none, and Apple's own python3 and ruby only know the list in /etc/ssl: where that
//! does not do they have to run outside.
const std = @import("std");
const Allocator = std.mem.Allocator;
const cwd = std.Io.Dir.cwd;

const from = "/System/Library/Keychains/SystemRootCertificates.keychain";
/// What names it: OpenSSL (python, ruby, perl), curl, git, cargo, pip, node.
pub const names = [_][]const u8{ "SSL_CERT_FILE", "CURL_CA_BUNDLE", "GIT_SSL_CAINFO", "CARGO_HTTP_CAINFO", "REQUESTS_CA_BUNDLE", "PIP_CERT", "NODE_EXTRA_CA_CERTS" };
/// What a program says that has to ask macOS.
const signs = [_][]const u8{ "OSStatus -26276", "x509: ", "SSL certificate problem", "certificate verify failed", "CERTIFICATE_VERIFY_FAILED" };
pub const hint = "In the sandbox no program can ask macOS which certificates to trust. One that takes no list (Go programs, gh, and on some sites Apple's own python3 and ruby) runs with outside";

pub fn refused(text: []const u8) bool {
    for (signs) |s| if (std.mem.indexOf(u8, text, s) != null) return true;
    return false;
}

/// The file, made anew when macOS' own is newer. Null: there is none, and the tools go by /etc/ssl.
pub fn file(a: Allocator, io: std.Io, cache: []const u8) !?[]const u8 {
    const path = try std.mem.concat(a, u8, &.{ cache, "-roots.pem" });
    const theirs = cwd().statFile(io, from, .{}) catch return null;
    if (cwd().statFile(io, path, .{ .follow_symlinks = false })) |st| {
        if (st.kind == .file and st.size > 0 and st.mtime.nanoseconds >= theirs.mtime.nanoseconds) return path;
    } else |_| {}
    const r = std.process.run(a, io, .{ .argv = &.{ "/usr/bin/security", "find-certificate", "-a", "-p", from }, .stdout_limit = .limited(8 << 20), .stderr_limit = .limited(1 << 12), .timeout = .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } } }) catch |e| return if (e == error.OutOfMemory) e else null;
    if (!r.term.success() or std.mem.count(u8, r.stdout, "-----BEGIN CERTIFICATE-----") < 20) return null;
    @import("../sys/private.zig").replace(io, path, r.stdout) catch return null;
    return path;
}

test "mac roots: written once, and none of the user's own" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const io = std.testing.io;
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const cache = try std.fs.path.join(a, &.{ try t.dir.realPathFileAlloc(io, ".", a), "home" });
    const one = (try file(a, io, cache)).?;
    const st = try cwd().statFile(io, one, .{});
    try std.testing.expectEqualStrings(one, (try file(a, io, cache)).?);
    try std.testing.expectEqual(st.inode, (try cwd().statFile(io, one, .{})).inode);
    try std.testing.expect(std.mem.count(u8, try cwd().readFileAlloc(io, one, a, .limited(8 << 20)), "BEGIN CERTIFICATE") > 100);
}
