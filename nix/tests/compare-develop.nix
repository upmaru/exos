# Temporary: whether a host without the new options is the same system as with develop.
{ old, new }:
let
  pkgs = import (builtins.getFlake "git+file://${new}?shallow=1").inputs.nixpkgs { system = "x86_64-linux"; };
  inherit (pkgs) lib;
  host = change: root:
    let
      package = pkgs.callPackage (/. + "${root}/nix/tests/provider/package.nix") { };
      config = (import (pkgs.path + "/nixos/lib/eval-config.nix") {
        system = null;
        modules = [
          (/. + "${root}/nix/modules/exos.nix")
          (/. + "${root}/nix/modules/providers.nix")
          {
            nixpkgs.pkgs = pkgs;
            boot.loader.grub.enable = false;
            fileSystems."/" = { device = "none"; fsType = "tmpfs"; };
            system.stateVersion = "26.05";
            services.exos = {
              enable = true;
              checkpointKeyFile = "/var/lib/exos-key/checkpoint.der";
              checkpointKey.create = true;
              providers.exos-test = {
                enable = true;
                inherit package;
                bundle = "${package}/share/exos/providers/exos-test";
                target = "local";
              };
              providers.exos-other = {
                enable = true;
                inherit package;
                executable = "${package}/bin/exos_test";
                target = "local";
                label = "other";
              };
            };
          }
          change
        ];
      }).config;
    in {
      system = builtins.unsafeDiscardStringContext config.system.build.toplevel.drvPath;
      units = lib.mapAttrs (_: unit: builtins.unsafeDiscardStringContext unit.text) config.systemd.units;
    };
  before = host { } old;
  after = host { } new;
  control = host { services.exos.providers.exos-test.uid = 450; } new;
in {
  units = lib.length (lib.attrNames after.units);
  exosUnits = lib.filter (lib.hasPrefix "exos") (lib.attrNames after.units);
  changedUnits = lib.filter (name: before.units.${name} or null != after.units.${name} or null)
    (lib.attrNames (before.units // after.units));
  systems = { before = before.system; after = after.system; withUid = control.system; };
  sameSystem = before.system == after.system;
  uidChangesTheSystem = control.system != after.system;
}
