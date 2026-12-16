# VM agent workflow

The [VM acceptance test](../openspec/changes/archive/2026-12-16-establish-nixos-vm-mvp/tasks.md) runs OpenCode 1.19.3 on the NixOS test driver, outside the x86-64 QEMU guest. The standalone gateway serves exactly two MCP tools over a private stdio pipe. ExOS core has no MCP listener. Opsmaru enrollment is a separate integration.

```mermaid
sequenceDiagram
    participant C as OpenCode
    participant G as Standalone gateway
    participant H as ExOS on NixOS
    participant O as Test operator
    C->>G: search
    G->>H: Signed POST /catalog/search
    H-->>G: Visible contracts
    G-->>C: Contract and permitted resource pin
    C->>G: execute
    G->>H: Signed POST /executions
    H-->>G: 403 approval_required
    G-->>C: Denied receipt
    O->>H: Approve the exact preview for a fresh dispatch
    C->>G: execute the reviewed input
    G->>H: Signed POST /executions
    H-->>G: Succeeded receipt and result
    G->>H: Same dispatch with a new signature
    H-->>G: Receipt only
    G-->>C: Original result
```

## Repeat the run

On a Linux builder with KVM, run `nix build -L --no-link --no-update-lock-file .#checks.x86_64-linux.service`. The [service check](../nix/tests/service.nix) pins OpenCode, the release, the package bundle and the VM to [flake.lock](../flake.lock). A cached result may skip execution. Use `--rebuild` for a fresh session if the result is already present.

- The [client harness](../nix/tests/standalone/client.py) starts an unmodified CLI with a temporary home and a scripted loopback model. Every tool-enabled model turn must offer exactly `standalone_search` and `standalone_execute`. The model consumes actual MCP results to select contract versions, the pinned package revision, the plan digest and the resource pins. The gateway includes the operator's public resource pin only after ExOS has disclosed the corresponding contract. It verifies the returned bytes, measurements and process outcome. This tests client interoperability and execution. It does not measure autonomous model planning.
- The [single-session gateway](../nix/tests/standalone/gateway.py) binds its operator-launched pipe to one principal and target. It signs private API v1 requests with a disposable ML-DSA-65 key. The gateway and CLI are test-driver programs outside the release. A Unix socket inside the driver's private state directory connects to a dedicated QEMU virtio serial port. Only the service account and the test operator can access the guest device.
- The [guest relay](../nix/tests/preflight.exs) checks the expected step and forwards the original signed bytes through admission and the packaged Unix socket. The [operator script](../nix/tests/git.exs) independently constructs exact inputs, grants, pins and [one-use decisions](execution-intake.md#approved-writes). A separate owner identity approves each write in the disposable instance after a denied attempt. The operator is scripted. The agent receives no signing key, owner scope or approval handle.
- The gateway checks all three retries for the same execution ID and no result. The first session makes 20 tool calls, including three denials and the final empty search after withdrawal. A mismatch fails the run. The driver prints the checked transcript and selected preflight markers. Keep keys, assertions, raw bodies, file contents and process streams out of the record.

## Redacted transcript

Captured on 15 December 2026 from the [passing x86-64 NixOS job](https://github.com/upmaru/exos/actions/runs/49557502373/job/152587949124) at [`da50664`](https://github.com/upmaru/exos/commit/da50664075637ae4dc36a6408bb801e34b764b9c). The release was ExOS `0.1.0-dev` and the Nixpkgs revision was `9aa1957a97793db1ac0df0b9f6a9d1da286a24f9`. The two workspace calls read `demo/README.md` and `demo/.git/HEAD` in that order. Execution IDs vary on each run.

```text
agent OpenCode 1.19.3 standalone gateway 1
agent tools search execute
agent search package.search v1
agent execute package.search succeeded 01a27a04-9813-73a1-a7dd-0ce9b9671e9b
agent search package.plan v1
agent execute package.plan succeeded 01a27a04-98ff-7df7-ad33-aa1f0f31d1a3
agent search package.install v1
agent execute package.install denied approval_required
agent execute package.install succeeded 01a27a04-9a3b-774a-be18-7ea6a0d165fa
agent Git 2.54.0 generation 4f47002ebfd45db5bfe93222d746e370bc53ab6c931a4200feb964a0bf2a2307
agent search git.clone v1
agent execute git.clone denied approval_required
agent execute git.clone succeeded 01a27a04-9dbd-7513-80a9-c30e7de8ebfa
agent search workspace.read v1
agent execute workspace.read succeeded 01a27a04-9f41-7a79-bff1-99e12b2b0457
agent search workspace.read v1
agent execute workspace.read succeeded 01a27a04-a01d-7490-8b67-877b9b098a54
agent verified README and revision 72b1930baaa387ef03df18c020991b9ae2247b08
agent search system.sample v2
agent execute system.sample succeeded 01a27a04-a0ec-740b-8046-40585d9ab064
agent verified Linux, BEAM and service
agent search process.echo v2
agent execute process.echo denied approval_required
agent execute process.echo succeeded 01a27a04-a32e-780e-9b9a-94e399d45d02
agent verified literal operands and exit 0
agent search git.clone hidden after withdrawal
agent complete 20 calls
```

## Reboot persistence

Task 10.2 continues the same run. The driver saves the generation returned by `package.install` and the execution ID from the successful `git.clone` receipt. It powers QEMU off, starts it on the same disk and requires a different Linux boot ID. The systemd service must return with its Unix socket available.

The agent workflow uses a separate instance of the packaged release under the ExOS account. This keeps test grants and the disposable profile out of the system service. On the second boot the fixture reopens its SQLite journal, workspace and profile. The pinned operator script registers handlers and configures the same read grants. The release loads the original gateway public key from the protected seed on disk. The private key stays on the driver. A new OpenCode session uses the same principal and target for 11 calls.

| Check | Required observation |
| --- | --- |
| Git adapter | Discover and execute `git.version`. Match Git 2.54.0, the bundle pin and the first session’s generation. |
| Workspace | Read the same README bytes and detached HEAD through `workspace.read`. |
| Health | Obtain a running service and positive Linux and BEAM measurements from `system.sample`. |
| Access | Repeat the same `process.echo` request without fresh approval. Require HTTP 403 and `approval_required`. The withdrawn clone source stays unavailable. |
| Operator | Use the saved clone ID with [Audit.lookup/2](capability-dispatch.md#operator-lookup). Require the original agent, gateway and target, an allowed intent and its linked successful outcome. Deny the same lookup to the agent even with a claimed read scope. |

Only then does the fixture test grant revocation and roll back the profile. The [failure recovery check](linux-bootstrap.md#independent-recovery-in-a-nixos-vm) then exercises the systemd-managed release.

### Redacted reboot evidence

The [x86-64 KVM job](https://github.com/upmaru/exos/actions/runs/49613825978/job/152790131031) at [`3af8d50`](https://github.com/upmaru/exos/commit/3af8d502ce6f8497b59b630c72ab9ca06fcdf866) completed the cold boot and verification in 28.34 seconds on 15 December 2026 UTC. Both excerpts below come from that run, separate from the earlier 10.1 transcript.

Before shutdown

```text
agent Git 2.54.0 generation 4f47002ebfd45db5bfe93222d746e370bc53ab6c931a4200feb964a0bf2a2307
agent execute git.clone succeeded 01a27af3-0181-74f8-a4e4-8458984fc4d4
agent verified README and revision 72b1930baaa387ef03df18c020991b9ae2247b08
agent execute process.echo denied approval_required
agent complete 20 calls
```

After boot

```text
agent search git.version v1
agent reboot verified Git 2.54.0 generation 4f47002ebfd45db5bfe93222d746e370bc53ab6c931a4200feb964a0bf2a2307
agent verified README and revision 72b1930baaa387ef03df18c020991b9ae2247b08
agent verified Linux, BEAM and service
agent execute process.echo denied approval_required
agent complete 11 calls
preflight operator verified git.clone intent and outcome 01a27af3-0181-74f8-a4e4-8458984fc4d4
preflight reboot complete
```
