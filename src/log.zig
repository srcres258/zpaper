const std = @import("std");

const zpaper_log = std.log.scoped(.zpaper);
var verbose: bool = false;

/// Initialize the logger. Call once at startup.
/// When verbose is false, debug() messages are suppressed.
pub fn init(v: bool) void {
    verbose = v;
}

/// Log an informational message. Always emitted.
pub fn info(comptime fmt: []const u8, args: anytype) void {
    zpaper_log.info(fmt, args);
}

/// Log a warning message. Always emitted.
pub fn warn(comptime fmt: []const u8, args: anytype) void {
    zpaper_log.warn(fmt, args);
}

/// Log an error message. Always emitted.
pub fn err(comptime fmt: []const u8, args: anytype) void {
    zpaper_log.err(fmt, args);
}

/// Log a debug message. Only emitted when verbose is true.
pub fn debug(comptime fmt: []const u8, args: anytype) void {
    if (verbose) {
        zpaper_log.debug(fmt, args);
    }
}
