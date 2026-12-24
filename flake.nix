{
  description = "switchguard: the running NixOS system decides whether the next one may replace it";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAll = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
    in
    {
      nixosModules.default = ./nix/module.nix;

      # `vm-*` boot a NixOS virtual machine each and need KVM.
      checks = forAll (
        pkgs:
        {
          # A configuration that uses the module as the README says, up to a wrapper that starts.
          install =
            let
              host = nixpkgs.lib.nixosSystem {
                modules = [
                  self.nixosModules.default
                  {
                    nixpkgs.hostPlatform = pkgs.stdenv.hostPlatform.system;
                    system.stateVersion = nixpkgs.lib.trivial.release;
                    programs.switchguard.enable = true;
                    programs.switchguard.level = 3;
                  }
                ];
              };
              file = name: host.config.environment.etc."switchguard/${name}".source;
            in
            pkgs.runCommand "switchguard-install" { } ''
              grep -qx 3 ${file "level"}
              ${file "guard"} >$out 2>&1 || true
              grep "run as root" $out
            '';
          unit =
            pkgs.runCommand "switchguard-unit"
              {
                nativeBuildInputs = [
                  pkgs.gitMinimal
                  pkgs.util-linux
                ];
              }
              ''
                cp -r ${self} src && chmod -R u+w src && patchShebangs src >/dev/null
                src/tests/run.sh
                src/tests/mutants.sh
                src/examples/demo.sh
                touch $out
              '';
        }
        // nixpkgs.lib.mapAttrs' (name: value: {
          name = "vm-${name}";
          inherit value;
        }) (import ./tests/vm.nix { inherit pkgs; })
      );

      formatter = forAll (pkgs: pkgs.nixfmt-tree);
    };
}
