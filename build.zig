const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug symbols") orelse (optimize != .Debug);

    const zconnect_mod = b.addModule("zconnect", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // 1. zconnect — unified Telegram bot hub (acp / codex / pi)
    const zconnect_exe = b.addExecutable(.{
        .name = "zconnect",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{
                .{ .name = "zconnect", .module = zconnect_mod },
            },
        }),
    });
    b.installArtifact(zconnect_exe);

    // 2. zasr — ultra-lean ASR HTTP server (Gemini 3.5 Transcribe + lazy oneshot GigaAM fallback)
    const zasr_exe = b.addExecutable(.{
        .name = "zasr",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/asr_main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{
                .{ .name = "zconnect", .module = zconnect_mod },
            },
        }),
    });
    b.installArtifact(zasr_exe);

    // 3. ztranscribe — ultra-lean Telegram voice/video_note transcriber daemon
    const ztranscribe_exe = b.addExecutable(.{
        .name = "ztranscribe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/transcribe_main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{
                .{ .name = "zconnect", .module = zconnect_mod },
            },
        }),
    });
    b.installArtifact(ztranscribe_exe);

    // 4. zgigaam — native Zig GigaAM v3 ONNX + Silero VAD runner (dlopen libonnxruntime.so, requires libc)
    const gigaam_step = b.step("gigaam", "Build zgigaam (links libc for dlopen(libonnxruntime.so))");
    const zgigaam_exe = b.addExecutable(.{
        .name = "zgigaam",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/gigaam_main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .link_libc = true,
        }),
    });
    const install_gigaam = b.addInstallArtifact(zgigaam_exe, .{});
    gigaam_step.dependOn(&install_gigaam.step);

    const test_step = b.step("test", "Run all unit tests");
    const lib_tests = b.addTest(.{ .root_module = zconnect_mod });
    test_step.dependOn(&b.addRunArtifact(lib_tests).step);

    const main_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zconnect", .module = zconnect_mod }},
        }),
    });
    test_step.dependOn(&b.addRunArtifact(main_tests).step);

    const asr_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/asr_main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zconnect", .module = zconnect_mod }},
        }),
    });
    test_step.dependOn(&b.addRunArtifact(asr_tests).step);

    const transcribe_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/transcribe_main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zconnect", .module = zconnect_mod }},
        }),
    });
    test_step.dependOn(&b.addRunArtifact(transcribe_tests).step);

    const gigaam_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/gigaam_main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(gigaam_tests).step);
}
