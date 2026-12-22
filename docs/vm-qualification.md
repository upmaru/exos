# NixOS VM qualification record

**Result — passed for the pinned x86-64 VM and an external OpenCode client using the standalone gateway.** The agent installed Git, cloned an approved repository and read the same checkout after a cold boot. Signed inspection resumed after both automatic restart and independent operator repair.

The [service check](../nix/tests/service.nix) ran on 15 December 2026 UTC at [`f74ecb5`](https://github.com/upmaru/exos/commit/f74ecb59d15c0c1a88f5fc8fadbb62fa88ff26ef) in [the x86-64 KVM job](https://github.com/upmaru/exos/actions/runs/49629498338/job/152846380191). All measurements, generation IDs and execution IDs below come from this run. This qualification excludes physical hardware, enrolled Opsmaru, instance-local MCP and production sizing.

## Reference system

| Component | Recorded value |
| --- | --- |
| Host | QEMU 10.2.4 with KVM, direct kernel boot, 1 vCPU, 1024 MiB RAM, fresh 1024 MiB virtio disk with ext4 reused for the second boot |
| Guest | NixOS 26.05, Linux 6.18.65, systemd 260.5, unprivileged `exos` service account |
| [Nixpkgs lock](../flake.lock) | `9aa1957a97793db1ac0df0b9f6a9d1da286a24f9` · `sha256-n1a5xx+EsopmJXtW7iCKm/ZdWxndx4FJT8ZFpGbvkXo=` |
| Known-good system on both boots | `/nix/store/kdvgzpih9m58qri3n9bfi0fb4yxlr6bf-nixos-system-machine-test` |
| ExOS 0.1.0-dev | `/nix/store/7l5jziibk0rgd1vnl0m9j4z2v0xcqa8w-exos-0.1.0-dev` |
| Runtime | Elixir 1.19.7, Erlang/OTP 28.5.0.9, OpenSSL 3.6.5. The [Mix lock](../mix.lock) pins Phoenix 1.8.18, ecto_sqlite3 0.27.0, tama_dex 0.3.0 and teals 0.3.0. |
| Client | OpenCode 1.19.3, standalone gateway 1, signed private API v1 |
| Git 2.54.0 bundle | `/nix/store/2k3rhafhl7jsk8242f4yqqd99kimcqdv-exos-package-bundle` |
| Bundle pin | `14f8676832f70f7054a3325491119216bf8e4f8597c55c38e42be6f686b90b5d` |
| Base and rollback generation | `e44599bd1bf27faef28ee7ba1b6e3326cfaa216f1ce7b511256883f3128b28af` |
| Active generation across reboot | `4f47002ebfd45db5bfe93222d746e370bc53ab6c931a4200feb964a0bf2a2307` |
| Verified fixture revision | `72b1930baaa387ef03df18c020991b9ae2247b08` |

The operator supplied a prebuilt bundle, a private `dev` profile and a workspace. Installation switched the profile to an approved selection. The NixOS system stayed unchanged. The test used a local Git bundle and required no network fetch or guest build.

## Memory and storage

The install and clone session peaked at **85,938,176 bytes (82.0 MiB)**. The second session, including rollback, peaked at **83,542,016 bytes (79.7 MiB)**. Each value comes from cgroup v2 `memory.peak` in a fresh systemd scope containing the guest release, measurement wrapper and children including Git. It excludes the separate system service and the external client and gateway. The readings include memory charged for cache.

| Snapshot (bytes) | Guest memory available | Filesystem used | Filesystem available | Workflow state allocated |
| --- | ---: | ---: | ---: | ---: |
| Before installation | 584,278,016 | 22,188,032 | 928,051,200 | 4,096 |
| After clone session | 600,403,968 | 25,657,344 | 924,581,888 | 3,473,408 |
| After cold boot | 619,462,656 | 25,542,656 | 924,696,576 | 3,473,408 |
| After rollback session | 590,622,720 | 24,035,328 | 926,203,904 | 1,966,080 |

The writable filesystem reported 1,020,702,720 bytes. `df -B1` reports space available to ordinary users after reservations. `du -s -B1` counted allocated blocks under the workflow state directory, including SQLite, the profile, source fixture and checkout. It excluded store targets reached through symlinks. State grew by 3,469,312 bytes during the first session. The guest-wide `MemAvailable` samples include unrelated activity and can increase as caches change.

## Execution and recovery

The [client and gateway](vm-agent-workflow.md#repeat-the-run) ran on the test driver. A scripted model used the CLI's two stdio MCP tools, `search` and `execute`. The gateway signed requests with ML-DSA-65 and sent them over a private virtio relay to the guest's Unix socket. The agent workflow ran the packaged release with isolated state. ExOS served no MCP endpoint. A separate scripted operator approved exact writes after the initial denials.

| Session | Observation | Execution ID |
| --- | --- | --- |
| First boot · 20 calls | Searched, planned and installed Git | `01a27b38-9886-77c7-b66e-e1bb4f8a9ff8` |
| First boot | Cloned the pinned revision. The operator matched this ID to the allowed intent and successful outcome after reboot. The agent could not retrieve the audit trail. | `01a27b38-9c31-70d6-8e98-9d54fddbd015` |
| First boot | Verified README and HEAD, sampled Linux, BEAM and service health, then echoed literal operands with exit 0 | `01a27b38-a1ef-7259-885b-50ce29bb81b6` (echo) |
| Second boot · 11 calls | New boot ID, same system and Git generation. Verified Git version and read the same README and HEAD. | `01a27b39-0e20-7ec5-bc92-f84453577889` (version) |
| Second boot | Inspection succeeded. Echo without fresh approval was denied and the withdrawn clone operation stayed hidden. | `01a27b39-10e7-7a79-8eec-953aaceb48a6` (inspection) |

After the agent checks, the operator restored the vetted clone binding and approved a new destination. Rolling back the profile hid the operation and invalidated that approval. Direct dispatch failed and created no destination. Rollback changes profile membership only.

The recovery probe used the **systemd-managed release** on the same VM with a test-only inspection grant and its own journal. All three signed `system.sample` v2 calls returned distinct receipts with unchanged principal IDs.

| Phase | Observation | Execution ID |
| --- | --- | --- |
| Baseline | Authenticated inspection succeeded | `01a27b39-1bc5-7756-8885-d3825ea77794` |
| Automatic restart | SIGKILL ended the BEAM. The restart count rose, the PID changed and a replayed assertion remained denied. | `01a27b39-3244-7c8d-a6d2-835675010e54` |
| Two failed starts | A temporary override disabled restart and pointed SQLite at an unsafe parent. Both attempts reported `unsafe_state_directory` with no BEAM, socket or replacement database. | None |
| Operator repair | The independent test driver removed the override, verified `Restart=on-failure` and started the service. The agent lacked access to credentials and could not modify trust. | `01a27b39-6b6c-7abd-aa78-68fba90609c3` |

The record omits signing material, assertions, approval handles, file contents, raw process output and journal payloads.

## Scenario review

The [MVP proposal](../openspec/changes/archive/2026-12-16-establish-nixos-vm-mvp/proposal.md) limits the acceptance run to the reference VM. The table accounts for all 65 scenarios across nine specs. VM results come from the service check above. [Linux Mix tests](https://github.com/upmaru/exos/actions/runs/49629498338/job/152846379881) supply the contract and negative cases. One conditional gateway scenario remains outside this milestone.

| Specification | VM or lifecycle evidence | Additional checks and limits |
| --- | --- | --- |
| [Host platform](../openspec/changes/archive/2026-12-16-establish-nixos-vm-mvp/specs/host-platform/spec.md) (8) | Unattended service start, same-disk reboot, blocked startup, restart after process death and independent repair while stopped. [Docker, LXC and generic VM](linux-bootstrap.md#bootstrap-evidence) have separate lifecycle results. | [Missing policy](../test/exos/approvals_test.exs) blocks mutation. The VM fault used an unsafe database path. Disk exhaustion and corruption were not injected. |
| [Gateway interface](../openspec/changes/archive/2026-12-16-establish-nixos-vm-mvp/specs/gateway-interface/spec.md) (12) | Signed calls, unsigned rejection, no direct MCP endpoint, filtered discovery, contract-driven install, separate approval and receipt-only retries. | [Catalog](../test/exos/web/catalog_controller_test.exs), [execution](../test/exos/web/execution_controller_test.exs) and [channels](../test/exos/web/gateway_channel_test.exs) check hidden IDs, incompatible versions, asserted approval and stream revocation. **Deferred** — “Agent inside an enabled instance” belongs to [the local gateway change](../openspec/changes/add-agent-gateway/tasks.md). |
| [Registry](../openspec/changes/archive/2026-12-16-establish-nixos-vm-mvp/specs/capability-registry/spec.md) (6) | [Inspection and a byte-exact approved write](../nix/tests/structured.exs) ran with standard shell paths masked and `PATH` set to `/nonexistent`. Echo preserved literal arguments. | [Dispatch](../test/exos/dispatcher_test.exs) and [signed execution](../test/exos/web/execution_controller_test.exs) exercise descriptor completeness, conflicts, caller policy and validation before invocation. |
| [Access control](../openspec/changes/archive/2026-12-16-establish-nixos-vm-mvp/specs/access-control/spec.md) (9) | Denied writes, revocation, stale approval and operator-only audit lookup. | [Approvals](../test/exos/approvals_test.exs), [dispatch](../test/exos/dispatcher_test.exs), package and workspace tests cover resource isolation, preview, substitution, replay, capacity, redaction, audit failure, interruption and denial. |
| [Workspace](../openspec/changes/archive/2026-12-16-establish-nixos-vm-mvp/specs/workspace-files/spec.md) (8) | Read the checkout across boots and verified a binary write independently. | [File operations](../test/exos/workspace_test.exs) and [path resolution](../test/exos/workspace/resolver_test.exs) check round trips, scoped deletion, read-only grants, redirects, protected paths, chunking, search limits and interrupted upload. |
| [Inspection](../openspec/changes/archive/2026-12-16-establish-nixos-vm-mvp/specs/system-inspection/spec.md) (3) | Verified Linux memory and uptime, BEAM process count and service health. | [Linux](../test/exos/inspection/linux_test.exs) and [host](../test/exos/inspection/host_test.exs) cover missing sources and denied inspection. |
| [Processes](../openspec/changes/archive/2026-12-16-establish-nixos-vm-mvp/specs/process-control/spec.md) (5) | Permitted echo exited zero. A fresh unapproved call after reboot failed. | [Lifecycle](../test/exos/process/control_test.exs) and [programs](../test/exos/process/program_test.exs) check child ownership, stale handles, exact arguments, disallowed executables, deadlines, limits and cleanup. |
| [Generations](../openspec/changes/archive/2026-12-16-establish-nixos-vm-mvp/specs/package-generations/spec.md) (8) | [Plan](../nix/tests/package.exs), [separate profiles](../nix/tests/profiles.exs), [recovery](../nix/tests/recovery.exs), Git activation and rollback. | [Package tests](../test/exos/package_test.exs) exercise unknown names, unauthorized scopes, pinned updates, missing outputs, competing plans and idempotent retries. Realization uses prebuilt outputs. |
| [Adapters](../openspec/changes/archive/2026-12-16-establish-nixos-vm-mvp/specs/package-adapters/spec.md) (6) | [Git fixture](../nix/tests/git.exs) checks explicit enablement, caller changes, known revision, withdrawal and refusal after rollback. | [Adapter](../test/exos/package/adapter_test.exs) and [clone](../test/exos/git/clone_test.exs) tests check package-only behavior, unapproved sources and destinations, existing paths and publication races. |

## Reproduce the evidence

On an x86-64 Linux builder with KVM, Nix commands and flakes enabled, check out the recorded revision in a clean tree. Run the following command with a fresh VM disk. Add `--rebuild` if the result is already cached.

```sh
nix build -L --no-link --no-update-lock-file .#checks.x86_64-linux.service
```

Compare the `qualification`, `agent`, `preflight` and `recovery` lines by phase. Expect new execution IDs and variable resource readings. Check that the active generation, revision and clone correlation survive the reboot within the same run. The [workflow guide](vm-agent-workflow.md) and [recovery procedure](linux-bootstrap.md#independent-recovery-in-a-nixos-vm) include earlier runs with their own IDs.
