# Raspberry Pi boot and recovery

This optional profile is outside the [VM MVP](roadmap.md). Only the derivation was evaluated previously. Build and hardware qualification remain open. Use an ARM64 Linux builder with flakes enabled from the repository root.

The initial image profile targets a Pi 4 Model B and microSD. Board RAM, card capacity and cold-boot evidence are recorded at hardware qualification. The flake lock pins the NixOS source that supplies the ARM64 SD image module, Pi boot firmware and U-Boot. Build and hash the image before writing it to dedicated test media.

```sh
nix build --impure --file nix/pi-image.nix -o result-pi
sha256sum result-pi/sd-image/*.img.zst
```

Before the first boot, mount the card's Linux root partition on a trusted Linux system. Provision a root-owned, mode-0700 directory `/var/lib/exos-recovery` **on that partition**. Place a login password hash for the `operator` account in `operator.hash` inside it, owned by root with mode 0600. Generate the hash interactively with `mkpasswd -m yescrypt` and store it outside the repository and Nix store. Unmount the card, boot the Pi and sign in as `operator` using a local keyboard and display. Test this login before relying on it for recovery.

For an operator with sudo on the Pi, inspect with `systemctl status exos` and `journalctl -b -u exos`. In a controlled test stop the service, confirm the independent console still works, then run `sudo systemctl start exos`. Check that `sudo -u exos test -r /var/lib/exos-recovery/operator.hash` returns nonzero. Keep the board, image digest, release version and cold-boot and recovery observations with the qualification record.
