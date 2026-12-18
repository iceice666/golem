{
  description = "Golem: a personal assistant with a Gleam core and WASM plugins";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { self, nixpkgs }:
    let
      systems = [ "aarch64-darwin" "x86_64-darwin" "aarch64-linux" "x86_64-linux" ];
      forAll = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
    in
    {
      # The sandbox for the assistant's runs. See nix/sandbox.nix.
      nixosModules.sandbox = import ./nix/sandbox.nix;

      # A node: the user's machine, where the assistant runs work sessions.
      # See nix/node.nix and nix/node-darwin.nix.
      nixosModules.node = import ./nix/node.nix;
      darwinModules.node = import ./nix/node-darwin.nix;

      packages = forAll (pkgs: {
        golem-node = pkgs.callPackage ./nix/node-package.nix { };
      });

      devShells = forAll (pkgs: {
        default = pkgs.mkShell {
          packages = with pkgs; [
            gleam
            erlang
            rebar3
            beamPackages.elixir # Gleam builds the Wasmex dependency with mix
            rustup # reads rust-toolchain.toml and adds the wasm32 target
            sqlite
          ];
          shellHook = ''
            export LANG=''${LANG:-C.UTF-8}
            export ELIXIR_ERL_OPTIONS="+fnu"
          '';
        };
      });
    };
}
