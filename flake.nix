{
  description = "zpaper - wallpaper daemon for Wayland compositors";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs = { nixpkgs, ... }: let
    forAllSystems = nixpkgs.lib.genAttrs nixpkgs.lib.systems.flakeExposed;

    mkZpaper = pkgs: let
      waylandSource = pkgs.fetchzip {
        url = "https://codeberg.org/ifreund/zig-wayland/archive/23839e41161de025d71ce082561ecba1c5331281.tar.gz";
        sha256 = "sha256-6iehxkESzs7BvKnKlq0XqAYzO2lnl4tdiksaKfuKDhA=";
      };
    in pkgs.stdenv.mkDerivation {
      pname = "zpaper";
      version = "0.1.6";
      src = ./.;

      nativeBuildInputs = with pkgs; [
        pkg-config
        wayland-scanner
        zig_0_16
      ];

      buildInputs = with pkgs; [
        wayland
        wayland-protocols
        libglvnd
        mesa
        mpv
      ];

      dontConfigure = true;

      postPatch = ''
        mkdir -p vendor
        ln -s ${waylandSource} vendor/zig-wayland

        substituteInPlace build.zig.zon \
          --replace-fail '.url = "https://codeberg.org/ifreund/zig-wayland/archive/23839e41161de025d71ce082561ecba1c5331281.tar.gz",' '.path = "vendor/zig-wayland",' \
          --replace-fail '.hash = "wayland-0.7.0-dev-lQa1kl38AQC-kQolS5D4jV1GJ2rH2jv1VWHr14YLVnyn",' ""
      '';

      buildPhase = ''
        runHook preBuild
        export HOME="$TMPDIR"
        export XDG_CACHE_HOME="$TMPDIR"
        export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-global-cache"
        export ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-cache"
        mkdir -p "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR"
        zig build install \
          --cache-dir "$TMPDIR/zig-cache" \
          --global-cache-dir "$TMPDIR/zig-global-cache" \
          --prefix "$out"
        runHook postBuild
      '';

      installPhase = "true";

      meta = with pkgs.lib; {
        description = "Wallpaper daemon for Wayland compositors";
        homepage = "https://github.com/srcres258/zpaper";
        license = licenses.bsd3;
        mainProgram = "zpaper";
        platforms = platforms.linux;
      };
    };
  in {
    packages = forAllSystems (system: let
      pkgs = nixpkgs.legacyPackages.${system};
      zpaper = mkZpaper pkgs;
    in {
      default = zpaper;
      zpaper = zpaper;
    });

    devShells = forAllSystems (system: let
      pkgs = nixpkgs.legacyPackages.${system};
    in {
      default = pkgs.mkShell {
        # Build-time tools (run on build machine)
        nativeBuildInputs = with pkgs; [
          pkg-config
          wayland-scanner
          zig_0_16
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
