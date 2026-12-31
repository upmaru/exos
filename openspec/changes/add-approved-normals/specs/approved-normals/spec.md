# approved normals

## Purpose

Lets the owner of a host say what is normal for one agent in one namespace, so that a person is asked only about creates that go beyond it, and nothing beyond what the host can safely give is made.

## ADDED Requirements

### Requirement: Three results for a governed create

For a governed create that the active policy allows, ExOS SHALL come to one of three results at the initial check:

1. **Refused**, if it goes beyond what the host can safely give. ExOS SHALL ask nobody. The write SHALL end as `not_submitted` with the reason `capacity_exceeded`, which is added to the reasons of “Governed outcome stages”.
2. **Approved by the normal**, if the policy lets a normal approve, the create is inside the active normal of this agent, namespace, operation and target, and nothing of it always asks.
3. **Asked**, in every other case. The request SHALL wait for a person as “Plan-bound approvals” says.

A normal SHALL NOT allow anything that the policy does not allow. ExOS SHALL check capacity again at admission, even after approval. If the create no longer fits, it SHALL end as `not_submitted` with `capacity_exceeded` without asking again.

For either capacity refusal, ExOS SHALL record `capacity` in the operator-only `capability_denied` metadata. Its `correlation_id` identifies the execution. Each exceeded resource (`memory_bytes` or `disk_bytes`) SHALL name `requested` and `limit`. With a valid usage report and known reservations, it SHALL also name `used`, `reserved` and `left`, where `left` is `max(limit - used - reserved, 0)` before the request. Without that evidence ExOS SHALL omit those three fields. The agent's own journal, the response, the execution status and the feed SHALL give the reason without the refusal amounts.

#### Scenario: Inside the normal

- **WHEN** the policy lets normals approve, and an agent asks for a container within every limit of its normal
- **THEN** the create starts without a person, and the journal has its request, its approval and its admission

#### Scenario: Above the normal

- **WHEN** the same agent asks for a container with twice the memory of its normal, and the host has room
- **THEN** the owner is asked, and the preview names the memory with both amounts and nothing else as different

#### Scenario: Above the host

- **WHEN** the initial check shows that a create would bring the memory limits of all running agent instances above the host's maximum
- **THEN** it ends as `not_submitted` with `capacity_exceeded`, and nobody is asked

#### Scenario: Reservations leave less than the request needs

- **WHEN** a create requests 4 GiB of disk against a 10 GiB limit with 6 GiB used and 2 GiB reserved
- **THEN** the operator sees 4 GiB requested and 2 GiB left in the denial, and the agent sees only the reason

#### Scenario: The request alone exceeds the limit

- **WHEN** the usage report is missing and a create requests more than the host limit
- **THEN** the denial records the requested amount and limit and omits `left`

#### Scenario: Outside the policy

- **WHEN** a normal lists an image that the owner grants no longer list
- **THEN** a create with it is refused as before

### Requirement: Content of an approved normal

A normal SHALL be a list of explicit limits: the images, instance types, profiles, networks, config keys and device types of one instance, its most CPUs, memory and disk, and the most instances, CPUs, memory and disk of the whole namespace. It SHALL hold for one agent of one gateway, one operation, one target and one namespace, which the contract of the operation declares. For Incus the namespace is the project. It SHALL NOT list a restricted setting, a restricted device or a path of the host.

ExOS SHALL compare a create only with the active normal. It SHALL NOT use earlier approvals of any kind, a score or an average. Every part of a plan that the policy judges SHALL be compared.

For a create with complete plan, usage and baseline data, ExOS SHALL seal `comparison` alongside the provider's `preview` and bind both with `plan_sha256`. It SHALL NOT infer zero use or a match from a missing report.

#### Scenario: The comparison the owner saw

- **WHEN** the normal changes after ExOS seals the request
- **THEN** the original comparison still identifies the revision the owner saw, and replacing or removing that comparison invalidates the plan digest

#### Scenario: Many small steps

- **WHEN** the owner approves ten creates once, each a little larger than the one before
- **THEN** the normal is unchanged, and the next create of the size of the tenth asks again

#### Scenario: New version of an image

- **WHEN** an agent asks for a create from a version of an image that its normal does not list
- **THEN** the owner is asked, also if the normal lists an earlier version

### Requirement: Creates that always ask

ExOS SHALL ask a person, also inside the normal, for a create with a restricted setting or device, a privileged container, a path of the host, or a setting whose value the preview does not show. It SHALL also ask if the namespace has an instance without a fixed limit, or if the machine would have less memory or disk free than the host wants to keep, or cannot say how much is free. The preview SHALL name every reason.

#### Scenario: Restricted setting inside the normal

- **WHEN** a create fits every limit of the normal and has a restricted setting that the policy lists
- **THEN** the owner is asked

#### Scenario: Script that the owner cannot see

- **WHEN** a create inside the normal sets a key whose value the preview leaves out
- **THEN** the owner is asked, and the preview names the key

### Requirement: Setting a normal

Only a principal whom the active baseline names as owner SHALL be able to set, change or withdraw a normal, with a decision on a waiting request or directly. No operation SHALL let an agent do it. ExOS SHALL NOT change a normal because of an automatic approval or an approval that was given once.

A change SHALL name the revision that the owner saw. If another one is active, ExOS SHALL refuse it and change nothing. When an agent may no longer create in a namespace, ExOS SHALL withdraw its normal there in the transaction of the new policy.

A normal SHALL be stored in plain text, as a projection of journal entries that have its complete content and the principal who set it. An entry SHALL have the target and the namespace of the normal only in its own fields, and the rest in its metadata. Replay SHALL restore the whole normal from both. The digest of a normal SHALL cover the whole, with the target and the namespace. Its state SHALL change only through Eventful in the transaction of the entry.

#### Scenario: Agent tries to set a normal

- **WHEN** a request that is signed for an agent, or for an approver who is no owner, sets a normal
- **THEN** ExOS refuses it, and the active normal stays

#### Scenario: Access ends and comes back

- **WHEN** the owner takes a project away from an agent and gives it back later
- **THEN** the agent has no normal there, and its first create asks

#### Scenario: Journal replayed

- **WHEN** the table of normals is lost and ExOS replays the journal
- **THEN** each active normal is back with the same content, target, namespace, revision and digest

### Requirement: Decision with a new normal

The decision on a waiting create MAY have, with `approve`, a complete new normal in the field `normal`. ExOS SHALL record both in one transaction, or neither. It SHALL take the agent, the namespace, the operation and the target from the request. Without the field an approval SHALL count once and change no normal.

ExOS SHALL refuse the decision with `409 normal_not_possible` if the request has a setting that always asks or does not fit inside the new normal, and with `409 normal_changed` if the owner saw another revision. The request SHALL keep waiting in both cases.

#### Scenario: Approve once

- **WHEN** the owner approves a create above the normal without a new one
- **THEN** this create runs, and the next one like it asks again

#### Scenario: Approve and make it normal

- **WHEN** the owner approves a create together with a normal that covers it, and the policy lets normals approve
- **THEN** the next create like it starts without a question as long as the total allows it

#### Scenario: Normal changed in between

- **WHEN** the owner makes a normal smaller while a request waits, and then decides on that request with a normal that was based on the earlier one
- **THEN** ExOS answers `409 normal_changed`, and a decision without a normal still works

### Requirement: Approval given by a normal

ExOS SHALL record an approval by a normal with the principal `system:exos`, the mark that a normal gave it, and the revision and digest of that normal. It SHALL NOT name a person as approver. The request with its sealed preview, the approval and the admission SHALL be one transaction, and the write SHALL go from `recorded` to `running` without waiting. An operator reader SHALL see in the feed, the snapshot and the execution how each create was approved.

#### Scenario: Owner looks at what ran by itself

- **WHEN** an operator reader opens an execution that a normal approved
- **THEN** it names the normal's revision and no person, and its preview can be opened like any other

### Requirement: Total of a namespace under concurrent requests

ExOS SHALL compare the total with every instance in the namespace, whoever made it, stopped ones included. It SHALL take the use from the provider again before each admission, also after a person approved, and SHALL reserve the size of each admitted create until its end. The check and the reservation SHALL be one transaction. A request that waits SHALL reserve nothing. Without a fresh answer of the provider ExOS SHALL admit nothing.

#### Scenario: Last place

- **WHEN** two creates arrive at the same moment, and the total has room for one
- **THEN** one is approved by the normal, and the owner is asked about the other

#### Scenario: Instance of the owner

- **WHEN** the owner makes an instance in the project with an own client, and it takes the last place
- **THEN** the next create of the agent asks

#### Scenario: Room gone after the approval

- **WHEN** the owner approves a create, and the memory of the host was given to others in the meantime
- **THEN** the create ends as `not_submitted` with `capacity_exceeded`, and nothing is made
- **AND** nobody is asked again, and the operator sees the amounts from the admission check
