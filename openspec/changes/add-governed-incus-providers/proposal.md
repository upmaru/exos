# Proposal

## Why

After the ExOS MVP ships, Macus and Opsmaru need a common way to govern agent-driven Incus operations while retaining their own authentication and deployment models. ExOS can apply policy where an operation runs, including on hosts whose workloads use another operating system image.

## What Changes

- Add a declarative allowlist policy to ExOS with three generic modes. In `baseline` mode a provisioning authority supplies a baseline and the local owner grants within it. In `enrolled` mode a central authority issues versioned, target-bound policy. In `standalone` mode a local operator supplies policy. Macus uses `baseline` and Opsmaru uses `enrolled`.
- Give each policy revision one meaning, record the effective policy identity with each decision, and bound disconnected use with an expiry and a clock high-water mark.
- Register an optional Incus provider with a verified Tama Dex cassette, a trusted target binding and a restricted Incus credential limited to restricted projects. The optional guest OTP application `:exos_incus` implements the ExOS provider interface and delegates Incus operations to `:opsmaru_incus`. The core-only release builds and runs without either package.
- In managed deployments Macus or Opsmaru serves agent MCP and calls the selected host’s private HTTP/JSON execution API. Standalone ExOS serves MCP directly. Both adapters use the same dispatcher. Gateways discover operation contract versions, submit signed requests, and recover status and progress by execution ID.
- At HTTP 202, claim a durable execution by dispatch ID and request digest. At admission, commit the step receipt, plan digest, intent and single-use approval together. Expose the execution ID and stage to the agent. Recover a lost MCP reply with the same caller key and query status through the gateway cassette.
- Qualify `incus_instance_create` first, selected by an optional `target_id` input field. While governed mode is active for a target, close every other mutating Incus path to governed credentials.

## Capabilities

### New Capabilities

- `deployment-policy` covers policy modes, allowlist content, revision semantics, effective policy identity, activation, expiry and missing policy.
- `governed-provider-execution` covers optional provider binding, scoped backend authority, the private execution API, standalone MCP access, resumable progress, target selection, exact plans, approvals, receipts, outcome stages and closed alternative write paths.

### Modified Capabilities

## Impact

- ExOS extends the post-MVP registry, dispatcher, policy and audit interfaces. The proposal depends on MVP authentication, approvals and audit being qualified, and on the persistent storage and operation history from `record-system-operations`.
- `opsmaru-incus` needs a read-only preparation step for instance create, submission of a prepared plan, and a negotiated governed schema for routing metadata, caller idempotency keys and asynchronous outcomes. The native Incus body receives only workload arguments.
- Tama Dex reports every executor error as dispatched. Governed calls report their real stage in `governance.stage` through the existing Dex wrapper.
- Macus provisions the guest release and baseline, authenticates callers and presents approval prompts. Its macOS gateway keeps `:opsmaru_incus` for the native Incus client mount at `/1.0`. For a governed target, its `/mcp` gets all Incus descriptors and execution from ExOS, including reads. ExOS owns the database record of each governed request, approval, step, receipt and outcome. The existing macOS runtime and operator recovery paths remain independently available when the guest is down.
- Opsmaru owns the enrolled-host registry, policy distribution, dispatch IDs and relayed approvals. Its [compute substrate](https://github.com/upmaru/opsmaru/tree/develop/openspec/changes/add-compute-substrate) and cloud provisioning proposals need a governed ExOS target mode, including booting a cloud image with ExOS and Incus.
- The first slice qualifies a one-step execution on an explicitly selected target. A follow-on change will qualify bounded, ordered multi-step executions on one host. Automatic placement, capability federation from workload instances, and governance of the native operator and Docker APIs for operators are outside this change.
