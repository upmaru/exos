# Design

## Context

The ExOS MVP defines capability registration, target-bound dispatch, approval, and audit. The current Macus MCP executor runs Incus operations through the shared `opsmaru-incus` library and an owner-private relay. That library already requires host approval for privileged config keys and host-path devices, accepts only host-approved image remote names, and defers copy and migration. It authorizes input before it resolves the image remote and project, and it passes an image alias to Incus. Opsmaru's compute proposal defines an optional `target_id` in shared schemas, a stable dispatch ID and an execution receipt contract. Its cloud host proposal starts from a stock OS image. This change introduces a governed ExOS target mode after the MVP. [ExOS architecture](../../../docs/architecture.md) · [Macus executor](https://github.com/upmaru/macus/blob/develop/server/lib/macus/dex/incus_executor.ex) · [Opsmaru compute substrate](https://github.com/upmaru/opsmaru/tree/develop/openspec/changes/add-compute-substrate) · [Opsmaru cloud provisioning](https://github.com/upmaru/opsmaru/tree/feature/cloud-host-provisioning/openspec/changes/add-cloud-host-provisioning)

ExOS requirements in this change describe generic policy modes and a gateway contract. Macus and Opsmaru are the first consumers. Their own obligations belong in their repositories and appear here only as integration tasks.

## Goals / Non-Goals

**Goals**

- Keep one policy decision and execution path for a governed operation in every deployment.
- Bind the authenticated principal, target, exact native plan, policy identity and dispatch ID to a single auditable execution.
- Submit each governed write to Incus at most once, including under redelivery and restart.
- Recover a broken ExOS through appliance operations, never through a path that bypasses ExOS.

**Non-Goals**

- Automatic placement, cross-host migration, workload capability registration, or a second public MCP endpoint.
- Host VM lifecycle inside the ExOS guest or interposing ExOS on native operator and Docker protocol traffic.
- Governing Incus operations other than `incus_instance_create` and the three [instance reads](#9-read-instances-without-a-plan-or-receipt) in the first slice. Governed mode closes the other write paths for governed credentials instead.

## Operation history and recovery

Use the existing SQLite repository and serialized journal writer for provider work. The following checks replace the earlier standalone history prerequisite.

| Responsibility | Owning work and evidence |
| --- | --- |
| Persist admission and reject replays | [Gateway assertions](../define-gateway-assertions/tasks.md) 3.1 and 4.2 own the hash chain, replay claim and clock checks. Exercise replay across restart. |
| Authorize and record before effects | [Host MVP](../archive/2026-12-16-establish-nixos-vm-mvp/tasks.md) 3.1–3.4 and 4.1–4.4 own scoped dispatch, atomic approval consumption, audit by correlation and restart reconciliation. Confirm an interrupted intent stays indeterminate without re-execution. |
| Commit lifecycle history | [State machines](../adopt-eventful-state-machines/tasks.md) 1.1–1.2 own actors and atomic transitions. Apply 2.1 to each new lifecycle. |
| Qualify durable provider history | [Execution journal](../add-execution-journal/tasks.md) sections 1–5 own durable storage, projection rebuild, sealed output, checkpoints, observation, authorized reads, retention and outage recovery. Build the projections alongside provider receipts. |

The existing [approval](../../../test/exos/approvals_test.exs) and [execution](../../../test/exos/web/execution_controller_test.exs) tests cover local interruption and receipt recovery. Before enabling governed create, qualify the provider-specific paths in section 2 of [the checklist](tasks.md) with the journal. Count native submissions across a lost reply and restart. A restored snapshot behind a retained checkpoint must fail closed and cannot revive a spent approval. Exercise the [reference host recovery procedure](../archive/2026-12-16-establish-nixos-vm-mvp/tasks.md) (1.3) separately. Preserve hardware measurements and recovery evidence for each deployment.

## Decisions

### 1. Select one generic policy mode per deployment

| Mode | Policy source | First consumer |
| --- | --- | --- |
| `baseline` | A provisioning authority installs a baseline. The local owner declares grants within it. Effective authority is the intersection of verified caller scopes, baseline and owner grants. | Macus appliance |
| `enrolled` | A central authority issues target-bound policy with a revision and expiry. Effective authority is the intersection of verified caller scopes and the active policy. | Opsmaru-managed cloud host |
| `standalone` | The local operator installs policy through protected local configuration, and a locally configured gateway forwards agent calls. | Hosts with a small local gateway |

Trusted deployment configuration selects the mode. In `baseline` and `standalone` mode the policy is for the host ID of the seed, because hosts with the same image have the same configuration. The seed already tells ExOS who it is. A stored policy counts only while the seed names its host. The grants name the targets that agents use. Changing the mode discards the active policy, enrollment and pending approvals. A local operator can reconfigure an enrolled host as standalone, but the host keeps no central authority afterwards.

**Policy content is an allowlist.** Grants name principals, targets, operations, [namespaces](../record-journal-namespaces/design.md#6-the-policy-uses-the-same-word), image identities, image remotes, profiles, networks, instance types, config keys, device types and resource limits. Anything not listed is denied. For Incus a namespace is a project. The settings that `opsmaru-incus` treats as restricted, such as `raw.*` and `security.privileged`, need an explicit grant and an approval. Keys outside its restricted list, such as `security.nesting` and `linux.sysctl.*`, still need a grant. Version the policy format independently of policy revisions and cassette versions.

**One revision has one meaning.** For a given issuer and target generation, a higher revision activates, the same revision with the same digest is an idempotent reinstall, the same revision with different contents is rejected, and an older revision is rejected. Reissuing earlier rules uses a new revision.

**Effective policy identity.** Every decision records the identity of the policy that governed it. In `baseline` mode that is the baseline revision, the owner-grant revision and the digest of the effective policy. In the other modes it is the issuer, revision and digest.

**Activation and in-flight work.** Activation is atomic. An admission records the policy identity it was decided under. A new policy applies to admissions whose final check starts after activation commits. An admission that already passed its final check completes under the earlier identity and its audit says so.

**Expiry and clocks.** An `enrolled` host persists the last verified revision, digest, expiry and a time high-water mark in protected storage. Time that moves behind the high-water mark makes the policy unusable until the host refreshes it. Losing protected storage leaves the host without policy or enrollment, and it must re-enroll with a new enrollment generation. A disk snapshot can roll back the policy and its high-water mark together. To admit writes after a disconnected restart, the host must verify policy continuity against a rollback-resistant revision and generation outside the restorable disk. Deployments without this facility must confirm the current revision and generation online before serving governed work after restart.

**Owner grants through the gateway.** In `baseline` mode the baseline names the principals who may declare owner grants. Macus provisions the baseline with the appliance release and presents the owner's policy editor. A designated owner replaces the owner grants with `PUT /policy/owner-grants` through the private API, under the same signed gateway assertion as other requests, with the revision in the integrity-checked document body. ExOS refuses a document that grants anything the active baseline excludes and lists the offending entries, so an owner is never shown a grant that cannot take effect. A valid document activates atomically under the revision rules above, and later decisions record the new owner-grant revision and effective digest. A later baseline that narrows authority does not invalidate the stored owner grants. Evaluation keeps using the intersection, and `GET /policy` reports which grants the current baseline no longer permits. Owner grants can name approvers and target-scoped operator readers as well as operations, so the owner decides who may approve and who may see every agent's activity. An agent cannot declare owner grants: its credentials never carry a designated owner principal. In `enrolled` and `standalone` modes this route is refused.

**Agents connected later.** The owner connects agents at any time and under free names. Today that fails: a baseline names exact principals, and ExOS refuses an owner grant for any other. A baseline grant can therefore say whom the owner may add:

```json
"new_principals": [{"gateway": "macus", "prefix": "agent:"}]
```

The owner still names each agent exactly, within that one baseline grant. An agent that nobody named gets nothing. The policy does not look at the gateway today, so the check has to be given it. An older ExOS refuses a baseline with the new field and keeps its current policy, so the format stays `exos-policy/1`.

*Choice for the owner, recommended.* The cost: the provisioner no longer decides which agents exist, only the most that any of them can get. The gateway must sign names under the prefix only for agents that the owner connected. Rejected:

- *The gateway installs a new baseline for each agent.* Whoever can replace the baseline can also raise every limit in it, so it would no longer bound the gateway.
- *A wildcard in grants.* Every agent would get access as soon as it connects, without a decision by the owner about it.
- *`standalone` mode.* One document, with nothing that bounds it.
- *A fixed list of names in the baseline, given out in turn.* A new agent would get the name, and with it the history, of an earlier one.

**Missing policy.** Without a valid policy, governed operations are hidden from discovery and both governed reads and writes are refused. ExOS core capabilities that do not depend on a governed provider continue to work.

### 2. Install providers independently of the ExOS release

Each optional NixOS provider module selects a pinned service package, an installed manifest and a `.tama-cassette` artifact in the same system closure. Macus selects the module in its appliance image, Opsmaru selects it in its enrolled host image, and a standalone operator can enable it directly. Both provider source trees live in `upmaru/exos` under `providers/`. Each contains its handlers, operation contracts and Nix packaging. The provider's Nix build generates the cassette from those contracts and ships it in the same output as the provider and its manifest. The deployment pins that bundle as a unit. The cassette contains the searchable operation descriptions and schemas. The service supplies the executable behavior. Only the intended local service can read its runtime credential, which is supplied outside the Nix store.

The installation manifest identifies the provider and package version, the cassette SHA-256, the local provider protocol version, and the permitted operation IDs and contract versions. Trusted provisioning supplies the provider endpoint, target binding and binding generation separately. At startup and after an upgrade, ExOS verifies the installed artifacts and the running provider against the manifest and target, then atomically activates the matching entries in its Tama Dex registry. The host can register them from its local closure while offline. Discovery ranks only the operations in the verified manifest, cassette and running provider intersection that current policy permits. Execution checks the same binding and current policy again. Installation alone grants no caller access. Removal, a failed provider, an incompatible version or a mismatched digest withdraws that binding's capabilities. Existing history and unrelated core services remain available. Reinstalling an unchanged tuple reuses its registry entry. A package or cassette upgrade activates a new binding only after verification.

#### Cassette sources and installed paths

The following source paths are relative to `upmaru/exos`. Each provider owns the versioned definitions for its operation IDs, inputs and results. The package build generates the cassette from those definitions and records its digest in the manifest. Update the handler and contract together when a capability changes. The NixOS module selects the provider bundle and supplies enablement and target configuration. The provider contract supplies the operation schemas.

| Provider | Cassette source | Artifact under the bundle's Nix store output | Dex catalogue ID |
| --- | --- | --- | --- |
| `exos-incus` | `providers/exos-incus/`. The first contract uses the pinned Incus composite schema and its governed wrapper. | `share/exos/providers/exos-incus/exos-incus.tama-cassette` | `opsmaru_incus`, scoped to the verified governed binding |
| Caddy previews, follow-on | `providers/exos-caddy/`. The preview adapter defines the typed publish, inspect and withdraw contracts. | `share/exos/providers/exos-caddy/exos-caddy.tama-cassette` | `exos-caddy` |

The provider release emits a `manifest.json` alongside each cassette. A catalogue ID is part of the agent contract. The filename locates the package artifact. A governed target may expose the `opsmaru_incus` name from its verified narrow cassette alone. The full upstream Incus catalogue remains on independent native client paths.

#### NixOS activation and ExOS registration

1. Importing a NixOS module makes its options available. Setting `services.exos.providers.<provider-id>.enable` for a configured target includes the pinned provider output in the system closure, defines its provider service or adapter, and adds an entry at `/etc/exos/providers.d/<provider-id>.json`. NixOS generates this root-owned enabled set for the running configuration. The entry points to the pinned manifest and cassette in `/nix/store` and supplies the configured endpoint, target and binding generation. Runtime credentials use separate service credential paths. For the Caddy follow-on, enabling the control adapter supplies the preview contract while the stock Caddy listener follows preview demand.
2. On boot and when the NixOS generation changes the enabled set, the deployment makes ExOS reload or restart with that set. ExOS withdraws superseded bindings before serving from the new set. It activates none before it has read the packaged files of every enabled provider, because only then does it know which of them are in conflict. It verifies the manifest, cassette digest and catalogue ID, configured identity and live provider contract before importing the cassette locally and atomically activating the operations for that target. Search and dispatch both use the same active binding. Cached index rows do not make a provider active. ExOS checks the enabled generation and authenticated peer again before publishing an import result, so a delayed verification cannot restore a disabled binding. Slow provider startup leaves that provider unavailable while ExOS retries verification within its readiness policy. ExOS owns writes to its Tama Dex registry. NixOS owns the unit configuration and the enabled set.
3. Disabling a provider removes its entry from the active generation and withdraws that binding's discovery and admission in ExOS. A known operation ID or cached search response cannot authorize a new call to the withdrawn binding. ExOS reconciles any already admitted steps under their recorded receipts and preserves history. If stopping the adapter prevents observation, ExOS retains the uncertain outcome without replay. For Caddy, the controller withdraws its governed previews and preserves routes outside that binding. Unreferenced cached cassette bytes and old Nix generations can be collected later. A cassette used by another active binding stays indexed.

Track active bindings by provider and target. An index that imports cassettes by public name can share the same digest across bindings. Refuse a conflicting digest for the same name in that index or put each revision in a separate index namespace. A new import or an unload cannot replace a different binding's descriptors.

```mermaid
flowchart TD
    I["providers/exos-incus/<br/>Handler and operation contracts"] -->|"Build generates cassette"| IB["Incus Nix bundle<br/>Service, manifest, Incus cassette"]
    C["providers/exos-caddy/<br/>Handler and operation contracts"] -->|"Build generates cassette"| CB["Caddy Nix bundle · follow-on<br/>Adapter, manifest, Caddy cassette"]
    IB --> E["Enable a provider module for a target<br/>Nix adds an enabled entry"]
    CB --> E
    E --> V["ExOS verifies digest, target<br/>and live provider contract"]
    V -->|"Verified"| R["ExOS activates operations in Tama Dex<br/>Policy filters discovery and dispatch"]
    V -->|"Unavailable or incompatible"| X["Binding stays inactive<br/>Other providers remain available"]
    R --> D["Disable module<br/>Nix removes the enabled entry"]
    D --> W["ExOS withdraws the binding<br/>Keeps history and receipts"]
```

#### Installed paths

Nix builds everything in the store from the pinned sources. Mutable state, sockets and credentials live outside the store under paths each module owns.

| What | Path | Owner and mode | Written by |
| --- | --- | --- | --- |
| Provider bundle: service, `manifest.json`, cassette | `/nix/store/<hash>-<provider>-<version>/` | root, read-only | Nix build |
| Enabled set | `/etc/exos/providers.d/<provider-id>.json` | root, 0644 | NixOS activation, per generation |
| ExOS durable state: Ecto repository with execution records and journal | `/var/lib/exos/exos.sqlite3` | `exos`, 0600 in a 0700 directory | ExOS |
| ExOS Tama Dex index, derived from activated cassettes | `/var/lib/exos/dex/index.sqlite3` | `exos`, 0600 | ExOS. Recreated empty if its schema is unknown and rebuilt from the enabled set |
| Provider sockets | `/run/exos-providers/<provider-id>/http.sock` | Directory 0750, socket 0660, provider user and a group of the same name. Only ExOS core joins it, and the router if the provider has a hostname label. One group for all providers would let each reach the others' sockets | systemd `RuntimeDirectory=` of the provider unit |
| `exos-incus` Incus client certificate and key | `/run/credentials/exos-incus.service/incus-client.crt` and `incus-client.key` | Visible only to that unit | systemd `LoadCredential=` from a root-owned 0600 source the deployment provisions outside the store |
| `exos-incus` replay guard | `/var/lib/exos-incus/` | `exos-incus`, 0700 | The provider, through systemd `StateDirectory=` |
| Caddy admin socket | `/run/exos-ingress/admin.sock` | `caddy:exos-ingress`, directory `0710`, socket `0660`. Only Caddy and the ingress adapter belong to the group. Reapply on socket recreation. | `services.exos.ingress` |
| Caddy data and local PKI | `/var/lib/caddy/` | `caddy`, 0700 | Caddy |

Each provider runs as its own system user under a NixOS-defined unit with no ambient capabilities. The ExOS core user cannot read a provider's credentials, and a provider cannot read ExOS's database. A provider's `/etc/exos/providers.d` entry names its socket path, so ExOS never derives it. Deleting a provider's state directory loses only its replay guard. ExOS then treats any unresolved step for that binding as indeterminate and never resubmits it.

#### Incus provider service

Package `exos-incus` from `providers/exos-incus/` as its own supervised unprivileged service. Its separate Mix project builds an OTP release that uses `:opsmaru_incus`. The ExOS core Mix project and release carry neither Incus package. Generate the first governed cassette from the pinned composite schema for `incus_instance_create` and the negotiated governed input and result shapes. Retain the explicit operation allowlist at registration even with a narrow cassette. The full Incus cassette remains available for existing native client integrations. Its broad catalogue grants no authority through this provider.

The provider speaks the HTTP and JSON provider protocol (`exos-provider/1`, defined in `add-routed-workload-providers`) over one private Unix socket provisioned by the host. Operation inputs and results are typed by the cassette's JSON Schemas, so the protocol needs no second schema system. A protected socket directory and verified service identities limit the channel to the configured ExOS core and provider. The protocol supports version and capability discovery, read-only plan preparation, submission of an admitted plan, and receipt lookup and observation. Bound messages, concurrent calls and deadlines. The local protocol version is independent of the gateway's unversioned HTTP execution routes and of operation contracts. Agent input selects an operation and target through the gateway contract. Provisioning controls provider endpoints, peers and credentials.

The adapter supplies `allow_restricted?` only for the restricted settings covered by the exact admitted plan and validated approval. The Incus certificate is available only to the provider service and limited to configured restricted projects. The provider uses neither the Incus admin socket nor an unrestricted certificate. Incus restrictions enforce limits independently of ExOS. The shared `:opsmaru_incus` implementation provides the read-only preparation and prepared-plan submission so direct and governed callers can reuse native validation.

ExOS commits the step receipt and admission before submitting. The provider accepts the authenticated core's exact execution and step receipt, canonical plan digest, operation contract version and installed binding generation. Before forwarding, it durably fences that receipt against duplicate or changed submission. A provider-local replay guard may retain minimal receipt evidence. ExOS remains authoritative for history, policy, approvals and outcomes. Disable submit retries and hedging. A transport timeout, provider restart or unproven replay-guard continuity after replacement or rollback leaves the outcome indeterminate unless attributable evidence resolves it. Observation can recover a native operation reference. The system never sends the possible mutation again. Use the recorded admission for already admitted work. A new provider generation requires a fresh binding check before admitting pending work.

### 3. Keep the gateway thin and let ExOS own the operations

```mermaid
flowchart TD
    MA["Agent"] --> MG["Macus /mcp<br/>authentication and routing"]
    MB["Baseline and owner grants"] -.-> ME["Appliance ExOS<br/>Contracts, policy, approval, receipt and audit"]
    MG -->|"Private HTTP over vsock, signed assertion"| ME
    ME -->|"exos-provider/1 over Unix socket"| MP["Guest exos-incus service<br/>Uses opsmaru_incus"]
    MP --> MI["Appliance Incus daemon"]
    MC["Incus CLI with owner certificate"] --> MN["Macus incus.macus.internal<br/>TLS and signed assertion"]
    MN -->|"exos-router, admitted and journaled"| MNG["Guest exos-incus-gateway<br/>Uses opsmaru_incus"]
    MNG --> MI

    OA["Agent"] --> OG["Opsmaru /mcp<br/>authentication, target check and routing"]
    OP["Central policy authority"] -.-> OE["Selected cloud host ExOS<br/>Contracts, policy, approval, receipt and audit"]
    OG -->|"Private execution API, signed assertion"| OE
    OE -->|"exos-provider/1 over Unix socket"| OI["Local exos-incus service<br/>Uses opsmaru_incus"]
    OI --> OIN["Host Incus daemon"]
```

| Macus entry point | Caller and route | Execution and history |
| --- | --- | --- |
| `/1.0` on macOS after stage 3 | The owner's Incus client reaches `incus.macus.internal`. Macus terminates TLS and signs an assertion carrying the client-certificate fingerprint. `exos-incus-gateway` serves the native protocol behind the router (`add-routed-workload-providers`). Macus no longer depends on `:opsmaru_incus`. | ExOS admits and journals the native request. Agent policy does not narrow it, and it creates no governed execution. |
| `/mcp` on macOS, governed Incus target | Macus authenticates the agent, searches ExOS's catalog and submits over the private API. | ExOS applies policy and approvals, records the execution in its database, and invokes the guest provider. Macus relays the result and progress. |

For a governed target, ExOS is the sole source for both discovery and execution of agent Incus reads and writes. Macus omits its direct composite and native Incus MCP executors from that target’s agent catalogue and dispatch table. A missing capability or unavailable guest yields an unavailable operation. The native mount never serves as fallback. Macus still handles outer-VM start, inspection and recovery through its own host operations. Opsmaru applies the same governed workload routing at its control-plane gateway.

In the first Macus stage, the start flag is part of one approved create. No separate command, stop or delete authority follows from it. The owner waits for recovery and a connected journal follower, then cleans up the test container through the existing native gateway port with a separate certificate. The follower records the lifecycle events under the requester Incus reports. The routed CLI read above requires stage 3.

Agents connect to their gateway rather than to each ExOS host. The gateway already owns user and agent authentication, an ExOS inside a Mac guest has no public endpoint, and a fleet agent should not hold one endpoint and credential per host.

**Forwarding contract.** Gateways forward over authenticated private transport, such as vsock for the Macus appliance. Each private request follows [`gateway-assertions`](https://github.com/upmaru/exos/blob/1d98bd03672414f60565202e32fd5b4c78c03cba/openspec/changes/define-gateway-assertions/specs/gateway-assertions/spec.md). Submissions carry the operation, selected contract version and stable dispatch ID in the verified inline body. A redelivery uses a fresh assertion for the same dispatch ID and payload. Agent-provided arguments never determine the backend address, transport or credentials.

**Trust assumptions.** A gateway that holds its signing key can assert any principal it serves. In `enrolled` mode the central authority issues policy, vouches for identity and routes calls, so compromising it grants whatever its policy allows. Host-side enforcement protects against agent misuse, policy drift between gateway and host, and substituted targets. It does not protect against a compromised central authority. Incus restricted projects and the scoped provider credential remain the backstop.

**Private listener.** In every mode ExOS accepts agent calls only from configured gateways and serves no MCP. Gateways terminate MCP themselves and translate those calls to the following private interface. It uses the Phoenix default stack: REST controllers for requests and Phoenix Channels, on the endpoint's socket, for streams. Routes and channel topics are namespaced by the context that owns them, `catalog`, `executions`, `activity` and `policy`, with no version prefix. ExOS keeps the Dex index of its activated provider cassettes, so catalog search reflects the providers and policy actually active on the host.

| Private HTTP route | Contract |
| --- | --- |
| `GET /catalog` | Return the supported API versions and the operations and contract versions visible to the verified caller on the selected host. |
| `POST /catalog/search` | Search ExOS's Dex index for the verified caller and return bounded matches with operation IDs, descriptions, usage documentation and input schemas. Gateways serve their MCP `search` from it, and Macus merges the results with its own host operations. |
| `POST /executions` | Submit an ordered `steps` list with stable step IDs. This slice accepts exactly one step. Return HTTP 202 with an `execution_id` and status location only after ExOS durably records the submission and its dispatch ID. |
| `GET /executions/{id}` | Return the authoritative execution and per-step state, including native references and governed outcomes when known. |
| `POST /executions/{id}/approvals` | Relay an authenticated person's signed decision on the waiting step. [Decision 5](#5-prepare-approve-and-submit-one-exact-plan) defines the body and the answers. |
| `GET /executions/{id}/events?after={sequence}` | Return committed events in sequence order after the exclusive cursor. The `executions:{id}` channel streams them live from a cursor. |
| `GET /executions` | Return one bounded page of a consistent snapshot of the unfinished and recent executions on the bound target that the caller may read, with the target feed sequence at which it was taken. |
| `GET /activity?after={sequence}` | Return committed events across every execution on the bound target that the caller may read, in target feed order after the exclusive cursor. The `activity:{target}` channel streams them live from a cursor. |
| `GET /policy` | Return the active policy identity, the baseline and the owner grants, as far as the caller may read them. |
| `PUT /policy/owner-grants` | In `baseline` mode, replace the owner grants with a new revision declared by a designated owner. |

Route paths carry no version prefix. The bootstrap response from `GET /catalog` advertises `execution_api_versions` for the execution, approval, status and event envelopes, separately from the per-operation contract versions. A gateway selects a common API version for subsequent private requests and binds it in the assertion. The submission body includes the selected operation version. An incompatible peer or unknown envelope version gets a protocol error before an execution is created. HTTP 202 acknowledges host receipt and says nothing about the outcome, which the stage gives. The gateway passes the stage on unchanged, as in the Dex examples below.

The host assigns one execution ID per authenticated dispatch. The durable record binds the original request digest and caller to this ID. A matching redelivery returns that execution even if its step is already complete. The step’s admission transaction still owns approval consumption and the mutation intent. Closing the HTTP connection does not cancel the execution. The first submission fixes an admission deadline. Fresh assertion expiry authenticates a redelivery but cannot extend that deadline. At the admission transaction the host checks the deadline again. If it has elapsed, an unadmitted step closes as `not_submitted`. Once admitted, work is observed or reconciled independently of that deadline.

ExOS records committed state transitions with a monotonically increasing sequence per execution. Status, event replay and live subscriptions check current access to the caller’s execution on the bound target and generation. The gateway resumes after its last processed sequence and deduplicates by execution ID and sequence. If the cursor has aged out, it reads the authoritative status and resumes from the sequence in that snapshot. Macus and Opsmaru can relay these events on an authorized Phoenix Channel for UI clients or as MCP progress notifications for an active agent request. An outbound-only host can carry the same messages over the Opsmaru connector.

A submitter reads their own governed executions with the signed scope `executions.read`, also after the policy stopped naming them (see [decision 6](#6-claim-a-durable-receipt-before-submission)). An approver whom the policy names can read the pending preview, digest and expiry for their decision. Reading other callers’ full histories requires an explicit operator grant scoped to the target. Apply the same visibility rules to catalog search, lookup, replay and live delivery. An execution ID alone grants no access.

**Target activity feed.** A UI that shows what every agent is doing on a host would otherwise have to discover execution IDs and subscribe to each one. ExOS also assigns each committed execution event a monotonically increasing sequence in a per-target feed, alongside its per-execution sequence. `GET /activity?after={sequence}` replays that feed and the `activity:{target}` channel streams it, filtered per event by the visibility rules above: an operator read grant sees every execution, a submitter sees their own, and an assigned approver sees only the approval-requested event. That event names the sequence at which the sealed preview can be read from the journal, because feed events carry no content. `GET /executions` returns a paged snapshot of all unfinished and a bounded set of recent visible executions together with the feed sequence it reflects. A gateway resumes the feed from its last processed sequence. When the cursor has aged out the host signals the gap (below), and the gateway reads all pages at one sequence before resuming from that sequence. Each continuation rechecks visibility and binds the caller, target and generation. An expired or invalidated snapshot requires a fresh first page. The journal sequence serves as both the feed and the per-execution sequence, since it increases in each. Macus relays the feed to its owner app on an authorized Phoenix Channel. The feed is a view of the execution history and adds no authority.

**Snapshot pages.** ExOS keeps no snapshot between pages. The journal only grows, so each page derives every record from its entries up to the snapshot's sequence. The continuation is encrypted under a key that lives as long as the process. It holds the sequence, the latest cut, the position, the start time and what the caller could read. A cut, a changed grant or a restart therefore invalidates it. Rejected: a stored copy per reader, which would need limits and cleanup for clients that never return.

**Feed gap.** Sequences jump whenever other entries are filtered out, so a gateway cannot infer a loss from a jump. A cursor below the latest journal cut therefore gets an explicit error, `activity_gap`, with the last removed sequence in `pruned_through`. The rule compares two numbers that do not depend on the caller. Asking whether the caller lost an event would need the removed entries, and the answer would say something about them. The signal can therefore be a false alarm, which costs one refresh.

A join with such a cursor is refused. A cut that overtakes a joined channel pushes the same error as a `gap` event and closes the channel, because the signed join binds its cursor and only a new join can start elsewhere. `GET /activity` answers it with `410`. A single execution needs no such signal: a cut removes its entries together or not at all, so `executions:{id}` replays all of them from any cursor, and a removed execution is answered as an unknown one.

**Failed reads.** A read can fail for a moment, for example while every database connection is busy. This says nothing about the caller, so the channel keeps its position and tries again. After about 5 seconds it pushes `unavailable` and closes, so that the gateway sees a reason instead of what looks like a lost grant. The cost is that a grant withdrawn during the failure is noticed only once a read succeeds or the channel closes, but nothing is delivered in that time. A policy that cannot be read is a failed read too. Treating the caller as an ordinary one instead would move an operator's position past events they never received. Rejected: closing on the first failure, because every reader would rejoin at once while the database is busy.

**Follow-on for multiple steps.** ExOS owns bounded, ordered work on one host. Validate the complete list and supported contract versions before starting. Check current policy and required approvals at each step, with a stable receipt per step. Stop on denial, failure or an indeterminate outcome. Preserve completed effects and report which later steps never started. Redelivery returns the existing execution. Qualify this in a separate change by disconnecting the gateway after the first of two creates and recovering both outcomes with exactly two native submissions. Cross-host placement, migration and failover stay with the central authority.

### 4. Select the target with an input field

The Dex `execute` tool accepts only `cassette`, `operation_id` and `input`, and rejects extra properties. The agent therefore names the target inside `input`. Following Opsmaru's compute proposal, the shared schema gains an optional `target_id`. A central gateway requires it for writes. A gateway with one local target accepts an omitted or matching value and refuses a different one. The gateway takes `target_id` out of the input before signing and names the target in the forwarding assertion. ExOS resolves the trusted provider binding from the assertion and refuses an input that still has the selector. The `support-macos-and-linux-environments` change selects targets with an `environment` argument. At this gateway boundary the public selector is `target_id`. Any adapter for the environment contract maps its selected environment to the same trusted dispatcher target and rejects conflicting selectors.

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
  "dispatch_id": "dispatch_build_42",
  "nonce": "3q2-7wAAECAwQFBgcICQoL",
  "steps": [{
    "step_id": "create",
    "contract_version": "1",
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

ExOS checks the inline body against `gateway-assertions` before creating an execution. After recording the request, ExOS returns HTTP 202 with `Location: /executions/ex_42` and `{"execution_id":"ex_42"}`. The gateway uses that resource to recover the execution and render the following MCP outcomes.

A create that waits for its approval, or whose bounded MCP wait ends earlier, still identifies the recorded execution:

```json
{
  "cassette": "opsmaru_incus",
  "operation_id": "incus_instance_create",
  "source": "opsmaru_incus",
  "result": { "governance": { "execution_id": "ex_42", "stage": "awaiting_approval", "target_id": "tgt_7c1f9e", "enrollment_generation": 3, "dispatch_id": "dsp_51a0…", "correlation_id": "cor_93d2…" } }
}
```

A create that worked:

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
      "stage": "succeeded",
      "target_id": "tgt_7c1f9e",
      "enrollment_generation": 3,
      "policy": { "issuer": "opsmaru", "revision": 18, "digest": "sha256:…" },
      "plan_sha256": "9c1f…",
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
      "kind": "not_submitted",
      "message": "the deployment policy does not allow this plan",
      "governance": { "execution_id": "ex_42", "stage": "not_submitted", "reason": "not_permitted", "enrollment_generation": 3, "target_id": "tgt_7c1f9e", "policy": { "…": "…" }, "dispatch_id": "dsp_51a0…", "correlation_id": "cor_93d2…" }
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
    "governance": { "execution_id": "ex_42", "stage": "indeterminate", "enrollment_generation": 3, "policy": { "issuer": "opsmaru", "revision": 18, "digest": "sha256:…" }, "target_id": "tgt_7c1f9e", "plan_sha256": "9c1f…", "dispatch_id": "dsp_51a0…", "correlation_id": "cor_93d2…" }
  }
}
```

Dex sets `dispatched: true` on every executor error, because it only knows that the gateway executor ran. `governance.stage` is the authoritative outcome for governed calls. Operation documentation tells agents to read the stage. The governed stage works with the existing Dex error contract.

**One list of stages.** The intake and this change used to have a list each. There is now one, for reads, governed writes and operations of ExOS core. It is the same in the database, on every route, in the feed and in `governance.stage`.

| Stage | Meaning | Final |
| --- | --- | --- |
| `recorded` | ExOS has the request. For a governed write, the provider is preparing the plan | No |
| `awaiting_approval` | Somebody has been asked to approve the plan. Nothing has been sent | No |
| `running` | ExOS admitted the step and may have sent it. The native operation ID is shown once it is known | No |
| `succeeded` | The work ended and did what was asked | Yes |
| `failed` | The work ended and did not | Yes |
| `not_submitted` | A step that never started and never will, with a `reason` | Yes |
| `denied` | A read or an operation of ExOS core was refused. A governed write never has this stage | Yes |
| `indeterminate` | The work may have taken effect. ExOS never repeats it | Until it is reconciled |

`pending`, `accepted` and `completed` are gone as stages. `pending` was `recorded`. `accepted` is `running` with a native operation ID. `completed` did not say whether the create had worked, so a caller had to look inside the result. A provider's own receipt keeps its stages (`claimed`, `accepted`, `completed`), which no gateway sees. In [batches](../add-batch-execution/design.md), `pending` is the name of an MCP answer and not a stage.

A governed write that was not sent always ends as `not_submitted`, whoever or whatever stopped it, because the caller has to know one thing: nothing was created. The `reason` tells the cases apart.

| `reason` | Cause |
| --- | --- |
| `approval_denied` | The approver said no |
| `expired` | It had not started by the expiry |
| `not_permitted` | The policy does not allow the plan or names nobody who could approve it, or a scope, the host entry, the grant or the approver's right was withdrawn |
| `plan_refused` | The provider cannot plan it, for example because the image is unknown |
| `provider_refused` | The provider or Incus certainly refused it before it had any effect |
| `provider_unavailable` | The provider could not be asked |
| `limit_exceeded`, `refusal_limit` | Too many writes of this caller wait, or it left too much [content of refused requests](../add-execution-journal/design.md#2-journal-every-action-and-response) |
| `restarted` | ExOS restarted while it waited |

`not_permitted` does not say what was missing. The journal has the rule and the document for the owner.

**Where the reason is.** `reason` stands beside `stage` wherever the stage is `not_submitted`, and nowhere else: in the answers of `POST /executions` and `GET /executions/{id}`, in the snapshot, in the `execution` event, in each of their `steps` and in `governance`. For example:

```json
{
  "execution_id": "ex_42", "stage": "not_submitted", "reason": "approval_denied",
  "deadline": 1798335374543, "journal_sequence": 57,
  "steps": [{ "step_id": "create", "stage": "not_submitted", "reason": "approval_denied" }]
}
```

It has only the values above. A cause such as `no_approver` is in the journal alone.

**The HTTP status of a governed write.** `POST /executions` answers `202` as soon as the write waits for its approval or has ended, and does not wait for the decision. It is `202` for every stage, also `not_submitted` and also when the submission is repeated, because the status says only that ExOS has recorded the request. `GET /executions/{id}` answers `200`. Reads and operations of ExOS core keep the statuses that they have.

**State changes.** `awaiting_approval` is a new state of an execution in [the Eventful graph](../adopt-eventful-state-machines/design.md). No table is added.

| Event | From | To | Journal entry |
| --- | --- | --- | --- |
| `await` | `recorded` | `awaiting_approval` | `approval_requested`, which then names the execution. The same write creates the approval |
| `dispatch` | also `awaiting_approval` | `running` | `capability_intent`, which also consumes the approval |
| `expire` | also `awaiting_approval` | `not_submitted` | `execution_not_submitted`, without a `reason`. It means `expired` |
| `withhold` | `recorded`, `awaiting_approval` | `not_submitted` | `execution_not_submitted` with a `reason` |
| `void` | `running` | `not_submitted` | `capability_outcome` with `"submitted": false` and a `reason` |
| `accept` | `running` | `running` | `capability_accepted` with the native operation ID |
| `succeed`, `fail`, `void` | also `indeterminate` | `succeeded`, `failed`, `not_submitted` | `capability_reconciled`, which names the outcome that it corrects |

An approval that is still pending when its write ends is closed in the same transaction, and a denial ends the write in the transaction that records it. An execution keeps at most six entries, which is what the projection accepts: receipt, approval request, intent, native acceptance, outcome and the correction of an `indeterminate` outcome. The sweep of overdue receipts and the snapshot's unfinished executions include `awaiting_approval`.

`approval_requested` now concerns two readers. The submitter gets an `execution` event with the stage and nothing about the approval. An approver gets the `approval` event. An operator gets only the `approval` event, which also has the execution ID and the stage. Each reader therefore gets one event for each sequence on the target's feed, and a reconnect after that sequence loses none.

### 5. Prepare, approve and submit one exact plan

Execution has three steps.

1. **Prepare.** A read-only adapter step resolves every policy-relevant value: project, instance name, type, full image fingerprint and remote, the ordered profiles and the config and devices they expand to, explicit config and devices, and the start flag. An ambiguous fingerprint prefix or an unresolvable alias is refused. The result is a canonical plan and its digest.
2. **Decide.** ExOS evaluates the plan, including expanded profile contents, against the allowlist and checks any approval bound to the plan digest.
3. **Submit.** For governed create the adapter materializes approved profile config and devices in the native body with an explicitly empty profile list, or refuses plans it cannot represent faithfully. This prevents mutable profile names or implicit defaults from changing the admitted effect. The adapter sends exactly the planned body. It sends the full fingerprint, never the alias. Submission refuses to run if the plan digest does not match the admitted one.

Moving an alias after approval therefore cannot change what reaches Incus. If the approved fingerprint is no longer available, the submission fails without falling back to the alias.

**Approvals.** An approval binds the approver, principal, target, enrollment generation, operation, plan digest and expiry, and is single-use. The active policy must name the approver. A requester cannot approve their own request. When a step needs approval, ExOS records the request with its sealed preview, digest and expiry, then emits an event. Macus or Opsmaru shows the preview to an authenticated person and relays the signed decision. ExOS verifies the approver and the plan, records the decision, and rechecks current authority and expiry before it admits the step. An approved step starts at once, without another call from the agent.

The request expires after five minutes or at the submission's signed deadline, whichever is earlier. The create must have started by then. Nothing extends it.

#### What the owner decides on

An approver finds a waiting request in the feed or in the `GET /executions` snapshot. The item has `sequence`, `execution_id`, `step_id`, `operation_id`, `contract_version`, `plan_sha256` and `expires_at`. The preview is sealed content at `GET /journal/{sequence}/content`, which the gateway opens with its reader key. For a create it holds:

```json
{
  "gateway": "macus", "principal": "agent:build", "target": "tgt_7c1f9e",
  "operation_id": "incus_instance_create", "contract_version": "1", "effects": "destructive",
  "approval_id": "ex_42", "expires_at": 1798335374543,
  "preview": {
    "project": "agents", "name": "build-42", "description": "Nightly build",
    "type": "container", "start": true, "ephemeral": false,
    "image": { "remote": "images", "fingerprint": "…" },
    "profiles": ["default"], "networks": ["agents0"],
    "config": { "limits.cpu": "2", "limits.memory": "1GiB" },
    "devices": { "root": { "type": "disk", "path": "/", "pool": "default" } },
    "restricted": { "config": [], "devices": [] },
    "omitted": { "config": ["cloud-init.user-data", "environment.DB_PASSWORD"], "devices": {} }
  }
}
```

- **Values that may be passwords are named, not shown.** `config` and `devices` are the expanded ones, and follow the rule for [reads](#9-read-instances-without-a-plan-or-receipt): known harmless keys have their value, and `omitted` names all others. The path of a host directory or device is shown as well, because the policy judges it.
- **The description is shown as the agent wrote it**, as in a read. `ephemeral` says that Incus deletes the instance when it stops.
- **The agent's input is not in the preview.** Today's preview of a governed write has the complete input, and with it every password that the agent sent. It also has the provider's digest of the plan. That is a plain SHA-256, so a reader could test a guess at a password with it. Both go.
- **`plan_sha256` still covers everything**: the complete input and plan with the hidden values, the preview, the requester, the execution and the expiry. What starts is what was approved, also where the approver saw only a name. It is keyed, so it confirms no guess. It is the only plan digest that a gateway, the feed or the journal gets.
- **The provider makes the preview.** `POST /provider/plans` returns it beside `plan`, `digest`, `effects` and `guard`, so ExOS core needs no list of Incus keys. A provider that returns none gets no approval request.

#### The decision

`POST /executions/{id}/approvals` has exactly these three fields. `decision` is `approve` or `deny`. [`add-approved-normals`](../add-approved-normals/design.md#6-the-decision) adds one optional field, with which the owner makes this the new normal.

```json
{ "step_id": "create", "plan_sha256": "9c1f…", "decision": "approve" }
```

The gateway signs it with the scope `approvals.decide` as the person who decided. It signs that scope only for a person whom it authenticated for this decision, never for an agent, an MCP call or a schedule. ExOS cannot check that a person was there, which belongs to the trust assumptions of [decision 3](#3-keep-the-gateway-thin-and-let-exos-own-the-operations). On Macus the person is the owner.

ExOS checks in this order, inside one journal transaction:

| Case | Answer |
| --- | --- |
| The body is not exactly these fields and values | `400 invalid_decision` |
| The scope is there, and this approver already made this decision on this plan | `200`, the same as the first time. Nothing new is decided |
| The scope is missing, the execution is unknown, on another target or from another gateway, it is not a governed write or was never up for approval, the policy does not name the caller, or the caller is the requester | `403 approval_refused` |
| Another step or `plan_sha256` | `409 plan_mismatch`. The request keeps waiting |
| Somebody decided already, differently or as another approver | `409 already_decided`, with the recorded decision in `error.decision` |
| The request expired, or the write ended or can no longer run | `409 approval_closed` |
| `approve`, but the policy no longer allows this plan | `409 plan_not_allowed`. The write ends as `not_submitted` |
| Otherwise | `200` with `{"execution_id": "…", "step_id": "create", "decision": "approve"}` |
| The journal cannot be read or written | `503`, retryable, as on every route |

- **One answer for everybody who may not decide.** `403 approval_refused` is always the same body and does not say which case it was, so nobody can find out which executions exist. The journal records the case.
- **The first decision is final.** An approval starts the create, so there is nothing to take back, and a denial has ended it. A new request needs a new submission.
- **After a lost answer the gateway sends the same decision again**, with a fresh assertion. It gets `200` if the first one was recorded, also after the expiry or a restart. ExOS compares the stored digest for that and needs no key. `200` says that the decision is recorded, not that the create worked. That is in the feed and the status.
- **Two approvers at once** are taken one after the other. The second gets `409 already_decided`, also if both agree.

#### Who may approve

Today the host configuration must name an approver as well as the policy, and an approver whom only the policy names sees no request. The metadata of `approval_requested` holds only a keyed digest of the project, not its name. For governed writes this changes:

- The policy alone names approvers. Every active document must name them for the target, operation and project, as today.
- To find out whether an approver may see a request, ExOS computes the digest for each project that the policy gives this approver, and compares. *Replaced by [`record-journal-namespaces`](../record-journal-namespaces/design.md#5-approvers-of-a-waiting-request): an entry has the project as its `namespace`, in a field of its own, and ExOS compares that.*
- The approver sees the request in the feed and the snapshot, and can open this one preview, with the scope `approvals.decide` alone. This lasts while they can decide it. `journal.content.read` stays necessary for all other content.
- Visibility is checked at each delivery, and a policy change counts as a change of read grants.
- If the policy names nobody but the requester for this target, operation and project, nobody is asked. The write ends at once as `not_submitted` with the reason `not_permitted`, instead of waiting five minutes for nobody. ExOS checks this in the transaction that would record the request. The agent does not learn the cause. The journal has it for the owner, as `no_approver` in a `capability_denied` entry. That entry has the correlation ID and not the execution ID, so the submitter cannot read it. If the last approver is withdrawn while a request waits, the request expires as usual, because the owner can name another in that time.
- Operations of ExOS core keep the approval entry in the host configuration.

#### Restarts

| What restarts | What happens |
| --- | --- |
| **The gateway** | Nothing is lost. The request waits in ExOS. The gateway reads the snapshot, opens the preview at its sequence and relays the decision for the same execution. It has to store nothing about it. The five minutes go on |
| **ExOS** | Every write that waits ends. At start, before it serves a request, ExOS ends each one as `not_submitted` with the reason `restarted`, also one that was approved and had not started. Nothing was sent to Incus. The agent learns it from the status and asks again with a new idempotency key, and the owner approves again. A first decision that arrives after the restart gets `403 approval_refused`, because ExOS can no longer match the request to its approvers. With `record-journal-namespaces` it can, and a named approver gets `409 approval_closed`. The feed shows an operator that the request has ended |
| **The provider** | A plan is valid only until the provider restarts. The provider refuses an older one, so the write ends as `not_submitted` with the reason `provider_refused` when it is approved. ExOS does not ask again by itself |

ExOS cannot continue a waiting write, because it has the input and the plan only in memory. It stores both sealed to the gateway's key and cannot open them. The key of `plan_sha256` is also only in memory. The [journal's design](../add-execution-journal/design.md) expected provider plans to survive a restart with a random value of their own. This replaces that, and 2.16 corrects the sentence there.

**Choices for the owner.** Merging this plan accepts them.

- *A restart of ExOS ends the waiting requests.* The cost: the agent has to ask again, and the owner to approve again, for at most five minutes of waiting. Rejected: storing the input and the plan so that ExOS can read them. Passwords would then lie in its database next to the key that opens them, to save a repeat that is rare. The provider's plan would often be void as well, because the whole appliance restarts together.
- *For governed writes the policy alone says who may approve.* The host's list would have to name the same person again and needs a new host generation for each change. The provisioner's baseline still limits who can be named, and the gateway signs `approvals.decide` only for a person. The cost: on a host with one policy document (`standalone`), a mistake in it is enough to name a wrong approver. Rejected: naming approvers in both places. Copying the project's name into the journal was rejected here too. The owner later decided for it, as a `namespace`, see [`record-journal-namespaces`](../record-journal-namespaces/design.md).
- *Nobody is asked to approve a restricted setting that they cannot see.* Most hidden values, such as `environment.*` and `cloud-init.*`, act inside the instance, so the name is enough. `raw.*`, `volatile.*` and `linux.kernel_modules` can affect the host. A plan in which such a value, or an option of a restricted device, would be hidden ends as `not_submitted`, even if the policy lists the key. The cost: such an instance can be created only by the owner with the native client. Rejected: showing these values, because `raw.*` can also hold a password, and asking with the name alone, because the approver would sign what they do not know.

The execution host’s database is authoritative for governed requests and requester identities, prepared plans, approval requests and decisions, step transitions, progress events, provider receipts and results (including indeterminate outcomes). Gateway routing records and UI caches can reference the execution ID. The native operator route and host-owned VM operations have their own audit sources.

### 6. Claim a durable receipt before submission

The host makes two durable commits:

1. **Execution record, before HTTP 202.** Uniquely claim (gateway, target generation, dispatch ID) for the request digest and authenticated principal. Return the same execution ID on an authorized repeat. Reject a different digest before preparing a plan. A new execution starts as `recorded`.
2. **Step receipt, at admission.** Uniquely claim (execution ID, step ID), bind the canonical plan digest and active policy identity, consume the verified approval when required, and record mutation intent in one transaction. Only the winner submits. Duplicate deliveries or workers observe the recorded state. A crash after this commit may leave the native outcome indeterminate.

Persist the native operation ID as soon as available. Reconcile with that ID or other evidence tying the observed effect to this specific dispatch. A matching project and instance name alone cannot establish who created it. Without attributable evidence keep the outcome indeterminate and never resubmit automatically.

**Following a submission.** Core sends the plan once and gives the provider 60 seconds to start the work. After that it only reads the provider's receipt. If there is none after the 60 seconds, the outcome is `indeterminate`, because a provider that lost its records looks the same as one that never got the plan. Before that, a missing receipt says nothing. A write whose end is still unknown after 24 hours also becomes `indeterminate`, so that a caller gets an answer and the sealed request can go by age, even if the provider never comes back. The intent names the provider, its generation and the end of the 60 seconds, so a restarted core needs nothing else to go on.

**A late receipt.** `indeterminate` is not final. Core keeps asking the provider for the receipt, a few of these writes every minute and without an end. A receipt of this step that says how it ended corrects the outcome once, whenever it comes. It has to match the execution, step, operation, contract version, target and generation, and the native operation ID if one is known. A missing receipt, or a provider whose state was rolled back, changes nothing. No correction can lead to a submission. Retention never removes an `indeterminate` execution or any newer entry, so a write that is never resolved keeps that part of the journal. After the correction the whole window starts again, because the correction is then its last entry.

**What counts as not sent.** Core records the intent before it contacts the provider. The write ends as `not_submitted` only if core could not connect, or the provider answered with an error of the protocol that says nothing was submitted. Every other failure leaves the write `running` until the receipt says more. Work that has a native operation ID was submitted, so the journal accepts no entry that calls it `not_submitted`.

Publish a reconciliation window. Retain unfinished and indeterminate executions, step receipts, approval history and reconciliation evidence until resolved, then for at least the full window after resolution. Replay cursors may expire earlier when the snapshot and durable history can recover state. After detailed terminal records expire, retain a compact used-key/dispatch marker that rejects stale repeats without creating work. Apply compatible retention to the gateway key mapping so cleanup cannot turn a repeat into a new dispatch.

**Intake of governed writes.** Today the host configuration must list the exact input of every submission, and each approval by dispatch ID. An agent chooses the name of a new instance and the gateway chooses the dispatch ID, so neither can be listed in advance. For governed writes these two entries go away. What stops a call, in this order:

| Check | Set by | When |
| --- | --- | --- |
| Signed scopes: `executions.submit`, `executions.read`, `executions.mutate` and `incus.write` | Gateway | Before anything is recorded, and at admission |
| An entry for the gateway, target, operation, contract version and project. It names no caller. In `baseline` mode [the baseline takes its place](../deliver-deployment-policy/design.md#5-one-list-of-projects-for-creates) | Host configuration | The same |
| The operation is listed for this caller | Policy | The same |
| Contract's schema and the size limit of 64 KiB, with the project always named | Provider's contract | Before anything is recorded |
| The whole plan: image, profiles, network, config, devices and limits | Policy | Before the approval request, at the decision and at admission |
| Approval of exactly this plan, by another principal whom the policy names, or later by [a normal that the owner approved](../add-approved-normals/design.md) | Approver | At admission |
| Restricted certificate and project | Incus | Before the plan and before the submission |

**A repeated submission is looked up first.** ExOS looks for the dispatch ID before it checks the scopes, the host entry, the policy, the project or the contract. This holds for every submission, not only for writes.

| The dispatch ID | Answer |
| --- | --- |
| Recorded for this caller, target and content, and the caller may read it | The execution. This needs no permission to submit, so it also works after the grant was withdrawn or the operation went away |
| The same, but the caller may no longer read it | `403 execution_not_readable`, without the execution's ID or stage |
| Used for another caller, target or content, or its history was removed | `409 dispatch_conflict`, as today. It says that the ID was used, and not by whom. The gateway chooses random IDs, so an agent cannot search for them |
| Not used | The checks above |

Only the original caller with the original bytes can get `execution_not_readable`. The body has a nonce that nobody else knows.

`403 execution_forbidden` on `POST /executions` therefore means that ExOS has recorded nothing under this dispatch ID. A gateway may tell the agent so, with one limit: an earlier delivery that is still on its way can be recorded until its own signed deadline. After that deadline the answer is final. Other refusals say nothing about earlier deliveries.

Today the check of the read right comes first and gives `execution_forbidden`, and so does a result that is withheld after a read has run. Both change to `execution_not_readable`.

If one of the first three checks fails before anything is recorded, the answer is always the same, and there is no execution:

```json
{ "error": { "code": "execution_forbidden", "retryable": false } }
```

The status is `403`. This covers a missing scope, a project that the policy or the host does not allow, and an operation that is not listed for the caller, does not exist or has another contract version. The gateway can therefore say only that ExOS does not allow this. The journal has the refused request for the owner. A caller who may create in at least one project can also get `400 project_required`, which names those projects, and `400 invalid_input`.

**Choices for the owner.** Merging this plan accepts them, the one on [agents connected later](#1-select-one-generic-policy-mode-per-deployment) and the one on [refused requests](../add-execution-journal/design.md#2-journal-every-action-and-response).

- *An agent may choose the input of a create, within the contract and the policy.* The cost: no host entry limits the name or any other value except the project.
- *A write keeps a second check in the host configuration, which does not name the agent.* It is set once, when the provider is enabled. A mistake in the policy alone therefore opens no other operation or project. The cost: it does not catch a policy that names the wrong agent. The approval of each create does. Rejected: an entry for each caller, because the host would have to change whenever the owner connects an agent, and the policy alone, because a write needs the stricter rule.
- *A caller can always read its own governed executions while the gateway signs for it.* This replaces `read_own` for governed reads and writes. After its grant is withdrawn, an agent can still learn how its last create ended, but it finds and starts nothing. The cost: withdrawing the grant does not hide past results, and an agent connected again under an old name sees that name's executions. To end this, the owner removes the agent at the gateway. Rejected: losing access together with the grant, because a create that was already admitted would finish without its caller learning the outcome.
- *Every governed create needs a recorded approval.* A person gives it, also where a policy has `approval: "restricted"`. The first version stays like this. [`add-approved-normals`](../add-approved-normals/design.md) adds the one exception: limits that the owner approved before can give the approval. It stays off until the first slice has run with a real agent.

### 7. Close alternative write paths in governed mode

Governing only `create` would be undone by an ungoverned update or exec. While governed mode is active for a target, gateway credentials issued to agents reach no mutating Incus operation for that target except through ExOS admission. This covers composite and native MCP operations, the native Incus API and Docker. Write operations without a governed provider are unavailable to those credentials. Agent reads require an explicitly registered operation and a policy grant. Owners retain their own native client access during migration. From stage 3 it always goes through router admission. Appliance recovery uses the host runtime throughout.

### 8. Follow-on for governed Caddy previews

Reuse the optional stock Caddy NixOS service in ExOS and the existing Macus HTTPS loopback relay. A later Caddy provider module pairs that service with an ExOS adapter, a pinned `caddy` preview cassette and the same installation manifest.

**The provider wraps the ingress module.** `services.exos.ingress` stays the module that configures the stock Caddy listener: its store-built startup config, which opens only the admin socket with `persist = false`, its on-demand start and its state directory. `services.exos.providers.exos-caddy.enable` turns on `services.exos.ingress`, adds the adapter unit and the bundle's `providers.d` entry, and gives the adapter access to the admin socket. Operators who want ingress without governance keep using `services.exos.ingress` alone, with no adapter and no `exos-caddy` operations.

**Routes are restored from ExOS.** Caddy holds routes only in memory, so a Caddy restart or an on-demand start begins empty. The adapter is the guest reconciler and the single writer to the admin socket. When Caddy starts, it rebuilds the whole route set from ExOS's active preview leases and the owner's routes it manages, then applies it as one config. Expired leases are not restored. Until that reconcile completes, the adapter reports Caddy as unavailable and returns no preview URLs. The adapter can reuse the guest route controller to enforce the typed boundary. Installation makes the contract available for verified registration. Discovery itself opens no listener and starts no preview. The Incus slice in this change qualifies the common installation and execution model first. [ExOS Caddy module](https://github.com/upmaru/exos/pull/6) · [Macus ingress design](https://github.com/upmaru/macus/tree/feature/local-https-ingress/openspec/changes/add-local-ingress)

Start with typed operations to publish, inspect and withdraw a Mac-local preview. A publish plan resolves an exact hostname in the delegated suffix, a verified HTTP workload publication on the selected appliance, and an expiring lease. ExOS checks the caller's scope and approval policy against that exact plan, records its decision and dispatch receipt, and only then asks the controller to apply it. The schema supplies workload identity and a published port. The controller resolves the verified upstream and generates the Caddy configuration. Agent inputs cannot supply raw config, admin paths, arbitrary upstream URLs, certificates, listener addresses or trust settings.

The existing Macus ingress controller applies a whole config, so the governed slice needs one writer to Caddy's private admin socket. Use one guest reconciler to own merged owner routes and governed leases, or qualify a mutually exclusive handover of that route surface. Preserve operator ownership and recovery through the same controller or an explicit handover. Serialize changes against the expected config generation and handle name collisions without replacing an existing route. On a lost reply, read back the observed route generation and reconcile it with the admitted intent. Return a usable preview URL only after the controller verifies the intended route and host access. Withdraw a preview when its verified publication disappears, its grant is revoked, or its lease expires. Bound the lease by the active authority window and enforce expiry while ExOS is unavailable. Withdraw governed routes or their dedicated listener when the controller cannot enforce leases or prove their continuity after restart or rollback. The controller records withdrawals and ExOS recovers their history from attributable evidence. [Caddy admin API](https://caddyserver.com/docs/api)

Browser TLS still travels through the Macus loopback relay to Caddy in the appliance. Caddy proxies the HTTP workload over the verified guest-local publication. Raw ports remain on Incus proxy devices. The current Caddy candidate used `127.0.0.1:8444`, an explicit hostname override and a temporary public CA file. Automatic macOS DNS and owner trust, agent-governed registration, leases, and the final published appliance and package pins remain qualification gates for the preview change. Public exposure and root trust installation are separate decisions.

### 9. Read instances without a plan or receipt

For a governed target ExOS is the only source of agent reads (decision 3). With create alone an agent would see no instance, so Macus switches only once `incus_instance_list`, `incus_instance_get` and `incus_instance_state_get` exist.

A read goes through the same intake, policy and journal as any other step. Core sends it to the provider on [`POST /provider/reads`](../add-routed-workload-providers/design.md). Core builds the policy request itself from the operation and the namespace, with everything else empty. A grant with limits never covers a read, so reads need a grant of their own, as [deployment policy](../../../docs/deployment-policy.md) already says. Each contract [declares which field of its input is the namespace](../record-journal-namespaces/design.md#2-who-says-which-field-it-is), which keeps core free of Incus knowledge. For Incus it is `project`.

The contracts are those of `:opsmaru_incus`, except that `incus_instance_get` has no `etag` and instances have `omitted`. A list keeps the library's `limit`, native total and `truncated`.

**Choices for the owner.** Merging this plan accepts them.

- *A list without a project uses the one project that the caller may read.* Incus would use `default`, which agents on Macus will not have, so their first request would fail. If there are several, the refusal `project_required` names up to 32 of them in `error.projects`, and `error.more` says whether there are others. They are only projects that the caller may use for this operation. A create without a project gets the same answer, but ExOS never fills in its project, because a write should say where it acts. Rejected: merging the lists of all allowed projects, because one read would then need several decisions and could succeed in part.
- *Values of configuration are left out unless their key is known to be harmless.* An agent passes what it reads to its model, and passwords in `environment.*` are common. Names stay visible, so an agent can tell that a setting exists. Rejected: returning everything, as Macus does today, and hiding a list of known secret keys, because a new key would then be shown. The cost is that an agent cannot check a value such as a disk's `source`. The owner still sees everything with the native client.

- *For these three reads the policy alone decides.* Today two things must both allow a call: an entry in the host's own configuration, and the policy. That entry lists the exact input, so it cannot hold the names of instances that do not exist yet. What still limits a caller: the signed scope `incus.read`, the intake's scopes `executions.submit` and `executions.read`, and a policy that allows nothing it does not list. Behind that stands the restricted Incus certificate. No host entry names the caller, also not for [reading its own executions](#6-claim-a-durable-receipt-before-submission). Governed writes keep an entry without a caller, and core operations keep both checks as they are.
- *The journal does not keep what a read returned.* It keeps who read, when, the sealed input, and the size and digest of the result. The owner can therefore see that an agent read an instance, but not what the answer was. Kept results would push out the evidence of writes: the oldest content is removed at 1 GiB, or 256 MiB on a Raspberry Pi, and about 4,000 results of 256 KiB fill 1 GiB. They would also keep a second copy of what an instance holds. Rejected: a budget of their own for results. Content is removed only as one unbroken run from the oldest entry, and a second budget would need another kind of removal and proof. The intake does not need the stored result, because it answers from memory.

An instance's name, description, addresses and image properties are returned. Do not put secrets there.

A read's sealed input still counts towards the content budget, at about 2 KB. Today the exact-input list keeps other inputs out before anything is stored. Without it, the intake has to check the input against the contract first, or an agent could store 4 MiB with one invalid read. It takes more than 100,000 reads to fill the smallest budget. The digest is SHA-256 over a domain, the submission's nonce and the result. The nonce is only in the sealed request, so a reader who may open that can check a copy of the result, and nobody else can test a guess.

## Risks / Trade-offs

- **A direct route could bypass ExOS.** Decision 7 closes the gateway paths, and the restricted Incus credential limits what a leaked ExOS credential can do.
- **Target or policy state can change after discovery.** Execution binds the enrolled identity and the target generation, and the final check uses the active policy.
- **Policy can drift from Incus configuration.** The plan is checked against the allowlist, and Incus restricted projects enforce hard limits on their own.
- **A compromised gateway or central authority.** This is the stated trust assumption in Decision 3. The scoped credential and restricted projects bound the damage.
- **Additive changes to a shared schema.** Adding `target_id` and `governance` needs compatible operation versions across the gateway, provider and ExOS. A host with an incompatible version withdraws the affected operation.
- **Mixed provider versions.** A verified Nix closure pins artifacts together. Unsupported protocol revisions or lost receipt continuity require withdrawal and reconciliation before new mutations resume.

## Migration Plan

1. Keep the MVP and existing operator paths independently usable. Enable governed mode, install the independently pinned provider closure and activate its verified cassette and deployment policy through trusted provisioning.
2. Enable governed create on an isolated Macus appliance and an isolated Opsmaru-managed ExOS cloud host. Close the alternative write paths for governed credentials on those targets at the same time. Qualify supported workload images.
3. On rollback, withdraw governed discovery and reject new governed writes. Keep workload state, receipts and audit data until uncertain work is reconciled. Recovery of a broken ExOS uses appliance operations, never a path around ExOS.

## First-slice defaults

Use the existing Dex error wrapper and report the authoritative outcome in `governance.stage`. Publish `target_id` in the governed operation contract. Provision explicit allowlists for the qualified workload, with unlisted config, devices and restricted settings denied by default.
