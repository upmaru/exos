# Proposal

## Why

After the ExOS MVP ships, Macus and Opsmaru need a common way to govern agent-driven Incus operations while retaining their own authentication and deployment models. ExOS can apply policy where an operation runs, including on hosts whose workloads use another operating system image.

## What Changes

- Add a declarative deployment policy to ExOS. Macus owns the policy baseline for its appliance and the local owner supplies grants within that baseline. Opsmaru is the policy authority for its enrolled cloud hosts and distributes versioned policy to them. A standalone ExOS operator supplies policy locally.
- Register an optional Incus provider with a verified Tama Dex cassette and a trusted target binding. Package the provider with each Incus deployment and reuse the shared `opsmaru-incus` handler. Keep ExOS core independent of Incus, Macus, and Opsmaru.
- Route authenticated workload calls from Macus `/mcp` to its appliance ExOS. Route calls from Opsmaru `/mcp` to an explicitly selected, enrolled ExOS cloud host. ExOS checks the active policy, approval, and resource scope and records the decision before invoking the provider.
- Qualify `incus_instance_create` first. Reuse its shared operation contract for both deployments and keep the host selector in the caller envelope. Incus enforces its own project limits and supports the workload image permitted by policy.

## Capabilities

### New Capabilities

- `deployment-policy` covers trusted policy ownership, distribution, activation, and unavailable policy.
- `governed-provider-execution` covers optional provider registration, target-bound routing, and admission before Incus execution.

### Modified Capabilities

## Impact

- ExOS extends the post-MVP registry, dispatcher, policy, and audit interfaces. The proposal depends on MVP authentication, approvals, and audit being qualified.
- Macus and its appliance composition supply the baseline, provider and gateway hand-off. The existing macOS runtime and operator recovery paths remain independently available when the guest is down.
- Opsmaru owns the enrolled-host registry and policy distribution. Its existing [compute substrate](https://github.com/upmaru/opsmaru/tree/develop/openspec/changes/add-compute-substrate) and cloud provisioning proposals need a governed ExOS target mode, including booting a cloud image with ExOS and Incus.
- The first slice covers one operation and an explicitly selected target. Automatic placement, capability federation from workload instances, and governance of the native operator and Docker APIs are outside this change.
