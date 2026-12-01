const std = @import("std");

const fonts = [_][2][]const u8{
    .{ "font-sans", "Geist-Regular" },
    .{ "font-sans-medium", "Geist-Medium" },
    .{ "font-sans-semibold", "Geist-SemiBold" },
    .{ "font-mono", "GeistMono-Regular" },
    .{ "font-mono-medium", "GeistMono-Medium" },
    .{ "font-serif", "GeistSerif-Regular" },
    .{ "font-pixel", "GeistPixel-Square" },
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const os = target.result.os.tag;
    const strip = b.option(bool, "strip", "Strip symbols (default: on for release builds)") orelse (optimize != .debug);

    // nanoui's CPU renderer and own text shaping, as on Linux and Windows.
    const portable = b.option(bool, "portable", "Use nanoui's portable CPU renderer") orelse false;
    const nanoui = b.dependency("nanoui", .{ .target = target, .optimize = optimize, .portable = portable });
    // nanoui links WebKit for its optional web pages. Clover makes none, so
    // the framework is neither linked nor loaded.
    if (os == .macos) _ = nanoui.module("nanoui").frameworks.orderedRemove("WebKit");
    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = true,
        .imports = &.{.{ .name = "nanoui", .module = nanoui.module("nanoui") }},
    });
    addAssets(b, module);
    addSpeech(b, module, target, optimize);
    linkCore(module, os);
    const exe = b.addExecutable(.{ .name = "clover", .root_module = module });
    if (os == .windows) exe.subsystem = .windows;
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run Clover").dependOn(&run.step);

    const test_step = b.step("test", "Run all tests");
    const shots = b.option(bool, "shots", "Rerun tests so CLOVER_SHOTS pictures are written") orelse false;
    for ([_][]const u8{ "src/tests.zig", "src/ui_tests.zig", "src/agent_tests.zig" }) |root| {
        const m = b.createModule(.{
            .root_source_file = b.path(root),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "nanoui", .module = nanoui.module("nanoui") }},
        });
        addAssets(b, m);
        addSpeech(b, m, target, optimize);
        linkCore(m, os);
        const t = b.addTest(.{ .root_module = m });
        const run_test = b.addRunArtifact(t);
        // Pictures are a side effect: run even when nothing changed.
        if (shots) run_test.has_side_effects = true;
        test_step.dependOn(&run_test.step);
    }
}

fn addAssets(b: *std.Build, m: *std.Build.Module) void {
    for (fonts) |f| m.addAnonymousImport(f[0], .{ .root_source_file = b.path(b.fmt("assets/fonts/{s}.ttf", .{f[1]})) });
}

/// The types of sherpa-onnx's C API (voice input). Only its header is built
/// in: the libraries are downloaded when asked for and opened at run time.
fn addSpeech(b: *std.Build, m: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.lang.OptimizeMode) void {
    const header = b.addTranslateC(.{ .root_source_file = b.path("vendor/sherpa-onnx/c-api.h"), .target = target, .optimize = optimize });
    m.addImport("sherpa", header.createModule());
}

/// The system libraries the code below the UI calls.
fn linkCore(m: *std.Build.Module, os: std.Target.Os.Tag) void {
    switch (os) {
        .macos => {
            m.linkFramework("Security", .{});
            m.linkFramework("CoreFoundation", .{});
        },
        .windows => {
            m.linkSystemLibrary("winhttp", .{});
            m.linkSystemLibrary("advapi32", .{});
        },
        else => {},
    }
}
