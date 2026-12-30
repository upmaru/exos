{
  description = "ExOS management runtime and Linux host profiles";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";

  outputs = { self, nixpkgs }:
    let
      linuxSystems = [ "aarch64-linux" "x86_64-linux" ];
    in {
      nixosModules.exos = import ./nix/modules/exos.nix;
      nixosModules.incus-access = import ./nix/modules/incus-access.nix;
      nixosModules.ingress = import ./nix/modules/ingress.nix;
      nixosModules.providers = import ./nix/modules/providers.nix;
      nixosModules.router = import ./nix/modules/router.nix;
      nixosModules.vz-guest = import ./nix/modules/vz-guest.nix;

      checks.x86_64-linux = {
        incus-access = import ./nix/tests/incus-access.nix {
          pkgs = nixpkgs.legacyPackages.x86_64-linux;
        };
        ingress = import ./nix/tests/ingress.nix {
          pkgs = nixpkgs.legacyPackages.x86_64-linux;
        };
        providers = import ./nix/tests/providers.nix {
          pkgs = nixpkgs.legacyPackages.x86_64-linux;
        };
        router = import ./nix/tests/router.nix {
          pkgs = nixpkgs.legacyPackages.x86_64-linux;
        };
        stop = import ./nix/tests/stop.nix {
          pkgs = nixpkgs.legacyPackages.x86_64-linux;
        };
        service = import ./nix/tests/service.nix {
          inherit (self.packages.x86_64-linux) lua53 lua54;
          packageIndex = self.packages.x86_64-linux.package-index;
          packageBundle = self.packages.x86_64-linux.package-bundle;
          pkgs = nixpkgs.legacyPackages.x86_64-linux;
        };
        uploads = import ./nix/tests/uploads.nix {
          pkgs = nixpkgs.legacyPackages.x86_64-linux;
          nixpkgsRevision = nixpkgs.rev;
        };
        upload-provider = import ./nix/tests/upload-provider.nix {
          pkgs = nixpkgs.legacyPackages.x86_64-linux;
          nixpkgsRevision = nixpkgs.rev;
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
          catalog = packages: import ./nix/catalog.nix { inherit nixpkgs pkgs packages; };
          defaultCatalog = catalog { inherit (pkgs) git jq ripgrep; };
        in {
          default = pkgs.callPackage ./nix/package.nix {};
          exos-incus = pkgs.callPackage ./nix/exos-incus.nix {};
          exos-incus-access = pkgs.callPackage ./nix/exos-incus-access.nix {};
          package-index = defaultCatalog.index;
          package-bundle = defaultCatalog.bundle;
          # Small, separately provisioned profiles for the service test.
          lua53 = (catalog { lua = pkgs.lua5_3; }).bundle;
          lua54 = (catalog { lua = pkgs.lua5_4; }).bundle;
          vm = (host ./nix/hosts/vm.nix).vm;
          vz-image = (host ./nix/hosts/vz.nix).image;
          lxc-rootfs = lxc.tarball;
          lxc-metadata = lxc.metadata;
        });
    };
}
