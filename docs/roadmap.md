# Implementation roadmap

The NixOS VM foundation and the subsequent macOS and Linux execution milestone have proposed normative requirements. The remaining phases identify candidate changes and their prerequisites.

| Phase | Increment | Exit evidence |
| --- | --- | --- |
| 1a · Host | Pin and boot a NixOS VM, deploy a supervised OTP release and establish independent recovery | Fresh-disk boot and recovery transcript with the release stopped |
| 1a · Deployment | Package the core for Docker, LXC and generic Linux VMs | An unprivileged Docker run and booted system-container and VM service checks. The [bootstrap guide](linux-bootstrap.md) records evidence per target |
| 1b · Contracts | Add the registry and policy dispatcher, then the gateway API for catalog search and execution | A fixture capability succeeds for one identity, is hidden and denied for another, and produces a redacted audit record |
| 1c · Host reads and workspace | Add Linux/BEAM inspection, then bounded filesystem operations | Native measurements and authorized workspace round-trips, including link escape and size-limit tests |
| 1d · Executables | Add scoped process inspection and constrained invocation | Observe exit status, separate bounded streams, termination and timeout cleanup |
| 1e · Software | Add a pinned agent profile and generation changes, then register a Git adapter | Repeatable install plan, rollback and authorized clone through structured arguments |
| 1f · VM acceptance | Integrate the preceding slices with an external coding agent | On the reference VM, install Git and clone through a gateway, reboot and recover from a management-plane failure. Record the qualification evidence in the [task checklist](../openspec/changes/establish-raspberry-pi-mvp/tasks.md) |
| 1g · Mac and Linux environments | Add explicit target selection, macOS app launch and execution in a preprovisioned Linux guest | On one Apple silicon Mac, use the same gateway to open a real Mac GUI app and run a Linux executable in the guest. From a Linux host, verify local Linux and remote Mac placement. See the [hardware checks](../openspec/changes/support-macos-and-linux-environments/tasks.md) |
| 2 · Host operations | Extend package scopes and Git adapters. Add persistent external service definitions, restart policies, desired-state reconciliation, device/sensor inspection, GPIO and bounded log access | Demonstrate service convergence after reboot, device-specific authorization and host/user package separation |
| 3 · Network and storage | Add network mutation after independent recovery is qualified. Add destructive storage operations after target identity and approval are available | Stage a route change with a timed revert unless independently confirmed. Demonstrate an expired confirmation restores connectivity. Show an unapproved destructive storage plan leaves the disk intact |
| 4 · Remote console | Add SSH-compatible management with OTP SSH and the shared capability dispatcher | Console and gateway API enforce the same permissions. Exercise break-glass recovery with the BEAM down. Grant unrestricted IEx only as explicit administrative access |
| 5 · Workload isolation | Qualify namespace or liblxc containment, OCI images, then Cloud Hypervisor on KVM-capable hosts | Exercise workload creation, quotas, network/storage provisioning, teardown and denial of host access. Qualify native library failures outside the management VM |
| 6 · Agent environments and portability | Combine confinement with workspace manifests. Qualify additional ARM64 and x86-64 boards, VMs and cloud targets individually | Replay an execution from its recorded exact package configuration, workspace, environment, CPU/memory limits, network/filesystem grants and expiry policy. Verify confinement and expiry on the qualified platform |

## Future hardware qualification

[Raspberry Pi 4](raspberry-pi.md) is a separate post-MVP target. Record the board, RAM, medium, firmware and image digest and repeat cold boot, independent recovery and the agent workflow before claiming support. No SD image build or hardware check gates the VM milestone.

Use separate proposals for later phases as requirements mature. Capabilities that depend on hardware features such as GPIO, ZFS or KVM need explicit availability checks on each claimed platform.

For example, a follow-on Git adapter proposal could add `git.status`, `git.diff`, `git.branch`, `git.commit`, `git.pull` and `git.push`. Reading a diff, changing a local branch and publishing commits need distinct permissions and side-effect descriptions.
