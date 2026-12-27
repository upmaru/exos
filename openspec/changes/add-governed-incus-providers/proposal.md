# Proposal

## Why

After the ExOS MVP ships, Macus and Opsmaru need a common way to govern agent-driven Incus operations while retaining their own authentication and deployment models. ExOS can apply policy where an operation runs, including on hosts whose workloads use another operating system image.

## What Changes

- Add a declarative allowlist policy to ExOS with three generic modes. In `baseline` mode a provisioning authority supplies a baseline and the local owner grants within it. In `enrolled` mode a central authority issues versioned, target-bound policy. In `standalone` mode a local operator supplies policy and a locally configured gateway forwards agent calls. Macus uses `baseline` and Opsmaru uses `enrolled`.
- Give each policy revision one meaning, record the effective policy identity with each decision, and bound disconnected use with an expiry and a clock high-water mark.
- Keep provider source in `upmaru/exos` under `providers/exos-incus/` and `providers/exos-caddy/`. Each provider build generates its Tama Dex cassette from its own operation contracts and ships it with the provider and manifest in one pinned Nix bundle. Deploy the bundle independently of the ExOS core release. ExOS verifies the installation, supported operation contracts and trusted target binding before registering the operations.
- Run `exos-incus` as a separate local service over a private Unix socket using the HTTP and JSON provider protocol (`exos-provider/1`) defined in `add-routed-workload-providers`. The service uses `:opsmaru_incus` with a restricted credential limited to governed Incus projects. The ExOS core Mix release builds and runs without either Incus package.
- Gateways such as Macus and Opsmaru serve agent MCP and call the selected host’s private API: REST routes for requests and Phoenix Channels for streams, namespaced by context with no version prefix, on the Phoenix default stack. ExOS serves no MCP in any mode. Gateways forward MCP `search` to `POST /catalog/search`, discover operation contract versions from `GET /catalog`, submit signed requests, and recover status and progress by execution ID.
- In `baseline` mode, let a designated owner replace the owner grants through the gateway with `PUT /policy/owner-grants`. ExOS refuses grants outside the baseline and reports the active policy at `GET /policy`. Owner grants can name approvers and operator readers.
- Serve a target-wide activity feed, `GET /activity` and its `activity` channel with a `GET /executions` snapshot, so a gateway UI can follow every visible execution on a host without polling each one.
- Let a person whom the policy names decide on each create through `POST /executions/{id}/approvals`, from a preview that names hidden settings without their values. Define its answers, one list of stages, and what a restart does to a create that waits.
- At HTTP 202, claim a durable execution by dispatch ID and request digest. At admission, commit the step receipt, plan digest, intent and single-use approval together. Expose the execution ID and stage to the agent. Recover a lost MCP reply with the same caller key and query status through the gateway cassette. A governed write needs no exact input in the host configuration, but keeps a host entry for the gateway, operation and project. An agent that the owner connects later needs no change to the host: the baseline says which new principals the owner may name.
- Qualify `incus_instance_create` first, selected by an optional `target_id` input field. While governed mode is active for a target, close every other mutating Incus path to governed credentials. The approved plan can start the container during create. Agent exec belongs to governed instance access. Agent stop and delete require separate governed contracts.
- Offer three governed reads through the same provider: list instances, get one, and get its state. Each acts in one project and leaves out configuration values that can hold secrets.

## Capabilities

### New Capabilities

- `deployment-policy` covers policy modes, allowlist content, owner grants through the gateway, revision semantics, effective policy identity, activation, expiry and missing policy.
- `governed-provider-execution` covers provider installation and registration, local Incus provider transport, scoped backend authority, the private gateway API, catalog search, resumable progress, the target activity feed, target selection, exact plans, approvals, receipts, outcome stages and closed alternative write paths.

### Modified Capabilities

## Impact

- ExOS extends the post-MVP registry, dispatcher, policy and audit interfaces. The proposal depends on MVP authentication, approvals and audit being qualified, and on the [operation history and recovery requirements](design.md#operation-history-and-recovery) owned by gateway assertions, the MVP and the execution journal.
- `opsmaru-incus` needs a read-only preparation step for instance create, submission of a prepared plan, and a negotiated governed schema for routing metadata, caller idempotency keys and asynchronous outcomes. The native Incus body receives only workload arguments.
- Tama Dex reports every executor error as dispatched. Governed calls report their real stage in `governance.stage` through the existing Dex wrapper.
- Macus provisions the guest release and baseline, authenticates callers and presents approval prompts. Native Incus `/1.0` for the owner's CLI moves into ExOS as the `exos-incus-gateway` provider (`add-routed-workload-providers`), and the Macus gateway drops `:opsmaru_incus`. For a governed target, its `/mcp` gets all Incus descriptors and execution from ExOS, including reads. ExOS owns the database record of each governed request, approval, step, receipt and outcome. No path reaches Incus around ExOS. When ExOS is down, management is down and workloads keep running. Recovery is an appliance operation through the host runtime: restart, root upgrade, rollback, backups and NixOS generation rollback.
- Opsmaru owns the enrolled-host registry, policy distribution, dispatch IDs and relayed approvals. Its [compute substrate](https://github.com/upmaru/opsmaru/tree/develop/openspec/changes/add-compute-substrate) and cloud provisioning proposals need a governed ExOS target mode, including booting a cloud image with ExOS and Incus.
- The first slice qualifies a one-step Incus execution on an explicitly selected target. Governed local web previews are a follow-on that uses the native Caddy module, one route controller and its own narrow cassette. The existing Macus HTTPS relay provides the browser path. Bounded, ordered executions for multiple steps, automatic placement, workload capability federation and governance of the native operator APIs remain separate.
