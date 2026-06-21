//! EGL context creation and OpenGL ES rendering for zpaper.
//!
//! Creates a single shared EGL context from the Wayland display,
//! then creates per-output EGL surfaces backed by wl_egl_window.
//! All rendering is performed through the shared context.
const std = @import("std");
const log = @import("log.zig");
const wayland_mod = @import("wayland");
const wl = wayland_mod.client.wl;
const Output = @import("output.zig").Output;

const c = @cImport({
    @cInclude("EGL/egl.h");
    @cInclude("GLES2/gl2.h");
    @cInclude("stdlib.h");
});

pub fn normalizeDevicePath(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);

    var resolved: [std.fs.max_path_bytes]u8 = undefined;
    const real = std.c.realpath(path_z.ptr, &resolved) orelse {
        const err_code = std.c._errno().*;
        log.err("failed to resolve render_device path '{s}': errno={d}", .{ path, err_code });
        return error.InvalidRenderDevicePath;
    };
    return allocator.dupe(u8, std.mem.span(real));
}

fn deriveDriPrimeTag(allocator: std.mem.Allocator, requested_device: []const u8, normalized_device: []const u8) ![]const u8 {
    const requested_base = std.fs.path.basename(requested_device);
    if (std.mem.startsWith(u8, requested_base, "pci-") and std.mem.endsWith(u8, requested_base, "-render")) {
        const trimmed = requested_base[0 .. requested_base.len - "-render".len];
        var tag = try allocator.alloc(u8, trimmed.len);
        for (trimmed, 0..) |ch, i| {
            tag[i] = switch (ch) {
                ':', '.' => '_',
                else => ch,
            };
        }
        return tag;
    }

    const dev_base = std.fs.path.basename(normalized_device);
    const sysfs_path = try std.fs.path.join(allocator, &.{ "/sys/class/drm", dev_base, "device" });
    defer allocator.free(sysfs_path);

    const sysfs_path_z = try allocator.dupeZ(u8, sysfs_path);
    defer allocator.free(sysfs_path_z);

    var resolved: [std.fs.max_path_bytes]u8 = undefined;
    const real = std.c.realpath(sysfs_path_z.ptr, &resolved) orelse {
        const err_code = std.c._errno().*;
        log.err("failed to resolve DRM sysfs path '{s}': errno={d}", .{ sysfs_path, err_code });
        return error.InvalidRenderDevicePath;
    };

    const sysfs_base = std.fs.path.basename(std.mem.span(real));
    if (sysfs_base.len == 0) return error.InvalidRenderDevicePath;

    var tag = try allocator.alloc(u8, "pci-".len + sysfs_base.len);
    @memcpy(tag[0.."pci-".len], "pci-");
    for (sysfs_base, 0..) |ch, i| {
        tag["pci-".len + i] = switch (ch) {
            ':', '.' => '_',
            else => ch,
        };
    }
    return tag;
}

fn applyRenderDevice(allocator: std.mem.Allocator, render_device: []const u8) !void {
    const normalized = try normalizeDevicePath(allocator, render_device);
    defer allocator.free(normalized);

    const dri_prime = try deriveDriPrimeTag(allocator, render_device, normalized);
    defer allocator.free(dri_prime);

    const dri_prime_z = try allocator.dupeZ(u8, dri_prime);
    defer allocator.free(dri_prime_z);

    if (c.setenv("DRI_PRIME", dri_prime_z.ptr, 1) != 0) {
        const err_code = std.c._errno().*;
        log.err("failed to set DRI_PRIME for render_device '{s}': errno={d}", .{ render_device, err_code });
        return error.DriPrimeSetFailed;
    }

    log.info("selected render_device {s} -> DRI_PRIME={s}", .{ normalized, dri_prime });
}

// ── EGL display + shared context ──────────────────────────────────

/// Holds the EGL display connection, a chosen framebuffer config,
/// and a single shared GLES2 context used across all outputs.
pub const EglState = struct {
    display: c.EGLDisplay,
    config: c.EGLConfig,
    context: c.EGLContext,

    /// Initialise EGL from a connected Wayland display.
    /// Performs display acquisition, initialisation, API binding,
    /// config selection, and context creation.
    pub fn init(wl_display: *wl.Display, render_device: ?[]const u8) !EglState {
        if (render_device) |requested_device| {
            try applyRenderDevice(std.heap.page_allocator, requested_device);
        }

        const display = c.eglGetDisplay(@ptrCast(wl_display));

        if (display == c.EGL_NO_DISPLAY) {
            const err_code = c.eglGetError();
            log.err("eglGetDisplay failed: 0x{x}", .{@as(u32, @intCast(err_code))});
            return error.EglGetDisplayFailed;
        }

        var egl = EglState{
            .display = display,
            .config = undefined,
            .context = c.EGL_NO_CONTEXT,
        };
        errdefer egl.deinit();

        // Initialise EGL, querying the version we get.
        var major: c.EGLint = 0;
        var minor: c.EGLint = 0;
        if (c.eglInitialize(display, &major, &minor) == c.EGL_FALSE) {
            const err_code = c.eglGetError();
            log.err("eglInitialize failed: 0x{x}", .{@as(u32, @intCast(err_code))});
            return error.EglInitializeFailed;
        }
        log.info("EGL {d}.{d} initialised", .{ major, minor });

        // Bind OpenGL ES API (not desktop GL).
        if (c.eglBindAPI(c.EGL_OPENGL_ES_API) == c.EGL_FALSE) {
            const err_code = c.eglGetError();
            log.err("eglBindAPI failed: 0x{x}", .{@as(u32, @intCast(err_code))});
            return error.EglBindApiFailed;
        }

        // Choose a config: RGBA 8888, ES2 renderable.
        const config_attrs = [_]c.EGLint{
            c.EGL_RENDERABLE_TYPE, c.EGL_OPENGL_ES2_BIT,
            c.EGL_RED_SIZE,         8,
            c.EGL_GREEN_SIZE,       8,
            c.EGL_BLUE_SIZE,        8,
            c.EGL_NONE,
        };
        var config: c.EGLConfig = undefined;
        var num_configs: c.EGLint = 0;
        if (c.eglChooseConfig(display, &config_attrs, &config, 1, &num_configs) == c.EGL_FALSE or
            num_configs == 0)
        {
            const err_code = c.eglGetError();
            log.err("eglChooseConfig failed: 0x{x}, num_configs={d}", .{ @as(u32, @intCast(err_code)), num_configs });
            return error.EglChooseConfigFailed;
        }

        // Create a shared GLES2 context.
        const ctx_attrs = [_]c.EGLint{
            c.EGL_CONTEXT_CLIENT_VERSION, 2,
            c.EGL_NONE,
        };
        const context = c.eglCreateContext(display, config, c.EGL_NO_CONTEXT, &ctx_attrs);
        if (context == c.EGL_NO_CONTEXT) {
            const err_code = c.eglGetError();
            log.err("eglCreateContext failed: 0x{x}", .{@as(u32, @intCast(err_code))});
            return error.EglCreateContextFailed;
        }

        egl.config = config;
        egl.context = context;
        return egl;
    }

    /// Tear down the EGL context and display connection.
    /// Safe to call multiple times.
    pub fn deinit(self: *EglState) void {
        if (self.context != c.EGL_NO_CONTEXT) {
            _ = c.eglDestroyContext(self.display, self.context);
            self.context = c.EGL_NO_CONTEXT;
        }
        if (self.display != c.EGL_NO_DISPLAY) {
            _ = c.eglTerminate(self.display);
            self.display = c.EGL_NO_DISPLAY;
        }
    }
};

// ── Per-output surface management ─────────────────────────────────

/// Create a wl_egl_window + EGLSurface pair for an output.
/// Stores both handles on the Output struct.
/// The caller must ensure output.width and output.height are valid (>0).
pub fn createEglSurface(egl: *EglState, output: *Output, wl_surface: *wl.Surface) !void {
    if (output.width <= 0 or output.height <= 0) {
        log.err("createEglSurface: output has invalid size ({d}x{d})", .{ output.width, output.height });
        return error.InvalidOutputSize;
    }

    // Create the native Wayland EGL window.
    const egl_window = try wl.EglWindow.create(
        wl_surface,
        @intCast(output.width),
        @intCast(output.height),
    );
    errdefer egl_window.destroy();

    // Create an EGL surface backed by the wl_egl_window.
    // EGLNativeWindowType is c_ulong per eglplatform.h (uintptr_t path).
    const surface = c.eglCreateWindowSurface(
        egl.display,
        egl.config,
        @intCast(@intFromPtr(egl_window)),
        null, // no additional attribs
    );
    if (surface == c.EGL_NO_SURFACE) {
        const err_code = c.eglGetError();
        log.err("eglCreateWindowSurface failed: 0x{x}", .{@as(u32, @intCast(err_code))});
        return error.EglCreateWindowSurfaceFailed;
    }

    // Store as opaque pointers; Output.egl_window/egl_surface are ?*anyopaque.
    output.egl_window = @ptrFromInt(@intFromPtr(egl_window));
    output.egl_surface = surface;
}

/// Destroy the EGLSurface + wl_egl_window for an output.
pub fn destroyEglSurface(egl: *EglState, output: *Output) void {
    if (output.egl_surface) |surf| {
        if (c.eglDestroySurface(egl.display, surf) == c.EGL_FALSE) {
            log.warn("eglDestroySurface returned error", .{});
        }
        output.egl_surface = null;
    }
    if (output.egl_window) |win| {
        const ew: *wl.EglWindow = @ptrFromInt(@intFromPtr(win));
        ew.destroy();
        output.egl_window = null;
    }
}

// ── Rendering ─────────────────────────────────────────────────────

/// Make the shared EGL context current for the given output's surface.
/// Must be called before any GL commands targeting this output.
pub fn makeCurrent(egl: *EglState, output: *Output) !void {
    const surf: c.EGLSurface = @ptrCast(output.egl_surface orelse {
        log.err("makeCurrent: output has no EGL surface", .{});
        return error.NoEglSurface;
    });

    if (c.eglMakeCurrent(egl.display, surf, surf, egl.context) == c.EGL_FALSE) {
        const err_code = c.eglGetError();
        log.err("eglMakeCurrent failed: 0x{x}", .{@as(u32, @intCast(err_code))});
        return error.EglMakeCurrentFailed;
    }
}

/// Release the current EGL context from all surfaces on this display.
/// Called before tearing down surfaces to avoid leaving a dangling
/// current-surface binding.  Safe to call even if nothing is current.
pub fn makeCurrentNone(egl: *EglState) void {
    _ = c.eglMakeCurrent(egl.display, c.EGL_NO_SURFACE, c.EGL_NO_SURFACE, c.EGL_NO_CONTEXT);
}

/// Clear the current surface to a deep blue colour.
/// The caller must have called makeCurrent() first.
pub fn renderClear(output: *Output) void {
    _ = output; // reserved for future per-output colour
    c.glClearColor(0.0, 0.0, 0.5, 1.0); // deep blue
    c.glClear(c.GL_COLOR_BUFFER_BIT);
}

/// Swap buffers for the given output, presenting the rendered frame.
pub fn swapBuffers(egl: *EglState, output: *Output) !void {
    const surf: c.EGLSurface = @ptrCast(output.egl_surface orelse {
        log.err("swapBuffers: output has no EGL surface", .{});
        return error.NoEglSurface;
    });

    if (c.eglSwapBuffers(egl.display, surf) == c.EGL_FALSE) {
        const err_code = c.eglGetError();
        log.err("eglSwapBuffers failed: 0x{x}", .{@as(u32, @intCast(err_code))});
        return error.EglSwapBuffersFailed;
    }
}

/// Handle output resize: update the native window size and GL viewport.
/// Makes the output surface current so that glViewport applies to it.
pub fn resize(egl: *EglState, output: *Output) !void {
    const win: *wl.EglWindow = @ptrCast(output.egl_window orelse {
        log.err("resize: output has no EGL window", .{});
        return error.NoEglWindow;
    });

    // Notify the native EGL window of the new dimensions.
    win.resize(
        @intCast(output.width),
        @intCast(output.height),
        0,
        0,
    );

    // Synchronise the GL viewport with the new dimensions.
    try makeCurrent(egl, output);
    c.glViewport(0, 0, @intCast(output.width), @intCast(output.height));
}

// ── Error helper ──────────────────────────────────────────────────

/// Check for pending EGL errors and log them.
/// Returns the error code (EGL_SUCCESS = 0x3000 if none).
pub fn checkEglError() c.EGLint {
    const code = c.eglGetError();
    if (code != c.EGL_SUCCESS) {
        log.warn("EGL error: 0x{x}", .{@as(u32, @intCast(code))});
    }
    return code;
}
