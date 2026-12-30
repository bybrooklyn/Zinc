//! The status line under the input: each part is a named module, and which show and in what order is
//! `chat.status` in settings.json. The model writes it when asked (with the question that any change
//! there takes), and /config does too. A part that cannot be read is left out. None runs a command
//! of anybody's choosing.
const std = @import("std");
const builtin = @import("builtin");
const settings = @import("../../server/settings_api.zig");
const panel = @import("panel.zig");
const term = @import("term.zig");
const Chat = @import("repl.zig").Chat;
const convo = @import("convo.zig");

pub const Part = enum {
    model,
    speed,
    context,
    cost,
    folder,
    branch,
    ram,
    vram,

    fn label(p: Part) []const u8 {
        return switch (p) {
            .model => "Model",
            .speed => "Speed",
            .context => "Context used",
            .cost => "Cost",
            .folder => "Folder",
            .branch => "Git branch",
            .ram => "Free RAM",
            .vram => "Free VRAM",
        };
    }
};
const count = std.enums.values(Part).len;

/// The parts that `s` names ("model,ram"), in its order; other words and repeats are left out.
pub fn parse(s: []const u8, out: *[count]Part) []Part {
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, s, ", ");
    while (it.next()) |w| {
        const p = std.meta.stringToEnum(Part, w) orelse continue;
        if (std.mem.indexOfScalar(Part, out[0..n], p) != null) continue;
        out[n] = p;
        n += 1;
    }
    return out[0..n];
}

const every = 2000; // ms between looks at the file, the branch and the RAM

/// What the line reads from the computer, kept for a moment.
pub const Line = struct {
    set: [count]Part = std.enums.values(Part)[0..count].*,
    n: usize = count,
    at: i64 = 0,
    mtime: i96 = 0,
    bb: [80]u8 = undefined,
    bn: usize = 0,
    ram: u64 = 0, // bytes; 0: unknown

    pub fn parts(l: *const Line) []const Part {
        return l.set[0..l.n];
    }

    pub fn branch(l: *const Line) []const u8 {
        return l.bb[0..l.bn];
    }

    /// `data`: ~/.zinc ("": the usual parts). `root`: the project ("": none).
    pub fn look(l: *Line, gpa: std.mem.Allocator, io: std.Io, data: []const u8, root: []const u8, now: i64) void {
        if (l.at != 0 and now - l.at < every) return;
        l.at = now;
        if (data.len > 0) l.read(gpa, io, data);
        l.bn = if (root.len > 0) @import("files.zig").branch(io, root, &l.bb).len else 0;
        if (builtin.is_test) return; // (what is free here differs from run to run)
        l.ram = @import("../friendly.zig").freeRam(io) orelse 0;
        if (std.mem.indexOfScalar(Part, l.parts(), .vram) != null) vram.look(io, now);
    }

    fn read(l: *Line, gpa: std.mem.Allocator, io: std.Io, data: []const u8) void {
        var b: [std.fs.max_path_bytes]u8 = undefined;
        const file = std.fmt.bufPrint(&b, "{s}/settings.json", .{data}) catch return;
        const m = if (std.Io.Dir.cwd().statFile(io, file, .{})) |s| s.mtime.nanoseconds else |_| 0;
        if (m == l.mtime) return;
        l.mtime = m;
        var ar: std.heap.ArenaAllocator = .init(gpa);
        defer ar.deinit();
        const s = settings.load(ar.allocator(), io, std.fs.path.dirname(data) orelse return);
        l.n = parse(s.chat.status, &l.set).len;
    }
};

/// Free VRAM, only where the driver is loaded already: an AMD card says it in a file; NVIDIA's own
/// program is asked on a thread, so the screen never waits for it.
pub const vram = struct {
    var mib: std.atomic.Value(u64) = .init(0); // 0: unknown
    var busy: std.atomic.Value(bool) = .init(false);
    var at: i64 = 0; // the composer's thread alone
    const often = 10_000;

    pub fn free() u64 {
        return mib.load(.acquire);
    }

    fn look(io: std.Io, now: i64) void {
        if (builtin.os.tag != .linux or (at != 0 and now - at < often)) return;
        at = now;
        if (std.Io.Dir.cwd().access(io, "/proc/driver/nvidia/version", .{})) |_| {
            if (busy.swap(true, .acq_rel)) return;
            const t = std.Thread.spawn(.{}, ask, .{io}) catch return busy.store(false, .release);
            t.detach();
        } else |_| mib.store(amd(io), .release);
    }

    fn ask(io: std.Io) void {
        defer busy.store(false, .release);
        const a = std.heap.smp_allocator;
        const exe = @import("../../tools/on_path.zig").sure(a, "nvidia-smi");
        const r = std.process.run(a, io, .{ .argv = &.{ exe, "--query-gpu=memory.free", "--format=csv,noheader,nounits" }, .timeout = .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } } }) catch return;
        defer a.free(r.stdout);
        defer a.free(r.stderr);
        const n = first(r.stdout);
        if (mib.swap(n, .acq_rel) != n) term.ring();
    }

    /// The first card's figure.
    fn first(s: []const u8) u64 {
        var it = std.mem.tokenizeAny(u8, s, "\r\n ");
        return std.fmt.parseInt(u64, it.next() orelse return 0, 10) catch 0;
    }

    fn number(io: std.Io, card: usize, name: []const u8) u64 {
        var p: [96]u8 = undefined;
        var b: [32]u8 = undefined;
        const f = std.fmt.bufPrint(&p, "/sys/class/drm/card{d}/device/mem_info_vram_{s}", .{ card, name }) catch return 0;
        return first(std.Io.Dir.cwd().readFile(io, f, &b) catch return 0);
    }

    /// The card with the most memory.
    fn amd(io: std.Io) u64 {
        var best: u64 = 0;
        var left: u64 = 0;
        for (0..8) |i| {
            const all = number(io, i, "total");
            if (all <= best) continue;
            best = all;
            left = (all -| number(io, i, "used")) >> 20;
        }
        return left;
    }
};

/// "RAM 22 GB free"; under ten with a tenth.
pub fn free(b: []u8, name: []const u8, bytes: u64) []const u8 {
    const g = @as(f64, @floatFromInt(bytes)) / (1 << 30);
    return (if (g < 10) std.fmt.bufPrint(b, "{s} {d:.1} GB free", .{ name, g }) else std.fmt.bufPrint(b, "{s} {d:.0} GB free", .{ name, g })) catch "";
}

/// Goes under a message that speaks of the status line, so the model knows where it is set. (Nothing
/// is added to the system text for it.)
pub fn hint(msg: []const u8) []const u8 {
    const said = std.ascii.findIgnoreCase(msg, "status line") != null or std.ascii.findIgnoreCase(msg, "statusline") != null or std.ascii.findIgnoreCase(msg, "status bar") != null;
    return if (said) convo.status_mark ++ " under the input is set by \"chat\": {\"status\": \"model,speed,context,cost,folder,branch,ram,vram\"} in ~/.zinc/settings.json: the parts that show, in order. Change that key only and keep the rest of the file; the line follows at once. The mode always shows. There are no other parts.]" else "";
}

/// /config: Enter on a part takes it off the line, or puts it at the end of it.
pub fn config(c: *Chat, a: std.mem.Allocator, show: anytype, now: []const u8) !void {
    const prefs = @import("prefs.zig");
    var set: [count]Part = undefined;
    var n = parse(now, &set).len;
    var at: usize = 0;
    while (true) {
        var rows: [count + 1]panel.Choice = undefined;
        var of: [count]Part = undefined;
        for (set[0..n], 0..) |p, i| {
            of[i] = p;
            rows[i] = .{ .label = try std.fmt.allocPrint(a, "{s: <16}shown, place {d}", .{ p.label(), i + 1 }) };
        }
        var k = n;
        for (std.enums.values(Part)) |p| if (std.mem.indexOfScalar(Part, set[0..n], p) == null) {
            of[k] = p;
            rows[k] = .{ .label = try std.fmt.allocPrint(a, "{s: <16}hidden", .{p.label()}) };
            k += 1;
        };
        rows[count] = .{ .label = "The usual line" };
        const i = try prefs.pick(c, show, .{ .text = "Status line", .note = "Enter hides a part, or puts a hidden one at the end.", .choices = &rows, .other = "", .at = at }) orelse return;
        at = i;
        if (i == count) {
            set = std.enums.values(Part)[0..count].*;
            n = count;
        } else if (i < n) {
            std.mem.copyForwards(Part, set[i .. n - 1], set[i + 1 .. n]);
            n -= 1;
        } else {
            set[n] = of[i];
            n += 1;
        }
        var names: std.ArrayList(u8) = .empty;
        for (set[0..n]) |p| try names.print(a, "{s}{t}", .{ if (names.items.len > 0) "," else "", p });
        try prefs.save(a, c, try std.fmt.allocPrint(a, "{{\"chat\":{{\"status\":\"{s}\"}}}}", .{names.items}));
    }
}

test "status: the parts it is told, in that order, and the file is followed" {
    const t = std.testing;
    var b: [count]Part = undefined;
    try t.expectEqualSlices(Part, &.{ .ram, .model }, parse("ram, model,ram nonsense", &b));
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, ".zinc");
    const data = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", a), ".zinc" });
    var l: Line = .{};
    l.look(a, t.io, data, "", 1);
    try t.expectEqual(count, l.parts().len); // no file: all of them
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".zinc/settings.json", .data = "{\"chat\":{\"status\":\"branch,context\"}}" });
    l.look(a, t.io, data, "", 1 + every);
    try t.expectEqualSlices(Part, &.{ .branch, .context }, l.parts());
    var s: [32]u8 = undefined;
    try t.expectEqualStrings("RAM 22 GB free", free(&s, "RAM", 22 << 30));
    try t.expectEqualStrings("VRAM 1.2 GB free", free(&s, "VRAM", 1229 << 20));
    try t.expectEqual(@as(u64, 5123), vram.first("5123\n8000\n"));
    try t.expect(hint("change my Status Line").len > 0 and hint("hello").len == 0);
    const m: convo.Msg = .{ .role = .user, .content = "move the status line" ++ convo.status_mark ++ " x]" };
    try t.expectEqualStrings("move the status line", m.said());
}
