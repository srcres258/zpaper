//! TOML configuration file parsing and management.
//!
//! Supports a minimal TOML subset sufficient for zpaper's config schema:
//!   - key = value pairs (string, boolean, enum)
//!   - [outputs] section with inline tables
//!   - ~ expansion for file paths
//!
//! No external TOML library dependency — the schema is simple enough
//! for a hand-written line-by-line parser.

const std = @import("std");
const cli = @import("cli.zig");
const log = @import("log.zig");
const util = @import("util.zig");
const Renderer = @import("renderer.zig");

pub const WallpaperBackend = enum { auto, static_, dynamic };

pub const OutputConfig = struct {
    wallpaper_path: []const u8,
    wallpaper_backend: WallpaperBackend,
    mode: ?cli.Mode = null,
    layer: ?cli.Layer = null,
    loop: ?bool = null,
    audio: ?bool = null,
};

pub const Config = struct {
    wallpaper_path: ?[]const u8,
    wallpaper_backend: WallpaperBackend,
    render_device: ?[]const u8,
    mode: ?cli.Mode,
    layer: ?cli.Layer,
    loop: ?bool,
    audio: ?bool,
    per_output: std.StringHashMap(OutputConfig),
    allocator: std.mem.Allocator,

    /// Parse a TOML config file and return a Config.
    /// The caller owns the returned Config and must call deinit().
    pub fn parse(allocator: std.mem.Allocator, path: []const u8) !Config {
        // Open file using POSIX openat (relative to cwd).
        const fd = try std.posix.openat(std.posix.AT.FDCWD, path, .{}, 0);
        defer _ = std.c.close(fd);

        // Read entire file into a fixed 1 MiB buffer.
        const buf = try allocator.alloc(u8, 1 << 20);
        defer allocator.free(buf);
        const bytes_read = std.posix.read(fd, buf) catch |err| {
            log.err("failed to read config file '{s}': {}", .{ path, err });
            return err;
        };
        const content = try allocator.dupe(u8, buf[0..bytes_read]);
        defer allocator.free(content);

        var config = Config{
            .wallpaper_path = null,
            .wallpaper_backend = .auto,
            .render_device = null,
            .mode = null,
            .layer = null,
            .loop = null,
            .audio = null,
            .per_output = std.StringHashMap(OutputConfig).init(allocator),
            .allocator = allocator,
        };
        errdefer config.deinit();

        var section: enum { top, outputs } = .top;
        var line_iter = std.mem.splitScalar(u8, content, '\n');

        while (line_iter.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;

            // Section header: [section_name]
            if (line.len > 2 and line[0] == '[' and line[line.len - 1] == ']') {
                const section_name = line[1 .. line.len - 1];
                if (std.mem.eql(u8, section_name, "outputs")) {
                    section = .outputs;
                } else {
                    log.warn("unknown config section: [{s}]", .{section_name});
                }
                continue;
            }

            switch (section) {
                .top => try parseTopLevel(&config, line),
                .outputs => try parseOutputEntry(&config, line),
            }
        }

        return config;
    }

    /// Free all allocated memory held by this Config.
    pub fn deinit(self: *Config) void {
        // Free per-output entries (keys and wallpaper paths).
        var iter = self.per_output.iterator();
        while (iter.next()) |entry| {
            // Keys are owned by us (duped in parseOutputEntry).
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.wallpaper_path);
        }
        self.per_output.deinit();

        if (self.wallpaper_path) |p| self.allocator.free(p);
        if (self.render_device) |d| self.allocator.free(d);
        self.* = undefined;
    }
};

/// Resolve wallpaper backend from config setting + file extension auto-detection.
/// - .auto        → detect from file extension (.image / .video → .mpv fallback)
/// - .static_     → Renderer.Backend.image
/// - .dynamic     → Renderer.Backend.mpv
pub fn resolveBackend(config_backend: WallpaperBackend, file_path: []const u8) Renderer.Backend {
    if (config_backend != .auto) {
        return switch (config_backend) {
            .static_ => .image,
            .dynamic => .mpv,
            .auto => unreachable,
        };
    }
    // Auto-detect from file extension
    return switch (util.detectFileType(file_path)) {
        .image => .image,
        .video => .mpv,
        .unknown => .mpv, // fallback to mpv for unknown types
    };
}

// ── Private parser helpers ──────────────────────────────────────────────

/// Extract a quoted string value: "hello" → hello
fn parseString(raw: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (trimmed.len < 2 or trimmed[0] != '"' or trimmed[trimmed.len - 1] != '"') {
        return error.InvalidString;
    }
    return trimmed[1 .. trimmed.len - 1];
}

/// Parse a boolean: true / false
fn parseBool(raw: []const u8) !bool {
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (std.mem.eql(u8, trimmed, "true")) return true;
    if (std.mem.eql(u8, trimmed, "false")) return false;
    return error.InvalidBool;
}

/// Parse wallpaper backend from a possibly-quoted string.
fn parseBackend(raw: []const u8) !WallpaperBackend {
    const val = try maybeQuoted(raw);
    return std.meta.stringToEnum(WallpaperBackend, val) orelse error.InvalidBackend;
}

/// Parse scaling mode from a possibly-quoted string.
fn parseMode(raw: []const u8) !cli.Mode {
    const val = try maybeQuoted(raw);
    return std.meta.stringToEnum(cli.Mode, val) orelse error.InvalidMode;
}

/// Parse layer from a possibly-quoted string.
fn parseLayer(raw: []const u8) !cli.Layer {
    const val = try maybeQuoted(raw);
    return std.meta.stringToEnum(cli.Layer, val) orelse error.InvalidLayer;
}

/// If raw is a quoted string, extract the inner value.
/// Otherwise return the trimmed raw text.
fn maybeQuoted(raw: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (trimmed.len >= 2 and trimmed[0] == '"' and trimmed[trimmed.len - 1] == '"') {
        return trimmed[1 .. trimmed.len - 1];
    }
    return trimmed;
}

/// Expand leading ~ to the HOME environment variable.
/// ~      → $HOME
/// ~/path → $HOME/path
/// ~user  → unsupported (only bare ~ or ~/)
fn expandPath(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    if (path.len == 0 or path[0] != '~') {
        return allocator.dupe(u8, path);
    }
    const home_c = std.c.getenv("HOME") orelse {
        log.err("HOME environment variable not set", .{});
        return error.NoHomeEnv;
    };
    const home = std.mem.span(home_c);

    if (path.len == 1) {
        // Just "~" → $HOME
        return allocator.dupe(u8, home);
    }
    if (path[1] == '/') {
        // "~/..." → "$HOME/..."
        return std.fs.path.join(allocator, &.{ home, path[2..] });
    }
    // ~user — unsupported, return as-is
    return allocator.dupe(u8, path);
}

/// Find the first '=' character outside of quoted strings.
/// Returns null if no unquoted '=' is found.
fn findEqOutsideQuotes(s: []const u8) ?usize {
    var in_quotes = false;
    for (s, 0..) |c, i| {
        if (c == '"') in_quotes = !in_quotes;
        if (c == '=' and !in_quotes) return i;
    }
    return null;
}

/// Split a string on commas, respecting quoted strings.
/// Returns a list of trimmed substrings.
fn splitOnCommas(allocator: std.mem.Allocator, s: []const u8) !std.ArrayList([]const u8) {
    var result: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    var in_quotes = false;

    for (s, 0..) |c, i| {
        if (c == '"') in_quotes = !in_quotes;
        if (c == ',' and !in_quotes) {
            const segment = std.mem.trim(u8, s[start..i], " \t");
            if (segment.len > 0) {
                try result.append(allocator, segment);
            }
            start = i + 1;
        }
    }
    // Last segment (after final comma or entire string)
    if (start < s.len) {
        const segment = std.mem.trim(u8, s[start..], " \t");
        if (segment.len > 0) {
            try result.append(allocator, segment);
        }
    }

    return result;
}

// ── Top-level section parser ────────────────────────────────────────────

fn parseTopLevel(config: *Config, line: []const u8) !void {
    const eq_pos = std.mem.indexOfScalar(u8, line, '=') orelse return error.MissingEquals;
    const key = std.mem.trim(u8, line[0..eq_pos], " \t");
    const value = std.mem.trim(u8, line[eq_pos + 1 ..], " \t");

    if (std.mem.eql(u8, key, "wallpaper_path")) {
        const path = try parseString(value);
        if (config.wallpaper_path) |old| config.allocator.free(old);
        config.wallpaper_path = try expandPath(config.allocator, path);
    } else if (std.mem.eql(u8, key, "wallpaper_backend")) {
        config.wallpaper_backend = try parseBackend(value);
    } else if (std.mem.eql(u8, key, "render_device")) {
        const device = try parseString(value);
        if (config.render_device) |old| config.allocator.free(old);
        config.render_device = try config.allocator.dupe(u8, device);
    } else if (std.mem.eql(u8, key, "mode")) {
        config.mode = try parseMode(value);
    } else if (std.mem.eql(u8, key, "layer")) {
        config.layer = try parseLayer(value);
    } else if (std.mem.eql(u8, key, "loop")) {
        config.loop = try parseBool(value);
    } else if (std.mem.eql(u8, key, "audio")) {
        config.audio = try parseBool(value);
    } else {
        log.warn("unknown config key: {s}", .{key});
    }
}

// ── [outputs] section parser ────────────────────────────────────────────

/// Parse a "NAME" = { key = value, ... } line within the [outputs] section.
fn parseOutputEntry(config: *Config, line: []const u8) !void {
    // Split on first '=' outside quotes to get key and inline table.
    const eq_pos = findEqOutsideQuotes(line) orelse return error.MissingEquals;
    const left = std.mem.trim(u8, line[0..eq_pos], " \t");
    const right = std.mem.trim(u8, line[eq_pos + 1 ..], " \t");

    // Left side is a quoted output name: "DP-1"
    const name = try parseString(left);

    // Right side is an inline table: { key = value, ... }
    const trimmed = std.mem.trim(u8, right, " \t");
    if (trimmed.len < 2 or trimmed[0] != '{' or trimmed[trimmed.len - 1] != '}') {
        log.err("invalid inline table for output '{s}'", .{name});
        return error.InvalidInlineTable;
    }
    const inner = std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t");

    var output_config = OutputConfig{
        .wallpaper_path = undefined,
        .wallpaper_backend = .auto,
        .mode = null,
        .layer = null,
        .loop = null,
        .audio = null,
    };

    var pairs = try splitOnCommas(config.allocator, inner);
    defer pairs.deinit(config.allocator);

    var has_wallpaper_path = false;

    for (pairs.items) |pair| {
        const inner_eq = std.mem.indexOfScalar(u8, pair, '=') orelse {
            log.warn("invalid pair in [outputs] inline table: {s}", .{pair});
            continue;
        };
        const inner_key = std.mem.trim(u8, pair[0..inner_eq], " \t");
        const inner_value = std.mem.trim(u8, pair[inner_eq + 1 ..], " \t");

        if (std.mem.eql(u8, inner_key, "wallpaper_path")) {
            const p = try parseString(inner_value);
            output_config.wallpaper_path = try expandPath(config.allocator, p);
            has_wallpaper_path = true;
        } else if (std.mem.eql(u8, inner_key, "wallpaper_backend")) {
            output_config.wallpaper_backend = try parseBackend(inner_value);
        } else if (std.mem.eql(u8, inner_key, "mode")) {
            output_config.mode = try parseMode(inner_value);
        } else if (std.mem.eql(u8, inner_key, "layer")) {
            output_config.layer = try parseLayer(inner_value);
        } else if (std.mem.eql(u8, inner_key, "loop")) {
            output_config.loop = try parseBool(inner_value);
        } else if (std.mem.eql(u8, inner_key, "audio")) {
            output_config.audio = try parseBool(inner_value);
        } else {
            log.warn("unknown key in [outputs] entry: {s}", .{inner_key});
        }
    }

    if (!has_wallpaper_path) {
        log.err("output '{s}' is missing required wallpaper_path", .{name});
        return error.MissingWallpaperPath;
    }

    // Store entry — key is owned by us and freed in Config.deinit().
    const owned_name = try config.allocator.dupe(u8, name);
    errdefer config.allocator.free(owned_name);
    try config.per_output.put(owned_name, output_config);
}
