//! Reports that wait to be sent.
const std = @import("std");
pub const os = @import("../../../../operating_systems/os.zig");
const telemetry_zig = @import("../telemetry.zig");
const sending = @import("sending.zig");
pub const max_report = telemetry_zig.max_report;
const max_outbox = telemetry_zig.max_outbox;
const max_age_ns = telemetry_zig.max_age_ns;
pub const state = telemetry_zig.state;
pub const dataDir = telemetry_zig.dataDir;
pub const postReport = sending.postReport;

pub fn writeOutbox(io: std.Io, a: std.mem.Allocator, home: []const u8, body: []const u8) ?[]const u8 {
    var dirb: [640]u8 = undefined;
    const data = dataDir(io, home, &dirb) orelse return null;
    const dir = std.fmt.allocPrint(a, "{s}/telemetry/outbox", .{data}) catch return null;
    defer a.free(dir);
    std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    // filename: the send time + a random tail (no host name, no pid in the report itself)
    var rnd: [4]u8 = undefined;
    io.random(&rnd);
    const name = std.fmt.allocPrint(a, "{s}/{d}-{x}.json", .{ dir, @as(i64, @intCast(os.realNs() / std.time.ns_per_ms)), rnd }) catch return null;
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = name, .data = body }) catch {
        a.free(name);
        return null;
    };
    pruneOutbox(io, a, home);
    return name;
}

fn outboxList(io: std.Io, a: std.mem.Allocator, home: []const u8) ?[][]const u8 {
    var dirb: [640]u8 = undefined;
    const data = dataDir(io, home, &dirb) orelse return null;
    const dirp = std.fmt.allocPrint(a, "{s}/telemetry/outbox", .{data}) catch return null;
    defer a.free(dirp);
    var d = std.Io.Dir.cwd().openDir(io, dirp, .{ .iterate = true }) catch return null;
    defer d.close(io);
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |s| a.free(s);
        out.deinit(a);
    }
    var it = d.iterate();
    while (it.next(io) catch return null) |e| {
        if (e.kind != .file) continue;
        if (!std.mem.endsWith(u8, e.name, ".json")) continue;
        out.append(a, a.dupe(u8, e.name) catch return null) catch return null;
    }
    return out.toOwnedSlice(a) catch return null;
}

const OutFile = struct { name: []const u8, mtime_ns: i64, size: u64 };

fn outboxFiles(io: std.Io, a: std.mem.Allocator, home: []const u8) ?[]OutFile {
    const names = outboxList(io, a, home) orelse return null;
    defer {
        for (names) |n| a.free(n);
        a.free(names);
    }
    var dirb: [640]u8 = undefined;
    const data = dataDir(io, home, &dirb) orelse return null;
    const dirp = std.fmt.allocPrint(a, "{s}/telemetry/outbox", .{data}) catch return null;
    defer a.free(dirp);
    var out: std.ArrayList(OutFile) = .empty;
    errdefer out.deinit(a);
    for (names) |n| {
        const full = std.fmt.allocPrint(a, "{s}/{s}", .{ dirp, n }) catch continue;
        defer a.free(full);
        const st = std.Io.Dir.cwd().statFile(io, full, .{}) catch continue;
        const dup = a.dupe(u8, n) catch continue;
        out.append(a, .{ .name = dup, .mtime_ns = @intCast(st.mtime.nanoseconds), .size = st.size }) catch {
            a.free(dup);
            return null;
        };
    }
    return out.toOwnedSlice(a) catch return null;
}

fn lessOld(_: void, a: OutFile, b: OutFile) bool {
    return a.mtime_ns < b.mtime_ns;
}

/// At most `max_outbox` files, none older than 7 days.
pub fn pruneOutbox(io: std.Io, a: std.mem.Allocator, home: []const u8) void {
    const files = outboxFiles(io, a, home) orelse return;
    defer {
        for (files) |f| a.free(f.name);
        a.free(files);
    }
    std.mem.sort(OutFile, files, {}, lessOld);
    const now: i64 = @intCast(os.realNs());
    var dirb: [640]u8 = undefined;
    const data = dataDir(io, home, &dirb) orelse return;
    const dirp = std.fmt.allocPrint(a, "{s}/telemetry/outbox", .{data}) catch return;
    defer a.free(dirp);
    for (files, 0..) |f, idx| {
        const too_many = idx < files.len -| max_outbox;
        const too_old = now - f.mtime_ns > max_age_ns;
        if (too_many or too_old) {
            const p = std.fmt.allocPrint(a, "{s}/{s}", .{ dirp, f.name }) catch continue;
            defer a.free(p);
            std.Io.Dir.deleteFileAbsolute(io, p) catch {};
        }
    }
}

fn outboxPath(io: std.Io, a: std.mem.Allocator, home: []const u8, name: []const u8) ?[]const u8 {
    var dirb: [640]u8 = undefined;
    const data = dataDir(io, home, &dirb) orelse return null;
    return std.fmt.allocPrint(a, "{s}/telemetry/outbox/{s}", .{ data, name }) catch null;
}

/// Send at most 5 reports, oldest first; delete each after a 2xx (and prune the rest).
/// The outbox is also pruned by age/count. Returns how many were sent.
pub fn drainOutbox(io: std.Io, a: std.mem.Allocator, home: []const u8, url: []const u8) usize {
    if (!state(io, home).active()) return 0;
    const files = outboxFiles(io, a, home) orelse return 0;
    defer {
        for (files) |f| a.free(f.name);
        a.free(files);
    }
    std.mem.sort(OutFile, files, {}, lessOld);
    var sent: usize = 0;
    for (files) |f| {
        if (sent >= 5) break;
        // stale or oversized entries go without a send attempt
        const now: i64 = @intCast(os.realNs());
        if (now - f.mtime_ns > max_age_ns or f.size > max_report) {
            const p = outboxPath(io, a, home, f.name) orelse continue;
            defer a.free(p);
            std.Io.Dir.deleteFileAbsolute(io, p) catch {};
            continue;
        }
        const p = outboxPath(io, a, home, f.name) orelse continue;
        defer a.free(p);
        var body_buf: [70 << 10]u8 = undefined;
        const body = std.Io.Dir.cwd().readFile(io, p, &body_buf) catch continue;
        const st = postReport(io, a, url, body) catch continue;
        if (st >= 200 and st < 300) {
            std.Io.Dir.deleteFileAbsolute(io, p) catch {};
            sent += 1;
            stampLastSend(io, home) catch {};
        }
    }
    pruneOutbox(io, a, home);
    return sent;
}

fn lastSendFile(io: std.Io, a: std.mem.Allocator, home: []const u8) ?[]const u8 {
    var dirb: [640]u8 = undefined;
    const data = dataDir(io, home, &dirb) orelse return null;
    return std.fmt.allocPrint(a, "{s}/telemetry/last_send", .{data}) catch null;
}

fn stampLastSend(io: std.Io, home: []const u8) !void {
    var a = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer a.deinit();
    const alloc = a.allocator();
    const p = lastSendFile(io, alloc, home) orelse return error.BadPath;
    var b: [32]u8 = undefined;
    const text = try std.fmt.bufPrint(&b, "{d}", .{@as(i64, @intCast(os.realNs()))});
    const dir = std.fs.path.dirname(p) orelse return error.BadPath;
    std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = text });
}

pub fn lastSendNs(io: std.Io, home: []const u8) ?i64 {
    var a = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer a.deinit();
    const p = lastSendFile(io, a.allocator(), home) orelse return null;
    var buf: [64]u8 = undefined;
    const raw = std.Io.Dir.cwd().readFile(io, p, &buf) catch return null;
    return std.fmt.parseInt(i64, std.mem.trim(u8, raw, " \t\r\n"), 10) catch null;
}

pub fn outboxCount(io: std.Io, a: std.mem.Allocator, home: []const u8) usize {
    const files = outboxFiles(io, a, home) orelse return 0;
    defer {
        for (files) |f| a.free(f.name);
        a.free(files);
    }
    return files.len;
}
