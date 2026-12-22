# Optional hardware experiment, separate from the VM flake checks.
let
  project = builtins.getFlake (toString ../.);
  pi = project.inputs.nixpkgs.lib.nixosSystem {
    system = "aarch64-linux";
    modules = [ ./hosts/pi4.nix ];
  };
in pi.config.system.build.sdImage
