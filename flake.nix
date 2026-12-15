{
  description = "ExOS management runtime and Linux host profiles";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";

  outputs = { self, nixpkgs }:
    let
      linuxSystems = [ "aarch64-linux" "x86_64-linux" ];
    in {
      nixosModules.exos = import ./nix/modules/exos.nix;
      nixosModules.ingress = import ./nix/modules/ingress.nix;
      nixosModules.vz-guest = import ./nix/modules/vz-guest.nix;

      checks.x86_64-linux = {
        ingress = import ./nix/tests/ingress.nix {
          pkgs = nixpkgs.legacyPackages.x86_64-linux;
        };
        service = import ./nix/tests/service.nix {
          packageIndex = self.packages.x86_64-linux.package-index;
          pkgs = nixpkgs.legacyPackages.x86_64-linux;
        };
        vz-image = import ./nix/tests/vz-image.nix {
          pkgs = nixpkgs.legacyPackages.x86_64-linux;
        };
      };

      packages = nixpkgs.lib.genAttrs linuxSystems (system:
        let
          host = profile: (nixpkgs.lib.nixosSystem {
            inherit system;
            modules = [ profile ];
          }).config.system.build;
          lxc = host ./nix/hosts/lxc.nix;
          pkgs = nixpkgs.legacyPackages.${system};
        in {
          default = pkgs.callPackage ./nix/package.nix {};
          # Metadata only. No package closures or profile activations.
          package-index = pkgs.writeText "exos-package-index.json" (builtins.toJSON {
            inherit system;
            inherit (nixpkgs) rev narHash;
            packages = builtins.mapAttrs (_: package: {
              inherit (package) version;
              inherit (package.meta) description;
            }) { inherit (pkgs) git jq ripgrep; };
          });
          vm = (host ./nix/hosts/vm.nix).vm;
          vz-image = (host ./nix/hosts/vz.nix).image;
          lxc-rootfs = lxc.tarball;
          lxc-metadata = lxc.metadata;
        });

      nixosConfigurations.pi4 = nixpkgs.lib.nixosSystem {
        system = "aarch64-linux";
        modules = [ ./nix/hosts/pi4.nix ];
      };
    };
}
