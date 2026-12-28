//! `zig build lib` (libzinc, shared and static, and zinc.h) and `zig build test-capi`.
const std = @import("std");

pub fn add(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, engine: *std.Build.Module, zn: *std.Build.Step.Compile) void {
    const root = b.createModule(.{
        .root_source_file = b.path("src/capi/root.zig"),
        .target = target,
        .optimize = optimize,
        .strip = optimize != .debug,
        .link_libc = true,
        .pic = true,
        .imports = &.{.{ .name = "zinc", .module = engine }},
    });
    const shared = b.addLibrary(.{ .linkage = .dynamic, .name = "zinc", .root_module = root });
    if (target.result.os.tag == .linux) {
        shared.setVersionScript(b.path("src/capi/zinc.map"));
        shared.use_llvm = true; // Zig's own linker takes the script and exports everything
        shared.use_lld = true;
    }
    const static = b.addLibrary(.{ .linkage = .static, .name = if (target.result.os.tag == .windows) "zinc-static" else "zinc", .root_module = root });
    static.bundle_compiler_rt = true;
    static.bundle_ubsan_rt = true; // (C files of a debug build call it)
    const lib = b.step("lib", "Build libzinc, shared and static, for embedding (docs/46-embedding.md)");
    lib.dependOn(&b.addInstallArtifact(shared, .{}).step);
    lib.dependOn(&b.addInstallArtifact(static, .{}).step);
    lib.dependOn(&b.addInstallHeaderFile(b.path("include/zinc.h"), "zinc.h").step);

    const run = b.addSystemCommand(&.{ "python3", "-I" });
    run.addFileArg(b.path("tools/capi_test.py"));
    run.addArg("--shared");
    run.addArtifactArg(shared);
    run.addArg("--static");
    run.addArtifactArg(static);
    run.addArg("--zn");
    run.addArtifactArg(zn);
    run.addArg("--source");
    run.addDirectoryArg(b.path("."));
    run.has_side_effects = true;
    b.step("test-capi", "The C ABI from C, C++ and Python against the tiny model").dependOn(&run.step);
}
