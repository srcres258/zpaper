//! Wayland connection and global registry management.
//!
//! Connects to the compositor, enumerates globals via wl_registry,
//! and binds to core protocols (wl_compositor, zwlr_layer_shell_v1, wl_output).
//! For each discovered wl_output, an Output struct with a layer-shell surface
//! is created for wallpaper rendering.
const std = @import("std");
const log = @import("log.zig");
const output_mod = @import("output.zig");
const layer_shell_mod = @import("layer_shell.zig");
const Output = output_mod.Output;

const wayland_mod = @import("wayland");
const wl = wayland_mod.client.wl;
const zwlr = wayland_mod.client.zwlr;

/// Holds all Wayland connection state and discovered globals.
pub const WaylandState = struct {
    display: *wl.Display,
    registry: *wl.Registry,
    compositor: ?*wl.Compositor,
    layer_shell: ?*zwlr.LayerShellV1,
    outputs: std.ArrayList(*Output),
    running: bool,
    allocator: std.mem.Allocator,

    /// Connect to the Wayland compositor and obtain the registry.
    /// The caller must call discoverGlobals() after init() to
    /// receive and bind all global objects.
    pub fn init(allocator: std.mem.Allocator) !WaylandState {
        const display = try wl.Display.connect(null);
        errdefer display.disconnect();

        const registry = try display.getRegistry();
        errdefer registry.destroy();

        return WaylandState{
            .display = display,
            .registry = registry,
            .compositor = null,
            .layer_shell = null,
            .outputs = std.ArrayList(*Output).empty,
            .running = true,
            .allocator = allocator,
        };
    }

    /// Perform initial roundtrips to:
    ///   1. Receive and bind all globals (compositor, layer_shell, outputs).
    ///   2. Filter outputs by name (target_output).
    ///   3. Create layer-shell surfaces only for matching outputs.
    ///   4. Receive configure events to obtain output dimensions.
    ///
    /// `target_output` is the CLI --output argument: "ALL", "DP-1", etc.
    /// nil is treated as "ALL".
    pub fn discoverGlobals(self: *WaylandState, target_output: ?[]const u8) !void {
        const target = target_output orelse "ALL";

        // Register listener before roundtrip so we catch all globals.
        self.registry.setListener(*WaylandState, registryListener, self);

        // Roundtrip 1: discover and bind all globals.
        if (self.display.roundtrip() != .SUCCESS) {
            log.err("wayland roundtrip 1 failed", .{});
            return error.RoundtripFailed;
        }

        // Retry roundtrip if output names haven't arrived yet.
        // Some compositors delay wl_output.name events past the first roundtrip.
        if (!std.mem.eql(u8, target, "ALL")) {
            for (0..2) |_| {
                var all_named = true;
                for (self.outputs.items) |output| {
                    if (output.name == null) {
                        all_named = false;
                        break;
                    }
                }
                if (all_named) break;
                log.debug("output names not yet received, running extra roundtrip", .{});
                if (self.display.roundtrip() != .SUCCESS) {
                    log.err("wayland roundtrip (name retry) failed", .{});
                    return error.RoundtripFailed;
                }
            }
        }

        // Log summary of discovered globals.
        log.info("Wayland connection established", .{});
        if (self.compositor) |_| {
            log.info("  wl_compositor: bound", .{});
        } else {
            log.warn("  wl_compositor: not found (required)", .{});
        }
        if (self.layer_shell) |_| {
            log.info("  zwlr_layer_shell_v1: bound", .{});
        } else {
            log.warn("  zwlr_layer_shell_v1: not found (required for layer-shell)", .{});
        }
        log.info("  wl_output: {d} discovered", .{self.outputs.items.len});

        // ── Filter outputs by name ────────────────────────────────────
        // Remove outputs that don't match the target name.
        // Non-matching outputs are deinitialised (destroyed).
        {
            var i: usize = 0;
            while (i < self.outputs.items.len) {
                const output = self.outputs.items[i];
                if (output.matchesName(target)) {
                    i += 1;
                } else {
                    log.debug("skipping output {s} (target: {s})", .{
                        output.name orelse "(unnamed)", target,
                    });
                    // swapRemove replaces this slot with the last element,
                    // so don't increment i — the new element may also be a mismatch.
                    const removed = self.outputs.swapRemove(i);
                    removed.deinit();
                }
            }
        }

        const num_matched = self.outputs.items.len;
        if (num_matched == 0) {
            log.warn("no outputs match target '{s}'; nothing to render", .{target});
            return;
        }
        log.info("  matched {d} output(s) for target '{s}'", .{ num_matched, target });

        // ── Create layer-shell surfaces ───────────────────────────────
        // Requires both compositor and layer_shell to be bound.
        if (self.compositor != null and self.layer_shell != null) {
            for (self.outputs.items) |output| {
                layer_shell_mod.createLayerSurface(
                    output,
                    self.layer_shell.?,
                    self.compositor.?,
                ) catch |err| {
                    log.warn("failed to create layer surface for output {s}: {s}", .{
                        output.name orelse "(unnamed)", @errorName(err),
                    });
                };
            }

            // Roundtrip 2: compositor sends configure events for our surfaces.
            if (self.display.roundtrip() != .SUCCESS) {
                log.err("wayland roundtrip 2 (configure) failed", .{});
                return error.RoundtripFailed;
            }

            // Verify which outputs received a configure with non-zero dimensions.
            for (self.outputs.items) |output| {
                if (output.configured) {
                    log.info("  output {s}: configured {d}x{d}@{d}x", .{
                        output.name orelse "(unnamed)",
                        output.width,
                        output.height,
                        output.scale,
                    });
                } else {
                    log.warn("  output {s}: not configured (will retry on next event)", .{
                        output.name orelse "(unnamed)",
                    });
                }
            }
        }
    }

    /// Tear down all Wayland resources. Safe to call multiple times
    /// (e.g., via defer after a partially-initialized state).
    pub fn deinit(self: *WaylandState) void {
        // Destroy outputs (surfaces, layer_surfaces, wl_outputs).
        for (self.outputs.items) |output| {
            output.deinit();
        }
        self.outputs.deinit(self.allocator);

        // Destroy bound protocol objects.
        if (self.compositor) |c| {
            c.destroy();
            self.compositor = null;
        }
        if (self.layer_shell) |ls| {
            ls.destroy();
            self.layer_shell = null;
        }

        self.registry.destroy();
        self.display.disconnect();
        self.running = false;
    }

    /// Single callback for all registry events (global and global_remove).
    /// Dispatched by zig-wayland's generated setListener mechanism.
    fn registryListener(registry: *wl.Registry, event: wl.Registry.Event, state: *WaylandState) void {
        switch (event) {
            .global => |global| {
                const iface_name = std.mem.span(global.interface);
                log.debug("global: {s} v{d} (name={d})", .{ iface_name, global.version, global.name });

                if (std.mem.orderZ(u8, global.interface, wl.Compositor.interface.name) == .eq) {
                    state.compositor = registry.bind(global.name, wl.Compositor, global.version) catch {
                        log.warn("failed to bind wl_compositor v{d}", .{global.version});
                        return;
                    };
                } else if (std.mem.orderZ(u8, global.interface, zwlr.LayerShellV1.interface.name) == .eq) {
                    state.layer_shell = registry.bind(global.name, zwlr.LayerShellV1, global.version) catch {
                        log.warn("failed to bind zwlr_layer_shell_v1 v{d}", .{global.version});
                        return;
                    };
                } else if (std.mem.orderZ(u8, global.interface, wl.Output.interface.name) == .eq) {
                    const wl_output = registry.bind(global.name, wl.Output, global.version) catch {
                        log.warn("failed to bind wl_output v{d}", .{global.version});
                        return;
                    };
                    const output_ptr = Output.init(wl_output, state.allocator) catch {
                        log.warn("failed to init Output (OOM), destroying wl_output", .{});
                        wl_output.destroy();
                        return;
                    };
                    state.outputs.append(state.allocator, output_ptr) catch {
                        log.warn("failed to track Output (OOM), deiniting", .{});
                        output_ptr.deinit();
                    };
                }
            },
            .global_remove => |remove| {
                log.warn("global removed: name={d} (hot-unplug not yet handled)", .{remove.name});
            },
        }
    }
};
