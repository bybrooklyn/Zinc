//! Which tier each test belongs to, by its full name ("engine.hardware.gpu_test.test.…"): a prefix
//! (a file) or a substring (one test). unit: `zig build test`; all: every test.
//! The gpu list is what a full run on a GPU machine saw touch the GPU (the report flags
//! a unit-tier test that tries, and the unit tier hides the GPU from it).
const std = @import("std");

pub const Tier = enum { unit, gpu, e2e, all };

/// Unit tests all the same, though a word of the lists below is in their titles.
const unit = [_][]const u8{
    "app.setup.wizard", "app.mcp_server.", "app.acp_server.", "server.access.http_limits_test.", "agent_tools.document_search.rag", "agent_tools.files.files_test.", "agent_tools.loop_parallel_test.test.parallel round",
};

/// Processes: forked servers, signals, sandboxes (bwrap; "in the sandbox": the eval
/// judges), MCP servers over stdio.
const e2e = [_][]const u8{
    "app.commands.server.serve_stop_test.", "app.commands.server.serve_conv_test.",    "app.commands.server.serve_prefix_test.", "operating_systems.shutdown_test.",
    "operating_systems.resid_test.",        "operating_systems.child.",                "agent_tools.sandbox.sandbox_test.",      "app.commands.eval.sandbox.",
    "app.commands.eval.coding.",            "agent_tools.mcp.mcp_test.test.mcp stdio", "run_code",                               "in the sandbox",
};

const gpu = [_][]const u8{
    // every test in these files
    "engine.text_generation.many_chats.batch_dev_test.",
    "model_files.quantization.fitting.gptq_grid_test.test.gptq grid:",
    "engine.text_generation.many_chats.batch_pp_test.",
    "engine.experts.choosing.defer_round_test.",
    "engine.experts.choosing.defer_test.",
    "engine.text_generation.one_step.handoff_test.",
    "engine.engram.ple_gpu_test.",
    "engine.engram.ple_vram_test.",
    "engine.attention.sparse.pf_attn_test.",
    "engine.prompt_processing.pf_marks_test.test.restart points inside a chunk, GPU",
    "engine.prompt_processing.prefill_vram_test.",
    "engine.prompt_processing.experts.pf_xcache_test.",
    "engine.prompt_processing.prefill_dev.",
    "engine.prompt_processing.ttft_test.",
    "engine.speculative_decoding.checking.verify_test.",
    "engine.speculative_decoding.checking.verify_drafters_test.",
    "engine.vision.vision_gpu_test.",
    "engine.experts.vram_cache.xadapt_test.",
    "engine.experts.vram_cache.xrot_test.",
    "engine.experts.vram_cache.xslab_test.",
    "engine.text_generation.many_chats.defer_sched_test.",
    "engine.text_generation.many_chats.vram_own_test.",
    "engine.experts.vram_cache.vram_share_test.",
    "engine.hardware.gpu_test.",
    "engine.hardware.gpu_attention_test.",
    "engine.hardware.gpu_autotune_test.",
    "engine.hardware.gpu_fork_test.",
    "engine.hardware.gpu_host_rows_test.",
    "engine.hardware.gpu_linear_attention_test.",
    "engine.hardware.gpu_linear_attention_joined_test.",
    "engine.hardware.gpu_memory_test.",
    "engine.hardware.gpu_prompt_multiply_test.",
    "engine.hardware.gpu_routing_test.",
    "engine.hardware.mlp_fork_test.",
    "engine.attention.sparse.attn_dev_test.",
    "engine.attention.sparse.attn_dev_codecs_test.",
    "engine.attention.sparse.attn_dev_rounds_test.",
    "engine.text_generation.one_step.determinism_test.",
    "engine.text_generation.one_step.repeat_test.",
    "engine.experts.vram_cache.xcache_test.",
    "the VRAM cache runs tcq3r",
    "the VRAM cache runs wide layers",
    "decodes on the GPU's cache",
    "expert kernels by format",
    "engine.experts.loading.file.xhost_test.",
    "engine.prompt_processing.experts.xpf_test.",
    "engine.prompt_processing.experts.xpf_cost_test.",
    "engine.prompt_processing.experts.xpf_resident_test.",
    "engine.prompt_processing.experts.xpf_wide_test.",
    "engine.hardware.nvidia.q8g_test.",
    "engine.hardware.hal_test.",
    "engine.hardware.amd.hip_test.",
    "engine.hardware.nvidia.skinny_test.",
    "engine.speculative_decoding.drafters.dspine2_test.",
    "engine.speculative_decoding.checking.round_x_test.",
    "engine.models.qwen4.chain_test.",
    "engine.experts.loading.mac.xwrap_test.",
    "engine.experts.choosing.xroute_test.",
    "engine.experts.choosing.xround_test.",
    "engine.split_test.",
    "engine.hardware.apple.trunk_wrap.",
    "engine.speculative_decoding.copying.needle_test.",
    "engine.attention.sparse.pf_sel_test.",
    "engine.experts.choosing.route_test.",
    "engine.memory_planner.mem_gpu_test.",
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
    "engine.hardware.nvidia.fused_q_test.",
    "engine.models.qwen4.parity_gpu_test.",
    "engine.models.qwen4.parity_experts_gpu_test.",
    "engine.hardware.nvidia.q6_kernel_test.",
    "engine.hardware.nvidia.q6_dispatch_test.",
    "q4q: weights with -8",
    "q6q: weights with -32",
    "q6q: a mixed trunk",
    "q6q: a layer run",
    "q6q: an unpack scratch",
    "engine.hardware.vulkan.vulkan.",
    "app.commands.checks.gpu_opt.test.item 3",
    "app.commands.checks.gpu_opt.test.gpu auto: a failed weight upload",
    "app.commands.checks.gpu_opt.test.gpu auto: a default 4-bit trunk",
    "app.commands.checks.gpu_opt.test.offload group: a failed group upload",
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
    try eql("in the sandbox", stray("app.commands.chat.chat.x.test.x: files in the sandbox", "").?);
    try eql("device", stray("server.x.test.x: a device is named", "a\nb\n").?);
    for ([_][2][]const u8{
        .{ "server.x.test.x: a device is named", "a\r\nserver.x.test.x: a device is named\r\n" }, // listed
        .{ "engine.hardware.amd.hip_test.test.x on the GPU", "" }, // by its file
        .{ "agent_tools.document_search.rag.test.rag rejects device names", "" }, // a unit test whatever its title says
        .{ "app.commands.chat.chat.x.test.x: plain", "" },
    }) |c| try std.testing.expect(stray(c[0], c[1]) == null);
    try std.testing.expectEqual(Tier.unit, of("agent_tools.document_search.rag.test.rag rejects device names"));
}
