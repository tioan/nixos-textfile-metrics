{
  description = "Sandboxed writers for node_exporter's textfile collector on NixOS, and writers built on them";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";

  outputs =
    { nixpkgs, ... }:
    let
      inherit (nixpkgs) lib;
      forSystems = systems: f: lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      modules = ./modules;
    in
    {
      nixosModules = {
        default = ./modules/default.nix;
        hardening = ./modules/hardening.nix;
        textfile-metrics = ./modules/textfile-metrics.nix;
        state-metrics = ./modules/state-metrics.nix;
        unit-cgroup-metrics = ./modules/unit-cgroup-metrics.nix;
        disk-health = ./modules/disk-health.nix;
        fwupd-metrics = ./modules/fwupd-metrics.nix;
        hardware-watchdog = ./modules/hardware-watchdog.nix;
        s3-upload-metrics = ./modules/s3-upload-metrics.nix;
      };

      checks =
        forSystems [ "aarch64-darwin" ] (pkgs: {
          # The writers' parsers and disk-health's smartd schedule, no VM.
          textfile-metrics-parsers = import ./tests/textfile-metrics-parsers.nix { inherit pkgs modules; };
        })
        // {
          x86_64-linux =
            let
              pkgs = nixpkgs.legacyPackages.x86_64-linux;
            in
            {
              textfile-metrics-parsers = import ./tests/textfile-metrics-parsers.nix { inherit pkgs modules; };
              # NixOS VM tests: the sandboxed writers, then the single ones.
              textfile-metrics = import ./tests/textfile-metrics.nix { inherit pkgs modules; };
              textfile-metrics-writers = import ./tests/textfile-metrics-writers.nix { inherit pkgs modules; };
            };
        };

      formatter = forSystems [ "x86_64-linux" "aarch64-darwin" ] (pkgs: pkgs.nixfmt-tree);
    };
}
