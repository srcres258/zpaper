//! Abstract renderer interface for pluggable backends.
//!
//! The Renderer tagged union dispatches to:
//!  - mpv: video wallpaper via libmpv + EGL/OpenGL
//!  - image: still image wallpaper via stb_image + GLES2

const std = @import("std");
const renderer_mpv = @import("renderer_mpv.zig");
const renderer_image = @import("renderer_image.zig");
const egl_mod = @import("egl.zig");
const output_mod = @import("output.zig");
const cli = @import("cli.zig");

const EglState = egl_mod.EglState;
const Output = output_mod.Output;

pub const Backend = enum { mpv, image };

pub const Renderer = union(Backend) {
    mpv: renderer_mpv.MpvRenderer,
    image: renderer_image.ImageRenderer,

    /// Create a renderer for the given backend and input file.
    pub fn init(backend: Backend, file_path: []const u8, mode: cli.Mode, render_device: ?[]const u8) !Renderer {
        return switch (backend) {
            .mpv => .{ .mpv = try renderer_mpv.MpvRenderer.init(file_path, render_device) },
            .image => .{ .image = try renderer_image.ImageRenderer.init(file_path, mode) },
        };
    }

    /// Tear down the renderer backend and release resources.
    pub fn deinit(self: *Renderer) void {
        switch (self.*) {
            .mpv => |*mpv| mpv.deinit(),
            .image => |*img| img.deinit(),
        }
    }

    /// Render one frame to `output` using the shared `egl` state.
    /// The mpv backend handles eglMakeCurrent internally; the image backend
    /// expects the caller to have called eglMakeCurrent first.
    /// Callers only need to eglSwapBuffers after this returns.
    pub fn render(self: *Renderer, egl: *EglState, output: *Output) !void {
        switch (self.*) {
            .mpv => |*mpv| try mpv.render(egl, output),
            .image => |*img| {
                // Image renderer needs the GL context to be current.
                try egl_mod.makeCurrent(egl, output);
                img.render(output.width, output.height);
            },
        }
    }

    /// Return the eventfd filedescriptor for mpv wakeup notifications.
    /// Returns -1 for non-mpv backends (no wakeup mechanism needed).
    pub fn getWakeupFd(self: *const Renderer) i32 {
        return switch (self.*) {
            .mpv => |mpv| mpv.wakeup_fd,
            .image => -1,
        };
    }

    /// Process pending backend events (non-blocking).
    pub fn processEvents(self: *const Renderer) void {
        switch (self.*) {
            .mpv => |mpv| mpv.processEvents(),
            .image => {},
        }
    }

    /// Consume a backend wakeup and report whether a fresh frame is ready.
    /// Image backends do not have asynchronous frame production.
    pub fn update(self: *Renderer) !bool {
        return switch (self.*) {
            .mpv => |*mpv| try mpv.update(),
            .image => false,
        };
    }
};
