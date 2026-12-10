# Execution journal

## Purpose

Defines the append-only SQLite journal in which ExOS records every action on its host and every response it gave, how content is sealed, how ungoverned changes are captured, how tampering is detected, and how the journal is read, bounded and protected from failure.

## ADDED Requirements

### Requirement: Append-only SQLite journal

ExOS SHALL keep an append-only journal in a SQLite database in its protected state directory, accessed through an Ecto repository on the `ecto_sqlite3` adapter with schema managed by Ecto migrations. Each entry SHALL have a sequence, time, kind, target, principal and gateway where known, execution and step where applicable, metadata, an optional content reference and a chain hash. ExOS SHALL NOT update or delete an entry except to prune content or expired entries under retention. Execution, step, approval and receipt records SHALL be projections updated in the same transaction as the entry they derive from, and the target activity feed sequence SHALL be the journal sequence.

#### Scenario: Projections rebuilt from the journal

- **WHEN** the execution projections are dropped and ExOS replays the journal
- **THEN** every execution, step, approval and receipt is restored with the same states

#### Scenario: Receipt committed before submission

- **WHEN** ExOS admits a governed step
- **THEN** the admission entry is committed to the journal before the provider receives the submission

### Requirement: Every action and response recorded in full

ExOS SHALL journal every governed request, plan, policy decision, approval request and decision, admission, submission, stage change and result, every registered agent read with its response, every catalog search with its query and returned operation IDs, every refusal, every policy, mode and provider change, and every journal maintenance event. Content SHALL include complete operation inputs, including environment values and stdin, and complete responses, including command output, file contents and error bodies, up to each operation's own bounds. Metadata SHALL NOT include content.

#### Scenario: Command with output

- **WHEN** an agent runs a governed command that prints 40 KiB and exits with status 1
- **THEN** the journal holds the request with its argument vector, environment and stdin, and the result with the full 40 KiB of output and the exit status

#### Scenario: Agent read

- **WHEN** an agent reads an instance's configuration through a registered read operation
- **THEN** the journal holds the input and the complete response

#### Scenario: Refused request

- **WHEN** policy refuses a request
- **THEN** the journal holds the request and a refusal entry naming the reason and the policy identity

### Requirement: Content sealed to the reader key

ExOS SHALL encrypt each entry's content to a reader public key that the gateway provisions, using a fresh symmetric key per content item sealed with an anonymous public-key box, so that ExOS cannot decrypt content after writing it. Metadata SHALL carry the content digest and length. When no reader key is provisioned, ExOS SHALL refuse governed operations that produce content. A reader key rotation SHALL be journaled, and earlier content SHALL stay sealed to its original key.

#### Scenario: Copied appliance disk

- **WHEN** someone copies the appliance disk and opens the journal database
- **THEN** they can read metadata and cannot read any command output or file contents

#### Scenario: No reader key

- **WHEN** a governed command is submitted on a host with no reader key provisioned
- **THEN** ExOS refuses it before admission and runs nothing

#### Scenario: Recovery without content

- **WHEN** ExOS reconciles an indeterminate step after a restart
- **THEN** it uses metadata only and never needs to decrypt content

### Requirement: Tamper evidence

Each entry's chain hash SHALL cover its sequence, time, kind, metadata, content digest and the previous entry's chain hash. ExOS SHALL issue checkpoints of the latest sequence and chain hash, signed with the host's identity key, periodically and on request. A gateway SHALL verify that the journal extends its last checkpoint and SHALL report a failure to the owner. Pruning SHALL keep the chain verifiable.

#### Scenario: Rewritten entry

- **WHEN** an entry before the gateway's last checkpoint is changed in the database
- **THEN** the next verification fails and the owner is told the journal was altered

#### Scenario: Truncated journal

- **WHEN** entries after the gateway's last checkpoint are deleted and ExOS restarts
- **THEN** the new checkpoint does not extend the stored one and the gateway reports it

#### Scenario: Content pruned

- **WHEN** retention removes an entry's sealed content
- **THEN** the chain still verifies because the entry keeps its content digest

### Requirement: Ungoverned changes recorded

ExOS SHALL follow the Incus lifecycle and operation events for the governed projects with a read-only credential. It SHALL link events caused by its own submissions to their steps, and SHALL journal every other lifecycle event as an `ungoverned_change` with the action, entity, project and the requester Incus reports. A follower disconnection SHALL be journaled as a gap, and changes found by reading state after reconnecting SHALL be journaled as reconstructed.

#### Scenario: Operator uses the incus CLI

- **WHEN** the owner deletes an instance with the `incus` CLI through the gateway's native route
- **THEN** the journal holds an `ungoverned_change` naming the deletion, the instance and the requester

#### Scenario: Governed create

- **WHEN** Incus reports the lifecycle event for an instance that a governed step created
- **THEN** ExOS links it to that step and does not record it as ungoverned

#### Scenario: Follower gap

- **WHEN** the event follower is disconnected for two minutes during which an instance is stopped
- **THEN** the journal holds a gap entry for those two minutes and a reconstructed entry for the stopped instance

### Requirement: Journal read routes and grants

ExOS SHALL serve journal metadata, sealed content and checkpoints on private routes under the visibility rules of the governed execution API: a submitter reads entries for their own executions, an assigned approver reads the approval request, and an operator read grant reads every entry on the target. Content SHALL require a `journal.content.read` grant, which a submitter holds for their own requests and results and which owner grants MAY give to the owner's principals. Agents SHALL NOT grant it. ExOS SHALL return content only sealed. Content SHALL NOT appear in feed events, logs or telemetry.

#### Scenario: Owner reads an agent's output

- **WHEN** the owner, holding operator read and `journal.content.read`, opens a command result in the app
- **THEN** ExOS returns the sealed content, the gateway decrypts it, and the owner sees the full output

#### Scenario: Agent reads another agent's output

- **WHEN** an agent requests the content of another agent's result
- **THEN** ExOS refuses it and returns nothing

#### Scenario: Feed without content

- **WHEN** a command that printed a token finishes and the owner follows the activity feed
- **THEN** the feed event carries the exit status and byte counts and not the token

### Requirement: Retention

Retention SHALL have a content budget, a content age limit and a metadata age limit, set in deployment configuration and narrowable by owner grants. Content SHALL be pruned oldest first before any metadata. Metadata SHALL NOT be pruned for unfinished or indeterminate executions or within the reconciliation window. Every pruning SHALL be journaled.

#### Scenario: Content budget reached

- **WHEN** stored content exceeds the budget
- **THEN** ExOS removes the oldest content, keeps its metadata and journals the pruning

#### Scenario: Indeterminate execution past the age limit

- **WHEN** an indeterminate execution's entries pass the metadata age limit
- **THEN** ExOS keeps them until the execution is resolved and its reconciliation window has passed

### Requirement: Fail closed

If ExOS cannot append to the journal, it SHALL refuse new submissions with a retryable error and start no work, and SHALL append the later entries of already admitted work once the journal recovers. When disk space is short, ExOS SHALL prune content under retention first and SHALL refuse new submissions if that is insufficient.

#### Scenario: Database unavailable

- **WHEN** the journal database cannot be written
- **THEN** a new submission is refused with a retryable error and no step is admitted

#### Scenario: Disk nearly full

- **WHEN** free space falls below the configured floor and pruning content does not recover enough
- **THEN** ExOS refuses new submissions and reports the condition to the gateway
