# Design

## Context

[`add-governed-incus-providers`](../add-governed-incus-providers/design.md) states that the execution host's database is authoritative for governed requests, plans, approvals, step transitions, events, receipts and results, and it defines per-execution event sequences, a per-target activity feed and retention for reconciliation. The merged gateway API already records admissions and receipts in SQLite. This change extends that foundation to governed execution, recovery and changes made through the native `/1.0` path. [`add-governed-instance-access`](../add-governed-instance-access/design.md) keeps command output out of all records. The owner has decided that ExOS records every action and response in full, including output.

Incus publishes an event stream with `lifecycle`, `operation` and `logging` events. Lifecycle events name the action, the affected entity and a `requestor` with the user, protocol and address that made the request. `opsmaru-incus` already projects these events.

## Goals / Non-Goals

**Goals**

- One ordered, append-only record of every action on the host and every response ExOS gave, in SQLite.
- Complete inputs and outputs, readable by authorized humans and never by the host alone.
- Ungoverned changes recorded alongside governed work, with their requester.
- Detectable tampering and bounded storage.

**Non-Goals**

- Reconstructing native requests or responses from Incus events. The router records those exchanges separately once the corresponding route is enabled.
- Recording workload traffic, instance console sessions or anything inside instances that ExOS did not start.
- Recording gateway-side events, such as MCP sessions and agent sign-in, which belong to the gateway's own records.

## Decisions

### 1. One SQLite journal is the source of execution state

ExOS keeps a single SQLite database in its protected state directory, in WAL mode with full synchronous commits. ExOS uses the Phoenix default stack, so the database is an Ecto repository on the `ecto_sqlite3` adapter, the adapter `mix phx.new --database sqlite3` generates. Ecto migrations own the schema, and the repository starts under ExOS's own supervisor. A journal context serializes appends through one process, because SQLite allows one writer at a time. ExOS keeps entries immutable in `journal_entries` and removes only eligible prefixes under decision 7. Each entry has a sequence, a time, a kind, the target, the principal and gateway where known, the execution and step where applicable, a metadata document, an optional content reference and the chain hash of decision 4.

Execution, step, approval and receipt tables are projections that ExOS updates in the same transaction that appends the entry they derive from. The step receipt and admission of `add-governed-incus-providers` are therefore journal entries committed before submission, as that change already requires. The target activity feed is the visible subset of journal entries, and the feed sequence is the journal sequence. Replay rebuilds the projections from retained entries and a verified retention boundary. The existing `execution_recorded` event binds the execution and step IDs and request digest, but its dispatch ID lives only in the `executions` table. Before enabling rebuilds, include the dispatch ID in hashed metadata for new receipts. For existing receipts, append a one-time binding from each validated receipt to its original journal sequence and request digest. Refuse to rebuild on a missing or conflicting binding. This migration preserves existing hashes and cannot establish pre-migration integrity for a previously unprotected dispatch ID.

`ecto_sqlite3` reaches SQLite through `exqlite`, a NIF around the SQLite C library. That is the justified native dependency the architecture asks for: it is the Phoenix default for SQLite and widely used. The journal routes of decision 6 are Phoenix controllers in the same endpoint as the rest of the private API. Write throughput, crash recovery and database size are measured on the reference NixOS VM and on the Macus appliance (task 1.1). Measure SD card behaviour separately when hardware is available.

### 2. Journal every action and response

| Entry kind | Recorded when | Content |
| --- | --- | --- |
| `routed_request` | Gateway admission consumes the signed assertion | None. Record the verified request binding without credentials. For a [request to a provider that changes something](../add-routed-workload-providers/design.md#8-journaling-routed-traffic), the request target with its query |
| `routed_outcome`, `routed_stream` | A provider reports the end of a routed request, or the opening, the closing or a part of an upgraded connection | As [routed traffic](../add-routed-workload-providers/design.md#8-journaling-routed-traffic) says |
| `execution_recorded`, `execution_not_submitted` | Intake records a receipt or closes it at its original deadline | None. A receipt alone grants no provider authority |
| `request` | ExOS records an authenticated submission, a context refuses a request it had admitted, or a provider reports the body of a routed request | The exact signed body, with the complete operation input including environment values and stdin |
| `plan` | Preparation completes | Canonical plan |
| `decision` | Policy is evaluated | None. Metadata lists the matched grants and policy identity |
| `approval_requested`, `approval_decided` | An approval is requested or decided | Preview |
| `approval_expired` | An attempt observes that an approval expired | None |
| `admission`, `submission` | A step is admitted and sent to the provider | None |
| `stage` | A step changes stage | None. Metadata carries native operation IDs |
| `result` | A step finishes or becomes indeterminate | Complete response, including output, file contents and error bodies |
| `capability_intent` | A registered read or approved mutation is admitted | None for a gateway submission, whose `request` holds the input. The complete input for a trusted local caller |
| `capability_outcome` | That read or mutation ends | Complete response. None for a [read through a provider](../add-governed-incus-providers/design.md#9-read-instances-without-a-plan-or-receipt), whose size and keyed digest are in metadata. None when the handler returned only an error code, which metadata holds |
| `capability_denied` | A registered operation is refused before its handler runs | As for `capability_intent` |
| `search` | ExOS answers `POST /catalog/search` for a gateway | The query and the returned operation IDs |
| `refusal` | A request is refused, a kernel rule refuses a file access, or egress is refused | None. Metadata carries the reason |
| `policy` | The mode, baseline, owner grants or enrollment change | The policy document |
| `provider` | A provider is activated, withdrawn or replaced | None |
| `ungoverned_change` | Incus reports a lifecycle event that ExOS did not cause | The Incus event |
| `journal` | Retention prunes content, the follower or a provider has a gap, or a checkpoint is issued | None |

A registered read has no kind of its own. Its input must be durable before the handler runs, so it is recorded like a mutation: the input first, the response with the outcome. `plan`, `decision`, `admission`, `submission`, `stage`, `result`, `provider` and `ungoverned_change` belong to provider steps and arrive with `add-governed-incus-providers`.

**Record before release.** ExOS returns a response only after the entry holding it commits. If the reader key is withdrawn while a handler runs, the response is withheld. The outcome entry says `"withheld": "reader_key_unavailable"` and its code is `failed` for a read and `indeterminate` for a mutation, whose effect may have happened.

**Refused requests.** A context that refuses an admitted request journals the signed body as a `request` entry and then the `refusal` with its reason, in one transaction. No contract bounds such a body, so one over 64 KiB is left out and the refusal still recorded. The `routed_request` entry has its length.

**Limit for requests without effect.** Retention removes the oldest content first. About 4,000 refused bodies of 64 KiB fill the 256 MiB budget of a Raspberry Pi and push out the content of older writes. Creates that nobody approves do the same with their plans and previews. Each caller therefore has 1 MiB for such content over 24 hours. That is at most 30 MiB in the 30 days that content is kept. The caller is the signed gateway and principal, so an agent cannot get a second share by itself. The preview counts twice from the start, because the decision stores it again and must never fail for lack of room.

- *Rejected: keep only size and digest above a small limit.* With 4 KiB, a caller that is refused ten times a second still fills 256 MiB in about an hour and a half. It would also lose the larger bodies of a caller that is refused once.
- *Rejected: never keep a refused body.* The owner could not see what an agent tried.

**Choice for the owner.** Merging accepts it. The cost: once a caller has used its share, the journal shows that, when and why it was refused, but not the whole request, and it may have to wait up to a day before it can create again.

This does not limit the entries themselves. They are small and stay for a year, so a caller could still fill the disk with refusals over a long time. Then ExOS removes content for space and refuses new work. Slowing such a caller down is the gateway's part.

Content is bounded by the operations themselves. The exec composite caps output at 64 KiB per stream and stdin at 64 KiB, and file operations are bounded by their contracts. The journal adds no truncation of its own beyond those bounds. Metadata never includes content, so a log line, feed event or telemetry record built from metadata cannot leak it.

### 3. Seal content to the reader key

ExOS stores content separately from metadata, encrypted to a reader public key that the gateway provisions with the deployment configuration. Each content item is sealed in its own `exos-seal/1` envelope ([`adopt-post-quantum-crypto`](../adopt-post-quantum-crypto/design.md) decision 3): a fresh X-Wing encapsulation to the reader key derives a fresh AES-256-GCM key. ExOS can write content but cannot read it back after the write completes.

- **Context.** The seal context is `journal/<host ID>/<content ID>`, where the content ID is a UUIDv7 in the entry's metadata. An envelope therefore opens only as the content of the entry that names it.
- **Digest.** `content_sha256` is the SHA-256 of the envelope, not of the plaintext. A plaintext digest would let anyone holding a copy of the database confirm a guess at short content, such as a PIN or a one-word answer. A reader checks the envelope against the chain, and AES-GCM then authenticates the plaintext.
- **Request digest.** The signed assertion binds the SHA-256 of the body, and `routed_request` and `execution_recorded` keep it to match redeliveries and rebuild receipts. That is a digest of sealed plaintext, so it must cover something nobody can guess. Every `POST /executions` and `POST /catalog/search` body therefore carries a `nonce` of at least 128 random bits as unpadded base64url. ExOS stores the nonce only inside the sealed request and refuses a submission or a search without one. It cannot detect a predictable nonce, so generating it is the gateway's duty. A redelivery repeats the signed body, nonce included.
- **Plan digest.** `plan_sha256` is an HMAC-SHA-256 of the preview under a key that ExOS creates at start and never stores. A pending approval therefore lapses at a restart. Approvals live for at most five minutes, and a lapsed one has no effect. The same holds for the writes of `add-governed-incus-providers`: ExOS keeps their plans only in memory and ends each write that has not started when it starts again, so no plan has to survive a restart.
- **Metadata.** `content` holds the content ID, plaintext length and reader key ID. The length stays visible.
- **Reader key.** The seed's optional `reader` object is `{"alg": "X-Wing", "public_key": <unpadded base64url of 1,216 bytes>}`. Its key ID is the lowercase hex SHA-256 of the public key, so two keys can never share one. An unusable reader key invalidates the whole seed, like an unusable gateway key.

| Mode | Reader key held by |
| --- | --- |
| `baseline` on Macus | Macus, with the private key in [an owner-only file on the Mac](https://github.com/upmaru/macus/blob/ac2d7a1bec78b1199ec5bf393d5dc3425ffb8528/openspec/changes/route-workloads-through-exos/design.md#14-the-reader-key) |
| `enrolled` | The central authority's key service |
| `standalone` | A local operator key outside the ExOS service account |

A reader key rotation is a `policy` entry with the event `reader_key`, the new key ID and the previous one. A withdrawn key has only the previous one. ExOS writes it at start, on a seed reload and at the latest in the transaction that first stores content sealed to the new key. It refuses content sealed to a key that is no longer current, and the caller seals it again. Content already written stays sealed to its original key, and the gateway keeps retired private keys for as long as retention keeps the content. If no reader key is provisioned, ExOS refuses every operation, dry run and catalog search rather than recording it without content. It refuses a submission before its receipt, so the gateway can send the same dispatch again once a key exists. Recovery of an existing receipt and refusals need no key.

ExOS's own recovery never needs content. Reconciliation uses native operation IDs, digests and stages from metadata. A submitter who lost a reply reads the sealed result through the gateway like any other authorized reader.

**Why not encrypt with a key ExOS holds.** A key in the appliance protects only against a copied disk and not against a compromised ExOS, which would then disclose every past secret an agent printed. Sealing to an outside key limits a compromise to content written while it lasts.

### 4. Make the journal tamper-evident

Keep the existing `exos-journal/1` hash format. Hash the domain followed by a zero byte and the canonical JSON object with SHA-256. Include `sequence`, `recorded_at`, `kind`, `target`, `principal`, `gateway`, `metadata`, `content_sha256` and `previous_hash`, omitting absent optional fields. [`record-journal-namespaces`](../record-journal-namespaces/design.md) adds `namespace`, which is always there and is `null` for an entry that belongs to none. Put `execution_id` and `step_id` in the hashed metadata whenever applicable. Cover the content reference, length and reader key ID there too. Derive ownership, execution links and access checks from verified entries. Reject or rebuild any conflicting projection before using it.

Every few minutes and on request, the host signs its identity, sequence and chain hash with its identity key. The gateway keeps its last verified checkpoint off the host. It checks the host and signature, rejects a lower sequence or a different hash at the same sequence, and verifies the intervening links before advancing. A later signature alone cannot prove continuity. Verification requires an authorized complete chain view. A visibility-filtered feed cannot establish that proof. If evidence is missing, keep the previous checkpoint and report that continuity could not be verified.

A checkpoint at 100 protects the prefix through 100. If entries 101–110 disappear before any trusted reader saves evidence of them, a different valid continuation of 100 is indistinguishable from the original. A gateway that saved checkpoint 110 can detect rollback to 100 or a conflicting hash at 110.

Removing sealed bytes leaves their digest in the entry. Before removing an eligible contiguous prefix, choose a previously witnessed cut. The gateway verifies and durably acknowledges a host-signed retention manifest binding the host, cut sequence, cut hash and projection snapshot digest. Rebuild and check that snapshot by replay before acknowledging. Keep the snapshot and evidence outside the pruned range. The first retained entry must link to the cut hash. Verify the snapshot digest before rebuilding retained projections and compact dispatch markers. Commit the pruning record and deletion together. A reader without a verified bridge from its saved checkpoint must report unverifiable history instead of accepting a new root.

### 5. Record changes ExOS did not make

An Incus event follower in ExOS subscribes to lifecycle and operation events for the governed projects with a read-only Incus credential. When an event matches a native operation that ExOS submitted, ExOS links it to that step. Otherwise ExOS appends an `ungoverned_change` entry with the project as its `namespace`, the action, the entity, the requester user, protocol and address, and the event as content. The gateway's native route can attach the identity it authenticated to requests it forwards, so Incus reports it as the requester.

Incus doesn't replay events. If the follower disconnects, ExOS appends a `journal` entry for the gap with its start and end time. After reconnecting it reads current state for the governed projects and records the differences it can attribute as `ungoverned_change` entries marked as reconstructed.

### 6. Read through the existing visibility rules

| Private HTTP route | Contract |
| --- | --- |
| `GET /journal?after={sequence}` | Return journal entries the caller may read, metadata only, in sequence order. |
| `GET /journal/{sequence}/content` | Return the sealed content of one entry to a caller with a content-read grant for it. |
| `GET /journal/checkpoint` | Sign and return a checkpoint for an operator on the host. |

Metadata visibility follows `add-governed-incus-providers`: a submitter reads entries for their own executions, an assigned approver reads the approval request, and an operator read grant reads every entry on the target, including `ungoverned_change`, `policy` and `journal` entries. Content needs a separate `journal.content.read` grant, except for the preview of a governed write that an approver can decide now. A submitter holds it for their own requests and results by default. Owner grants can give it to the owner's principals, and agents can't give it to themselves or to each other. ExOS returns sealed bytes only. The gateway decrypts them after ExOS has authorized the read, and returns plaintext only to that caller.

**A reader for the host ID gets the whole chain.** A gateway that keeps checkpoints must read every entry, because a chain with gaps cannot be verified. So an operator reader whom the policy names for the host ID may get a checkpoint and read the metadata of every entry: those of every target and those that belong to none.

- Every document of the policy has to name the reader, like for any other right. The right ends when one of them stops, and while the policy is not in force.
- It adds no sealed content. Where the caller also has the content grant, that grant covers what it covered without this name.
- A reader named only for a target keeps that view. It gets no checkpoint and no entry without a target. If a target has the host's ID, the name covers both.
- If the policy cannot be read, ExOS answers a caller on the host ID with an error, also one whom host configuration names. A page with fewer entries would look like an altered chain.

*Rejected: the same view for an operator whom only host configuration names.* That would widen existing grants. The policy can name the same caller.

A gateway may open less than ExOS allows. Macus [opens only the preview of a request that waits for the owner's decision](https://github.com/upmaru/macus/blob/ac2d7a1bec78b1199ec5bf393d5dc3425ffb8528/openspec/changes/route-workloads-through-exos/design.md#15-opening-sealed-content). It does so on its server, for the owner's command line, and never for an agent or in its app. It does not sign `journal.content.read`. Opening inputs and results for the owner needs a later change in Macus.

### 7. Bound storage with retention

Retention is set in the deployment configuration and can be narrowed by owner grants. It has a content budget and an age limit for content, and an age limit for metadata. The defaults are 30 days or 1 GiB of content, whichever comes first, and 1 year of metadata, scaled down on a Raspberry Pi. Content is pruned oldest first before any metadata. Metadata is pruned only beyond its age limit and never for unfinished or indeterminate executions or within the reconciliation window of `add-governed-incus-providers`. Every pruning appends a `journal` entry. Preserve dispatch deduplication markers and the earliest refusal key for each gateway, assertion ID and code across the cut. If no eligible verified cut exists, keep the entries and apply backpressure.

### 8. Fail closed

When SQLite cannot append, refuse new submissions with a retryable error and start no work. Prune eligible content first when storage is low. Never reclaim uncommitted output. Report storage exhaustion to the gateway and owner.

A [read through a provider](../add-governed-incus-providers/design.md#9-read-instances-without-a-plan-or-receipt) has no output to keep, so this and the next paragraph do not apply to it. If its outcome cannot be committed, the response is withheld and the caller reads again.

Before admitting a step, reserve durable capacity for its bounded output, completion record and sealing overhead in a protected provider spool independent of the SQLite transaction. Require a producer that can keep unacknowledged output recoverable across restart or refuse the step. Seal each output chunk to the provisioned reader key before persisting it. Persist its execution ID, step ID, attempt ID, ordinal, reader key ID, digest and length with the sealed bytes. Flush the record and its directory entry before acknowledging it to the producer. Pause the producer if the spool cannot persist another record. An in-memory queue alone cannot satisfy this contract.

After restart, reconcile outstanding attempts and drain their records in ordinal order before accepting new work. Append the entry, update its projection and record the unique import key (execution, step, attempt, ordinal) in one SQLite transaction. Delete a spool record only after that commit. A repeated key with identical digest is already imported. A conflicting record, missing ordinal or unrecoverable producer state blocks completion and raises an operator-visible gap. Never rerun the operation to recover output. Publish completion only after the durable end record and all preceding output are committed.

## Risks / Trade-offs

- **The journal holds secrets.** Command output and environment values often contain tokens. Sealing to an outside key, content-read grants and retention limit the exposure, but an owner who can read the journal can read those secrets.
- **Storage on small hosts.** Full output for every command fills an SD card. Content budgets prune content first and keep metadata.
- **Observation and admission have different evidence.** Before native cutover the follower sees the Incus lifecycle event and reported requester only. It cannot reconstruct the native request or response. From stage 3 the router also journals the admitted native exchange under `add-routed-workload-providers`. Neither creates a governed execution. A follower gap can only be reconstructed from state.
- **`exqlite` is a NIF.** A crash in it takes down the BEAM. It is the Phoenix default and widely used. Pin its version and measure it on target hardware.
- **Losing the reader private key loses content.** Metadata and the chain stay intact. Macus keeps no second copy, so only a backup of the Mac can bring the key back.

## Migration Plan

1. Ship with `add-governed-incus-providers`, or before its governed operations are enabled, so that the execution records are journal projections from the start.
2. Enable content sealing on an isolated Macus appliance with a provisioned reader key, then enable the Incus event follower.
3. On rollback, keep the database and stop writing new entries. Projections stay readable, and the journal can be replayed by the next version.
