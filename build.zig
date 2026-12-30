//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Standalone freestanding Zig 0.17.0 PDF 1.7/2.0 and DjVu engine (`fw_pdf`).
//!
//! Zero heap allocation, zero C/libc dependencies, bounded-RAM grayscale band
//! rendering targeting Cortex-M85 (`thumb-freestanding-eabihf`).

const std = @import("std");

pub fn build(b: *std.Build) void {
    const pdf_mod = b.addModule("fw_pdf", .{
        .root_source_file = b.path("src/root.zig"),
    });
    if (b.dep_prefix.len != 0) return;

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const lib_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .pic = true,
    });
    const library = b.addLibrary(.{
        .name = "fw_pdf",
        .linkage = .static,
        .root_module = lib_module,
    });
    library.link_function_sections = true;
    library.link_data_sections = true;
    library.bundle_compiler_rt = library.root_module.resolved_target.?.result.os.tag != .freestanding;
    b.installArtifact(library);

    // Non-lazy freestanding Cortex-M85 compile check: exports C-ABI entry points
    // invoking all public APIs so Zig Sema and Thumb-2 codegen compile every body.
    const cm85_target = b.resolveTargetQuery(.{
        .cpu_arch = .thumb,
        .os_tag = .freestanding,
        .abi = .eabihf,
        .cpu_model = .{ .explicit = &std.Target.arm.cpu.cortex_m85 },
    });
    const freestanding_mod = b.createModule(.{
        .root_source_file = b.path("src/freestanding_check.zig"),
        .target = cm85_target,
        .optimize = .ReleaseSmall,
    });
    const freestanding_lib = b.addLibrary(.{
        .name = "fw_pdf_freestanding",
        .linkage = .static,
        .root_module = freestanding_mod,
    });
    freestanding_lib.link_function_sections = true;
    freestanding_lib.link_data_sections = true;
    freestanding_lib.bundle_compiler_rt = false;
    const freestanding_step = b.step(
        "check-freestanding",
        "Compile non-lazy fw_pdf harness for thumb-freestanding-eabihf (cortex_m85)",
    );
    freestanding_step.dependOn(&freestanding_lib.step);

    // Minimal host CLI renderer example: `zig build run -- page.pdf 0 out.pgm`
    const cli_mod = b.createModule(.{
        .root_source_file = b.path("examples/render_pgm.zig"),
        .target = target,
        .optimize = optimize,
    });
    cli_mod.addImport("fw_pdf", pdf_mod);
    const cli_exe = b.addExecutable(.{
        .name = "fw_pdf_render",
        .root_module = cli_mod,
    });
    const run_cmd = b.addRunArtifact(cli_exe);
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Render a PDF or DjVu page to an 8-bit grayscale PGM image");
    run_step.dependOn(&run_cmd.step);

    const example_build_step = b.step("check-example", "Compile host CLI renderer example");
    example_build_step.dependOn(&cli_exe.step);

    const test_step = b.step("test", "Run fw_pdf unit, conformance, DjVu, and fuzz tests");
    const inline_test_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const inline_tests = b.addTest(.{ .root_module = inline_test_mod });
    test_step.dependOn(&b.addRunArtifact(inline_tests).step);

    const test_roots = [_][]const u8{
        "tests/core.zig",
        "tests/render.zig",
        "tests/fuzz.zig",
    };
    for (test_roots) |root_path| {
        const test_mod = b.createModule(.{
            .root_source_file = b.path(root_path),
            .target = target,
            .optimize = optimize,
        });
        test_mod.addImport("fw_pdf", pdf_mod);
        const tests = b.addTest(.{ .root_module = test_mod });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }
}
