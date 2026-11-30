{ modulesPath, ... }:

{
  imports = [
    (modulesPath + "/virtualisation/lxc-container.nix")
    (modulesPath + "/virtualisation/lxc-image-metadata.nix")
    ../modules/exos.nix
  ];

  services.exos.enable = true;
  system.stateVersion = "26.05";
}
