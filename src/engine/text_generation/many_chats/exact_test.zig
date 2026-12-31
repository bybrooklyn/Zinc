//! ZINC_EXACT=1 (engine/text_generation/many_chats/exact.zig): what serve picks by measured times or free memory is fixed.
const std = @import("std");
const t = std.testing;
const exact = @import("exact.zig");
const engine = @import("../../models/qwen4/model.zig");
const xpf = @import("../../prompt_processing/experts/xpf.zig");

test "ZINC_EXACT=1 fixes what differs from run to run, and nothing without it" {
    const gpa = t.allocator;
    var ckpt = engine.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(engine.testdata.model);
    var model = try engine.Model.init(gpa, &ckpt, engine.testdata.config);
    defer model.deinit();
    defer exact.force = null;
    for ([_]bool{ false, true }) |on| {
        exact.force = on;
        var s = try engine.Session.init(gpa, &model, null);
        defer s.deinit();
        try t.expectEqual(on, s.longCopy() == null); // no long rounds
        try t.expectEqual(on, (xpf.Opts.fromEnv() orelse return error.SkipZigTest).cpu != null); // else a share by measured rates
        try t.expectEqual(on, @import("../../../server/api/formats/think_req.zig").seconds() == 0); // no cap by the measured rate
        try t.expectEqual(on, @import("../../prompt_processing/warm_prompt.zig").off()); // read ahead, or not yet, by idle time
        try t.expectEqual(on, engine.placement.Want.fromEnv(.{}).trunk == .q8); // else by free VRAM
    }
}
