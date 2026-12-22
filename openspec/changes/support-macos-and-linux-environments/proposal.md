# Run Mac apps and Linux workloads through ExOS

## Why

An operator wants to open a Mac application or run a Linux workload through the same ExOS interface. Either action needs the operating system, application runtime and permissions of the selected environment.

## What Changes

- Discover authorized execution environments and select a specific target using the existing catalog search and execution API that gateways serve as MCP search and execute.
- Qualify two targets on one Apple silicon Mac: an interactive macOS session and an ARM64 Linux VM. Also support native Linux execution on a Linux host.
- Launch an installed, approved Mac application bundle and observe it running. Execute an approved Linux program with structured arguments and capture its result inside the selected Linux environment.
- Qualify remote use of the same Mac endpoint from a Linux host. Hosted macOS guests on supported Apple hardware are a further isolation option.

## Capabilities

### New Capabilities

- [execution-environments](specs/execution-environments/spec.md) — target discovery, explicit selection, authorization and attribution for a workload.
- [macos-applications](specs/macos-applications/spec.md) — native application launch and observation in an authorized graphical session.

### Modified Capabilities

None.

## Impact

The shared registry, policy, audit and restricted process execution from the [Linux foundation](../archive/2026-12-16-establish-nixos-vm-mvp/proposal.md) are prerequisites. Local Linux clients retain their existing single-host operations. This proposal adds targeted operations and a native macOS integration. See the [design](design.md) and [implementation checklist](tasks.md).
