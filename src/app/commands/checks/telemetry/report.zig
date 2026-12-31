//! A report: what it holds, and how it is made.
const std = @import("std");
const builtin = @import("builtin");
pub const os = @import("../../../../operating_systems/os.zig");
const telemetry_zig = @import("../telemetry.zig");
const last_lines = @import("last_lines.zig");
const scrub_zig = @import("scrub.zig");
const outbox = @import("outbox.zig");
const safeCommand = telemetry_zig.safeCommand;
const schema_version = telemetry_zig.schema_version;
const max_report = telemetry_zig.max_report;
const state = telemetry_zig.state;
const dataDir = telemetry_zig.dataDir;
pub const ringText = last_lines.ringText;
const hostName = telemetry_zig.hostName;
pub const scrubHost = scrub_zig.scrubHost;
const userName = telemetry_zig.userName;
const winCpuModel = telemetry_zig.winCpuModel;
const installId = telemetry_zig.installId;
const writeOutbox = outbox.writeOutbox;

pub const Report = struct {
    kind: []const u8, // "error" | "panic"
    command: []const u8, // filtered by safeCommand in buildReport
    error_name: []const u8,
    /// No free text: buildReport sends the error name here too (a panic message can
    /// carry a path or a prompt; the error name cannot). Kept for the wire shape.
    message: []const u8,
    stack: []const []const u8,
    log_lines: []const u8, // already scrubbed
    install_id: []const u8,
    os: []const u8,
    arch: []const u8,
    cpu: []const u8,
    gpu: []const u8,
    ram_bytes: u64,
    zn_version: []const u8,
    zn_commit: []const u8,
    at_ns: i64,
};

fn jsonStr(w: *std.Io.Writer, v: []const u8) !void {
    try std.json.Stringify.value(v, .{}, w);
}

/// The exact bytes POSTed (and printed by `zn telemetry preview`).
/// Free text never leaves here: `command` is filtered to known_commands (else
/// "other") and `message` is replaced by the error name.
pub fn buildReport(a: std.mem.Allocator, r: Report) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("{\"schema\":");
    try w.print("{d}", .{schema_version});
    try w.writeAll(",\"kind\":");
    try jsonStr(w, r.kind);
    try w.writeAll(",\"command\":");
    try jsonStr(w, safeCommand(r.command));
    try w.writeAll(",\"error\":");
    try jsonStr(w, r.error_name);
    try w.writeAll(",\"message\":");
    try jsonStr(w, r.error_name);
    try w.writeAll(",\"zn_version\":");
    try jsonStr(w, r.zn_version);
    try w.writeAll(",\"zn_commit\":");
    try jsonStr(w, r.zn_commit);
    try w.writeAll(",\"os\":");
    try jsonStr(w, r.os);
    try w.writeAll(",\"arch\":");
    try jsonStr(w, r.arch);
    try w.writeAll(",\"cpu\":");
    try jsonStr(w, r.cpu);
    try w.writeAll(",\"gpu\":");
    try jsonStr(w, r.gpu);
    try w.print(",\"ram_bytes\":{d}", .{r.ram_bytes});
    try w.writeAll(",\"install_id\":");
    try jsonStr(w, r.install_id);
    try w.print(",\"at_ns\":{d}", .{r.at_ns});
    try w.writeAll(",\"stack\":[");
    for (r.stack, 0..) |f, idx| {
        if (idx > 0) try w.writeByte(',');
        try jsonStr(w, f);
    }
    try w.writeAll("],\"log\":");
    try jsonStr(w, r.log_lines);
    try w.writeAll("}\n");
    return out.toOwnedSlice();
}

const Hw = struct {
    cpu: [128]u8 = undefined,
    cpu_len: usize = 0,
    gpu: [512]u8 = undefined,
    gpu_len: usize = 0,
    ram: u64 = 0,

    pub fn cpuText(h: *const Hw) []const u8 {
        return if (h.cpu_len == 0) "unknown" else h.cpu[0..h.cpu_len];
    }
    pub fn gpuText(h: *const Hw) []const u8 {
        return if (h.gpu_len == 0) "none" else h.gpu[0..h.gpu_len];
    }
};

pub fn hwProbe(io: std.Io) Hw {
    var h: Hw = .{};
    // RAM total (preflight's probe; a fallback of 0 when it cannot tell)
    h.ram = blk: {
        const g = @import("../../../setup/preflight.zig").probeTotalRamGib(io);
        break :blk @intFromFloat(g * (1 << 30));
    };
    // CPU model: /proc/cpuinfo, macOS sysctl, Windows registry; else "unknown".
    if (cpuModel(io, &h)) {}
    // GPU: name + driver version when a driver answers; "none" otherwise.
    if (@import("../../../../engine/hardware/hal.zig").Backend.info()) |d| {
        const name = std.mem.sliceTo(&d.name, 0);
        const drv = driverVersion();
        const written = std.fmt.bufPrint(&h.gpu, "{s} (driver {d})", .{ name, drv }) catch h.gpu[0..0];
        h.gpu_len = written.len;
    }
    return h;
}

fn cpuModel(io: std.Io, h: *Hw) bool {
    // Linux /proc/cpuinfo
    var buf: [16384]u8 = undefined;
    if (std.Io.Dir.openFileAbsolute(io, "/proc/cpuinfo", .{})) |f| {
        defer f.close(io);
        const n = f.readPositionalAll(io, &buf, 0) catch 0;
        var lines = std.mem.splitScalar(u8, buf[0..n], '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "model name")) continue;
            if (std.mem.indexOfScalar(u8, line, ':')) |c| {
                const name = std.mem.trim(u8, line[c + 1 ..], " \t\r");
                const len = @min(name.len, h.cpu.len);
                @memcpy(h.cpu[0..len], name[0..len]);
                h.cpu_len = len;
                return true;
            }
        }
    } else |_| {}
    if (os.sysctlStr("machdep.cpu.brand_string", &h.cpu)) |s| {
        h.cpu_len = s.len;
        return true;
    }
    if (builtin.os.tag == .windows) {
        if (winCpuModel(&h.cpu)) |s| {
            h.cpu_len = s.len;
            return true;
        }
    }
    return false;
}

fn driverVersion() u32 {
    // CUDA's driver version code (hw_probe.c's cuDriverGetVersion); 0 = not asked.
    const p = @import("../../../setup/preflight.zig");
    return p.driverVersionMaybe();
}

pub const max_frames = 32;

var trace_addrs: [max_frames + 8]usize = undefined;

/// The current trace as "function (file:line)" lines inside zn (addresses are never sent).
pub fn currentStack(io: std.Io, a: std.mem.Allocator) ![][]const u8 {
    const st = std.debug.captureCurrentStackTrace(.{}, &trace_addrs);
    return stackText(io, a, st.return_addresses);
}

/// Walk the addresses with the debug info; keep at most 32 frames whose source is in src/.
pub fn stackText(io: std.Io, a: std.mem.Allocator, addrs: []const usize) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |s| a.free(s);
        out.deinit(a);
    }
    const di = std.debug.getSelfDebugInfo() catch return out.toOwnedSlice(a);
    var syms: std.ArrayList(std.debug.Symbol) = .empty;
    defer syms.deinit(a);
    var text_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer text_arena.deinit();
    for (addrs) |addr| {
        if (out.items.len >= max_frames) break;
        if (addr < 4096) continue;
        syms.clearRetainingCapacity();
        // std subtracts 1 from a return address before lookup (SPARC excepted)
        const off: usize = if (builtin.cpu.arch == .sparc64 or builtin.cpu.arch == .sparc) 0 else 1;
        di.getSymbols(io, a, text_arena.allocator(), addr -| off, true, &syms) catch continue;
        for (syms.items) |s| {
            if (out.items.len >= max_frames) break;
            const loc = s.source_location orelse continue;
            if (!isZincSource(loc.file_name)) continue;
            const line = try std.fmt.allocPrint(a, "{s} ({s}:{d})", .{ s.name orelse "?", baseName(loc.file_name), loc.line });
            try out.append(a, line);
        }
        _ = text_arena.reset(.retain_capacity);
    }
    return out.toOwnedSlice(a);
}

fn baseName(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse std.mem.lastIndexOfScalar(u8, path, '\\');
    return if (slash) |s| path[s + 1 ..] else path;
}

fn isZincSource(path: []const u8) bool {
    // inside zn's tree: src/... or a path ending /src/...
    if (std.mem.startsWith(u8, path, "src/")) return true;
    return std.mem.indexOf(u8, path, "/src/") != null;
}

/// Build one report and write it to the outbox; returns the path, or null when off/absent.
/// `a` may be a fixed buffer allocator (the panic path uses stacks, not the heap).
pub fn capture(io: std.Io, a: std.mem.Allocator, home: []const u8, kind: []const u8, command: []const u8, error_name: []const u8, message: []const u8, stack: []const []const u8) ?[]const u8 {
    if (!state(io, home).active()) return null;
    return captureNow(io, a, home, kind, command, error_name, message, stack);
}

pub fn captureNow(io: std.Io, a: std.mem.Allocator, home: []const u8, kind: []const u8, command: []const u8, error_name: []const u8, message: []const u8, stack: []const []const u8) ?[]const u8 {
    var dirb: [640]u8 = undefined;
    const data = dataDir(io, home, &dirb) orelse return null;
    const raw_log = ringText(a) catch return null;
    defer a.free(raw_log);
    const id = installId(io, a, home) catch return null;
    defer a.free(id);
    // scrub the log (home, user, host name); `message` never ships — buildReport
    // sends the error name in its place, so nothing free-text is scrubbed/sent here
    var hostb: [256]u8 = undefined;
    const scrubbed = scrubHost(a, raw_log, home, userName(), data, hostName(&hostb)) catch return null;
    defer a.free(scrubbed);
    const hw = hwProbe(io);
    const at_ns = os.realNs();
    const body = buildReport(a, .{
        .kind = kind,
        .command = command,
        .error_name = error_name,
        .message = message, // dropped by buildReport (error name ships instead)
        .stack = stack,
        .log_lines = scrubbed,
        .install_id = id,
        .os = @tagName(builtin.os.tag),
        .arch = @tagName(builtin.cpu.arch),
        .cpu = hw.cpuText(),
        .gpu = hw.gpuText(),
        .ram_bytes = hw.ram,
        .zn_version = @import("build_info").version,
        .zn_commit = @import("build_info").commit,
        .at_ns = @intCast(@min(at_ns, @as(u64, @intCast(std.math.maxInt(i64))))),
    }) catch return null;
    defer a.free(body);
    if (body.len > max_report) {
        // too big: resend with the log trimmed to fit (stack and facts stay)
        const cut = buildReport(a, .{
            .kind = kind,
            .command = command,
            .error_name = error_name,
            .message = message, // dropped by buildReport (error name ships instead)
            .stack = stack,
            .log_lines = scrubbed[0..scrubbed.len -| (body.len - max_report + 64)],
            .install_id = id,
            .os = @tagName(builtin.os.tag),
            .arch = @tagName(builtin.cpu.arch),
            .cpu = hw.cpuText(),
            .gpu = hw.gpuText(),
            .ram_bytes = hw.ram,
            .zn_version = @import("build_info").version,
            .zn_commit = @import("build_info").commit,
            .at_ns = @intCast(@min(at_ns, @as(u64, @intCast(std.math.maxInt(i64))))),
        }) catch return null;
        defer a.free(cut);
        return writeOutbox(io, a, home, cut);
    }
    return writeOutbox(io, a, home, body);
}
