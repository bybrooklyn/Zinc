//! Speech to text for the web UI's microphone button (docs/29): the browser records, this
//! server turns the recording into text with the owner's NVIDIA Parakeet model on the CPU
//! through sherpa-onnx's offline program (`sherpa-onnx-offline`), converting to 16 kHz WAV
//! with the owner's ffmpeg first when the recording is not already that. Programs run by
//! argv only, in a fresh 0700 folder under $TMPDIR that is removed again; nothing is
//! downloaded. The folder holding the model files is named by $ZINC_ASR_MODEL (serve.env
//! will do). Routes: /zinc/transcribe on zn serve and
//! /remote/transcribe on the /remote and host-child servers, which gate and sign in
//! before this is called; both share this file. GET answers whether it can transcribe at
//! all, POST (the raw recording as the body) answers {"text": ...}.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const libc = @import("../operating_systems/pc.zig").c;
const on_path = @import("../agent_tools/shell/on_path.zig");

/// The recording at most: about four minutes of 16 kHz WAV, less of a compressed one.
pub const max_audio = 8 << 20;
/// The recording's length ffmpeg will convert: past this the words are cut, not the request.
pub const max_seconds = 300;
/// The transcript back: past this it is cut at a whole character.
pub const max_text = 16 << 10;

pub const model_env = "ZINC_ASR_MODEL";

/// The files in the model folder the offline program is given, in argv order.
pub const model_files = [_][]const u8{ "encoder.int8.onnx", "decoder.int8.onnx", "joiner.int8.onnx", "tokens.txt" };

pub const Missing = enum { sherpa_onnx_offline, asr_model, ffmpeg };

pub fn missingName(m: Missing) []const u8 {
    return switch (m) {
        .sherpa_onnx_offline => "sherpa-onnx-offline",
        .asr_model => "asr-model",
        .ffmpeg => "ffmpeg",
    };
}

/// What to run (`resolve` finds them), and the model folder. Null: not found, or (model) not named.
pub const Setup = struct {
    sherpa: ?[]const u8 = null,
    ffmpeg: ?[]const u8 = null,
    model: ?[]const u8 = null,
};

/// The env var's naming of the model folder: trimmed, empty is unnamed.
pub fn modelFromEnv(v: ?[]const u8) ?[]const u8 {
    const t = std.mem.trim(u8, v orelse return null, " \t");
    return if (t.len == 0) null else t;
}

/// The programs and model this process would use now. PATH folders in a project are
/// passed over (on_path.zig), as everywhere Zinc finds a program it starts.
pub fn resolve(a: Allocator) Setup {
    const win = builtin.os.tag == .windows;
    return .{
        .sherpa = on_path.which(a, "sherpa-onnx-offline") orelse if (win) "sherpa-onnx-offline" else null,
        .ffmpeg = on_path.which(a, "ffmpeg") orelse if (win) "ffmpeg" else null,
        .model = modelFromEnv(if (libc.getenv(model_env)) |v| std.mem.span(v) else null),
    };
}

/// The first thing speech to text needs and does not have, or null when it can run.
/// The model folder must be there, holding every file the program is given; ffmpeg is
/// needed for the formats browsers record.
pub fn missing(io: std.Io, s: Setup) ?Missing {
    if (s.sherpa == null) return .sherpa_onnx_offline;
    const model = s.model orelse return .asr_model;
    var dir = std.Io.Dir.cwd().openDir(io, model, .{}) catch return .asr_model;
    defer dir.close(io);
    for (model_files) |name| {
        const st = dir.statFile(io, name, .{}) catch return .asr_model;
        if (st.kind != .file) return .asr_model;
    }
    if (s.ffmpeg == null) return .ffmpeg;
    return null;
}

/// In plain words, what to install or set for `m` (the model: named, or named and missing).
pub fn missingMessage(io: std.Io, s: Setup, m: Missing) []const u8 {
    return switch (m) {
        .sherpa_onnx_offline => "Speech to text is not set up on this computer: install sherpa-onnx so sherpa-onnx-offline is on the PATH, then restart Zinc.",
        .asr_model => if (s.model == null)
            "Speech to text is not set up on this computer: set " ++ model_env ++ " to the folder holding a Parakeet model (encoder.int8.onnx, decoder.int8.onnx, joiner.int8.onnx, tokens.txt) on this computer, then restart Zinc. Zinc never downloads it."
        else blk: {
            _ = io;
            break :blk "Speech to text is not set up on this computer: the model folder " ++ model_env ++ " names is not there, or does not hold its Parakeet files (encoder.int8.onnx, decoder.int8.onnx, joiner.int8.onnx, tokens.txt). Point it at such a folder on this computer, then restart Zinc.";
        },
        .ffmpeg => "Speech to text is not set up on this computer: install ffmpeg (it turns the recording into 16 kHz WAV), then restart Zinc.",
    };
}

/// The file name a recording of this Content-Type gets in the temp folder: ffmpeg reads
/// the contents either way, but the offline program's input and the WAV check want a true name.
/// Anything unrecognized is .bin, which ffmpeg still opens by sniffing.
pub fn extForContentType(ct: ?[]const u8) []const u8 {
    const t = ct orelse return ".bin";
    const base = t[0 .. std.mem.indexOfScalar(u8, t, ';') orelse t.len];
    if (std.ascii.findIgnoreCase(base, "webm") != null) return ".webm";
    if (std.ascii.findIgnoreCase(base, "mp4") != null or std.ascii.findIgnoreCase(base, "m4a") != null or std.ascii.findIgnoreCase(base, "x-m4a") != null) return ".m4a";
    if (std.ascii.findIgnoreCase(base, "ogg") != null) return ".ogg";
    if (std.ascii.findIgnoreCase(base, "wav") != null) return ".wav";
    if (std.ascii.findIgnoreCase(base, "mpeg") != null or std.ascii.findIgnoreCase(base, "mp3") != null) return ".mp3";
    if (std.ascii.findIgnoreCase(base, "flac") != null) return ".flac";
    return ".bin";
}

/// Whether `bytes` already is a 16 kHz mono PCM WAV, as the offline program wants it: no conversion.
pub fn isWav16(bytes: []const u8) bool {
    if (bytes.len < 44) return false;
    if (!std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WAVE")) return false;
    var off: usize = 12;
    while (off + 8 <= bytes.len) {
        const size: usize = std.mem.readInt(u32, bytes[off + 4 ..][0..4], .little);
        if (std.mem.eql(u8, bytes[off..][0..4], "fmt ") and size >= 16 and off + 8 + 16 <= bytes.len) {
            const fmt = bytes[off + 8 ..][0..16];
            const format = std.mem.readInt(u16, fmt[0..2], .little);
            const channels = std.mem.readInt(u16, fmt[2..4], .little);
            const rate = std.mem.readInt(u32, fmt[4..8], .little);
            return format == 1 and channels == 1 and rate == 16000;
        }
        off += 8 + size + (size & 1);
    }
    return false;
}

/// One line of transcript text: joined, trimmed, inner runs of blanks one space,
/// and a "[00:00.000 --> 00:02.000]" head dropped when the text kept one.
pub fn cleanTranscript(a: Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        var l = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, l, "[")) if (std.mem.indexOf(u8, l, "-->")) |arrow| {
            if (std.mem.indexOfScalar(u8, l[arrow..], ']')) |close| l = std.mem.trimStart(u8, l[arrow + close + 1 ..], " \t");
        };
        if (l.len == 0) continue;
        if (out.items.len > 0) try out.append(a, ' ');
        var blank = true;
        for (l) |c| {
            if (c == ' ' or c == '\t') {
                if (!blank) {
                    try out.append(a, ' ');
                    blank = true;
                }
            } else {
                try out.append(a, c);
                blank = false;
            }
        }
        if (out.items.len > 0 and out.items[out.items.len - 1] == ' ') out.items.len -= 1;
    }
    if (out.items.len > max_text) {
        out.items.len = max_text;
        while (out.items.len > 0 and !std.unicode.utf8ValidateSlice(out.items)) out.items.len -= 1;
    }
    return out.toOwnedSlice(a);
}

/// What one program printed, and whether it exited 0. The slices are the caller's to free.
pub const RunResult = struct {
    ok: bool,
    stdout: []u8,
    stderr: []u8,
};

/// Run one program by argv and say what it printed. The default is std.process.run with a
/// timeout; tests pass a fake that prints what the real programs would.
pub const RunFn = *const fn (ctx: *anyopaque, a: Allocator, io: std.Io, argv: []const []const u8, timeout_s: i64) anyerror!RunResult;

fn runDefault(_: *anyopaque, a: Allocator, io: std.Io, argv: []const []const u8, timeout_s: i64) anyerror!RunResult {
    const r = try std.process.run(a, io, .{
        .argv = argv,
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(1 << 16),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(timeout_s), .clock = .awake } },
    });
    return .{ .ok = r.term.success(), .stdout = r.stdout, .stderr = r.stderr };
}

/// The index just past the "}" matching the "{" at `start`, honouring strings, or null.
fn objectEnd(raw: []const u8, start: usize) ?usize {
    var depth: usize = 0;
    var in_string = false;
    var escaped = false;
    var i = start;
    while (i < raw.len) : (i += 1) {
        const c = raw[i];
        if (in_string) {
            if (escaped) escaped = false else if (c == '\\') escaped = true else if (c == '"') in_string = false;
            continue;
        }
        switch (c) {
            '"' => in_string = true,
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if (depth == 0) return i + 1;
            },
            else => {},
        }
    }
    return null;
}

/// The "text" of the JSON object the offline program prints, found among any log lines
/// around it, or null when `raw` holds no such object. The slice is the caller's.
pub fn textFromJson(a: Allocator, raw: []const u8) !?[]u8 {
    var at: usize = 0;
    while (std.mem.indexOfScalarPos(u8, raw, at, '{')) |start| {
        const end = objectEnd(raw, start) orelse return null;
        var parsed = std.json.parseFromSlice(std.json.Value, a, raw[start..end], .{}) catch |e| {
            if (e == error.OutOfMemory) return e;
            at = start + 1;
            continue;
        };
        var found: ?[]u8 = null;
        if (parsed.value == .object) if (parsed.value.object.get("text")) |t| if (t == .string) {
            found = a.dupe(u8, t.string) catch {
                parsed.deinit();
                return error.OutOfMemory;
            };
        };
        parsed.deinit();
        if (found) |f| return f;
        at = end;
    }
    return null;
}

pub const FailStage = enum { ffmpeg, sherpa };

pub const Outcome = union(enum) { text: []const u8, missing: Missing, failed: FailStage };

fn tempDir(a: Allocator, io: std.Io) ![]u8 {
    var rnd: [8]u8 = undefined;
    const tmp = std.mem.span(libc.getenv("TMPDIR") orelse "/tmp");
    for (0..4) |_| {
        io.random(&rnd);
        const p = try std.fmt.allocPrint(a, "{s}/zinc-asr-{x}", .{ tmp, rnd });
        std.Io.Dir.cwd().createDir(io, p, if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700)) catch |e| {
            if (e == error.PathAlreadyExists) continue;
            return e;
        };
        return p;
    }
    return error.PathAlreadyExists;
}

const StageOut = union(enum) { printed: RunResult, missing: Missing, failed: FailStage };

/// Run one stage; a program that is not there (found on Windows by name) is `m`, any
/// other failure (bad recording, timeout, a nonzero exit) is the stage's failure, and
/// what a program that failed printed is freed here.
fn stage(a: Allocator, io: std.Io, run: RunFn, ctx: *anyopaque, argv: []const []const u8, timeout_s: i64, m: Missing, stage_failed: FailStage) !StageOut {
    const r = run(ctx, a, io, argv, timeout_s) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.FileNotFound => return .{ .missing = m },
        else => return .{ .failed = stage_failed },
    };
    if (!r.ok) {
        a.free(r.stdout);
        a.free(r.stderr);
        return .{ .failed = stage_failed };
    }
    return .{ .printed = r };
}

/// One `--flag=DIR/name` argument for the offline program, a trailing slash on the
/// folder trimmed so the argument has one slash.
fn modelArg(a: Allocator, dir: []const u8, flag: []const u8, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{s}={s}/{s}", .{ flag, std.mem.trimEnd(u8, dir, "/\\"), name });
}

/// The recording as text, or what is missing or failed. The temp folder and everything
/// in it goes away on every path out.
pub fn transcribe(a: Allocator, io: std.Io, s: Setup, content_type: ?[]const u8, audio: []const u8, run: RunFn, ctx: *anyopaque) !Outcome {
    if (missing(io, s)) |m| return .{ .missing = m };
    const dir = try tempDir(a, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    const in_path = try std.fmt.allocPrint(a, "{s}/in{s}", .{ dir, extForContentType(content_type) });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = in_path, .data = audio, .flags = .{ .exclusive = true } });
    const wav_path = try std.fmt.allocPrint(a, "{s}/rec.wav", .{dir});
    const wav: []const u8 = if (isWav16(audio)) in_path else blk: {
        const ffmpeg = s.ffmpeg.?;
        const r = try stage(a, io, run, ctx, &.{ ffmpeg, "-v", "error", "-y", "-i", in_path, "-t", std.fmt.comptimePrint("{d}", .{max_seconds}), "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le", wav_path }, 120, .ffmpeg, .ffmpeg);
        switch (r) {
            .printed => |p| {
                a.free(p.stdout);
                a.free(p.stderr);
                break :blk wav_path;
            },
            .missing => |m| return .{ .missing = m },
            .failed => |f| return .{ .failed = f },
        }
    };
    const encoder = try modelArg(a, s.model.?, "--encoder", model_files[0]);
    const decoder = try modelArg(a, s.model.?, "--decoder", model_files[1]);
    const joiner = try modelArg(a, s.model.?, "--joiner", model_files[2]);
    const tokens = try modelArg(a, s.model.?, "--tokens", model_files[3]);
    const r = try stage(a, io, run, ctx, &.{ s.sherpa.?, encoder, decoder, joiner, tokens, "--model-type=nemo_transducer", wav }, 600, .sherpa_onnx_offline, .sherpa);
    switch (r) {
        .printed => |p| {
            defer a.free(p.stdout);
            defer a.free(p.stderr);
            const found = (try textFromJson(a, p.stdout)) orelse (try textFromJson(a, p.stderr)) orelse return .{ .failed = .sherpa };
            defer a.free(found);
            return .{ .text = try cleanTranscript(a, found) };
        },
        .missing => |m| return .{ .missing = m },
        .failed => |f| return .{ .failed = f },
    }
}

pub const Reply = struct { status: []const u8, body: []u8 };

fn json(a: Allocator, status: []const u8, v: anytype) !Reply {
    return .{ .status = status, .body = try std.json.Stringify.valueAlloc(a, v, .{}) };
}

fn errReply(a: Allocator, status: []const u8, typ: []const u8, msg: []const u8, m: ?Missing) !Reply {
    return json(a, status, .{
        .@"error" = .{ .type = typ, .message = msg },
        .missing = if (m) |x| missingName(x) else null,
    });
}

/// The transcribe routes, GET (can it) and POST (the recording). `a` is an arena.
pub fn handle(a: Allocator, io: std.Io, method: []const u8, content_type: ?[]const u8, body: []const u8) !?Reply {
    return handleWith(a, io, method, content_type, body, resolve(a), runDefault, undefined);
}

fn handleWith(a: Allocator, io: std.Io, method: []const u8, content_type: ?[]const u8, body: []const u8, s: Setup, run: RunFn, ctx: *anyopaque) !?Reply {
    if (std.mem.eql(u8, method, "GET")) {
        if (missing(io, s)) |m| return try json(a, "200 OK", .{ .available = false, .missing = missingName(m), .message = missingMessage(io, s, m) });
        return try json(a, "200 OK", .{ .available = true, .missing = null, .message = "" });
    }
    if (!std.mem.eql(u8, method, "POST")) return try errReply(a, "405 Method Not Allowed", "method_not_allowed", "Speech to text takes a GET (can it run?) or a POST (a recording).", null);
    if (body.len == 0) return try errReply(a, "400 Bad Request", "invalid_request_error", "The recording was empty.", null);
    if (body.len > max_audio) return try errReply(a, "413 Content Too Large", "too_large", "That recording is too large (at most 8 MiB). Record a shorter piece.", null);
    const out = try transcribe(a, io, s, content_type, body, run, ctx);
    return switch (out) {
        .text => |t| try json(a, "200 OK", .{ .text = t }),
        .missing => |m| try errReply(a, "503 Service Unavailable", "unavailable", missingMessage(io, s, m), m),
        .failed => |f| try errReply(a, "422 Unprocessable Content", "bad_audio", switch (f) {
            .ffmpeg => "ffmpeg could not turn that recording into 16 kHz WAV.",
            .sherpa => "sherpa-onnx-offline could not transcribe that recording. Is the model folder " ++ model_env ++ " names a Parakeet model folder?",
        }, null),
    };
}

test "asr: the model env var, trimmed" {
    try std.testing.expect(modelFromEnv(null) == null);
    try std.testing.expect(modelFromEnv("") == null);
    try std.testing.expect(modelFromEnv("  ") == null);
    try std.testing.expectEqualStrings("/m/parakeet", modelFromEnv(" /m/parakeet ").?);
    try std.testing.expectEqualStrings("ZINC_ASR_MODEL", model_env);
}

test "asr: a recording's type names its file" {
    const cases = [_]struct { ?[]const u8, []const u8 }{
        .{ "audio/webm;codecs=opus", ".webm" },
        .{ "audio/mp4", ".m4a" },
        .{ "audio/x-m4a", ".m4a" },
        .{ "audio/ogg;codecs=opus", ".ogg" },
        .{ "audio/wav", ".wav" },
        .{ "audio/mpeg", ".mp3" },
        .{ "audio/flac", ".flac" },
        .{ "application/octet-stream", ".bin" },
        .{ null, ".bin" },
    };
    for (cases) |c| try std.testing.expectEqualStrings(c[1], extForContentType(c[0]));
}

fn wavBytes(a: Allocator, format: u16, channels: u16, rate: u32) ![]u8 {
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(a);
    try b.appendSlice(a, "RIFF");
    try b.appendSlice(a, &.{ 36, 0, 0, 0 });
    try b.appendSlice(a, "WAVEfmt ");
    try b.appendSlice(a, &.{ 16, 0, 0, 0 });
    var two: [2]u8 = undefined;
    std.mem.writeInt(u16, &two, format, .little);
    try b.appendSlice(a, &two);
    std.mem.writeInt(u16, &two, channels, .little);
    try b.appendSlice(a, &two);
    var four: [4]u8 = undefined;
    std.mem.writeInt(u32, &four, rate, .little);
    try b.appendSlice(a, &four);
    try b.appendSlice(a, &[24]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    return b.toOwnedSlice(a);
}

test "asr: only a 16 kHz mono PCM WAV needs no conversion" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try std.testing.expect(isWav16(try wavBytes(a, 1, 1, 16000)));
    try std.testing.expect(!isWav16(try wavBytes(a, 1, 1, 44100)));
    try std.testing.expect(!isWav16(try wavBytes(a, 1, 2, 16000)));
    try std.testing.expect(!isWav16(try wavBytes(a, 3, 1, 16000)));
    try std.testing.expect(!isWav16("not audio at all, not audio at all, not audio"));
    try std.testing.expect(!isWav16(""));
}

test "asr: the transcript is one line of words" {
    const a = std.testing.allocator;
    const got = try cleanTranscript(a, "[00:00.000 --> 00:02.000]  hello   world\n\nsecond\tline \nplain\n");
    defer a.free(got);
    try std.testing.expectEqualStrings("hello world second line plain", got);
    const none = try cleanTranscript(a, " \n\n");
    defer a.free(none);
    try std.testing.expectEqualStrings("", none);
    const brackets = try cleanTranscript(a, "[not a timestamp] kept\n");
    defer a.free(brackets);
    try std.testing.expectEqualStrings("[not a timestamp] kept", brackets);
}

test "asr: the text field is found among log lines" {
    const a = std.testing.allocator;
    const plain = (try textFromJson(a, "{\"text\":\"hello there\",\"lang\":\"en\"}")).?;
    defer a.free(plain);
    try std.testing.expectEqualStrings("hello there", plain);
    const pretty = (try textFromJson(a, "starting up\n{\n  \"text\": \"hello\\nthere\"\n}\ndone\n")).?;
    defer a.free(pretty);
    try std.testing.expectEqualStrings("hello\nthere", pretty);
    const braces = (try textFromJson(a, "log {not json} then {\"text\":\"a } { b\"}")).?;
    defer a.free(braces);
    try std.testing.expectEqualStrings("a } { b", braces);
    const second = (try textFromJson(a, "{\"other\":1} {\"text\":\"second\"}")).?;
    defer a.free(second);
    try std.testing.expectEqualStrings("second", second);
    try std.testing.expect((try textFromJson(a, "{\"text\":3}")) == null);
    try std.testing.expect((try textFromJson(a, "no json at all")) == null);
    try std.testing.expect((try textFromJson(a, "{\"text\":\"cut off\"")) == null);
}

/// A model folder in a test's temp folder: the files the program is given, empty.
fn fakeModelDir(a: Allocator, io: std.Io, t: anytype) ![]u8 {
    for (model_files) |name| try t.dir.writeFile(io, .{ .sub_path = name, .data = "x" });
    return t.dir.realPathFileAlloc(io, ".", a);
}

const Fake = struct {
    calls: usize = 0,
    ffmpeg_ok: bool = true,
    sherpa_ok: bool = true,
    sherpa_stdout: []const u8 = "{\"text\":\"hello from a fake sherpa\"}",
    sherpa_stderr: []const u8 = "",
    ffmpeg_argv: ?[]const []const u8 = null,
    sherpa_argv: ?[]const []const u8 = null,
    in_dir: ?[]const u8 = null,

    fn kept(argv: []const []const u8) ![]const []const u8 {
        const a = std.heap.page_allocator; // a test's copy, never given back
        const out = try a.alloc([]const u8, argv.len);
        for (out, argv) |*o, x| o.* = try a.dupe(u8, x);
        return out;
    }

    fn run(ctx: *anyopaque, a: Allocator, io: std.Io, argv: []const []const u8, _: i64) anyerror!RunResult {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        f.calls += 1;
        if (std.mem.indexOf(u8, argv[0], "ffmpeg") != null) {
            f.ffmpeg_argv = try kept(argv); // (`argv` is gone with the call)
            f.in_dir = std.fs.path.dirname(f.ffmpeg_argv.?[5]);
            if (f.ffmpeg_ok) try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = argv[argv.len - 1], .data = "converted" });
            return .{ .ok = f.ffmpeg_ok, .stdout = try a.dupe(u8, ""), .stderr = try a.dupe(u8, "") };
        }
        f.sherpa_argv = try kept(argv);
        return .{ .ok = f.sherpa_ok, .stdout = try a.dupe(u8, f.sherpa_stdout), .stderr = try a.dupe(u8, f.sherpa_stderr) };
    }
};

test "asr: missing names the first thing needed, in plain words" {
    const io = std.testing.io;
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const model = try fakeModelDir(a, io, t);
    try std.testing.expectEqual(Missing.sherpa_onnx_offline, missing(io, .{}).?);
    try std.testing.expectEqual(Missing.asr_model, missing(io, .{ .sherpa = "s" }).?);
    try std.testing.expect(std.mem.indexOf(u8, missingMessage(io, .{ .sherpa = "s" }, .asr_model), "ZINC_ASR_MODEL") != null);
    try std.testing.expectEqual(Missing.asr_model, missing(io, .{ .sherpa = "s", .model = "/nonexistent-zinc-asr" }).?);
    const a_file = try std.fmt.allocPrint(a, "{s}/encoder.int8.onnx", .{model});
    try std.testing.expectEqual(Missing.asr_model, missing(io, .{ .sherpa = "s", .model = a_file }).?);
    var empty = std.testing.tmpDir(.{});
    defer empty.cleanup();
    const empty_model = try empty.dir.realPathFileAlloc(io, ".", a);
    try std.testing.expectEqual(Missing.asr_model, missing(io, .{ .sherpa = "s", .model = empty_model }).?);
    try std.testing.expectEqual(Missing.ffmpeg, missing(io, .{ .sherpa = "s", .model = model }).?);
    try std.testing.expect(missing(io, .{ .sherpa = "s", .model = model, .ffmpeg = "f" }) == null);
    try std.testing.expect(std.mem.indexOf(u8, missingMessage(io, .{}, .sherpa_onnx_offline), "sherpa-onnx-offline") != null);
}

test "asr: a recording runs ffmpeg then sherpa-onnx-offline, by argv, and the temp folder goes" {
    const io = std.testing.io;
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const model = try fakeModelDir(a, io, t);
    var fake: Fake = .{};
    // a trailing slash on the folder gives the arguments one slash
    const model_slash = try std.fmt.allocPrint(a, "{s}/", .{model});
    const s: Setup = .{ .sherpa = "/fake/sherpa-onnx-offline", .ffmpeg = "/fake/ffmpeg", .model = model_slash };
    const out = try transcribe(a, io, s, "audio/webm;codecs=opus", "fake recording", Fake.run, @ptrCast(&fake));
    try std.testing.expectEqualStrings("hello from a fake sherpa", out.text);
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    const fa = fake.ffmpeg_argv.?;
    try std.testing.expectEqualStrings("-ar", fa[8]);
    try std.testing.expectEqualStrings("16000", fa[9]);
    try std.testing.expectEqualStrings("pcm_s16le", fa[fa.len - 2]);
    const sa = fake.sherpa_argv.?;
    try std.testing.expectEqualStrings("/fake/sherpa-onnx-offline", sa[0]);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "--encoder={s}/encoder.int8.onnx", .{model}), sa[1]);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "--decoder={s}/decoder.int8.onnx", .{model}), sa[2]);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "--joiner={s}/joiner.int8.onnx", .{model}), sa[3]);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "--tokens={s}/tokens.txt", .{model}), sa[4]);
    try std.testing.expectEqualStrings("--model-type=nemo_transducer", sa[5]);
    try std.testing.expectEqual(@as(usize, 7), sa.len);
    try std.testing.expect(std.mem.endsWith(u8, sa[6], "rec.wav"));
    // removed at once: the folder ffmpeg was handed is gone
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, fake.in_dir.?, .{}));
}

test "asr: a 16 kHz WAV goes straight to sherpa-onnx-offline" {
    const io = std.testing.io;
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const model = try fakeModelDir(a, io, t);
    var fake: Fake = .{};
    const s: Setup = .{ .sherpa = "/fake/sherpa-onnx-offline", .ffmpeg = "/fake/ffmpeg", .model = model };
    const wav = try wavBytes(a, 1, 1, 16000);
    const out = try transcribe(a, io, s, "audio/wav", wav, Fake.run, @ptrCast(&fake));
    try std.testing.expectEqualStrings("hello from a fake sherpa", out.text);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expect(std.mem.endsWith(u8, fake.sherpa_argv.?[6], "in.wav"));
}

test "asr: a failed stage is that stage" {
    const io = std.testing.io;
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const model = try fakeModelDir(a, io, t);
    const s: Setup = .{ .sherpa = "/fake/sherpa-onnx-offline", .ffmpeg = "/fake/ffmpeg", .model = model };
    var no_ff: Fake = .{ .ffmpeg_ok = false };
    try std.testing.expectEqual(FailStage.ffmpeg, (try transcribe(a, io, s, "audio/webm", "x", Fake.run, @ptrCast(&no_ff))).failed);
    var no_sherpa: Fake = .{ .sherpa_ok = false };
    try std.testing.expectEqual(FailStage.sherpa, (try transcribe(a, io, s, "audio/webm", "x", Fake.run, @ptrCast(&no_sherpa))).failed);
    var no_words: Fake = .{ .sherpa_stdout = "no json here", .sherpa_stderr = "a log line" };
    try std.testing.expectEqual(FailStage.sherpa, (try transcribe(a, io, s, "audio/webm", "x", Fake.run, @ptrCast(&no_words))).failed);
    var from_stderr: Fake = .{ .sherpa_stdout = "", .sherpa_stderr = "a log line\n{\"text\":\"hello from stderr\"}\n" };
    try std.testing.expectEqualStrings("hello from stderr", (try transcribe(a, io, s, "audio/webm", "x", Fake.run, @ptrCast(&from_stderr))).text);
}

test "asr: the route answers status, empty, too large and missing before any program runs" {
    const io = std.testing.io;
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var fake: Fake = .{};
    const none: Setup = .{};
    const st = (try handleWith(a, io, "GET", null, "", none, Fake.run, @ptrCast(&fake))).?;
    try std.testing.expectEqualStrings("200 OK", st.status);
    try std.testing.expect(std.mem.indexOf(u8, st.body, "\"available\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, st.body, "\"missing\":\"sherpa-onnx-offline\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, st.body, "install sherpa-onnx") != null);
    const empty = (try handleWith(a, io, "POST", "audio/webm", "", none, Fake.run, @ptrCast(&fake))).?;
    try std.testing.expectEqualStrings("400 Bad Request", empty.status);
    const big = try a.alloc(u8, max_audio + 1);
    const too = (try handleWith(a, io, "POST", "audio/webm", big, none, Fake.run, @ptrCast(&fake))).?;
    try std.testing.expectEqualStrings("413 Content Too Large", too.status);
    const miss = (try handleWith(a, io, "POST", "audio/webm", "x", none, Fake.run, @ptrCast(&fake))).?;
    try std.testing.expectEqualStrings("503 Service Unavailable", miss.status);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}
