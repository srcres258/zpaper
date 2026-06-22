const std = @import("std");
const cli = @import("cli.zig");
const config = @import("config.zig");
const egl = @import("egl.zig");
const renderer_mpv = @import("renderer_mpv.zig");

test "cli parses render_device flag" {
    const argv = [_][:0]const u8{
        "zpaper",
        "--render-device",
        "/dev/dri/renderD129",
        "ALL",
        "wallpaper.png",
    };

    var args = try cli.parse(std.testing.allocator, argv[0..]);
    defer args.deinit();

    try std.testing.expect(args.render_device != null);
    try std.testing.expectEqualStrings("/dev/dri/renderD129", args.render_device.?);
}

test "config parses render_device key" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const file = try tmp.dir.createFile(std.testing.io, "config.toml", .{});
    defer file.close(std.testing.io);

    try file.writePositionalAll(std.testing.io,
        \\wallpaper_path = "/wallpaper.png"
        \\render_device = "/dev/dri/renderD128"
        \\
    , 0);

    const path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/config.toml", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(path);

    var parsed = try config.Config.parse(std.testing.allocator, path);
    defer parsed.deinit();

    try std.testing.expect(parsed.render_device != null);
    try std.testing.expectEqualStrings("/dev/dri/renderD128", parsed.render_device.?);
}

test "normalizeDevicePath resolves symlinks" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(std.testing.io, "by-path");

    const target = try tmp.dir.createFile(std.testing.io, "renderD128", .{});
    defer target.close(std.testing.io);

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_ptr = std.c.getcwd(&cwd_buf, cwd_buf.len) orelse return error.CwdUnavailable;
    const cwd = std.mem.sliceTo(cwd_ptr, 0);

    const target_path = try std.fs.path.join(std.testing.allocator, &.{ cwd, ".zig-cache/tmp", tmp.sub_path[0..], "renderD128" });
    defer std.testing.allocator.free(target_path);

    try tmp.dir.symLink(std.testing.io, target_path, "by-path/pci-0000:00:02.0-render", .{});

    const alias_path = try std.fs.path.join(std.testing.allocator, &.{ cwd, ".zig-cache/tmp", tmp.sub_path[0..], "by-path/pci-0000:00:02.0-render" });
    defer std.testing.allocator.free(alias_path);

    const normalized = try egl.normalizeDevicePath(std.testing.allocator, alias_path);
    defer std.testing.allocator.free(normalized);

    try std.testing.expect(std.mem.endsWith(u8, normalized, "/renderD128"));
}

test "mpv hwdec is disabled when render_device is set" {
    try std.testing.expectEqualStrings("auto-safe", renderer_mpv.MpvRenderer.hwdecMode(null));
    try std.testing.expectEqualStrings("no", renderer_mpv.MpvRenderer.hwdecMode("/dev/dri/renderD129"));
}
