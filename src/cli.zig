const std = @import("std");

pub const Mode = enum { fill, fit, stretch, center, tile };
pub const Layer = enum { background, bottom, top, overlay };

pub const CliArgs = struct {
    output: ?[]const u8,
    file: ?[]const u8,
    config_path: ?[]const u8,
    render_device: ?[]const u8,
    mode: Mode,
    layer: Layer,
    no_audio: bool,
    loop: bool,
    mpv_options: std.ArrayList([]const u8),
    verbose: bool,

    allocator: std.mem.Allocator,

    pub fn deinit(self: *CliArgs) void {
        for (self.mpv_options.items) |opt| {
            self.allocator.free(opt);
        }
        // Only deinit if capacity > 0 (avoid freeing compile-time .empty sentinel)
        if (self.mpv_options.capacity > 0) {
            self.mpv_options.deinit(self.allocator);
        }
        if (self.output) |o| self.allocator.free(o);
        if (self.file) |f| self.allocator.free(f);
        if (self.config_path) |c| self.allocator.free(c);
        if (self.render_device) |d| self.allocator.free(d);
        self.* = undefined;
    }
};

fn printUsage() void {
    std.debug.print(
        \\Usage: zpaper [OPTIONS] OUTPUT FILE
        \\
        \\Set animated or static wallpapers on wlroots-based Wayland compositors.
        \\
        \\Positional arguments:
        \\  OUTPUT              Output name (e.g., ALL, DP-1, HDMI-A-1)
        \\  FILE                Path to wallpaper file (image or video)
        \\
        \\Options:
        \\  --mode MODE         Scaling mode (default: fill)
        \\                        Valid: fill, fit, stretch, center, tile
        \\  --layer LAYER       Layer (default: background)
        \\                        Valid: background, bottom, top, overlay
        \\  --config PATH       Path to TOML config file
        \\                        When set, OUTPUT and FILE may be omitted
        \\  --render-device DEV Select the EGL render device (e.g. /dev/dri/renderD128)
        \\  --no-audio          Disable audio (default)
        \\  --audio             Enable audio
        \\  --loop              Loop video playback (default)
        \\  --no-loop           Do not loop video playback
        \\  --mpv-option OPT   Pass option to mpv, repeatable
        \\                        e.g., --mpv-option volume=50
        \\  --verbose, -v       Enable verbose output
        \\  --help, -h          Print this help and exit
        \\
    , .{});
}

pub fn parse(allocator: std.mem.Allocator, raw_argv: []const [:0]const u8) !CliArgs {
    // In Zig 0.16, std.os.argv was removed. The caller is responsible
    // for providing argv obtained from the std.process.Args API.
    const argv = raw_argv;
    var i: usize = 1;

    var result = CliArgs{
        .output = null,
        .file = null,
        .config_path = null,
        .render_device = null,
        .mode = .fill,
        .layer = .background,
        .no_audio = true,
        .loop = true,
        .mpv_options = .empty,
        .verbose = false,
        .allocator = allocator,
    };
    errdefer result.deinit();

    var positional_count: u8 = 0;

    while (i < argv.len) : (i += 1) {
        const arg = argv[i];

        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            printUsage();
            std.process.exit(0);
        } else if (std.mem.eql(u8, arg, "--verbose") or std.mem.eql(u8, arg, "-v")) {
            result.verbose = true;
        } else if (std.mem.eql(u8, arg, "--no-audio")) {
            result.no_audio = true;
        } else if (std.mem.eql(u8, arg, "--audio")) {
            result.no_audio = false;
        } else if (std.mem.eql(u8, arg, "--loop")) {
            result.loop = true;
        } else if (std.mem.eql(u8, arg, "--no-loop")) {
            result.loop = false;
        } else if (std.mem.eql(u8, arg, "--mode")) {
            i += 1;
            if (i >= argv.len) return error.MissingModeValue;
            const mode_str = argv[i];
            result.mode = std.meta.stringToEnum(Mode, mode_str) orelse {
                std.debug.print(
                    "Invalid --mode value: '{s}'. Valid: fill, fit, stretch, center, tile\n",
                    .{mode_str},
                );
                return error.InvalidMode;
            };
        } else if (std.mem.eql(u8, arg, "--layer")) {
            i += 1;
            if (i >= argv.len) return error.MissingLayerValue;
            const layer_str = argv[i];
            result.layer = std.meta.stringToEnum(Layer, layer_str) orelse {
                std.debug.print(
                    "Invalid --layer value: '{s}'. Valid: background, bottom, top, overlay\n",
                    .{layer_str},
                );
                return error.InvalidLayer;
            };
        } else if (std.mem.eql(u8, arg, "--config")) {
            i += 1;
            if (i >= argv.len) return error.MissingConfigPath;
            result.config_path = try allocator.dupe(u8, argv[i]);
        } else if (std.mem.startsWith(u8, arg, "--config=")) {
            result.config_path = try allocator.dupe(u8, arg["--config=".len..]);
        } else if (std.mem.eql(u8, arg, "--render-device")) {
            i += 1;
            if (i >= argv.len) return error.MissingRenderDevice;
            result.render_device = try allocator.dupe(u8, argv[i]);
        } else if (std.mem.startsWith(u8, arg, "--render-device=")) {
            result.render_device = try allocator.dupe(u8, arg["--render-device=".len..]);
        } else if (std.mem.eql(u8, arg, "--mpv-option")) {
            i += 1;
            if (i >= argv.len) return error.MissingMpvOptionValue;
            const opt = try allocator.dupe(u8, argv[i]);
            errdefer allocator.free(opt);
            try result.mpv_options.append(allocator, opt);
        } else if (std.mem.startsWith(u8, arg, "--mpv-option=")) {
            const opt = try allocator.dupe(u8, arg["--mpv-option=".len..]);
            errdefer allocator.free(opt);
            try result.mpv_options.append(allocator, opt);
        } else if (std.mem.startsWith(u8, arg, "-")) {
            std.debug.print("Unknown option: {s}\n", .{arg});
            return error.UnknownOption;
        } else {
            if (positional_count == 0) {
                result.output = try allocator.dupe(u8, arg);
                positional_count += 1;
            } else if (positional_count == 1) {
                result.file = try allocator.dupe(u8, arg);
                positional_count += 1;
            } else {
                std.debug.print("Unexpected positional argument: {s}\n", .{arg});
                return error.TooManyArgs;
            }
        }
    }

    if (result.config_path == null) {
        if (result.output == null) {
            std.debug.print("Error: Missing required OUTPUT argument.\n", .{});
            printUsage();
            return error.MissingOutput;
        }
        if (result.file == null) {
            std.debug.print("Error: Missing required FILE argument.\n", .{});
            printUsage();
            return error.MissingFile;
        }
    }

    return result;
}
