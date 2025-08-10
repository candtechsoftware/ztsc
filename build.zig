const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("ztsc", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .link_libc = true,
    });

    mod.addCSourceFile(.{
        .file = b.path("thirdparty/tree-sitter/lib/src/lib.c"),
    });
    
    mod.addCSourceFile(.{
        .file = b.path("thirdparty/tree-sitter-typescript/typescript/src/parser.c"),
    });
    mod.addCSourceFile(.{
        .file = b.path("thirdparty/tree-sitter-typescript/typescript/src/scanner.c"),
    });
    
    mod.addIncludePath(b.path("thirdparty/tree-sitter/lib/src"));
    mod.addIncludePath(b.path("thirdparty/tree-sitter/lib/include"));
    mod.addIncludePath(b.path("thirdparty/tree-sitter-typescript/typescript/src"));

    const exe = b.addExecutable(.{
        .name = "ztsc",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "ztsc", .module = mod },
            },
        }),
    });

    b.installArtifact(exe);

    const run_step = b.step("run", "Run the app");

    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);

    run_cmd.step.dependOn(b.getInstallStep());

    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    const mod_tests = b.addTest(.{
        .root_module = mod,
    });

    const run_mod_tests = b.addRunArtifact(mod_tests);

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });

    const run_exe_tests = b.addRunArtifact(exe_tests);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);
}
