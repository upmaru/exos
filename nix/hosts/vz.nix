{ ... }:

{
  imports = [
    ../modules/exos.nix
    ../modules/vz-guest.nix
  ];

  networking.hostName = "exos-vz";
  services.exos.enable = true;
  system.stateVersion = "26.05";
  system.image.id = "exos-vz";
}
