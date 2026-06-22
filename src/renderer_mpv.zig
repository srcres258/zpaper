//! mpv-based video wallpaper renderer backend.
//!
//! Integrates libmpv with EGL/OpenGL rendering via mpv's render API.
//! Uses Linux eventfd for wakeup notifications from the mpv render thread.

const std = @import("std");
const util = @import("util.zig");
const log = @import("log.zig");
const egl_mod = @import("egl.zig");
const output_mod = @import("output.zig");

const EglState = egl_mod.EglState;
const Output = output_mod.Output;

const c = @cImport({
    @cInclude("mpv/client.h");
    @cInclude("mpv/render.h");
    @cInclude("mpv/render_gl.h");
});

/// eglGetProcAddress — resolved at link time from libEGL.
/// Declared as extern to avoid pulling in EGL platform headers.
extern fn eglGetProcAddress(procname: [*c]const u8) callconv(.c) ?*anyopaque;

/// Wrapper adapting eglGetProcAddress to mpv's get_proc_address callback signature:
///   void *(*get_proc_address)(void *ctx, const char *name)
fn eglGetProcWrapper(ctx: ?*anyopaque, name: [*c]const u8) callconv(.c) ?*anyopaque {
    _ = ctx;
    return eglGetProcAddress(name);
}

/// Wakeup callback for mpv render context updates.
/// MUST NOT call any mpv API functions — only writes to eventfd.
/// Called from mpv's internal thread when a new video frame is available.
fn wakeupCallback(userdata: ?*anyopaque) callconv(.c) void {
    const fd: std.posix.fd_t = @intCast(@intFromPtr(userdata));
    const one: u64 = 1;
    _ = std.os.linux.write(@intCast(fd), @ptrCast(&one), @sizeOf(u64));
}

pub const MpvRenderer = struct {
    handle: ?*c.mpv_handle,
    render_ctx: ?*c.mpv_render_context,
    wakeup_fd: i32,

    /// Select the mpv hwdec mode used for startup.
    /// When a render_device is forced, disable hwdec probing entirely to
    /// prevent libmpv from opening an unrelated DRM render node.
    pub fn hwdecMode(render_device: ?[]const u8) []const u8 {
        return if (render_device != null) "no" else "auto-safe";
    }

    /// Initialize mpv and create an OpenGL render context.
    ///
    /// Flow: mpv_create → set options → mpv_initialize → create render context
    /// → set wakeup callback → load file
    pub fn init(file_path: []const u8, render_device: ?[]const u8) !MpvRenderer {
        // Create eventfd for wakeup notifications
        const wakeup_fd = try util.createEventfd(0);
        errdefer util.closeFd(wakeup_fd);

        const c_path = try std.heap.page_allocator.dupeZ(u8, file_path);
        defer std.heap.page_allocator.free(c_path);

        // 1. Create mpv handle
        const handle = c.mpv_create() orelse return error.MpvCreateFailed;
        errdefer c.mpv_destroy(handle);

        // 2. Set options before initialization
        _ = c.mpv_set_option_string(handle, "vo", "libmpv");
        const hwdec = hwdecMode(render_device);
        const hwdec_z = try std.heap.page_allocator.dupeZ(u8, hwdec);
        defer std.heap.page_allocator.free(hwdec_z);
        if (render_device) |device_path| {
            log.info("mpv: render_device={s}; forcing hwdec=no to avoid cross-GPU probing", .{device_path});
        } else {
            log.info("mpv: no render_device set; using hwdec=auto-safe", .{});
        }
        _ = c.mpv_set_option_string(handle, "hwdec", hwdec_z.ptr);
        _ = c.mpv_set_option_string(handle, "loop-file", "inf");
        _ = c.mpv_set_option_string(handle, "audio", "no");

        // 3. Initialize mpv
        if (c.mpv_initialize(handle) < 0) return error.MpvInitFailed;

        // 4. Create render context with OpenGL/EGL backend
        const gl_params = c.mpv_opengl_init_params{
            .get_proc_address = eglGetProcWrapper,
            .get_proc_address_ctx = null,
        };
        const advanced: c_int = 1;

        var params: [4]c.mpv_render_param = undefined;
        params[0] = .{
            .type = c.MPV_RENDER_PARAM_API_TYPE,
            .data = @constCast(@ptrCast("opengl")),
        };
        params[1] = .{
            .type = c.MPV_RENDER_PARAM_OPENGL_INIT_PARAMS,
            .data = @constCast(@ptrCast(&gl_params)),
        };
        params[2] = .{
            .type = c.MPV_RENDER_PARAM_ADVANCED_CONTROL,
            .data = @constCast(@ptrCast(&advanced)),
        };
        params[3] = .{
            .type = c.MPV_RENDER_PARAM_INVALID,
            .data = null,
        };

        var render_ctx: ?*c.mpv_render_context = undefined;
        if (c.mpv_render_context_create(&render_ctx, handle, &params) < 0) {
            return error.MpvRenderContextCreateFailed;
        }
        errdefer c.mpv_render_context_free(render_ctx);

        // 5. Set wakeup callback — writes to eventfd on new frames
        c.mpv_render_context_set_update_callback(
            render_ctx,
            wakeupCallback,
            @ptrFromInt(@as(usize, @intCast(wakeup_fd))),
        );

        // 6. Load the video file
        const cmd = [_][*c]const u8{
            "loadfile",
            c_path.ptr,
            null,
        };
        if (c.mpv_command(handle, @constCast(&cmd)) < 0) {
            return error.MpvLoadFileFailed;
        }

        log.info("mpv: loaded video file: {s}", .{file_path});

        return MpvRenderer{
            .handle = handle,
            .render_ctx = render_ctx,
            .wakeup_fd = wakeup_fd,
        };
    }

    /// Destroy mpv resources in reverse order of creation:
    /// render context → mpv handle → eventfd
    pub fn deinit(self: *MpvRenderer) void {
        if (self.render_ctx) |ctx| {
            c.mpv_render_context_free(ctx);
            self.render_ctx = null;
        }
        if (self.handle) |handle| {
            c.mpv_destroy(handle);
            self.handle = null;
        }
        util.closeFd(self.wakeup_fd);
        self.wakeup_fd = -1;
    }

    /// Render a new video frame to `output` using the shared `egl` state.
    /// Handles eglMakeCurrent internally; the caller must eglSwapBuffers
    /// after this returns.
    pub fn render(self: *MpvRenderer, egl: *EglState, output: *Output) !void {
        // Bind the shared GL context to this output's surface.
        try egl_mod.makeCurrent(egl, output);

        // Set up render parameters.
        const fbo = c.mpv_opengl_fbo{
            .fbo = 0, // default framebuffer (current EGL surface)
            .w = @intCast(output.width),
            .h = @intCast(output.height),
            .internal_format = 0,
        };
        const flip_y: c_int = 1; // mpv renders upside-down by default
        const block_for_target_time: c_int = 0;

        var rparams: [4]c.mpv_render_param = undefined;
        rparams[0] = .{
            .type = c.MPV_RENDER_PARAM_OPENGL_FBO,
            .data = @constCast(@ptrCast(&fbo)),
        };
        rparams[1] = .{
            .type = c.MPV_RENDER_PARAM_FLIP_Y,
            .data = @constCast(@ptrCast(&flip_y)),
        };
        rparams[2] = .{
            .type = c.MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME,
            .data = @constCast(@ptrCast(&block_for_target_time)),
        };
        rparams[3] = .{
            .type = c.MPV_RENDER_PARAM_INVALID,
            .data = null,
        };

        if (c.mpv_render_context_render(self.render_ctx, &rparams) < 0) {
            return error.MpvRenderFailed;
        }
    }

    /// Process pending mpv events (non-blocking, timeout=0).
    /// Should be called after the eventfd is signaled.
    pub fn processEvents(self: *const MpvRenderer) void {
        while (true) {
            const event = c.mpv_wait_event(self.handle, 0) orelse break;
            switch (event.*.event_id) {
                c.MPV_EVENT_NONE => break,
                c.MPV_EVENT_SHUTDOWN => {
                    log.debug("mpv: shutdown event", .{});
                    break;
                },
                c.MPV_EVENT_FILE_LOADED => {
                    log.info("mpv: file loaded", .{});
                },
                c.MPV_EVENT_END_FILE => {
                    const end_file: *c.mpv_event_end_file = @ptrCast(@alignCast(event.*.data));
                    log.info("mpv: end of file (reason={d})", .{end_file.reason});
                },
                c.MPV_EVENT_VIDEO_RECONFIG => {
                    log.info("mpv: video reconfig", .{});
                },
                else => {},
            }
        }
    }

    /// Consume libmpv's update notification and report whether a fresh frame is
    /// ready to be rendered on all outputs.
    pub fn update(self: *MpvRenderer) !bool {
        const flags = c.mpv_render_context_update(self.render_ctx);
        if (flags < 0) return error.MpvUpdateFailed;
        return (flags & c.MPV_RENDER_UPDATE_FRAME) != 0;
    }
};
