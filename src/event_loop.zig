//! poll()-based main event loop for zpaper.
//!
//! Monitors the Wayland display fd, an optional mpv eventfd, and
//! OS signals (SIGTERM/SIGINT) via signalfd.  All I/O is non-blocking:
//! the Wayland fd is consumed with prepareRead/readEvents/cancelRead,
//! and readEventfd() drains the mpv wakeup notification.
//!
//! After each event dispatch, renders every configured output via
//! the shared EGL context and optional mpv/image renderer.
const std = @import("std");
const log = @import("log.zig");
const util = @import("util.zig");
const wayland = @import("wayland.zig");
const egl_mod = @import("egl.zig");
const renderer_mod = @import("renderer.zig");

const WaylandState = wayland.WaylandState;
const EglState = egl_mod.EglState;
const Renderer = renderer_mod.Renderer;

/// Enter the main event loop.  Blocks in poll() until events arrive, then
/// dispatches them without blocking.  After dispatch, renders every
/// configured output through the shared EGL context.
///
/// Returns when:
///  - SIGTERM / SIGINT is received (graceful exit)
///  - The compositor disconnects (HUP on display fd)
///  - wl_display.dispatchPending() returns an unrecoverable error
pub fn run(state: *WaylandState, egl: ?*EglState, renderer: ?*Renderer) !void {
    const display_fd = state.display.getFd();
    const uses_mpv = if (renderer) |r| switch (r.*) {
        .mpv => true,
        .image => false,
    } else false;
    var logged_first_mpv_render = false;

    // ── signal handling via signalfd ──────────────────────────────────
    // Block SIGTERM and SIGINT so they are delivered through the signalfd
    // instead of interrupting the poll() syscall.
    var mask = std.posix.sigemptyset();
    std.posix.sigaddset(&mask, std.posix.SIG.TERM);
    std.posix.sigaddset(&mask, std.posix.SIG.INT);
    std.posix.sigprocmask(std.posix.SIG.BLOCK, &mask, null);

    const sigfd: std.posix.fd_t = try std.posix.signalfd(-1, &mask, 0);
    defer util.closeFd(sigfd);

    // ── poll fd array (pre-allocated outside the loop) ───────────────
    // [0] = Wayland display   [1] = signalfd   [2] = mpv eventfd (optional)
    var fds: [3]std.posix.pollfd = undefined;
    const mpv_fd = if (renderer) |r| r.getWakeupFd() else -1;

    while (state.running) {
        var mpv_frame_ready = false;

        // Prepare to read new Wayland events. If the queue is already non-empty,
        // prepareRead() fails and dispatchPending() below will consume them.
        const wayland_prepared = state.display.prepareRead();

        // Flush any queued Wayland requests before blocking in poll.
        _ = state.display.flush();

        // Build the fd set for this iteration.
        fds[0] = .{ .fd = display_fd, .events = std.posix.POLL.IN, .revents = 0 };
        fds[1] = .{ .fd = sigfd, .events = std.posix.POLL.IN, .revents = 0 };

        var nfds: usize = 2;
        if (mpv_fd >= 0) {
            fds[2] = .{ .fd = mpv_fd, .events = std.posix.POLL.IN, .revents = 0 };
            nfds = 3;
        }

        // Block until at least one fd becomes ready.
        _ = std.posix.poll(fds[0..nfds], -1) catch |err| {
            // EINTR can happen if a signal arrives before signalfd is set up
            // (or during a brief race).  Just retry.
            if (err == error.Interrupted) continue;
            return err;
        };

        // ── Wayland events ────────────────────────────────────────────
        const wl_revents = fds[0].revents;

        // Compositor disconnect: HUP or ERR on the display fd.
        if (wl_revents & (std.posix.POLL.HUP | std.posix.POLL.ERR) != 0) {
            log.info("compositor disconnected", .{});
            break;
        }

        if (wayland_prepared) {
            if (wl_revents & std.posix.POLL.IN != 0) {
                _ = state.display.readEvents();
            } else {
                state.display.cancelRead();
            }
        }

        _ = state.display.dispatchPending();

        // ── signals ───────────────────────────────────────────────────
        if (fds[1].revents & std.posix.POLL.IN != 0) {
            var info: std.os.linux.signalfd_siginfo = undefined;
            _ = std.posix.read(sigfd, std.mem.asBytes(&info)) catch {};

            const signame: []const u8 = switch (info.signo) {
                @intFromEnum(std.posix.SIG.TERM) => "SIGTERM",
                @intFromEnum(std.posix.SIG.INT) => "SIGINT",
                else => "unknown",
            };
            log.info("received {s}, shutting down", .{signame});
            break;
        }

        // ── mpv wakeup ────────────────────────────────────────────────
        if (mpv_fd >= 0 and fds[2].revents & std.posix.POLL.IN != 0) {
            util.readEventfd(mpv_fd) catch {};
            if (renderer) |r| {
                r.processEvents();
                mpv_frame_ready = r.update() catch false;
            }
        }

        // ── rendering ─────────────────────────────────────────────────
        if (egl) |egl_ptr| {
            for (state.outputs.items) |output| {
                if (!output.configured or output.egl_surface == null) continue;

                if (renderer) |r| {
                    if (uses_mpv) {
                        if (output.frame_callback != null) {
                            if (mpv_frame_ready) output.needs_redraw = true;
                            continue;
                        }

                        if (!mpv_frame_ready and !output.needs_redraw) continue;

                        output.needs_redraw = false;
                        r.render(egl_ptr, output) catch continue;
                        if (!logged_first_mpv_render) {
                            log.info("mpv first video frame rendered", .{});
                            logged_first_mpv_render = true;
                        }
                        output.requestFrameCallback() catch {};
                        egl_mod.swapBuffers(egl_ptr, output) catch {};
                        continue;
                    }

                    r.render(egl_ptr, output) catch continue;
                } else {
                    egl_mod.makeCurrent(egl_ptr, output) catch continue;
                    egl_mod.renderClear(output);
                }

                egl_mod.swapBuffers(egl_ptr, output) catch {};
            }
        }
    }
}
