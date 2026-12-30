# Spec Delta

## ADDED Requirements

### Requirement: Namespace declared by the contract

The contract of every operation SHALL say which field of its input is the namespace, or that it has none. The field SHALL be a string at the top level of the input and one of those that select a protected resource. A contract with the input `project` SHALL declare that field. The policy SHALL compare its `namespaces` with the value of the declared field, and the journal SHALL record the same value. A governed write SHALL have a namespace. ExOS SHALL refuse a contract that breaks one of these rules, and SHALL NOT guess the field from its name.

#### Scenario: Incus provider

- **WHEN** ExOS activates a provider whose create declares `project` as its namespace
- **THEN** the entries of a create in `web` have the namespace `web`

#### Scenario: Provider with another word

- **WHEN** the contract of another provider's read declares the field `site`
- **THEN** a grant allows the read only for the sites in its `namespaces`, and its entries have the value of `site` as their namespace, without a change in ExOS core

#### Scenario: Declaration that does not match

- **WHEN** a contract has the input `project` and declares another field
- **THEN** the provider does not become active

## MODIFIED Requirements

### Requirement: Approvers named by the policy

For governed writes the active policy alone SHALL name approvers. ExOS SHALL NOT need or use an approval entry in the host configuration for them. Operations of ExOS core SHALL keep that entry.

With the signed scope `approvals.decide`, an approver whom the policy names SHALL receive a pending request of another principal in the feed and the snapshot, and SHALL be able to read the sealed preview at its sequence without `journal.content.read`. This SHALL hold only while they can decide it, and SHALL open no other entry or content. ExOS SHALL match a request to the approver's `namespaces` by the target and the namespace of its journal entry, also after a restart. A change of the policy SHALL count as a change of read grants.

If the active policy names no principal other than the requester as approver for the target, operation and namespace, ExOS SHALL NOT record an approval request. The write SHALL end at once as `not_submitted` with the reason `not_permitted`, and nothing that the submitter can read SHALL say that an approver is missing. ExOS SHALL record that cause in the journal for an operator reader. It SHALL decide this in the transaction that would record the request.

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

ExOS SHALL hold the input and plan of a waiting write only in memory. When ExOS starts, it SHALL end every governed write that had not been admitted as `not_submitted` with the reason `restarted`, before it serves a request, also if it was approved. It SHALL NOT submit such a write, and SHALL NOT ask for another approval by itself. A first decision of a named approver on such a write SHALL get `409 approval_closed`.

A plan that the provider made before its own restart SHALL NOT be submitted. The write SHALL end as `not_submitted`.

#### Scenario: ExOS restarts while a create waits

- **WHEN** ExOS restarts while one create waits for its decision and another is approved and not yet admitted
- **THEN** both are `not_submitted` with the reason `restarted` once ExOS serves requests, and Incus received nothing
- **AND** a named approver who now decides on the first one gets `409 approval_closed`, and anybody else `403 approval_refused`
- **AND** a redelivery of either submission returns the ended execution, and a new submission waits for a new approval

#### Scenario: Provider restarts while a create waits

- **WHEN** the provider restarts while a create waits, and the owner then approves it
- **THEN** the decision is recorded, the write ends as `not_submitted`, and Incus received nothing
