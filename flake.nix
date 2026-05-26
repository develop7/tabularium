{
  description = "Nix flake for the Tabularium workspace";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = { self, nixpkgs, flake-utils }:
    flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = import nixpkgs { inherit system; };
        lib = pkgs.lib;
        workspace = lib.importTOML ./Cargo.toml;
        version = workspace.workspace.package.version;

        commonNativeBuildInputs = with pkgs; [
          nodejs
          pkg-config
        ];

        commonBuildInputs = with pkgs; [
          sqlite
        ];

        buildUi = ''
          pushd ui
          npm ci --no-audit --fund=false
          npm run build
          popd
        '';

        mkWorkspacePackage = {
          pname,
          cargoBuildFlags,
          binary,
        }:
          pkgs.rustPlatform.buildRustPackage {
            inherit pname version;
            src = ./.;

            cargoLock = {
              lockFile = ./Cargo.lock;
            };

            nativeBuildInputs = commonNativeBuildInputs;
            buildInputs = commonBuildInputs;

            doCheck = false;

            preBuild = buildUi;

            inherit cargoBuildFlags;

            installPhase = ''
              runHook preInstall
              install -Dm755 target/release/${binary} $out/bin/${binary}
              runHook postInstall
            '';
          };
      in
      {
        packages = {
          default = self.packages.${system}.tabularium-server;

          tabularium-server = mkWorkspacePackage {
            pname = "tabularium-server";
            cargoBuildFlags = [ "--package" "tabularium-server" ];
            binary = "tabularium-server";
          };

          tb = mkWorkspacePackage {
            pname = "tabularium-cli";
            cargoBuildFlags = [ "--package" "tabularium-cli" ];
            binary = "tb";
          };
        };

        devShells.default = pkgs.mkShell {
          buildInputs = with pkgs; [
            rustc
            cargo
            clippy
            rustfmt
            nodejs
            sqlite
            pkg-config
            just
            python3
          ];
        };

        formatter = pkgs.nixfmt-rfc-style;
      });
}
