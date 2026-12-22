# Implementation tasks

Groups identify prerequisites. Tasks within a group are ordered. Use portable fixtures for contract tests and a pinned NixOS VM as the sole host for MVP acceptance. See the [boot and recovery evidence](../../../../docs/linux-bootstrap.md#bootstrap-evidence).

## 1. Boot and recover the reference host

- [x] 1.1 Pin the reference NixOS VM and record its architecture, memory, Nix inputs and build command. Boot from a fresh disk and verify automatic service startup.
- [x] 1.2 Package a minimal supervised OTP release as a restricted systemd service. Verify the release identity, OS account, automatic start and restart after killing its BEAM on a booted host.
- [x] 1.3 Provision protected persistent directories and document an operator recovery route. On a NixOS VM, stop the release, recover using that route and verify the agent account cannot read credentials or write gateway trust policy.
- [x] 1.4 Package the portable release for Docker, LXC and a generic Linux VM. Boot each deployment, verify the non-root application and shutdown or restart, and document the commands and evidence per target.

## 2. Capability contracts and dispatch

- [x] 2.1 Define the Elixir behaviour and descriptor validation with a read-only fixture. Test complete registration, missing metadata, duplicate IDs and the public descriptor projection.
- [x] 2.2 Add transport-independent dispatch against the live registry. Test the success and failure result shapes, correlation and zero handler calls for invalid arguments or unavailable IDs. Document the adapter-facing contract.

## 3. Policy, approvals and audit (requires 1.3 and 2)

- [x] 3.1 Implement default-deny principal, operation and resource checks. Test scoped discovery, local dispatch, cross-profile denial and revocation between lookup and dispatch.
- [x] 3.2 Choose and document a protected durable store for approvals, intents and audit. Test rejection before effects on write failure, redaction of fixture secrets and operator retrieval by correlation ID.
- [x] 3.3 Bind approvals to a precise plan with expiry and atomic single use. Test unchanged dry-run state, substitution, replay, concurrent attempts and refusal of an approval asserted by the requester.
- [x] 3.4 Add admission budgets and restart reconciliation. Test exhaustion without spawning work, missing policy at startup and interruption after a recorded intent with an unverifiable outcome. Verify no implicit retry.

## 4. Gateway API (requires 2 and 3)

- [x] 4.1 Add the Phoenix endpoint for gateway requests and document gateway key provisioning, rotation, assertion verification and protected transport. A test gateway must be accepted, and an unknown gateway, an invalid, expired or replayed assertion and a direct MCP connection must be refused without host data.
- [x] 4.2 Implement `GET /catalog` and permission-filtered `POST /catalog/search` of contracts and usage docs. Compare candidate indexes with a representative catalog and record the choice. Test schema discovery, hidden exact matches and bounded results.
- [x] 4.3 Connect `POST /executions` to the shared dispatcher. Submit the same fixture read locally and through the test gateway and compare result fields and decisions. Test malformed arguments, hidden IDs, revocation after search and an incompatible API version.
- [x] 4.4 Implement Phoenix Channel joins, renewals and cursor replay through the test gateway under `gateway-assertions`. Check visibility for every event. Test topic and cursor substitutions, replayed renewals, expiry without renewal, revocation while subscribed and a successful renewal with continuous delivery.

## 5. Native system inspection (requires 2 and 3)

- [x] 5.1 Collect CPU, memory, disk, network and uptime from Linux data sources. Test units, interval interpretation and partial results with a missing source. Cross-check a sample on a booted Linux host.
- [x] 5.2 Add service health and BEAM measurements. Publish the supported fields and demonstrate both an authorized sample and denial for a workspace-only agent.

## 6. Workspace filesystem (requires 2 and 3)

- [x] 6.1 Implement root-scoped resolution for actual source and destination objects using native file APIs and a small isolated helper if necessary. Test concurrent replacement, symlinks and protected paths against an outside sentinel file on Linux.
- [x] 6.2 Add list, read, write, mkdir, metadata and permitted mode changes. Verify round trips and read-only denial. Document supported types, limits and error outcomes.
- [x] 6.3 Add copy, move, search and approved delete. Verify both move endpoints, bounded search results, dry-run and approved deletion through the dispatcher.
- [x] 6.4 Add bounded streaming. Verify a multi-chunk binary round trip by digest, limit reporting and interruption during replacement while an earlier complete file exists.

## 7. Restricted processes (requires 1.2, 3 and 6.1)

- [x] 7.1 Implement approved executable identities, typed argv, constrained working directories and controlled environments. Test literal arguments, disallowed options, directory scope and denial of general-purpose launchers.
- [x] 7.2 Add separate bounded output streams, exit status and host-enforced time and resource limits. Test a failing fixture, excess output and descendant cleanup after timeout or resource exhaustion.
- [x] 7.3 Add resource inspection and permitted termination of stable process instances. Test scoped lists, termination, stale handles and management-service protection. Document the operator allowlist format.

## 8. Nix software environments (requires 1.3, 3 and 7.1)

- [x] 8.1 Choose the pinned Nix interface and implement package search, metadata and plan generation. Verify reproducible plans, explicit inputs, an unknown package failure and no activation during planning.
- [x] 8.2 Provision two independently addressed profiles and constrain the activation boundary to the assigned profile. Install and list pinned versions in both, verify the host selection stays fixed and test a cross-profile denial.
- [x] 8.3 Add approved removal, pinned updates, retained generation selection and rollback. Verify each transition and restored version in a disposable profile. Document rollback scope and retention.
- [x] 8.4 Detect stale or duplicate requests and reconcile interrupted activation. Test concurrent writers, realization failure and restart either side of activation. Verify readers see complete generations and retries avoid redundant activation.

## 9. Git adapter (requires 4, 6, 7 and 8)

- [x] 9.1 Bind explicit adapter enablement to compatible installed packages. Verify discovery and dispatch across install, no-adapter install, rollback, permission revocation and service restart.
- [x] 9.2 Add git.clone with a permitted repository source, constrained Git configuration and workspace destination. Verify fixture revision and destination, existing-file preservation and denial of unapproved transports or destinations before external effects. Document the searchable usage example.

## 10. NixOS VM end-to-end acceptance (requires 1–9)

- [x] 10.1 On the reference VM, connect an external MCP-compatible coding agent with only the two MCP tools served by the operator-provisioned standalone gateway. Capture its redacted transcript from package discovery and planning through Git installation, adapter discovery, clone and workspace verification against a known revision. Include Linux and BEAM inspection and a permitted process call. [Redacted transcript](../../../../docs/vm-agent-workflow.md#redacted-transcript)
- [x] 10.2 Reboot the reference VM and use the gateway to verify release availability, profile generation, adapter, clone contents and continued denial of an unauthorized operation. Retrieve the pre-reboot audit correlation through operator access. [Reboot evidence](../../../../docs/vm-agent-workflow.md#reboot-persistence)
- [x] 10.3 Exercise transient release failure and persistent startup failure on the reference VM. Demonstrate automatic restart for the first, independent repair for the second, and successful authenticated inspection after each. [Recovery evidence](../../../../docs/linux-bootstrap.md#recovery-evidence)
- [x] 10.4 Publish a redacted qualification record with VM configuration, pinned system and package inputs, release and client versions, measured memory and storage use, generation IDs, clone revision, audit correlations and recovery observations. Check the record against the host, gateway interface and domain scenarios before declaring MVP support. [Qualification record](../../../../docs/vm-qualification.md)
