//! ZINC_DEV_CLIMB=N with `zn gen` on a Mac whose GPU writes, to measure: how many experts it can hold wired before macOS
//! runs short, and how many are missing at each size. The prompt's last N tokens are written, two a round. First as the
//! rules have it, then with half a GiB more every `hold` rounds, up to the first sign: a warning, a page swapped out,
//! under 1 GiB free, or what Zinc may take at all. Then the rules again.
const std = @import("std");
const engine = @import("../../../engine/models/qwen4/model.zig");
const hal = @import("../../../engine/hardware/hal.zig");
const verify_dev = @import("../../../engine/speculative_decoding/checking/verify_dev.zig");
const xpaged = @import("../../../engine/experts/loading/mac/xpaged.zig");
const xtier = @import("../../../engine/experts/loading/small_ram/xtier.zig");
const pm = @import("../../../engine/memory_planner/placement_mac.zig");
const os = @import("../../../operating_systems/os.zig");
const rb = @import("dev_round_bench.zig");
const now = engine.Gpu.now;

const rows = 2;
const hold = 36;
const settle = 12; // of them: what changed needs some rounds
const ramp = 60;
const more = 512 << 20;
const least_free = 1 << 30;

const Step = struct { asked: u64, rounds: f64 = 0, ms: f64 = 0, read: f64 = 0, where: [3]f64 = @splat(0), tier: f64 = 0, wired: f64 = 0, trunk: f64 = 0, free: f64 = std.math.inf(f64), pageins: u64 = 0, squeezed: u64 = 0 };

pub fn run(gpa: std.mem.Allocator, m: *const engine.Model, st: *engine.State, ids: []const u32, last: usize, out: *std.Io.Writer) !void {
    const d = st.dev orelse return error.NoGpuTrunk;
    if (ids.len < last + 16 or last < ramp + 2 * rows * hold) return error.PromptTooShort;
    const words = ids[ids.len - last ..];
    try rb.begin(m, st, ids[0 .. ids.len - last]);
    const was = verify_dev.metal_rounds;
    verify_dev.metal_rounds = true;
    defer verify_dev.metal_rounds = was;
    defer xpaged.lab_room.store(0, .monotonic);
    const lg = try gpa.alloc(f32, rows * m.cfg.vocab_size);
    defer gpa.free(lg);
    for (words[0..ramp]) |t| _ = try m.step(st, t, true);
    if (comptime hal.metal) if (d.xs) |x| {
        x.look_where = true;
    };
    const mem0 = os.macMem();
    const most: u64 = if (mem0) |x| x.total -| pm.keep else 11 << 30;
    var steps: [24]Step = undefined;
    steps[0] = .{ .asked = 0 };
    var n: usize = 1;
    var why: []const u8 = "the words ran out";
    var over = false; // the climb is
    var at: usize = ramp;
    var i: usize = 0; // rounds of this step
    while (at + rows <= words.len) : (at += rows) {
        if (i == hold) {
            if (over or n == steps.len) break;
            const from = if (steps[n - 1].asked > 0) steps[n - 1].asked else if (xtier.current) |t| t.budget.load(.monotonic) else 0;
            if (from + more + xpaged.wired_trunk.load(.monotonic) > most) {
                why = "Zinc may not take more";
                over = true;
            }
            steps[n] = .{ .asked = if (over) 0 else from + more };
            xpaged.lab_room.store(steps[n].asked, .monotonic);
            n += 1;
            i = 0;
        }
        const s = &steps[n - 1];
        const c0 = rb.counts(d);
        const w0 = where(d);
        const v0 = os.macMem();
        const t0 = now();
        try verify_dev.run(m, st, d, words[at..][0..rows], &.{rows}, lg, null);
        try verify_dev.keep(m, st, d, 0, words[at..][0..rows], rows);
        const t1 = now();
        const c1 = rb.counts(d);
        const w1 = where(d);
        i += 1;
        if (!@import("builtin").is_test) std.debug.print("climb {d}: {d:.1} ms, read in {d:.1}: {d} in memory, {d} from the drive, {d} of those counted on\n", .{ n, rb.ms(t1 - t0), rb.ms(c1[1] - c0[1]), w1[0] - w0[0], w1[1] - w0[1] + w1[2] - w0[2], w1[2] - w0[2] });
        if (i > settle) {
            s.rounds += 1;
            s.ms += rb.ms(t1 - t0);
            s.read += rb.ms(c1[1] - c0[1]);
            for (&s.where, w0, w1) |*a, x, y| a.* += @floatFromInt(y - x);
        }
        s.trunk = rb.gb(xpaged.wired_trunk.load(.monotonic));
        s.wired = rb.gb(xpaged.wired.load(.monotonic)) - s.trunk;
        if (xtier.current) |t| s.tier = rb.gb(t.resident.load(.monotonic));
        const v = os.macMem() orelse continue;
        s.free = @min(s.free, rb.gb(v.avail));
        s.pageins += v.pageins - v0.?.pageins;
        if (over) continue;
        const sign: ?[]const u8 = if (v.pressure != 1) "macOS warned" else if (v.swapouts != mem0.?.swapouts) "a page was swapped out" else if (v.avail < least_free) "under 1 GiB was free" else null;
        if (sign) |w| {
            why = w;
            over = true;
            xpaged.lab_room.store(0, .monotonic);
            i = 0;
            if (n == steps.len) break;
            steps[n] = .{ .asked = 0 };
            n += 1;
        }
    }
    try out.print("\nclimb: rounds of {d} words after {d} tokens; it ended because {s}\n", .{ rows, ids.len - last, why });
    try out.writeAll(" asked GB  in tier  experts wired  trunk  least free  rounds  ms a round  reading  missing a round: in memory  from the drive  the same, but counted on  pages from the drive\n");
    for (steps[0..n]) |s| {
        const c = @max(1, s.rounds);
        try out.print("{s: >9} {d: >8.1} {d: >14.1} {d: >6.1} {d: >11.1} {d: >7.0} {d: >11.1} {d: >8.1} {d: >27.1} {d: >15.1} {d: >24.1} {d: >21}\n", .{ if (s.asked == 0) "the rules" else (try text(s.asked)).slice(), s.tier, s.wired, s.trunk, s.free, s.rounds, s.ms / c, s.read / c, s.where[0] / c, s.where[1] / c, s.where[2] / c, s.pageins });
    }
    if (os.macMem()) |v| try out.print("pressure now {d}; swapped out meanwhile: {d} pages\n", .{ v.pressure, v.swapouts - mem0.?.swapouts });
    try out.flush();
}

const Text = struct {
    b: [16]u8 = undefined,
    n: usize = 0,
    fn slice(t: *const Text) []const u8 {
        return t.b[0..t.n];
    }
};
fn text(bytes: u64) !Text {
    var t: Text = .{};
    t.n = (try std.fmt.bufPrint(&t.b, "{d:.1}", .{rb.gb(bytes)})).len;
    return t;
}

fn where(d: anytype) [3]u64 {
    if (comptime !hal.metal) return @splat(0);
    return if (d.xs) |x| x.where else @splat(0);
}

test "the climb of what the GPU may wire runs to its end on the GPU and gives the limit back" {
    if (comptime !hal.metal) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const dt = @import("../../../engine/text_generation/one_step/determinism_test.zig");
    dt.Wide.real_heads = true;
    defer dt.Wide.real_heads = false;
    var w: dt.Wide = undefined;
    try w.init();
    defer w.deinit();
    const m = &w.model;
    const gpu = engine.Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    _ = try engine.offload.upload(gpu, m, .{ .q8 = false, .reserve = 0 });
    const d = try engine.devstep.Dev.init(gpa, gpu, m);
    defer d.deinit();
    var st = try engine.State.init(gpa, m);
    defer st.deinit();
    st.gpu = gpu;
    st.trunk = d;
    st.dev = d;
    defer st.dev = null;
    var ids: [20 + ramp + 3 * rows * hold]u32 = undefined;
    for (&ids, 0..) |*t, i| t.* = @intCast(7 + i * 13 % 290);
    var o: std.Io.Writer.Allocating = .init(gpa);
    defer o.deinit();
    try run(gpa, m, &st, &ids, ids.len - 20, &o.writer);
    try std.testing.expect(std.mem.find(u8, o.written(), "the rules") != null);
    try std.testing.expectEqual(0, xpaged.lab_room.load(.monotonic));
}
