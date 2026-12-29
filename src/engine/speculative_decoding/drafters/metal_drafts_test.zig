//! Drafts of the MTP head on the processor, checked on the GPU of a Mac (or -Dmetal-sim) that computes a part of
//! the experts where they lie: the words of plain steps, and the depth rule sees what a round routed to.
const std = @import("std");
const testing = std.testing;
const hal = @import("../../hardware/hal.zig");
const Gpu = @import("../../hardware/gpu.zig").Gpu;
const Dev = @import("../../text_generation/one_step/devstep.zig").Dev;
const offload = @import("../../experts/loading/offload.zig");
const session_zig = @import("../../chats/session.zig");
const spec = @import("../spec.zig");
const gdn_round = @import("../../attention/linear/gdn_round.zig");
const verify_dev = @import("../checking/verify_dev.zig");
const xtier = @import("../../experts/loading/small_ram/xtier.zig");
const xwrap = @import("../../experts/loading/mac/xwrap.zig");
const xgpu = @import("../../experts/loading/mac/xgpu.zig");
const drafts = @import("metal_drafts.zig");
const stop = @import("../../experts/loading/mac/xgpu_stop_test.zig");

test "Metal: drafts from the processor, checked by rounds on the GPU, give the words of plain steps" {
    if (comptime !hal.metal) return error.SkipZigTest;
    defer drafts.on_test = null;
    defer xgpu.on_test = null;
    // the switch is off by itself, and means nothing without the experts on the GPU
    xgpu.on_test = true;
    try testing.expect(!drafts.asked() and !verify_dev.metal_rounds);
    drafts.on_test = true;
    try testing.expect(drafts.asked());
    xgpu.on_test = false;
    try testing.expect(!drafts.asked());
    const gpa = testing.allocator;
    gdn_round.snap = true; // (the small model's heads have no kernel for the other way)
    defer gdn_round.snap = null;
    xgpu.on_test = true;
    xgpu.map_first = false;
    defer xgpu.map_first = true;
    xwrap.room_test = 0;
    defer xwrap.room_test = null;
    if (comptime stop.sim) stop.zinc_sim_async(true); // (the GPU ahead of the CPU, as on a Mac)
    defer if (comptime stop.sim) stop.zinc_sim_async(false);
    var s: stop.Filed = undefined;
    try s.init();
    defer s.deinit();
    const m = &s.f.model;
    const gpu = Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    _ = try offload.upload(gpu, m, .{ .reserve = 0 });
    const d = try Dev.init(gpa, gpu, m);
    defer d.deinit();
    xtier.current = s.f.t;
    defer xtier.current = null;
    defer if (d.xs) |x| {
        x.deinit();
        d.xs = null;
    };
    var mtp: session_zig.TinyMtp = undefined;
    try mtp.init(gpa, m);
    defer mtp.deinit(gpa);
    const prompt = [_]u32{ 11, 22, 33, 44, 55 };
    const words = 60;
    var plain = try onGpu(m, gpu, d);
    defer plain.deinit();
    const want = try plain.generate(gpa, &prompt, words, null, .{});
    defer gpa.free(want);
    defer drafts.close();
    for ([_]bool{ false, true }) |on| {
        drafts.on_test = on;
        if (on) drafts.open() else drafts.close();
        // (right every other round, wrong from the second draft else: rounds are kept whole and cut back)
        var o: session_zig.OracleMtp = .{ .inner = mtp.drafter.drafter(), .continuation = want, .prompt_len = prompt.len, .vocab = @intCast(m.cfg.vocab_size) };
        var ses = try onGpu(m, gpu, d);
        defer ses.deinit();
        try testing.expectEqual(if (on) @as(?*xtier.Tiers, s.f.t) else null, drafts.tier(&ses.st));
        ses.speculative = .{ .drafter = o.drafter(), .max_draft = drafts.most, .adapt = true, .prior = &spec.mtp_prior };
        const ran = d.xs.?.layers_run;
        const got = try ses.generate(gpa, &prompt, words, null, .{});
        defer gpa.free(got);
        try testing.expectEqualSlices(u32, want, got);
        try testing.expectEqualSlices(u32, plain.history.items, ses.history.items);
        try testing.expectEqual(ses.history.items.len - 1, mtp.drafter.entries());
        try testing.expect(d.xs.?.layers_run > ran);
        if (!on) continue;
        // the rule timed rounds of several rows, and was told which experts they took
        try testing.expect(ses.spec_stats.accepted > 0 and ses.spec_depth.ran[2] + ses.spec_depth.ran[3] > 0);
        try testing.expect(ses.spec_sel.?.recall.rows > words / 2);
        var several: usize = 0; // sizes of several rows that ran more than once (a size's first round is not counted)
        for (1..drafts.most + 2) |rows| if (ses.spec_depth.ran[rows] > 1) {
            try testing.expect(ses.spec_depth.dist[rows] >= 0);
            several += @intFromBool(rows > 1);
        };
        try testing.expect(several > 0);
        try testing.expect(d.xs.?.log == null); // (a log lives for a round)
    }
    try testing.expect(!gpu.failed);
}

fn onGpu(m: *const @import("../../models/qwen4/model.zig").Model, gpu: *Gpu, d: *Dev) !session_zig.Session {
    var s = try session_zig.Session.init(testing.allocator, m, null);
    s.st.gpu = gpu;
    s.st.dev = d;
    s.st.trunk = d;
    return s;
}
