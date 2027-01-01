//! What Hugging Face says about a file before it is fetched (a HEAD request: the commit it is
//! from and, for the large files, its SHA-256), and which files of a directory were checked
//! against that. The checked ones are listed in `pull.sha256`, as `sha256sum -c` reads it.
const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const record = "pull.sha256";
pub const Sum = [64]u8;

pub const Head = struct { commit: ?[40]u8 = null, sha256: ?Sum = null, blob: ?[40]u8 = null };

/// The first answer that names something: huggingface.co names both, the CDN it sends us on to does not.
/// Before it can stand a proxy's own answer (to CONNECT), and those of tries that failed.
pub fn parse(text: []const u8) Head {
    @setRuntimeSafety(true);
    var h: Head = .{};
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        if (line.len == 0) if (h.commit != null or h.sha256 != null) break else continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const v = std.mem.trim(u8, line[colon + 1 ..], " \"");
        // a small file's etag is its git blob hash: 40 digits, no SHA-256
        if (std.ascii.eqlIgnoreCase(line[0..colon], "x-repo-commit")) h.commit = digits(40, v) else if (std.ascii.eqlIgnoreCase(line[0..colon], "x-linked-etag")) {
            h.sha256 = digits(64, v);
            if (h.sha256 == null) h.blob = digits(40, v);
        }
    }
    return h;
}

fn digits(comptime n: usize, s: []const u8) ?[n]u8 {
    if (s.len != n) return null;
    for (s) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return null;
    return s[0..n].*;
}

/// Ask about `base` + `file`. A server that cannot be reached is a failed download.
pub fn head(io: std.Io, gpa: std.mem.Allocator, base: []const u8, file: []const u8) !Head {
    const url = try std.fmt.allocPrint(gpa, "{s}{s}", .{ base, file });
    defer gpa.free(url);
    const r = std.process.run(gpa, io, .{ .argv = &.{ "curl", "-fsSI", "--connect-timeout", "30", "--max-time", "60", "--retry", "3", url } }) catch return error.DownloadFailed;
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    if (r.term != .exited or r.term.exited != 0) return error.DownloadFailed;
    return parse(r.stdout);
}

pub fn ofFile(io: std.Io, gpa: std.mem.Allocator, path: []const u8) !Sum {
    const f = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    const buf = try gpa.alloc(u8, 4 << 20);
    defer gpa.free(buf);
    var sha = Sha256.init(.{});
    var off: u64 = 0;
    while (true) {
        const n = try f.readPositionalAll(io, buf, off);
        if (n == 0) break;
        sha.update(buf[0..n]);
        off += n;
    }
    return std.fmt.bytesToHex(sha.finalResult(), .lower);
}

/// Whether an earlier run checked `file` against `sum`.
pub fn known(io: std.Io, gpa: std.mem.Allocator, dir: []const u8, file: []const u8, sum: Sum) bool {
    const text = readRecord(io, gpa, dir) orelse return false;
    defer gpa.free(text);
    var it = std.mem.tokenizeScalar(u8, text, '\n');
    var is = false; // the last line about a file counts
    while (it.next()) |l| {
        if (l.len > 66 and std.mem.eql(u8, l[66..], file)) is = std.mem.eql(u8, l[0..64], &sum);
    }
    return is;
}

pub fn add(io: std.Io, gpa: std.mem.Allocator, dir: []const u8, file: []const u8, sum: Sum) !void {
    const old = readRecord(io, gpa, dir);
    defer if (old) |t| gpa.free(t);
    const text = try std.fmt.allocPrint(gpa, "{s}{s}  {s}\n", .{ old orelse "", sum, file });
    defer gpa.free(text);
    const path = try std.fmt.allocPrint(gpa, "{s}/" ++ record, .{dir});
    defer gpa.free(path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text });
}

fn readRecord(io: std.Io, gpa: std.mem.Allocator, dir: []const u8) ?[]u8 {
    const path = std.fmt.allocPrint(gpa, "{s}/" ++ record, .{dir}) catch return null;
    defer gpa.free(path);
    return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20)) catch null;
}

test "head: the commit and the SHA-256 of Hugging Face's first answer" {
    const sha = "666d902ca53b8fe0be9053cb79a30337ded64a500432c16094e75c77c9e0f0b3";
    const h = parse("HTTP/2 302 \r\ncontent-length: 1110\r\nx-repo-commit: c93e56b88723044caa5fb44d752795e41f7a0cc8\r\nX-Linked-ETag: \"" ++ sha ++ "\"\r\n\r\n" ++
        "HTTP/2 200 \r\nx-linked-etag: \"none\"\r\n");
    try std.testing.expectEqualStrings("c93e56b88723044caa5fb44d752795e41f7a0cc8", &h.commit.?);
    try std.testing.expectEqualStrings(sha, &h.sha256.?);
    // a small file: a git hash is no SHA-256, but it names the blob
    const s = parse("HTTP/2 307\r\nx-linked-etag: \"c6393039cad71006c1fdad8ff242c781b32f6cde\"\r\n\r\n");
    try std.testing.expect(s.sha256 == null and s.commit == null);
    try std.testing.expectEqualStrings("c6393039cad71006c1fdad8ff242c781b32f6cde", &s.blob.?);
    try std.testing.expect(parse("").commit == null);
    try std.testing.expect(parse("x-repo-commit: ../../../../../../etc/passwd-and-some-more\n").commit == null);
    // behind a proxy its own answer comes first, in whatever words it likes; so does that of a try that failed
    for ([_][]const u8{ "HTTP/1.1 200 Connection established\r\n\r\n", "HTTP/1.1 200 OK\r\nProxy-Agent: x\r\n\r\n", "HTTP/2 503 \r\nretry-after: 1\r\n\r\n" }) |before| {
        const all = try std.mem.concat(std.testing.allocator, u8, &.{ before, "HTTP/2 302 \r\nx-repo-commit: c93e56b88723044caa5fb44d752795e41f7a0cc8\r\nx-linked-etag: \"" ++ sha ++ "\"\r\n\r\n" });
        defer std.testing.allocator.free(all);
        const p = parse(all);
        try std.testing.expect(p.commit != null and p.sha256 != null);
    }
}

test "record: what was checked, the last line about a file counting" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&b, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const x: Sum = @splat('a');
    const y: Sum = @splat('b');
    try std.testing.expect(!known(io, a, dir, "f", x));
    try add(io, a, dir, "f", x);
    try add(io, a, dir, "g", y);
    try std.testing.expect(known(io, a, dir, "f", x) and known(io, a, dir, "g", y) and !known(io, a, dir, "f", y));
    try add(io, a, dir, "f", y);
    try std.testing.expect(known(io, a, dir, "f", y) and !known(io, a, dir, "f", x));
}
