# Design

## Context

The ExOS MVP defines capability registration, target-bound dispatch, approval, and audit. The current Macus MCP executor runs Incus operations through the shared `opsmaru-incus` library and an owner-private relay. Opsmaru's compute proposal supports native Incus endpoints and an optional connector, and its cloud host proposal starts from a stock OS image. This change introduces a governed ExOS target mode after the MVP. [ExOS architecture](../../../docs/architecture.md) · [Macus executor](https://github.com/upmaru/macus/blob/develop/server/lib/macus/dex/incus_executor.ex) · [Opsmaru cloud provisioning](https://github.com/upmaru/opsmaru/tree/feature/cloud-host-provisioning/openspec/changes/add-cloud-host-provisioning)

## Goals / Non-Goals

**Goals**

- Keep one policy decision and execution path for a governed operation across both deployments.
- Bind the authenticated principal, target, contract, and policy revision to a single auditable execution.
- Retain an independent operator recovery path.

**Non-Goals**

- Automatic placement, cross-host migration, workload capability registration, or a second public MCP endpoint.
- Host VM lifecycle inside the ExOS guest or interposing ExOS on native operator and Docker protocol traffic.

## Decisions

### 1. Assign one policy authority per deployment

| Deployment | Policy authority | Enforcement and routing |
| --- | --- | --- |
| Standalone Macus | Macus supplies the deployment baseline through trusted provisioning. The appliance owner declares local grants within it. | Macus authenticates against its gateway and selects its one appliance. Its ExOS authorizes and audits. |
| Opsmaru-managed cloud host | Operators define policy centrally in Opsmaru. Opsmaru publishes the host's policy with a revision and expiry. | Opsmaru authenticates, checks access to the target and routes to an explicit enrolled host ID. ExOS on that host makes the final decision. |
| Standalone ExOS | The local operator installs the policy through protected local configuration. | ExOS authenticates direct clients and evaluates local policy through the same dispatcher. |

The ExOS policy format describes principal and target grants, operation and resource limits, and approval requirements. Version the format independently of policy revisions and cassette versions. Macus's effective authority is the intersection of the verified caller scopes, baseline constraints, and local grants. Opsmaru's fleet policy is the grant source on enrolled cloud hosts. Incus restrictions in the host remain independent safety limits. Central routing grants bound what an agent can submit and the host evaluates operation-specific policy.

The trusted provisioning or enrollment channel can activate policy. It authenticates the configured issuer and intended target or enrollment generation, validates the complete revision, and activates it atomically. Keep the last verified revision and expiry in protected storage across restarts. Reject older revisions. Reissuing a policy with earlier rules uses a new revision. A bounded validity period lets a disconnected host continue with a verified policy and bounds how long it can accept writes after losing contact. Reconnection reconciles the active host revision. Missing, expired or unusable policy makes the target unavailable for governed writes.

Per-gateway workload rules would need to be copied for direct callers. Evaluating the same declarative contract at the execution boundary keeps that behavior shared.

### 2. Register the contract and bind an optional provider

Provisioning selects a trusted provider package already installed on the execution host, a verified cassette with a pinned digest, and a target binding configured by the deployment. ExOS indexes the cassette and registers dispatch only when the provider supports that version and target. Use protected configuration to reference the provider credential.

The Macus appliance and the Opsmaru cloud image each compose ExOS, the same optional Incus adapter, and local Incus. An Opsmaru cloud VM boots ExOS directly. The adapter uses `opsmaru-incus` with explicitly scoped backend authority. The first slice uses the shared `incus_instance_create` ID and schemas. The provider is responsible for interpreting Incus inputs, including defaults and approved image references. Policy and approval bind the normalized values that actually reach Incus. Use a verified image identity when the rules depend on identity and refuse an input that cannot be resolved within policy. Incus projects enforce resource limits and sensitive configuration restrictions.

The existing Macus executor supplies a reference for binding the shared handler. Hosting the new adapter next to Incus keeps policy admission, audit, and execution in one process boundary and avoids a return trip to the macOS host. A cassette supplies schemas. The provider package and protected target binding supply the implementation and authority.

### 3. Route identities separately from workloads

```mermaid
flowchart TD
    MA["Agent"] --> MG["Macus /mcp"]
    MB["Macus baseline and local owner grants"] -.-> ME["Appliance ExOS<br/>Policy, approval and audit"]
    MG -->|"Verified principal and local target"| ME
    ME -->|"Allowed"| MI["Incus provider → local Incus"]

    OA["Agent"] --> OG["Opsmaru /mcp"]
    OP["Opsmaru policy authority"] -.-> OE["Selected cloud host ExOS<br/>Policy, approval and audit"]
    OG -->|"Verified principal and enrolled host ID"| OE
    OE -->|"Allowed"| OI["Incus provider → local Incus"]
```

Both gateways forward structured calls over authenticated private transport. Bind the verified principal and scopes, operation, target, contract version, deadline and correlation identity to the trusted request. On Opsmaru, include the enrollment generation. The receiving ExOS verifies the sender and target binding. Agent-provided arguments never determine the backend address, transport or credentials. The Incus connection uses its own credential. The first implementation requires an explicit target ID for centrally routed writes, with no automatic substitution if the target is unavailable.

### 4. Commit the authorization decision before calling Incus

Use the ExOS MVP dispatcher for search and execute. Search filters by caller and target. Execute resolves policy-relevant resources, checks current authority and any approval, and commits the attempt and mutation intent before dispatch. Recheck the active policy and approval prerequisites immediately before invoking the provider. Include principal, target, operation, policy revision, correlation ID and the native operation reference when available in the audit outcome.

A denied call or failed audit commit reaches no Incus mutation. A reply lost after dispatch produces an indeterminate outcome. Reconcile using the stored native reference or an authorized read. Keep automated replay disabled.

## Risks / Trade-offs

- A direct route could bypass ExOS. Keep governed credentials separate from native operator credentials and disable the direct write executor for the governed operation. Operators retain independent access for recovery.
- Target or policy state can change after discovery. Bind execution to the enrolled identity and recheck the active policy on the target.
- Policy constraints can drift from Incus configuration. Verify the adapter uses the admitted project, image, profile and network, and use Incus-side restrictions to enforce configured hard limits.

## Migration Plan

1. Keep the MVP and existing operator paths independently usable. Add one opt-in governed mode, then install the provider, verified cassette and deployment policy through the trusted configuration path.
2. Enable the governed create operation on an isolated Macus appliance and an isolated Opsmaru-managed ExOS cloud host. Preserve the shared operation schema and qualify supported workload images.
3. On rollback, withdraw governed discovery and reject new governed writes. Keep workload state and audit data. Authorized operators continue to use the independent recovery path.
