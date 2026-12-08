# Design

## Context

The ExOS MVP defines capability registration, target-bound dispatch, approval, and audit. The current Macus MCP executor runs Incus operations through the shared `opsmaru-incus` library and an owner-private relay. That library already requires host approval for privileged config keys and host-path devices, accepts only host-approved image remote names, and defers copy and migration. It authorizes input before it resolves the image remote and project, and it passes an image alias to Incus. Opsmaru's compute proposal defines an optional `target_id` in shared schemas, a stable dispatch ID and an execution receipt contract. Its cloud host proposal starts from a stock OS image. This change introduces a governed ExOS target mode after the MVP. [ExOS architecture](../../../docs/architecture.md) · [Macus executor](https://github.com/upmaru/macus/blob/develop/server/lib/macus/dex/incus_executor.ex) · [Opsmaru compute substrate](https://github.com/upmaru/opsmaru/tree/develop/openspec/changes/add-compute-substrate) · [Opsmaru cloud provisioning](https://github.com/upmaru/opsmaru/tree/feature/cloud-host-provisioning/openspec/changes/add-cloud-host-provisioning)

ExOS requirements in this change describe generic policy modes and a gateway contract. Macus and Opsmaru are the first consumers. Their own obligations belong in their repositories and appear here only as integration tasks.

## Goals / Non-Goals

**Goals**

- Keep one policy decision and execution path for a governed operation in every deployment.
- Bind the authenticated principal, target, exact native plan, policy identity and dispatch ID to a single auditable execution.
- Submit each governed write to Incus at most once, including under redelivery and restart.
- Retain an independent operator recovery path.

**Non-Goals**

- Automatic placement, cross-host migration, workload capability registration, or a second public MCP endpoint.
- Host VM lifecycle inside the ExOS guest or interposing ExOS on native operator and Docker protocol traffic.
- Governing Incus operations other than `incus_instance_create` in the first slice. Governed mode closes the other write paths for governed credentials instead.

## Decisions

### 1. Select one generic policy mode per deployment

| Mode | Policy source | First consumer |
| --- | --- | --- |
| `baseline` | A provisioning authority installs a baseline. The local owner declares grants within it. Effective authority is the intersection of verified caller scopes, baseline and owner grants. | Macus appliance |
| `enrolled` | A central authority issues target-bound policy with a revision and expiry. Effective authority is the intersection of verified caller scopes and the active policy. | Opsmaru-managed cloud host |
| `standalone` | The local operator installs policy through protected local configuration. | Direct ExOS operators |

Trusted deployment configuration selects the mode. Changing the mode discards the active policy, enrollment and pending approvals. A local operator can reconfigure an enrolled host as standalone, but the host keeps no central authority afterwards.

**Policy content is an allowlist.** Grants name principals, targets, operations, projects, image identities, image remotes, profiles, networks, instance types, config keys, device types and resource limits. Anything not listed is denied. The settings that `opsmaru-incus` treats as restricted, such as `raw.*` and `security.privileged`, need an explicit grant and an approval. Keys outside its restricted list, such as `security.nesting` and `linux.sysctl.*`, still need a grant. Version the policy format independently of policy revisions and cassette versions.

**One revision has one meaning.** For a given issuer and target generation, a higher revision activates, the same revision with the same digest is an idempotent reinstall, the same revision with different contents is rejected, and an older revision is rejected. Reissuing earlier rules uses a new revision.

**Effective policy identity.** Every decision records the identity of the policy that governed it. In `baseline` mode that is the baseline revision, the owner-grant revision and the digest of the effective policy. In the other modes it is the issuer, revision and digest.

**Activation and in-flight work.** Activation is atomic. An admission records the policy identity it was decided under. A new policy applies to admissions whose final check starts after activation commits. An admission that already passed its final check completes under the earlier identity and its audit says so.

**Expiry and clocks.** An `enrolled` host persists the last verified revision, digest, expiry and a time high-water mark in protected storage. Time that moves behind the high-water mark makes the policy unusable until the host refreshes it. Losing protected storage leaves the host without policy or enrollment, and it must re-enroll with a new enrollment generation. A disk snapshot can roll back the policy and its high-water mark together. To admit writes after a disconnected restart, the host must verify policy continuity against a rollback-resistant revision and generation outside the restorable disk. Deployments without this facility must confirm the current revision and generation online before serving governed work after restart.

**Missing policy.** Without a valid policy, governed operations are hidden from discovery and both governed reads and writes are refused. ExOS core capabilities that do not depend on a governed provider continue to work.

### 2. Bind an optional provider with scoped Incus authority

Provisioning selects a trusted provider package already installed on the execution host, a verified cassette with a pinned digest, and a target binding configured by the deployment. ExOS indexes the cassette and registers dispatch only when the provider supports that version and target.

Macus selects and pins the guest Mix release in its appliance image. Opsmaru does the same for its cloud host image. Both can include the same optional OTP application, `:exos_incus`, with its verified cassette. The provider implements the ExOS prepare/submit interface and depends on `:opsmaru_incus` for the Incus client, shared schemas and native operation handling. ExOS core builds and boots without either package. Provisioning binds the installed provider to local Incus with a host-specific scoped credential. In standalone mode the local operator selects the composition.

For restricted inputs the adapter satisfies the shared handler’s `allow_restricted?` hook only for settings covered by the host’s admitted plan and validated approval. A gateway scope alone cannot satisfy that hook. The first governed operation uses the shared `incus_instance_create` contract. Expose preparation and prepared-plan submission in `:opsmaru_incus` so the provider can pause for admission and existing direct callers can use the same implementation.

The adapter runs in the ExOS process, which the architecture keeps unprivileged. Its Incus credential is a restricted client certificate limited to the governed projects. It never uses an unrestricted certificate or the local admin socket, because either is equivalent to root on the host. Each governed project is an Incus restricted project, so Incus enforces hard limits and rejects privileged settings even if ExOS admits them by mistake. A provider whose credential or project is not restricted does not register.

### 3. Keep the gateway thin and let ExOS own the operations

```mermaid
flowchart TD
    MA["Agent"] --> MG["Macus /mcp<br/>authentication and routing"]
    MB["Baseline and owner grants"] -.-> ME["Appliance ExOS<br/>Contracts, policy, approval, receipt and audit"]
    MG -->|"Private HTTP over vsock, signed assertion"| ME
    ME -->|"Admitted plan"| MP["Guest exos_incus → opsmaru_incus"]
    MP --> MI["Appliance Incus daemon"]
    MC["Incus CLI with operator credential"] --> MN["Macus /1.0 native gateway"]
    MN -->|"Host-side opsmaru_incus proxy"| MI

    OA["Agent"] --> OG["Opsmaru /mcp<br/>authentication, target check and routing"]
    OP["Central policy authority"] -.-> OE["Selected cloud host ExOS<br/>Contracts, policy, approval, receipt and audit"]
    OG -->|"Private execution API, signed assertion"| OE
    OE -->|"Admitted plan"| OI["Incus provider → local Incus"]
```

| Macus entry point | Caller and route | Execution and history |
| --- | --- | --- |
| `/1.0` on macOS | An independently authorized Incus client uses the native gateway. Macus retains its host-side `:opsmaru_incus` dependency to proxy the Incus protocol to the appliance. | Incus handles the native request under its existing access controls. It creates no governed ExOS execution. |
| `/mcp` on macOS, governed Incus target | Macus authenticates the agent, discovers allowed operations through ExOS and submits over private HTTP. | ExOS applies policy and approvals, records the execution in its database, and invokes the guest provider. Macus relays the result and progress. |

For a governed target, ExOS is the sole source for both discovery and execution of Incus reads and writes. Macus omits its direct composite and native Incus MCP executors from that target’s agent catalogue and dispatch table. A missing capability or unavailable guest yields an unavailable operation. The native mount never serves as fallback. Macus still handles outer-VM start, inspection and recovery through its own host operations. Opsmaru applies the same governed workload routing at its control-plane gateway.

Agents connect to their gateway rather than to each ExOS host. The gateway already owns user and agent authentication, an ExOS inside a Mac guest has no public endpoint, and a fleet agent should not hold one endpoint and credential per host.

**Forwarding contract.** Gateways forward over authenticated private transport, such as vsock for the Macus appliance. Each private request carries a gateway-signed assertion binding the principal and scopes, target ID and applicable enrollment generation, method, resource (including the event cursor), request digest, deadline and unique assertion ID. Submissions also bind the operation, selected contract version and stable dispatch ID. A redelivery uses a fresh assertion for the same dispatch ID and payload. ExOS verifies the gateway key, audience, expiry and digest, and accepts each assertion ID once. Agent-provided arguments never determine the backend address, transport or credentials.

**Trust assumptions.** A gateway that holds its signing key can assert any principal it serves. In `enrolled` mode the central authority issues policy, vouches for identity and routes calls, so compromising it grants whatever its policy allows. Host-side enforcement protects against agent misuse, policy drift between gateway and host, and substituted targets. It does not protect against a compromised central authority. Incus restricted projects and the scoped provider credential remain the backstop.

**Private listener.** In `baseline` and `enrolled` modes ExOS accepts agent calls only from configured gateways. Its direct agent MCP listener is disabled. Operator recovery stays available. Only `standalone` ExOS serves agent MCP at `/mcp`. Its Dex search and execute adapter calls the dispatcher in-process. Managed gateways terminate MCP themselves and translate those calls to the following private interface.

| Private HTTP route | Contract |
| --- | --- |
| `GET /capabilities` | Return operations and supported contract versions visible to the verified caller on the selected host. Macus merges these descriptors with its host-operation cassette for MCP search. |
| `POST /executions` | Submit an ordered `steps` list with stable step IDs. This slice accepts exactly one step. Return HTTP 202 with an `execution_id` and status location only after ExOS durably records the submission and its dispatch ID. |
| `GET /executions/{id}` | Return the authoritative execution and per-step state, including native references and governed outcomes when known. |
| `POST /executions/{id}/approvals` | Relay the authenticated human’s signed decision for the pending step and plan digest. The host records the decision against the existing execution. |
| `GET /executions/{id}/events?after={sequence}` | Return committed events in sequence order after the exclusive cursor. A reachable host can also stream them as server-sent events. |

Route paths are unversioned. The bootstrap response from `GET /capabilities` advertises `execution_api_versions` for the execution, approval, status and event envelopes, separately from the per-operation contract versions. A gateway selects a common API version for subsequent private requests and binds it in the assertion. It also signs the selected operation version on submission. An incompatible peer or unknown envelope version gets a protocol error before an execution is created. HTTP 202 acknowledges host receipt. The existing governed stage `accepted` requires Incus to have returned a native operation ID. The gateway maps host outcomes to the agent-facing Dex examples below.

The host assigns one execution ID per authenticated dispatch. The durable record binds the original request digest and caller to this ID. A matching redelivery returns that execution even if its step is already complete. The step’s admission transaction still owns approval consumption and the mutation intent. Closing the HTTP connection does not cancel the execution. The first submission fixes an admission deadline. Fresh assertion expiry authenticates a redelivery but cannot extend that deadline. At the admission transaction the host checks the deadline again. If it has elapsed, an unadmitted step closes as `not_submitted`. Once admitted, work is observed or reconciled independently of that deadline.

ExOS records committed state transitions with a monotonically increasing sequence per execution. Status, event replay and live subscriptions check current access to the caller’s execution on the bound target and generation. The gateway resumes after its last processed sequence and deduplicates by execution ID and sequence. If the cursor has aged out, it reads the authoritative status and resumes from the sequence in that snapshot. Macus and Opsmaru can relay these events on an authorized Phoenix Channel for UI clients or as MCP progress notifications for an active agent request. An outbound-only host can carry the same messages over the Opsmaru connector.

The submitter needs a current policy grant to read their own execution. An assigned approver can read the pending preview, digest and expiry for their decision. Reading other callers’ full histories requires an explicit operator grant scoped to the target. Apply the same visibility rules to MCP lookup, replay and live delivery. An execution ID alone grants no access.

**Follow-on for multiple steps.** ExOS owns bounded, ordered work on one host. Validate the complete list and supported contract versions before starting. Check current policy and required approvals at each step, with a stable receipt per step. Stop on denial, failure or an indeterminate outcome. Preserve completed effects and report which later steps never started. Redelivery returns the existing execution. Qualify this in a separate change by disconnecting the gateway after the first of two creates and recovering both outcomes with exactly two native submissions. Cross-host placement, migration and failover stay with the central authority.

### 4. Select the target with an input field

The Dex `execute` tool accepts only `cassette`, `operation_id` and `input`, and rejects extra properties. The agent therefore names the target inside `input`. Following Opsmaru's compute proposal, the shared schema gains an optional `target_id`. A central gateway requires it for writes. A gateway with one local target accepts an omitted or matching value and refuses a different one. The gateway moves `target_id` into the signed forwarding assertion, ExOS binds it as the execution target and the provider never receives it. The `support-macos-and-linux-environments` change selects targets with an `environment` argument. At this gateway boundary the public selector is `target_id`. Any adapter for the environment contract maps its selected environment to the same trusted dispatcher target and rejects conflicting selectors.

Governance metadata is an optional, additive `governance` object in the shared result and error schemas. Ungoverned callers never see it. Existing native result fields keep their meaning. Every response about a recorded execution carries its `execution_id`. A request rejected before recording has no execution ID. For a bounded wait ending before a native outcome exists, the negotiated governed response schema accepts a `result` with governance metadata alone. The read-only `execution_status` operation in the gateway’s own cassette takes `target_id` and `execution_id` through ordinary Dex execute and reads the host snapshot under the caller's current authority.

For a governed write the caller supplies an opaque `idempotency_key` inside Dex `input`. Before forwarding, the gateway atomically binds (gateway, authenticated principal, target, key) to a stable dispatch ID, original generation, deadline and digest of the canonical request (operation, contract version and arguments). A matching repeat recovers the same execution. Different content conflicts and a replaced host cannot inherit the submission. This binding is gateway routing state. ExOS owns the execution history. Strip the routing key and selector before passing arguments to the provider. Standalone MCP performs the same mapping locally.

Request through Opsmaru `/mcp`:

```json
{
  "cassette": "opsmaru_incus",
  "operation_id": "incus_instance_create",
  "input": {
    "target_id": "tgt_7c1f9e",
    "idempotency_key": "build-request-42",
    "project": "agents",
    "name": "build-42",
    "image": { "remote": "images", "alias": "debian/12" },
    "start": true
  }
}
```

For that call, the private `POST /executions` body on the selected host is:

```json
{
  "steps": [{
    "step_id": "create",
    "operation_id": "incus_instance_create",
    "input": {
      "project": "agents",
      "name": "build-42",
      "image": { "remote": "images", "alias": "debian/12" },
      "start": true
    }
  }]
}
```

The signed assertion binds the target, selected contract version, body digest and dispatch ID. After recording the request, ExOS returns HTTP 202 with `Location: /executions/ex_42` and `{"execution_id":"ex_42"}`. The gateway uses that resource to recover the execution and render the following MCP outcomes.

If the bounded MCP wait expires before admission, the response still identifies the recorded execution:

```json
{
  "cassette": "opsmaru_incus",
  "operation_id": "incus_instance_create",
  "source": "opsmaru_incus",
  "result": { "governance": { "execution_id": "ex_42", "stage": "pending", "target_id": "tgt_7c1f9e", "enrollment_generation": 3, "dispatch_id": "dsp_51a0…", "correlation_id": "cor_93d2…" } }
}
```

Native acceptance, observed to completion:

```json
{
  "cassette": "opsmaru_incus",
  "operation_id": "incus_instance_create",
  "source": "opsmaru_incus",
  "result": {
    "status": "completed",
    "operation_id": "b1e3…",
    "operation": { "…": "native Operation snapshot" },
    "waited_seconds": 4,
    "governance": {
      "execution_id": "ex_42",
      "stage": "completed",
      "target_id": "tgt_7c1f9e",
      "enrollment_generation": 3,
      "policy": { "issuer": "opsmaru", "revision": 18, "digest": "sha256:…" },
      "plan_digest": "sha256:…",
      "dispatch_id": "dsp_51a0…",
      "correlation_id": "cor_93d2…"
    }
  }
}
```

Denial before native submission:

```json
{
  "cassette": "opsmaru_incus",
  "operation_id": "incus_instance_create",
  "source": "opsmaru_incus",
  "dispatched": true,
  "operation_error": {
    "error": {
      "kind": "policy_denied",
      "message": "config key security.nesting is not granted",
      "governance": { "execution_id": "ex_42", "stage": "not_submitted", "enrollment_generation": 3, "target_id": "tgt_7c1f9e", "policy": { "…": "…" }, "dispatch_id": "dsp_51a0…", "correlation_id": "cor_93d2…" }
    }
  }
}
```

Uncertain submission:

```json
{
  "cassette": "opsmaru_incus",
  "operation_id": "incus_instance_create",
  "source": "opsmaru_incus",
  "result": {
    "status": "uncertain",
    "operation_id": null,
    "operation": null,
    "waited_seconds": 0,
    "governance": { "execution_id": "ex_42", "stage": "indeterminate", "enrollment_generation": 3, "policy": { "issuer": "opsmaru", "revision": 18, "digest": "sha256:…" }, "target_id": "tgt_7c1f9e", "plan_digest": "sha256:…", "dispatch_id": "dsp_51a0…", "correlation_id": "cor_93d2…" }
  }
}
```

Dex sets `dispatched: true` on every executor error, because it only knows that the gateway executor ran. `governance.stage` is the authoritative outcome for governed calls. `pending` means durably recorded work has no observed native outcome yet and can still proceed. `awaiting_approval` identifies a paused step and its expiring plan-bound approval request. `not_submitted` is terminal and means the work will never be sent. `accepted` means Incus returned an operation ID that was not yet observed to finish. `completed` means the outcome was observed. `indeterminate` means a native request may have been accepted. Operation documentation tells agents to read the stage. The governed stage works with the existing Dex error contract.

### 5. Prepare, approve and submit one exact plan

Execution has three steps.

1. **Prepare.** A read-only adapter step resolves every policy-relevant value: project, instance name, type, full image fingerprint and remote, the ordered profiles and the config and devices they expand to, explicit config and devices, and the start flag. An ambiguous fingerprint prefix or an unresolvable alias is refused. The result is a canonical plan and its digest.
2. **Decide.** ExOS evaluates the plan, including expanded profile contents, against the allowlist and checks any approval bound to the plan digest.
3. **Submit.** For governed create the adapter materializes approved profile config and devices in the native body with an explicitly empty profile list, or refuses plans it cannot represent faithfully. This prevents mutable profile names or implicit defaults from changing the admitted effect. The adapter sends exactly the planned body. It sends the full fingerprint, never the alias. Submission refuses to run if the plan digest does not match the admitted one.

Moving an alias after approval therefore cannot change what reaches Incus. If the approved fingerprint is no longer available, the submission fails without falling back to the alias.

**Approvals.** An approval binds the approver, principal, target, enrollment generation, operation, plan digest and expiry, and is single-use. The approver must be authorized by the host's active policy. A requester cannot approve their own request. When a step needs approval, ExOS persists the request, preview, plan digest and expiry under its execution ID, then emits an approval-requested event. Macus or Opsmaru displays that preview to an authenticated human and relays their signed approve or deny decision for that execution and step. ExOS verifies the approver and plan, records the decision, and rechecks current authority and expiry before admitting the step. Denial or expiry closes the step without provider submission. After a gateway restart, the prompt and outcome can be reconstructed from ExOS.

The execution host’s database is authoritative for governed requests and requester identities, prepared plans, approval requests and decisions, step transitions, progress events, provider receipts and results (including indeterminate outcomes). Gateway routing records and UI caches can reference the execution ID. The native operator route and host-owned VM operations have their own audit sources.

### 6. Claim a durable receipt before submission

The host makes two durable commits:

1. **Execution record, before HTTP 202.** Uniquely claim (gateway, target generation, dispatch ID) for the request digest and authenticated principal. Return the same execution ID on an authorized repeat. Reject a different digest before preparing a plan. A new execution starts as `pending`.
2. **Step receipt, at admission.** Uniquely claim (execution ID, step ID), bind the canonical plan digest and active policy identity, consume the verified approval when required, and record mutation intent in one transaction. Only the winner submits. Duplicate deliveries or workers observe the recorded state. A crash after this commit may leave the native outcome indeterminate.

Persist the native operation ID as soon as available. Reconcile with that ID or other evidence tying the observed effect to this specific dispatch. A matching project and instance name alone cannot establish who created it. Without attributable evidence keep the outcome indeterminate and never resubmit automatically.

Publish a reconciliation window. Retain unfinished and indeterminate executions, step receipts, approval history and reconciliation evidence until resolved, then for at least the full window after resolution. Replay cursors may expire earlier when the snapshot and durable history can recover state. After detailed terminal records expire, retain a compact used-key/dispatch marker that rejects stale repeats without creating work. Apply compatible retention to the gateway key mapping so cleanup cannot turn a repeat into a new dispatch.

### 7. Close alternative write paths in governed mode

Governing only `create` would be undone by an ungoverned update or exec. While governed mode is active for a target, gateway credentials issued to agents reach no mutating Incus operation for that target except through ExOS admission. This covers composite and native MCP operations, the native Incus API and Docker. Write operations without a governed provider are unavailable to those credentials. Reads stay available under policy. Operators keep separate credentials for recovery.

## Risks / Trade-offs

- **A direct route could bypass ExOS.** Decision 7 closes the gateway paths, and the restricted Incus credential limits what a leaked ExOS credential can do.
- **Target or policy state can change after discovery.** Execution binds the enrolled identity and the target generation, and the final check uses the active policy.
- **Policy can drift from Incus configuration.** The plan is checked against the allowlist, and Incus restricted projects enforce hard limits on their own.
- **A compromised gateway or central authority.** This is the stated trust assumption in Decision 3. The scoped credential and restricted projects bound the damage.
- **Additive changes to a shared schema.** Adding `target_id` and `governance` needs a version negotiated between the gateway, `opsmaru-incus` and ExOS. A host that does not support the version does not advertise the operation as executable.

## Migration Plan

1. Keep the MVP and existing operator paths independently usable. Add one opt-in governed mode, then install the provider, verified cassette and deployment policy through the trusted configuration path.
2. Enable governed create on an isolated Macus appliance and an isolated Opsmaru-managed ExOS cloud host. Close the alternative write paths for governed credentials on those targets at the same time. Qualify supported workload images.
3. On rollback, withdraw governed discovery and reject new governed writes. Keep workload state, receipts and audit data until uncertain work is reconciled. Authorized operators continue to use the independent recovery path.

## First-slice defaults

Use the existing Dex error wrapper and report the authoritative outcome in `governance.stage`. Publish `target_id` in the governed operation contract. Provision explicit allowlists for the qualified workload, with unlisted config, devices and restricted settings denied by default.
