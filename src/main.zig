//! zpaper — wallpaper daemon for wlroots-based Wayland compositors.
//!
//! Entry point wires: CLI parsing → logger → App init → event loop.
//! All error paths print user-friendly messages before exit.
const std = @import("std");

const cli = @import("cli.zig");
const log = @import("log.zig");
const App = @import("app.zig").App;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    // ── command-line arguments ───────────────────────────────────────
    // Convert platform argv vector to a []const [:0]const u8 slice
    // using the init arena (freed automatically on exit).
    const argv = std.process.Args.toSlice(init.minimal.args, init.arena.allocator()) catch {
        std.debug.print("error: failed to process arguments\n", .{});
        std.process.exit(1);
    };

    var args = cli.parse(gpa, argv) catch {
        // cli.parse prints its own diagnostic before returning the error.
        std.process.exit(1);
    };
    // Ownership note: a successful App.init takes ownership of args.
    // After init succeeds, do NOT call args.deinit() here —
    // App.deinit() will do that.

    // ── logger ───────────────────────────────────────────────────────
    log.init(args.verbose);
    log.info("zpaper wallpaper daemon starting", .{});

    // ── application lifecycle ────────────────────────────────────────
    var app = App.init(gpa, &args) catch |err| {
        log.err("initialization failed: {}", .{err});
        args.deinit(); // clean up since App.init did not succeed
        return err;
    };
    defer app.deinit();

    app.run() catch |err| {
        log.err("runtime error: {}", .{err});
        return err;
    };

    log.info("zpaper exiting", .{});
}
