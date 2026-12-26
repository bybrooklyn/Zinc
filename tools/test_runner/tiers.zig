//! Which tier each test belongs to, by its full name ("engine.gpu_test.test.…"): a prefix
//! (a file) or a substring (one test). unit: `zig build test`; all: every test.
//! The gpu list is what a full run on a GPU machine saw touch the GPU (the report flags
//! a unit-tier test that tries, and the unit tier hides the GPU from it).
const std = @import("std");

pub const Tier = enum { unit, gpu, e2e, all };

/// Why a unit test that asked for the GPU was skipped: it belongs in the gpu list (report.zig fails on it).
pub const hidden = "gpu: hidden in the unit tier";

/// Unit tests all the same, though a word of the lists below is in their titles.
const unit = [_][]const u8{
    "cli.wizard.", "cli.mcp_server.", "server.http_limits_test.", "tools.rag.", "tools.files_test.", "tools.loop_test.test.parallel round",
};

/// Processes: forked servers, signals, sandboxes (bwrap; "in the sandbox": the eval
/// judges), MCP servers over stdio.
const e2e = [_][]const u8{
    "cli.serve_stop_test.", "cli.serve_conv_test.",          "cli.serve_prefix_test.", "sys.shutdown_test.",
    "sys.resid_test.",      "sys.child.",                    "tools.sandbox_test.",    "eval.sandbox.",
    "eval.coding.",         "tools.mcp_test.test.mcp stdio", "run_code",               "in the sandbox",
};

const gpu = [_][]const u8{
    // every test in these files
    "engine.batch_dev_test.",
    "engine.batch_pp_test.",
    "engine.defer_round_test.",
    "engine.defer_test.",
    "engine.handoff_test.",
    "engine.ple_gpu_test.",
    "engine.ple_vram_test.",
    "engine.pf_attn_test.",
    "engine.pf_marks_test.test.restart points inside a chunk, GPU",
    "engine.prefill_vram_test.",
    "engine.pf_xcache_test.",
    "engine.prefill_dev.",
    "engine.ttft_test.",
    "engine.verify_test.",
    "engine.vision_gpu_test.",
    "engine.xadapt_test.",
    "engine.xrot_test.",
    "engine.xslab_test.",
    "gpu.kernels.",
    "server.defer_sched_test.",
    "server.vram_own_test.",
    "engine.vram_share_test.",
    "engine.gpu_test.",
    "engine.head2.",
    "engine.trunk_file.",
    "engine.mlp_fork_test.",
    "engine.attn_dev_test.",
    "engine.determinism_test.",
    "engine.repeat_test.",
    "engine.xcache_test.",
    "the VRAM cache runs tcq3r",
    "decodes on the GPU's cache",
    "expert kernels by format",
    "engine.xhost_test.",
    "engine.xpf_test.",
    "engine.q8g_test.",
    "gpu.hal.test.",
    "gpu.hip_test.",
    "engine.skinny_test.",
    "engine.dspine2_test.",
    "engine.round_x_test.",
    "engine.chain_test.",
    "engine.xroute_test.",
    "engine.xround_test.",
    "engine.split_test.",
    "engine.needle_test.",
    "engine.pf_sel_test.",
    "engine.route_test.",
    "mem.mem_gpu_test.",
    // and these tests in mixed files
    "ZINC_PTX=61 loads",
    "on the GPU",
    "an injected GPU fault",
    "VRAM pressure at admission",
    "ZINC_KV_VRAM_ONLY refuses",
    "concurrent streams under VRAM pressure",
    "GPU trunk",
    "fused multi-row GDN",
    "device",
    "drafts kept and cut per request",
    "VRAM slot",
    "specialized matvecs match",
    "prefill matches step-by-step",
    "q8r64 entries give the logits",
    "bitplane head experts",
    "unplanned plan (no room)",
    "PTX twin",
    "engine.fused_q_test.",
    "engine.parity_gpu_test.",
    "engine.q6_kernel_test.",
    "engine.q6_dispatch_test.",
    "q4q: weights with -8",
    "q4q: ZINC_TRUNK_Q4_KEEP",
    "q6q: weights with -32",
    "q6q: a mixed trunk",
    "q6q: a layer run",
    "q6q: an unpack scratch",
    "gpu.vulkan.",
    "cli.gpu_opt.test.item 3",
    "cli.gpu_opt.test.gpu auto: a failed weight upload",
    "cli.gpu_opt.test.gpu auto: a default 4-bit trunk",
    "cli.gpu_opt.test.offload group: a failed group upload",
    "gate --prefill sets st.trunk",
    // the fake-card hold test inits the backend; the tools' pure tests stay unit
    "the hold loop drives a fake card",
};

/// The tests that a word in their title takes out of the unit tier, by full name, one a line. A
/// word can stand in a title by chance, and then `zig build test` leaves the test out and says
/// nothing (24 December: seven of them, one about who may use the tools without a key).
const by_title = @embedFile("by_title.txt");

pub fn of(name: []const u8) Tier {
    for (unit) |p| if (std.mem.startsWith(u8, name, p)) return .unit;
    for (e2e) |p| if (std.mem.find(u8, name, p) != null) return .e2e;
    for (gpu) |p| if (std.mem.find(u8, name, p) != null) return .gpu;
    return .unit;
}

/// The word that moves this test, when it is only in its title and the test is not in by_title.txt.
pub fn stray(name: []const u8, listed: []const u8) ?[]const u8 {
    const title = (std.mem.find(u8, name, ".test.") orelse return null) + ".test.".len;
    var word: ?[]const u8 = null;
    const list: []const []const u8 = switch (of(name)) {
        .e2e => &e2e,
        .gpu => &gpu,
        else => return null,
    };
    for (list) |p| if (std.mem.find(u8, name, p)) |at| {
        if (at < title) return null; // its file says so
        word = word orelse p;
    };
    var it = std.mem.tokenizeAny(u8, listed, "\r\n");
    while (it.next()) |l| if (std.mem.eql(u8, l, name)) return null;
    return word;
}

pub fn strayHere(name: []const u8) ?[]const u8 {
    return stray(name, by_title);
}

test "tiers: a word in a title moves no test unseen" {
    const eql = std.testing.expectEqualStrings;
    try eql("in the sandbox", stray("cli.chat.x.test.x: files in the sandbox", "").?);
    try eql("device", stray("server.x.test.x: a device is named", "a\nb\n").?);
    for ([_][2][]const u8{
        .{ "server.x.test.x: a device is named", "a\r\nserver.x.test.x: a device is named\r\n" }, // listed
        .{ "gpu.kernels.test.x on the GPU", "" }, // by its file
        .{ "tools.rag.test.rag rejects device names", "" }, // a unit test whatever its title says
        .{ "cli.chat.x.test.x: plain", "" },
    }) |c| try std.testing.expect(stray(c[0], c[1]) == null);
    try std.testing.expectEqual(Tier.unit, of("tools.rag.test.rag rejects device names"));
}
