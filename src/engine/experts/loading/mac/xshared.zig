//! Routed experts on the CPU of a machine whose GPU shares its memory (a Mac without room to wire
//! them all, xwrap.zig): the rest of the step stays on the GPU, and the CPU works on the GPU's own
//! buffers. A layer waits once, until its x and router logits are made; they are read where the GPU
//! left them and y is written where it reads next. The shared expert runs on the GPU meanwhile.
const std = @import("std");
const hal = @import("../../../hardware/hal.zig");
const B = hal.Backend;
const Gpu = @import("../../../hardware/gpu.zig").Gpu;
const Dev = @import("../../../text_generation/one_step/devstep.zig").Dev;
const State = @import("../../../models/qwen4/state.zig").State;
const moe = @import("../../choosing/moe.zig");

pub const Host = struct {
    ev: [2]hal.Event = .{ null, null }, // x and the logits are made; the shared expert is sent
    layers_run: u64 = 0, // (tests: that the path ran)

    pub fn deinit(h: *Host) void {
        for (&h.ev) |*e| {
            if (e.* != null) B.destroyEvent(e.*);
            e.* = null;
        }
    }

    /// d.y = layer li's routed experts of d.xl, and the shared expert queued (d.shy). `ahead`:
    /// the next layer's experts read early (prefetch.zig), given this layer's choice.
    pub fn run(h: *Host, d: *Dev, c: anytype, st: *State, li: usize, m: *const moe.Moe, scale_done: bool, ahead: anytype) !void {
        const gpu = d.gpu;
        const H = c.hidden_size;
        for (&h.ev) |*e| if (e.* == null) {
            e.* = B.createEvent() orelse return error.NoEvent;
        };
        const t0 = Gpu.now();
        try B.recordEvent(h.ev[0], gpu.stream);
        // sent before the wait, so the GPU goes on without a gap; it reads x and writes none of what
        // the CPU touches (y; sh_scale's output lies past the logits)
        try d.shared(c, m, scale_done);
        try B.recordEvent(h.ev[1], gpu.stream);
        try B.syncEvent(h.ev[0]);
        gpu.trips += 1;
        const t1 = Gpu.now();
        st.step_prof.wait += t1 - t0;
        const x = floats(d.xl, H + c.num_experts);
        const n = moe.routeSel(c, st, li, x[H..]);
        if (ahead) |a| a.handoff(li, x[0..H], null, st.moe_sel[0..n]);
        moe.runExperts(c, st, m, x[0..H], st.moe_sel[0..n], st.moe_w[0..n], floats(d.y, H));
        if (ahead) |a| a.release();
        st.step_prof.moe += Gpu.now() - t1;
        h.layers_run += 1;
    }
};

/// A buffer's contents: a device pointer is the CPU's address of it (metal_hal.c).
fn floats(p: hal.DevPtr, n: usize) []f32 {
    return @as([*]f32, @ptrFromInt(p))[0..n];
}
