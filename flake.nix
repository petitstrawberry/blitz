{
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixpkgs-unstable";
    flake-parts.url = "github:hercules-ci/flake-parts";
    systems.url = "github:nix-systems/default";

    rust-overlay.url = "github:oxalica/rust-overlay";
    crane.url = "github:ipetkov/crane";

    # The Scarlet toolchain and its Cargo builder, for `scarlet-<arch>`.
    scarlet-rust-nix.url = "github:petitstrawberry/scarlet-rust-nix/4fc8f51c28700bcdf99d3e6a9df8efe7345ccef7";
  };

  nixConfig = {
    extra-substituters = [ "https://scarlet-rust-toolchain.cachix.org" ];
    extra-trusted-public-keys = [
      "scarlet-rust-toolchain.cachix.org-1:p+coBExi0nNTIvWF/oM9H9/1/GhwFtqGZ2Vs+4pYl6o="
    ];
  };

  outputs =
    inputs:
    inputs.flake-parts.lib.mkFlake { inherit inputs; } {
      systems = import inputs.systems;

      perSystem =
        {
          self',
          system,
          ...
        }:
        let
          pkgs = import inputs.nixpkgs {
            inherit system;
            overlays = [
              inputs.rust-overlay.overlays.default
            ];
          };
          lib = pkgs.lib;
          # Keep in sync with `rust-version` in Cargo.toml.
          rustToolchain = pkgs.rust-bin.stable."1.90.0".default.override {
            extensions = [
              "rust-src"
              "rust-analyzer"
              "clippy"
            ];
          };
          craneLib = (inputs.crane.mkLib pkgs).overrideToolchain rustToolchain;

          # Libraries that Blitz loads at runtime via `dlopen` (winit + wgpu).
          # They are not needed to *build*, but a Blitz app needs them on
          # `LD_LIBRARY_PATH` to open a window and talk to the GPU.
          runtimeLibs = lib.optionals pkgs.stdenv.isLinux [
            pkgs.wayland
            pkgs.libxkbcommon
            pkgs.libGL
            pkgs.vulkan-loader
            pkgs.libx11
            pkgs.libxcursor
            pkgs.libxi
            pkgs.libxrandr
            pkgs.libxcb
          ];

          # Dependencies needed to build Blitz:
          #   * openssl     -> openssl-sys, via reqwest in blitz-net
          #   * fontconfig  -> yeslogic-fontconfig-sys, via parley/fontique
          rustBuildInputs = [
            pkgs.openssl
          ]
          ++ lib.optionals pkgs.stdenv.isLinux (
            [ pkgs.fontconfig ] ++ runtimeLibs
          )
          ++ lib.optionals pkgs.stdenv.isDarwin [
            pkgs.apple-sdk
            pkgs.libiconv
          ];

          # `python3` is required at build time to generate code for `stylo`.
          rustNativeBuildInputs = [
            pkgs.pkg-config
            pkgs.python3
          ];

          cargoToml = builtins.fromTOML (builtins.readFile ./Cargo.toml);
          fullSrc = pkgs.lib.cleanSource ./.;

          commonArgs = {
            src = fullSrc;
            strictDeps = true;
            buildInputs = rustBuildInputs;
            nativeBuildInputs = rustNativeBuildInputs;
          };

          rustPackage =
            package:
            {
              binary ? package,
              features ? [ ],
            }:
            craneLib.buildPackage (
              commonArgs
              // {
                pname = package;
                version = cargoToml.workspace.package.version;
                # Blitz's workspace root is a *virtual* manifest (no root
                # `[package]`), so build deps and the crate together in one
                # derivation instead of crane's dummy deps-only layer.
                cargoArtifacts = null;
                cargoExtraArgs = "--locked --package ${package} ${
                  lib.concatStringsSep " " (map (f: "--features ${f}") features)
                }";
                doCheck = false; # Disable tests to avoid building deps for them
                nativeBuildInputs = rustNativeBuildInputs ++ [ pkgs.makeWrapper ];
                installPhaseCommand = ''
                  mkdir -p $out/bin
                  cp target/release/${binary} $out/bin/
                ''
                + lib.optionalString pkgs.stdenv.isLinux ''
                  wrapProgram $out/bin/${binary} \
                    --prefix LD_LIBRARY_PATH : ${lib.makeLibraryPath runtimeLibs}
                '';
              }
            );
          scarletBrowser =
            arch: target:
            inputs.scarlet-rust-nix.lib.buildRustPackage {
              pkgs = inputs.scarlet-rust-nix.inputs.nixpkgs.legacyPackages.${system};
              src = fullSrc;
              inherit target;
              name = "blitz-scarlet-${arch}";
              cargoHash = "sha256-ThQahsnBtMACIt1OrYVBqQGgEziy1UhTOMMtMHm70h4=";
              package = "blitz-scarlet-browser";
              bins = [ "blitz" ];
              # `stylo` generates code with Python at build time.
              nativeBuildInputs = [ pkgs.python3 ];
              postInstall = ''
                install -Dm644 ${fullSrc}/LICENSE-MIT $out/share/licenses/blitz/LICENSE-MIT
                install -Dm644 ${fullSrc}/LICENSE-APACHE $out/share/licenses/blitz/LICENSE-APACHE
              '';
            };
        in
        {
          # The example browser app (`apps/browser`), whose binary is `blitz`.
          packages.browser = rustPackage "browser" {
            binary = "blitz";
          };
          packages.default = self'.packages.browser;

          # The Scarlet browser (`apps/scarlet-browser`), for Scarlet images
          # to compose: bin/blitz. Built with the toolchain's own package
          # set, so its cached builds are reused.
          packages.scarlet-aarch64 = scarletBrowser "aarch64" "aarch64-unknown-scarlet";
          packages.scarlet-riscv64 = scarletBrowser "riscv64" "riscv64gc-unknown-scarlet";

          devShells.default = pkgs.mkShell {
            name = "blitz-dev";
            buildInputs = rustBuildInputs;
            nativeBuildInputs = rustNativeBuildInputs ++ [
              rustToolchain
            ];
            shellHook = ''
              # For rust-analyzer 'hover' tooltips to work.
              export RUST_SRC_PATH="${rustToolchain}/lib/rustlib/src/rust/library";
            ''
            + lib.optionalString pkgs.stdenv.isLinux ''
              # Blitz dlopen's these at runtime; make them discoverable when
              # running examples/apps from inside the dev shell.
              export LD_LIBRARY_PATH="${lib.makeLibraryPath runtimeLibs}:$LD_LIBRARY_PATH"
            '';
          };
        };
    };
}
