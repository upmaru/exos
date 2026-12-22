{ pkgs, nixpkgs, packages }:

let
  index = pkgs.writeText "exos-package-index.json" (builtins.toJSON {
    system = pkgs.stdenv.hostPlatform.system;
    inherit (nixpkgs) rev narHash;
    packages = builtins.mapAttrs (_: package: {
      inherit (package) version;
      inherit (package.meta) description;
    }) packages;
  });
in {
  inherit index;
  # One GC root retains the index and every output it describes.
  bundle = pkgs.linkFarm "exos-package-bundle" {
    "index.json" = index;
    packages = pkgs.linkFarm "exos-package-outputs" (builtins.mapAttrs (_: pkgs.lib.getBin) packages);
  };
}
