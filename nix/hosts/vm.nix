{ ... }:

{
  imports = [ ../modules/exos.nix ];

  networking.hostName = "exos-vm";
  services.exos.enable = true;
  system.stateVersion = "26.05";

  # Local development console in the QEMU variant.
  virtualisation.vmVariant = {
    virtualisation.graphics = false;
    virtualisation.memorySize = 1024;
    users.users.observer = {
      isNormalUser = true;
      extraGroups = [ "systemd-journal" ];
    };
    services.getty.autologinUser = "observer";
  };
}
