# Linux bootstrap

The core is a Phoenix application on Bandit with an Ecto repository on SQLite. It serves the private gateway API (REST and Phoenix Channels, no HTML or MCP) on a Unix socket only, and starts without a TCP listener, hardware probe or shell command. Deploy the same application in a foreground container or as a system service. Each environment determines its own devices, mounts and privileges. Use a pinned NixOS VM for MVP acceptance. The Macus Virtualization.framework appliance has a separate integration check.

Runtime configuration comes from the environment:

| Variable | Default | Meaning |
| --- | --- | --- |
| `EXOS_HTTP_SOCKET` | `/run/exos/http.sock` | Unix socket of the gateway API, reached by the router and the VZ guest bridge |
| `EXOS_STATE_DIRECTORY` | `/var/lib/exos` | Private state directory (mode 0700) holding the journal database `exos.db` and the output spool |
| `EXOS_DATABASE_PATH` | `$EXOS_STATE_DIRECTORY/exos.db` | Overrides the database path |
| `EXOS_SEED_FILE` | `$CREDENTIALS_DIRECTORY/seed.json`, else `/etc/exos/seed.json` | Appliance seed with the host identity and gateway public keys |
| `EXOS_POLICY_MODE`, `EXOS_POLICY_ISSUER` | None | The [deployment policy](deployment-policy.md#select-a-mode): `baseline` or `standalone`, and who issues it. Set both or neither |
| `EXOS_PROVIDERS_DIRECTORY` | `/etc/exos/providers.d` | The [enabled providers](provider-protocol.md#activation-in-core). A host without the directory has none. |
| `EXOS_JOURNAL_CONTENT_MIB` | `1024` | Budget for sealed journal content |
| `EXOS_JOURNAL_CONTENT_DAYS` | `30` | Age limit for sealed journal content |
| `EXOS_JOURNAL_METADATA_DAYS` | `365` | Age limit for journal entries |
| `EXOS_JOURNAL_FREE_MIB` | `512` | Free space below which ExOS refuses new work. `0` turns the check off |

Without a seed, ExOS still starts and `GET /admission` answers `503 keys_unavailable`. See [Gateway access](gateway-access.md) to provision and rotate signing keys, protect the socket and test the private endpoint.

## Journal storage

On NixOS set the limits with `services.exos.journal.contentMiB`, `contentDays`, `metadataDays` and `freeMiB`. The Raspberry Pi 4 image uses a content budget of 256 MiB.

Every five minutes ExOS removes sealed content that is past its age or over the budget, oldest first. Content of unfinished work stays, and so does everything after it. Entries stay too, with the digest of their content, and each removal is recorded as a `journal` entry with event `content_pruned`.

Entries are removed only past their own age limit, and only after a gateway has acknowledged the removal. They stay for at least 30 days after their execution ended, and entries of an execution with an unknown outcome always stay. No gateway can acknowledge yet, so entries stay for now.

When free space falls below the floor, ExOS removes old content whatever its age. If that is not enough, it refuses new work with `storage_low` until space returns. Reads and existing receipts keep working. The journal records `storage_low` and `storage_recovered`, and the service log reports them.

If ExOS cannot measure the free space, it treats storage as low.

## Forwarding to core

After a successful `GET /admission`, preserve the original `exos-assertion`, host, path, query and covered headers. Replace any client-supplied `exos-journal-sequence` with the sequence from the admission response. Core verifies the signed request again and consumes the matching delivery once. A retry needs a fresh assertion.

For a Phoenix WebSocket, admit `GET /socket/websocket?vsn=2.0.0` including its upgrade headers. Then send a fresh signed `JOIN` in the `assertion` field of each join payload. An optional nonnegative integer `after` adds `?after=<number>` to the signed topic path. For example, joining `activity:exos-vz-1` at cursor 17 binds `/activity:exos-vz-1?after=17`. Every join binds the socket's gateway, principal, target, generation and host. Send the `renew` event with a fresh assertion for the same path before the current deadline. A failed renewal leaves the original timer in place. See [execution streams](execution-intake.md#follow-execution-progress) for access, replay and delivery.

For `POST /executions`, send one `Content-Length` and an inline body of at most 4 MiB. A framing or digest mismatch returns `403 body_integrity` before JSON decoding. [Execution intake](execution-intake.md) returns a durable receipt for an authorized submission.

## Local development

Tools are pinned in `mise.toml`. Run `mise trust && mise install` once, then from the checkout:

```sh
mise exec -- mix setup        # fetch dependencies and create the development database
mise run check                # format, warnings, Credo, tests and strict OpenSpec validation
mise exec -- mix run --no-halt
```

The last command logs the ExOS release version and serves the API on `.integration/dev/http.sock`, for example `curl --unix-socket .integration/dev/http.sock http://localhost/admission`. To assemble the distributable runtime, run `MIX_ENV=prod mix release`. Build a release on the OS and architecture where it will run. The Nix outputs below package a Linux release with its own Erlang runtime.

## Docker

Run the image with a read-only root, no network and temporary state. This smoke test uses a disposable container. For persistent journals, mount a volume owned by UID 10001 at `/var/lib/exos`.

```sh
docker build -t exos:bootstrap .
container=$(docker run -d --read-only --tmpfs /tmp \
  --tmpfs /var/lib/exos:uid=10001,gid=10001,mode=0700 \
  --cap-drop ALL --network none exos:bootstrap)
docker exec "$container" timeout 60 sh -c 'until test -S /tmp/exos/http.sock; do sleep 1; done'
docker exec "$container" stat -c '%U %a %n' /var/lib/exos/exos.db
```

Once the socket is ready, check PID 1, request a graceful shutdown and inspect the exit code before removing the container.

```sh
docker exec "$container" cat /proc/1/comm
docker exec "$container" grep '^Uid:' /proc/1/status
docker stop --timeout 15 "$container"
docker logs "$container" 2>&1 | grep 'SIGTERM received'
docker inspect --format '{{.State.ExitCode}}' "$container"
docker rm "$container"
```

Wait for the socket before you stop the container, as above. Docker sends one SIGTERM, and Erlang drops it while the release still loads. Docker then kills the container when the timeout is over. On NixOS the unit repeats the signal.

## NixOS, LXC and virtual machines

Use Nix with `nix-command` and `flakes` enabled. The flake exposes release, VM and LXC packages for `aarch64-linux` and `x86_64-linux`. From macOS, use a Linux builder for the desired architecture. Allow disk space for both unpacked closures and image assembly.

### Existing NixOS host

Import `nixosModules.exos` from this flake, set `services.exos.enable = true;` in the host configuration and activate it through the host's usual deployment process. The service starts at multi-user boot, runs as `exos`, owns the private state directory `/var/lib/exos` and serves `/run/exos/http.sock`. Set `services.exos.seedFile` to the appliance seed written outside the Nix store; systemd passes it with `LoadCredential=`, and the file must exist when the service starts. A gateway connects through the [router](router.md).

### Generic Linux VM

Build the flake's QEMU runner on a matching Linux host. Start it in a fresh private directory so the virtual disk and monitor socket belong to this run. Keep the directory path short and free of spaces or commas.

```sh
nix build --no-update-lock-file .#vm -o result-vm
runner=$(realpath result-vm/bin/run-exos-vm-vm)
work=$(mktemp -d) || exit 1
echo "$work"
(
  cd "$work" || exit 1
  NIX_DISK_IMAGE="$PWD/exos-vm.qcow2" QEMU_NET_OPTS=restrict=on \
  QEMU_KERNEL_PARAMS="systemd.show_status=1 systemd.log_target=console" \
    "$runner" -qmp "unix:$PWD/qmp,server=on,wait=off"
)
echo "QEMU exit code $?"
```

The serial console logs in as `observer`, an unprivileged member of `systemd-journal`. Systemd can report an active unit while the application is still starting. Wait for the endpoint line and verify the identity of the unit's main process.

```sh
id
uname -rm
systemd-detect-virt
nixos-version
timeout 180 sh -c 'until journalctl -b -u exos --no-pager -o cat | grep -F "Running ExOS.Web.Endpoint"; do sleep 2; done'
systemctl show --no-pager exos -p UnitFileState -p ActiveState -p MainPID -p NRestarts
ps -p "$(systemctl show exos -p MainPID --value)" -o pid=,user=,uid=,comm=
stat -c '%U:%G %a %n' /var/lib/exos
```

Request shutdown from a second **host** terminal. In the directory printed above, run `socat - UNIX-CONNECT:qmp`. After the QEMU greeting, send these QMP commands one line at a time, waiting for an empty success response after each.

```jsonl
{"execute":"qmp_capabilities"}
{"execute":"system_powerdown"}
```

Verify `exos.service: Deactivated successfully` on the console, a `SHUTDOWN` event with `guest=true` and `reason=guest-shutdown` on the monitor, and a zero runner exit code. The disposable disk remains in the temporary directory.

### LXC system container

Use a disposable Linux Incus host with an initialized storage pool and a root disk in the default profile. The container shares its host's kernel. Run these commands on that host with unused names. Stop if the import or launch fails.

```sh
nix build --no-update-lock-file .#lxc-rootfs -o result-lxc-build
nix build --no-update-lock-file .#lxc-metadata -o result-meta-build
incus image import result-meta-build/tarball/*.tar.xz result-lxc-build/tarball/*.tar.xz local: --alias exos-bootstrap
incus launch local:exos-bootstrap local:exos-dev
```

Run this probe before and after the restart.

```sh
incus exec local:exos-dev -- sh -ec '
  timeout 120 sh -c "until test -S /run/exos/http.sock; do sleep 1; done"
  systemctl show --no-pager exos -p UnitFileState -p ActiveState -p MainPID -p NRestarts
  pid=$(systemctl show exos -p MainPID --value)
  ps -p "$pid" -o pid=,user=,uid=,comm=
  stat -c "%U:%G %a %n" /var/lib/exos /var/lib/exos/exos.db /run/exos/http.sock
  journalctl -b -u exos --no-pager -o cat | grep -F "Running ExOS.Web.Endpoint"
'
```

In this test container only, terminate the main BEAM to exercise systemd's restart policy.

```sh
incus exec local:exos-dev -- systemctl kill --kill-whom=main --signal=KILL exos
```

Wait for the restart counter to increase, then repeat the probe.

```sh
incus exec local:exos-dev -- timeout 60 sh -c '
  until test "$(systemctl show exos -p NRestarts --value)" -ge 1; do sleep 1; done
'
```

Expect a different main PID under the same user, a second endpoint log entry and the socket back in place. Finish with `incus stop local:exos-dev` before discarding the test host.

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

## Independent recovery in a NixOS VM

Run `nix build -L --no-link --no-update-lock-file .#checks.x86_64-linux.service` on a Linux builder with KVM. Add `--rebuild` to repeat a cached test. The [service check](../nix/tests/service.nix) uses the NixOS test driver as an independent operator console. On a managed VM, provision a separate administrative console before enabling mutations. The generic VM's automatic observer login has no administrative privileges.

### Authenticated inspection

The recovery test exercises the systemd-managed release on `/run/exos/http.sock`. The [OpenCode workflow](vm-agent-workflow.md) on the same VM uses a separate disposable profile and release instance. The recovery test keeps the production start command, service account and private socket. An immutable [test-only startup script](../nix/tests/inspection.exs) registers `system.sample` v2 after OTP boots and grants the owner just that read on `exos-test`. Production deployments must supply their own policy.

On first boot, a fixture unit creates the disposable ML-DSA-65 key and public seed in a root-only directory. Systemd gives ExOS the public seed. The [test gateway](../nix/tests/service_gateway.py) signs a fresh request, obtains a journal sequence from admission and delivers the bound body to `POST /executions`. The test requires a successful receipt, a running service, positive Linux memory and uptime values, and positive BEAM uptime and process count. It compares the stored principal IDs after each recovery.

### Recovery procedure

1. **Transient failure.** The driver records a baseline inspection, kills the main BEAM and waits for systemd's restart counter to increase. It checks that a new BEAM runs as `exos`, the old assertion is still rejected as a replay and a fresh authenticated inspection succeeds.
2. **Persistent failure.** In the disposable VM only, the driver stops the service and installs a runtime drop-in that sets `Restart=no` and directs SQLite to a file under the non-private `/run` directory. The release rejects two consecutive starts before opening that file. The operator checks the failed unit, zero main PID, missing socket and a new `unsafe_state_directory` diagnostic for each attempt. The agent account cannot read the gateway key, replay header or seed, or write the protected state.
3. **Independent repair.** From the driver console, inspect `systemctl show exos.service -p Result -p MainPID -p Restart`, `systemctl cat exos.service` and `journalctl -b -u exos.service`. Remove only the injected `/run/systemd/system/exos.service.d/90-test-recovery.conf`. Run `systemctl daemon-reload` and `systemctl reset-failed exos.service`, verify `Restart=on-failure`, then run `systemctl start exos.service`. The original database stays in place. Confirm a new signed inspection succeeds before returning the host to service.

### Recovery evidence

The [x86-64 KVM job](https://github.com/upmaru/exos/actions/runs/49622093365/job/152819849224) at [`59873d1`](https://github.com/upmaru/exos/commit/59873d107e03eb848f7ff9a39aa80c602665da81) recorded these results on 15 December 2026 UTC. The automatic restart subtest took 5.24 seconds. The independent repair subtest took 13.52 seconds including both failed starts. These durations include verification and are specific to this run.

| Phase | Observation | Signed `system.sample` execution ID |
| --- | --- | --- |
| Baseline | Service running under the ExOS account | `01a27b17-ba36-74b7-ab59-a8a31c5889dd` |
| Automatic restart | New BEAM, higher restart count and replay rejected | `01a27b17-ceb2-7301-91a4-bd4f6cc209b8` |
| Misconfigured starts 1 and 2 | Both reported `unsafe_state_directory` with no main BEAM or API socket | Unavailable |
| Operator repair | Normal restart policy restored, same principal IDs and healthy release | `01a27b18-0384-7ea4-96f3-deeed95a6210` |

## Bootstrap evidence

The Docker, LXC and generic VM checks ran on 2026-12-15 against commit `8df9fe9` (ExOS `0.1.0-dev`). Both Nix targets used the locked NixOS `26.05.20261129.9aa1957`. The generic VM booted Linux `6.18.65`. These checks cover startup and lifecycle with no seed or capability policy. The independent recovery check above exercises signed admission separately.

| Target | Observations |
| --- | --- |
| Local release | Mix tests and production release assembly on Apple silicon macOS |
| Docker | ARM64, Docker 29.8.2. With a read-only root, no network and all capabilities dropped, PID 1 was `beam.smp` with UID 10001. The socket appeared, the journal database was mode 0600, and SIGTERM produced exit 0. |
| LXC | ARM64, Incus 7.0.2, no container network. The enabled service started `beam.smp` as `exos` (UID 998). After SIGKILL, the PID changed from 338 to 596 and `NRestarts` rose from 0 to 1. The endpoint started twice. The socket returned with mode 0660 and the database stayed mode 0600. |
| Independent recovery | The [x86-64 NixOS service check](https://github.com/upmaru/exos/actions/runs/49492343085/job/152361830303) stopped the service, verified agent denial and recovered through the test driver. The existing journal identities survived and a new signed request succeeded. |
| Generic VM | ARM64, QEMU 10.2.4 (TCG), 1 vCPU, 1 GiB RAM, fresh disk. The observer saw the enabled service running `beam.smp` as `exos` (PID 509, UID 998), state mode 0700 and Bandit listening on the Unix socket. Systemd deactivated ExOS successfully, QMP reported `guest-shutdown` and QEMU exited 0. |
| VZ guest image | Built the x86-64 image and booted it under QEMU UEFI in the NixOS test: UKI boot, root growth, DHCPv4, exOS service, no SSH. Evaluated the ARM64 image. Booting on Virtualization.framework still requires verification on Apple silicon |

The [VM qualification record](vm-qualification.md) ties the acceptance results to the [MVP checklist](../openspec/changes/archive/2026-12-16-establish-nixos-vm-mvp/tasks.md).
