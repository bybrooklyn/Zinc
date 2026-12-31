//! Opt-in error/log reports (docs/telemetry.md): off unless `zn telemetry on` (or an explicit
//! yes in `zn setup`); ZINC_TELEMETRY=0 always wins; never in test builds. A report is
//! written to <data>/telemetry/outbox on a crash or fatal error and POSTed (5 s, HTTPS)
//! by a background thread on the next start. `zn telemetry preview` shows the exact JSON.
const std = @import("std");
const builtin = @import("builtin");
const libc = @import("../../../operating_systems/pc.zig").c;
const config = @import("../../../config.zig");
const wizard = @import("../../setup/wizard.zig");
pub const os = @import("../../../operating_systems/os.zig");
const last_lines = @import("telemetry/last_lines.zig");
const scrub_zig = @import("telemetry/scrub.zig");
const report = @import("telemetry/report.zig");
const outbox = @import("telemetry/outbox.zig");
const sending = @import("telemetry/sending.zig");
pub const ringFeed = last_lines.ringFeed;
pub const ringText = last_lines.ringText;
pub const Tee = last_lines.Tee;
pub const Unmirrored = last_lines.Unmirrored;
pub const unmirrored = last_lines.unmirrored;
pub const scrub = scrub_zig.scrub;
pub const scrubHost = scrub_zig.scrubHost;
pub const Report = report.Report;
pub const buildReport = report.buildReport;
const hwProbe = report.hwProbe;
pub const max_frames = report.max_frames;
pub const currentStack = report.currentStack;
pub const stackText = report.stackText;
pub const capture = report.capture;
pub const captureNow = report.captureNow;
pub const pruneOutbox = outbox.pruneOutbox;
pub const maybeSend = sending.maybeSend;
pub const postReport = sending.postReport;
pub const loadRoots = sending.loadRoots;
pub const drainOutbox = outbox.drainOutbox;
pub const lastSendNs = outbox.lastSendNs;
pub const outboxCount = outbox.outboxCount;

pub const default_url = "https://zinc-stats.bybrooklyn.dev/v1/report";
/// argv[1] values a report may carry verbatim: zn's real subcommands (mirrors the
/// dispatch in main.zig — keep in step; anything else is reported as "other").
pub const known_commands = [_][]const u8{
    "--help",    "--version", "-V",      "-h",       "alloc",       "bench",      "calib",       "calib-gen",     "chat",
    "claude",    "codex",     "compile", "devices",  "doctor",      "draft-dump", "eval",        "expert-ladder", "gate",
    "gen",       "help",      "hermes",  "inspect",  "kld",         "mcp",        "metal-check", "mtp-accept",    "mtp-tune",
    "mtp-small", "opencode",  "pack",    "pause",    "perf",        "pi",         "plan",        "ple-extract",   "preflight",
    "pull",      "qch-train", "quant",   "resume",   "sensitivity", "serve",      "service",     "setup",         "status",
    "stop",      "telemetry", "test",    "tokenize", "tune",        "mcp-server", "version",     "vision-check",  "wizard",
    "zir",       "update",    "replay",
    // synthetic (previewBody's sample; never a real argv[1])
       "preview",
};

/// The only command name a report may carry: a known subcommand, else "other"
/// (argv[1] is user text when it is not a subcommand: a prompt, a path, a flag value).
pub fn safeCommand(command: []const u8) []const u8 {
    for (known_commands) |k| if (std.mem.eql(u8, command, k)) return k;
    return "other";
}
pub const schema_version = 1;
pub const max_report = 64 << 10;
pub const max_outbox = 20;
pub const max_age_ns: i64 = 7 * std.time.ns_per_day;
pub const send_timeout_ms: i64 = 5000;
pub const keep_lines = 200;
pub const keep_bytes = 32 << 10;

pub const State = struct {
    on: bool,
    /// Config file exists (absent file: never active, whatever the env says).
    present: bool,
    /// ZINC_TELEMETRY=0: hard off, even over `zn telemetry on`.
    hard_off: bool,

    pub fn active(s: State) bool {
        return s.on and s.present and !s.hard_off and !builtin.is_test;
    }
};

fn env(name: [*:0]const u8) ?[]const u8 {
    const v = libc.getenv(name) orelse return null;
    return std.mem.span(v);
}

pub fn state(io: std.Io, home: []const u8) State {
    const zo = env("ZINC_TELEMETRY");
    return .{
        .on = wizard.loadDeviceConfig(io, home).telemetry == .on,
        .present = configPresent(io, home),
        .hard_off = (zo != null and std.mem.eql(u8, zo.?, "0")) or offMarker(io, home),
    };
}

/// `zn telemetry off` leaves this file in the data dir: off holds even when config.json
/// cannot be read or written, or is replaced by one that says "on" (a newer zn's).
pub fn offMarker(io: std.Io, home: []const u8) bool {
    var b: [640]u8 = undefined;
    const p = markerPath(io, home, &b) orelse return false;
    _ = std.Io.Dir.cwd().statFile(io, p, .{}) catch |e| return e != error.FileNotFound; // unsure: off
    return true;
}

fn markerPath(io: std.Io, home: []const u8, b: []u8) ?[]const u8 {
    return std.fmt.bufPrint(b, "{s}/{s}/telemetry.off", .{ home, config.dataDirName(io, home) }) catch null;
}

fn setMarker(io: std.Io, home: []const u8) !void {
    var b: [640]u8 = undefined;
    const p = markerPath(io, home, &b) orelse return error.BadPath;
    if (std.fs.path.dirname(p)) |d| try std.Io.Dir.cwd().createDirPath(io, d);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = "off\n", .flags = .{ .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600) } });
}

pub fn clearMarker(io: std.Io, home: []const u8) !void {
    var b: [640]u8 = undefined;
    const p = markerPath(io, home, &b) orelse return error.BadPath;
    std.Io.Dir.cwd().deleteFile(io, p) catch |e| if (e != error.FileNotFound) return e;
}

fn configPresent(io: std.Io, home: []const u8) bool {
    var b: [640]u8 = undefined;
    const p = std.fmt.bufPrint(&b, "{s}/{s}/config.json", .{ home, config.dataDirName(io, home) }) catch return false;
    _ = std.Io.Dir.cwd().statFile(io, p, .{}) catch return false;
    return true;
}

/// A report URL is usable only over https:, or plain http: to loopback (the mock
/// tests); anything else (http to a host, other schemes, userinfo, no host) is refused.
pub fn urlAllowed(u: []const u8) bool {
    const uri = std.Uri.parse(u) catch return false;
    if (uri.user != null or uri.password != null) return false;
    const hostc = uri.host orelse return false;
    var hb: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = hostc.toRaw(&hb) catch return false;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) return host.len > 0;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http")) return false;
    return std.mem.eql(u8, host, "127.0.0.1") or std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "[::1]") or std.mem.eql(u8, host, "::1");
}

/// ZINC_TELEMETRY_URL: the endpoint override (the test mock, or a server of one's own).
pub fn endpoint() []const u8 {
    const u = env("ZINC_TELEMETRY_URL") orelse return default_url;
    if (u.len == 0) return default_url;
    return if (urlAllowed(u)) u else default_url;
}

/// True when an override was set but refused (status says so).
pub fn endpointRefused() bool {
    const u = env("ZINC_TELEMETRY_URL") orelse return false;
    return u.len > 0 and !urlAllowed(u);
}

pub fn dataDir(io: std.Io, home: []const u8, buf: []u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ home, config.dataDirName(io, home) }) catch null;
}

// ---- the log ring: the last lines of zn's own output, for reports only ----

// ---- scrubbing ----

/// The machine's host name (what `listening on <name>` lines and similar can carry),
/// or "" when unknown. Never sent as-is: scrub() replaces it with <host>.
pub fn hostName(buf: []u8) []const u8 {
    if (comptime builtin.os.tag == .windows) return ""; // win_c has no gethostname
    if (buf.len == 0) return "";
    const rc = libc.gethostname(buf.ptr, buf.len);
    if (rc != 0) return "";
    return std.mem.sliceTo(buf, 0);
}

/// Writes `line` to `out` through a fresh Unmirrored writer (for a one-line
/// diagnostic that echoes user text: a model path, a server's error text).
pub fn unmirroredPrint(out: *std.Io.Writer, comptime fmt: []const u8, args: anytype) !void {
    var ub: [256]u8 = undefined;
    var un = Unmirrored.init(out, &ub);
    try un.w.print(fmt, args);
    try un.w.flush();
}

pub fn userName() []const u8 {
    return env("USER") orelse env("USERNAME") orelse "";
}

// ---- the report ----

// ---- hardware facts (the same probes `zn preflight` uses) ----

pub fn winCpuModel(buf: []u8) ?[]const u8 {
    // HKLM\HARDWARE\DESCRIPTION\System\CentralProcessor\0\ProcessorNameString (via the CRT shim's registry-free path is not available; use Advapi32 directly)
    if (builtin.os.tag != .windows) return null;
    const w = std.os.windows;
    const HKEY_LOCAL_MACHINE: w.HKEY = @ptrFromInt(0x80000002);
    var key: w.HKEY = undefined;
    const sub_w = std.unicode.utf8ToUtf16LeAllocZ(std.heap.page_allocator, "HARDWARE\\DESCRIPTION\\System\\CentralProcessor\\0") catch return null;
    defer std.heap.page_allocator.free(sub_w);
    const name_w = std.unicode.utf8ToUtf16LeAllocZ(std.heap.page_allocator, "ProcessorNameString") catch return null;
    defer std.heap.page_allocator.free(name_w);
    const st = RegOpenKeyExW(HKEY_LOCAL_MACHINE, sub_w.ptr, 0, 0x20019, &key); // KEY_QUERY_VALUE|KEY_WOW64_64KEY-ish read
    if (st != 0) return null;
    defer _ = RegCloseKey(key);
    var need: u32 = 0;
    if (RegQueryValueExW(key, name_w.ptr, null, null, null, &need) != 0 or need == 0) return null;
    const vb = std.heap.page_allocator.alloc(u8, need) catch return null;
    defer std.heap.page_allocator.free(vb);
    if (RegQueryValueExW(key, name_w.ptr, null, null, vb.ptr, &need) != 0) return null;
    const wide_ptr: [*]u16 = @ptrCast(@alignCast(vb.ptr));
    const wide = wide_ptr[0 .. need / 2];
    const n = std.unicode.utf16LeToUtf8(buf, wide) catch return null;
    return std.mem.trim(u8, buf[0..n], " \t\r\x00");
}

extern "advapi32" fn RegOpenKeyExW(hkey: std.os.windows.HKEY, sub: [*:0]const u16, options: u32, sam: u32, result: *std.os.windows.HKEY) callconv(.winapi) i32;
extern "advapi32" fn RegCloseKey(hkey: std.os.windows.HKEY) callconv(.winapi) i32;
extern "advapi32" fn RegQueryValueExW(hkey: std.os.windows.HKEY, name: ?[*:0]const u16, reserved: ?*u32, kind: ?*u32, data: ?[*]u8, size: *u32) callconv(.winapi) i32;

/// A random id kept in <data>/telemetry/install_id (not derived from anything).
pub fn installId(io: std.Io, a: std.mem.Allocator, home: []const u8) ![]const u8 {
    var dirb: [640]u8 = undefined;
    const data = dataDir(io, home, &dirb) orelse return error.BadPath;
    const dir = try std.fmt.allocPrint(a, "{s}/telemetry", .{data});
    defer a.free(dir);
    const path = try std.fmt.allocPrint(a, "{s}/install_id", .{dir});
    defer a.free(path);
    var buf: [128]u8 = undefined;
    if (std.Io.Dir.cwd().readFile(io, path, &buf)) |raw| {
        const id = std.mem.trim(u8, raw, " \t\r\n\x00");
        if (id.len >= 8 and id.len < buf.len) return a.dupe(u8, id);
    } else |_| {}
    var rnd: [16]u8 = undefined;
    io.random(&rnd);
    const id = try std.fmt.allocPrint(a, "{x}", .{rnd});
    try std.Io.Dir.cwd().createDirPath(io, dir);
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = id }) catch {};
    return id;
}

// ---- stack traces ----

// ---- writing the outbox (also from the panic handler) ----

// ---- sending (background thread on the next start) ----

pub fn nowMs() i64 {
    const t = os.realNs();
    return @intCast(t / std.time.ns_per_ms);
}

// ---- `zn telemetry on|off|status|preview` ----

pub fn run(io: std.Io, a: std.mem.Allocator, home: []const u8, args: []const []const u8, out: *std.Io.Writer) !u8 {
    // no subcommand: status
    const sub = if (args.len > 0) args[0] else "status";
    if (std.mem.eql(u8, sub, "on")) {
        if (builtin.is_test) {
            try out.print("zn telemetry: never active in test builds; nothing changed\n", .{});
            try out.flush();
            return 0;
        }
        var cfg = wizard.loadDeviceConfig(io, home);
        cfg.telemetry = .on;
        clearMarker(io, home) catch {
            try out.print("zn telemetry: could not remove the off marker in the data directory; still off\n", .{});
            try out.flush();
            return 1;
        };
        _ = installId(io, a, home) catch {};
        wizard.saveDeviceConfig(io, home, cfg) catch |e| {
            var mb: [1024]u8 = undefined;
            try out.print("{s}\n", .{wizard.configProblem(io, home, &mb) orelse @errorName(e)});
            try out.flush();
            return 1;
        };
        try out.print("zn telemetry: on (endpoint {s}; `zn telemetry preview` shows a report)\n", .{endpoint()});
        try out.flush();
        return 0;
    }
    if (std.mem.eql(u8, sub, "off")) {
        var cfg = wizard.loadDeviceConfig(io, home);
        cfg.telemetry = .off;
        // the marker always: off must last past a config that cannot be written or is replaced
        const marked = if (setMarker(io, home)) |_| true else |_| false;
        var stored = true;
        wizard.saveDeviceConfig(io, home, cfg) catch |e| switch (e) {
            error.BadConfig, error.NewerConfig => stored = false,
            else => return e,
        };
        if (!marked and !stored) {
            try out.print("zn telemetry: could not store off anywhere (config.json is unreadable and the marker file cannot be written): telemetry may come back on\n", .{});
            try out.flush();
            return 1;
        }
        try out.print("zn telemetry: off (nothing is collected or sent)\n", .{});
        try out.flush();
        return 0;
    }
    if (std.mem.eql(u8, sub, "status")) {
        const st = state(io, home);
        const where = if (!st.present) "not set up yet" else if (st.hard_off) "by ZINC_TELEMETRY=0, or the telemetry.off file in the data folder; `zn telemetry on` removes that" else "in config.json";
        try out.print("zn telemetry: {s} ({s})\n", .{ if (st.active()) "on" else "off", where });
        try out.print("  endpoint: {s}\n", .{endpoint()});
        if (endpointRefused()) try out.print("  note: ZINC_TELEMETRY_URL refused (only https, or http to loopback); using the default\n", .{});
        if (lastSendNs(io, home)) |ns| {
            try out.print("  last send: {d} (unix ns)\n", .{ns});
        } else {
            try out.print("  last send: never\n", .{});
        }
        try out.print("  outbox: {d} report(s) waiting\n", .{outboxCount(io, a, home)});
        try out.flush();
        return 0;
    }
    if (std.mem.eql(u8, sub, "preview")) {
        const body = previewBody(io, a, home) orelse {
            try out.print("zn telemetry preview: could not build a report\n", .{});
            try out.flush();
            return 1;
        };
        defer a.free(body);
        try out.writeAll(body);
        try out.flush();
        return 0;
    }
    try out.print("usage: zn telemetry on|off|status|preview     (preview: what it would send)\n", .{});
    try out.flush();
    return if (@import("../cli_io.zig").wantsHelp(sub)) 0 else @backingInt(config.ExitCode.usage);
}

/// The exact JSON the next report would contain (sample error, nothing sent).
pub fn previewBody(io: std.Io, a: std.mem.Allocator, home: []const u8) ?[]u8 {
    var dirb: [640]u8 = undefined;
    const data = dataDir(io, home, &dirb) orelse return null;
    const raw_log = ringText(a) catch return null;
    defer a.free(raw_log);
    const sample = "zn: sample error (preview)\n";
    const combined = std.fmt.allocPrint(a, "{s}{s}", .{ raw_log, sample }) catch return null;
    defer a.free(combined);
    var hostb: [256]u8 = undefined; // as capture() scrubs: the preview is the report
    const clean = scrubHost(a, combined, home, userName(), data, hostName(&hostb)) catch return null;
    defer a.free(clean);
    const id = installId(io, a, home) catch return null;
    defer a.free(id);
    const hw = hwProbe(io);
    var stack_lines: [1][]const u8 = .{"preview (telemetry.zig:0)"};
    return buildReport(a, .{
        .kind = "error",
        .command = "preview",
        .error_name = "SampleError",
        .message = "sample error (preview)",
        .stack = &stack_lines,
        .log_lines = clean,
        .install_id = id,
        .os = @tagName(builtin.os.tag),
        .arch = @tagName(builtin.cpu.arch),
        .cpu = hw.cpuText(),
        .gpu = hw.gpuText(),
        .ram_bytes = hw.ram,
        .zn_version = @import("build_info").version,
        .zn_commit = @import("build_info").commit,
        .at_ns = @intCast(@min(os.realNs(), @as(u64, @intCast(std.math.maxInt(i64))))),
    }) catch null;
}

// ---- setup's one question ----

/// Asked once by `zn setup`: remember the answer in the config. `--yes` never turns it on:
/// only an explicit yes (or `zn telemetry on`) does. No terminal / EOF / Enter = No.
pub fn setupAsk(ask: wizard_setupAsk, out: *std.Io.Writer, home: []const u8, io: std.Io, a: std.mem.Allocator, default_on: bool) !bool {
    _ = &default_on; // the recorded answer wins; never re-asks
    _ = a;
    var pm: [1024]u8 = undefined;
    if (wizard.configProblem(io, home, &pm) != null) return false; // the answer could not be kept: do not ask
    const cfg = wizard.loadDeviceConfig(io, home);
    // already answered (either way): keep it, do not ask again
    if (cfg.telemetry_asked) return cfg.telemetry == .on;
    if (ask.auto or !ask.tty) {
        // --yes, or no terminal (a pipe's `y` is not a person's answer: `yes | zn
        // setup` is --yes), takes No and records NOTHING: asked stays false, so the
        // next interactive setup still asks once (and keeps it off)
        return false;
    }
    const ans = try askYesNo(ask, out, "Send anonymous error reports and logs to help fix bugs? (you can see exactly what is sent with `zn telemetry preview`)", false);
    var next = cfg;
    next.telemetry = if (ans) .on else .off;
    next.telemetry_asked = true;
    wizard.saveDeviceConfig(io, home, next) catch {};
    return ans;
}

const wizard_setupAsk = @import("../../setup/setup.zig").Ask;

fn askYesNo(ask: wizard_setupAsk, out: *std.Io.Writer, q: []const u8, default: bool) !bool {
    if (ask.auto) return default;
    try out.print("{s} [{s}]: ", .{ q, if (default) "Y/n" else "y/N" });
    try out.flush();
    var buf: [16]u8 = undefined;
    const ans = ask.line(&buf);
    if (ans.len == 0) return default;
    return ans[0] == 'y' or ans[0] == 'Y';
}

/// The setup question as a pure decision (tests): explicit yes only; --yes and EOF are No.
pub fn setupDecision(auto: bool, raw: []const u8) bool {
    if (auto) return false;
    return raw.len > 0 and (raw[0] == 'y' or raw[0] == 'Y');
}

// ---- panic path: synchronous write, no heap, no locks held across it ----

var panic_home_buf: [512]u8 = undefined;
var panic_home_len: usize = 0;
var panic_cmd_buf: [64]u8 = undefined;
var panic_cmd_len: usize = 0;
/// The panic path's heap: a full log ring (32 KiB) is held raw, scrubbed and in the body, and a
/// fixed buffer never reclaims; 80 KiB failed silently with a ring of about 24 KiB.
pub const crash_heap = 256 << 10;
var panic_in_handler: std.atomic.Value(bool) = .init(false);

/// From main, early: remembers home + command name for the panic handler, and starts the
/// background sender. No-ops when off.
pub fn initFor(io: std.Io, a: std.mem.Allocator, home: []const u8, command: []const u8) void {
    const n = @min(home.len, panic_home_buf.len - 1);
    @memcpy(panic_home_buf[0..n], home[0..n]);
    panic_home_len = n;
    const m = @min(command.len, panic_cmd_buf.len - 1);
    @memcpy(panic_cmd_buf[0..m], command[0..m]);
    panic_cmd_len = m;
    if (sendOnStart(command)) maybeSend(io, a, home);
}

/// `zn telemetry ...` never drains the outbox: `off` must not send on its way out.
pub fn sendOnStart(command: []const u8) bool {
    return !std.mem.eql(u8, command, "telemetry");
}

/// The panic handler's report (called from main's onPanic, before the default print).
/// Everything runs on fixed buffers (no GPA allocation).
pub fn onCrash(msg: []const u8, addr: ?usize) void {
    if (panic_in_handler.swap(true, .acq_rel)) return;
    if (panic_home_len == 0) return;
    const home = panic_home_buf[0..panic_home_len];
    const command = if (panic_cmd_len > 0) panic_cmd_buf[0..panic_cmd_len] else "zn";
    var heap_buf: [crash_heap]u8 align(8) = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&heap_buf);
    const fa = fba.allocator();
    var threaded: std.Io.Threaded = .init(fa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const stack = currentStack(io, fa) catch &.{};
    _ = capture(io, fa, home, "panic", command, "Panic", msg, stack);
    _ = addr;
}

// ---- the fatal-error path (main) ----

/// A fatal error exit also leaves a report in the outbox (when on).
pub fn captureError(io: std.Io, a: std.mem.Allocator, home: []const u8, command: []const u8, err: anyerror) void {
    if (!state(io, home).active()) return;
    const stack = currentStack(io, a) catch &.{};
    defer {
        for (stack) |s| a.free(s);
        a.free(stack);
    }
    _ = capture(io, a, home, "error", command, @errorName(err), @errorName(err), stack);
}

// ---- tests ----

// ---- the sender against a loopback mock (exactly one report, outbox emptied) ----

// ---- privacy: command, URL, ring leaks, --yes ----

test {
    _ = @import("telemetry_test.zig");
}
