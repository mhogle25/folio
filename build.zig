const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const lish_dependency = b.dependency("lish", .{
        .target = target,
        .optimize = optimize,
    });
    const lish_mod = lish_dependency.module("lish");

    const mod = b.addModule("folio", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "lish", .module = lish_mod },
        },
    });

    const exe = b.addExecutable(.{
        .name = "folio",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "lish", .module = lish_mod },
                .{ .name = "folio", .module = mod },
            },
        }),
    });
    b.installArtifact(exe);

    const run_command = b.addRunArtifact(exe);
    run_command.step.dependOn(b.getInstallStep());
    run_command.addPassthruArgs();
    const run_step = b.step("run", "Run the folio terminal player");
    run_step.dependOn(&run_command.step);

    // Cross-language artifact generator. Reflects over src/token.zig and emits
    // the character constants tree-sitter-folio's JS + C build vendors via its
    // sync step. Run with `zig build gen`; not part of the default build (the
    // output directory is passed as the first argument). Mirrors lish.
    const generator_exe = b.addExecutable(.{
        .name = "gen",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/gen.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "folio", .module = mod },
            },
        }),
    });
    const run_generator = b.addRunArtifact(generator_exe);
    run_generator.addDirectoryArg2(b.path("generated"), .{});
    const generate_step = b.step("gen", "Generate cross-language artifacts from token.zig");
    generate_step.dependOn(&run_generator.step);

    const mod_tests = b.addTest(.{
        .root_module = mod,
    });

    const run_mod_tests = b.addRunArtifact(mod_tests);

    // Scanner corpus: enforces the shared lexical-boundary contract documented
    // in ../lish/src/scanner_corpus/. Cases come in via @embedFile so no
    // filesystem access is needed at test time, but the relative path assumes
    // lish is a sibling of folio in the same parent directory.
    const corpus_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/scanner_corpus_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "folio", .module = mod },
                .{ .name = "lish", .module = lish_mod },
            },
        }),
    });
    const run_corpus_tests = b.addRunArtifact(corpus_tests);

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });
    const run_exe_tests = b.addRunArtifact(exe_tests);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&run_corpus_tests.step);
}
