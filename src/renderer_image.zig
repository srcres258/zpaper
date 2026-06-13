//! Static image wallpaper renderer backend.
//!
//! Decodes image files to RGBA via stb_image, uploads to a GLES2 texture,
//! and renders a fullscreen quad with configurable scaling mode.
//!
//! Modes (from cli.Mode):
//!   fill    – scale to cover output, crop excess (maintains aspect ratio)
//!   fit     – scale to fit within output, letterbox/pillarbox
//!   stretch – stretch to fill output (ignores aspect ratio)
//!   center  – original size, centered
//!   tile    – repeat the image to fill the output

const std = @import("std");
const log = @import("log.zig");
const cli = @import("cli.zig");

const c = @cImport({
    @cInclude("GLES2/gl2.h");
});

// ── stb_image declarations (implementation linked from stb_image_impl.c) ───
extern fn stbi_load(
    filename: [*c]const u8,
    width: *c_int,
    height: *c_int,
    channels: *c_int,
    desired_channels: c_int,
) ?[*]u8;

extern fn stbi_image_free(data: ?*anyopaque) void;

extern fn stbi_failure_reason() [*c]const u8;

// ── vertex type for fullscreen quad ──────────────────────────────────────
const Vertex = extern struct {
    x: c.GLfloat,
    y: c.GLfloat,
    u: c.GLfloat,
    v: c.GLfloat,
};

/// Pre-baked NDC positions for two triangles covering the screen.
const quad_positions: [6][2]c.GLfloat = [_][2]c.GLfloat{
    .{ -1.0, -1.0 },
    .{ 1.0, -1.0 },
    .{ -1.0, 1.0 },
    .{ 1.0, -1.0 },
    .{ 1.0, 1.0 },
    .{ -1.0, 1.0 },
};

/// Standard (0,0)–(1,1) texture coordinates.
/// V is NOT flipped here — we flip via texcoord computation per mode.
const standard_texcoords: [6][2]c.GLfloat = [_][2]c.GLfloat{
    .{ 0.0, 0.0 },
    .{ 1.0, 0.0 },
    .{ 0.0, 1.0 },
    .{ 1.0, 0.0 },
    .{ 1.0, 1.0 },
    .{ 0.0, 1.0 },
};

// ── ImageRenderer ────────────────────────────────────────────────────────

pub const ImageRenderer = struct {
    texture: c.GLuint,
    shader_program: c.GLuint,
    vbo: c.GLuint,
    img_width: i32,
    img_height: i32,
    mode: cli.Mode,
    /// Track output size to avoid redundant VBO updates.
    last_out_w: i32,
    last_out_h: i32,

    /// Decode the image at `file_path`, create a GL texture, compile shaders,
    /// and set up the fullscreen-quad VBO.
    pub fn init(file_path: []const u8, mode: cli.Mode) !ImageRenderer {
        // 1. Decode image via stb_image → RGBA buffer
        const c_path = try std.heap.page_allocator.dupeZ(u8, file_path);
        defer std.heap.page_allocator.free(c_path);

        var img_w: c_int = 0;
        var img_h: c_int = 0;
        var channels: c_int = 0;
        const desired: c_int = 4; // RGBA

        const pixels = stbi_load(c_path.ptr, &img_w, &img_h, &channels, desired) orelse {
            const reason = stbi_failure_reason();
            const reason_str: []const u8 = if (@intFromPtr(reason) == 0) "(null)" else std.mem.sliceTo(reason, 0);
            log.err("stbi_load failed for '{s}': {s}", .{ file_path, reason_str });
            return error.ImageLoadFailed;
        };
        defer stbi_image_free(@ptrCast(pixels));

        if (img_w <= 0 or img_h <= 0) {
            log.err("image '{s}' has invalid dimensions: {d}x{d}", .{ file_path, img_w, img_h });
            return error.InvalidImageSize;
        }

        log.info("loaded image '{s}': {d}x{d} ({d} channels)", .{ file_path, img_w, img_h, channels });

        // 2. Create GL texture
        var texture: c.GLuint = 0;
        c.glGenTextures(1, &texture);
        if (texture == 0) return error.GlGenTexturesFailed;

        c.glBindTexture(c.GL_TEXTURE_2D, texture);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
        c.glTexImage2D(
            c.GL_TEXTURE_2D,
            0,
            c.GL_RGBA,
            img_w,
            img_h,
            0,
            c.GL_RGBA,
            c.GL_UNSIGNED_BYTE,
            @ptrCast(pixels),
        );
        c.glBindTexture(c.GL_TEXTURE_2D, 0);

        // 3. Compile shaders
        const vs = try compileShader(vertex_shader_src, c.GL_VERTEX_SHADER);
        defer c.glDeleteShader(vs);
        const fs = try compileShader(fragment_shader_src, c.GL_FRAGMENT_SHADER);
        defer c.glDeleteShader(fs);
        const program = try linkProgram(vs, fs);

        // 4. Set up VBO (initially empty — populated on first render)
        var vbo: c.GLuint = 0;
        c.glGenBuffers(1, &vbo);
        if (vbo == 0) {
            c.glDeleteProgram(program);
            c.glDeleteTextures(1, &texture);
            return error.GlGenBuffersFailed;
        }

        return ImageRenderer{
            .texture = texture,
            .shader_program = program,
            .vbo = vbo,
            .img_width = img_w,
            .img_height = img_h,
            .mode = mode,
            .last_out_w = -1,
            .last_out_h = -1,
        };
    }

    /// Release GL resources.
    pub fn deinit(self: *ImageRenderer) void {
        if (self.vbo != 0) {
            c.glDeleteBuffers(1, &self.vbo);
            self.vbo = 0;
        }
        if (self.shader_program != 0) {
            c.glDeleteProgram(self.shader_program);
            self.shader_program = 0;
        }
        if (self.texture != 0) {
            c.glDeleteTextures(1, &self.texture);
            self.texture = 0;
        }
    }

    /// Render the image to the current GL context.
    /// `output_width` and `output_height` are the compositor-provided
    /// dimensions of the target surface.
    pub fn render(self: *ImageRenderer, output_w: i32, output_h: i32) void {
        if (output_w <= 0 or output_h <= 0) return;

        c.glUseProgram(self.shader_program);
        c.glBindTexture(c.GL_TEXTURE_2D, self.texture);

        // Rebuild vertex data when output size changes or first render.
        const need_rebuild = self.last_out_w != output_w or self.last_out_h != output_h;
        if (need_rebuild) {
            const texcoords = computeTexcoords(self.mode, self.img_width, self.img_height, output_w, output_h);
            var vertices: [6]Vertex = undefined;
            for (0..6) |i| {
                vertices[i] = .{
                    .x = quad_positions[i][0],
                    .y = quad_positions[i][1],
                    .u = texcoords[i][0],
                    .v = texcoords[i][1],
                };
            }

            c.glBindBuffer(c.GL_ARRAY_BUFFER, self.vbo);
            c.glBufferData(c.GL_ARRAY_BUFFER, @sizeOf(@TypeOf(vertices)), &vertices, c.GL_DYNAMIC_DRAW);
            c.glBindBuffer(c.GL_ARRAY_BUFFER, 0);

            self.last_out_w = output_w;
            self.last_out_h = output_h;
        }

        // Set viewport according to mode.
        switch (self.mode) {
            .fit => {
                c.glClearColor(0.0, 0.0, 0.0, 1.0);
                c.glClear(c.GL_COLOR_BUFFER_BIT);
                const scale = @min(
                    @as(f32, @floatFromInt(output_w)) / @as(f32, @floatFromInt(self.img_width)),
                    @as(f32, @floatFromInt(output_h)) / @as(f32, @floatFromInt(self.img_height)),
                );
                const sw: i32 = @intFromFloat(@as(f32, @floatFromInt(self.img_width)) * scale);
                const sh: i32 = @intFromFloat(@as(f32, @floatFromInt(self.img_height)) * scale);
                const ox: i32 = @divTrunc(output_w - sw, 2);
                const oy: i32 = @divTrunc(output_h - sh, 2);
                c.glViewport(ox, oy, sw, sh);
            },
            .center => {
                c.glClearColor(0.0, 0.0, 0.0, 1.0);
                c.glClear(c.GL_COLOR_BUFFER_BIT);
                const ox: i32 = @divTrunc(output_w - self.img_width, 2);
                const oy: i32 = @divTrunc(output_h - self.img_height, 2);
                c.glViewport(ox, oy, self.img_width, self.img_height);
            },
            .fill, .stretch => {
                c.glViewport(0, 0, output_w, output_h);
            },
            .tile => {
                c.glViewport(0, 0, output_w, output_h);
                c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_REPEAT);
                c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_REPEAT);
            },
        }

        // Set up vertex attributes and draw.
        c.glBindBuffer(c.GL_ARRAY_BUFFER, self.vbo);

        const pos_loc: c.GLuint = 0; // attribute 0 = position
        const tex_loc: c.GLuint = 1; // attribute 1 = texcoord

        c.glEnableVertexAttribArray(pos_loc);
        c.glVertexAttribPointer(
            pos_loc,
            2,
            c.GL_FLOAT,
            c.GL_FALSE,
            @sizeOf(Vertex),
            null,
        );

        c.glEnableVertexAttribArray(tex_loc);
        c.glVertexAttribPointer(
            tex_loc,
            2,
            c.GL_FLOAT,
            c.GL_FALSE,
            @sizeOf(Vertex),
            @ptrFromInt(@as(usize, @sizeOf(c.GLfloat) * 2)),
        );

        c.glDrawArrays(c.GL_TRIANGLES, 0, 6);

        c.glDisableVertexAttribArray(pos_loc);
        c.glDisableVertexAttribArray(tex_loc);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, 0);

        // Restore clamp wrapping for future renders that may not be tile.
        if (self.mode == .tile) {
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
            c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
        }
    }
};

// ── texcoord computation per mode ────────────────────────────────────────
// Note: stb_image stores row 0 as the image top, but OpenGL treats
// texture row 0 as the image bottom. To avoid an upside-down image,
// we "flip" V so that v=0 corresponds to the image top.
//
// standard_texcoords above already has:
//   screen-top vertices    (NDC y=+1) → tex (u, 0)
//   screen-bottom vertices (NDC y=-1) → tex (u, 1)
// This means v=0 → image top, v=1 → image bottom ✓

fn computeTexcoords(
    mode: cli.Mode,
    img_w: i32,
    img_h: i32,
    out_w: i32,
    out_h: i32,
) [6][2]c.GLfloat {
    return switch (mode) {
        .stretch, .fit, .center => standard_texcoords,
        .fill => fillTexcoords(img_w, img_h, out_w, out_h),
        .tile => tileTexcoords(img_w, img_h, out_w, out_h),
    };
}

/// Fill mode: scale to cover output, crop excess.
/// Texcoords select the visible centre portion of the texture.
fn fillTexcoords(
    img_w: i32,
    img_h: i32,
    out_w: i32,
    out_h: i32,
) [6][2]c.GLfloat {
    const iw: f32 = @floatFromInt(img_w);
    const ih: f32 = @floatFromInt(img_h);
    const ow: f32 = @floatFromInt(out_w);
    const oh: f32 = @floatFromInt(out_h);

    const scale = @max(ow / iw, oh / ih);
    const vis_w = ow / scale; // visible texture width
    const vis_h = oh / scale; // visible texture height

    const uv_u0 = ((iw - vis_w) * 0.5) / iw;
    const uv_u1 = uv_u0 + vis_w / iw;
    const uv_v0 = ((ih - vis_h) * 0.5) / ih;
    const uv_v1 = uv_v0 + vis_h / ih;

    return [_][2]c.GLfloat{
        .{ uv_u0, uv_v1 }, // bottom-left  (NDC y=-1)
        .{ uv_u1, uv_v1 }, // bottom-right (NDC y=-1)
        .{ uv_u0, uv_v0 }, // top-left     (NDC y=+1)
        .{ uv_u1, uv_v1 }, // bottom-right (NDC y=-1)
        .{ uv_u1, uv_v0 }, // top-right    (NDC y=+1)
        .{ uv_u0, uv_v0 }, // top-left     (NDC y=+1)
    };
}

/// Tile mode: repeat image to fill output.
/// Texcoords extend beyond [0,1] so GL_REPEAT tiles the texture.
fn tileTexcoords(
    img_w: i32,
    img_h: i32,
    out_w: i32,
    out_h: i32,
) [6][2]c.GLfloat {
    const u_max: f32 = @as(f32, @floatFromInt(out_w)) / @as(f32, @floatFromInt(img_w));
    const v_max: f32 = @as(f32, @floatFromInt(out_h)) / @as(f32, @floatFromInt(img_h));

    return [_][2]c.GLfloat{
        .{ 0.0, v_max },
        .{ u_max, v_max },
        .{ 0.0, 0.0 },
        .{ u_max, v_max },
        .{ u_max, 0.0 },
        .{ 0.0, 0.0 },
    };
}

// ── GLES2 shaders ────────────────────────────────────────────────────────

const vertex_shader_src: [:0]const u8 =
    \\attribute vec2 aPosition;
    \\attribute vec2 aTexcoord;
    \\varying vec2 vTexcoord;
    \\void main() {
    \\    vTexcoord = aTexcoord;
    \\    gl_Position = vec4(aPosition, 0.0, 1.0);
    \\}
;

const fragment_shader_src: [:0]const u8 =
    \\precision mediump float;
    \\varying vec2 vTexcoord;
    \\uniform sampler2D uTexture;
    \\void main() {
    \\    gl_FragColor = texture2D(uTexture, vTexcoord);
    \\}
;

// ── shader helpers ───────────────────────────────────────────────────────

fn compileShader(src: [:0]const u8, shader_type: c.GLenum) !c.GLuint {
    const shader = c.glCreateShader(shader_type);
    if (shader == 0) return error.GlCreateShaderFailed;

    const src_ptr: [*c]const u8 = @ptrCast(src.ptr);
    const src_len: c.GLint = @intCast(src.len);
    c.glShaderSource(shader, 1, &src_ptr, &src_len);
    c.glCompileShader(shader);

    var compiled: c.GLint = 0;
    c.glGetShaderiv(shader, c.GL_COMPILE_STATUS, &compiled);
    if (compiled == c.GL_FALSE) {
        var log_buf: [512]u8 = undefined;
        var log_len: c.GLsizei = 0;
        c.glGetShaderInfoLog(shader, log_buf.len, &log_len, @ptrCast(&log_buf));
        const log_str = log_buf[0..@intCast(log_len)];
        log.err("shader compilation failed: {s}", .{log_str});
        c.glDeleteShader(shader);
        return error.ShaderCompileFailed;
    }
    return shader;
}

fn linkProgram(vs: c.GLuint, fs: c.GLuint) !c.GLuint {
    const program = c.glCreateProgram();
    if (program == 0) return error.GlCreateProgramFailed;

    c.glAttachShader(program, vs);
    c.glAttachShader(program, fs);

    // Bind attribute locations before linking.
    c.glBindAttribLocation(program, 0, "aPosition");
    c.glBindAttribLocation(program, 1, "aTexcoord");

    c.glLinkProgram(program);

    var linked: c.GLint = 0;
    c.glGetProgramiv(program, c.GL_LINK_STATUS, &linked);
    if (linked == c.GL_FALSE) {
        var log_buf: [512]u8 = undefined;
        var log_len: c.GLsizei = 0;
        c.glGetProgramInfoLog(program, log_buf.len, &log_len, @ptrCast(&log_buf));
        const log_str = log_buf[0..@intCast(log_len)];
        log.err("shader link failed: {s}", .{log_str});
        c.glDeleteProgram(program);
        return error.ShaderLinkFailed;
    }
    return program;
}
