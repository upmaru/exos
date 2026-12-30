# Governed provider execution

## Purpose

Lets authenticated agents invoke operations through a deployment gateway while ExOS enforces policy on the selected execution host and delegates an exact, admitted plan to a registered provider.

## ADDED Requirements

### Requirement: Independently installed provider bundles

ExOS SHALL accept optional providers from independently installed, explicitly enabled Nix bundles. The build SHALL generate the Tama Dex cassette from the provider's versioned operation contracts and ship it with the corresponding provider and manifest. The manifest SHALL identify the provider, package version, local protocol versions, operation IDs and contract versions, and cassette digest. ExOS core SHALL build, boot and serve local capabilities without either `:exos_incus` or `:opsmaru_incus` in its dependency tree.

#### Scenario: Bundle installed without enablement

- **WHEN** an operator installs a provider bundle without enabling a trusted target binding
- **THEN** ExOS advertises none of that bundle's operations and rejects attempts to execute them

#### Scenario: Non-Incus deployment

- **WHEN** an operator enables only a non-Incus provider
- **THEN** ExOS can expose and govern that provider without an Incus connection or dependency in the core

### Requirement: Provider installation paths and isolation

Provider bundles SHALL be built into the Nix store and SHALL keep no credentials or mutable state there. Enabling a provider SHALL write its `/etc/exos/providers.d/<provider-id>.json` entry for the active NixOS generation, naming the bundle's manifest, cassette and socket path. Each provider SHALL run as its own system user. Its `http.sock` socket SHALL be in a provider runtime directory that only the provider and ExOS core can reach. Its backend credentials SHALL be supplied as systemd credentials visible only to its unit, and its state SHALL be in its own state directory. ExOS SHALL keep its Ecto database and its Tama Dex index under `/var/lib/exos`, and SHALL rebuild the index from the enabled set when the index is missing or has an unknown schema.

#### Scenario: Credentials stay with the provider

- **WHEN** the ExOS core user or another local user tries to read the `exos-incus` Incus client key
- **THEN** the read fails, and the key exists only under the `exos-incus` unit's credentials directory

#### Scenario: Socket reachable only by ExOS

- **WHEN** a local process that is neither the provider nor ExOS core connects to `/run/exos-providers/exos-incus/http.sock`
- **THEN** the connection is refused

#### Scenario: Index lost

- **WHEN** `/var/lib/exos/dex/index.sqlite3` is deleted and ExOS restarts offline
- **THEN** ExOS rebuilds the index from the verified cassettes in the enabled set and serves the same catalog

#### Scenario: Provider state lost

- **WHEN** `/var/lib/exos-incus` is deleted while a step for that binding is unresolved
- **THEN** ExOS marks the step indeterminate and does not resubmit it

### Requirement: Verified provider binding

ExOS SHALL register an operation for a target only when the installed manifest, verified cassette, and live provider agree on the operation and its contract version, and the provider matches the operator's configured target binding. A missing, ambiguous, revoked, disabled or incompatible binding SHALL make the affected operations unavailable while preserving unrelated core and provider capabilities.

ExOS SHALL check every operation input and result against the verified contract, within bounded size, time and memory, and without loading a schema from elsewhere. An input SHALL have at most 64 KiB of JSON. ExOS SHALL check the size first, and SHALL report a failed check without the value.

#### Scenario: Cassette without a matching provider

- **WHEN** the cassette digest differs from its pin or the configured provider is missing or supports an incompatible version
- **THEN** ExOS omits the affected descriptors and refuses direct execution before admission

#### Scenario: Input over the size limit

- **WHEN** an input has more than 64 KiB, or checking it reaches the limit of time or memory
- **THEN** ExOS refuses it as `invalid_input`, and neither the answer nor the log holds the value

#### Scenario: Provider replaced after discovery

- **WHEN** a provider is removed, stops, or is replaced by an incompatible package after discovery and before admission
- **THEN** ExOS rejects the stale operation and does not select another provider or backend for that request
- **AND** core operations and appliance recovery through the host runtime remain available

### Requirement: Provider catalogue activation and withdrawal

ExOS SHALL reconcile its active Tama Dex provider bindings against the deployment's trusted enabled set at startup and on configuration activation. It SHALL verify each provider and cassette against the active generation before activating the affected bindings atomically. It SHALL activate no binding before it has read the packaged files of every enabled provider, so that an ambiguous binding is known first. Removing or invalidating a binding SHALL withdraw its discovery and block new admission while preserving existing execution history and reconciliation evidence.

#### Scenario: NixOS enables a provider

- **WHEN** a new generation enables a provider for a target and its pinned artifacts and live contract verify
- **THEN** ExOS imports its cassette from the installed closure and exposes only the verified policy-permitted operations for that target
- **AND** activating the same generation again leaves a single binding for each target and operation version

#### Scenario: NixOS disables a provider while a caller has cached discovery

- **WHEN** a new generation removes the provider's enabled entry
- **THEN** ExOS withdraws its catalogue binding and rejects a new request using a cached descriptor or known operation ID
- **AND** an already admitted request remains observable through its existing receipt and ExOS retains its history

#### Scenario: Another target shares the cassette

- **WHEN** two active target bindings share a cassette and a configuration activation removes one binding
- **THEN** only the removed binding disappears from discovery and admission, and the remaining binding continues to use its verified cassette

#### Scenario: Provider activation is incomplete

- **WHEN** ExOS starts or reloads before an enabled provider is ready, or a new provider release and cassette disagree
- **THEN** no operation from the unverified binding is advertised or admitted and unrelated provider bindings remain available

#### Scenario: Two enabled providers offer one operation

- **WHEN** two enabled providers offer the same operation for the same target, and one is verified before the files of the other were read
- **THEN** neither provider becomes active at any time after the start

#### Scenario: Earlier verification finishes after disable

- **WHEN** a provider's verification or import completes after the enabled generation has removed its binding
- **THEN** the earlier result cannot activate that binding, even if the index now contains the cassette

### Requirement: Private Incus provider service

A deployment enabling Incus SHALL run `exos-incus` as a separate, supervised service under a dedicated unprivileged identity. Its bounded, versioned `exos-provider/1` HTTP and JSON interface SHALL use an operator-provisioned local Unix socket with authenticated peers. For this slice it SHALL support capability verification, canonical plan preparation, admitted submission, and receipt observation for `incus_instance_create`. It SHALL use the shared `:opsmaru_incus` implementation.

#### Scenario: Untrusted local peer or endpoint

- **WHEN** an unauthorized local caller connects to the provider or the configured socket is substituted
- **THEN** the authenticated provider exchange fails and no native mutation occurs

#### Scenario: Independent provider restart

- **WHEN** the Incus provider stops and the configured version restarts with its binding and receipt guard intact
- **THEN** core capabilities stay available, and ExOS restores the provider's catalogue only after verifying the live binding again
- **AND** prior receipts remain recoverable without submitting their mutations again

### Requirement: Scoped backend authority

The Incus provider's service identity SHALL hold a restricted Incus credential limited to the governed projects and bound to the configured backend. Each governed project SHALL be an Incus restricted project. The core SHALL have no access to the provider credential. The provider SHALL have no unrestricted credential or Incus administrative socket access. ExOS SHALL refuse registration when backend authority cannot be verified.

#### Scenario: Unrestricted credential configured

- **WHEN** provisioning binds the provider to an unrestricted Incus certificate or the local admin socket
- **THEN** ExOS does not register the provider and reports the binding as unusable

#### Scenario: Unrestricted project

- **WHEN** a policy grant names a project that is not an Incus restricted project
- **THEN** ExOS does not advertise governed operations for that project

#### Scenario: Request outside the credential's projects

- **WHEN** a defect admits a plan for a project outside the provider credential's scope
- **THEN** Incus refuses the request and ExOS records a failed outcome without retrying

### Requirement: Gateway forwarding contract

ExOS SHALL authenticate each forwarded call under [`gateway-assertions`](https://github.com/upmaru/exos/blob/1d98bd03672414f60565202e32fd5b4c78c03cba/openspec/changes/define-gateway-assertions/specs/gateway-assertions/spec.md). For submissions ExOS SHALL verify the inline body containing the operation, negotiated contract version and stable dispatch ID before creating an execution. Agent-provided arguments SHALL NOT determine the backend address, transport or credentials.

#### Scenario: Replayed assertion

- **WHEN** a gateway assertion that ExOS already accepted arrives again with a new transport connection
- **THEN** ExOS refuses it before admission

#### Scenario: Input changed after signing

- **WHEN** the forwarded input does not match the request digest in the assertion
- **THEN** the receiver refuses the call before creating an execution or invoking a provider

#### Scenario: Wrong audience or generation

- **WHEN** an assertion names a different target or enrollment generation, or has expired
- **THEN** ExOS refuses the call without invoking any provider

### Requirement: Gateway-only agent access

In every mode ExOS SHALL accept agent calls only through its private API from configured gateways and SHALL NOT serve MCP. The private API SHALL use REST routes for requests and Phoenix Channels for streams, namespaced by the owning context with no version prefix. Channel joins SHALL follow `gateway-assertions`, and ExOS SHALL close the channel when the join assertion expires or the principal's grants no longer allow the topic. Appliance recovery through the host runtime SHALL remain available in every mode and SHALL NOT bypass ExOS.

#### Scenario: Agent connects directly to a host

- **WHEN** an agent with a valid gateway token connects to an ExOS host directly in any mode
- **THEN** it finds no MCP endpoint, the private API refuses it, and no capability data is returned

#### Scenario: Standalone host behind a local gateway

- **WHEN** an agent uses the locally configured gateway of a standalone ExOS
- **THEN** it can search and execute through the same policy and dispatcher as on a managed host

#### Scenario: Channel assertion expires

- **WHEN** the assertion a gateway used to join the `activity` channel expires and the gateway does not rejoin
- **THEN** ExOS closes the channel and delivers no further events

### Requirement: Target selection

The agent SHALL select the execution target with an optional `target_id` field in the operation input. A central gateway SHALL require `target_id` for governed writes. A gateway with one local target SHALL accept an omitted or matching `target_id` and refuse a different one. The gateway SHALL remove the field from the input before signing and SHALL carry the target in the forwarding assertion. ExOS SHALL refuse a submission whose input still has the field. Gateways SHALL route only to the selected target, with no automatic substitution.

#### Scenario: Create on a selected host

- **WHEN** two enrolled hosts offer the same operation and an authorized agent sets `target_id` to one of them
- **THEN** only the selected host can accept the request and the outcome identifies that host

#### Scenario: Missing or substituted target

- **WHEN** a central write omits `target_id`, names an unauthorized target, or reaches a different host or enrollment generation
- **THEN** the write is refused without invoking any provider

#### Scenario: Selector left in the input

- **WHEN** a signed submission reaches ExOS with `target_id` in its input
- **THEN** ExOS refuses it before recording an execution or invoking any provider

#### Scenario: Different target on a local gateway

- **WHEN** an agent calls a gateway with one local target and sets `target_id` to another value
- **THEN** the gateway refuses the call without forwarding it

#### Scenario: Unavailable ExOS endpoint

- **WHEN** the selected ExOS endpoint is down
- **THEN** the governed write reports unavailability and the gateway neither falls back to direct Incus nor routes the call to another host

### Requirement: Discovery reflects the selected target

The private `GET /catalog` and `POST /catalog/search` routes SHALL return only the operations and contract versions that the verified provider binding on the selected target can execute and the current policy permits the verified caller to discover. Gateways SHALL serve agent MCP search from `POST /catalog/search` and select a supported version from `GET /catalog` for submission. ExOS SHALL recheck the binding and current policy at admission, including when a caller invokes a known operation ID directly.

For a governed target, ExOS SHALL be the sole source for discovery and execution of agent-facing Incus operations, including reads. The gateway SHALL exclude its direct native and composite Incus MCP executors for that target. An unavailable operation SHALL remain unavailable to the agent across alternate entry points.

Discovery SHALL advertise supported execution API envelope versions independently of operation versions. After discovery, the gateway SHALL bind the selected envelope version to each signed request. An unsupported version SHALL fail before recording work.

#### Scenario: Compatible operation, incompatible execution API

- **WHEN** the peers support the same create contract but cannot agree on the execution API version
- **THEN** the gateway reports incompatibility and no execution or native submission occurs

#### Scenario: Same Incus ID available in guest and host libraries

- **WHEN** the host gateway bundles the same Incus operation ID that the guest advertises and the agent invokes it on the governed target
- **THEN** discovery lists the operation once, execution goes to the selected ExOS dispatcher, and the host-side Incus executor receives zero calls
- **AND** if the provider withdraws the operation, neither discovery nor direct invocation can select a local substitute

#### Scenario: Hosts with different provider versions

- **WHEN** two enrolled hosts run provider versions that support different contract versions
- **THEN** discovery for each host shows the contract that host supports, and execution with the other version is refused before admission

### Requirement: Durable HTTP execution resource

The private API SHALL expose unversioned resource paths. In this slice `POST /executions` SHALL accept exactly one step with a stable step ID on the bound host. The body SHALL carry the `nonce` that `execution-journal` requires. For a new valid submission it SHALL return HTTP 202, an execution ID and status location only after committing a durable execution record bound to the caller, target, generation where applicable, dispatch ID and request digest. Native acceptance SHALL require evidence from the provider. A caller disconnect SHALL NOT cancel recorded work.

For every submission ExOS SHALL look up the dispatch ID before it checks scopes, host entries, policy, project or contract:

- If it is recorded for the same gateway, principal, target and content, and the caller may read the execution, ExOS SHALL return it. This SHALL need no permission to submit.
- If all of that matches and the caller may not read it, ExOS SHALL answer `403` with the code `execution_not_readable`, without the execution's ID, stage or outcome.
- If the ID was used otherwise, or its history was removed, ExOS SHALL answer `409` with the code `dispatch_conflict`, and SHALL NOT disclose anything else.

`POST /executions` SHALL answer `execution_forbidden` only when nothing is recorded under the dispatch ID. An earlier delivery of the same dispatch MAY still be recorded until its own signed deadline, and not after it.

#### Scenario: Submission response lost

- **WHEN** the gateway receives no response after the host recorded a submission and redelivers the same request under the same dispatch ID with a fresh valid assertion
- **THEN** ExOS returns the existing execution ID and state, including after restart, and Incus receives at most one create
- **AND** reuse with different content or by a different principal cannot dispatch work or disclose the existing execution

#### Scenario: Repeated after the permission to submit was withdrawn

- **WHEN** a create was recorded and its answer lost, then the policy stops naming the caller, or the operation is withdrawn, and the gateway repeats the submission with the scope `executions.read`
- **THEN** ExOS returns the same execution with its stage, and starts nothing

#### Scenario: Repeated by a caller who may no longer read

- **WHEN** the same submission is repeated without the scope `executions.read`
- **THEN** ExOS answers `403 execution_not_readable` without the execution's ID or stage
- **AND** another principal, or the same principal with other content, gets `409 dispatch_conflict` under that dispatch ID

#### Scenario: Refused submission proves that nothing exists

- **WHEN** a submission is repeated, its first delivery never reached ExOS, and the caller may not create
- **THEN** ExOS answers `403 execution_forbidden`, and no execution exists for the dispatch ID
- **AND** the first delivery creates none either if it arrives after its signed deadline

#### Scenario: First agent-facing reply lost

- **WHEN** the MCP client loses its reply and repeats a governed create with the same `input.idempotency_key`, principal, target and request after a gateway restart
- **THEN** the gateway reuses the original dispatch ID and generation, and the authorized caller receives the original `execution_id` and current stage with at most one native submission
- **AND** changed content under that key yields a conflict and a changed target generation never reroutes the original request

#### Scenario: Batch submitted to a single-step host

- **WHEN** a submission contains zero or multiple steps
- **THEN** ExOS rejects the entire request before starting any step

### Requirement: Governed writes at the intake

`POST /executions` SHALL accept a governed write, starting with `incus_instance_create`, without its exact input in the host configuration. The instance's name and every other value SHALL be the caller's choice within the contract and the policy. Before ExOS records an execution, and without contacting the provider, it SHALL check that:

- the signed scopes include `executions.submit`, `executions.read`, `executions.mutate` and every scope the contract declares;
- the host configuration has an entry for this gateway, target, operation, contract version and project. The entry names no caller;
- the active policy lists the operation for this caller and target;
- the input names a project and fits the contract, including its size limit.

Otherwise ExOS SHALL refuse the request without creating an execution and SHALL NOT tell the caller which permission is missing. If a scope, the host entry or the policy is missing, or the input names a project that one of them does not allow, it SHALL answer `403` with the code `execution_forbidden`. The body SHALL be the same in all these cases, and for an operation or contract version that does not exist. Only a caller who may create in at least one project SHALL get `400 invalid_input` for an input that does not fit the contract.

If only the project is missing from the input, ExOS SHALL answer `project_required` in the form that “One project per read” defines. For a write, `projects` SHALL hold the projects that both the policy and the host's entries allow for this caller and operation. ExOS SHALL NOT choose the project of a write, even if there is only one. If there is none, it SHALL refuse without naming the reason.

Every governed write SHALL need a recorded approval of its exact plan, also where the policy asks for none. Another principal SHALL give it, except where `add-approved-normals` lets a normal of the owner give it. ExOS SHALL use only the decision it recorded for that execution and plan. The host configuration SHALL NOT name approvals or dispatch IDs for governed writes. ExOS SHALL check the scopes, the host entry and the policy again at admission. Writes of ExOS core SHALL keep the list of exact inputs and the approval entry in the host configuration.

#### Scenario: Agent chooses the name

- **WHEN** a permitted agent submits two creates with names that appear nowhere in the host configuration
- **THEN** ExOS records both, and each waits for an approval of its own plan

#### Scenario: Create without a project

- **WHEN** the policy allows a caller creates in two projects, the host has an entry for one of them, and the caller submits a create that names none
- **THEN** ExOS answers `400` with the code `project_required`, that one name in `error.projects` and `error.more` as `false`
- **AND** it creates no execution and does not contact the provider

#### Scenario: Project that is not allowed

- **WHEN** a caller who may create in one project submits a create in another project that exists, in one that does not exist, and, without the scope `incus.write`, in its own
- **THEN** each gets `403 execution_forbidden` with the same body, which names no project, scope or rule
- **AND** ExOS creates no execution and does not contact the provider

#### Scenario: Project only in the policy

- **WHEN** the policy allows a create in a project that no host entry for this gateway and operation has
- **THEN** ExOS refuses it, creates no execution and does not contact the provider

#### Scenario: Operation only in the host configuration

- **WHEN** the host has an entry for a create that the active policy does not list for the caller
- **THEN** ExOS refuses it, creates no execution and does not contact the provider

#### Scenario: Plan outside the policy

- **WHEN** a create passes the intake and its plan has an image that the policy does not allow
- **THEN** the execution ends as `not_submitted`, and ExOS asks nobody for an approval

#### Scenario: Host entry withdrawn while waiting

- **WHEN** the host entry is removed after the approval and before admission
- **THEN** the execution ends as `not_submitted`

#### Scenario: Write of ExOS core

- **WHEN** a caller submits a write of ExOS core whose exact input the host configuration does not list
- **THEN** ExOS refuses it as before

### Requirement: Agents connected later

An agent that the owner connects after the host was installed SHALL be able to use governed reads and writes once the active policy names it. ExOS SHALL NOT need an entry for the agent in the host configuration, a new host generation or a restart.

With the signed scope `executions.read`, a caller SHALL be able to read the governed executions that the same gateway and principal created on the target, with their status, events, requests and results. This SHALL need no host entry. A caller that the policy names SHALL also be able to list and follow its executions before it has any.

When the policy no longer names the caller, it SHALL find no governed operation and start none, and a waiting write SHALL end as `not_submitted`. It SHALL keep access to its own past governed executions and to nothing else, for as long as the gateway signs `executions.read` for it. Executions of ExOS core SHALL keep needing the host's own-history grant.

#### Scenario: New agent from start to end

- **WHEN** the owner connects an agent under a name that this host has never seen and allows it to make changes, and the gateway sends owner grants that name it
- **THEN** the agent finds the instance reads and `incus_instance_create`, and lists the instances of its project
- **AND** it submits a create with a name of its choice, reads that the create waits for approval, and the create runs once after the owner approves it
- **AND** the host configuration, the host generation and the running ExOS process are the same as before

#### Scenario: Agent loses its grant

- **WHEN** the owner withdraws the grant of an agent that has a finished create and a waiting one
- **THEN** the waiting create ends as `not_submitted`, and the agent finds and starts no governed operation
- **AND** it can still read both executions until the gateway stops signing for it

#### Scenario: Agent reads another agent's execution

- **WHEN** an agent asks for the execution of another principal, or of the same principal behind another gateway
- **THEN** ExOS answers as if the execution did not exist

### Requirement: Authorized execution status and resumable progress

ExOS SHALL serve authoritative execution and per-step status at `GET /executions/{id}`, including the latest committed event sequence. It SHALL expose committed transitions at `GET /executions/{id}/events?after={sequence}` in increasing sequence order after the supplied cursor, and live from a cursor on the `executions:{id}` channel. Status reads, replay and live delivery SHALL enforce current caller, target and applicable generation authorization. Gateways SHALL relay only events their client may observe.

Governed MCP writes SHALL require a caller-supplied idempotency key scoped to the authenticated principal and target. The gateway SHALL persist its binding before forwarding and exclude the key from provider input. The gateway SHALL expose a read-only `execution_status` operation through its own cassette for recorded executions.

A submitter SHALL need a current own-execution read grant, except for governed executions under “Agents connected later”. An approver whom the policy names SHALL receive only the pending decision preview, plan digest and expiry, under “Approvers named by the policy”. Access to another caller’s history SHALL require an explicit target-scoped operator read grant. These rules SHALL apply to lookup, redelivery, event replay and live delivery.

#### Scenario: Lookup after the MCP session ends

- **WHEN** the submitter starts a new session and calls `execution_status` with the target and execution ID while their own-execution read grant remains valid
- **THEN** the gateway returns ExOS’s authoritative stage and available outcome without executing the workload again
- **AND** a different caller without a matching grant cannot obtain the snapshot or subscribe by guessing the ID

#### Scenario: Gateway reconnects during a create

- **WHEN** a gateway disconnects after receiving one event and the host records a further transition
- **THEN** the gateway can recover later events using its last processed sequence and obtain the same outcome from the status resource without submitting another create
- **AND** if the requested history has expired, the host signals the cursor gap so the gateway can resume from the authoritative snapshot and its sequence

#### Scenario: Progress access withdrawn

- **WHEN** access to an execution is withdrawn while a client is subscribed
- **THEN** subsequent status reads, replay and live delivery reveal no further execution data to that client

### Requirement: Target activity feed

ExOS SHALL assign each committed execution event a monotonically increasing sequence in a feed for its target, in addition to its per-execution sequence. It SHALL expose the feed at `GET /activity?after={sequence}` in increasing order after the supplied cursor as replay, and live from a cursor on the `activity:{target}` channel. It SHALL expose at `GET /executions` a consistent snapshot, in bounded pages, of all unfinished and a bounded set of recent executions the caller may read, together with the feed sequence the snapshot reflects. Each event SHALL be filtered by the execution visibility rules at delivery time: a target-scoped operator read grant SHALL see every execution on the target, a submitter only their own, and an assigned approver only the approval request and its preview. The feed SHALL grant no authority beyond those rules.

Every page SHALL use the same target feed sequence. Opaque continuation tokens SHALL bind the snapshot, caller, target and generation. ExOS SHALL recheck visibility on each page. The gateway SHALL replace its view and advance the feed cursor only after reading the final page. On expiration, a visibility change or an unavailable snapshot it SHALL discard partial results and restart with fresh authorization.

Each page SHALL show the state at the snapshot's sequence, whatever was committed since. The snapshot SHALL count an indeterminate execution as unfinished. ExOS SHALL refuse a continuation with `snapshot_expired` once its term from the first page has passed, the caller's read grants differ from those of the first page, a journal cut happened since, or the token was issued to another caller, target or generation. It SHALL answer a caller without any read grant as unauthorized. A later page MAY leave out a request that has expired or that the approver can no longer decide.

The feed and the snapshot SHALL show an approval request by its sequence, execution ID, step ID, operation, contract version, `plan_sha256` and expiry, and SHALL NOT carry its preview. For the entry that requests an approval, a submitter SHALL receive an `execution` event with the stage `awaiting_approval`, an approver the `approval` event, and an operator reader the `approval` event with the stage. No reader SHALL receive two events with one sequence on the target's feed. The preview is content. An authorized reader obtains it sealed from the journal at that sequence. An operator reader SHALL also receive the recorded decision or expiry.

A feed cursor below the latest journal cut SHALL yield an `activity_gap` error instead of events. The error SHALL carry `pruned_through`, the last removed sequence, with the same meaning as on `GET /journal`. A cursor at or above the cut SHALL NOT yield it. ExOS SHALL compare the cursor and read the events in one database snapshot. It SHALL refuse a join with this error. If a cut overtakes a joined channel, ExOS SHALL push the same error as a `gap` event and close the channel without delivering a later event. ExOS SHALL authorize the caller first and SHALL decide from the cursor and the cut alone, never from the caller's or anyone else's removed or filtered entries. After a gap the gateway SHALL replace its view from an authorized snapshot, rejoin after the snapshot's sequence and submit nothing. If the rejoin yields another gap, it SHALL start over with a new snapshot.

A failed read of the database SHALL NOT count as a lost grant. This includes a read of the deployment policy, and a read during a join or a renewal, which ExOS SHALL answer with the retryable error `journal_unavailable`. While reads fail, a joined channel SHALL keep its position, deliver nothing and try again. An expired assertion or a replaced signing key SHALL still close it at once. At the first failed read after 5 seconds without a successful one ExOS SHALL push `journal_unavailable` as an `unavailable` event and close the channel. A grant withdrawn during such a failure MAY therefore close the channel only then, or once a read succeeds. ExOS SHALL log each failure of a channel once, with the type of the error and without the topic, the caller or the query. The gateway SHALL rejoin after the last sequence it processed.

#### Scenario: Outstanding approvals span multiple pages

- **WHEN** the cursor expires with more outstanding approval prompts than fit on one page and another approval arrives during pagination
- **THEN** the gateway recovers every visible prompt at the snapshot sequence and replays the newer event after the final page without losing a prompt

#### Scenario: Execution moves on during pagination

- **WHEN** an execution that a later page will show ends after the first page was read
- **THEN** the later page shows it as it was at the snapshot's sequence, and the feed after that sequence delivers the transition

#### Scenario: Continuation no longer valid

- **WHEN** the caller loses one of several read grants, a cut removes entries, or the term passes between two pages
- **THEN** ExOS refuses the continuation with `snapshot_expired` and returns no item
- **AND** a new first page shows only what the remaining grants allow

#### Scenario: Owner follows every agent

- **WHEN** two agents submit executions on one target and the owner holds a target-scoped operator read grant
- **THEN** the owner's feed delivers both executions' events in feed order, each carrying its execution ID and per-execution sequence

#### Scenario: Agent reads the feed

- **WHEN** an agent with only an own-execution read grant subscribes to the feed
- **THEN** it receives events for its own executions and none for another caller's

#### Scenario: Approver sees a pending request

- **WHEN** an assigned approver without an operator read grant subscribes and another caller's step needs approval
- **THEN** the approver receives the approval request with its plan digest and expiry and the sequence at which its preview can be read, and no other events from that execution

#### Scenario: One request, three readers

- **WHEN** a create starts to wait while its submitter, a named approver and an operator reader follow the feed
- **THEN** each receives one event with that sequence, and the submitter's names neither the approval nor `plan_sha256`

#### Scenario: Gateway resumes the feed

- **WHEN** a gateway disconnects after processing one feed sequence and further events commit
- **THEN** replay after that sequence delivers each missed visible event exactly once in order
- **AND** if that history has expired, the host signals the gap and the gateway resumes from the snapshot and its sequence

#### Scenario: Feed cursor predates a cut

- **WHEN** a gateway joins the feed after sequence 40, a cut removed entries through 60 and the next visible event is 70
- **THEN** ExOS refuses the join with `activity_gap` and `pruned_through` 60, and delivers no event
- **AND** a join after sequence 60 delivers event 70 without a gap

#### Scenario: Cut lands between two pages

- **WHEN** a cut removes entries that a joined channel has not read yet
- **THEN** the channel pushes one `gap` event with `activity_gap` and `pruned_through`, delivers nothing after it and closes

#### Scenario: Database is briefly unreadable

- **WHEN** reads fail for one second while a channel is joined and events were committed
- **THEN** the channel stays open and then delivers each of these events once and in order

#### Scenario: Database stays unreadable

- **WHEN** every read of a joined channel fails for more than 5 seconds
- **THEN** ExOS pushes one `unavailable` event with `journal_unavailable` and `retryable: true` and closes the channel
- **AND** a join after the last processed sequence delivers every event since

#### Scenario: Policy cannot be read

- **WHEN** only the deployment policy names a caller as an operator reader and one read of that policy fails
- **THEN** the channel skips no event of another caller

#### Scenario: Only other callers' events were skipped

- **WHEN** every entry between the cursor and the caller's next event belongs to other callers and none was removed
- **THEN** the next event arrives without a gap signal

#### Scenario: Transition during recovery

- **WHEN** a transition commits after the gateway read the snapshot that replaces its lost history
- **THEN** the join after the snapshot's sequence delivers that transition exactly once, and the recovery submits no operation

#### Scenario: Operator grant revoked during a subscription

- **WHEN** the owner withdraws a principal's operator read grant while it is subscribed
- **THEN** later feed delivery to that principal includes only executions its remaining grants allow

#### Scenario: Feeds are isolated by target

- **WHEN** a gateway serves two targets
- **THEN** each target's feed and snapshot contain only that target's executions and generation

### Requirement: Governed instance reads

ExOS SHALL offer `incus_instance_list`, `incus_instance_get` and `incus_instance_state_get` as governed reads through the Incus provider. Agents SHALL submit them like any other step at `POST /executions`, without an idempotency key. The caller SHALL need the signed scope `incus.read`, which the contracts declare, and a policy grant that covers the operation, target and project. The deployment policy SHALL take the place of the host's exact-input `submit` list and of its grant for the operation, so neither is needed for a governed read. The intake SHALL still require its own scopes, `executions.submit` and `executions.read`. It SHALL need no own-history grant from the host (see “Agents connected later”).

ExOS SHALL decide before it contacts the provider. It SHALL check the input against the contract before it records an execution. It SHALL commit the request with its sealed input, the project and the policy identity to the journal before the provider is asked. ExOS SHALL NOT keep the result. Before it releases the result, it SHALL commit the outcome with the result's size and a digest over the request's nonce and the result, so that the digest confirms no guess. A caller that lost the answer SHALL read again under a new dispatch ID. Events, the activity feed, logs and journal metadata SHALL NOT contain an instance name, any other part of the input except the project, or any part of the result. A read has no approval, so ExOS SHALL refuse one that the policy allows only with an approval.

#### Scenario: Look-only agent lists instances

- **WHEN** a caller with `incus.read` and a grant for `incus_instance_list` in one project submits the list
- **THEN** it receives that project's instances, and the journal holds the sealed request and the size and digest of the result, but not the result
- **AND** the provider made no write to Incus

#### Scenario: Project outside the policy

- **WHEN** the input names a project that no grant for this caller and operation covers
- **THEN** ExOS refuses and journals the denial, without contacting the provider and without saying whether the project exists

#### Scenario: Feed after a read

- **WHEN** an operator reader follows the activity feed while an agent reads an instance
- **THEN** the feed shows an execution of `incus_instance_get` and its stages, and neither the instance's name nor its data

#### Scenario: Read needs an approval

- **WHEN** the only grant that covers a read has `approval: "always"`
- **THEN** ExOS refuses the read and creates no approval request

#### Scenario: Journal cannot append

- **WHEN** the journal cannot store the request
- **THEN** ExOS refuses the read and does not contact the provider

#### Scenario: Many reads after a create

- **WHEN** an agent makes 4,000 reads with results of 256 KiB each after a governed create, on a host with a content budget of 256 MiB
- **THEN** the create's sealed request, plan, approval preview and result are still in the journal

#### Scenario: Discovery and execution agree

- **WHEN** the policy grants a caller with `incus.read` one of the three reads and the host configuration has no entry for it
- **THEN** search returns that operation and ExOS runs it, and the other two are neither found nor run

### Requirement: One project per read

Every governed instance read SHALL act in exactly one project. If the input names none, ExOS SHALL use the project for which the policy allows this caller this read, provided there is exactly one, and SHALL record it. If there are several, ExOS SHALL refuse with `project_required`. If there is none, it SHALL refuse as for a project outside the policy. It SHALL NOT fall back to Incus's `default` project, and the provider SHALL refuse a read without a project. ExOS SHALL NOT offer a list across projects.

`project_required` SHALL be HTTP status 400 with this body, creating no execution and without contacting the provider:

```json
{"error":{"code":"project_required","message":"name one of the projects","retryable":false,"projects":["agents","staging"],"more":false}}
```

- `projects` SHALL hold only projects for which the policy allows this caller this operation on this target now, each once, in ascending byte order. For a read, it SHALL leave out a project where the policy asks for an approval or only a grant with limits applies.
- `projects` SHALL hold at most 32 names. If there are more, it SHALL hold the first 32 and `more` SHALL be `true`. Otherwise `more` SHALL be `false`.
- A caller that lacks a scope or whom no grant covers SHALL get the ordinary refusal, without names.
- The journal SHALL record the code but not the names.

#### Scenario: One project granted

- **WHEN** an agent whose grants cover one project lists instances without naming a project
- **THEN** it receives the instances of that project, and the journal names the project

#### Scenario: Several projects granted

- **WHEN** the agent's grants cover two projects and it names none
- **THEN** ExOS answers `400` with the code `project_required`, the two names in `error.projects` and `error.more` as `false`
- **AND** it creates no execution and does not contact the provider

#### Scenario: More projects than the answer names

- **WHEN** the agent's grants cover 33 projects and it names none
- **THEN** `error.projects` holds the first 32 in ascending order, and `error.more` is `true`

#### Scenario: Project of another caller

- **WHEN** the policy allows the same read in a third project to another caller only, or to this caller only for another operation
- **THEN** `error.projects` does not hold that project

### Requirement: Authority behind reads

Before every read the Incus provider SHALL make the same check as before a plan: its certificate is restricted, the certificate covers the project, and the project is a restricted project. Otherwise it SHALL refuse without reading any instance.

#### Scenario: Restriction removed

- **WHEN** the project or the certificate is no longer restricted
- **THEN** the provider refuses the read with the reason and requests no instance data

### Requirement: Configuration values in reads

An instance's configuration can hold passwords, such as in `environment.*`, `user.*` and `cloud-init.*`. In `config` and `expanded_config` the provider SHALL return only the values of `boot.*`, `image.*`, `limits.*` and `security.*`. In `devices` and `expanded_devices` it SHALL return only `type`, `name`, `path`, `pool`, `size`, `readonly`, `network`, `nictype`, `parent`, `hwaddr`, `ipv4.address`, `ipv6.address`, `listen` and `connect`. It SHALL list every other key by name, without its value, in `omitted` on the same instance. It SHALL NOT return the native ETag, a hash that covers the omitted values and serves only updates. The operations' descriptions SHALL say this. No scope or grant SHALL turn it off.

#### Scenario: Password in the environment

- **WHEN** an agent reads an instance whose configuration, or that of its profile, has `environment.DB_PASSWORD`
- **THEN** `omitted` names the key, and its value appears neither in the answer nor in the journal

#### Scenario: Unknown key

- **WHEN** a later Incus version adds a configuration key or device option that is not listed here
- **THEN** its name appears in `omitted` and its value does not

### Requirement: Exact native plan

Before deciding a governed create, ExOS SHALL obtain from the provider a read-only, canonical plan that resolves the project, instance name, type, full image fingerprint and remote, ordered profiles with the config and devices they expand to, explicit config and devices, and start flag. ExOS SHALL evaluate policy against the plan, including expanded profile contents. The provider SHALL submit exactly the admitted plan, identified by the full image fingerprint, and SHALL refuse submission when the plan digest differs from the admitted one.

#### Scenario: Alias moved after approval

- **WHEN** an image alias is moved to a different image after the plan was approved
- **THEN** the only fingerprint submitted to Incus is the approved one, or the submission fails without using the alias

#### Scenario: Profile changes after approval

- **WHEN** an administrator edits a named or default profile between preparation and native submission
- **THEN** Incus receives only the materialized configuration and devices from the approved plan with no mutable profile reference, or the provider refuses the create before any write

#### Scenario: Ambiguous image reference

- **WHEN** the input names a fingerprint prefix matching several images or an alias that cannot be resolved
- **THEN** preparation refuses the request and nothing is submitted

#### Scenario: Privileged setting in a profile

- **WHEN** a requested profile expands to a config key or device the grant does not list
- **THEN** ExOS refuses the plan before submission

#### Scenario: Allowed instance creation

- **WHEN** an agent is permitted to create an instance with the planned image, project, profiles, network, config, devices and limits and supplies any required valid approval
- **THEN** the provider submits that plan to the local Incus API and the result and audit identify the target, policy identity, plan digest, dispatch ID and correlation ID

### Requirement: Plan-bound approvals

An approval SHALL bind the approver, principal, target, enrollment generation where applicable, operation, plan digest and expiry, and SHALL be single-use. The host's active policy SHALL name the approver for the target, operation and project, and the approver SHALL NOT be the requesting principal. A centrally relayed approval SHALL be a signed assertion that the host verifies against its policy.

A request SHALL expire 5 minutes after it was made or at the submission's signed deadline, whichever is earlier. A write that ExOS has not admitted by then SHALL end as `not_submitted`. An approved write SHALL start without another submission.

For governed executions the ExOS database SHALL be the authoritative record of the request and requester, approval requests and decisions, step state, progress events, provider receipts and observed result or indeterminate outcome. The input, plan and preview SHALL be stored only as sealed content. ExOS SHALL persist an approval request before notifying the gateway. A gateway SHALL authenticate the human approver, display the ExOS preview and relay the signed decision through `POST /executions/{id}/approvals`. ExOS SHALL verify and record the decision and permit at most one submission under that approval.

`plan_sha256` SHALL be keyed and SHALL cover the complete input and plan, including values that the preview hides, the preview, the requester, the execution, the operation and the expiry. A gateway, the feed and the journal SHALL NOT receive the provider's own digest of the plan, which would confirm a guess at a hidden value.

#### Scenario: Gateway restarts while approval is pending

- **WHEN** the gateway restarts after ExOS requested approval but before the user decided
- **THEN** the authorized user can recover the outstanding prompt from ExOS and approve or deny the same execution and step
- **AND** ExOS records the approver and outcome. Denial or expiry yields zero submissions, and a repeated approval yields at most one

#### Scenario: Approval for a different plan

- **WHEN** the plan at admission differs from the one that was approved
- **THEN** no Incus mutation occurs and the write ends as `not_submitted`

#### Scenario: Unauthorized or self approval

- **WHEN** the approver is not authorized by the active policy or is the requesting principal
- **THEN** the approval is rejected and nothing is submitted

#### Scenario: Relayed approval for another target

- **WHEN** a centrally relayed approval names a different target or enrollment generation
- **THEN** the host rejects it before admission

### Requirement: Approval preview

The provider SHALL return, with the plan of a governed write, a preview for the approver. For `incus_instance_create` it SHALL hold the project, name, description, type, start flag, ephemeral flag, image remote and full fingerprint, profiles, networks, and the expanded config and devices. It SHALL mark every restricted config key and device, and SHALL show the path of a host directory or device. Other config keys and device options SHALL follow “Configuration values in reads”: values only for the listed ones, and every other key by name in `omitted`.

ExOS SHALL seal the preview with the requester, target, operation, contract version and expiry as the content of the approval request. It SHALL NOT include the submitted input or a value that `omitted` names. No scope or grant SHALL change this.

ExOS SHALL NOT ask for an approval if the provider returned no preview, or if the preview hides the value of a restricted config key or an option of a restricted device. The write SHALL then end as `not_submitted`, with the reason `plan_refused` or `not_permitted`.

#### Scenario: Password in a create

- **WHEN** an agent submits a create with `environment.DB_PASSWORD`, or a profile of the plan has it
- **THEN** the opened preview names the key in `omitted`, and its value appears neither there nor in the feed, the snapshot, the journal's metadata or the logs

#### Scenario: Hidden value differs

- **WHEN** two requests differ only in the value of a hidden key
- **THEN** their `plan_sha256` differ, and an approval of one does not start the other

#### Scenario: Restricted setting that cannot be shown

- **WHEN** the policy lists `raw.lxc` as allowed with an approval and a create sets it
- **THEN** the write ends as `not_submitted` and nobody is asked

### Requirement: Approval decisions

`POST /executions/{id}/approvals` SHALL accept a JSON object with exactly `step_id`, `plan_sha256` and `decision`, where `decision` is `approve` or `deny`. `add-approved-normals` adds one optional field for a new normal. The request SHALL carry the signed scope `approvals.decide`. A gateway SHALL sign that scope only for a person whom it authenticated for this decision, and SHALL NOT sign it for an agent, an MCP call or a schedule.

ExOS SHALL decide in one journal transaction, by the first case that applies:

1. A body of another form gets `400 invalid_decision`.
2. The recorded approver who, with that scope, repeats the recorded decision for the same step and `plan_sha256` gets the first answer again, also after the expiry and after a restart. ExOS SHALL record no second decision and start nothing.
3. A caller who may not decide gets `403 approval_refused`. This covers a missing scope, an unknown execution, one on another target or from another gateway, one without an approval request for a governed write, a caller whom the active policy does not name for it, and the requester. The answer SHALL be the same in all these cases and SHALL NOT name the case.
4. Another step or `plan_sha256` gets `409 plan_mismatch`, and the request keeps waiting.
5. A request that somebody decided gets `409 already_decided` with the recorded decision in `error.decision`.
6. A request that expired, whose write ended, or whose plan ExOS no longer holds gets `409 approval_closed`.
7. `approve` for a plan that the active policy no longer allows gets `409 plan_not_allowed`, and the write ends as `not_submitted`.
8. Otherwise ExOS records the decision and answers `200` with `execution_id`, `step_id` and `decision`.

If the journal cannot be read or written, ExOS SHALL answer with a retryable `503` and decide nothing. An answer of `200` SHALL mean only that the decision is recorded.

#### Scenario: Owner approves

- **WHEN** a named approver approves the waiting plan of an agent before it expires
- **THEN** ExOS answers `200`, consumes the approval at admission and submits the plan once

#### Scenario: Owner denies

- **WHEN** a named approver denies a waiting plan
- **THEN** ExOS answers `200`, the write ends as `not_submitted` with the reason `approval_denied`, and nothing is submitted

#### Scenario: Answer lost

- **WHEN** the answer to an approval is lost and the gateway sends the same decision again with a fresh assertion, before or after the request expired
- **THEN** both requests get the same answer, the journal has one decision, and Incus receives one create

#### Scenario: Second decision

- **WHEN** an approver denies a plan that was approved, or a second named approver decides on it
- **THEN** ExOS answers `409 already_decided` with `approve`, and the create is not affected

#### Scenario: Two decisions at once

- **WHEN** one named approver approves and another denies at the same time
- **THEN** one of them gets `200` and the other `409 already_decided`, and the create runs only if the approval was first

#### Scenario: Decision after the expiry

- **WHEN** a named approver decides for the first time after the request expired
- **THEN** ExOS answers `409 approval_closed` and submits nothing

#### Scenario: Decision for another plan

- **WHEN** a named approver sends the `plan_sha256` of another request
- **THEN** ExOS answers `409 plan_mismatch`, and the right decision is still possible until the expiry

#### Scenario: Caller who may not decide

- **WHEN** the requester, a principal whom the policy does not name, an approver of another project, an approver through another gateway, and a caller without the scope each send a decision, and one of them names an execution that does not exist
- **THEN** all get the same `403` body, the request keeps waiting, and nothing is submitted

### Requirement: Approvers named by the policy

For governed writes the active policy alone SHALL name approvers. ExOS SHALL NOT need or use an approval entry in the host configuration for them. Operations of ExOS core SHALL keep that entry.

With the signed scope `approvals.decide`, an approver whom the policy names SHALL receive a pending request of another principal in the feed and the snapshot, and SHALL be able to read the sealed preview at its sequence without `journal.content.read`. This SHALL hold only while they can decide it, and SHALL open no other entry or content. ExOS SHALL match a request to the approver's projects without writing the project into the journal's metadata. A change of the policy SHALL count as a change of read grants.

If the active policy names no principal other than the requester as approver for the target, operation and project, ExOS SHALL NOT record an approval request. The write SHALL end at once as `not_submitted` with the reason `not_permitted`, and nothing that the submitter can read SHALL say that an approver is missing. ExOS SHALL record that cause in the journal for an operator reader. It SHALL decide this in the transaction that would record the request.

#### Scenario: Approver only in the policy

- **WHEN** the policy names a principal as approver for creates in one project, the host configuration does not name them, and creates wait in two projects
- **THEN** they see the request in their project on the feed and in the snapshot, open its preview and decide it
- **AND** they neither see nor open the other one, nor any other entry

#### Scenario: Nobody can approve

- **WHEN** an agent submits a permitted create, and the policy names as approver for it nobody, only the agent itself, or somebody whom only one of two active documents names
- **THEN** the write ends as `not_submitted` with the reason `not_permitted` without waiting for its deadline, and the journal has no approval request
- **AND** an operator reader finds the cause in the journal, and the agent finds it neither there nor in the status or the feed

#### Scenario: Approver withdrawn

- **WHEN** the policy stops naming an approver while a request waits and they are subscribed
- **THEN** they no longer receive the request or open its preview, and their decision gets `403 approval_refused`

### Requirement: Restarts while a write waits

A restart of the gateway SHALL NOT affect a waiting write. The gateway SHALL recover the request from the snapshot and the preview from the journal, without having stored either.

ExOS SHALL hold the input and plan of a waiting write only in memory. When ExOS starts, it SHALL end every governed write that had not been admitted as `not_submitted` with the reason `restarted`, before it serves a request, also if it was approved. It SHALL NOT submit such a write, and SHALL NOT ask for another approval by itself. It cannot match a request from before the restart to its approvers, so a first decision on one gets `403 approval_refused`.

A plan that the provider made before its own restart SHALL NOT be submitted. The write SHALL end as `not_submitted`.

#### Scenario: ExOS restarts while a create waits

- **WHEN** ExOS restarts while one create waits for its decision and another is approved and not yet admitted
- **THEN** both are `not_submitted` with the reason `restarted` once ExOS serves requests, and Incus received nothing
- **AND** a redelivery of either submission returns the ended execution, and a new submission waits for a new approval

#### Scenario: Provider restarts while a create waits

- **WHEN** the provider restarts while a create waits, and the owner then approves it
- **THEN** the decision is recorded, the write ends as `not_submitted`, and Incus received nothing

### Requirement: Durable receipt per governed write

Before HTTP 202, ExOS SHALL uniquely claim the execution by gateway, target generation and dispatch ID and bind the caller, original request digest and admission deadline. At admission, it SHALL atomically claim a separate receipt by execution ID and step ID, bind the plan digest and policy identity, record intent and consume any required approval. Only the winning claim SHALL submit. ExOS SHALL reconcile an unfinished receipt using evidence attributable to that dispatch, and SHALL NOT repeat a possible native submission.

ExOS SHALL retain unfinished or indeterminate executions, their receipts and reconciliation evidence until resolved and for at least the published reconciliation window thereafter. Expiring event cursors SHALL preserve authoritative status and audit history. Compaction at either hop SHALL preserve duplicate detection for used keys and dispatch IDs.

#### Scenario: Retention during an uncertain outcome

- **WHEN** an execution is indeterminate beyond the normal history window and the only instance found shares the planned name
- **THEN** its receipt and evidence remain available, the name alone cannot establish success, and redelivery causes no native submission
- **AND** after resolution and expiry of detailed records, reuse of the retired key cannot create a new execution

#### Scenario: Concurrent delivery

- **WHEN** two deliveries with the same dispatch ID arrive concurrently
- **THEN** both authorized deliveries reference one execution, at most one worker claims the step receipt, and Incus receives at most one create submission

#### Scenario: Conflicting reuse

- **WHEN** a dispatch ID already claimed for one request arrives with a different request digest
- **THEN** ExOS rejects the call and submits nothing

#### Scenario: A provider returns after ExOS stopped waiting

- **WHEN** an execution is `indeterminate` and its provider later has a receipt for exactly this step that says how the work ended
- **THEN** ExOS records the end once, as a correction that names the earlier outcome, and submits nothing
- **AND** a missing receipt, or one of another step, target, generation or native operation, leaves the execution `indeterminate`

#### Scenario: A receipt that does not name the known operation

- **WHEN** ExOS has recorded the native operation ID of an execution, and a receipt of this step says that the work ended but has no operation ID, a malformed one or another one
- **THEN** the execution stays `running` or `indeterminate`, the journal gets no entry, and ExOS keeps asking for the receipt
- **AND** a later receipt with the known ID ends the execution once, without a second submission

#### Scenario: Restart after native acceptance

- **WHEN** the host restarts after Incus accepted the create and before the gateway received a reply
- **THEN** redelivery returns the reconciled receipt and Incus receives no second create submission

#### Scenario: Audit commit failure

- **WHEN** the receipt, intent or approval consumption cannot be committed
- **THEN** no Incus mutation occurs and the agent receives a `not_submitted` outcome

### Requirement: Provider submission bound to admission

The provider SHALL accept a submission only from the authenticated ExOS dispatcher. The submission SHALL bind the committed execution and step receipt, provider and target binding, supported operation version, exact canonical plan and its digest, effective policy identity, and any admitted restricted settings. ExOS SHALL remain the sole authority for policy, approval consumption and execution history. The provider SHALL reject a mismatched or incompatible submission without native effects.

#### Scenario: Prepared plan presented to a different provider binding

- **WHEN** the dispatcher submits a prepared plan after its provider or target binding changed
- **THEN** the provider rejects the submission before calling Incus and ExOS requires a fresh admission before a new request can run

### Requirement: Provider receipt replay guard

The provider SHALL durably claim each admitted receipt before its first possible native submission and SHALL allow at most one native attempt for that receipt. Its local state SHALL be limited to deduplication and evidence needed for ExOS to reconcile the receipt. A matching repeat SHALL recover existing receipt evidence. A conflicting repeat or an unverified replay guard SHALL fail closed.

#### Scenario: Provider response lost after Incus accepts

- **WHEN** a provider timeout, disconnect or restart obscures whether Incus received a submission
- **THEN** ExOS recovers the original receipt through read-only observation and never repeats the possible mutation
- **AND** an attributable native operation reference or equivalent evidence can resolve the outcome. Without that evidence, ExOS records it as indeterminate

#### Scenario: Replay guard missing after provider replacement

- **WHEN** the provider cannot establish continuity of its replay guard after a restart, replacement or compaction
- **THEN** an earlier receipt cannot authorize a new native submission. ExOS keeps its prior history and reconciles unresolved work without replay

### Requirement: Governed outcome stages

Every governed response about recorded work SHALL identify the execution, stage, target, applicable enrollment generation, dispatch and correlation IDs. It SHALL include the policy identity and `plan_sha256` when known. The envelope SHALL support a governance-only result before a native outcome exists and preserve native fields when one exists.

ExOS SHALL use one list of stages in its database, on every route, in the feed and in `governance.stage`, for governed operations and those of ExOS core. A gateway SHALL pass a stage on unchanged.

| Stage | Meaning |
| --- | --- |
| `recorded` | ExOS recorded the request. Nobody has been asked for an approval and nothing was sent. |
| `awaiting_approval` | ExOS recorded an approval request and waits for the decision. Nothing was sent. |
| `running` | ExOS admitted the step and may have sent it. The native operation ID is included once known. |
| `succeeded` | Terminal. The work ended and did what was asked. |
| `failed` | Terminal. The work ended and did not do what was asked. |
| `not_submitted` | Terminal. The step never started and never will. A `reason` says why. |
| `denied` | Terminal. A read or an operation of ExOS core was refused. A governed write SHALL NOT have this stage. |
| `indeterminate` | The work may have taken effect and the outcome requires reconciliation. |

A governed write that ends without having been sent SHALL be `not_submitted`, with one of these reasons: `approval_denied`, `expired`, `not_permitted`, `plan_refused`, `provider_refused`, `provider_unavailable`, `limit_exceeded`, `refusal_limit` or `restarted`. `add-approved-normals` adds `capacity_exceeded`. `not_permitted` SHALL NOT say what was missing. ExOS SHALL give the `reason` beside the `stage` in the answers of `POST /executions` and `GET /executions/{id}`, in their steps, in the snapshot, in the `execution` event and in `governance`, whenever the stage is `not_submitted` and only then. It SHALL NOT give a more precise cause in anything that the submitter can read.

For a governed write `POST /executions` SHALL answer once the write waits for its approval or has ended. The status SHALL be `202` for every stage of a recorded write, also when the submission is repeated.

Entering and leaving `awaiting_approval` SHALL be transitions of the execution's lifecycle, each with its journal entry in the same transaction. The approval request SHALL be recorded in the transaction that enters it. A write that a normal approves, as `add-approved-normals` defines, does not wait and does not enter it. When a write ends while its request is still pending, the same transaction SHALL close the request, and a denial SHALL end the write in the transaction that records it.

#### Scenario: Create waits for its approval

- **WHEN** a permitted create has its plan and an approver has been asked
- **THEN** the submission's answer has the status `202`, and it, `GET /executions/{id}`, the feed and the snapshot show `awaiting_approval`
- **AND** the snapshot counts the execution as unfinished

#### Scenario: Submitter learns why a create ended

- **WHEN** one create was denied, one expired, one ended with a restart of ExOS, and one ended because nobody could approve it
- **THEN** the submitter reads `not_submitted` with the reasons `approval_denied`, `expired`, `restarted` and `not_permitted` from the status, the snapshot, the feed and a repeated submission, which answers `202`

#### Scenario: Bounded wait expires before admission

- **WHEN** the gateway returns before a recorded execution is admitted
- **THEN** it returns the execution ID and `recorded` or `awaiting_approval` so the caller can read its status

#### Scenario: Approval races the admission deadline

- **WHEN** the original signed admission deadline is reached before the step admission transaction commits
- **THEN** the step ends as `not_submitted` with the reason `expired`. Later approval or redelivery cannot extend the deadline or submit the plan
- **AND** expiry after successful admission does not cancel native work or change its recorded outcome

#### Scenario: Denial reported through Dex

- **WHEN** ExOS denies a forwarded create before native submission and Dex marks the executor error as dispatched
- **THEN** the error's `governance.stage` is `not_submitted` and identifies the target, policy identity and dispatch ID

#### Scenario: Native acceptance

- **WHEN** Incus accepts the create and the bounded wait ends before the operation finishes
- **THEN** the result reports `running` with the native operation ID

#### Scenario: Create that fails in Incus

- **WHEN** Incus accepted a create and its operation ends with an error
- **THEN** the stage is `failed`, and one that ends without an error is `succeeded`

#### Scenario: Reply lost after dispatch

- **WHEN** ExOS submitted the create and the provider result can no longer be confirmed
- **THEN** the outcome is `indeterminate` and correlated, and no layer automatically repeats the operation

### Requirement: Closed alternative write paths

Gateway-issued agent credentials SHALL require ExOS admission for every Incus mutation on a governed target. Mutations without a governed provider SHALL be unavailable to agents. Owner routes MUST NOT serve as fallback. On outage, switched surfaces SHALL refuse management with `exos_unavailable`, workloads SHALL keep running and recovery SHALL use the host runtime. After Macus stage 3 no path SHALL reach Incus around ExOS.

#### Scenario: Approved create starts a container

- **WHEN** the owner approves a create plan with `start: true` and the gateway loses the outcome after native submission
- **THEN** the gateway can recover the original execution and observe the running container after a successful create with exactly one native submission
- **AND** requests to exec, stop or delete with the same agent credentials are refused before native submission while only create is enabled

#### Scenario: Ungoverned update after a governed create

- **WHEN** an agent with governed credentials creates an instance and then calls `incus_instance_update` to set `security.privileged`
- **THEN** the update is refused before reaching Incus

#### Scenario: Native operator client and governed agent on the same appliance

- **WHEN** stage 3 routes native Incus and the owner inspects an instance using the Incus CLI through `incus.macus.internal`
- **THEN** `exos-incus-gateway` serves the request after ExOS admits and journals it, without creating a governed execution
- **AND** an agent assertion for that host is refused for lacking `incus.native` before reaching Incus

#### Scenario: Alternative entry points

- **WHEN** an agent that holds only governed credentials attempts a write through a native MCP operation, the native Incus API, an exec operation or Docker
- **THEN** the write either passes through the same ExOS decision or is denied before reaching Incus

#### Scenario: Guest service failure

- **WHEN** a bad release prevents ExOS from starting on a fully switched Macus appliance
- **THEN** native, Docker and governed requests are refused with `exos_unavailable` and no path reaches Incus around ExOS
- **AND** workloads keep running and the operator can recover through the host runtime using restart, root upgrade, rollback, backups or NixOS generation rollback
