//! The first start on a card takes a minute: what is said meanwhile.
const std = @import("std");
const hal = @import("../hal.zig");
pub const Module = hal.Module;
const jit_msg = hal.jit_msg;
const jit_msg_each = hal.jit_msg_each;
const sleepNs = hal.sleepNs;

/// Whether the driver keeps what it compiled: not with its cache off, or too small for our 11 MB of it, with room for the next version's.
pub fn jitKept() bool {
    const env = @import("../../../operating_systems/pc.zig").c;
    return jitKeptWith(if (env.getenv("CUDA_CACHE_DISABLE")) |v| std.mem.span(v) else null, if (env.getenv("CUDA_CACHE_MAXSIZE")) |v| std.mem.span(v) else null);
}

pub fn jitKeptWith(off: ?[]const u8, max: ?[]const u8) bool {
    if (off) |v| if (std.mem.eql(u8, v, "1")) return false;
    const m = std.fmt.parseInt(u64, max orelse return true, 10) catch return true;
    return m >= 32 << 20;
}

/// The cc in PTX's `.target sm_NN` directive, or null if there is none.
pub fn ptxTargetCc(src: []const u8) ?u32 {
    const at = std.mem.indexOf(u8, src, ".target sm_") orelse return null;
    var cc: u64 = 0;
    var digits: usize = 0;
    for (src[at + ".target sm_".len ..]) |ch| {
        if (ch < '0' or ch > '9') break;
        cc = @min(cc * 10 + (ch - '0'), std.math.maxInt(u32)); // saturate: a long digit run must not overflow
        digits += 1;
    }
    return if (digits != 0) @intCast(cc) else null;
}

/// True when `src` is a PTX module (has `.target sm_NN`). cuModuleLoadData
/// JIT-compiles PTX on the device — a matching `.target` too: our PTX ships
/// no SASS, so even cc-matching PTX pays the JIT once per new module/driver
/// (the driver's cubin cache then serves it in ms). No `.target`: false.
pub fn isPtx(src: []const u8) bool {
    return ptxTargetCc(src) != null;
}

fn writeJitMsg() void {
    @import("../../memory_planner/loading.zig").kernels.store(true, .release);
    if (hal.jit_sink) |w| {
        w.writeAll(jit_msg) catch {};
    } else std.debug.print("{s}", .{if (jitKept()) jit_msg else jit_msg_each});
}

const JitWatch = struct {
    done: std.atomic.Value(bool) = .init(false),
    wait_ns: u64,
    pub fn run(self: *JitWatch) void {
        var waited: u64 = 0;
        while (!self.done.load(.acquire)) {
            sleepNs(5 * std.time.ns_per_ms);
            waited += 5 * std.time.ns_per_ms;
            if (waited >= self.wait_ns and !self.done.load(.acquire)) {
                if (!hal.jit_announced.swap(true, .acq_rel)) writeJitMsg();
                return;
            }
        }
    }
};

/// Run `load(ctx)`; while it runs (needs_jit), warn once if it passes
/// `jit_warn_after_ns` (a watcher thread, so the line lands during the
/// compile, not after it). A load that finishes sooner — a driver cache
/// hit — prints nothing. Once per process (jit_announced).
pub fn timedLoad(comptime Ctx: type, ctx: Ctx, comptime load: anytype, needs_jit: bool) !Module {
    if (!needs_jit or hal.jit_announced.load(.acquire)) return load(ctx);
    var jw = JitWatch{ .wait_ns = hal.jit_warn_after_ns };
    const th = std.Thread.spawn(.{}, JitWatch.run, .{&jw}) catch return load(ctx);
    defer {
        jw.done.store(true, .release);
        th.join();
    }
    return load(ctx);
}
