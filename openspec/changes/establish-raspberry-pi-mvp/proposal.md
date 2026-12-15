# Establish the NixOS VM MVP

## Why

An agent needs a small, discoverable interface to operate a Linux host without shell access or implicit administrative privilege. A demonstration on a pinned NixOS VM ties that interface to real package activation, reboot persistence and operator recovery.

## What Changes

- Boot a pinned NixOS configuration in a documented QEMU guest and run a supervised Elixir/OTP release with an independent recovery path.
- Defer physical Raspberry Pi qualification until hardware is available. Keep the optional SD image profile and the existing change ID for stable references.
- Package the hardware-independent runtime for Docker, LXC system containers and a generic Linux VM. Verify service startup in each environment.
- Define the shared capability registry, execution policy and audit contract. Expose authorized capabilities to gateways through a catalog search and execution API. Gateways such as Opsmaru or Macus authenticate agents and serve them the two Dex tools over MCP. ExOS core serves no MCP itself. A later change (`add-agent-gateway`) adds a local agent gateway that serves MCP only to the host's own instances.
- Deliver workspace files, host inspection, constrained process execution and basic Nix package generations in an agent profile.
- Qualify an external coding agent installing Git and cloning an approved repository, then verify reboot and recovery on the same host.

## Capabilities

### New Capabilities

- [host-platform](specs/host-platform/spec.md) — Boot, persistent state, release supervision and independent recovery.
- [capability-registry](specs/capability-registry/spec.md) — Transport-independent contracts, registration and dispatch.
- [access-control](specs/access-control/spec.md) — Principal and resource policy, approvals, bounded execution and durable audit.
- [gateway-interface](specs/gateway-interface/spec.md) — Gateway-authenticated catalog search, execution and Channels streams, namespaced by context with no version prefix.
- [workspace-files](specs/workspace-files/spec.md) — Native, scoped and bounded filesystem operations.
- [system-inspection](specs/system-inspection/spec.md) — Structured Linux, service and BEAM measurements.
- [process-control](specs/process-control/spec.md) — Process observation, restricted executable invocation and lifecycle control.
- [package-generations](specs/package-generations/spec.md) — Pinned package planning and isolated profile generations.
- [package-adapters](specs/package-adapters/spec.md) — Opt-in, generation-aware capabilities for installed software, beginning with Git clone.

### Modified Capabilities

None. This is the initial proposal.

## Impact

The future implementation will span a host image, release and system service, its public capability contracts, persistent host data, a narrow Nix integration and a Git adapter. The [design](design.md) records boundaries and unresolved choices. The [tasks](tasks.md) split delivery into verifiable increments. Other platforms, general service management, network and storage mutation, remote consoles and workload isolation have separate [roadmap milestones](../../../docs/roadmap.md).
