const std = @import("std");
const Build = std.Build;

const Scanner = @import("wayland").Scanner;

fn configureModule(b: *Build, module: *Build.Module, wayland_mod: *Build.Module) void {
    module.addImport("wayland", wayland_mod);
    module.addIncludePath(b.path("deps/"));
    module.addCSourceFile(.{ .file = b.path("src/stb_image_impl.c"), .flags = &.{} });
    module.linkSystemLibrary("wayland-client", .{});
    module.linkSystemLibrary("wayland-egl", .{});
    module.linkSystemLibrary("egl", .{});
    module.linkSystemLibrary("glesv2", .{});
    module.linkSystemLibrary("mpv", .{});
}

pub fn build(b: *Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // ── zig-wayland scanner ─────────────────────────────────────────
    // Scanner auto-discovers wayland.xml via:
    //   pkg-config --variable=pkgdatadir wayland-scanner
    // which on NixOS returns the wayland data dir containing wayland.xml.
    const scanner = Scanner.create(b, .{});

    // Add vendored protocol XML files.
    scanner.addCustomProtocol(b.path("protocols/wlr-layer-shell-unstable-v1.xml"));
    scanner.addCustomProtocol(b.path("protocols/xdg-shell.xml"));

    // Generate bindings for core wayland interfaces.
    // The scanner also auto-generates child interfaces (e.g. wl_pointer,
    // wl_keyboard for wl_seat, and zwlr_layer_surface_v1 for zwlr_layer_shell_v1).
    scanner.generate("wl_compositor", 5);
    scanner.generate("wl_shm", 1);
    scanner.generate("wl_output", 4);
    scanner.generate("wl_seat", 7);
    scanner.generate("zwlr_layer_shell_v1", 4);
    // xdg_wm_base is required because zwlr_layer_surface_v1.get_popup
    // references xdg_popup (an xdg-shell type).
    scanner.generate("xdg_wm_base", 4);

    // Module wrapping the generated protocol bindings
    const wayland_mod = b.createModule(.{
        .root_source_file = scanner.result,
    });

    // ── executable ──────────────────────────────────────────────────
    const exe_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    configureModule(b, exe_module, wayland_mod);

    const exe = b.addExecutable(.{
        .name = "zpaper",
        .root_module = exe_module,
    });

    const test_module = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    configureModule(b, test_module, wayland_mod);

    const tests = b.addTest(.{
        .root_module = test_module,
    });

    // ── install & run ───────────────────────────────────────────────
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());

    const run_step = b.step("run", "Run zpaper");
    run_step.dependOn(&run_cmd.step);

    const test_cmd = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&test_cmd.step);

    if (b.args) |args| {
        run_cmd.addArgs(args);
    }
}
