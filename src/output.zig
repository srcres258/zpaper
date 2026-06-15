//! Wayland output (wl_output) management.
//!
//! Tracks per-monitor state including name, dimensions, scale factor,
//! and associated layer-shell surfaces for wallpaper rendering.
const std = @import("std");
const log = @import("log.zig");

const wayland_mod = @import("wayland");
const wl = wayland_mod.client.wl;
const zwlr = wayland_mod.client.zwlr;

/// Per-monitor state: wl_output + layer-surface + EGL surface for rendering.
pub const Output = struct {
    wl_output: *wl.Output,
    allocator: std.mem.Allocator,

    /// Human-readable output name (e.g. "HDMI-A-1"), dupe'd from the compositor.
    name: ?[]const u8,

    /// Current logical dimensions (px). Populated by the .mode event.
    width: i32,
    height: i32,

    /// Output scale factor (e.g. 1 or 2 for HiDPI).
    scale: i32,

    /// wl_surface backing the layer surface.
    surface: ?*wl.Surface,

    /// Pending wl_surface.frame callback while waiting for the compositor to
    /// present the last submitted frame.
    frame_callback: ?*wl.Callback,

    /// zwlr_layer_surface_v1 anchored to fill the output.
    layer_surface: ?*zwlr.LayerSurfaceV1,

    /// wl_egl_window – created on first non-zero configure. Null until then.
    egl_window: ?*anyopaque,
    /// EGLSurface – created on first non-zero configure. Null until then.
    egl_surface: ?*anyopaque,

    /// True after the compositor sends the first configure with non-zero dimensions.
    configured: bool,
    /// Set to true when repaint is needed (e.g. after mode change).
    needs_redraw: bool,

    /// Serial of the last configure event; used to detect stale configures.
    serial: u32,

    /// Allocate and initialize per-output state. Sets the wl_output
    /// event listener so that name / mode / scale / done events are
    /// processed asynchronously.
    pub fn init(wl_output: *wl.Output, allocator: std.mem.Allocator) !*Output {
        const self = try allocator.create(Output);
        errdefer allocator.destroy(self);

        self.* = .{
            .wl_output = wl_output,
            .allocator = allocator,
            .name = null,
            .width = 0,
            .height = 0,
            .scale = 1,
            .surface = null,
            .frame_callback = null,
            .layer_surface = null,
            .egl_window = null,
            .egl_surface = null,
            .configured = false,
            .needs_redraw = false,
            .serial = 0,
        };

        wl_output.setListener(*Output, outputListener, self);
        return self;
    }

    /// Destroy the layer surface, wl_surface, wl_output, free the name
    /// string, and free the Output allocation itself.
    pub fn deinit(self: *Output) void {
        if (self.frame_callback) |cb| {
            cb.destroy();
            self.frame_callback = null;
        }
        if (self.layer_surface) |ls| {
            ls.destroy();
            self.layer_surface = null;
        }
        if (self.surface) |s| {
            s.destroy();
            self.surface = null;
        }
        self.wl_output.destroy();
        if (self.name) |n| {
            self.allocator.free(n);
            self.name = null;
        }
        self.allocator.destroy(self);
    }

    /// Check whether this output matches a target name.
    /// - "ALL" matches every output.
    /// - Specific name (e.g. "DP-1", "HDMI-A-1") matches if `self.name` equals it.
    /// - NULL name (not yet received from compositor) never matches a specific target.
    pub fn matchesName(self: *const Output, target: []const u8) bool {
        if (std.mem.eql(u8, target, "ALL")) return true;
        if (self.name) |n| {
            return std.mem.eql(u8, n, target);
        }
        // Name not yet received — can't match a specific target.
        return false;
    }

    /// Request a frame callback so the compositor can signal when the surface
    /// is ready for another submitted frame.
    pub fn requestFrameCallback(self: *Output) !void {
        if (self.frame_callback != null) return;

        const surface = self.surface orelse return error.NoSurface;
        const callback = try surface.frame();
        callback.setListener(*Output, frameCallbackListener, self);
        self.frame_callback = callback;
    }

    /// Listener for wl_output events.
    fn outputListener(output: *wl.Output, event: wl.Output.Event, state: *Output) void {
        _ = output;
        switch (event) {
            .name => |data| {
                const owned = state.allocator.dupe(u8, std.mem.span(data.name)) catch |err| {
                    log.warn("failed to dupe output name: {s}", .{@errorName(err)});
                    return;
                };
                if (state.name) |old| state.allocator.free(old);
                state.name = owned;
            },
            .mode => |data| {
                // Only track the current mode (compositor may send preferred modes too).
                if (data.flags.current) {
                    state.width = data.width;
                    state.height = data.height;
                }
            },
            .scale => |data| {
                state.scale = data.factor;
            },
            .done => {
                log.debug("output {s}: {d}x{d}@{d}x", .{
                    state.name orelse "(unnamed)",
                    state.width,
                    state.height,
                    state.scale,
                });
            },
            else => {},
        }
    }

    fn frameCallbackListener(callback: *wl.Callback, event: wl.Callback.Event, output: *Output) void {
        switch (event) {
            .done => {
                callback.destroy();
                if (output.frame_callback == callback) {
                    output.frame_callback = null;
                }
            },
        }
    }
};
