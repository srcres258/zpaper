# AGENTS.md — zpaper

Wallpaper daemon for wlroots-based Wayland compositors. Zig 0.16, EGL/GLES2, libmpv, stb_image.

## Build & Run

```sh
# Nix dev shell (provides all system deps including wayland-scanner)
nix develop

# Build (uses zig-wayland from build.zig.zon → codeberg.org, not GitHub)
zig build

# Build and run (pass CLI args after --)
zig build run -- [OPTIONS] OUTPUT FILE

# No test step defined. There are no tests.
# `zig build test` will fail — do not try to add or run tests.
```

**System library deps** (all linked via pkg-config): `wayland-client`, `wayland-egl`, `egl`, `glesv2`, `mpv`.

**Build-time tool**: `wayland-scanner` (must be on PATH; provided by Nix shell). Without it, `zig build` fails at the protocol generation step.

**zig-wayland dependency**: fetched from `codeberg.org/ifreund/zig-wayland` (not GitHub). If codeberg.org is unreachable, `zig build` will fail at the fetch step.

## Architecture

```
main.zig  → cli.parse() → App.init() → event_loop.run()
                │              │
                ▼              ▼
           [CLI or TOML]   [Wayland → EGL → Renderer]
```

**`App`** (app.zig) is the central owner. It coordinates:
1. Wayland connection + output enumeration (wayland.zig, output.zig)
2. EGL context per Wayland display (egl.zig)
3. Per-output layer-shell surfaces (layer_shell.zig)
4. Renderer: tagged union `mpv | image` (renderer.zig)
5. Config (config.zig) — hand-rolled TOML parser, no external dep

**Tear-down order is critical** (idempotent deinits):
`renderer → EGL makeCurrentNone → EGL surfaces → EGL context → Wayland resources → config → CLI args`

## Zig 0.16 Convention Notes

- **No `std.os.argv`** — use `std.process.Args` API (see main.zig:17)
- **`root_module.linkSystemLibrary`** — Zig 0.16 API for linking system deps (not `exe.linkSystemLibrary`)
- `linkLibc` is on (root module) — required for C interop with mpv, stb_image, EGL
- `//!` doc comments on every file describing module purpose
- `// ── section headers ──` visual separators throughout
- All file-scoped error sets use custom error enums (no `anyerror`)
- Allocators are passed explicitly; `errdefer` used for cleanup paths
- **`std.heap.page_allocator`** used for transient C string allocations (e.g. renderer_image.zig:80)

## Protocol Bindings

- zig-wayland generates Wayland bindings at build time from vendored XML in `protocols/` plus system `wayland.xml`
- Generated bindings importable as `@import("wayland")` → `wayland.client.wl`, `wayland.client.zwlr`
- Protocol files: `wlr-layer-shell-unstable-v1.xml`, `xdg-shell.xml`
- Scanner auto-discovers `wayland.xml` via `pkg-config --variable=pkgdatadir wayland-scanner`

## Key Gotchas

- **Image renderer init needs a current GL context** — `App.init()` calls `eglMakeCurrent` before `Renderer.init(.image, ...)` because ImageRenderer creates textures/shaders/VBOs during init
- **Deinit also needs current GL** — `App.deinit()` makes GL current before destroying the renderer so `glDelete*` calls work
- **`CliArgs` ownership**: `App.init` takes ownership; caller must NOT call `args.deinit()` on success
- **Config mode vs CLI mode**: if `--config` is set, CLI runtime flags (output, file, mode, etc.) are **ignored**
- **TOML parser is hand-rolled** — simple line-by-line, ~ expansion for paths, supports `[outputs]` section with inline tables. No nested arrays or complex TOML.
- **stb_image** vendored in `deps/stb_image.h`, implementation compiled via `src/stb_image_impl.c` as a C source file in the Zig build
- **mpv eventfd** — the renderer uses Linux `eventfd` for mpv wakeup notifications; `readEventfd()` must drain the counter to avoid busy-looping
- **Config `wallpaper_backend` values**: use `"static_"` not `"static"` (Zig keyword conflict). Valid: `auto`, `static_`, `dynamic`
- **Per-output wallpaper from config is NOT yet implemented** — `App.init()` picks the first per-output entry's wallpaper for ALL outputs. The comment in app.zig:77 says "per-output renderers are future work"
- **Config deinit ordering**: config must be freed AFTER renderer deinit because wallpaper_path slices may point into config-owned memory (see app.zig:210-215)
- **Output name race**: some compositors delay `wl_output.name` events. `discoverGlobals()` retries up to 2 extra roundtrips when targeting a specific output by name (wayland.zig:69-86)
- **`CliArgs.mpv_options` deinit** guards `capacity > 0` before `ArrayList.deinit()` to avoid freeing the compile-time `.empty` sentinel (cli.zig:24)
- **Config file size limit**: parser reads into a fixed 1 MiB buffer (config.zig:46)
- **~ path expansion**: only bare `~` and `~/` are supported (not `~user`). Requires `$HOME` env var (config.zig:181-201)
- **GLES2, not desktop GL** — the image renderer uses `attribute`/`varying` qualifiers (GLES2), not `in`/`out` (GLES3/desktop)

## Style

- Error returns: `try` + `catch` with `log.err()` before returning
- No panics in library code — errors propagate to `main()`
- Struct fields default to sensible zero values where possible
- Deferred resource cleanup via `errdefer` on init paths, `defer` in non-error paths
- `?T` for optional resources, set to null on deinit for idempotency
