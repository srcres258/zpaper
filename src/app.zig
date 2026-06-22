//! Core application state and lifecycle.
//!
//! The App struct owns and coordinates all subsystems:
//! Wayland connection, EGL context, renderer (mpv/image), and CLI args.
//! Its init() wires every pipeline stage together; deinit() tears down
//! in strict reverse order; run() enters the compositor event loop.
const std = @import("std");
const WaylandState = @import("wayland.zig").WaylandState;
const EglState = @import("egl.zig").EglState;
const egl_mod = @import("egl.zig");
const Renderer = @import("renderer.zig").Renderer;
const Backend = @import("renderer.zig").Backend;
const CliArgs = @import("cli.zig").CliArgs;
const Mode = @import("cli.zig").Mode;
const Config = @import("config.zig").Config;
const resolveBackend = @import("config.zig").resolveBackend;
const event_loop = @import("event_loop.zig");
const log = @import("log.zig");
const util = @import("util.zig");

pub const App = struct {
    allocator: std.mem.Allocator,
    wayland: WaylandState,
    egl: ?EglState,
    renderer: ?Renderer,
    cli_args: *CliArgs,
    config: ?Config,
    running: bool,

    /// Wire together all subsystems:
    ///   1. Connect to Wayland and discover globals (compositor, layer-shell, outputs).
    ///   2. Initialise EGL and create a shared GLES2 context.
    ///   3. Create EGL surfaces for every configured output.
    ///   4. Initialise the renderer (mpv backend for videos; image backend for stills).
    ///
    /// Takes ownership of `args` (the caller must NOT call args.deinit() after
    /// a successful init — App.deinit() will do that).
    pub fn init(allocator: std.mem.Allocator, args: *CliArgs) !App {
        var config: ?Config = null;
        var wallpaper_path: ?[]const u8 = null;
        var backend: Backend = .mpv;
        var mode: Mode = .fill;
        var output_target: ?[]const u8 = null;

        if (args.config_path) |config_path| {
            // ── Config-file mode ───────────────────────────────────────
            // Parse config; CLI runtime flags (output, file, mode, layer,
            // loop, no_audio, render_device, mpv-option) are IGNORED in this mode.
            const parsed = Config.parse(allocator, config_path) catch |err| {
                log.err("failed to parse config '{s}': {}", .{ config_path, err });
                return err; // fatal in config-file mode
            };
            config = parsed;
            errdefer if (config) |*c| c.deinit();

            // Use top-level wallpaper_path if set; otherwise fall back to
            // the first per-output entry (per-output renderers are future work).
            if (config.?.wallpaper_path) |wp| {
                wallpaper_path = wp;
                backend = resolveBackend(config.?.wallpaper_backend, wp);
                mode = config.?.mode orelse .fill;
            } else if (config.?.per_output.count() > 0) {
                var iter = config.?.per_output.iterator();
                if (iter.next()) |entry| {
                    wallpaper_path = entry.value_ptr.wallpaper_path;
                    backend = resolveBackend(entry.value_ptr.wallpaper_backend, wallpaper_path.?);
                    mode = entry.value_ptr.mode orelse .fill;
                }
            }

            if (wallpaper_path == null) {
                log.err("config file does not specify a wallpaper_path", .{});
                return error.MissingWallpaperPath;
            }

            if (config.?.render_device) |render_device_path| {
                log.info("config-file mode: render_device={s}", .{render_device_path});
            }

            // Output target: when per_output entries exist, target all outputs
            // (per-output wallpaper assignment is future work).  nil = "ALL".
            output_target = null;

            log.info("config-file mode: backend={s}, mode={s}, path={s}", .{
                @tagName(backend), @tagName(mode), wallpaper_path.?,
            });
        } else {
            // ── CLI mode (existing behaviour) ──────────────────────────
            wallpaper_path = args.file;
            backend = switch (util.detectFileType(args.file.?)) {
                .image => .image,
                .video => .mpv,
                .unknown => .mpv,
            };
            mode = args.mode;
            output_target = args.output;

            if (args.render_device) |render_device_path| {
                log.info("CLI mode: render_device={s}", .{render_device_path});
            }
        }

        if (wallpaper_path) |file_path| {
            const fd = std.posix.openat(std.posix.AT.FDCWD, file_path, .{}, 0) catch |err| {
                log.err("cannot access '{s}': {}", .{ file_path, err });
                return err;
            };
            defer _ = std.c.close(fd);
        }

        // 1. Wayland: connect, enumerate globals, create layer-shell surfaces.
        var wayland = try WaylandState.init(allocator);
        errdefer wayland.deinit();

        try wayland.discoverGlobals(output_target);

        // 2. EGL: shared context from the Wayland display.
        const render_device = if (config) |c| c.render_device else args.render_device;
        var egl = EglState.init(wayland.display, render_device) catch |err| {
            log.err("EGL initialization failed: {}", .{err});
            return err;
        };
        errdefer egl.deinit();

        // 3. Create EGL surfaces for every output that already received a configure.
        for (wayland.outputs.items) |output| {
            if (output.configured and output.surface != null) {
                egl_mod.createEglSurface(&egl, output, output.surface.?) catch |err| {
                    log.warn("failed to create EGL surface for {s}: {}", .{
                        output.name orelse "(unnamed)", err,
                    });
                };
            }
        }

        // 4. GL-based render backends need the shared context current during
        //    Renderer.init(): ImageRenderer uploads GL objects, and MpvRenderer
        //    creates libmpv's OpenGL render context.
        if (backend == .image or backend == .mpv) {
            for (wayland.outputs.items) |output| {
                if (output.configured and output.egl_surface != null) {
                    egl_mod.makeCurrent(&egl, output) catch |err| {
                        log.err("cannot make EGL current for renderer init: {}", .{err});
                        return err;
                    };
                    errdefer egl_mod.makeCurrentNone(&egl);
                    break;
                }
            } else {
                log.err("no configured output with an EGL surface for renderer init", .{});
                return error.NoEglSurfaceForRenderer;
            }
        }

        // 5. Renderer: auto-detected backend from config, or mpv from CLI.
        var renderer: ?Renderer = null;
        if (wallpaper_path) |file_path| {
            const file_type = util.detectFileType(file_path);
            log.info("detected file type: {s} ({s})", .{ @tagName(file_type), file_path });

            renderer = Renderer.init(backend, file_path, mode, render_device) catch |err| {
                log.warn("renderer init failed for '{s}': {}", .{ file_path, err });
                return err;
            };
        }

        return App{
            .allocator = allocator,
            .wayland = wayland,
            .egl = egl,
            .renderer = renderer,
            .cli_args = args,
            .config = config,
            .running = true,
        };
    }

    /// Tear down all subsystems in reverse initialisation order:
    ///   renderer → EGL surfaces → EGL context → Wayland → config → CLI args.
    /// Safe to call multiple times (idempotent by setting fields to null).
    pub fn deinit(self: *App) void {
        // 0. Make a GL context current so the renderer backend can call
        //    glDelete* during its cleanup (ImageRenderer.deinit() needs this).
        if (self.egl) |*egl| {
            for (self.wayland.outputs.items) |output| {
                if (output.configured and output.egl_surface != null) {
                    egl_mod.makeCurrent(egl, output) catch {};
                    break;
                }
            }
        }

        // 1. Destroy the renderer (stops mpv, closes video file, closes eventfd).
        if (self.renderer) |*r| {
            r.deinit();
            self.renderer = null;
        }

        // 1.5. Release the current GL context before destroying surfaces.
        if (self.egl) |*egl| {
            egl_mod.makeCurrentNone(egl);
        }

        // 2. Destroy per-output EGL surfaces and wl_egl_windows.
        if (self.egl) |*egl| {
            for (self.wayland.outputs.items) |output| {
                egl_mod.destroyEglSurface(egl, output);
            }
        }

        // 3. Destroy the EGL context and terminate the EGL display connection.
        if (self.egl) |*egl| {
            egl.deinit();
            self.egl = null;
        }

        // 4. Destroy all Wayland resources (surfaces, layer_surfaces, wl_outputs,
        //    compositor, layer_shell, registry, display connection).
        self.wayland.deinit();

        // 5. Free config (if in config-file mode).  Must happen AFTER renderer
        //    deinit since wallpaper_path slices may point into config memory.
        if (self.config) |*c| {
            c.deinit();
            self.config = null;
        }

        // 6. Free CLI-allocated strings and the mpv-options ArrayList.
        self.cli_args.deinit();
    }

    /// Render one frame on every configured output, then enter the
    /// compositor event loop (blocks until SIGTERM / SIGINT or disconnect).
    pub fn run(self: *App) !void {
        const uses_mpv = if (self.renderer) |r| switch (r) {
            .mpv => true,
            .image => false,
        } else false;

        // Prime compositor pacing for mpv before steady-state rendering.
        if (uses_mpv) {
            self.primeMpvOutputs();
        } else {
            self.renderOutputs();
        }

        // Enter the event loop.  Blocks in poll(), dispatches Wayland
        // events, processes mpv wakeups, and re-renders after every wakeup.
        try event_loop.run(
            &self.wayland,
            if (self.egl) |*e| e else null,
            if (self.renderer) |*r| r else null,
        );
    }

    /// Render one frame on every output that has a configured EGL surface.
    /// Uses the mpv renderer when available, otherwise fills with deep blue.
    fn renderOutputs(self: *App) void {
        if (self.egl) |*egl| {
            for (self.wayland.outputs.items) |output| {
                if (!output.configured or output.egl_surface == null) continue;

                if (self.renderer) |*r| {
                    r.render(egl, output) catch continue;
                } else {
                    egl_mod.makeCurrent(egl, output) catch continue;
                    egl_mod.renderClear(output);
                }

                egl_mod.swapBuffers(egl, output) catch {};
            }
        }
    }

    /// Submit a single clear frame with a frame callback for mpv startup.
    /// This gives the compositor one refresh cycle to settle before the
    /// first real video frame is presented.
    fn primeMpvOutputs(self: *App) void {
        if (self.egl) |*egl| {
            var primed_outputs: usize = 0;

            for (self.wayland.outputs.items) |output| {
                if (!output.configured or output.egl_surface == null) continue;

                egl_mod.makeCurrent(egl, output) catch |err| {
                    log.warn("mpv startup priming failed to make EGL current for {s}: {}", .{
                        output.name orelse "(unnamed)", err,
                    });
                    continue;
                };

                egl_mod.renderClear(output);
                output.requestFrameCallback() catch |err| {
                    log.warn("mpv startup priming failed to request frame callback for {s}: {}", .{
                        output.name orelse "(unnamed)", err,
                    });
                };

                egl_mod.swapBuffers(egl, output) catch |err| {
                    log.warn("mpv startup priming failed to swap buffers for {s}: {}", .{
                        output.name orelse "(unnamed)", err,
                    });
                };

                primed_outputs += 1;
            }

            log.info("mpv startup priming submitted on {d} output(s)", .{primed_outputs});
        }
    }
};
