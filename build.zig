const std = @import("std");
const Build = std.Build;

const kernel_root = "src/main.zig";
const unit_test_root = "src/test_root.zig";
// must match ENTRY() in linker.ld
const kernel_entry = "kmain";
const linker_script = "linker.ld";
const limine_conf = "limine.conf";
const make_iso_script = "scripts/make-iso.sh";
const run_qemu_uefi_script = "scripts/run-qemu-uefi.sh";

const qemu_base_args = [_][]const u8{
    "qemu-system-x86_64",
    // "-cpu",
    // "qemu64,+x2apic",
    "-m",
    "1G",
    "-serial",
    "stdio",
    "-boot",
    "d",
    "-no-reboot",
};

pub fn build(b: *Build) void {
    const target = kernelTarget(b);
    const optimize = b.standardOptimizeOption(.{});

    const limine_zig = b.dependency("limine_zig", .{
        // The API revision of the Limine Boot Protocol to use. Defaults to 0.
        .api_revision = 3,
        // If false, the build fails if deprecated features are used.
        .allow_deprecated = false,
        // If true, pointer fields are exposed as raw addresses.
        .no_pointers = false,
    });
    const limine_module = limine_zig.module("limine");

    // Kernel (honours -Doptimize) -> installed into zig-out/
    const kernel = addKernel(b, "kernel", target, optimize, limine_module, false);
    b.installArtifact(kernel);
    const iso = addIso(b, kernel, "leeloo.iso");
    const run = addQemu(b, iso, &.{"-no-shutdown"});
    b.step("run", "Run the kernel in QEMU").dependOn(&run.step);
    const run_uefi = addQemuUefi(b, iso);
    b.step("run-uefi", "Run the kernel in QEMU with UEFI firmware").dependOn(&run_uefi.step);

    const debug_kernel = addKernel(b, "kernel-debug", target, .Debug, limine_module, false);
    const install_debug = b.addInstallArtifact(debug_kernel, .{});
    const debug_iso = addIso(b, debug_kernel, "leeloo-debug.iso");
    const debug = addQemu(b, debug_iso, &.{
        "-no-shutdown",
        "-s",
        "-S",
        "-d",
        "int,cpu_reset,guest_errors",
        "-D",
        "qemu.log",
    });
    debug.step.dependOn(&install_debug.step);
    b.step("debug", "Run the debug kernel in QEMU, paused for GDB").dependOn(&debug.step);
    const build_debug = b.step("build-debug", "Build debug kernel + ISO without running QEMU");
    build_debug.dependOn(&install_debug.step);
    build_debug.dependOn(&b.addInstallFile(debug_iso, "leeloo-debug.iso").step);

    // integration testing
    const test_integration_kernel = addKernel(b, "kernel-test-integration", target, .Debug, limine_module, true);
    const test_integration_iso = addIso(b, test_integration_kernel, "leeloo-test.iso");
    const run_tests = b.addSystemCommand(&.{
        "sh",
        "-c",
        \\qemu-system-x86_64 -m 1G -cpu qemu64,+pdpe1gb -serial stdio -boot d -no-reboot -display none -device isa-debug-exit,iobase=0xf4,iosize=0x04 -cdrom "$1"; [ $? -eq 33 ]
        ,
        "--",
    });
    run_tests.expectExitCode(33);
    run_tests.addFileArg(test_integration_iso);
    run_tests.stdio = .inherit;
    b.step("test-integration", "Run automated integration tests in QEMU").dependOn(&run_tests.step);

    // host side unit testing
    const test_options = b.addOptions();
    test_options.addOption(bool, "test_mode", false);

    const unit_mod = b.createModule(.{
        .root_source_file = b.path(unit_test_root),
        .target = b.resolveTargetQuery(.{}), // native host
        .optimize = optimize,
        .imports = &.{
            .{ .name = "limine", .module = limine_module },
            .{ .name = "build_options", .module = test_options.createModule() },
        },
    });
    // Same self-import trick as addKernel, so `@import("kernel")` works in files under test.
    unit_mod.addImport("kernel", unit_mod);

    const unit_tests = b.addTest(.{ .root_module = unit_mod });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    b.step("test", "Run host-side unit tests").dependOn(&run_unit_tests.step);

    // clean
    const clean = b.addSystemCommand(&.{ "rm", "-rf", "zig-out", ".zig-cache" });
    b.step("clean", "Remove generated build artifacts").dependOn(&clean.step);

    // linter!
    const zlinter = @import("zlinter");
    // ...
    const lint_cmd = b.step("lint", "Lint source code.");
    lint_cmd.dependOn(step: {
        // Swap in and out whatever rules you see fit from RULES.md
        var builder = zlinter.builder(b, .{});
        builder.addPaths(.{
            .include_dirs = &.{b.path("src")},
            .include_files = &.{b.path("build.zig")},
            .exclude_dirs = &.{b.path("vendor")},
        });
        builder.addRule(.{ .builtin = .field_naming }, .{
            .struct_field_exclude_len = &.{ "r8", "r9", "cs", "ss" },
        });
        builder.addRule(.{ .builtin = .declaration_naming }, .{});
        builder.addRule(.{ .builtin = .function_naming }, .{});
        builder.addRule(.{ .builtin = .file_naming }, .{});
        builder.addRule(.{ .builtin = .switch_case_ordering }, .{});
        builder.addRule(.{ .builtin = .no_unused }, .{});
        builder.addRule(.{ .builtin = .no_deprecated }, .{});
        builder.addRule(.{ .builtin = .no_orelse_unreachable }, .{});
        break :step builder.build();
    });
}

/// Freestanding x86_64 with all SIMD/FPU state disabled, so the kernel never
/// has to save or restore it. Floating point falls back to software.
fn kernelTarget(b: *Build) Build.ResolvedTarget {
    const x86 = std.Target.x86;
    return b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .freestanding,
        .abi = .none,
        .cpu_features_add = x86.featureSet(&.{.soft_float}),
        .cpu_features_sub = x86.featureSet(&.{ .avx, .avx2, .sse, .sse2, .mmx }),
    });
}

fn addKernel(
    b: *Build,
    name: []const u8,
    target: Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    limine: *Build.Module,
    test_mode: bool,
) *Build.Step.Compile {
    const options = b.addOptions();
    options.addOption(bool, "test_mode", test_mode);

    const exe = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(kernel_root),
            .target = target,
            .optimize = optimize,
            .code_model = .kernel,
            // to prevent interrupts from clobbering the redzone
            .red_zone = false,
            .imports = &.{
                .{ .name = "limine", .module = limine },
                .{ .name = "build_options", .module = options.createModule() },
            },
        }),
        .use_llvm = true,
    });
    exe.root_module.addImport("kernel", exe.root_module);
    exe.setLinkerScript(b.path(linker_script));
    // Zig passes `--entry _start` to LLD by default, which overrides ENTRY() in the
    // linker script. Set it explicitly so the ELF gets the right entry point.
    exe.entry = .{ .symbol_name = kernel_entry };
    return exe;
}

/// Bundles the kernel and Limine config into a bootable ISO.
fn addIso(b: *Build, kernel: *Build.Step.Compile, iso_name: []const u8) Build.LazyPath {
    const cmd = b.addSystemCommand(&.{"sh"});
    cmd.addFileArg(b.path(make_iso_script));
    cmd.addFileArg(kernel.getEmittedBin());
    cmd.addFileArg(b.path(limine_conf));
    return cmd.addOutputFileArg(iso_name);
}

/// Boots `iso` in QEMU. The ISO dependency is tracked automatically via the LazyPath.
fn addQemu(b: *Build, iso: Build.LazyPath, extra_args: []const []const u8) *Build.Step.Run {
    const cmd = b.addSystemCommand(&qemu_base_args);
    cmd.addArg("-cdrom");
    cmd.addFileArg(iso);
    cmd.addArgs(extra_args);
    return cmd;
}

/// Boots `iso` in QEMU using OVMF firmware from the OVMF_FD environment variable.
fn addQemuUefi(b: *Build, iso: Build.LazyPath) *Build.Step.Run {
    const cmd = b.addSystemCommand(&.{"sh"});
    cmd.addFileArg(b.path(run_qemu_uefi_script));
    cmd.addFileArg(iso);
    return cmd;
}
