# zpaper

Wallpaper daemon for wlroots-based Wayland compositors (e.g., Hyprland, Sway, River).

zpaper sets animated (video) or static (image) wallpapers using the `wlr-layer-shell` protocol. It supports **per-output** configuration, multiple scaling modes, and uses **libmpv** for video playback with OpenGL/EGL rendering.

## Features

- **Video wallpapers** — `mp4`, `webm`, `mkv` playback via `libmpv` with hardware-accelerated EGL rendering
- **Static image wallpapers** — `png`, `jpg`, `jpeg`, `webp`, `bmp` via `stb_image` + GLES2
- **Auto-detection** — file type resolved from extension, no manual `--type` flag needed
- **Per-output wallpapers** — each monitor gets its own wallpaper and settings via a TOML config file
- **Scaling modes** — `fill` (default), `fit`, `stretch`, `center`, `tile`
- **Layer control** — `background`, `bottom`, `top`, `overlay`
- **Audio toggle** — enable or mute video audio
- **Loop control** — loop or play-once for videos
- **Manual render device selection** — force zpaper onto a specific GPU via Mesa `DRI_PRIME`; when set, mpv hwdec probing is disabled so no other DRM render node is opened
- **mpv option passthrough** — pass arbitrary options directly to mpv (repeatable)
- **Verbose logging** — `--verbose` / `-v` for debugging

## Requirements

- **Wayland compositor** with `wlr-layer-shell-unstable-v1` support (Hyprland, Sway, River, etc.)
- **Zig** ≥ 0.16
- **System libraries** (linked via `pkg-config`):
  - `wayland-client`
  - `wayland-egl`
  - `egl` + `glesv2` (provided by `libglvnd` + `mesa`)
  - `mpv` (libmpv)
- **Build-time tool**: `wayland-scanner`

## Build

### Nix (recommended)

A `flake.nix` provides a dev shell with all dependencies:

```sh
nix develop
zig build
```

### Manual

Install the required system packages, then:

```sh
zig build
```

The binary is output to `zig-out/bin/zpaper`. To build and run in one step:

```sh
zig build run -- [OPTIONS] OUTPUT FILE
```

## Usage

### CLI mode — direct invocation

```sh
zpaper [OPTIONS] OUTPUT FILE
```

| Argument | Description |
|---|---|
| `OUTPUT` | Wayland output name (e.g., `ALL`, `DP-1`, `HDMI-A-1`) |
| `FILE` | Path to wallpaper image or video |

**Options:**

| Flag | Description | Default |
|---|---|---|
| `--mode MODE` | Scaling mode: `fill`, `fit`, `stretch`, `center`, `tile` | `fill` |
| `--layer LAYER` | Layer-shell layer: `background`, `bottom`, `top`, `overlay` | `background` |
| `--config PATH` | Path to TOML config file (overrides CLI positional args) | — |
| `--render-device DEV` | Select the render GPU; pass `/dev/dri/renderD128` or `/dev/dri/by-path/...` (mpv hwdec probing is disabled to avoid cross-GPU device opens) | — |
| `--audio` | Enable audio on video wallpapers | — |
| `--no-audio` | Disable audio | ✓ (default) |
| `--loop` | Loop video playback | ✓ (default) |
| `--no-loop` | Do not loop | — |
| `--mpv-option OPT` | Pass option to mpv (repeatable) | — |
| `--verbose`, `-v` | Enable verbose logging | — |
| `--help`, `-h` | Print help and exit | — |

**Examples:**

```sh
# Set a static image wallpaper on all outputs
zpaper ALL ~/wallpapers/mountain.png

# Set a video wallpaper on DP-1, center mode, with audio
zpaper --mode center --audio DP-1 ~/wallpapers/forest.mp4

# Pass custom mpv options
zpaper --mpv-option volume=50 --mpv-option brightness=10 ALL ~/wallpapers/rain.webm

# Force zpaper onto the discrete GPU on a dual-GPU laptop
zpaper --render-device /dev/dri/renderD129 ALL ~/wallpapers/city.mp4

# Use verbose logging for debugging
zpaper -v ALL ~/wallpapers/test.png
```

### Config-file mode

Use `--config` for per-output configuration. When this flag is set, the positional `OUTPUT` and `FILE` arguments are **optional** — the config file drives everything.

```sh
zpaper --config ~/.config/zpaper/config.toml
```

**Config file format** (TOML):

```toml
# Global defaults (applied to all outputs without their own entry)
wallpaper_path = "~/wallpapers/default.png"
wallpaper_backend = "auto"         # auto | static_ | dynamic
render_device = "/dev/dri/renderD128"
mode = "fill"                      # fill | fit | stretch | center | tile
layer = "background"               # background | bottom | top | overlay
loop = true
audio = false

# Per-output overrides
[outputs]
"DP-1" = { wallpaper_path = "~/wallpapers/video.mp4", wallpaper_backend = "dynamic", mode = "center", loop = true, audio = true }
"HDMI-A-1" = { wallpaper_path = "~/wallpapers/photo.png", wallpaper_backend = "static_", mode = "fit" }
```

| Key | Type | Description |
|---|---|---|
| `wallpaper_path` | string | Path to wallpaper file (`~` expanded to `$HOME`). **Required** in per-output entries. |
| `wallpaper_backend` | string | `auto` (detect from extension), `static_` (image), `dynamic` (video) |
| `render_device` | string | GPU selector path; zpaper maps it to Mesa `DRI_PRIME` (e.g. `/dev/dri/renderD128` or `/dev/dri/by-path/...`) and forces mpv software decode to avoid probing another DRM node |
| `mode` | string | Scaling mode: `fill`, `fit`, `stretch`, `center`, `tile` |
| `layer` | string | Layer: `background`, `bottom`, `top`, `overlay` |
| `loop` | bool | Loop video playback |
| `audio` | bool | Enable audio |

## Supported Formats

| Type | Extensions |
|---|---|
| Image | `.png`, `.jpg`, `.jpeg`, `.webp`, `.bmp` |
| Video | `.mp4`, `.webm`, `.mkv` |

## License

[BSD 3-Clause](LICENSE.txt) © 2026 srcres258
