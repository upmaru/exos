{ pkgs }:

# Boots the GPT disk image built by the VZ guest profile under QEMU with UEFI,
# the closest portable stand-in for Virtualization.framework. Apple hardware
# acceptance stays a separate, manual step.
pkgs.testers.runNixOSTest {
  name = "exos-vz-image";

  nodes.machine = { config, lib, ... }: {
    imports = [
      ../modules/exos.nix
      ../modules/vz-guest.nix
    ];

    services.exos.enable = true;
    environment.systemPackages = [ pkgs.curl ];
    system.image.id = "exos-vz";
    system.image.version = "test";

    # The test driver's backdoor owns hvc0 under QEMU; VZ uses it for output.
    exos.vzGuest.console = "ttyS0";

    virtualisation.directBoot.enable = false;
    virtualisation.mountHostNixStore = false;
    virtualisation.useEFIBoot = true;
    virtualisation.vlans = [ ];
    virtualisation.fileSystems = lib.mkForce {
      "/" = {
        device = "/dev/disk/by-partlabel/${config.exos.vzGuest.rootPartitionLabel}";
        fsType = "ext4";
      };
    };
  };

  testScript = { nodes, ... }: ''
    import os
    import subprocess
    import tempfile

    image = "${nodes.machine.system.build.image}/${nodes.machine.image.filePath}"
    image_bytes = os.path.getsize(image)
    disk = tempfile.NamedTemporaryFile()
    subprocess.run([
      "${nodes.machine.virtualisation.qemu.package}/bin/qemu-img", "create", "-f", "qcow2",
      "-b", image, "-F", "raw", disk.name, str(image_bytes + 1024 * 1024 * 1024),
    ], check=True)
    os.environ["NIX_DISK_IMAGE"] = disk.name

    with subtest("Boots the unified kernel image through systemd-boot"):
      machine.wait_for_unit("multi-user.target")
      t.assertIn("Boot Loader Specification Type #2", machine.succeed("bootctl status"))
      t.assertIn('IMAGE_ID="exos-vz"', machine.succeed("cat /etc/os-release"))

    with subtest("Grows the root file system to the disk"):
      machine.wait_for_unit("systemd-growfs-root.service")
      root_bytes = int(machine.succeed("df --output=size -B1 / | tail -1").strip())
      t.assertGreater(root_bytes, image_bytes)

    with subtest("Configures eth0 by DHCPv4"):
      machine.wait_until_succeeds("ip -4 -o address show dev eth0 | grep -q 'inet '")
      machine.wait_until_succeeds("ip -4 route show default | grep -q 'dev eth0'")

    with subtest("Starts the ExOS runtime"):
      machine.wait_for_unit("exos.service")
      machine.wait_until_succeeds("journalctl -b -u exos | grep 'Starting ExOS '")
      # The journal is forwarded to the selected console, which the host reads.
      machine.wait_for_console_text("Starting ExOS ")

    with subtest("Serves the gateway API on the socket the guest bridge will reach"):
      machine.wait_until_succeeds("test -S /run/exos/http.sock")
      # This image carries no seed, so admission refuses with keys_unavailable.
      machine.succeed("curl -s --unix-socket /run/exos/http.sock http://localhost/admission | grep -q keys_unavailable")

    with subtest("Offers no remote login and loads the vsock transport"):
      machine.fail("systemctl cat sshd.service")
      machine.succeed("test -d /sys/module/vmw_vsock_virtio_transport")
  '';
}
