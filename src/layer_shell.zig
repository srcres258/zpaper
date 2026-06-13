//! zwlr_layer_shell_v1 surface creation.
//!
//! Creates a layer surface that fills the entire output (anchor all edges),
//! uses exclusive_zone=-1 to sit behind normal windows, disables keyboard
//! interactivity, and provides an empty input region so mouse events pass
//! through to clients below.
const std = @import("std");
const log = @import("log.zig");
const output_mod = @import("output.zig");
const Output = output_mod.Output;

const wayland_mod = @import("wayland");
const wl = wayland_mod.client.wl;
const zwlr = wayland_mod.client.zwlr;

/// Create a full-screen background layer surface for the given output.
///
/// Flow:
///   1. Create wl_surface via compositor.
///   2. Create zwlr_layer_surface_v1 (background layer) via layer_shell.
///   3. Set anchor=all, exclusive_zone=-1, keyboard_interactivity=none.
///   4. Set empty input region (0×0 wl_region).
///   5. Commit and wait for configure → ACK with serial → commit again.
///
/// The EGL window/surface are NOT created here; they are deferred until the
/// first configure event with non-zero dimensions (Task 8).
pub fn createLayerSurface(
    output: *Output,
    layer_shell: *zwlr.LayerShellV1,
    compositor: *wl.Compositor,
) !void {
    const surface = try compositor.createSurface();
    errdefer surface.destroy();

    const layer_surface = try layer_shell.getLayerSurface(surface, output.wl_output, .background, "zpaper");
    errdefer layer_surface.destroy();

    // Listen for configure / closed events on this layer surface.
    layer_surface.setListener(*Output, layerSurfaceListener, output);

    // Anchor to all four edges → surface fills the entire output.
    layer_surface.setAnchor(.{ .top = true, .bottom = true, .left = true, .right = true });

    // exclusive_zone = -1 means "below normal windows, do not reserve space".
    layer_surface.setExclusiveZone(-1);

    // No keyboard focus — wallpaper does not need input.
    layer_surface.setKeyboardInteractivity(.none);

    // Empty input region: mouse events pass through to windows below.
    const region = try compositor.createRegion();
    defer region.destroy();
    region.add(0, 0, 0, 0);
    surface.setInputRegion(region);

    // Initial commit with zero-size. The compositor will respond with a
    // configure event carrying the actual output dimensions.
    layer_surface.setSize(0, 0);
    surface.commit();

    output.surface = surface;
    output.layer_surface = layer_surface;

    log.debug("layer surface created for output {s}", .{output.name orelse "(unnamed)"});
}

/// Listener for zwlr_layer_surface_v1 events.
fn layerSurfaceListener(
    layer_surface: *zwlr.LayerSurfaceV1,
    event: zwlr.LayerSurfaceV1.Event,
    output: *Output,
) void {
    switch (event) {
        .configure => |data| {
            // Ignore stale configure events (serial must be > last processed).
            if (data.serial <= output.serial) return;
            output.serial = data.serial;

            // Guard: do NOT create EGL surface for 0×0 configure.
            if (data.width > 0 and data.height > 0) {
                output.width = @intCast(data.width);
                output.height = @intCast(data.height);
                output.configured = true;
            }

            // ACK the configure so the compositor knows we are ready.
            layer_surface.ackConfigure(data.serial);
            // Commit the surface to apply the configure.
            if (output.surface) |s| {
                s.commit();
            }
        },
        .closed => {
            log.debug("layer surface closed for output {s} — marking for cleanup", .{
                output.name orelse "(unnamed)",
            });
            output.configured = false;
        },
    }
}
