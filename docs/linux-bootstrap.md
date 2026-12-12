# Linux bootstrap

The core is a Phoenix application on Bandit with an Ecto repository on SQLite. It serves the private gateway API (REST and Phoenix Channels, no HTML or MCP) on a Unix socket only, and starts without a TCP listener, hardware probe or shell command. Deploy the same application in a foreground container or as a system service. Each environment determines its own devices, mounts and privileges. The first target is the Macus Virtualization.framework appliance; Raspberry Pi firmware belongs in the SD image profile.

Runtime configuration comes from the environment:

| Variable | Default | Meaning |
| --- | --- | --- |
| `EXOS_HTTP_SOCKET` | `/run/exos/http.sock` | Unix socket of the gateway API, reached by the router and the VZ guest bridge |
| `EXOS_STATE_DIRECTORY` | `/var/lib/exos` | Private state directory (mode 0700) holding the journal database `exos.db` |
| `EXOS_DATABASE_PATH` | `$EXOS_STATE_DIRECTORY/exos.db` | Overrides the database path |
| `EXOS_SEED_FILE` | `$CREDENTIALS_DIRECTORY/seed.json`, else `/etc/exos/seed.json` | Appliance seed with the host identity and gateway public keys |

Without a seed, ExOS still starts and `GET /admission` answers `503 keys_unavailable`. The seed format and the assertion contract are defined in [`define-gateway-assertions`](../openspec/changes/define-gateway-assertions/design.md).

## Forwarding to core

After a successful `GET /admission`, preserve the original `exos-assertion`, host, path, query and covered headers. Replace any client-supplied `exos-journal-sequence` with the sequence from the admission response. Core verifies the signed request again and consumes the matching delivery once. A retry needs a fresh assertion.

For a Phoenix WebSocket, admit `GET /socket/websocket?vsn=2.0.0` including its upgrade headers. Then send a fresh signed `JOIN` in the `assertion` field of each join payload. An optional nonnegative integer `after` adds `?after=<number>` to the signed topic path. For example, joining `activity:exos-vz-1` at cursor 17 binds `/activity:exos-vz-1?after=17`. Every join binds the socket's gateway, principal, target, generation and host. Send the `renew` event with a fresh assertion for the same path before the current deadline. A failed renewal leaves the original timer in place. Topics support admission and expiry only until the contexts implement authorized event delivery.

For `POST /executions`, send one `Content-Length` and an inline body of at most 4 MiB. A framing or digest mismatch returns `403 body_integrity` before JSON decoding. The execution controller is still pending, so a verified request currently returns `404 unknown_route`.

## Local development

Tools are pinned in `mise.toml`. Run `mise trust && mise install` once, then from the checkout:

```sh
mise exec -- mix setup        # fetch dependencies and create the development database
mise run check                # format, warnings, Credo, tests and strict OpenSpec validation
mise exec -- mix run --no-halt
```

The last command logs the ExOS release version and serves the API on `.integration/dev/http.sock`, for example `curl --unix-socket .integration/dev/http.sock http://localhost/admission`. To assemble the distributable runtime, run `MIX_ENV=prod mix release`. Build a release on the OS and architecture where it will run. The Nix outputs below package a Linux release with its own Erlang runtime.

## Docker

```sh
docker build -t exos:bootstrap .
docker run --rm --name exos --read-only --tmpfs /tmp --tmpfs /var/lib/exos:uid=10001,gid=10001,mode=0700 --cap-drop ALL --network none exos:bootstrap
```

Expect `Starting ExOS 0.1.0-dev`. In another terminal, `docker exec exos id` shows the service user and `docker stop exos` requests a graceful shutdown. ExOS needs no host devices or Docker socket. The journal lives in `/var/lib/exos`: use a volume owned by UID 10001 instead of the tmpfs to keep it. The API socket is `/tmp/exos/http.sock` inside the container.

## NixOS, LXC and virtual machines

Use Nix with `nix-command` and `flakes` enabled. The flake exposes release, VM and LXC packages for `aarch64-linux` and `x86_64-linux`. From macOS, use a Linux builder for the desired architecture. The Pi SD image requires an ARM64 Linux builder or equivalent build support. Allow disk space for both unpacked closures and image assembly.

- **Existing NixOS host.** Import `nixosModules.exos` from this flake, set `services.exos.enable = true;` in the host configuration and activate it through the host's usual deployment process. The service starts at multi-user boot, runs as `exos`, owns the private state directory `/var/lib/exos` and serves `/run/exos/http.sock`. Set `services.exos.seedFile` to the appliance seed written outside the Nix store; systemd passes it with `LoadCredential=`, and the file must exist when the service starts.
- **Generic Linux VM.** Run `nix build .#vm -o result-vm` on a Linux builder matching the guest architecture. On that Linux host run `result-vm/bin/run-*-vm` from a writable directory. The text console logs in an unprivileged observer with journal access. Use `journalctl -b -u exos` to see startup. The VM uses its own kernel and virtual disk.
- **LXC system container.** The flake builds a root filesystem with systemd and separate metadata for import with Incus. The container uses the Linux kernel of its host. Run the following with the intended local Incus remote selected.

```sh
nix build .#lxc-rootfs -o result-lxc-build
nix build .#lxc-metadata -o result-meta-build
incus image import result-meta-build/tarball/*.tar.xz result-lxc-build/tarball/*.tar.xz --alias exos-bootstrap
incus launch exos-bootstrap exos-dev
incus exec exos-dev -- systemctl status exos
incus exec exos-dev -- journalctl -b -u exos
```

## Apple Virtualization.framework guests

`nixosModules.vz-guest` turns a NixOS configuration into a guest for Virtualization.framework, or any EFI hypervisor with the same virtio devices. Macus imports it for its Incus appliance. The profile:

- boots a unified kernel image through systemd-boot from the EFI system partition, so nothing updates the boot loader in place;
- sends kernel and service output to the virtio console `hvc0`, which VZ attaches as the serial port;
- names the NAT interface `eth0` and configures it by DHCPv4 with systemd-networkd;
- loads the virtio vsock transport;
- has no SSH and no login. Recover a broken guest by replacing its root disk from the host;
- builds a GPT disk image with systemd-repart, without a VM. The root partition grows to fill the disk at boot.

```sh
nix build .#packages.aarch64-linux.vz-image -o result-vz
ls result-vz/   # exos-vz_<version>.raw
```

Attach the raw file as a VZ block device with an EFI boot loader and a virtio console. `nix build .#checks.x86_64-linux.vz-image` boots the same profile under QEMU with UEFI and checks the boot loader, root growth, DHCPv4 on `eth0`, the exOS service and the absence of SSH. Under QEMU the test sends console output to `ttyS0` through `exos.vzGuest.console`, because the test driver owns `hvc0`.

## Raspberry Pi boot and recovery

The initial image profile targets a Pi 4 Model B and microSD. Board RAM, card capacity and cold-boot evidence are recorded at hardware qualification. The flake lock pins the NixOS source that supplies the ARM64 SD image module, Pi boot firmware and U-Boot. Build and hash the image before writing it to dedicated test media.

```sh
nix build .#nixosConfigurations.pi4.config.system.build.sdImage -o result-pi
sha256sum result-pi/sd-image/*.img.zst
```

Before the first boot, mount the card's Linux root partition on a trusted Linux system. Provision a root-owned, mode-0700 directory `/var/lib/exos-recovery` **on that partition**. Place a login password hash for the `operator` account in `operator.hash` inside it, owned by root with mode 0600. Generate the hash interactively with `mkpasswd -m yescrypt` and store it outside the repository and Nix store. Unmount the card, boot the Pi and sign in as `operator` using a local keyboard and display. Test this login before relying on it for recovery.

For an operator with sudo on the Pi, inspect with `systemctl status exos` and `journalctl -b -u exos`. In a controlled test stop the service, confirm the independent console still works, then run `sudo systemctl start exos`. Check that `sudo -u exos test -r /var/lib/exos-recovery/operator.hash` returns nonzero. Keep the board, image digest, release version and cold-boot and recovery observations with the qualification record.

## Bootstrap evidence

| Target | Verified in this checkout |
| --- | --- |
| Local release | Mix tests and production release assembly on Apple silicon macOS |
| Docker | ARM64 Linux, version logged, BEAM as PID 1 and UID 10001, read-only root, no network, clean exit on stop |
| LXC | Built the pinned ARM64 Nix package and container image, imported it into local Incus and booted the instance. systemd enabled the service, the BEAM ran as UID 998 and the state directory was mode 0700. Killing the main process produced a new PID and one automatic restart |
| Generic VM | Evaluated the ARM64 QEMU runner derivation. Building and booting the VM still require verification |
| VZ guest image | Built the x86-64 image and booted it under QEMU UEFI in the NixOS test: UKI boot, root growth, DHCPv4, exOS service, no SSH. Evaluated the ARM64 image. Booting on Virtualization.framework still requires verification on Apple silicon |
| Raspberry Pi | Evaluated the pinned ARM64 SD image derivation. Image build, digest, physical boot and independent recovery still require verification |

The [MVP checklist](../openspec/changes/establish-raspberry-pi-mvp/tasks.md) tracks the remaining implementation and hardware acceptance work.
