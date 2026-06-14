{
  description = "zpaper - wallpaper daemon for Wayland compositors";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs = { self, nixpkgs }: let
    forAllSystems = nixpkgs.lib.genAttrs nixpkgs.lib.systems.flakeExposed;
  in {
    devShells = forAllSystems (system: let
      pkgs = nixpkgs.legacyPackages.${system};
    in {
      default = pkgs.mkShell {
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
      };
    });
  };
}
