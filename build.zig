const std = @import("std");
const Build = std.Build;

const Scanner = @import("wayland").Scanner;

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
    const exe = b.addExecutable(.{
        .name = "zpaper",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });

    // Make the generated wayland bindings importable as `@import("wayland")`
    exe.root_module.addImport("wayland", wayland_mod);

    // Include path for bundled C headers (stb_image.h)
    exe.root_module.addIncludePath(b.path("deps/"));

    // Compile stb_image implementation (single-header C library)
    exe.root_module.addCSourceFile(.{ .file = b.path("src/stb_image_impl.c"), .flags = &.{} });

    // System libraries via pkg-config (Zig 0.16 API: root_module.linkSystemLibrary)
    exe.root_module.linkSystemLibrary("wayland-client", .{});
    exe.root_module.linkSystemLibrary("wayland-egl", .{});
    // EGL + GLESv2 on NixOS come from libglvnd
    exe.root_module.linkSystemLibrary("egl", .{});
    exe.root_module.linkSystemLibrary("glesv2", .{});
    // mpv for video wallpaper rendering
    exe.root_module.linkSystemLibrary("mpv", .{});

    // ── install & run ───────────────────────────────────────────────
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());

    const run_step = b.step("run", "Run zpaper");
    run_step.dependOn(&run_cmd.step);

    if (b.args) |args| {
        run_cmd.addArgs(args);
    }
}
