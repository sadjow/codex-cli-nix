{
  description = "Nix flake for OpenAI Codex CLI - AI coding assistant in your terminal";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    # Nixpkgs 26.11 removed the Intel macOS package set.
    nixpkgs-darwin.url = "github:NixOS/nixpkgs/nixpkgs-26.05-darwin";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = { self, nixpkgs, nixpkgs-darwin, flake-utils }:
    let
      inherit (nixpkgs) lib;
      intelMac = "x86_64-darwin";
      # flake-utils no longer lists Intel macOS among its default systems.
      systems = lib.unique (flake-utils.lib.defaultSystems ++ [ intelMac ]);
      overlay = final: prev: {
        codex = final.callPackage ./package.nix { runtime = "native"; };
        codex-node = final.callPackage ./package.nix { runtime = "node"; };
        # Both packages install lib/codex, so the stable one takes precedence in a shared profile.
        codex-alpha = lib.lowPrio (final.callPackage ./package.nix {
          runtime = "native";
          nativeBinName = "codex-alpha";
          release = lib.importJSON ./alpha.json;
        });
      };
    in
    flake-utils.lib.eachSystem systems (system:
      let
        pkgs = import (if system == intelMac then nixpkgs-darwin else nixpkgs) {
          inherit system;
          config = lib.optionalAttrs (system == intelMac) {
            # Silence the warning that Nixpkgs 26.05 prints on every evaluation. The README says when support ends.
            allowDeprecatedx86_64Darwin = true;
          };
          overlays = [ overlay ];
        };
      in
      {
        packages = {
          default = pkgs.codex;
          codex = pkgs.codex;
          codex-alpha = pkgs.codex-alpha;
        } // lib.optionalAttrs (system != intelMac) {
          # Nixpkgs 26.05 will not patch the Node.js this variant runs on.
          codex-node = pkgs.codex-node;
        };
        
        apps = {
          default = {
            type = "app";
            program = "${pkgs.codex}/bin/codex";
          };
          codex = {
            type = "app";
            program = "${pkgs.codex}/bin/codex";
          };
          codex-alpha = {
            type = "app";
            program = "${pkgs.codex-alpha}/bin/codex-alpha";
          };
        } // lib.optionalAttrs (system != intelMac) {
          codex-node = {
            type = "app";
            program = "${pkgs.codex-node}/bin/codex-node";
          };
        };

        # The alpha is left out, so that a broken one does not fail the check.
        checks = {
          inherit (pkgs) codex;
        } // lib.optionalAttrs (system != intelMac) {
          inherit (pkgs) codex-node;
        };

        devShells.default = pkgs.mkShell {
          buildInputs = with pkgs; [
            (python3.withPackages (ps: [ ps.pyyaml ]))
            nixpkgs-fmt
            nix-prefetch-git
            cachix
            jq
          ];
        };
      }) // {
        overlays.default = overlay;
      };
}