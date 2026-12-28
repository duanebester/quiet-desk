//! The iOS build steps: `zig build ios-sim` and `zig build ios-device`. They compile
//! Quiet Desk for iOS against the fetched Gooey package, bundle it with a generated
//! Info.plist, sign it, and install and launch it with `xcrun`. Adapted from Gooey 0.6.9's
//! build/ios.zig, which builds only Gooey's own examples.

const std = @import("std");

/// `zig build ios-sim` builds the app for the Simulator, ad-hoc signs it, and installs and
/// launches it on the booted simulator. `zig build ios-device -Dios-profile=<path>` does
/// the same for a connected device, signed with an Apple Development identity and its
/// profile. The app's code is the same as on macOS.
pub fn addSteps(
    b: *std.Build,
    optimize: std.lang.Optimize,
    gooey: *std.Build.Dependency,
    app: App,
) void {
    const sim_step = b.step("ios-sim", "Build, install, and launch in the booted iOS Simulator");
    const device_step = b.step("ios-device", "Build, sign, install, and launch on a " ++
        "connected iPhone (-Dios-profile=<path>)");
    const signing: Signing = .{
        .identity = b.option([]const u8, "ios-identity", "Signing identity for " ++
            "ios-device (default \"Apple Development\")") orelse "Apple Development",
        .profile = b.option([]const u8, "ios-profile", "The .mobileprovision ios-device " ++
            "embeds; it must cover the app's bundle id and the device"),
        .device = b.option([]const u8, "ios-device-id", "The device ios-device installs " ++
            "on, as `xcrun devicectl list devices` names it (default: any)"),
    };
    const build_options = buildOptionsModule(b);
    addSim(b, sim_step, optimize, gooey, build_options, app);
    addDevice(b, device_step, optimize, gooey, build_options, app, &signing);
}

/// The app an iOS step builds: its executable name, root source, and bundle id.
pub const App = struct {
    name: []const u8,
    source: []const u8,
    bundle_id: []const u8,
};

/// Gooey's `gooey_build_options` module with its defaults. Gooey reads only the values,
/// so local enums with the same tags stand in for the ones its build.zig declares.
fn buildOptionsModule(b: *std.Build) *std.Build.Module {
    const LinuxBackend = enum { wayland_vulkan, wayland_cpu, fbdev, eve };
    const TextBackend = enum { platform, synthetic };
    const WindowsRenderer = enum { vulkan, dx11 };
    const FrameTrace = enum { off, passive, redraw, scroll, typing };
    const options = b.addOptions();
    options.addOption(LinuxBackend, "linux_backend", .wayland_vulkan);
    options.addOption(TextBackend, "text_backend", .platform);
    options.addOption(WindowsRenderer, "windows_renderer", .vulkan);
    options.addOption(FrameTrace, "frame_trace", .off);
    options.addOption(u32, "frame_trace_seconds", 30);
    options.addOption(bool, "gpu_timing", false);
    options.addOption([]const u8, "eve_device", "/dev/spidev1.0");
    options.addOption(u32, "eve_spi_hz", 10_000_000);
    return options.createModule();
}

/// Where an iOS build runs: the booted Simulator, or a connected iPhone or iPad.
const Destination = enum {
    simulator,
    device,

    fn sdkName(self: Destination) []const u8 {
        return switch (self) {
            .simulator => "iphonesimulator",
            .device => "iphoneos",
        };
    }

    fn abi(self: Destination) std.Target.Abi {
        return switch (self) {
            .simulator => .simulator,
            .device => .none,
        };
    }

    fn plistPlatform(self: Destination) []const u8 {
        return switch (self) {
            .simulator => "iPhoneSimulator",
            .device => "iPhoneOS",
        };
    }
};

const Signing = struct {
    identity: []const u8,
    profile: ?[]const u8,
    device: ?[]const u8,
};

/// The SDK path for `destination`; null on a Mac without it, which fails only iOS steps.
fn sdkPath(b: *std.Build, destination: Destination) ?[]const u8 {
    var code: u8 = 0;
    const output = b.runAllowFail(
        &.{ "xcrun", "--sdk", destination.sdkName(), "--show-sdk-path" },
        &code,
        .ignore,
    ) catch return null;
    return std.mem.trim(u8, output, " \n");
}

fn addSim(
    b: *std.Build,
    step: *std.Build.Step,
    optimize: std.lang.Optimize,
    gooey: *std.Build.Dependency,
    build_options: *std.Build.Module,
    app: App,
) void {
    const sdk = sdkPath(b, .simulator) orelse {
        step.dependOn(&b.addFail("ios-sim: no iPhoneSimulator SDK (xcrun failed)").step);
        return;
    };
    const exe = addExecutable(b, optimize, gooey, build_options, sdk, .simulator, app);
    const bundle = addBundleFiles(b, exe, .simulator, app);
    const signed_app = addSignedCopy(b, bundle, app.name, &.{ "--sign", "-" }, null);

    const install_app = b.addSystemCommand(&.{ "xcrun", "simctl", "install", "booted" });
    install_app.addDirectoryArg(signed_app);
    const launch = b.addSystemCommand(&.{
        "xcrun",                       "simctl", "launch",
        "--terminate-running-process", "booted", app.bundle_id,
    });
    launch.step.dependOn(&install_app.step);
    step.dependOn(&launch.step);
}

/// Signs with the profile's own entitlements, which carry the team's application
/// identifier; a device refuses an app whose signature and profile disagree.
fn addDevice(
    b: *std.Build,
    step: *std.Build.Step,
    optimize: std.lang.Optimize,
    gooey: *std.Build.Dependency,
    build_options: *std.Build.Module,
    app: App,
    signing: *const Signing,
) void {
    const profile = signing.profile orelse {
        step.dependOn(&b.addFail("ios-device: pass -Dios-profile=<path to a " ++
            ".mobileprovision> for the app's bundle id that lists this device").step);
        return;
    };
    const sdk = sdkPath(b, .device) orelse {
        step.dependOn(&b.addFail("ios-device: no iPhoneOS SDK (xcrun failed)").step);
        return;
    };
    const exe = addExecutable(b, optimize, gooey, build_options, sdk, .device, app);
    const bundle = addBundleFiles(b, exe, .device, app);
    _ = bundle.addCopyFile(.{ .cwd_relative = profile }, "embedded.mobileprovision");

    const decode = b.addSystemCommand(&.{ "security", "cms", "-D", "-i", profile, "-o" });
    const profile_plist = decode.addOutputFileArg("profile.plist");
    const extract = b.addSystemCommand(&.{ "plutil", "-extract", "Entitlements", "xml1" });
    extract.addArg("-o");
    const entitlements = extract.addOutputFileArg("entitlements.plist");
    extract.addFileArg(profile_plist);
    const sign_args = [_][]const u8{ "--sign", signing.identity };
    const signed_app = addSignedCopy(b, bundle, app.name, &sign_args, entitlements);

    const install_app = b.addSystemCommand(&.{ "xcrun", "devicectl", "device", "install", "app" });
    addDeviceArg(install_app, signing.device);
    install_app.addDirectoryArg(signed_app);
    const launch = b.addSystemCommand(&.{
        "xcrun", "devicectl", "device", "process", "launch", "--terminate-existing",
    });
    addDeviceArg(launch, signing.device);
    launch.addArg(app.bundle_id);
    launch.step.dependOn(&install_app.step);
    step.dependOn(&launch.step);
}

fn addDeviceArg(run: *std.Build.Step.Run, device: ?[]const u8) void {
    const name = device orelse {
        // devicectl requires --device; any connected device is the common case.
        run.addArgs(&.{ "--device", "any" });
        return;
    };
    run.addArgs(&.{ "--device", name });
}

/// AppKit's place is taken by UIKit; ImageIO is linked directly because UIKit does not
/// re-export it the way AppKit does on macOS.
const frameworks = [_][]const u8{
    "UIKit",     "Foundation", "Metal",        "QuartzCore",
    "CoreText",  "ImageIO",    "CoreGraphics", "CoreFoundation",
    "CoreVideo", "CoreMedia",  "AVFoundation",
};

/// The app's root module and its gooey, components, and charts imports, for iOS.
fn addAppModule(
    b: *std.Build,
    optimize: std.lang.Optimize,
    gooey: *std.Build.Dependency,
    build_options: *std.Build.Module,
    sdk: []const u8,
    destination: Destination,
    app: App,
) *std.Build.Module {
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .os_tag = .ios,
        .abi = destination.abi(),
    });
    std.debug.assert(target.result.os.tag == .ios);
    const objc_mod = b.createModule(.{
        .root_source_file = gooey.path("src/platform/macos/objc/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    const gooey_mod = b.createModule(.{
        .root_source_file = gooey.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    gooey_mod.addImport("objc", objc_mod);
    gooey_mod.addImport("gooey_build_options", build_options);
    const frameworks_path = b.pathJoin(&.{ sdk, "System/Library/Frameworks" });
    gooey_mod.addSystemFrameworkPath(.{ .cwd_relative = frameworks_path });
    gooey_mod.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr/lib" }) });
    gooey_mod.linkSystemLibrary("objc", .{});
    for (frameworks) |framework| gooey_mod.linkFramework(framework, .{});

    const components_mod = b.createModule(.{
        .root_source_file = gooey.path("components/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    components_mod.addImport("gooey", gooey_mod);
    const charts_mod = b.createModule(.{
        .root_source_file = gooey.path("charts/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    charts_mod.addImport("gooey", gooey_mod);
    return b.createModule(.{
        .root_source_file = b.path(app.source),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "gooey", .module = gooey_mod },
            .{ .name = "gooey-components", .module = components_mod },
            .{ .name = "gooey-charts", .module = charts_mod },
            .{ .name = "objc", .module = objc_mod },
        },
    });
}

/// The app's executable for `destination`, as a LazyPath to the binary.
///
/// The Simulator SDK's stubs list `arm64-ios-simulator`, so Zig links it. The iPhoneOS
/// SDK's stubs (26.4) list only `arm64e-ios`, which Zig's linker does not match for an
/// `arm64` binary, though Apple's linker does. So the device build compiles to an object,
/// whose root still exports C `main` (std.start does for any root declaring `main`), and
/// Apple's linker links it against the SDK.
fn addExecutable(
    b: *std.Build,
    optimize: std.lang.Optimize,
    gooey: *std.Build.Dependency,
    build_options: *std.Build.Module,
    sdk: []const u8,
    destination: Destination,
    app: App,
) std.Build.LazyPath {
    const module = addAppModule(b, optimize, gooey, build_options, sdk, destination, app);
    switch (destination) {
        .simulator => {
            const exe = b.addExecutable(.{ .name = app.name, .root_module = module });
            return exe.getEmittedBin();
        },
        .device => {
            const object = b.addObject(.{ .name = app.name, .root_module = module });
            object.bundle_compiler_rt = true;
            const link = b.addSystemCommand(&.{
                "xcrun",                       "--sdk",  "iphoneos", "clang", "-arch", "arm64",
                "-miphoneos-version-min=18.0", "-lobjc",
            });
            for (frameworks) |framework| link.addArgs(&.{ "-framework", framework });
            link.addFileArg(object.getEmittedBin());
            link.addArg("-o");
            return link.addOutputFileArg(app.name);
        },
    }
}

/// The bundle's files: the executable and a generated Info.plist.
fn addBundleFiles(
    b: *std.Build,
    exe: std.Build.LazyPath,
    destination: Destination,
    app: App,
) *std.Build.Step.WriteFile {
    const name = app.name;
    const bundle = b.addWriteFiles();
    _ = bundle.addCopyFile(exe, name);
    _ = bundle.add("Info.plist", b.fmt(info_plist, .{
        .bundle_id = app.bundle_id,
        .name = name,
        .platform = destination.plistPlatform(),
    }));
    return bundle;
}

/// Copies `bundle` to `<name>.app` and signs it with `sign_args`, plus `entitlements`
/// when given. WriteFiles output is shared cache content, so codesign rewrites a copy
/// owned by this step, never the cache.
fn addSignedCopy(
    b: *std.Build,
    bundle: *std.Build.Step.WriteFile,
    name: []const u8,
    sign_args: []const []const u8,
    entitlements: ?std.Build.LazyPath,
) std.Build.LazyPath {
    std.debug.assert(sign_args.len > 0);
    const copy = b.addSystemCommand(&.{"ditto"});
    copy.addDirectoryArg(bundle.getDirectory());
    const app = copy.addOutputDirectoryArg(b.fmt("{s}.app", .{name}));
    const sign = b.addSystemCommand(&.{ "codesign", "--force" });
    sign.addArgs(sign_args);
    if (entitlements) |path| {
        sign.addArg("--entitlements");
        sign.addFileArg(path);
    }
    sign.addDirectoryArg(app);
    // Later steps take the signed bundle: depend on the signature, not only the copy.
    const signed = b.addWriteFiles();
    signed.step.dependOn(&sign.step);
    return signed.addCopyDirectory(app, b.fmt("{s}.app", .{name}), .{});
}

/// Gooey's runtime classes configure the scene, so the manifest only opts into the scene
/// lifecycle with one scene: iOS Gooey apps have one window.
const info_plist =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
    \\ "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    \\<plist version="1.0">
    \\<dict>
    \\    <key>CFBundleIdentifier</key><string>{[bundle_id]s}</string>
    \\    <key>CFBundleExecutable</key><string>{[name]s}</string>
    \\    <key>CFBundleName</key><string>{[name]s}</string>
    \\    <key>CFBundlePackageType</key><string>APPL</string>
    \\    <key>CFBundleVersion</key><string>1</string>
    \\    <key>CFBundleShortVersionString</key><string>0.1</string>
    \\    <key>CFBundleSupportedPlatforms</key><array><string>{[platform]s}</string></array>
    \\    <key>LSRequiresIPhoneOS</key><true/>
    \\    <key>MinimumOSVersion</key><string>18.0</string>
    \\    <key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array>
    \\    <key>UILaunchScreen</key><dict/>
    \\    <key>CADisableMinimumFrameDurationOnPhone</key><true/>
    \\    <key>UISupportedInterfaceOrientations</key>
    \\    <array>
    \\        <string>UIInterfaceOrientationPortrait</string>
    \\        <string>UIInterfaceOrientationLandscapeLeft</string>
    \\        <string>UIInterfaceOrientationLandscapeRight</string>
    \\    </array>
    \\    <key>UIApplicationSceneManifest</key>
    \\    <dict>
    \\        <key>UIApplicationSupportsMultipleScenes</key><false/>
    \\    </dict>
    \\</dict>
    \\</plist>
    \\
;
