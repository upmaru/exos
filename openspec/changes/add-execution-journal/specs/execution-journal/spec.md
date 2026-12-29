# Execution journal

## Purpose

Defines the append-only SQLite journal in which ExOS records every action on its host and every response it gave, how content is sealed, how ungoverned changes are captured, how tampering is detected, and how the journal is read, bounded and protected from failure.

## ADDED Requirements

### Requirement: Append-only SQLite journal

ExOS SHALL keep an append-only journal in a SQLite database in its protected state directory, accessed through an Ecto repository on the `ecto_sqlite3` adapter with schema managed by Ecto migrations. Each entry SHALL have a sequence, time, kind, target, principal and gateway where known, execution and step where applicable, metadata, an optional content reference and a chain hash. ExOS SHALL NOT update or delete an entry except to prune content or expired entries under retention. Each receipt SHALL bind its dispatch ID and request digest through hashed journal metadata. Execution, step, approval and receipt records SHALL be projections updated in the same transaction as the entry they derive from, and the target activity feed sequence SHALL be the journal sequence.

#### Scenario: Projections rebuilt from the journal

- **WHEN** the execution projections are dropped and ExOS replays the retained journal from genesis or its verified retention snapshot
- **THEN** every retained execution, step, approval and receipt is restored with the same state and expired dispatches still cannot be submitted again

#### Scenario: Receipt committed before submission

- **WHEN** ExOS admits a governed step
- **THEN** the admission entry is committed to the journal before the provider receives the submission

### Requirement: Every action and response recorded in full

ExOS SHALL journal every governed request, plan, policy decision, approval request and decision, admission, submission, stage change and result, every registered agent read with its response, except as stated below for reads through a provider, every catalog search with its query and returned operation IDs, every refusal, every policy, mode and provider change, and every journal maintenance event. Content SHALL include complete operation inputs, including environment values and stdin, and complete responses, including command output, file contents and error bodies, up to each operation's own bounds. ExOS SHALL release a response only after the entry that records it commits. For a read through a provider, ExOS SHALL keep the sealed input and, instead of the response, its size and a digest over the request's nonce and the response. For a request that a context refuses after admission, ExOS SHALL record the signed body up to 64 KiB. Metadata SHALL NOT include content.

#### Scenario: Command with output

- **WHEN** an agent runs a governed command that prints 40 KiB and exits with status 1
- **THEN** the journal holds the request with its argument vector, environment and stdin, and the result with the full 40 KiB of output and the exit status

#### Scenario: Agent read

- **WHEN** an agent reads a workspace file through a registered read operation of ExOS core
- **THEN** the journal holds the input and the complete response

#### Scenario: Agent read through a provider

- **WHEN** an agent reads an instance's configuration through a provider
- **THEN** the journal holds the sealed input and the size and digest of the response, but not the response

#### Scenario: Refused request

- **WHEN** policy refuses a request
- **THEN** the journal holds the request and a refusal entry naming the reason and the policy identity

#### Scenario: Catalog search

- **WHEN** a gateway searches the catalog
- **THEN** the journal holds the query and the returned operation IDs as sealed content, and ExOS answers only after that entry commits

#### Scenario: Reader key withdrawn while a handler runs

- **WHEN** the reader key is withdrawn before the response of a running operation is recorded
- **THEN** ExOS withholds the response, records that it was withheld, and reports a mutation as indeterminate

### Requirement: Limited content of requests without effect

ExOS SHALL limit the sealed content that one caller can leave in the journal through requests that changed nothing. These are requests that a context refused, and governed writes that ended as `not_submitted` or still wait. Reads that ran do not count. Everything stored for such a request SHALL count, including its plan and approval previews. This limits the 64 KiB rule for refused requests further.

The limit SHALL be 1 MiB for each gateway and principal over the last 24 hours, unless the deployment configuration sets another. ExOS SHALL count from the journal, in the transaction that appends the content, so that neither a restart nor concurrent requests exceed it.

- A refused request that does not fit SHALL be journaled without its body and marked `over_limit`. Its size and digest stay in `routed_request`.
- A governed write that does not fit SHALL be refused before an execution is recorded, with the retryable error `refusal_limit`. One whose plan or preview does not fit SHALL end as `not_submitted` with that reason.

Every refusal SHALL stay in the journal with its caller, time, reason and, if the request named a registered operation, that operation.

#### Scenario: Caller refused often

- **WHEN** one caller sends 5,000 requests of 64 KiB that are refused, after a governed create, on a host with a content budget of 256 MiB
- **THEN** the create's sealed request, plan, approval preview and result are still in the journal
- **AND** the journal holds 5,000 refusals, and those without a body are marked `over_limit`

#### Scenario: Writes that nobody approves

- **WHEN** a caller submits governed creates that are denied or expire until the limit is reached
- **THEN** ExOS refuses the next one with `refusal_limit`, records no execution and does not contact the provider
- **AND** it accepts creates again once enough of the content is older than 24 hours

#### Scenario: Another caller

- **WHEN** one caller has reached the limit
- **THEN** requests of other callers are handled and stored as before

### Requirement: Content sealed to the reader key

ExOS SHALL encrypt each entry's content to a reader public key that the gateway provisions, using a separate `exos-seal/1` envelope with a fresh X-Wing encapsulation per content item, so that ExOS cannot decrypt content after writing it. The seal context SHALL bind the host and a content ID that the entry's metadata names. The entry SHALL chain the digest of the envelope, and metadata SHALL carry the plaintext length and reader key ID. ExOS SHALL NOT store a digest that confirms a guess at sealed content. A gateway SHALL put a fresh `nonce` of at least 128 random bits in every execution and search body, so that the signed body digest cannot confirm a guess at the rest. ExOS SHALL store the nonce only in sealed content and SHALL refuse a submission or a search without a well-formed one. Approval plan digests SHALL be keyed with a secret that ExOS never stores. ExOS SHALL refuse a seed whose reader key is not a usable X-Wing public key. When no reader key is provisioned, ExOS SHALL refuse operations, dry runs and catalog searches. A reader key rotation SHALL be journaled, and earlier content SHALL stay sealed to its original key.

#### Scenario: Copied appliance disk

- **WHEN** someone copies the appliance disk and opens the journal database
- **THEN** they can read metadata and cannot read any command output or file contents

#### Scenario: No reader key

- **WHEN** a governed command is submitted on a host with no reader key provisioned
- **THEN** ExOS refuses it before recording a receipt and runs nothing
- **AND** the same dispatch is accepted once a reader key is provisioned

#### Scenario: Guessing short content

- **WHEN** someone with a copy of the database hashes likely values of a short result
- **THEN** no stored value confirms any guess

#### Scenario: Guessing part of a request

- **WHEN** someone with a copy of the database knows every field of a submission except a secret and the nonce
- **THEN** neither the stored request digest nor a plan digest confirms a guess at the secret

#### Scenario: Submission without a nonce

- **WHEN** a gateway sends a submission whose body has no `nonce`, or one shorter than 128 bits, for a new dispatch or one that has a receipt
- **THEN** ExOS refuses it, records no receipt and leaves an existing one as it was

#### Scenario: Envelope moved to another entry

- **WHEN** an envelope is presented as the content of a different entry or host
- **THEN** the reader cannot open it

#### Scenario: Key rotated while content is being recorded

- **WHEN** content is sealed to the old reader key and the key rotates before the entry is written
- **THEN** ExOS stores nothing, the content is sealed again to the new key, and the rotation precedes it in the journal

#### Scenario: Recovery without content

- **WHEN** ExOS reconciles an indeterminate step after a restart
- **THEN** it uses metadata only and never needs to decrypt content

### Requirement: Tamper evidence

Each entry's chain hash SHALL cover its sequence, time, kind, target, principal, gateway, metadata, content digest and previous hash. Metadata SHALL include the execution and step IDs where applicable and the reference, length and reader key ID of any sealed content. ExOS SHALL verify derived ownership and links against the hashed record before trusting them.

ExOS SHALL sign a checkpoint binding the host, latest sequence and chain hash with its identity key, periodically and on request. A gateway SHALL keep its verified checkpoint independently of ExOS and verify continuity through that checkpoint before replacing it. It SHALL report rollback, conflicting hashes or missing continuity evidence to the owner. The guarantee covers only history witnessed by a trusted reader. Pruning SHALL keep the chain verifiable.

#### Scenario: Attribution or execution link altered

- **WHEN** the target, principal, gateway, execution ID or step ID of a checkpointed entry changes
- **THEN** verification fails for each independent substitution, and a conflicting projection cannot grant access

#### Scenario: Rewritten entry

- **WHEN** an entry before the gateway's last checkpoint is changed in the database
- **THEN** the next verification fails and the owner is told the journal was altered

#### Scenario: Truncation inside witnessed history

- **WHEN** a gateway has saved checkpoint 110 and the host rolls back to sequence 100
- **THEN** the gateway reports rollback and retains checkpoint 110, even if the host later presents a replacement branch with a different hash at 110

#### Scenario: Unwitnessed suffix

- **WHEN** the last saved checkpoint is 100 and no trusted reader retained evidence of entries 101–110 before their removal
- **THEN** a valid continuation from 100 can pass verification and the gateway makes no claim to detect that loss

#### Scenario: Content pruned

- **WHEN** retention removes an entry's sealed content
- **THEN** the chain still verifies because the entry keeps its content digest

### Requirement: Ungoverned changes recorded

ExOS SHALL follow the Incus lifecycle and operation events for the governed projects with a read-only credential. It SHALL link events caused by its own submissions to their steps, and SHALL journal every other lifecycle event as an `ungoverned_change` with the action, entity, project and the requester Incus reports. A follower disconnection SHALL be journaled as a gap, and changes found by reading state after reconnecting SHALL be journaled as reconstructed.

#### Scenario: Operator uses the incus CLI

- **WHEN** the owner deletes an instance with the `incus` CLI through the gateway's native route
- **THEN** the journal holds an `ungoverned_change` naming the deletion, the instance and the requester

#### Scenario: Owner cleans up a stage 1 test container

- **WHEN** the follower has reconnected and the owner stops and deletes the test container through the existing Macus native gateway
- **THEN** the journal records each observed lifecycle change with the requester Incus reports, separately from the agent's governed create
- **AND** the follower SHALL NOT infer a routed request, a native response body or a governed execution from either event

#### Scenario: Governed create

- **WHEN** Incus reports the lifecycle event for an instance that a governed step created
- **THEN** ExOS links it to that step and does not record it as ungoverned

#### Scenario: Follower gap

- **WHEN** the event follower is disconnected for two minutes during which an instance is stopped
- **THEN** the journal holds a gap entry for those two minutes and a reconstructed entry for the stopped instance

### Requirement: Journal read routes and grants

ExOS SHALL serve journal metadata, sealed content and checkpoints on private routes under the visibility rules of the governed execution API: a submitter reads entries for their own executions, an assigned approver reads the approval request, and an operator read grant reads every entry on the target. Content SHALL require a `journal.content.read` grant, which a submitter holds for their own requests and results and which owner grants MAY give to the owner's principals. An approver whom the policy names SHALL need no such grant for the preview of a governed write while they can decide it. Agents SHALL NOT grant it. ExOS SHALL return content only sealed. Content SHALL NOT appear in feed events, logs or telemetry.

An operator reader whom the active policy names for the host ID SHALL be able to get a checkpoint and to read the metadata of every entry of the journal, whatever its target, under the signed scope `journal.read` with the host ID as the target. This name SHALL give no access to content. The right SHALL end when the policy no longer names the reader or is not in force. It SHALL NOT follow from a name for another target. When ExOS cannot read the policy, it SHALL refuse such a reader instead of leaving entries out.

#### Scenario: Owner reads an agent's output

- **WHEN** the owner, holding operator read and `journal.content.read`, opens a command result through a gateway that opens results for the owner
- **THEN** ExOS returns the sealed content, the gateway decrypts it, and the owner sees the full output

#### Scenario: Agent reads another agent's output

- **WHEN** an agent requests the content of another agent's result
- **THEN** ExOS refuses it and returns nothing

#### Scenario: Feed without content

- **WHEN** a command that printed a token finishes and the owner follows the activity feed
- **THEN** the feed event carries the exit status and byte counts and not the token

#### Scenario: Gateway verifies the whole journal

- **WHEN** a gateway reads as a principal whom the policy names for the host ID, and the journal has entries of two targets and entries without one
- **THEN** it gets a checkpoint and every entry up to it without a gap, the chain verifies, and the content of these entries is refused

#### Scenario: Reader named only for the target

- **WHEN** the policy names an operator reader for a target whose ID is not the host ID
- **THEN** the reader gets the entries of that target only, and a checkpoint is refused

#### Scenario: Name for the host ID withdrawn

- **WHEN** new owner grants no longer name the reader for the host ID
- **THEN** the next request for a page or a checkpoint is refused

### Requirement: Retention

Retention SHALL have a content budget, a content age limit and a metadata age limit, set in deployment configuration and narrowable by owner grants. Content SHALL be pruned oldest first before any metadata. Metadata SHALL NOT be pruned for unfinished or indeterminate executions or within the reconciliation window. Every pruning SHALL be journaled. Entry pruning SHALL remove only a contiguous eligible prefix after independent verification and durable acknowledgement of the cut hash and the projection snapshot digest. The host signature SHALL bind the snapshot digest to the host, cut sequence and cut hash. A local pruning record alone SHALL NOT establish continuity.

#### Scenario: Replaced retention snapshot

- **WHEN** a retained projection snapshot differs from the digest acknowledged by the gateway
- **THEN** ExOS refuses to rebuild from it and reports the integrity failure

#### Scenario: Content budget reached

- **WHEN** stored content exceeds the budget
- **THEN** ExOS removes the oldest content, keeps its metadata and journals the pruning

#### Scenario: Indeterminate execution past the age limit

- **WHEN** an indeterminate execution's entries pass the metadata age limit
- **THEN** ExOS keeps them until the execution is resolved and its reconciliation window has passed

### Requirement: Fail closed

If ExOS cannot append, it SHALL refuse new submissions with a retryable error and start no work. Before admission it SHALL reserve durable space for the operation's bounded output and require recovery of unacknowledged output across restart. The producer SHALL retain unacknowledged output until a sealed record is durable. If storage fails, ExOS SHALL pause collection at the producer before losing output. Retention SHALL NOT prune pending records.

The rules on reserving, retaining and recovering output SHALL NOT apply to a read through a provider, because its response is not kept. ExOS SHALL still commit the request before it asks the provider and the outcome before it releases the response. If the outcome cannot be committed, ExOS SHALL withhold the response, and the caller reads again. After a restart ExOS SHALL close such a read without its response and SHALL NOT report a gap for it.

On restart or journal recovery ExOS SHALL import pending records in order, atomically committing each entry, projection and unique import key. It SHALL remove each sealed record only after commit and SHALL NOT re-execute the operation. Missing or conflicting records SHALL prevent successful completion and trigger an operator-visible gap. When disk space is short, ExOS SHALL prune eligible content first and refuse new submissions if that is insufficient.

#### Scenario: Read through a provider during a journal outage

- **WHEN** a provider answers a read and the journal cannot store the outcome
- **THEN** ExOS withholds the response and writes no output to a spool
- **AND** after a restart the read ends without a response, and no gap is reported

#### Scenario: Restart during a journal outage

- **WHEN** an admitted command produces output while SQLite is unwritable and ExOS restarts before the database recovers
- **THEN** the complete output and final status are imported once in order after recovery, with no plaintext spool files or repeat execution

#### Scenario: Restart between import and cleanup

- **WHEN** ExOS crashes after committing a chunk but before removing its sealed record
- **THEN** the same import key and digest cause cleanup without another journal entry or projection update

#### Scenario: Database unavailable

- **WHEN** the journal database cannot be written
- **THEN** a new submission is refused with a retryable error and no step is admitted

#### Scenario: Disk nearly full

- **WHEN** free space falls below the configured floor and pruning content does not recover enough
- **THEN** ExOS refuses new submissions and reports the condition to the gateway
