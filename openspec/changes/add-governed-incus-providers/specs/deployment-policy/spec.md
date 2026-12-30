# Deployment policy

## Purpose

Defines how a deployment installs and activates policy for governed capabilities, including who can grant authority, what a revision means, and how hosts handle policy changes and outages.

## ADDED Requirements

### Requirement: Generic policy modes

ExOS SHALL select one policy mode, `baseline`, `enrolled` or `standalone`, from trusted deployment configuration. In `baseline` mode ExOS SHALL enforce the intersection of verified caller scopes, the installed baseline and the local owner grants. In `enrolled` mode ExOS SHALL enforce the intersection of verified caller scopes and the active policy from the configured central authority. In `standalone` mode ExOS SHALL accept operator-supplied policy through protected local configuration. Changing the mode SHALL discard the active policy, enrollment and pending approvals.

#### Scenario: Owner narrows the baseline

- **WHEN** the baseline permits two projects and the owner grant permits only one
- **THEN** the effective grant covers only the project permitted by both

#### Scenario: Owner grant exceeds the baseline

- **WHEN** an owner grant permits a project excluded by the baseline
- **THEN** ExOS refuses operations in that project without invoking the provider

#### Scenario: Agent submits its own policy

- **WHEN** an enrolled host has active central policy and an agent submits a different policy as operation input
- **THEN** the host continues to enforce the central policy and the agent cannot replace it

#### Scenario: Standalone policy

- **WHEN** a standalone operator configures local policy and a provider
- **THEN** ExOS applies the local policy without any central connection

#### Scenario: Mode change

- **WHEN** an operator reconfigures an enrolled host as standalone
- **THEN** the previous central policy, enrollment and pending approvals no longer authorize any operation

### Requirement: Policy belongs to the host

In `baseline` and `standalone` mode, unless trusted deployment configuration names a target, ExOS SHALL take the host ID of the loaded seed as the target of the policy. It SHALL accept only policy documents, and signed requests to read or change the policy, that name this target. The grants in a document MAY name other targets. A stored policy SHALL count only while the loaded seed names its host. While there is no usable seed, ExOS SHALL refuse governed operations and keep the stored policy. When the seed names another host, ExOS SHALL end the policy of the earlier host with its approvals, and SHALL NOT revive it when the seed names that host again.

#### Scenario: Hosts that share an image

- **WHEN** two hosts run the same image with the same policy settings and have seeds with different host IDs
- **THEN** each accepts only a baseline that names its own host ID

#### Scenario: Agents use another target

- **WHEN** the host ID is `mac-1`, the grants name the target `vz-1`, and the seed lists both as targets
- **THEN** the owner reads and changes the policy with requests for `mac-1`, and agents work on `vz-1`

#### Scenario: Seed lost during use

- **WHEN** the seed becomes unusable while an operator whom the policy names follows events, or while an approver's decision is under way
- **THEN** the event stream skips none of them, and the decision can be repeated and does not end the write

#### Scenario: Seed changes during an activation

- **WHEN** the seed becomes unusable or names another host before the activation of a policy document has committed
- **THEN** ExOS stores nothing of the document and answers with an error

#### Scenario: Damaged seed

- **WHEN** a damaged seed is loaded and later replaced by one that names the same host
- **THEN** ExOS refuses every governed operation in between, and the stored policy is in force again afterwards without a new activation

#### Scenario: Another host ID

- **WHEN** the seed names another host than the one that the stored policy is for
- **THEN** the stored policy and its approvals no longer authorize any operation, and the host has no policy until its own is activated

### Requirement: Allowlist policy content

Policy SHALL grant principals, targets, operations, namespaces, image identities, image remotes, profiles, networks, instance types, config keys, device types and resource limits by explicit listing. ExOS SHALL deny anything a grant does not list. For the Incus provider, a namespace SHALL be an Incus project. Settings the provider classifies as restricted SHALL additionally require a valid approval.

#### Scenario: Unlisted config key

- **WHEN** a grant lists no `security.nesting` key and a request sets it
- **THEN** ExOS refuses the request before provider submission

#### Scenario: Restricted input admitted through the shared handler

- **WHEN** a governed provider invokes the handler’s restricted-input check
- **THEN** only the settings explicitly granted in the admitted plan and covered by its verified approval may pass

#### Scenario: Host-path disk excluded by policy

- **WHEN** a create attaches a disk sourced from a host path outside the grant, directly or through a profile
- **THEN** ExOS denies the prepared plan and sends no native write

#### Scenario: Restricted setting without approval

- **WHEN** a grant lists `security.privileged` and a request sets it without a valid approval
- **THEN** ExOS returns an approval requirement and submits nothing

### Requirement: Agents that the owner names later

A grant in a `baseline` document MAY name, in `new_principals`, a gateway and a principal prefix that ends in a colon, such as `macus` and `agent:`. The designated owner MAY then name principals of that gateway with that prefix in owner grants, exactly and one by one. Such an owner grant SHALL stay within the operations, namespaces, limits and all other fields of that one baseline grant. The field SHALL grant nothing by itself.

ExOS SHALL check that the call comes from the named gateway. It SHALL refuse the field in every other document kind, and a baseline whose prefix matches one of its owners, approvers or operator readers or a principal of ExOS itself. Owner grants SHALL name approvers and operator readers only from those that the baseline lists exactly.

#### Scenario: Owner names a new agent

- **WHEN** the baseline has a grant for new principals of `macus` with the prefix `agent:`, and the owner submits a grant within it for `agent:new`
- **THEN** ExOS activates it without a new baseline, and `agent:new` can do what both documents allow

#### Scenario: Agent that the owner did not name

- **WHEN** `agent:other` calls through the same gateway and no owner grant names it
- **THEN** ExOS shows it no governed operation and refuses its calls

#### Scenario: More than the baseline allows

- **WHEN** the owner grants `agent:new` a namespace, operation or limit beyond that baseline grant
- **THEN** ExOS refuses the whole document and names the entry

#### Scenario: Prefix in owner grants

- **WHEN** owner grants contain `new_principals`, or name `agent:` or `agent:*` as a principal
- **THEN** ExOS refuses the document

#### Scenario: Agent as approver

- **WHEN** the owner names `agent:new` as an approver or operator reader
- **THEN** ExOS refuses the document

#### Scenario: Same name behind another gateway

- **WHEN** `agent:new` calls through a gateway that the baseline grant does not name
- **THEN** ExOS refuses the call

### Requirement: Owner grants through the gateway

In `baseline` mode ExOS SHALL accept a replacement owner-grant document only through the private API at `PUT /policy/owner-grants`, from a gateway-signed assertion whose principal the active baseline designates as an owner under `gateway-assertions`. The verified document body SHALL include the revision. ExOS SHALL refuse a document that grants authority the active baseline excludes, identifying the offending entries, and SHALL activate a valid document atomically under the revision rules. Owner grants MAY name approvers and target-scoped operator readers. ExOS SHALL report the active policy identity, baseline and owner grants at `GET /policy` to callers permitted to read them, including grants a later baseline no longer permits. In `enrolled` and `standalone` modes ExOS SHALL refuse the route.

#### Scenario: Owner narrows a grant

- **WHEN** a designated owner submits a higher owner-grant revision that withdraws `incus_instance_create` from one project
- **THEN** ExOS activates it, later decisions record the new owner-grant revision and effective digest, and a create in that project is refused

#### Scenario: Owner grant outside the baseline

- **WHEN** a designated owner submits a document granting `incus_instance_delete` that the baseline excludes
- **THEN** ExOS refuses the whole document, names the excluded grant and keeps the previous owner grants active

#### Scenario: Caller is not a designated owner

- **WHEN** an agent credential or another principal not designated by the baseline submits owner grants
- **THEN** ExOS refuses the request and the active policy is unchanged

#### Scenario: Baseline narrows after owner grants

- **WHEN** a new baseline revision excludes a project that the stored owner grants permit
- **THEN** ExOS refuses operations in that project and `GET /policy` reports the owner grant as no longer permitted by the baseline

#### Scenario: Owner names an approver

- **WHEN** the owner grants list a principal as approver for creates in one project
- **THEN** that principal can decide approval requests for creates in that project and no other

#### Scenario: Enrolled host

- **WHEN** a caller submits owner grants to a host in `enrolled` mode
- **THEN** ExOS refuses the route and continues to enforce the central policy

### Requirement: Verified policy activation

ExOS SHALL validate the issuer, target, applicable enrollment generation, revision, digest and validity of each policy before activation. Only the trusted administrative path SHALL activate policy. Activation SHALL be atomic. For a given issuer and target generation, ExOS SHALL activate a higher revision, treat the same revision with the same digest as an idempotent reinstall, and reject the same revision with a different digest and any older revision.

#### Scenario: Invalid replacement policy

- **WHEN** a host receives a malformed, wrong-target, wrong-generation, untrusted or older policy
- **THEN** it rejects the replacement and keeps the previous policy only while it remains valid

#### Scenario: Field that the format does not have

- **WHEN** a grant or an approver entry has the field `projects`, alone or beside `namespaces`
- **THEN** ExOS refuses the whole document as malformed, and the active policy stays

#### Scenario: Same revision reinstalled

- **WHEN** a host receives its active revision again with the same digest
- **THEN** activation succeeds without changing the effective policy identity

#### Scenario: Same revision with different contents

- **WHEN** a host receives its active revision number with a different digest
- **THEN** it rejects the policy and keeps the active one

#### Scenario: Revocation after discovery

- **WHEN** a new policy revokes an agent's grant after discovery and before execution admission
- **THEN** ExOS checks the new revision and denies execution before any provider effect

### Requirement: Effective policy identity

ExOS SHALL record with each governed decision the identity of the policy that governed it. In `baseline` mode the identity SHALL include the baseline revision, the owner-grant revision and the effective policy digest. In other modes it SHALL include the issuer, revision and digest. An admission SHALL be decided under the policy active when its final check starts, and its audit SHALL record that identity even if a newer policy activates before it completes.

#### Scenario: Owner withdraws a grant before admission

- **WHEN** an owner withdraws a grant after an approval is issued and before admission while the baseline revision stays fixed
- **THEN** admission is denied and the audit records the unchanged baseline revision with the new owner-grant revision

#### Scenario: Policy activates during execution

- **WHEN** a new policy activates after an admission has passed its final check
- **THEN** the admitted call completes and its audit records the earlier policy identity

### Requirement: Bounded use of disconnected policy

An enrolled host SHALL enforce the authenticated expiry of its last verified policy, including after restart. It SHALL persist a time high-water mark with that policy and treat the policy as unusable when the clock moves behind it. After restart, disconnected use SHALL require continuity evidence outside the restorable disk for the current generation and policy revision. Hosts without this evidence SHALL refresh online before admitting governed work. A host that loses its protected policy storage SHALL hold no policy or enrollment until it re-enrolls with a new enrollment generation.

#### Scenario: Host restarts while disconnected

- **WHEN** a host restarts while disconnected from its central authority and its last verified policy remains valid and the host verifies its revision and generation against an independent rollback-resistant record
- **THEN** reachable, otherwise authorized calls can use that policy until expiry

#### Scenario: Policy expires during disconnection

- **WHEN** the last verified policy expires and the host cannot refresh it
- **THEN** a governed write is refused before provider dispatch

#### Scenario: Clock moves backwards

- **WHEN** the host clock reports a time earlier than the persisted high-water mark
- **THEN** governed operations are refused until the host refreshes its policy

#### Scenario: Protected storage restored from an older copy

- **WHEN** a host loses its protected storage and starts with an older copy or none
- **THEN** it refuses governed operations until it re-enrolls under a new generation, and older revisions issued for the previous generation are rejected

### Requirement: Missing policy withdraws governed operations

ExOS SHALL hide governed operations from discovery and refuse governed reads and writes while no valid policy is active. Core capabilities that do not depend on a governed provider SHALL remain available.

#### Scenario: No valid policy

- **WHEN** an agent searches and then executes a governed operation on a host with no valid policy
- **THEN** search omits the operation, execution is refused without provider contact, and a core host read still succeeds
