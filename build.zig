const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{
        .default_target = .{ .cpu_model = .native },
    });
    // --release=safe is what it says: with a preferred mode alone it would give ReleaseFast too
    const optimize = if (b.graph.release_mode == .safe) .safe else b.standardOptimizeOption(.{
        .preferred_optimize_mode = .ReleaseFast, // parsers of outside bytes turn their checks on: @setRuntimeSafety(true)
    });
    const strip = b.option(bool, "strip", "Strip debug symbols and skip debug compression for faster local builds") orelse false;

    const oracle_flags: []const []const u8 = &.{
        "-std=c23", "-O2", "-Wall", "-Wextra", "-Werror", "-fno-fast-math", "-ffp-contract=off",
    };
    const native_flags: []const []const u8 = &.{
        "-std=c23", "-O3", "-Wall", "-Wextra", "-Werror", "-fno-fast-math", "-ffp-contract=off",
    };

    const debug_env = b.createModule(.{ .root_source_file = b.path("src/debug_env.zig") });
    const metal_sim = b.option(bool, "metal-sim", "x86-64 Linux: the Metal backend, its kernels run on the CPU by a simulator (docs/46-metal-simulator.md)") orelse false;
    const debug_opts = b.addOptions();
    debug_opts.addOption(bool, "metal_sim", metal_sim);
    debug_env.addOptions("build_opts", debug_opts);
    const lib = b.addModule("zinc", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = true,
    });
    lib.addImport("debug_env", debug_env);
    // the commit, for `zn bench model` records; "unknown" outside a git checkout
    const opts = b.addOptions();
    const commit = switch (b.runFallible(&.{ "git", "-C", b.root.toString(b.allocator) catch ".", "describe", "--always", "--dirty", "--abbrev=12" }, .{ .stderr_behavior = .ignore })) {
        .success => |s| std.mem.trim(u8, s, " \n"),
        else => "unknown",
    };
    opts.addOption([]const u8, "commit", commit);
    opts.addOption([]const u8, "version", @import("build.zig.zon").version); // `zn --version`
    lib.addOptions("build_info", opts);
    addEngine(b, lib, target, .{ .oracle = oracle_flags, .native = native_flags, .metal_sim = metal_sim });
    const uipack_tests = addUi(b, lib);
    if (b.graph.host.result.os.tag != .windows) uipack_tests.dependOn(&b.addRunArtifact(b.addTest(.{ // the runner's own part
        .name = "envsnap",
        .root_module = b.createModule(.{ .root_source_file = b.path("dev_tools/test_runner/envsnap.zig"), .target = b.graph.host, .link_libc = true }),
    })).step);

    const exe = b.addExecutable(.{
        .name = "zn",
        .win32_manifest = b.path("src/operating_systems/windows/zn.manifest"),
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .link_libc = true,
            .imports = &.{.{ .name = "zinc", .module = lib }},
        }),
    });
    // ELF: zlib-compress the debug sections (51 of 89 MB uncompressed); stack traces keep file:line
    if (target.result.os.tag == .linux and !strip) exe.compress_debug_sections = .zlib;
    b.installArtifact(exe);
    @import("dev_tools/build_capi.zig").add(b, target, optimize, lib, exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run zn").dependOn(&run_cmd.step);

    const preflight_cmd = b.addRunArtifact(exe);
    preflight_cmd.step.dependOn(b.getInstallStep());
    preflight_cmd.addArg("preflight");
    b.step("preflight", "Run M0 hardware preflight").dependOn(&preflight_cmd.step);

    const bench_cmd = b.addRunArtifact(exe);
    bench_cmd.step.dependOn(b.getInstallStep());
    bench_cmd.addArg("bench");
    b.step("bench", "Run M2 kernel benchmarks").dependOn(&bench_cmd.step);

    const lm_head_bench = b.addExecutable(.{
        .name = "bench-lm-head",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bench.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    named(b, lm_head_bench);
    b.step("bench-lm-head", "Time full and restricted BF16 output projections").dependOn(&b.addRunArtifact(lm_head_bench).step);

    const sampler_bench = b.addExecutable(.{
        .name = "bench-sampler",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bench.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    named(b, sampler_bench);
    b.step("bench-sampler", "Time a top_p=1 draw: full sort against the head path").dependOn(&b.addRunArtifact(sampler_bench).step);

    const indexer_bench = b.addExecutable(.{
        .name = "bench-indexer",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bench.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    named(b, indexer_bench);
    indexer_bench.root_module.addIncludePath(b.path("src"));
    indexer_bench.root_module.addCSourceFile(.{ .file = b.path("src/operating_systems/hw_probe.c"), .flags = native_flags }); // the pool pins threads
    const indexer_run = b.addRunArtifact(indexer_bench);
    indexer_run.addPassthruArgs();
    b.step("bench-indexer", "Time a prefill chunk's indexer selection, token by token and tiled").dependOn(&indexer_run.step);

    const ple_bench = b.addExecutable(.{
        .name = "bench-ple",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bench.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "debug_env", .module = debug_env }},
        }),
    });
    named(b, ple_bench);
    ple_bench.root_module.addIncludePath(b.path("src"));
    ple_bench.root_module.addCSourceFile(.{ .file = b.path("src/operating_systems/hw_probe.c"), .flags = native_flags });
    const ple_run = b.addRunArtifact(ple_bench);
    ple_run.addPassthruArgs();
    b.step("bench-ple", "Time a prefill chunk's PLE row gather on the real n-gram table, cold and read ahead").dependOn(&ple_run.step);

    const ple_stream = b.addExecutable(.{
        .name = "bench-ple-stream",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bench.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "debug_env", .module = debug_env }},
        }),
    });
    named(b, ple_stream);
    ple_stream.root_module.addIncludePath(b.path("src"));
    ple_stream.root_module.addCSourceFile(.{ .file = b.path("src/operating_systems/hw_probe.c"), .flags = native_flags });
    const ple_stream_run = b.addRunArtifact(ple_stream);
    ple_stream_run.addPassthruArgs();
    b.step("bench-ple-stream", "PLE row cache hit rate and gather times on a calibration token stream; extract vs checkpoint").dependOn(&ple_stream_run.step);

    const lowram = b.addExecutable(.{
        .name = "bench-lowram",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bench.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "debug_env", .module = debug_env }},
        }),
    });
    named(b, lowram);
    const lowram_run = b.addRunArtifact(lowram);
    lowram_run.addPassthruArgs();
    b.step("bench-lowram", "Synthetic low-RAM benches: PLE direct reads, expert tiers, resume, KV spill").dependOn(&lowram_run.step);

    const vram_hold = b.addExecutable(.{
        .name = "vram-hold",
        .root_module = b.createModule(.{
            .root_source_file = b.path("dev_tools/load_tests/vram_hold.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "zinc", .module = lib }},
        }),
    });
    const vram_hold_tests = b.addTest(.{ .root_module = vram_hold.root_module, .test_runner = .{ .path = b.path("dev_tools/test_runner/runner.zig"), .mode = .server } });
    _ = &vram_hold_tests;
    const vram_hold_run = b.addRunArtifact(vram_hold);
    vram_hold_run.addPassthruArgs();
    b.step("vram-hold", "Hold all but N MB of VRAM (deterministic pressure): zig build vram-hold -- <free_mb> [secs]").dependOn(&vram_hold_run.step);
    b.step("test-vram-hold", "The vram-hold tool's arithmetic tests (no GPU)").dependOn(&b.addRunArtifact(vram_hold_tests).step);

    const vram_frag = b.addExecutable(.{
        .name = "vram-frag",
        .root_module = b.createModule(.{
            .root_source_file = b.path("dev_tools/load_tests/vram_frag.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "zinc", .module = lib }},
        }),
    });
    const vram_frag_tests = b.addTest(.{ .root_module = vram_frag.root_module, .test_runner = .{ .path = b.path("dev_tools/test_runner/runner.zig"), .mode = .server } });
    _ = &vram_frag_tests;
    const vram_frag_run = b.addRunArtifact(vram_frag);
    vram_frag_run.addPassthruArgs();
    b.step("vram-frag", "Fragment VRAM into holes, then try a grow: zig build vram-frag -- [hole_mb] [grow_mb] [count]").dependOn(&vram_frag_run.step);
    b.step("test-vram-frag", "The vram-frag tool's arithmetic tests (no GPU)").dependOn(&b.addRunArtifact(vram_frag_tests).step);
    b.step("bench-vram-frag", "bench-vram-frag: run vram-frag (the GPU-visible alias)").dependOn(&vram_frag_run.step);

    const grammar_bench = b.addExecutable(.{
        .name = "bench-grammar",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bench.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "zinc", .module = lib }},
        }),
    });
    named(b, grammar_bench);
    const grammar_run = b.addRunArtifact(grammar_bench);
    grammar_run.addPassthruArgs();
    b.step("bench-grammar", "Time constraint masks on a real vocabulary and forced runs on the tiny model").dependOn(&grammar_run.step);

    const vision_bench = b.addExecutable(.{
        .name = "bench-vision",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bench.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "zinc", .module = lib }},
        }),
    });
    named(b, vision_bench);
    const vision_run = b.addRunArtifact(vision_bench);
    vision_run.addPassthruArgs();
    b.step("bench-vision", "Time the vision tower at real shapes on random weights (CPU, or --gpu)").dependOn(&vision_run.step);

    const expert_bits = b.addExecutable(.{
        .name = "expert-bits",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/expert_bits.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "zinc", .module = lib }},
        }),
    });
    b.step("expert-bits", "Build expert-bits: every expert's error at several sizes, on the card").dependOn(&b.addInstallArtifact(expert_bits, .{}).step);

    const pages_bench = b.addExecutable(.{
        .name = "bench-kv-pages",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bench.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "debug_env", .module = debug_env }},
        }),
    });
    named(b, pages_bench);
    pages_bench.root_module.addIncludePath(b.path("src"));
    pages_bench.root_module.addCSourceFile(.{ .file = b.path("src/operating_systems/hw_probe.c"), .flags = native_flags });
    const pages_run = b.addRunArtifact(pages_bench);
    pages_run.addPassthruArgs();
    b.step("bench-kv-pages", "Time attention over paged against contiguous KV").dependOn(&pages_run.step);

    const conv_bench = b.addExecutable(.{
        .name = "bench-conv",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bench.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "debug_env", .module = debug_env }},
        }),
    });
    named(b, conv_bench);
    conv_bench.root_module.addIncludePath(b.path("src"));
    const conv_run = b.addRunArtifact(conv_bench);
    conv_run.addPassthruArgs();
    b.step("bench-conv", "Restore time of saved conversations at 8K/32K/128K tokens (synthetic files)").dependOn(&conv_run.step);

    const gptq_bench = b.addExecutable(.{
        .name = "bench-gptq",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bench.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "debug_env", .module = debug_env }},
        }),
    });
    named(b, gptq_bench);
    gptq_bench.root_module.addIncludePath(b.path("src"));
    gptq_bench.root_module.addCSourceFile(.{ .file = b.path("src/operating_systems/hw_probe.c"), .flags = native_flags });
    b.step("bench-gptq", "Time GPTQ of synthetic experts at the real shapes").dependOn(&b.addRunArtifact(gptq_bench).step);

    const xq_bench = b.addExecutable(.{
        .name = "bench-xq",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bench.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "debug_env", .module = debug_env }},
        }),
    });
    named(b, xq_bench);
    xq_bench.root_module.addIncludePath(b.path("src"));
    xq_bench.root_module.addCSourceFile(.{ .file = b.path("src/operating_systems/hw_probe.c"), .flags = native_flags });
    b.step("bench-xq", "Format prototypes (LUT, zero points, g64, trellis) on synthetic experts").dependOn(&b.addRunArtifact(xq_bench).step);

    const weight_error_bench = b.addExecutable(.{
        .name = "bench-weight-error",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bench.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    named(b, weight_error_bench);
    const weight_error_run = b.addRunArtifact(weight_error_bench);
    if (b.option([]const u8, "weight-error-args", "Arguments for bench-weight-error, split on spaces")) |raw| {
        var it = std.mem.tokenizeScalar(u8, raw, ' ');
        while (it.next()) |arg| weight_error_run.addArg(arg);
    }
    b.step("bench-weight-error", "Relative weight error of int8, int4, NVFP4 and SQ4 on checkpoint matrices").dependOn(&weight_error_run.step);

    const filters = b.option([]const []const u8, "test-filter", "Run only tests whose names contain this") orelse &.{};
    // the vram tools' tests ride the unit tier too (same names, no GPU touched)
    const vram_h = b.createModule(.{ .root_source_file = b.path("dev_tools/load_tests/vram_hold.zig"), .target = target, .optimize = optimize, .link_libc = true, .imports = &.{.{ .name = "zinc", .module = lib }} });
    const vram_f = b.createModule(.{ .root_source_file = b.path("dev_tools/load_tests/vram_frag.zig"), .target = target, .optimize = optimize, .link_libc = true, .imports = &.{.{ .name = "zinc", .module = lib }} });
    const vram_tests = b.addTest(.{ .name = "vram-tools", .filters = filters, .test_runner = .{ .path = b.path("dev_tools/test_runner/runner.zig"), .mode = .server }, .root_module = b.createModule(.{
        .root_source_file = b.path("src/tests/whole_program/vram_tools_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "vram_hold", .module = vram_h },
            .{ .name = "vram_frag", .module = vram_f },
            .{ .name = "zinc", .module = lib },
        },
    }) });
    // tiers (dev_tools/test_runner/tiers.zig, docs/TESTING.md): one binary, the runner picks the tests
    const runner: std.Build.Step.Compile.TestRunner = .{ .path = b.path("dev_tools/test_runner/runner.zig"), .mode = .server };
    const tests = b.addTest(.{ .root_module = lib, .filters = filters, .test_runner = runner });
    // for a computer without Zig (dev_tools/other_computers/win-check-kit.sh)
    b.step("test-exe", "The unit tests as a program: zig-out/bin/zn-tests").dependOn(&b.addInstallArtifact(tests, .{ .dest_sub_path = if (target.result.os.tag == .windows) "zn-tests.exe" else "zn-tests" }).step);
    // some tests keep MiBs on the stack (as Linux's main thread allows); Windows reserves 1 MiB
    if (target.result.os.tag == .windows) {
        tests.stack_size = 64 << 20;
        tests.win32_manifest = b.path("src/operating_systems/windows/zn.manifest");
    }
    // the CLI against a spawned `zn serve` of the tiny model (needs the binary's path)
    const exe_path = b.addOptions();
    exe_path.addOptionPath("zn_exe", exe.getEmittedBin());
    const e2e = b.addTest(.{ .name = "e2e", .filters = filters, .test_runner = runner, .root_module = b.createModule(.{
        .root_source_file = b.path("src/tests/whole_program/e2e_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{ .{ .name = "zinc", .module = lib }, .{ .name = "zn_exe", .module = exe_path.createModule() }, .{ .name = "debug_env", .module = debug_env } },
    }) });
    // beside each other by default: the unit tier is one process otherwise, and one test at a time
    // on one core (a full run was ~20 minutes for ~4,200 tests); capped for memory (~0.7 GB a part)
    const parts = @max(1, b.option(usize, "test-parts", "Unit tests in so many processes beside each other, about 0.7 GB of memory each (default: CPU count, at most 6)") orelse @min(6, std.Thread.getCpuCount() catch 1));
    const T = Tests{ .b = b, .parts = parts, .lib = tests, .e2e = e2e, .ui = uipack_tests, .vram = &b.addRunArtifact(vram_tests).step, .report = b.addExecutable(.{
        .name = "test-report",
        .root_module = b.createModule(.{
            .root_source_file = b.path("dev_tools/test_runner/report.zig"),
            .target = b.graph.host,
            .link_libc = true,
            .imports = &.{.{ .name = "debug_env", .module = debug_env }},
        }),
    }) };
    T.tier("test", "Fast unit tier: no GPU, no spawned servers (docs/TESTING.md)", &.{"unit"}, false);
    T.tier("test-gpu", "GPU tier (ZINC_REQUIRE_GPU=1 turns its skips into failures)", &.{"gpu"}, false);
    T.tier("test-e2e", "End-to-end tier: forked serve, eval, shutdown", &.{"e2e"}, true);
    T.tier("test-all", "Every test: the push gate", &.{"all"}, true);

    // The matvec instances are generated from the descriptors (mv_gen.zig); the PTX steps
    // take the generated list as an input, and check-mvspec fails when it is stale.
    const mvspec = b.addExecutable(.{
        .name = "gen-mvspec",
        .root_module = b.createModule(.{
            .root_source_file = b.path("dev_tools/generated_code/gen_mv_spec.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseFast,
            .link_libc = true,
            .imports = &.{
                .{ .name = "mvspec", .module = b.createModule(.{ .root_source_file = b.path("src/gen_mv_spec.zig") }) },
            },
        }),
    });
    const mvspec_run = b.addRunArtifact(mvspec);
    b.step("gen-mvspec", "Generate src/engine/hardware/nvidia/kernels/mv_spec_instances.inc from the model descriptors").dependOn(&mvspec_run.step);
    const mvspec_check = b.addRunArtifact(mvspec);
    mvspec_check.addArg("--check");
    b.step("check-mvspec", "Fail if src/engine/hardware/nvidia/kernels/mv_spec_instances.inc is stale").dependOn(&mvspec_check.step);

    // The PTX is committed so building needs no CUDA toolkit; this regenerates it.
    const nvcc = b.addSystemCommand(&.{ b.graph.environ_map.get("NVCC") orelse "nvcc", "-ptx", "-arch=compute_75", "-O3" });
    nvcc.addFileArg(b.path("src/engine/hardware/nvidia/kernels/matvec.cu"));
    for (matvec_parts) |f| nvcc.addFileInput(b.path(b.fmt("src/engine/hardware/nvidia/kernels/matvec/{s}.cuh", .{f})));
    nvcc.addFileInput(b.path("src/engine/hardware/nvidia/kernels/mv_spec.cuh"));
    nvcc.addFileInput(b.path("src/engine/hardware/nvidia/kernels/mv_spec_instances.inc"));
    nvcc.addFileInput(b.path("src/engine/hardware/nvidia/kernels/mm_skinny.cuh"));
    nvcc.addFileInput(b.path("src/engine/hardware/nvidia/kernels/gdn_tree.cuh"));
    nvcc.addFileInput(b.path("src/engine/hardware/nvidia/kernels/dspine2.cuh"));
    nvcc.addFileInput(b.path("src/engine/hardware/nvidia/kernels/vision.cu"));
    nvcc.addFileInput(b.path("src/engine/hardware/nvidia/kernels/xexact.cuh"));
    nvcc.addFileInput(b.path("src/engine/hardware/nvidia/kernels/tcq4.cuh"));
    nvcc.addArgs(&.{ "-o", "src/engine/hardware/nvidia/kernels/matvec.ptx" });
    // compute_80 (Ampere+): int8 mma m16n8k32, cp.async; loaded beside matvec.ptx on cc >= 8.0
    const nvcc80 = b.addSystemCommand(&.{ b.graph.environ_map.get("NVCC") orelse "nvcc", "-ptx", "-arch=compute_80", "-O3" });
    nvcc80.addFileArg(b.path("src/engine/hardware/nvidia/kernels/matvec_sm80.cu"));
    for (matvec_sm80_parts) |f| nvcc80.addFileInput(b.path(b.fmt("src/engine/hardware/nvidia/kernels/matvec_sm80/{s}.cuh", .{f})));
    nvcc80.addFileInput(b.path("src/engine/hardware/nvidia/kernels/tcq4.cuh"));
    nvcc80.addFileInput(b.path("src/engine/hardware/nvidia/kernels/sm80.cuh"));
    nvcc80.addArgs(&.{ "-o", "src/engine/hardware/nvidia/kernels/matvec_sm80.ptx" });
    // compute_120 (Blackwell+): 256-bit streaming loads/stores, wider dynamic-smem TC/GDN/expert tiles; loaded on cc >= 12.0
    const nvcc120 = b.addSystemCommand(&.{ b.graph.environ_map.get("NVCC") orelse "nvcc", "-ptx", "-arch=compute_120", "-O3" });
    nvcc120.addFileArg(b.path("src/engine/hardware/nvidia/kernels/matvec_sm120.cu"));
    nvcc120.addArgs(&.{ "-o", "src/engine/hardware/nvidia/kernels/matvec_sm120.ptx" });
    // compute_61 (Pascal) and PTX ISA 6.4 for old drivers: CUDA 13 nvcc dropped sm_61, clang has it
    const env = b.graph.environ_map;
    const clang = b.addSystemCommand(&.{ env.get("CLANG") orelse "clang++", "-x", "cuda", "--cuda-device-only", "--cuda-gpu-arch=sm_61", "--cuda-feature=+ptx64", "-O3", "-S", "-Wno-unknown-cuda-version" });
    clang.addArg(b.fmt("--cuda-path={s}", .{env.get("CUDA_PATH") orelse "/opt/cuda"}));
    clang.addFileArg(b.path("src/engine/hardware/nvidia/kernels/matvec.cu"));
    for (matvec_parts) |f| clang.addFileInput(b.path(b.fmt("src/engine/hardware/nvidia/kernels/matvec/{s}.cuh", .{f})));
    clang.addFileInput(b.path("src/engine/hardware/nvidia/kernels/mv_spec.cuh"));
    clang.addFileInput(b.path("src/engine/hardware/nvidia/kernels/mv_spec_instances.inc"));
    clang.addFileInput(b.path("src/engine/hardware/nvidia/kernels/mm_skinny.cuh"));
    clang.addFileInput(b.path("src/engine/hardware/nvidia/kernels/gdn_tree.cuh"));
    clang.addFileInput(b.path("src/engine/hardware/nvidia/kernels/vision.cu"));
    clang.addFileInput(b.path("src/engine/hardware/nvidia/kernels/dspine2.cuh"));
    clang.addFileInput(b.path("src/engine/hardware/nvidia/kernels/xexact.cuh"));
    clang.addFileInput(b.path("src/engine/hardware/nvidia/kernels/tcq4.cuh"));
    clang.addArgs(&.{ "-o", "src/engine/hardware/nvidia/kernels/matvec_sm61.ptx" });
    // layers with tcq3r experts: a module of its own for sm_75 (nvcc) and sm_61 (clang)
    const nvcc_mix = b.addSystemCommand(&.{ env.get("NVCC") orelse "nvcc", "-ptx", "-arch=compute_75", "-O3" });
    const clang_mix = b.addSystemCommand(&.{ env.get("CLANG") orelse "clang++", "-x", "cuda", "--cuda-device-only", "--cuda-gpu-arch=sm_61", "--cuda-feature=+ptx64", "-O3", "-S", "-Wno-unknown-cuda-version" });
    clang_mix.addArg(b.fmt("--cuda-path={s}", .{env.get("CUDA_PATH") orelse "/opt/cuda"}));
    for ([_]*std.Build.Step.Run{ nvcc_mix, clang_mix }, [_][]const u8{ "matvec_mix", "matvec_mix_sm61" }) |c, out| {
        c.addFileArg(b.path("src/engine/hardware/nvidia/kernels/matvec_mix.cu"));
        c.addFileInput(b.path("src/engine/hardware/nvidia/kernels/tcq3r.cuh"));
        c.addFileInput(b.path("src/engine/hardware/nvidia/kernels/tcq4.cuh"));
        c.addArgs(&.{ "-o", b.fmt("src/engine/hardware/nvidia/kernels/{s}.ptx", .{out}) });
    }
    const nvcc_mix80 = b.addSystemCommand(&.{ env.get("NVCC") orelse "nvcc", "-ptx", "-arch=compute_80", "-O3" });
    nvcc_mix80.addFileArg(b.path("src/engine/hardware/nvidia/kernels/matvec_mix80.cu"));
    for ([_][]const u8{ "sm80.cuh", "tcq3r.cuh", "tcq4.cuh" }) |f| nvcc_mix80.addFileInput(b.path(b.fmt("src/engine/hardware/nvidia/kernels/{s}", .{f})));
    nvcc_mix80.addArgs(&.{ "-o", "src/engine/hardware/nvidia/kernels/matvec_mix80.ptx" });
    // wide layers (experts of several sizes): another module of the same two builds
    const nvcc_wide = b.addSystemCommand(&.{ env.get("NVCC") orelse "nvcc", "-ptx", "-arch=compute_75", "-O3" });
    const clang_wide = b.addSystemCommand(&.{ env.get("CLANG") orelse "clang++", "-x", "cuda", "--cuda-device-only", "--cuda-gpu-arch=sm_61", "--cuda-feature=+ptx64", "-O3", "-S", "-Wno-unknown-cuda-version" });
    clang_wide.addArg(b.fmt("--cuda-path={s}", .{env.get("CUDA_PATH") orelse "/opt/cuda"}));
    for ([_]*std.Build.Step.Run{ nvcc_wide, clang_wide }, [_][]const u8{ "matvec_wide", "matvec_wide_sm61" }) |c, out| {
        c.addFileArg(b.path("src/engine/hardware/nvidia/kernels/matvec_wide.cu"));
        for ([_][]const u8{ "matvec_mix.cu", "xexact.cuh", "tcq3r.cuh", "tcq4.cuh" }) |f| c.addFileInput(b.path(b.fmt("src/engine/hardware/nvidia/kernels/{s}", .{f})));
        c.addArgs(&.{ "-o", b.fmt("src/engine/hardware/nvidia/kernels/{s}.ptx", .{out}) });
    }
    const nvcc_wide80 = b.addSystemCommand(&.{ env.get("NVCC") orelse "nvcc", "-ptx", "-arch=compute_80", "-O3" });
    nvcc_wide80.addFileArg(b.path("src/engine/hardware/nvidia/kernels/matvec_wide80.cu"));
    for ([_][]const u8{ "matvec_mix80.cu", "sm80.cuh", "tcq3r.cuh", "tcq4.cuh" }) |f| nvcc_wide80.addFileInput(b.path(b.fmt("src/engine/hardware/nvidia/kernels/{s}", .{f})));
    nvcc_wide80.addArgs(&.{ "-o", "src/engine/hardware/nvidia/kernels/matvec_wide80.ptx" });
    // the quantizer's GEMM and rounding; no FMA: its sums match the CPU's bit for bit (quantization/fitting/gptq_gpu.zig)
    const nvccq = b.addSystemCommand(&.{ env.get("NVCC") orelse "nvcc", "-ptx", "-arch=compute_75", "-O3", "--fmad=false" });
    nvccq.addFileArg(b.path("src/engine/hardware/nvidia/kernels/gptq.cu"));
    for ([_][]const u8{ "gptq_tcq4.cuh", "gptq_tcq3r.cuh" }) |f| nvccq.addFileInput(b.path(b.fmt("src/engine/hardware/nvidia/kernels/{s}", .{f})));
    nvccq.addArgs(&.{ "-o", "src/engine/hardware/nvidia/kernels/gptq.ptx" });
    const ptx = b.step("ptx", "Rebuild src/engine/hardware/nvidia/kernels/matvec.ptx, matvec_sm80.ptx, matvec_sm120.ptx, matvec_mix.ptx, matvec_mix80.ptx, matvec_wide.ptx, matvec_wide80.ptx, gptq.ptx (nvcc; NVCC=path), matvec_sm61.ptx, matvec_mix_sm61.ptx and matvec_wide_sm61.ptx (clang++; CLANG, CUDA_PATH)");
    // at the end, what each was built from (kernels/ptx.sums): a test fails when one changes without the other
    const ptx_sums = b.addRunArtifact(b.addExecutable(.{
        .name = "ptx-sums",
        .root_module = b.createModule(.{
            .root_source_file = b.path("dev_tools/generated_code/ptx_sums.zig"),
            .target = b.graph.host,
            .imports = &.{.{ .name = "ptx_sums", .module = b.createModule(.{ .root_source_file = b.path("src/engine/hardware/nvidia/ptx_sums.zig") }) }},
        }),
    }));
    ptx_sums.has_side_effects = true;
    ptx.dependOn(&ptx_sums.step);
    // before that, pin each file's `.version` (engine/hardware/nvidia/ptx_pin.zig) and check it with ptxas for every arch it loads on
    const gen_steps = [_]*std.Build.Step{ &nvcc.step, &nvcc80.step, &nvcc120.step, &clang.step, &nvcc_mix.step, &nvcc_mix80.step, &clang_mix.step, &nvcc_wide.step, &clang_wide.step, &nvcc_wide80.step, &nvccq.step };
    for (@import("src/engine/hardware/nvidia/ptx_pin.zig").pins, gen_steps) |pn, gen| {
        const run = b.addSystemCommand(&.{ "sh", "dev_tools/generated_code/ptx_pin.sh", b.fmt("src/engine/hardware/nvidia/kernels/{s}", .{pn.file}), pn.isa });
        run.addArgs(pn.archs);
        if (env.get("NVCC")) |n| if (std.fs.path.dirname(n)) |d| run.setEnvironmentVariable("PTXAS", b.fmt("{s}/ptxas", .{d}));
        run.step.dependOn(gen);
        ptx_sums.step.dependOn(&run.step);
    }

    // The SPIR-V is committed too; this rebuilds it with glslc (shaderc; GLSLC=path).
    const spirv = b.step("spirv", "Rebuild src/engine/hardware/vulkan/kernels/spv/*.spv from src/engine/hardware/vulkan/kernels/*.comp (glslc)");
    for (@import("src/engine/hardware/vulkan/kernels.zig").list) |k| {
        for ([_]bool{ false, true }) |dot| {
            if (dot and !k.dot) continue;
            const c = b.addSystemCommand(&.{ env.get("GLSLC") orelse "glslc", "-fshader-stage=compute", "--target-env=vulkan1.2", "-O", "-Isrc/engine/hardware/vulkan/kernels" });
            c.addArg(b.fmt("-DK_{s}", .{k.name}));
            if (dot) c.addArg("-DDOT=1");
            c.addArgs(k.defs);
            c.addFileArg(b.path(b.fmt("src/engine/hardware/vulkan/kernels/{s}.comp", .{k.src})));
            for ([_][]const u8{ "common", "exact", "topk", "skinny", "quant", "packed", "f16codes", "trellis", "ds2" }) |h| c.addFileInput(b.path(b.fmt("src/engine/hardware/vulkan/kernels/{s}.glsl", .{h})));
            c.addArgs(&.{ "-o", b.fmt("src/engine/hardware/vulkan/kernels/spv/{s}{s}.spv", .{ k.name, if (dot) ".dot" else "" }) });
            spirv.dependOn(&c.step);
        }
    }

    @import("dev_tools/tune/build.zig").add(b);

    const check = b.step("check", "Compile the tests and the binary without running anything");
    check.dependOn(&tests.step);
    check.dependOn(&e2e.step);
    check.dependOn(&exe.step);
}

/// The test steps: each runs its tiers one after another (one heavy run at a time), then
/// prints the skips and the slowest tests (dev_tools/test_runner/report.zig).
const Tests = struct {
    b: *std.Build,
    parts: usize,
    lib: *std.Build.Step.Compile,
    e2e: *std.Build.Step.Compile,
    ui: *std.Build.Step,
    vram: *std.Build.Step,
    report: *std.Build.Step.Compile,

    fn tier(t: Tests, name: []const u8, desc: []const u8, tiers: []const []const u8, with_e2e: bool) void {
        const b = t.b;
        const rep = b.addRunArtifact(t.report);
        var prev: *std.Build.Step = t.ui;
        for (tiers) |x| {
            const all = std.mem.eql(u8, x, "all");
            if (t.parts == 1 or !(all or std.mem.eql(u8, x, "unit"))) {
                prev = t.run(name, t.lib, x, prev, rep, null);
                continue;
            }
            for (1..t.parts + 1) |k| rep.step.dependOn(t.run(name, t.lib, "unit", t.ui, rep, b.fmt("{d}/{d}", .{ k, t.parts })));
            if (all) for ([_][]const u8{ "gpu", "e2e" }) |y| { // one after another beside them: one user of the GPU at a time
                prev = t.run(name, t.lib, y, prev, rep, null);
            };
        }
        if (with_e2e) prev = t.run(name, t.e2e, "all", prev, rep, null);
        rep.step.dependOn(prev);
        b.step(name, desc).dependOn(&rep.step);
    }

    /// `c` for one tier after `after`. ZINC_PTX, ZINC_REQUIRE_GPU, ZINC_TEST_VRAM_MIB, ZINC_TEST_RUN,
    /// ZINC_METAL, ZINC_ISA, ZINC_KERN_LIST, ZINC_GPU and the ZINC_VK_* switches pass through (and key the cache);
    /// temp files go under the zig cache (on disk: /tmp may be a ramdisk).
    fn run(t: Tests, tier_name: []const u8, c: *std.Build.Step.Compile, x: []const u8, after: *std.Build.Step, rep: *std.Build.Step.Run, part: ?[]const u8) *std.Build.Step {
        const b = t.b;
        const r = b.addRunArtifact(c);
        r.setName(if (part) |p| b.fmt("test {s} ({s} {s})", .{ c.name, x, p }) else b.fmt("test {s} ({s})", .{ c.name, x }));
        r.step.dependOn(after);
        r.setEnvironmentVariable("ZINC_TEST_TIER", x);
        if (part) |p| r.setEnvironmentVariable("ZINC_TEST_PART", p);
        for ([_][]const u8{ "ZINC_PTX", "ZINC_REQUIRE_GPU", "ZINC_TEST_VRAM_MIB", "ZINC_TEST_RUN", "ZINC_METAL", "ZINC_SIM_ORDER", "ZINC_ISA", "ZINC_SME", "ZINC_KERN_LIST", "ZINC_GPU", "ZINC_VK_DEVICE", "ZINC_VK_VALIDATE", "ZINC_VK_NO_DOT", "ZINC_VK_NO_COOP", "ZINC_VK_NO_IMPORT", "ZINC_VK_EAGER", "ZINC_VK_TRACE", "ZINC_VK_PROF", "ZINC_VK_PROF_SKIP", "ZINC_VK_ISA" }) |k|
            if (b.graph.environ_map.get(k)) |v| r.setEnvironmentVariable(k, v);
        const root = b.root.toString(b.allocator) catch ".";
        const tmp = b.fmt("{s}/.zig-cache/tmp", .{if (root.len == 0) "." else root});
        std.Io.Dir.cwd().createDirPath(b.graph.io, tmp) catch |e| std.debug.panic("cannot create test TMPDIR {s}: {t}", .{ tmp, e });
        r.setEnvironmentVariable("TMPDIR", tmp);
        const of = if (part) |p| b.fmt("-{s}", .{p[0..std.mem.indexOfScalar(u8, p, '/').?]}) else "";
        const tsv = b.fmt("{s}/test-{s}-{s}-{s}{s}.tsv", .{ tmp, tier_name, c.name, x, of });
        r.setEnvironmentVariable("ZINC_TEST_REPORT", tsv);
        rep.addArg(tsv);
        return &r.step;
    }
};

const EngineFlags = struct { oracle: []const []const u8, native: []const []const u8, metal_sim: bool };

/// The engine's include path, system libraries and C and assembly files.
fn addEngine(b: *std.Build, lib: *std.Build.Module, target: std.Build.ResolvedTarget, flags: EngineFlags) void {
    // Mach-O has no export list here: the C files keep their symbols to themselves, so that
    // libzinc.dylib shows only zinc.h's (which are Zig's).
    var f = flags;
    const hide: []const []const u8 = if (target.result.os.tag == .macos) &.{"-fvisibility=hidden"} else &.{};
    f.oracle = std.mem.concat(b.allocator, []const u8, &.{ flags.oracle, hide }) catch @panic("OOM");
    f.native = std.mem.concat(b.allocator, []const u8, &.{ flags.native, hide }) catch @panic("OOM");
    lib.addIncludePath(b.path("src"));
    if (target.result.os.tag == .windows) {
        for ([_][]const u8{ "ws2_32", "kernel32", "advapi32", "userenv" }) |l| lib.linkSystemLibrary(l, .{});
    } else {
        lib.linkSystemLibrary("dl", .{});
        lib.linkSystemLibrary("m", .{});
        lib.linkSystemLibrary("pthread", .{});
    }

    lib.addCSourceFile(.{ .file = b.path("src/tests/correct_answers/gemv_bp2_oracle.c"), .flags = f.oracle });
    lib.addCSourceFile(.{ .file = b.path("src/tests/correct_answers/gemv_bp3_oracle.c"), .flags = f.oracle });
    lib.addCSourceFile(.{ .file = b.path("src/tests/correct_answers/gemv_q4_oracle.c"), .flags = f.oracle });
    lib.addCSourceFile(.{ .file = b.path("src/tests/correct_answers/gemv_q8_oracle.c"), .flags = f.oracle });
    lib.addCSourceFile(.{ .file = b.path("src/tests/correct_answers/gemv_tcq_oracle.c"), .flags = f.oracle });
    lib.addCSourceFile(.{ .file = b.path("src/tests/correct_answers/gemv_tcq4_oracle.c"), .flags = f.oracle });
    lib.addCSourceFile(.{ .file = b.path("src/tests/correct_answers/gemv_tcq3r_oracle.c"), .flags = f.oracle });
    lib.addCSourceFile(.{ .file = b.path("src/model_files/quantization/formats/quant_bp2.c"), .flags = f.oracle });
    lib.addCSourceFile(.{ .file = b.path("src/model_files/quantization/formats/quant_bp3.c"), .flags = f.oracle });
    lib.addCSourceFile(.{ .file = b.path("src/model_files/quantization/formats/quant_q4.c"), .flags = f.oracle });
    lib.addCSourceFile(.{ .file = b.path("src/model_files/quantization/formats/quant_trellis.c"), .flags = f.native });
    lib.addCSourceFile(.{ .file = b.path("src/model_files/quantization/formats/quant_tcq4.c"), .flags = f.native });
    lib.addCSourceFile(.{ .file = b.path("src/model_files/quantization/formats/quant_tcq3r.c"), .flags = f.native }); // AVX-512, else empty
    lib.addCSourceFile(.{ .file = b.path("src/engine/hardware/cpu/kernels/gemv_bp2_avx512.c"), .flags = f.native });
    lib.addCSourceFile(.{ .file = b.path("src/engine/hardware/cpu/kernels/gemv_bp3_avx512.c"), .flags = f.native });
    lib.addCSourceFile(.{ .file = b.path("src/engine/hardware/cpu/kernels/gemv_q4_avx512.c"), .flags = f.native });
    lib.addCSourceFile(.{ .file = b.path("src/engine/hardware/cpu/kernels/gemm_bpx_avx512.c"), .flags = f.native });
    lib.addCSourceFile(.{ .file = b.path("src/engine/hardware/cpu/kernels/gemv_q8_avx512.c"), .flags = f.native });
    lib.addCSourceFile(.{ .file = b.path("src/engine/hardware/cpu/kernels/gemv_tcq_avx512.c"), .flags = f.native });
    lib.addCSourceFile(.{ .file = b.path("src/engine/hardware/cpu/kernels/gemv_tcq4_avx512.c"), .flags = f.native });
    lib.addCSourceFile(.{ .file = b.path("src/engine/hardware/cpu/kernels/gemv_tcq3r.c"), .flags = f.native });
    lib.addCSourceFile(.{ .file = b.path("src/engine/hardware/cpu/kernels/gemv_tcq4_avx2.c"), .flags = f.native });
    lib.addCSourceFile(.{ .file = b.path("src/engine/hardware/cpu/kernels/gemv_split_avx512.c"), .flags = f.native });
    // AVX2 expert kernels (x86-64 v3): only functions that still run without AVX-512
    lib.addCSourceFile(.{ .file = b.path("src/engine/hardware/cpu/kernels/gemv_avx2.c"), .flags = f.native });
    lib.addCSourceFile(.{ .file = b.path("src/engine/hardware/cpu/kernels/gemm_avx2.c"), .flags = f.native });
    // aarch64 kernels (empty elsewhere); kern.zig picks one at run time
    for ([_][]const u8{ "gemv_neon.c", "gemv_neon_dot.c", "gemv_neon_i8mm.c", "trunk_neon.c", "trunk_sme.c" }) |n|
        lib.addCSourceFile(.{ .file = b.path(b.fmt("src/engine/hardware/cpu/kernels/{s}", .{n})), .flags = f.native });
    if (target.result.cpu.arch == .aarch64 and target.result.os.tag != .windows) lib.addAssemblyFile(b.path("src/engine/hardware/cpu/kernels/sme_dots.S"));
    lib.addCSourceFile(.{ .file = b.path("src/operating_systems/hw_probe.c"), .flags = f.native });
    lib.addCSourceFile(.{ .file = b.path("src/operating_systems/zn_log.c"), .flags = f.native });
    lib.addCSourceFile(.{ .file = b.path("src/operating_systems/mac/mac_mem.c"), .flags = f.native });
    lib.addCSourceFile(.{ .file = b.path("src/engine/hardware/nvidia/cuda_hal.c"), .flags = f.native });
    lib.addCSourceFile(.{ .file = b.path("src/engine/hardware/amd/hip_hal.c"), .flags = f.native });
    lib.addCSourceFile(.{ .file = b.path("src/engine/hardware/intel_hal.c"), .flags = f.native });
    lib.addCSourceFile(.{ .file = b.path("src/engine/hardware/apple/metal_hal.c"), .flags = f.native }); // empty off Apple
    lib.addCSourceFile(.{ .file = b.path("src/engine/hardware/apple/ane_hal.c"), .flags = f.native }); // empty off Apple
    lib.addCSourceFile(.{ .file = b.path("src/engine/hardware/vulkan/driver/vulkan_hal.c"), .flags = f.native }); // empty on Apple
    if (f.metal_sim) addMetalSim(b, lib);
    // Wuffs PNG/JPEG/WebP decoder (vendored): its own flags, not -Werror
    lib.addCSourceFile(.{ .file = b.path("src/third_party/wuffs_image.c"), .flags = std.mem.concat(b.allocator, []const u8, &.{ &.{ "-std=c99", "-O2" }, hide }) catch @panic("OOM") });
    if (target.result.cpu.arch == .x86_64 and target.result.os.tag != .windows) { // SysV asm
        lib.addAssemblyFile(b.path("src/engine/hardware/cpu/kernels/gemv_bp2_zen5.S"));
        lib.addAssemblyFile(b.path("src/engine/hardware/cpu/kernels/gemv_bp3_zen5.S"));
        lib.addAssemblyFile(b.path("src/engine/hardware/cpu/kernels/gemv_q4_zen5.S"));
        lib.addAssemblyFile(b.path("src/engine/hardware/cpu/kernels/gemm_zen5.S"));
    }
}

/// -Dmetal-sim: metal_hal.c's calls answered by src/engine/hardware/apple/metal/sim, with every .metal kernel
/// compiled as C++ (gen.zig).
fn addMetalSim(b: *std.Build, lib: *std.Build.Module) void {
    const run = b.addRunArtifact(b.addExecutable(.{
        .name = "metal-sim-gen",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/engine/hardware/apple/metal/sim/gen.zig"), .target = b.graph.host }),
    }));
    run.addDirectoryArg(b.path("src/engine/hardware/apple"));
    run.has_side_effects = true; // (it reads the .metal files metal.zig names)
    const flags: []const []const u8 = &.{
        "-std=c++17",           "-O2",                   "-fno-fast-math",       "-ffp-contract=off", "-fno-exceptions",
        "-fno-rtti",            "-Wall",                 "-Wextra",              "-Werror",           "-Wno-unknown-attributes",
        "-Wno-unknown-pragmas", "-Wno-unused-parameter", "-Wno-unused-function",
    };
    lib.addIncludePath(b.path("src/engine/hardware/apple/metal/sim"));
    lib.addCSourceFile(.{ .file = run.addOutputFileArg("kernels.cpp"), .flags = flags, .language = .cpp });
    lib.addCSourceFile(.{ .file = b.path("src/engine/hardware/apple/metal/sim/metal_sim.cpp"), .flags = flags });
}

const UiMode = enum { auto, on, off };

/// Tells src/bench.zig which of the programs it starts this one is.
fn named(b: *std.Build, exe: *std.Build.Step.Compile) void {
    const o = b.addOptions();
    o.addOption([]const u8, "name", exe.name);
    exe.root_module.addOptions("program", o);
}

/// Embeds the chat UI bundle in build/ui (dev_tools/web_page/get-ui.sh) as the module "ui_bundle";
/// returns the packer's tests.
fn addUi(b: *std.Build, lib: *std.Build.Module) *std.Build.Step {
    const mode = b.option(UiMode, "ui", "Embed the chat UI from build/ui: auto (if built), on (build it; needs bun), off") orelse .auto;
    const pack = b.addExecutable(.{
        .name = "uipack",
        .root_module = b.createModule(.{
            .root_source_file = b.path("dev_tools/web_page/uipack.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
            .imports = &.{.{ .name = "static_ui", .module = b.createModule(.{ .root_source_file = b.path("src/server/web_page/static_ui.zig") }) }},
        }),
    });
    lib.addImport("ui_test_bundle", b.createModule(.{ .root_source_file = packUi(b, pack, b.path("src/tests/testdata/ui"), null) }));

    // probed from the cwd (zig build runs at the repo root); removing the bundle reconfigures,
    // and without one every build reconfigures until it appears
    const built = if (std.Io.Dir.cwd().access(b.graph.io, "build/ui/index.html", .{})) |_| true else |_| false;
    if (built) b.dependOnFileMetadata(b.path("build/ui/index.html")) else b.graph.poisonCache();
    const bundle = switch (mode) {
        .off => null,
        .auto => if (built) packUi(b, pack, b.path("build/ui"), null) else null,
        .on => blk: {
            const get = b.addSystemCommand(&.{ "bash", "dev_tools/web_page/get-ui.sh", "build/ui" });
            get.has_side_effects = true; // it returns at once when build/ui matches its pinned commit
            break :blk packUi(b, pack, b.path("build/ui"), &get.step);
        },
    };
    if (bundle == null and mode != .off and b.graph.release_mode != .off)
        std.debug.print("warning: no web UI embedded: zn serve will show its fallback page; build with -Dui=on (needs bun)\n", .{});
    const stub = b.addWriteFiles().add("bundle.zig", "pub const files = .{};\n");
    lib.addImport("ui_bundle", b.createModule(.{ .root_source_file = bundle orelse stub }));

    return &b.addRunArtifact(b.addTest(.{ .root_module = pack.root_module })).step;
}

fn packUi(b: *std.Build, pack: *std.Build.Step.Compile, dir: std.Build.LazyPath, after: ?*std.Build.Step) std.Build.LazyPath {
    const run = b.addRunArtifact(pack);
    if (after) |s| run.step.dependOn(s);
    run.addDirectoryArg2(dir, .{ .make_absolute = true });
    const out = run.addOutputDirectoryArg("ui");
    _ = run.addDepFileOutputArg("ui.d");
    return out.path(b, "bundle.zig");
}

/// The files that matvec.cu is made of.
const matvec_parts = [_][]const u8{ "multiply", "trunk_step", "int8_multiply", "gdn_chunk", "expert_routing", "joined_steps", "hyper_connections", "shared_expert", "gdn_step", "prompt_multiply", "attention_step", "attention_rounds", "expert_inputs", "streamed_experts", "prompt_attention", "dflash", "round_routing" };

/// The files that matvec_sm80.cu is made of.
const matvec_sm80_parts = [_][]const u8{ "q4_multiply", "q6_multiply", "hyper_connections", "bf16_multiply", "prompt_attention", "streamed_experts", "gdn_chunk" };
