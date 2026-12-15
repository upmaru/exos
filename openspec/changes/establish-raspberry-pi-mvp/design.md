# NixOS VM MVP design

## Context

This is a greenfield repository. The [proposal](proposal.md) defines the first deliverable and the [architecture](../../../docs/architecture.md) assigns ownership of durable and runtime state. A cheap mistake to make on a small host is to let a single network-facing process own credentials, command execution and recovery. These interfaces must be testable independently.

## Goals / Non-Goals

A client should be able to discover a permitted operation, inspect its contract and invoke it using the same identity and policy as a local caller. A privileged effect should be attributable even if the release crashes during execution. First qualification covers one pinned NixOS VM, an operator-provisioned agent profile and workspace, and an explicitly enabled Git adapter. System-wide package upgrades, general shell access, arbitrary code workloads and multi-host orchestration are later work.

## Decisions

1. **Place the release under NixOS and systemd.** Pin inputs for the image and release, provision the management service with its own account, and keep protected state on persistent storage. OTP supervises the registry, dispatcher and workers. The host supervises the BEAM and contains external child processes. The alternative of making the BEAM responsible for boot and recovery would couple host repair to a successful release start.
2. **Use one execution boundary.** Each Elixir behaviour implementation supplies a descriptor and a structured invocation. Treat registry IDs as stable API names. Keep implementation bindings private. Authorize discovery and invocation independently, authorize each concrete resource, and have privileged helpers constrain their own operating scope. A per-transport executor would make policy drift possible.
3. **Serve Dex search and execution to gateways, not MCP to agents.** ExOS keeps the Dex index of its operation documents and exposes it through `POST /catalog/search` and `POST /executions`, which accept only requests authenticated under [`gateway-assertions`](https://github.com/upmaru/exos/blob/1d98bd03672414f60565202e32fd5b4c78c03cba/openspec/changes/define-gateway-assertions/specs/gateway-assertions/spec.md). The gateway serves the two MCP tools to the agent and forwards each call. Choose the Dex integration against an external client's two-tool transcript through a gateway. Search returns enough documentation and JSON Schema to construct a valid call. For example, a gateway's `execute` can take `{"operation":"package.install","arguments":{"name":"git"}}` when the principal has a single bound profile and policy permits the action. Return a structured result such as the active generation and package identity. A subsequent search for cloning yields `git.clone` with its source and workspace destination schema. A stale search hit always passes through live authorization and dispatch.
4. **Pin executable identity and constrain what it can do.** For the MVP expose operator-defined argument schemas and a controlled environment, working directory and binary path. Keep interpreters, general-purpose command launchers and unrestricted Git arguments outside the default policy. The Git adapter constructs its own argument vector, enforces allowed sources/destinations and controls configuration and external helpers. Isolate workload execution before admitting arbitrary agent code.
5. **Activate software per profile.** Resolve a plan against the active generation and pinned sources. For [planning and installation](../../../docs/package-planning.md), export a bounded index and matching immutable outputs from the locked flake. Switch a private profile link to a complete generation after approval. Bind it to the host-provided target, system, profile and generation. Serialize activation per profile, reject stale plans, and reconcile the active generation before publishing its adapter view. Scope rollback to profile membership and adapter availability. A clone already written to a workspace is a separate effect. Preserve prior generations over the qualification window.
6. **Journal decisions and reconcile interrupted effects.** Write an authorized mutation intent before dispatch, correlate the terminal outcome with that intent and protect records against agent writes. After restart, compare active generations or other observable effects with the intent. If completion cannot be established, surface an indeterminate outcome for operator review. Blind replay risks duplicating effects. Return stable error categories for denied, invalid, approval-required, unavailable, limit and indeterminate outcomes without leaking internal bindings.
7. **Build a native filesystem backend with resource-aware authorization.** Treat the workspace root as an operator-owned boundary. Perform authorization against the actual object used for the operation, including both endpoints of a move or copy. Use descriptor-relative operations or an equivalent race-safe facility when the standard file APIs alone cannot preserve that boundary. Apply byte, entry and time budgets during traversal and transfer.

## Risks / Trade-offs

| Risk | Mitigation and evidence |
| --- | --- |
| Virtual disk space, writes or memory pressure during builds and indexing | Prefer available substitutes, bound search/output and retention, record disk size, free space and peak memory for the install/clone run |
| Partial Nix activation or durable audit failure | Preserve prior generation, fail closed before new effects, exercise a crash across activation and recover without replay |
| Secret disclosure through package, process or filesystem results | Limit resource scopes, environment inheritance and output, redact configured secrets and exclude protected host paths |
| Service restart hides a persistent fault | Qualify normal automatic recovery and deliberate operator repair while the service cannot start |
| A native library crashes the VM | Isolate complex integrations and demonstrate helper failure containment before using a privileged helper |

## Deployment and recovery

Docker runs the release in the foreground under a non-root account. NixOS hosts, LXC system containers and generic QEMU VMs share a service module. Only the SD image imports the Pi boot configuration. Each deployment operates on its own granted resources. Provisioning or managing other workloads is a later capability.

Start the QEMU runner from a fresh disk. Record the system, memory, boot path, locked inputs and a known-good host generation. Keep that disk for reboot tests. Provision credentials outside the image and verify independent operator access before enabling remote mutations. The service test uses the NixOS test driver as its trusted operator channel. The generic observer stays unprivileged. Update the host release as a NixOS generation. Keep agent profiles and durable state distinct from that host generation. Rehearse operator repair and boot of a known-good configuration, and check policy, audit history, workspace and agent generation after recovery.

## Open questions

| Decision point | Alternatives and selection evidence |
| --- | --- |
| Deferred hardware | Record board, RAM, medium, firmware and image digest, then repeat cold boot, independent recovery and end-to-end checks before claiming Raspberry Pi support. VM results qualify only the VM. |
| Qualifying gateway | Use Opsmaru in enrolled mode for the external agent on the reference VM. The test gateway exists only in the contract suite. The local agent gateway remains restricted to instances on this host. |
| Dex integration and index | Evaluate the available Dex API and packaging against the two-tool contract served by a gateway. In-memory search simplifies startup for a small catalog. SQLite FTS5 can improve ranking and indexing at the cost of a rebuildable on-disk index. Compare latency, memory and permission filtering on the VM |
| Gateway trust and approval transport | Operator-provisioned gateway keys keep bring-up small. A delegated authority enables revocation and multiple gateways. Use `gateway-assertions` for signing and rotation. Select the protected transport and an independent approval path for authorized actors. Agent authentication belongs to the gateway |
| Durable state backend | ExOS uses the Phoenix default stack, so durable state is an Ecto repository on SQLite. Qualify restart, full-disk and corruption behaviour on the VM |
| Nix API and generation implementation | The operator builds and retains each Nix bundle. ExOS selects outputs without invoking Nix at runtime. Updates select an explicit bundle for all installed names. Approved rollback selects a retained directory and restores its catalog. Keep all bundles rooted and allowed through qualification. Record base, destination and correlation before staging. Reconcile the validated current link on reopen and before every write. Preserve existing generations and discard only unpublished new work. Never replay an interrupted operation |
| Packaging and resource budgets | Choose concrete OS, OTP, Phoenix, Dex and Nix revisions plus byte, time and concurrency ceilings during their slices. Publish the tested combination and measured VM resource use. Budgets must be enforceable and visible to the caller |
