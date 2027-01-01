//! A video or audio file the user puts into a message: what kind it is by its first bytes, and
//! a video's frames through ffmpeg. Ffmpeg is started only as an argv list (never a shell),
//! found off the project's folders (on_path.zig), with no stdin and a time limit; the frames
//! come back as pictures in a folder of our own that is taken away again.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const picture = @import("../../../agent_tools/files/picture.zig");
const Picture = picture.Picture;
const Allocator = std.mem.Allocator;
const win = @import("builtin").os.tag == .windows;

pub const Kind = enum { video, audio };

pub const File = struct { kind: Kind, mime: []const u8 };

pub const video_exts = [_][]const u8{ ".mp4", ".mov", ".webm", ".mkv", ".avi", ".m4v" };
pub const audio_exts = [_][]const u8{ ".mp3", ".wav", ".ogg", ".oga", ".flac", ".m4a", ".aac", ".opus", ".aif", ".aiff" };

/// Whether a path ends like one of these.
pub fn named(path: []const u8) bool {
    return kindByName(path) != null;
}

pub fn kindByName(path: []const u8) ?Kind {
    for (video_exts) |x| if (std.ascii.endsWithIgnoreCase(path, x)) return .video;
    for (audio_exts) |x| if (std.ascii.endsWithIgnoreCase(path, x)) return .audio;
    return null;
}

pub const max_file = 32 << 20;
/// More than this is not sent as it is (a provider's request limit is near 20 MB): a video
/// goes as frames instead, an audio file is refused with its reason said.
pub const max_native = 16 << 20;

pub const too_big = std.fmt.comptimePrint("is too large: at most {d} MB", .{max_file >> 20});

pub const Opened = union(enum) { ok: File, no: []const u8 };

/// By the first bytes, as pictures are (picture.zig): a name proves nothing. `path` only
/// tells an .m4a from an .mp4, whose boxes look alike.
pub fn open(path: []const u8, bytes: []const u8) Opened {
    if (bytes.len == 0) return .{ .no = "is empty" };
    if (bytes.len > max_file) return .{ .no = too_big };
    const f = kindOf(path, bytes) orelse return .{ .no = switch (kindByName(path) orelse .video) {
        .video => "is not a video file",
        .audio => "is not an audio file",
    } };
    // a picture with a video's name is no video, and the other way round
    if (named(path) and kindByName(path).? != f.kind and !std.ascii.endsWithIgnoreCase(path, ".m4a")) {
        if (f.kind == .video and kindByName(path).? == .audio) return .{ .no = "is not an audio file" };
        if (f.kind == .audio and kindByName(path).? == .video) return .{ .no = "is not a video file" };
    }
    return .{ .ok = f };
}

pub fn kindOf(path: []const u8, b: []const u8) ?File {
    const has = struct {
        fn f(x: []const u8, at: usize, s: []const u8) bool {
            return x.len >= at + s.len and std.mem.eql(u8, x[at .. at + s.len], s);
        }
    }.f;
    if (b.len >= 12 and has(b, 4, "ftyp")) {
        if (std.ascii.endsWithIgnoreCase(path, ".m4a") or has(b, 8, "M4A")) return .{ .kind = .audio, .mime = "audio/mp4" };
        if (has(b, 8, "qt  ")) return .{ .kind = .video, .mime = "video/quicktime" };
        return .{ .kind = .video, .mime = "video/mp4" };
    }
    if (b.len >= 4 and b[0] == 0x1a and b[1] == 0x45 and b[2] == 0xdf and b[3] == 0xa3)
        return .{ .kind = .video, .mime = if (std.ascii.endsWithIgnoreCase(path, ".mkv")) "video/x-matroska" else "video/webm" };
    if (b.len >= 12 and has(b, 0, "RIFF") and has(b, 8, "AVI ")) return .{ .kind = .video, .mime = "video/x-msvideo" };
    if (b.len >= 12 and has(b, 0, "RIFF") and has(b, 8, "WAVE")) return .{ .kind = .audio, .mime = "audio/wav" };
    if (b.len >= 12 and has(b, 0, "FORM") and (has(b, 8, "AIFF") or has(b, 8, "AIFC"))) return .{ .kind = .audio, .mime = "audio/aiff" };
    if (has(b, 0, "OggS")) return .{ .kind = .audio, .mime = "audio/ogg" };
    if (has(b, 0, "fLaC")) return .{ .kind = .audio, .mime = "audio/flac" };
    if (has(b, 0, "ID3") or (b.len >= 2 and b[0] == 0xff and b[1] & 0xe0 == 0xe0)) {
        if (b.len >= 2 and (b[1] == 0xf1 or b[1] == 0xf9)) return .{ .kind = .audio, .mime = "audio/aac" }; // ADTS, not an MP3 frame
        return .{ .kind = .audio, .mime = "audio/mpeg" };
    }
    return null;
}

/// "video, 3 KB"
pub fn facts(k: Kind, bytes: usize, buf: *[64]u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s}, {d} KB", .{ @tagName(k), (bytes + 1023) >> 10 }) catch unreachable;
}

/// At most so many frames of a video go as pictures.
pub const max_frames = 8;

pub const missing = "ffmpeg is not installed; install it (apt install ffmpeg on Debian/Ubuntu, brew install ffmpeg on macOS, winget install Gyan.FFmpeg on Windows)";
pub const failed = "its frames could not be read";

/// Evenly spaced through `duration` seconds: the middle of each part. Fills `out`, returns how many.
pub fn times(out: []f64, duration: f64) usize {
    if (out.len == 0) return 0;
    if (!(duration > 0)) {
        out[0] = 0;
        return 1;
    }
    for (out, 0..) |*t, i| t.* = duration * (@as(f64, @floatFromInt(i)) + 0.5) / @as(f64, @floatFromInt(out.len));
    return out.len;
}

/// How long a probe said: ffprobe's plain number, or ffmpeg's "Duration: 00:01:23.45".
pub fn durationOf(text: []const u8) ?f64 {
    const line = std.mem.trim(u8, text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len], " \t\r");
    if (line.len > 0) if (std.fmt.parseFloat(f64, line)) |n| return if (n > 0) n else null else |_| {};
    const at = std.mem.indexOf(u8, text, "Duration: ") orelse return null;
    var s = text[at + "Duration: ".len ..];
    s = s[0 .. std.mem.indexOfAny(u8, s, " ,\n") orelse s.len];
    var it = std.mem.splitScalar(u8, s, ':');
    const h = std.fmt.parseFloat(f64, it.next() orelse return null) catch return null;
    const m = std.fmt.parseFloat(f64, it.next() orelse return null) catch return null;
    const sec = std.fmt.parseFloat(f64, it.next() orelse return null) catch return null;
    const n = h * 3600 + m * 60 + sec;
    return if (n > 0) n else null;
}

pub const Run = struct { stdout: []const u8 = "", stderr: []const u8 = "", ok: bool = false };

/// Starts one program as an argv list; the real one is `realRun`.
pub const Runner = struct {
    ctx: ?*anyopaque = null,
    f: *const fn (ctx: ?*anyopaque, a: Allocator, io: std.Io, argv: []const []const u8) anyerror!Run,
};

pub fn real() Runner {
    return .{ .f = realRun };
}

fn realRun(_: ?*anyopaque, a: Allocator, io: std.Io, argv: []const []const u8) anyerror!Run {
    const r = try std.process.run(a, io, .{
        .argv = try @import("../../../agent_tools/permissions/apart.zig").argv(a, argv),
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(1 << 20),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(120), .clock = .awake } },
    });
    return .{ .stdout = r.stdout, .stderr = r.stderr, .ok = r.term.success() };
}

pub const Extracted = union(enum) { ok: []const Picture, no: []const u8 };

/// The video at `path` as at most `max_frames` pictures, evenly spaced. `no`: `missing`
/// (ffmpeg or ffprobe both absent), else `failed`.
pub fn frames(a: Allocator, io: std.Io, run: Runner, path: []const u8) !Extracted {
    const abs = std.Io.Dir.cwd().realPathFileAlloc(io, path, a) catch path;
    const ffmpeg = @import("../../../agent_tools/shell/on_path.zig").sure(a, "ffmpeg");
    var dur: ?f64 = null;
    var absent = false;
    const probe = @import("../../../agent_tools/shell/on_path.zig").sure(a, "ffprobe");
    if (run.f(run.ctx, a, io, &.{ probe, "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", abs })) |r| {
        if (r.ok) dur = durationOf(r.stdout);
    } else |e| {
        switch (e) {
            error.FileNotFound => absent = true,
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .no = failed },
        }
    }
    if (dur == null) { // ffprobe may be the one thing missing: ffmpeg says it itself
        if (run.f(run.ctx, a, io, &.{ ffmpeg, "-hide_banner", "-nostdin", "-i", abs })) |r| {
            dur = durationOf(r.stderr) orelse durationOf(r.stdout);
        } else |e| {
            switch (e) {
                error.FileNotFound => absent = true,
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .no = failed },
            }
        }
    }
    const seconds = dur orelse return .{ .no = if (absent) missing else failed };
    const dir = try tempDir(a, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    const own = try a.dupe(u8, path);
    var at: [max_frames]f64 = undefined;
    const n = times(&at, seconds);
    var pics: std.ArrayList(Picture) = .empty;
    for (at[0..n], 0..) |t, i| {
        const out = try std.fmt.allocPrint(a, "{s}/frame-{d:0>2}.jpg", .{ dir, i + 1 });
        const when = try std.fmt.allocPrint(a, "{d:.3}", .{t});
        const r = run.f(run.ctx, a, io, &.{ ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin", "-ss", when, "-i", abs, "-frames:v", "1", "-vf", "scale=min(1280\\,iw):-2", "-q:v", "3", "-y", out }) catch |e| switch (e) {
            error.FileNotFound => return .{ .no = missing },
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (!r.ok) continue;
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, out, a, .limited(picture.max_file + 1)) catch continue;
        switch (picture.open(own, bytes)) {
            .ok => |p| try pics.append(a, p),
            .no => continue,
        }
    }
    if (pics.items.len == 0) return .{ .no = failed };
    return .{ .ok = pics.items };
}

/// A folder of our own in the system's scratch folder, taken away by the caller.
fn tempDir(a: Allocator, io: std.Io) ![]const u8 {
    var rnd: [8]u8 = undefined;
    io.random(&rnd);
    const base = std.mem.span(libc.getenv(if (win) "TEMP" else "TMPDIR") orelse "/tmp");
    const p = try std.fmt.allocPrint(a, "{s}/zinc-frames-{x}", .{ std.mem.trimEnd(u8, base, "/\\"), rnd });
    try std.Io.Dir.cwd().createDir(io, p, if (win) .default_dir else .fromMode(0o700));
    return p;
}

test "media: a video and a sound are known by their first bytes, and only those" {
    const t = std.testing;
    const mp4 = "\x00\x00\x00\x18ftypisom\x00\x00\x00\x00";
    const mov = "\x00\x00\x00\x14ftypqt  \x00\x00\x00\x00";
    const m4a = "\x00\x00\x00\x18ftypM4A \x00\x00\x00\x00";
    const webm = "\x1a\x45\xdf\xa3\x42\x82\x88webm";
    const avi = "RIFF\x00\x00\x00\x00AVI ";
    const wav = "RIFF\x24\x08\x00\x00WAVEfmt ";
    const mp3id3 = "ID3\x03\x00\x00\x00\x00\x00\x00";
    const mp3frame = "\xff\xfb\x90\x00";
    const aac = "\xff\xf1\x50\x80";
    for ([_]struct { []const u8, []const u8, Kind, []const u8 }{
        .{ "a.mp4", mp4, .video, "video/mp4" },              .{ "a.mov", mov, .video, "video/quicktime" },
        .{ "a.m4a", mp4, .audio, "audio/mp4" },              .{ "a.m4a", m4a, .audio, "audio/mp4" },
        .{ "a.webm", webm, .video, "video/webm" },           .{ "a.mkv", webm, .video, "video/x-matroska" },
        .{ "a.avi", avi, .video, "video/x-msvideo" },        .{ "a.wav", wav, .audio, "audio/wav" },
        .{ "a.mp3", mp3id3, .audio, "audio/mpeg" },          .{ "a.mp3", mp3frame, .audio, "audio/mpeg" },
        .{ "a.aac", aac, .audio, "audio/aac" },              .{ "a.ogg", "OggS\x00\x02", .audio, "audio/ogg" },
        .{ "a.flac", "fLaC\x00\x00", .audio, "audio/flac" },
    }) |x| {
        const got = open(x[0], x[1]).ok;
        try t.expectEqual(x[2], got.kind);
        try t.expectEqualStrings(x[3], got.mime);
        try t.expect(named(x[0]));
    }
    try t.expectEqualStrings("is empty", open("a.mp4", "").no);
    try t.expectEqualStrings("is not a video file", open("a.mp4", "GIF89a").no);
    try t.expectEqualStrings("is not an audio file", open("a.mp3", mp4).no);
    try t.expectEqualStrings("is not a video file", open("a.mp4", mp3id3).no);
    try t.expect(!named("a.png") and !named("a.mp4x") and named("A.MP4"));
    var b: [64]u8 = undefined;
    try t.expectEqualStrings("audio, 3 KB", facts(.audio, 2500, &b));
}

test "media: evenly spaced times, and a duration a probe can say" {
    const t = std.testing;
    var buf: [8]f64 = undefined;
    try t.expectEqual(@as(usize, 8), times(&buf, 80));
    for (buf, 0..) |x, i| try t.expectApproxEqAbs(@as(f64, @floatFromInt(i)) * 10 + 5, x, 1e-9);
    try t.expectEqual(@as(usize, 1), times(&buf, 0));
    try t.expectEqual(@as(f64, 0), buf[0]);
    try t.expectApproxEqAbs(@as(f64, 12.5), durationOf("12.500000\n").?, 1e-9);
    try t.expectApproxEqAbs(@as(f64, 3723.45), durationOf("  Duration: 01:02:03.45, start: 0.000000\n").?, 1e-9);
    try t.expect(durationOf("nothing here") == null and durationOf("0.000000\n") == null);
}

test "media: frames are asked of ffmpeg as an argv list, with no shell in it" {
    const t = std.testing;
    const io = t.io;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "clip.mp4", .data = "\x00\x00\x00\x18ftypisom" });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    const src = try std.fmt.allocPrint(a, "{s}/clip.mp4", .{dir});
    const jpg = @embedFile("../../../engine/vision/testdata/grad16.jpg");
    const Fake = struct {
        io: std.Io,
        jpg: []const u8,
        calls: std.ArrayList([]const []const u8) = .empty,
        fn run(ctx: ?*anyopaque, aa: Allocator, _: std.Io, argv: []const []const u8) anyerror!Run {
            const x: *@This() = @ptrCast(@alignCast(ctx.?));
            var copy = aa.alloc([]const u8, argv.len) catch return error.OutOfMemory;
            for (argv, 0..) |s, i| copy[i] = aa.dupe(u8, s) catch return error.OutOfMemory;
            x.calls.append(aa, copy) catch return error.OutOfMemory;
            for (argv) |w| if (std.mem.eql(u8, w, "format=duration")) return .{ .stdout = "80.000000\n", .ok = true };
            // a frame: the last argv is where it goes
            std.Io.Dir.cwd().writeFile(x.io, .{ .sub_path = argv[argv.len - 1], .data = x.jpg }) catch return error.Failed;
            return .{ .ok = true };
        }
    };
    var fake: Fake = .{ .io = io, .jpg = jpg };
    const got = try frames(a, io, .{ .ctx = &fake, .f = Fake.run }, src);
    try t.expectEqual(@as(usize, max_frames), got.ok.len);
    try t.expectEqual(@as(usize, 16), got.ok[0].w);
    // one probe, then one ffmpeg per frame; every piece of the file name is its own argv word
    try t.expectEqual(@as(usize, 1 + max_frames), fake.calls.items.len);
    for (fake.calls.items) |argv| {
        for (argv) |w| try t.expect(std.mem.indexOfScalar(u8, w, ';') == null and std.mem.indexOfScalar(u8, w, '|') == null);
    }
    const first = fake.calls.items[1];
    try t.expectEqualStrings("-ss", first[5]);
    try t.expectEqualStrings("5.000", first[6]); // the middle of the first eighth of 80 s
    const joined = try std.mem.join(a, "\x1f", first);
    try t.expect(std.mem.indexOf(u8, joined, "clip.mp4") != null);
    // no ffmpeg at all: said plainly, with what to install
    const none = struct {
        fn run(_: ?*anyopaque, _: Allocator, _: std.Io, _: []const []const u8) anyerror!Run {
            return error.FileNotFound;
        }
    };
    const no = try frames(a, io, .{ .f = none.run }, src);
    try t.expectEqualStrings(missing, no.no);
    try t.expect(std.mem.indexOf(u8, no.no, "apt install ffmpeg") != null);
}
