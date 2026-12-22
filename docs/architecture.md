# Architecture

## One operation, end to end

An agent's MCP client connects to a gateway, Macus or Opsmaru, which authenticates it and serves Dex `search` and `execute`. The gateway forwards `search` to ExOS's `POST /catalog/search`, which returns a bounded set of capability descriptors visible to that principal. On `execute`, the gateway submits to `POST /executions` with a signed assertion naming the principal, and ExOS passes the principal, operation ID and JSON arguments into a shared dispatcher. The dispatcher resolves the current descriptor, checks policy, validates the arguments and resource scope, checks any approval, records the attempt and calls the Elixir behaviour implementation. The caller receives a structured outcome and a correlation ID. A console or local Elixir application should enter at the same dispatcher. ExOS serves no MCP. Its gateway API uses the Phoenix default stack: REST controllers for requests and Phoenix Channels for streams, namespaced by context name with no version prefix, and Ecto with SQLite for durable state.

Search and execution have different consistency needs. An index can be rebuilt from the registry. Execution needs current registration, authorization and installation state. An index hit never grants permission. Operators can revoke access between discovery and execution.

## Ownership and boundaries

The table describes the NixOS VM foundation. On a Mac, launchd supervises the host service and a per-user helper opens approved apps in the selected graphical session. A Linux VM has its own process, filesystem and privilege boundaries. The shared dispatcher binds each targeted operation and its audit event to the authorized environment. See the [macOS and Linux environment design](../openspec/changes/support-macos-and-linux-environments/design.md).

| Owner | State or responsibility | Restart behavior |
| --- | --- | --- |
| NixOS and Nix | Boot configuration, management release, pinned package inputs and activated package generations | Boot the declared system and recover the active generation |
| Elixir/OTP | Registry views, in-flight work, supervised components, admission and timeouts | Rebuild views and reconcile durable state against observed effects |
| Protected host storage | Policy and credential references, approvals, operation journal, audit events and workspace files | Reopen before serving mutations and preserve uncertain outcomes for reconciliation |
| Linux and systemd | Kernel resources, service identity, privileges, process groups or units, service restart and limits | Start ExOS with restricted credentials and provide an independent operator recovery route |
| Capability-specific helper | Narrow privileged effects on explicitly allowed resources | Report errors across a process boundary and let OTP supervise the caller |

The network-facing release should run unprivileged. Nix activation and any other privileged effect need a scope-limited interface across the privilege boundary. Direct executable invocation uses an argument vector, an approved binary and operation-specific argument constraints. An arbitrary argument vector can still instruct an executable to read secrets, run another program or escape its workspace.

Prefer OTP and Linux interfaces first. Native code that must hold a directory descriptor or call a Linux library can run in an isolated service or via an Erlang Port. Zig is an option for that helper. A NIF shares the VM's failure domain and requires a bounded, demonstrably safe operation. Retain systemd, Bash and conventional utilities where NixOS requires them while reducing the management plane's dependence on command output.

## Domains and dependencies

| Domain | Depends on | First milestone and growth |
| --- | --- | --- |
| Host platform and recovery | NixOS, Linux, QEMU | Boot, persistent state, systemd-managed release, independent recovery |
| Capability registry | Elixir behaviours, supervised runtime | Versioned descriptors, registration and adapter lifecycle |
| Authorization and audit | Host identity, protected durable storage, registry contracts | Principal, resource checks, approvals, limits, attributable outcomes |
| Gateway API and Dex | Registry, authorization and audit | Gateway-authenticated REST and Channels, scoped catalog search and structured dispatch |
| Filesystem | Policy, authorized roots, native file APIs | Bounded workspace operations including metadata, permissions and streaming |
| Observability | Policy, Linux and BEAM data sources | CPU, memory, uptime, disk and network utilization, service health and BEAM metrics. Device inventory, logs, temperature sensors and Pi GPIO expand later |
| Processes and services | Policy, host process supervision | Constrained execution, inspection and termination. General service definitions, restart policy and reconciliation follow |
| Packages and adapters | Policy, [pinned package plans](package-planning.md), Nix generations, registry, constrained invocation | Pinned agent packages and opt-in Git adapter. Separate core OS, host extensions, user/agent environments and guest-local packages |
| Network management | Policy, platform, independent recovery | Planned interface inspection and configuration, addresses, routes, DNS, bridges, VLANs, virtual interfaces, firewall and network namespaces. Prefer Netlink where practical |
| Storage management | Policy, inspection, privilege isolation | Planned disk discovery, filesystem inspection, mounts, volumes, consumption, snapshots, pools and supported ZFS operations |
| Remote console | Authentication, shared dispatcher, independent recovery | Planned OTP SSH interpreter, explicitly privileged developer IEx and shells inside isolated environments |
| Containers and VMs | Network, storage, process supervision, platform qualification | Planned liblxc containers and OCI images, KVM and Cloud Hypervisor VMs, provisioning, lifecycle and resource limits |
| Agent execution environments | Pinned packages, workload isolation, policy | Planned reproducible workspace manifests and confinement using namespaces, containers or VMs |

For observation, prefer Linux `/proc` and `/sys` interfaces, native libraries and Erlang runtime APIs. Report measurement units, timing and unavailable sources explicitly so clients can compare samples across hosts.

The [MVP design](../openspec/changes/archive/2026-12-16-establish-nixos-vm-mvp/design.md) records the decisions behind the qualified VM and the scope of its evidence.
