{ config, lib, pkgs, modulesPath, ... }:

# A NixOS guest for Apple's Virtualization.framework (and any EFI hypervisor
# with the same virtio devices). The image boots a unified kernel image from
# its EFI system partition, so it carries no boot loader state to update.
# Hosts such as Macus import this profile and add their own services.
let
  efiArch = pkgs.stdenv.hostPlatform.efiArch;
  ukiFile = config.system.boot.loader.ukiFile;
in
{
  imports = [ (modulesPath + "/image/repart.nix") ];

  options.exos.vzGuest = {
    rootPartitionLabel = lib.mkOption {
      type = lib.types.str;
      default = "root";
      description = "GPT partition label of the root file system in the disk image.";
    };
    console = lib.mkOption {
      type = lib.types.str;
      default = "hvc0";
      description = ''
        Kernel console that receives boot and service output. Virtualization.framework
        attaches its serial port as the virtio console hvc0.
      '';
    };
  };

  config = {
    # The image installs systemd-boot and the UKI itself; nothing updates them in place.
    boot.loader.grub.enable = false;

    # Virtualization.framework exposes its serial port as a virtio console.
    # The last console= is /dev/console, so kernel and boot output reach hvc0.
    boot.kernelParams = [ "console=tty0" "console=${config.exos.vzGuest.console}" ];
    # Services log to the journal, which console= does not reach; forward it,
    # so a host reading the serial port sees service output and errors too.
    services.journald.console = "/dev/${config.exos.vzGuest.console}";
    boot.initrd.availableKernelModules = [
      "virtio_pci"
      "virtio_mmio"
      "virtio_blk"
      "virtio_console"
      "virtio_net"
      "virtio_rng"
    ];
    boot.initrd.systemd.enable = true;
    boot.kernelModules = [ "vmw_vsock_virtio_transport" ];

    fileSystems."/" = {
      device = "/dev/disk/by-partlabel/${config.exos.vzGuest.rootPartitionLabel}";
      fsType = "ext4";
      autoResize = true;
    };
    # The host may hand the guest a disk larger than the image.
    boot.growPartition = true;

    # One NAT interface, named eth0 on every hypervisor, configured by DHCPv4.
    networking.usePredictableInterfaceNames = false;
    networking.useNetworkd = true;
    networking.useDHCP = false;
    systemd.network.networks."10-eth0" = {
      matchConfig.Name = "eth0";
      networkConfig = {
        DHCP = "ipv4";
        IPv6AcceptRA = false;
      };
      linkConfig.RequiredForOnline = "routable";
    };

    # The guest has no interactive login. Operators reach it through the host.
    services.openssh.enable = false;
    users.mutableUsers = false;
    # No account can log in. A broken guest is recovered by replacing its root disk from the host.
    users.allowNoPasswordLogin = true;
    documentation.enable = false;

    image.repart = {
      name = "exos-vz";
      # VZ and OVMF expect 512-byte sectors.
      sectorSize = 512;
      partitions = {
        "10-esp" = {
          contents = {
            "/EFI/BOOT/BOOT${lib.toUpper efiArch}.EFI".source =
              "${pkgs.systemd}/lib/systemd/boot/efi/systemd-boot${efiArch}.efi";
            "/EFI/Linux/${ukiFile}".source = "${config.system.build.uki}/${ukiFile}";
            "/loader/loader.conf".source = pkgs.writeText "loader.conf" ''
              timeout 0
            '';
          };
          repartConfig = {
            Type = "esp";
            Format = "vfat";
            Label = "ESP";
            # Minimize does not size vfat well; leave room for a larger arm64 kernel.
            SizeMinBytes = "256M";
            SizeMaxBytes = "256M";
          };
        };
        "20-root" = {
          storePaths = [ config.system.build.toplevel ];
          repartConfig = {
            Type = "root";
            Format = "ext4";
            Label = config.exos.vzGuest.rootPartitionLabel;
            Minimize = "guess";
          };
        };
      };
    };
  };
}
