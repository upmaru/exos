{ modulesPath, ... }:

{
  imports = [
    (modulesPath + "/installer/sd-card/sd-image-aarch64.nix")
    ../modules/exos.nix
  ];

  networking.hostName = "exos-pi4";
  services.exos.enable = true;
  system.stateVersion = "26.05";

  # Provision this hash on the writable root partition before first boot.
  users.mutableUsers = false;
  users.users.operator = {
    isNormalUser = true;
    extraGroups = [ "wheel" ];
    hashedPasswordFile = "/var/lib/exos-recovery/operator.hash";
  };
}
