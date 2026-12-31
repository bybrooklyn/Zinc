//! `zn doctor [--model DIR] [--experts FILE] [--deep]`: checks the machine and the files,
//! says how to fix each problem, exits 2 when something blocks running.
const std = @import("std");
const theme = @import("../terminal_chat/screen/theme.zig");
const libc = @import("../../operating_systems/pc.zig").c;
const builtin = @import("builtin");
const chk = @import("doctor_check.zig");
const fsinfo = @import("fsinfo.zig");
const preflight = @import("preflight.zig");
const config = @import("../../config.zig");
const wizard = @import("wizard.zig");
const setup = @import("setup.zig");
const pull = @import("../commands/download/pull.zig");
const former = @import("../commands/make_models/former.zig");
const load = @import("../commands/server/load.zig");
const mount = @import("../../model_files/packages/mount.zig");
const zir = @import("../../model_files/packages/zir.zig");
const engine = @import("../../engine/models/qwen4/model.zig");
const ecfg = @import("../../engine/models/qwen4/config.zig");
const bpx = @import("../../engine/experts/loading/bpx.zig");
const sandbox = @import("../../agent_tools/sandbox/sandbox.zig");
const dg = @import("doctor_gpu.zig");
const vkf = @import("../../engine/hardware/vulkan/vk_facts.zig");
const help = @import("gpu_help.zig");
const monoNs = @import("../../operating_systems/os.zig").monoNs;
const watch = @import("../../engine/hardware/init_watch.zig");

const GiB = 1 << 30;
const mac = @import("../../operating_systems/os.zig").darwin;

fn gib(b: u64) f64 {
    return @as(f64, @floatFromInt(b)) / GiB;
}

pub const Report = struct {
    out: *std.Io.Writer,
    color: bool,
    all: bool = false, // --verbose: also what is not in use
    instead: []const u8 = "", // a provider's model that answers in zinc: its own is not needed then
    blocks: usize = 0,
    warns: usize = 0,

    pub fn line(r: *Report, lv: chk.Level, what: []const u8, comptime fmt: []const u8, args: anytype) !void {
        switch (lv) {
            .block => r.blocks += 1,
            .warn => r.warns += 1,
            else => {},
        }
        const tags = [_][2][]const u8{ .{ theme.good, " ok " }, .{ theme.dim, " -- " }, .{ theme.warn, "warn" }, .{ theme.bad, "FAIL" } };
        const t = tags[@backingInt(lv)];
        if (r.color) try r.out.print("{s}{s}" ++ theme.reset, .{ t[0], t[1] }) else try r.out.writeAll(t[1]);
        try r.out.print(" {s: <12} " ++ fmt ++ "\n", .{what} ++ args);
    }
    pub fn fix(r: *Report, comptime fmt: []const u8, args: anytype) !void {
        try r.out.print("                  " ++ fmt ++ "\n", args);
    }
    /// The last words, and whether something is in the way.
    fn verdict(r: *Report) !bool {
        const s = if (r.blocks == 1) "" else "s";
        if (r.blocks > 0 and r.instead.len > 0) {
            try r.out.print("\nZinc can run here: {s} answers. For its own model there {s} {d} thing{s} to fix: the FAIL line{s} above.\n", .{ r.instead, if (r.blocks == 1) "is" else "are", r.blocks, s, s });
        } else if (r.blocks > 0) {
            try r.out.print("\n{d} thing{s} to fix before Zinc can run: the FAIL line{s} above. `zn setup` does the downloads.\n", .{ r.blocks, s, s });
        } else if (r.warns > 0) {
            try r.out.print("\nZinc can run here. {d} thing{s} could be better: the warn line{s} above.\n", .{ r.warns, if (r.warns == 1) "" else "s", if (r.warns == 1) "" else "s" });
        } else try r.out.writeAll("\nZinc can run here.\n");
        return r.blocks > 0 and r.instead.len == 0;
    }
    fn section(r: *Report, name: []const u8) !void {
        if (r.color) try r.out.print("\n" ++ theme.bold ++ "{s}" ++ theme.reset ++ "\n", .{name}) else try r.out.print("\n{s}\n", .{name});
    }
};

const readAll = fsinfo.readAll;

fn size(io: std.Io, path: []const u8) ?u64 {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    return st.size;
}

pub fn run(io: std.Io, gpa: std.mem.Allocator, a: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer) !u8 {
    const home = @import("../../config.zig").homeDir();
    const data = try std.fmt.allocPrint(a, "{s}/{s}", .{ home, config.dataDirName(io, home) });
    const p = try setup.Paths.init(a, data);
    // the package `zn pull` installs, else the raw checkpoint: what chat and serve open
    var model_dir = try load.defaultModelDir(io, a, home);
    var experts: ?[]const u8 = null; // null: the package's own, else experts.q4x
    var deep = false;
    var all = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--deep")) deep = true else if (std.mem.eql(u8, args[i], "--verbose")) all = true else if (i + 1 < args.len and std.mem.eql(u8, args[i], "--model")) {
            i += 1;
            model_dir = args[i];
        } else if (i + 1 < args.len and std.mem.eql(u8, args[i], "--experts")) {
            i += 1;
            experts = args[i];
        } else {
            return @import("../commands/cli_io.zig").badFlag(out, "doctor", args[i], "usage: zn doctor [--model DIR] [--experts FILE] [--deep] [--verbose]\n  --deep      also loads the model, to check that the experts file was made from it\n  --verbose   also shows the devices that are not in use\n");
        }
    }
    var r: Report = .{ .out = out, .color = libc.isatty(1) != 0, .all = all };
    const others: @import("../other_ai_providers/models/store.zig").Store = .load(a, io, try std.fmt.allocPrint(a, "{s}/providers.json", .{data}));
    if (others.d.pick(others.d.main)) |x| r.instead = x.model.label();
    var pf: preflight.Result = .{};
    // the drivers answer in children (doctor_gpu.zig): a stuck one cannot hang the report
    const t0 = monoNs();
    var cu_p: dg.Pending = if (mac) .{} else .start(io, a, .cuda);
    preflight.probeHost(io, &pf);

    try r.section("Machine");
    if (mac) try @import("doctor_mac.zig").machine(&r) else {
        try cpu(io, a, &r, &pf);
        try memory(&r, &pf);
        const meminfo = readAll(io, a, "/proc/meminfo", 1 << 16) orelse "";
        try @import("doctor_resid.zig").check(&r, meminfo, userName(), if (meminfo.len == 0) pf.ram_avail else null);
        try out.flush();
        const cu = cu_p.wait(dg.deadlineFrom(t0), watch.limitS());
        // Vulkan after CUDA's context is gone, as before: neither sees the other's VRAM
        var vk_p: dg.Pending = .start(io, a, .vulkan);
        try gpu(io, a, &r, &pf, cu, vk_p.wait(dg.deadlineFrom(monoNs()), watch.limitS()));
    }

    try r.section("Storage");
    try storage(io, a, &r, data, model_dir, pf.ram_total);

    try r.section("Files");
    try files(io, gpa, a, &r, model_dir, experts, p, deep);
    if (mac) try @import("doctor_mac.zig").head(&r, io, a, home, model_dir);

    try r.section("Config");
    try savedConfig(io, a, &r, home, data);
    try vramKnobs(&r, wizard.loadDeviceConfig(io, home), readAll(io, a, try std.fmt.allocPrint(a, "{s}/serve.env", .{data}), 1 << 16) orelse "");
    try portCheck(io, a, &r, pf.cuda.vram_free_bytes);
    try r.section("Tools");
    if (mac) {
        try r.line(.info, "run_code", "the web UI's code tool is off on macOS: it needs bubblewrap, which is Linux only", .{});
        if (@import("../../agent_tools/shell/shell.zig").check(a, io)) |why| try r.line(.warn, "commands", "{s}", .{why}) else try r.line(.ok, "commands", "zinc runs them, kept to the project by macOS itself (Seatbelt)", .{});
    } else if (sandbox.check(a, io)) |why| {
        try r.line(.warn, "run_code", "{s}: the code tool is off", .{why});
        if (@import("builtin").os.tag == .windows)
            try r.fix("run_code does not run on Windows yet; the other tools work", .{})
        else
            try r.fix("install bubblewrap (pacman -S bubblewrap, apt install bubblewrap) and allow user namespaces", .{});
    } else try r.line(.ok, "run_code", "bubblewrap works (no network, workspace only)", .{});
    if (@import("builtin").os.tag == .windows) if (@import("../../agent_tools/shell/shell.zig").check(a, io)) |why| try r.line(.info, "commands", "{s}", .{why}) else try r.line(.ok, "commands", "zinc runs them in PowerShell, kept to the project by Windows itself", .{});
    if (!@import("../../agent_tools/files/beneath.zig").works()) try r.line(.warn, "files", "this Linux is older than 5.6: the file tools and the coding agent cannot open files", .{});

    const in_the_way = try r.verdict();
    try out.flush();
    return if (in_the_way) @backingInt(config.ExitCode.refused_resource) else 0;
}

fn cpu(io: std.Io, a: std.mem.Allocator, r: *Report, pf: *const preflight.Result) !void {
    const info = readAll(io, a, "/proc/cpuinfo", 4 << 20) orelse "";
    var buf: [256]u8 = undefined;
    try r.line(.info, "CPU", "{s}, {d} cores / {d} threads", .{ pf.cpuModel(), pf.physical_cores, pf.logical_cpus });
    if (builtin.cpu.arch != .x86_64) { // ARM Linux: the kernel table picked at run time
        const k = @import("../../engine/hardware/cpu/kern.zig").active();
        return r.line(if (k.isa == .scalar or k.isa == .neon) .warn else .ok, "kernels", "expert kernels: {s}", .{@tagName(k.isa)});
    }
    const v = cpuVerdict(&buf, info, pf.flags, builtin.cpu.features);
    if (v.missing.len > 0) {
        try r.line(.block, "build", "this zn assumes CPU features this CPU lacks: {s}", .{v.missing});
        try r.fix("it may stop with an illegal instruction; build from source (install.sh does) or use the x86_64_v3 release", .{});
    }
    const x = std.Target.x86;
    const built = comptime x.featureSetHas(builtin.cpu.features, .avx512vnni) and x.featureSetHas(builtin.cpu.features, .gfni) and x.featureSetHas(builtin.cpu.features, .avx512bw);
    if (v.noInfo) try r.line(.info, "build", "other build features not checked: no /proc/cpuinfo", .{});
    if (v.have and built) {
        try r.line(.ok, "kernels", "AVX-512 with VNNI and GFNI: the expert kernels run at full speed", .{});
    } else if (v.have) {
        try r.line(.warn, "kernels", "the CPU has AVX-512 VNNI and GFNI but this build does not use them", .{});
        try r.fix("rebuild: zig build -Dcpu=native --release=fast, or install the avx512 release", .{});
    } else if (!v.noInfo and chk.hasFlag(info, "avx2") and chk.hasFlag(info, "f16c")) {
        try r.line(.ok, "kernels", "AVX2: zn has its own kernels for it, nothing to do (writing speed hangs on the RAM: two sticks are better than one)", .{});
    } else if (v.noInfo) { // Windows: no cpuinfo, so AVX2 is unknown, not missing
        try r.line(.info, "kernels", "AVX2 + F16C not checked (no /proc/cpuinfo)", .{});
    } else {
        try r.line(.warn, "kernels", "no AVX2 + F16C: the experts run on the scalar kernels, much slower", .{});
    }
}

pub const CpuVerdict = struct { missing: []const u8, have: bool, noInfo: bool };

/// The build verdict from cpuinfo text, or (empty text: Windows) from the
/// cpuid flags preflight probed: only the features the flags cover can block.
pub fn cpuVerdict(buf: []u8, info: []const u8, flags: preflight.CpuFlags, built: std.Target.Cpu.Feature.Set) CpuVerdict {
    if (info.len == 0) {
        const cov = [_]struct { std.Target.x86.Feature, []const u8, bool }{
            .{ .avx512f, "avx512f", flags.has_avx512f },
            .{ .avx512bw, "avx512bw", flags.has_avx512bw },
            .{ .avx512vnni, "avx512_vnni", flags.has_avx512vnni },
            .{ .avx512vbmi, "avx512vbmi", flags.has_avx512vbmi },
            .{ .avx512vbmi2, "avx512_vbmi2", flags.has_avx512vbmi2 },
            .{ .avx512bf16, "avx512_bf16", flags.has_avx512bf16 },
            .{ .gfni, "gfni", flags.has_gfni },
            .{ .f16c, "f16c", flags.has_f16c },
        };
        var w: std.Io.Writer = .fixed(buf);
        for (cov) |c| if (std.Target.x86.featureSetHas(built, c[0]) and !c[2]) w.print("{s} ", .{c[1]}) catch break;
        return .{ .missing = std.mem.trimEnd(u8, w.buffered(), " "), .have = flags.has_avx512f and flags.has_avx512bw and flags.has_avx512vnni and flags.has_gfni and flags.has_f16c, .noInfo = true };
    }
    var have = true;
    for (chk.kernel_flags) |f| have = have and chk.hasFlag(info, f);
    return .{ .missing = chk.missingFeatures(buf, built, info), .have = have, .noInfo = false };
}

fn memory(r: *Report, pf: *const preflight.Result) !void {
    const total = gib(pf.ram_total);
    const avail = gib(pf.ram_avail);
    if (total < 14) {
        try r.line(.block, "RAM", "{d:.1} GiB total: the experts alone take 13 GiB; 16 GiB runs in --lite (hottest experts resident, the rest stream from disk)", .{total});
    } else if (total < 20) {
        const budget = @import("../../engine/memory_planner/ram_budget.zig").autoLite(pf.ram_total) orelse @import("../../engine/memory_planner/ram_budget.zig").auto_lite_budget;
        try r.line(.warn, "RAM", "{d:.1} GiB total, {d:.1} GiB available: zn keeps a {d:.0} GiB RAM budget by itself (the hottest experts in RAM, the rest read from disk); nothing to pass", .{ total, avail, gib(budget) });
        try r.fix("close heavy apps for more free RAM; `zn plan` shows the split. Skip --lite here: its 8 GiB budget leaves an agent little room for context", .{});
    } else try r.line(if (avail < 16) .warn else .ok, "RAM", "{d:.1} GiB total, {d:.1} GiB available{s}", .{ total, avail, if (avail < 16) " (close heavy apps: 16+ GiB free runs best)" else "" });
    if (pf.swap_used > 1 << 30) try r.line(.warn, "swap", "{d:.1} GiB in use: model pages may be swapped out", .{gib(pf.swap_used)});
}

fn gpu(io: std.Io, a: std.mem.Allocator, r: *Report, pf: *preflight.Result, cu: dg.Answer, vk: dg.Answer) !void {
    if (cu == .ok) pf.cuda = cu.ok.cuda;
    if (cu == .timeout) try stuck(r, true, cu.timeout, true);
    if (vk == .timeout) try stuck(r, false, vk.timeout, cu != .timeout);
    if (cu == .failed or vk == .failed) try r.line(.warn, "GPU", "a {s} probe ended without an answer (did the driver crash it?)", .{if (cu == .failed) "CUDA" else "Vulkan"});
    var vb: [16]u8 = undefined;
    const drv = chk.cudaVersion(&vb, pf.cuda.driver_version);
    const vk_on = try vulkan(r, if (vk == .ok) &vk.ok else null, pf.cuda.gpu_available or cu == .timeout);
    if (vk_on and !pf.cuda.gpu_available) { // what would make the card better
        const trial = @import("gpu_trial.zig");
        if (trial.known(std.heap.page_allocator, io, &vk.ok.vk_facts)) |v| if (trial.text(v)) |s| try r.line(.warn, "Vulkan", "{s}", .{s});
        var ab: [1024]u8 = undefined;
        var ls: [3]help.Line = undefined;
        for (help.advise(&ab, .read(io, "", pf.ram_total), &vk.ok.vk_facts, &ls)) |l| {
            try r.line(if (l.warn) .warn else .info, "Vulkan", "{s}", .{l.what});
            try r.fix("{s}", .{l.fix});
        }
    }
    if (cu == .timeout) return; // no nvidia-smi below: it can hang on the same driver
    if (!pf.cuda.gpu_available) {
        if (vk_on or vk == .timeout) return;
        var hb: [512]u8 = undefined;
        if (vk == .ok) if (help.noCard(&hb, .read(io, "", pf.ram_total), @fromBackingInt(@intCast(vk.ok.vk_trouble)), &vk.ok.vk_old)) |l| {
            try r.line(.warn, "GPU", "{s}: the whole model runs on the CPU, much slower", .{l.what});
            return r.fix("{s}", .{l.fix});
        };
        try r.line(.warn, "GPU", "no CUDA or Vulkan GPU found (driver {s}): the whole model runs on the CPU, much slower", .{drv});
        try r.fix("an NVIDIA GPU with compute 6.1+ and its driver ({s}), or an AMD or Intel GPU with a Vulkan 1.2 driver, speeds up decode and prefill", .{if (@import("builtin").os.tag == .windows) "nvcuda.dll" else "libcuda.so.1"});
        return;
    }
    const cc = pf.cuda.cc_major * 10 + pf.cuda.cc_minor;
    const k = chk.gpuKernels(cc, pf.cuda.driver_version);
    try r.line(if (k == .none) .warn else .ok, "GPU", "{s} (sm_{d}), {d:.1} of {d:.1} GiB VRAM free, CUDA driver {s}{s}", .{
        pf.gpuName(), cc, gib(pf.cuda.vram_free_bytes), gib(pf.cuda.vram_total_bytes), drv,
        switch (k) {
            .none => " (compute 6.1+ and CUDA 10.1+ needed)",
            .sm61 => if (cc >= 75) " (sm_61 kernels: the driver predates CUDA 10.2; vision without tensor cores)" else " (sm_61 kernels; vision without tensor cores)",
            .sm75 => if (@import("../../engine/hardware/nvidia/tensor_cores.zig").has(pf.gpuName(), cc)) "" else " (no tensor cores)",
        },
    });
    if (k != .none and pf.cuda.vram_free_bytes < 3 * GiB) try r.line(.warn, "VRAM", "under 3 GiB free: the int8 trunk needs 2.25 GiB; close GPU apps", .{});
    // every CUDA card: capability and whether zn can use it (auto --gpu picks
    // the capable one with most VRAM; an explicit --gpu N pins its card)
    if (pf.cuda.dev_count > 1) {
        var j: c_int = 1;
        while (j < pf.cuda.dev_count and j < 16) : (j += 1) {
            const d = &pf.cuda.devs[@intCast(j)];
            const dcc = d.cc_major * 10 + d.cc_minor;
            const dk = chk.gpuKernels(dcc, pf.cuda.driver_version);
            const nm = std.mem.sliceTo(&d.name, 0);
            try r.line(if (dk == .none) .warn else .info, "GPU", "card {d}: {s} (sm_{d}), {d:.1} of {d:.1} GiB VRAM free: {s}", .{ j, nm, dcc, gib(d.vram_free_bytes), gib(d.vram_total_bytes), if (dk == .none) "zn cannot use it (need compute 6.1+)" else "zn can use it" });
        }
        // say which one auto would pick, when it cannot be ordinal 0
        var pick: ?c_int = null;
        var best_total: u64 = 0;
        var best_free: u64 = 0;
        var m: c_int = 0;
        while (m < pf.cuda.dev_count and m < 16) : (m += 1) {
            const d = &pf.cuda.devs[@intCast(m)];
            if (chk.gpuKernels(d.cc_major * 10 + d.cc_minor, pf.cuda.driver_version) == .none) continue;
            if (pick == null or d.vram_total_bytes > best_total or (d.vram_total_bytes == best_total and d.vram_free_bytes > best_free)) {
                pick = m;
                best_total = d.vram_total_bytes;
                best_free = d.vram_free_bytes;
            }
        }
        if (pick) |pk| {
            if (pk != 0) try r.line(.info, "GPU", "auto --gpu picks card {d} (most VRAM of the capable cards)", .{pk});
        } else try r.line(.warn, "GPU", "no CUDA card zn can use (need compute 6.1+): --gpu falls back to the CPU", .{});
    }
    // who else holds VRAM (the owner's startup: Discord's GPU process had ~1.1 GiB and
    // the expert cache planned 0 slots): name them, with a tip
    {
        const vu = @import("../commands/server/vram_users.zig");
        const users = vu.topUsers(io, a, 3);
        for (users) |u| {
            const nm = if (u.name.len > 0) u.name else "?";
            try r.line(.warn, "VRAM", "{s} (pid {d}) holds {d} MiB of VRAM", .{ nm, u.pid, u.mib });
        }
        if (vu.tip(users)) |t| try r.fix("{s}", .{t});
    }
}

/// A driver that did not answer a new context within the limit: FAIL, and what to do.
fn stuck(r: *Report, cuda: bool, s: u32, hints: bool) !void {
    try r.line(.block, if (cuda) "GPU" else "Vulkan", "the driver did not answer within {d} s (a new {s} is blocked)", .{ s, if (cuda) "CUDA context" else "Vulkan device" });
    if (!hints) return;
    if (cuda and builtin.os.tag == .linux) {
        try r.fix("on Linux usually a stuck nvidia_uvm: GPU programs already running keep working, new ones wait", .{});
        try r.fix("stop the programs using the GPU, then: sudo modprobe -r nvidia_uvm && sudo modprobe nvidia_uvm (or reboot)", .{});
    } else try r.fix("restart the GPU driver or reboot", .{});
    try r.fix("meanwhile --gpu off runs zn on the CPU", .{});
}

/// The first Vulkan GPU, as the Vulkan backend saw it (doctor_gpu.zig); false if none.
fn vulkan(r: *Report, p: ?*const dg.Probe, cuda: bool) !bool {
    const v = p orelse return false;
    if (!v.vk and v.vk_count == 0) return false;
    const used = if (std.c.getenv("ZINC_GPU")) |e| std.mem.eql(u8, std.mem.span(e), "vulkan") else !cuda;
    if (!used and !r.all) return v.vk;
    if (v.vk) {
        const f = &v.vk_facts;
        var nb: [128]u8 = undefined;
        var db: [256]u8 = undefined;
        try r.line(.ok, "Vulkan", "{s}, {s}: {d:.1} of {d:.1} GiB {s}{s}", .{ vkf.niceName(&nb, f.rawName()), vkf.driverText(&db, f), gib(v.vk_free), gib(v.vk_total), if (f.sharesRam()) "of the PC's memory free for it" else "free", if (used) " (in use)" else " (ZINC_GPU=vulkan uses it)" });
        if (r.all) try r.line(.info, "Vulkan", "{s}", .{std.mem.sliceTo(&v.vk_desc, 0)});
        if (used and f.sharesRam()) try r.line(.info, "Vulkan", "it holds the experts itself, without the copy in RAM that \"residency\" is about", .{});
        if (r.all and !f.sharesRam() and v.vk_total > 0) try r.line(.info, "Vulkan", "resizable BAR {s} (Zinc does not need it)", .{if (f.mapped() >= v.vk_total / 10 * 9) "on" else "off"});
        if (v.vk_info and !v.vk_int8) try r.line(.warn, "Vulkan", "no int8 dot product: the int8 kernels take the slower path", .{});
    }
    // every Vulkan device: type, VRAM, whether zn can use it
    if (v.vk_count > 1) {
        const kinds = [_][]const u8{ "a card", "in the processor", "other" };
        var j: c_int = 0;
        while (j < v.vk_count and j < 16) : (j += 1) {
            const d = &v.vk_devs[@intCast(j)];
            const nm = std.mem.sliceTo(&d.name, 0);
            const kind = kinds[@intCast(@min(@max(d.rank, 0), 2))];
            try r.line(if (d.usable) .info else .warn, "Vulkan", "device {d}: {s} ({s}, Vulkan {d}.{d}), {d:.1} of {d:.1} GiB free: {s}", .{ j, nm, kind, d.cc_major, d.cc_minor, gib(d.vram_free), gib(d.vram_total), if (d.usable) "zn can use it" else "zn cannot use it (need Vulkan 1.2+)" });
        }
    }
    return v.vk;
}

fn storage(io: std.Io, a: std.mem.Allocator, r: *Report, data: []const u8, raw: []const u8, ram_total: u64) !void {
    _ = ram_total; // the package need no longer varies with RAM (D3: always default)

    const models = std.fs.path.dirname(raw) orelse raw; // +m here covers raw/, experts and MTP
    const at = fsinfo.existing(raw);
    const st = fsinfo.stat(at) orelse {
        try r.line(.warn, "disk", "cannot stat {s}", .{at});
        return;
    };
    const fs = chk.fsName(st.magic);
    const none = size(io, try std.fmt.allocPrint(a, "{s}/config.json", .{raw})) == null;
    const official = @import("../commands/download/zir_pull.zig").official_repo;
    const pkg_here = mount.isPackage(io, raw);
    // what `zn pull` would fetch here: default (q8g32 PLE, 42 GB). Lite is opt-in
    // only (owner D3, pending a real-model KL measurement): never picked automatically,
    // so a small box gets default or nothing, never lite by itself.
    const offer = @import("../commands/download/zir_pull.zig").published_variants[0].bytes;
    const pkg_need: u64 = offer + (1 << 30); // as model_files/packages/pull.zig: the package and 1 GiB to spare
    const need: u64 = if (pkg_here or !none) 0 else if (official.len > 0) pkg_need else if (mac) 30 * GiB else 125 * GiB;
    try r.line(if (st.free < need) .block else .ok, "disk", "{s}: {s}, {d:.0} GiB free{s}", .{ data, fs, gib(st.free), if (st.free < need) (if (pkg_here) "" else if (official.len > 0) " (the package needs 42 GB; --variant lite 31 GB)" else if (mac) " (a ZIR package needs ~25-30 GiB)" else " (the checkpoint and experts need ~120 GiB; or `zn pull` for a ZIR package, lite only with --variant lite)") else "" });
    const mi = readAll(io, a, "/proc/self/mountinfo", 1 << 20) orelse return;
    const m = chk.mountFor(mi, at) orelse return;
    if (fsinfo.nvmeLink(io, a, m.source)) |l| {
        if (chk.linkSlow(l.now, l.drive, l.slot)) {
            try r.line(.warn, "SSD link", "PCIe {s} x{s}, about {d:.1} GB/s; the drive and its slot support {d:.0}: the experts load slowly, and until they are in RAM replies wait for them", .{ std.mem.trimEnd(u8, l.speed, " PCIe"), l.width, l.now, @min(l.drive, l.slot) });
            try r.fix("shut the PC down fully and start it again; if it stays, update the BIOS and set that M.2 slot to Gen4 there, or reseat the drive", .{});
            try r.fix("check:  cat {s}/current_link_speed", .{l.dir});
        } else try r.line(.ok, "SSD link", "PCIe {s} x{s}, about {d:.1} GB/s", .{ std.mem.trimEnd(u8, l.speed, " PCIe"), l.width, l.now });
    }
    if (st.magic != fsinfo.btrfs_magic) return;
    const c = chk.compression(m) orelse return;
    // an existing raw/ does not inherit +m from models/: both need it
    var checked = false; // a dir not made yet has no +m to read: it will be compressed
    const nocomp = for ([_][]const u8{ models, raw }) |d| {
        const f = fsinfo.flags(d) orelse continue;
        checked = true;
        if (!f.nocomp) break false;
    } else true;
    if (nocomp and checked and !c.force) {
        try r.line(.ok, "compression", "btrfs compress={s}, but {s} has +m (no compression)", .{ c.algo, models });
        return;
    }
    try r.line(.warn, "compression", "btrfs {s}={s} on {s}: compressed model files make PLE row reads slow", .{ if (c.force) "compress-force" else "compress", c.algo, m.point });
    if (c.force) try r.fix("compress-force ignores chattr +m: keep the models on a subvolume or disk mounted without it", .{});
    try r.fix("before downloading:  mkdir -p {s} && chattr +m {s}   (zn setup does this)", .{ models, models });
    try r.fix("files already there stay compressed: copy each to a new name inside the dir and move it back", .{});
}

/// A package holds its experts and MTP head: nothing else has to be there. Reads the
/// manifest and the shards' sizes and times, no weights.
fn package(io: std.Io, gpa: std.mem.Allocator, r: *Report, dir: []const u8) !void {
    var pkg = zir.verify.open(io, gpa, dir) catch |e| {
        try r.line(.block, "model", "{s}: {s}: {s}", .{ dir, @errorName(e), engine.diag.last });
        return r.fix("zn pull", .{});
    };
    defer pkg.deinit();
    const m = pkg.manifest();
    const set = zir.stamp.check(io, gpa, dir, pkg.raw, m) catch |e| {
        try r.line(.block, "model", "{s}", .{if (e == error.MissingShard or e == error.NotVerified or e == error.StaleStamp) engine.diag.last else @errorName(e)});
        if (e == error.MissingShard) try r.fix("zn pull   (fetches only what is missing)", .{});
        return;
    };
    const use = try zir.stamp.used(gpa, m, set);
    defer gpa.free(use);
    var bytes: u64 = 0;
    for (m.shards, use) |s, u| if (u) {
        bytes += s.bytes;
    };
    try r.line(.ok, "model", "{s}: package, {d:.1} GiB, checked when it was installed", .{ dir, gib(bytes) });
    try r.line(.info, "made from", "{s}", .{m.provenance.upstream_repo});
    if (std.mem.eql(u8, m.provenance.upstream_repo, former.upstream)) try r.fix("a new default is out: zn pull {s}   (42 GB; this one keeps working)", .{@import("../commands/download/zir_pull.zig").official_repo});
    for (m.components, 0..) |c, ci| {
        const what = if (std.mem.eql(u8, c.name, "experts")) "experts" else if (std.mem.eql(u8, c.name, "mtp")) "MTP head" else if (std.mem.eql(u8, c.name, "vision")) "vision" else continue;
        if (zir.stamp.has(set, ci)) try r.line(.ok, what, "in the package", .{}) else try r.line(.info, what, "left out of this package (zn pull adds it)", .{});
    }
}

pub fn files(io: std.Io, gpa: std.mem.Allocator, a: std.mem.Allocator, r: *Report, dir: []const u8, experts_flag: ?[]const u8, p: setup.Paths, deep: bool) !void {
    const experts = experts_flag orelse p.experts;
    var layout: ?bpx.Layout = null;
    if (mount.isPackage(io, dir)) {
        try package(io, gpa, r, dir);
        if (experts_flag == null) return;
    } else {
        const cfg_raw = readAll(io, a, try std.fmt.allocPrint(a, "{s}/config.json", .{dir}), 1 << 20);
        const idx = readAll(io, a, try std.fmt.allocPrint(a, "{s}/model.safetensors.index.json", .{dir}), 64 << 20);
        const single = size(io, try std.fmt.allocPrint(a, "{s}/model.safetensors", .{dir})) != null;
        if ((cfg_raw == null or (idx == null and !single)) and r.instead.len > 0) {
            return r.line(.info, "model", "none on this computer: {s}, a provider's, answers in zinc", .{r.instead});
        } else if ((cfg_raw == null or (idx == null and !single)) and mac) {
            try r.line(.block, "model", "none in {s}", .{dir});
            try r.fix("zn pull   (the ready-made package, 42 GB)", .{});
            return;
        } else if (cfg_raw == null or (idx == null and !single)) {
            try r.line(.block, "model", "none in {s}", .{std.fs.path.dirname(dir) orelse dir});
            try r.fix("zn pull   (the ready-made package, 42 GB)", .{});
            return r.fix("zn pull --run   (only to make your own: the raw checkpoint, 112 GB)", .{});
        } else {
            const one: []const []const u8 = &.{"model.safetensors"};
            const shards: []const []const u8 = if (idx) |x| pull.parseShardIndex(a, x) catch &.{} else one;
            var bad: usize = 0;
            var bytes: u64 = 0;
            for (shards) |s| {
                const sp = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, s });
                bytes += size(io, sp) orelse 0;
                if (!pull.shardComplete(io, a, sp)) bad += 1;
            }
            if (bad > 0 or shards.len == 0) {
                try r.line(.block, "checkpoint", "{d} of {d} shards missing or incomplete in {s}", .{ bad, shards.len, dir });
                try r.fix("zn pull   (the ready-made package, 42 GB)", .{});
                try r.fix("zn pull --run   (resumes; complete shards are kept)", .{});
            } else try r.line(.ok, "checkpoint", "{d} shards, {d:.1} GiB, all complete ({s})", .{ shards.len, gib(bytes), dir });
            if (ecfg.Config.parse(a, cfg_raw.?)) |c| {
                layout = .{ .layers = c.numLayers(), .experts = c.num_experts, .hidden = c.hidden_size, .inter = c.moe_inter };
            } else |e| try r.line(.block, "config.json", "unreadable: {s}", .{@errorName(e)});
        }
    }
    try expertsFile(io, gpa, a, r, dir, experts, layout, deep);
    if (size(io, p.mtp)) |n| {
        try r.line(.ok, "MTP head", "{s}, {d:.2} GiB: drafts tokens", .{ p.mtp, gib(n) });
    } else try r.line(.info, "MTP head", "not downloaded (optional, 1.7 GB: zn pull --mtp)", .{});
}

fn expertsFile(io: std.Io, gpa: std.mem.Allocator, a: std.mem.Allocator, r: *Report, dir: []const u8, path: []const u8, layout: ?bpx.Layout, deep: bool) !void {
    const n = size(io, path) orelse {
        try r.line(.warn, "experts", "{s} not built: the BF16 experts (60 GB) are read from disk, very slow", .{path});
        try r.fix("zn setup   (builds it with GPTQ, ~15 min)", .{});
        return;
    };
    var head: [4096]u8 = undefined;
    const f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return r.line(.block, "experts", "cannot open {s}", .{path});
    defer f.close(io);
    const got = f.readPositionalAll(io, &head, 0) catch 0;
    const l = layout orelse {
        try r.line(.info, "experts", "{s}, {d:.2} GiB (no checkpoint config to check it against)", .{ path, gib(n) });
        return;
    };
    const v = chk.checkExperts(head[0..got], n, l);
    const why: []const u8 = switch (v) {
        .bitplane => |b| if (b.rotated) "bitplane 3/4-bit, rotated" else "bitplane 3/4-bit",
        .qmat => "older qmat format (loads; remove it and run `zn setup` for the faster bitplane file)",
        .not_experts => "not a zinc experts file",
        .newer => "made by a newer zn: update zn",
        .wrong_shape => "made for a different model shape: rebuild it (zn setup)",
        .truncated => "shorter than its layout: rebuild it (zn setup)",
    };
    try r.line(v.level(), "experts", "{s}, {d:.2} GiB: {s}", .{ path, gib(n), why });
    if (v.level() == .block or !deep) return;
    var ckpt: engine.Checkpoint = undefined;
    var model = load.model(io, gpa, a, dir, &ckpt, r.out) catch return r.line(.block, "fingerprint", "cannot load the model to compare", .{});
    defer ckpt.deinit();
    defer model.deinit();
    if (ckpt.absent.len > 0) return r.line(.info, "fingerprint", "not checked: the original routed experts are not in {s} (missing files: {d})", .{ dir, ckpt.absent.len });
    const want = engine.xfile.fingerprint(&model);
    if (chk.headerFingerprint(head[0..got]) == want) {
        try r.line(.ok, "fingerprint", "{x:0>16}: made from these weights", .{want});
    } else {
        try r.line(.block, "fingerprint", "made from other weights than {s}: rebuild it (zn setup)", .{dir});
    }
}

/// Item 5: another program (not our server) on the port is reported, not
/// ok. Our own server on the port is ok; anything else on it is a warn.
fn portLevel(who: []const u8, ours: bool) chk.Level {
    _ = who;
    return if (ours) .ok else .warn;
}

fn portCheck(io: std.Io, a: std.mem.Allocator, r: *Report, vram: u64) !void {
    const home = @import("../../config.zig").homeDir();
    const port = @import("../commands/server/running.zig").servePort(io, a, home);
    const fr = @import("friendly.zig");
    if (fr.portOwner(a, port)) |who| {
        const health = @import("../commands/server/running.zig").probe(a, port);
        const ours = health != null;
        const lv = portLevel(who, ours);
        try r.line(lv, "port", "{d} is in use by {s}{s}", .{ port, who, if (ours) " (zn serve)" else " (another program, not zn serve)" });
        if (ours) {
            try r.fix("`zn status` talks to it; `zn stop` stops ours, or serve on --port {d}", .{@import("../../server/api/http.zig").suggestPort(port)});
            try @import("doctor_live.zig").check(r, health.?, vram);
        } else {
            try r.fix("stop it, or serve on --port {d}", .{@import("../../server/api/http.zig").suggestPort(port)});
        }
    } else {
        try r.line(.info, "port", "{d} is free (no server listening)", .{port});
        try r.fix("start one with `zn serve` (or `zinc`)", .{});
    }
}

fn savedConfig(io: std.Io, a: std.mem.Allocator, r: *Report, home: []const u8, data: []const u8) !void {
    const path = try std.fmt.allocPrint(a, "{s}/config.json", .{data});
    if (size(io, path) == null) return r.line(.info, "config", "none yet (zn setup writes {s})", .{path});
    const c = wizard.loadDeviceConfig(io, home);
    if (c.version == 0 and c.mode == .auto) return r.line(.warn, "config", "{s} unreadable or from a newer zn: run zn setup", .{path});
    try r.line(.ok, "config", "{s}: devices {t}{s}, context {d}, ASCII input {s}", .{
        path, c.mode, if (c.n_ordinals == 0) "" else " (chosen GPUs)", c.ctx, if (c.ascii_only) "on" else "off",
    });
}

/// A shared card's VRAM knobs as serve would take them without flags: serve.env (zn
/// service's environment), else this shell's ZINC_*, else config.json.
fn vramKnobs(r: *Report, c: wizard.SavedConfig, env_file: []const u8) !void {
    const vk = @import("../commands/server/vram_knobs.zig");
    const k = vk.resolve(vk.fromEnvFile(env_file), c);
    if (!k.any()) return;
    var buf: [192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try vk.describe(k, &w);
    try r.line(.info, "VRAM", "{s} (serve.env, ZINC_* or config.json; serve's flags override)", .{w.buffered()});
}

test "doctor: without a model of its own Zinc runs all the same when a provider's model answers" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var w: std.Io.Writer.Allocating = .init(a);
    for ([_][]const u8{ "", "Opus" }, [_]bool{ true, false }) |who, bad| {
        w.clearRetainingCapacity();
        var r: Report = .{ .out = &w.writer, .color = false, .instead = who };
        try files(std.testing.io, std.testing.allocator, a, &r, "/nonexistent/zinc/raw", null, try .init(a, "/nonexistent/zinc"), false);
        try std.testing.expectEqual(bad, try r.verdict());
        const s = w.written();
        try std.testing.expectEqual(bad, std.mem.indexOf(u8, s, "FAIL model") != null);
        try std.testing.expect(std.mem.endsWith(u8, s, if (bad) "does the downloads.\n" else "\nZinc can run here.\n"));
    }
    var r: Report = .{ .out = &w.writer, .color = false, .instead = "Opus", .blocks = 1 };
    try std.testing.expect(!try r.verdict());
    try std.testing.expect(std.mem.endsWith(u8, w.written(), "Zinc can run here: Opus answers. For its own model there is 1 thing to fix: the FAIL line above.\n"));
}

test "doctor names the shared-card VRAM knobs when set" {
    if (std.c.getenv("ZINC_VRAM_KEEP_MB") != null or std.c.getenv("ZINC_XCACHE_MAX_MB") != null) return error.SkipZigTest;
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var r: Report = .{ .out = &w, .color = false };
    try vramKnobs(&r, .{}, "");
    try std.testing.expectEqual(@as(usize, 0), w.buffered().len);
    try vramKnobs(&r, .{ .expert_cache_max_mib = 1024 }, "ZINC_VRAM_KEEP_MB=3072\n");
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "experts at most 1024 MiB of VRAM, 3072 MiB of VRAM kept free for other programs") != null);
}

test {
    _ = chk;
    _ = fsinfo;
    _ = dg;
    _ = @import("doctor_resid.zig");
    _ = @import("doctor_live.zig");
}

test "a GPU driver that never answers: a FAIL line with the fix, no nvidia-smi" {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var r: Report = .{ .out = &w, .color = false };
    var pf: preflight.Result = .{};
    try gpu(std.testing.io, std.testing.allocator, &r, &pf, .{ .timeout = 15 }, .{ .ok = .{} });
    try std.testing.expectEqual(@as(usize, 1), r.blocks);
    const s = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, s, "FAIL GPU          the driver did not answer within 15 s (a new CUDA context is blocked)") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "--gpu off") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "no CUDA or Vulkan GPU found") == null);
    // a stuck Vulkan beside a working (absent) CUDA: its own FAIL, nothing claims "no GPU"
    var w2: std.Io.Writer = .fixed(&buf);
    var r2: Report = .{ .out = &w2, .color = false };
    try gpu(std.testing.io, std.testing.allocator, &r2, &pf, .{ .ok = .{} }, .{ .timeout = 3 });
    try std.testing.expectEqual(@as(usize, 1), r2.blocks);
    try std.testing.expect(std.mem.indexOf(u8, w2.buffered(), "FAIL Vulkan       the driver did not answer within 3 s (a new Vulkan device is blocked)") != null);
    try std.testing.expect(std.mem.indexOf(u8, w2.buffered(), "no CUDA or Vulkan GPU found") == null);
}

test "item 5: another program on the port is not ok" {
    try std.testing.expectEqual(chk.Level.warn, portLevel("pid 1 (python3)", false));
    try std.testing.expectEqual(chk.Level.ok, portLevel("pid 1 (zn)", true));
}

test "doctor: no /proc/cpuinfo uses cpuid flags for the block check and kernels" {
    const x = std.Target.x86;
    const set = x.featureSet(&.{ .avx512f, .avx512bw, .avx512vnni, .avx512vbmi, .avx512vbmi2, .avx512bf16, .gfni, .f16c });
    const all = preflight.CpuFlags{ .has_avx512f = true, .has_avx512bw = true, .has_avx512vnni = true, .has_avx512vbmi = true, .has_avx512vbmi2 = true, .has_avx512bf16 = true, .has_gfni = true, .has_f16c = true };
    var buf: [256]u8 = undefined;
    const ok = cpuVerdict(&buf, "", all, set);
    try std.testing.expectEqualStrings("", ok.missing);
    try std.testing.expect(ok.have);
    try std.testing.expect(ok.noInfo);
    var nov = all;
    nov.has_avx512vbmi = false;
    try std.testing.expectEqualStrings("avx512vbmi", cpuVerdict(&buf, "", nov, set).missing);
    var nof = all;
    nof.has_avx512f = false;
    var buf2: [256]u8 = undefined;
    const bad = cpuVerdict(&buf2, "", nof, set);
    try std.testing.expect(std.mem.indexOf(u8, bad.missing, "avx512f") != null);
    var buf3: [256]u8 = undefined;
    const v = cpuVerdict(&buf3, "flags : avx2 f16c\n", all, set);
    try std.testing.expect(!v.noInfo);
    try std.testing.expect(std.mem.indexOf(u8, v.missing, "avx512f") != null);
    try std.testing.expect(!v.have);
}

test "audit-ram: a 16 GB box (MemTotal ~15.5 GiB) is not blocked" {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var r: Report = .{ .out = &w, .color = false };
    const pf: preflight.Result = .{ .ram_total = @intFromFloat(15.5 * GiB), .ram_avail = 8 * GiB, .swap_used = 0 };
    try memory(&r, &pf);
    try std.testing.expectEqual(@as(usize, 0), r.blocks);
}

/// The login name: USER, else the password entry of our uid.
fn userName() []const u8 {
    if (libc.getenv("USER")) |u| return std.mem.span(u);
    if (@import("builtin").os.tag == .windows) return std.mem.span(libc.getenv("USERNAME") orelse return "you");
    const pw = libc.getpwuid(libc.getuid()) orelse return "you";
    return std.mem.span(pw.name orelse return "you");
}
