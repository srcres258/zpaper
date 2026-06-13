{ pkgs ? import <nixpkgs> {} }:

pkgs.mkShell {
  # Build-time tools (run on build machine)
  nativeBuildInputs = with pkgs; [
    pkg-config
    wayland-scanner
    zig
  ];

  # Libraries to link against
  buildInputs = with pkgs; [
    wayland
    wayland-protocols
    libglvnd
    mesa
    mpv
  ];

  shellHook = ''
    echo "zpaper development environment ready."
  '';
}
