const std = @import("std");
const builtin = @import("builtin");
const ios_build = @import("build/ios.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const gooey_dependency = b.dependency("gooey", .{
        .target = target,
        .optimize = optimize,
    });

    const executable = b.addExecutable(.{
        .name = "quiet-desk",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "gooey", .module = gooey_dependency.module("gooey") },
                .{
                    .name = "gooey-components",
                    .module = gooey_dependency.module("gooey-components"),
                },
            },
        }),
    });
    if (target.result.os.tag == .macos) {
        executable.root_module.addImport("objc", gooey_dependency.module("objc"));
    }
    b.installArtifact(executable);

    const run = b.addRunArtifact(executable);
    run.step.dependOn(b.getInstallStep());
    b.step("run", "Run Quiet Desk").dependOn(&run.step);

    // Only a Mac has the iOS SDKs.
    if (builtin.os.tag == .macos) {
        ios_build.addSteps(b, optimize, gooey_dependency, .{
            .name = "quiet-desk",
            .source = "src/main.zig",
            .bundle_id = "dev.gooey.quiet-desk",
        });
    }
}
