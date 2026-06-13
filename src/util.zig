const std = @import("std");

/// Create a Linux eventfd for mpv wakeup notifications.
/// Returns the file descriptor on success.
pub fn createEventfd(initval: u32) !i32 {
    const fd = std.os.linux.eventfd(initval, 0);
    return @intCast(fd);
}

/// Drain the eventfd after a wakeup (reads and discards the u64 counter value).
pub fn readEventfd(fd: i32) !void {
    var val: u64 = 0;
    const bytes = try std.posix.read(@intCast(fd), std.mem.asBytes(&val));
    if (bytes != @sizeOf(u64)) return error.ShortRead;
}

/// Safely close a file descriptor. No-op if fd < 0 (already closed/invalid).
pub fn closeFd(fd: i32) void {
    if (fd < 0) return;
    _ = std.os.linux.close(@intCast(fd));
}

pub const FileType = enum {
    image,
    video,
    unknown,
};

/// Determine wallpaper type from file extension (case-insensitive).
/// .mp4/.webm/.mkv → video
/// .png/.jpg/.jpeg/.webp/.bmp → image
/// anything else → unknown
pub fn detectFileType(path: []const u8) FileType {
    const last_dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse return .unknown;
    const ext = path[last_dot..];

    const video_exts = [_][]const u8{ ".mp4", ".webm", ".mkv" };
    const image_exts = [_][]const u8{ ".png", ".jpg", ".jpeg", ".webp", ".bmp" };

    for (video_exts) |ve| {
        if (std.ascii.eqlIgnoreCase(ext, ve)) return .video;
    }
    for (image_exts) |ie| {
        if (std.ascii.eqlIgnoreCase(ext, ie)) return .image;
    }
    return .unknown;
}
