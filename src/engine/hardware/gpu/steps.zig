//! Work put together into one step for the card: begun, sent, forked and joined.
const std = @import("std");
const hal = @import("../hal.zig");
const gpu_zig = @import("../gpu.zig");
const B = gpu_zig.B;
const prof = gpu_zig.prof;
const Params = gpu_zig.Params;
const Gpu = gpu_zig.Gpu;
pub const max_params = Gpu.max_params;
const bank_segs = Gpu.bank_segs;
const Op = Gpu.Op;
pub const Pending = Gpu.Pending;
const now = Gpu.now;

/// Start of a device step: segments are numbered from here.
pub fn stepBegin(self: *Gpu) void {
    self.stepBeginAt(0);
}

/// Start of a run of launches with its own graphs (bank): a speculative round of each
/// size records its segments apart from the device step's.
pub fn stepBeginAt(self: *Gpu, bank: usize) void {
    self.segAbort(); // left open only by an error in the last step
    self.seg = bank * bank_segs;
}

/// Drop an open segment after an error: end a capture (its launches never ran) and
/// forget buffered launches.
pub fn segAbort(self: *Gpu) void {
    self.join() catch {};
    self.next_no_barrier = false;
    if (self.mode == .capturing) B.graphDestroy(B.captureEnd(self.stream));
    self.mode = .direct;
    self.seg_direct = false;
    self.pend.clearRetainingCapacity();
}

/// Skip the barrier (Vulkan, Metal) before the next launch, which needs nothing of those since the last one (also inside graphs).
pub fn noBarrier(self: *Gpu) void {
    if ((hal.metal or hal.vulkan()) and !prof.on) self.next_no_barrier = true;
}

/// End the current segment: launch its graph (recorded now, or replayed if its launches
/// match), or issue the buffered launches if they changed.
pub fn segEnd(self: *Gpu) !void {
    self.next_no_barrier = false;
    prof.primed = false;
    if (self.mode == .direct) {
        self.seg_direct = false;
        try self.join();
        return self.pend.clearRetainingCapacity();
    }
    const r = if (prof.segs) prof.segBefore(self.stream) else null;
    defer prof.segAfter(r, self.waiting, self.stream);
    try self.join(); // no side stream stays open across a segment end
    return self.segRun();
}

pub fn segRun(self: *Gpu) !void {
    defer self.pend.clearRetainingCapacity();
    switch (self.mode) {
        .direct => return,
        .capturing => {
            self.mode = .direct;
            const exec = B.captureEnd(self.stream) orelse {
                self.graphs_on = false; // the captured launches did not run: fail loudly
                return error.GpuGraphFailed;
            };
            while (self.segs.items.len <= self.seg) self.segs.append(self.gpa, .{}) catch |e| {
                B.graphDestroy(exec);
                return e;
            };
            self.segs.items[self.seg] = .{ .exec = exec, .sig = self.sig };
            if (!B.graphLaunch(exec, self.stream)) return error.GpuLaunchFailed;
        },
        .buffering => {
            self.mode = .direct;
            const sg = &self.segs.items[self.seg];
            if (sg.sig == self.sig) {
                if (!B.graphLaunch(sg.exec.?, self.stream)) return error.GpuLaunchFailed;
                self.replays += 1;
            } else {
                for (self.pend.items) |*pl| switch (pl.op) {
                    .launch => {
                        var ptrs: [max_params]?*anyopaque = undefined;
                        for (0..pl.n) |i| ptrs[i] = &pl.vals[i];
                        if (pl.no_barrier) B.noBarrier(pl.stream);
                        try B.launch(pl.f, pl.grid, pl.block, pl.smem, pl.stream, ptrs[0..pl.n]);
                    },
                    .fork => {
                        try B.recordEvent(self.ev[pl.slot].?, self.stream);
                        try B.waitEvent(pl.stream, self.ev[pl.slot].?);
                    },
                    .join => {
                        var mask = pl.slot;
                        while (mask != 0) {
                            const i: u2 = @intCast(@ctz(mask));
                            mask &= mask - 1;
                            try B.recordEvent(self.ev[i].?, self.side[i].?);
                            try B.waitEvent(self.stream, self.ev[i].?);
                        }
                    },
                    .unfork => {},
                };
                B.graphDestroy(sg.exec);
                sg.* = .{}; // record it again next time
                self.rerecords += 1;
            }
        },
    }
    self.seg += 1;
}

/// VRAM -> host; waits for everything queued before it.
pub fn get(self: *Gpu, data: []f32, d: hal.DevPtr) !void {
    return self.getWithPinned(data, d, false);
}

pub fn getWithPinned(self: *Gpu, data: []f32, d: hal.DevPtr, pinned: bool) !void {
    try self.join(); // a download reads everything queued before it, sides included
    self.waiting = true;
    defer self.waiting = false;
    const t0 = now();
    defer self.busy_ns += now() - t0;
    if (try self.hand.get(self, data, d)) {
        self.trips += 1;
        if (prof.on or prof.segs) {
            try B.syncStream(self.cur); // the events after the flag
            prof.collect();
        }
        return;
    }
    try self.segEnd();
    // wait (polled, with its deadline) first: a copy into pageable memory would block
    // in the driver until the queued work is done, with no limit
    if (!pinned) try B.syncStream(self.cur);
    try B.download(std.mem.sliceAsBytes(data), d, self.cur);
    try B.syncStream(self.cur);
    self.trips += 1;
    if (prof.on or prof.segs) prof.collect();
}

pub fn launch(self: *Gpu, f: hal.Func, grid: [3]u32, block: [3]u32, smem: u32, params: []?*anyopaque) !void {
    const nb = self.next_no_barrier;
    self.next_no_barrier = false;
    self.launches += 1;
    if (prof.on) {
        if (!prof.primed) try self.spin();
        const r = prof.before(f, grid, self.cur);
        defer prof.after(r, self.cur);
        return B.launch(f, grid, block, smem, self.cur, params);
    }
    if (!self.graphs_on) {
        if (nb) B.noBarrier(self.cur);
        return B.launch(f, grid, block, smem, self.cur, params);
    }
    const ps = self.params.get(f) orelse return error.PtxParams;
    errdefer self.segAbort(); // a failed launch ends the capture or the buffered run
    if (self.mode == .direct) { // first launch of a segment
        if (self.seg_direct) return B.launch(f, grid, block, smem, self.cur, params); // a fork is open: no capture may start
        self.sig = 0xcbf29ce484222325;
        const have = self.seg < self.segs.items.len and self.segs.items[self.seg].exec != null;
        if (have) {
            self.mode = .buffering;
        } else if (B.captureBegin(self.stream)) {
            self.mode = .capturing;
        } else {
            if (nb) B.noBarrier(self.cur);
            return B.launch(f, grid, block, smem, self.cur, params);
        }
    }
    // signature: kernel, shape, overlap flag and every parameter in full
    var h = std.hash.Wyhash.init(self.sig);
    h.update(std.mem.asBytes(&f));
    h.update(std.mem.sliceAsBytes(&grid));
    h.update(std.mem.sliceAsBytes(&block));
    h.update(std.mem.asBytes(&smem));
    h.update(&.{@intFromBool(nb)});
    var pl: Pending = .{ .f = f, .grid = grid, .block = block, .smem = smem, .n = params.len, .vals = undefined, .stream = self.cur, .no_barrier = nb };
    record(&pl, &h, ps, params);
    self.sig = h.final();
    if (self.mode == .capturing) {
        if (nb) B.noBarrier(self.cur);
        return B.launch(f, grid, block, smem, self.cur, params);
    }
    try self.pend.append(self.gpa, pl);
}

/// Make both side streams and events, or fail before any work is queued (fork).
pub fn ensureFork(self: *Gpu) !void {
    if (self.side[0] != null) return;
    const s0 = B.createStream() orelse return error.NoStream;
    errdefer B.destroyStream(s0);
    const s1 = B.createStream() orelse return error.NoStream;
    errdefer B.destroyStream(s1);
    const e0 = B.createEvent() orelse return error.NoEvent;
    errdefer B.destroyEvent(e0);
    const e1 = B.createEvent() orelse return error.NoEvent;
    errdefer B.destroyEvent(e1);
    self.side = .{ s0, s1 };
    self.ev = .{ e0, e1 };
}

/// Mix a fork structure into the segment's signature: a graph replays only for the same.
pub fn tag(self: *Gpu, op: Op, i: u2) void {
    if (!self.graphs_on or self.mode == .direct) return;
    var h = std.hash.Wyhash.init(self.sig);
    h.update(std.mem.asBytes(&op));
    h.update(std.mem.asBytes(&i));
    self.sig = h.final();
}

/// Continue on side stream i after everything on the base queued so far. Only from the
/// base: two side chains are then independent of each other.
pub fn fork(self: *Gpu, i: u2) !void {
    if (!self.fork_on) return error.ForkOff;
    if (@import("builtin").is_test and gpu_zig.test_fork_fail == i) return error.ForkStream;
    if (i >= self.side.len) return error.ForkStream;
    if (self.cur != self.stream) return error.ForkNested;
    if (self.graphs_on and self.mode == .direct) self.seg_direct = true; // a graph would miss the launches before it
    try self.ensureFork();
    self.tag(.fork, i);
    if (self.mode == .buffering) {
        try self.pend.append(self.gpa, .{ .op = .fork, .slot = i, .stream = self.side[i] });
    } else {
        try B.recordEvent(self.ev[i].?, self.stream);
        try B.waitEvent(self.side[i].?, self.ev[i].?);
    }
    self.open |= @as(u2, 1) << @as(u1, @intCast(i));
    self.cur = self.side[i].?;
}

/// Back to the base stream, ordering nothing (join does).
pub fn unfork(self: *Gpu) void {
    if (self.cur == self.stream) return;
    self.cur = self.stream;
    self.tag(.unfork, 0);
}

/// Join every side stream opened since the base was last current into it; the base is
/// current again.
pub fn join(self: *Gpu) !void {
    const mask = self.open;
    self.open = 0;
    self.cur = self.stream;
    if (mask == 0) return;
    self.tag(.join, mask);
    if (self.mode == .buffering) return self.pend.append(self.gpa, .{ .op = .join, .slot = mask });
    var m = mask;
    while (m != 0) {
        const i: u2 = @intCast(@ctz(m));
        m &= m - 1;
        try B.recordEvent(self.ev[i].?, self.side[i].?);
        try B.waitEvent(self.stream, self.ev[i].?);
    }
}

/// Queue a 500 us spin so the launches after it queue up behind it (ZINC_GPU_PROF=1).
pub fn spin(self: *Gpu) !void {
    return self.spinNs(500_000);
}

/// Queue an ns-long spin (launches after it queue behind it: zn tune times them so).
pub fn spinNs(self: *Gpu, ns_: u64) !void {
    if (self.k_spin == null) self.k_spin = try self.func("k_spin");
    var ns = ns_;
    var p = [_]?*anyopaque{&ns};
    try B.launch(self.k_spin, .{ 1, 1, 1 }, .{ 32, 1, 1 }, 0, self.cur, &p);
    prof.primed = true;
}

/// Copy each parameter at its PTX size (zero-extended) and hash its size and bytes.
pub fn record(pl: *Pending, h: *std.hash.Wyhash, ps: Params, params: []?*anyopaque) void {
    std.debug.assert(params.len == ps.n);
    for (params, 0..) |p, i| {
        const sz = ps.size[i];
        const bytes: [*]const u8 = @ptrCast(p.?);
        pl.vals[i] = 0;
        @memcpy(std.mem.asBytes(&pl.vals[i])[0..sz], bytes[0..sz]);
        h.update(&.{sz});
        h.update(bytes[0..sz]);
    }
}
