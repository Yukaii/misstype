const std = @import("std");

pub fn build(b: *std.Build) void {
    // Default to the baseline CPU, not the build host's: with no -Dtarget Zig
    // uses -mcpu=native, and a release built on an SVE/AVX-512 runner then
    // dies with SIGILL on machines without those extensions (v0.5.3 aarch64).
    // Pass -Dcpu=native for a local build tuned to this machine.
    const target = b.standardTargetOptions(.{
        .default_target = .{ .cpu_model = .baseline },
    });
    const optimize = b.standardOptimizeOption(.{});

    const core = b.addModule("misstype", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        // libm for bit-identical learned costs (channel.zig); malloc for the C ABI.
        .link_libc = true,
    });
    addUnicode(b, core);

    // The C ABI of Sources/CMisstype/include/misstype.h.
    const lib = b.addLibrary(.{
        .name = "MisstypeCAPI",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/capi.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    addUnicode(b, lib.root_module);
    const install_lib = b.addInstallArtifact(lib, .{});
    b.getInstallStep().dependOn(&install_lib.step);

    // Replay driver (tests/replay) linked against the Zig library.
    const replay = b.addExecutable(.{
        .name = "replay",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    replay.root_module.addCSourceFile(.{ .file = b.path("../tests/replay/replay.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    replay.root_module.addIncludePath(b.path("../Sources/CMisstype/include"));
    replay.root_module.linkLibrary(lib);
    switch (target.result.os.tag) {
        .macos => replay.root_module.addRPathSpecial("@executable_path/../lib"),
        .linux, .freebsd, .netbsd, .openbsd => replay.root_module.addRPathSpecial("$ORIGIN/../lib"),
        else => {},
    }
    const install_replay = b.addInstallArtifact(replay, .{});

    // Differential + latency harness against the Swift decoder (bench/).
    const bench = b.addExecutable(.{
        .name = "misstype-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bench.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "misstype", .module = core }},
        }),
    });
    const install_bench = b.addInstallArtifact(bench, .{});
    const parity = b.addExecutable(.{
        .name = "misstype-parity",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/parity.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "misstype", .module = core }},
        }),
    });
    const install_parity = b.addInstallArtifact(parity, .{});
    const ctl = b.addExecutable(.{
        .name = "misstypectl",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/ctl.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "misstype", .module = core }},
        }),
    });
    const install_ctl = b.addInstallArtifact(ctl, .{});
    b.getInstallStep().dependOn(&install_ctl.step);
    const dev = b.addExecutable(.{
        .name = "misstype-dev",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/dev.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "misstype", .module = core }},
        }),
    });
    const install_dev = b.addInstallArtifact(dev, .{});
    b.getInstallStep().dependOn(&install_dev.step);
    const index_memory = b.addExecutable(.{
        .name = "misstype-index-memory",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/index_memory.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "misstype", .module = core }},
        }),
    });
    const install_memory = b.addInstallArtifact(index_memory, .{});
    b.step("index-memory", "Build developer-only index memory accounting").dependOn(&install_memory.step);
    // WebAssembly build for the browser (script/build_site_assets.sh): the C
    // ABI of capi.zig compiled for wasm32-wasi; src/wasm.zig only adds _start.
    const wasm_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi });
    const wasm_module = b.createModule(.{
        .root_source_file = b.path("src/wasm.zig"),
        .target = wasm_target,
        .optimize = .ReleaseSmall,
        .link_libc = true,
        .strip = true,
    });
    addUnicode(b, wasm_module);
    const wasm = b.addExecutable(.{ .name = "misstype", .root_module = wasm_module });
    wasm.rdynamic = true;
    const install_wasm = b.addInstallArtifact(wasm, .{ .dest_dir = .{ .override = .{ .custom = "wasm" } } });
    b.step("wasm", "Build zig-out/wasm/misstype.wasm for the site demo").dependOn(&install_wasm.step);
    const linux = b.step("linux", "Build only the Linux shipping library and CLI");
    linux.dependOn(&install_lib.step);
    linux.dependOn(&install_ctl.step);
    // macOS packaging and CI only need the dynamic C ABI: skip the replay,
    // bench, parity and dev executables that the default install step builds.
    const capi = b.step("capi", "Build only the C ABI library");
    capi.dependOn(&install_lib.step);
    // Build both macOS slices in one Zig graph so they share `.zig-cache`
    // instead of spawning two separate build runners with separate caches.
    const capi_macos_universal = b.step("capi-macos-universal", "Build both arm64 and x86_64 macOS C ABI slices");
    inline for (.{
        .{ "macos-arm64/lib", "aarch64-macos.13.0" },
        .{ "macos-x86_64/lib", "x86_64-macos.13.0" },
    }) |slice| {
        const slice_target = b.resolveTargetQuery(std.Target.Query.parse(.{
            .arch_os_abi = slice[1],
        }) catch unreachable);
        const slice_lib = b.addLibrary(.{
            .name = "MisstypeCAPI",
            .linkage = .dynamic,
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/capi.zig"),
                .target = slice_target,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        addUnicode(b, slice_lib.root_module);
        const install_slice = b.addInstallArtifact(slice_lib, .{
            .dest_dir = .{ .override = .{ .custom = slice[0] } },
        });
        capi_macos_universal.dependOn(&install_slice.step);
    }
    b.step("ctl", "Build only the misstypectl CLI").dependOn(&install_ctl.step);
    b.step("dev", "Build only the misstype-dev developer CLI").dependOn(&install_dev.step);
    const replay_step = b.step("replay", "Build only the C ABI library and replay driver");
    replay_step.dependOn(&install_lib.step);
    replay_step.dependOn(&install_replay.step);
    b.step("bench-bin", "Build only the misstype-bench executable").dependOn(&install_bench.step);
    b.step("parity", "Build only the misstype-parity executable").dependOn(&install_parity.step);
    const all_step = b.step("all", "Build every native library, CLI, and golden harness");
    all_step.dependOn(&install_lib.step);
    all_step.dependOn(&install_ctl.step);
    all_step.dependOn(&install_dev.step);
    all_step.dependOn(&install_replay.step);
    all_step.dependOn(&install_bench.step);
    all_step.dependOn(&install_parity.step);
    const run = b.addRunArtifact(bench);
    run.addPassthruArgs();
    b.step("bench", "Decode bench/inputs.tsv (args: <resource dir> <inputs> [repeats])").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = core });
    const test_step = b.step("test", "Run core and developer CLI tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    const dev_tests = b.addTest(.{ .root_module = dev.root_module });
    test_step.dependOn(&b.addRunArtifact(dev_tests).step);
}

fn addUnicode(b: *std.Build, module: *std.Build.Module) void {
    module.addCSourceFile(.{ .file = b.path("../third_party/utf8proc/utf8proc.c"), .flags = &.{"-DUTF8PROC_STATIC"} });
    module.addIncludePath(b.path("../third_party/utf8proc"));
}
