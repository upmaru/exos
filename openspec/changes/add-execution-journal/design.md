# Design

## Context

[`add-governed-incus-providers`](../add-governed-incus-providers/design.md) states that the execution host's database is authoritative for governed requests, plans, approvals, step transitions, events, receipts and results, and it defines per-execution event sequences, a per-target activity feed and retention for reconciliation. It doesn't name a store or keep one ordered record, and it can't see Incus changes that don't pass through ExOS, which operators make through the native `/1.0` path. [`add-governed-instance-access`](../add-governed-instance-access/design.md) keeps command output out of all records. The owner has decided that ExOS records every action and response in full, including output.

Incus publishes an event stream with `lifecycle`, `operation` and `logging` events. Lifecycle events name the action, the affected entity and a `requestor` with the user, protocol and address that made the request. `opsmaru-incus` already projects these events.

## Goals / Non-Goals

**Goals**

- One ordered, append-only record of every action on the host and every response ExOS gave, in SQLite.
- Complete inputs and outputs, readable by authorized humans and never by the host alone.
- Ungoverned changes recorded alongside governed work, with their requester.
- Detectable tampering and bounded storage.

**Non-Goals**

- Recording the full request and response of ungoverned native API calls. ExOS sees only what Incus reports about them.
- Recording workload traffic, instance console sessions or anything inside instances that ExOS did not start.
- Recording gateway-side events, such as MCP sessions and agent sign-in, which belong to the gateway's own records.

## Decisions

### 1. One SQLite journal is the source of execution state

ExOS keeps a single SQLite database in its protected state directory, in WAL mode with full synchronous commits. ExOS uses the Phoenix default stack, so the database is an Ecto repository on the `ecto_sqlite3` adapter, the adapter `mix phx.new --database sqlite3` generates. Ecto migrations own the schema, and the repository starts under ExOS's own supervisor. A journal context serializes appends through one process, because SQLite allows one writer at a time. The `journal_entries` table is append-only: ExOS never updates or deletes an entry, except to prune content under decision 6. Each entry has a sequence, a time, a kind, the target, the principal and gateway where known, the execution and step where applicable, a metadata document, an optional content reference and the chain hash of decision 4.

Execution, step, approval and receipt tables are projections that ExOS updates in the same transaction that appends the entry they derive from. The step receipt and admission of `add-governed-incus-providers` are therefore journal entries committed before submission, as that change already requires. The target activity feed is the visible subset of journal entries, and the feed sequence is the journal sequence. Dropping the projections and replaying the journal rebuilds them.

`ecto_sqlite3` reaches SQLite through `exqlite`, a NIF around the SQLite C library. That is the justified native dependency the architecture asks for: it is the Phoenix default for SQLite and widely used. The journal routes of decision 6 are Phoenix controllers in the same endpoint as the rest of the private API. Write throughput, crash recovery and database size are measured on a Raspberry Pi SD card and on the Macus appliance (task 1.1).

### 2. Journal every action and response

| Entry kind | Recorded when | Content |
| --- | --- | --- |
| `request` | ExOS records an authenticated submission | Complete operation input, including environment values and stdin |
| `plan` | Preparation completes | Canonical plan |
| `decision` | Policy is evaluated | None. Metadata lists the matched grants and policy identity |
| `approval_requested`, `approval_decided` | An approval is requested, decided or expires | Preview |
| `admission`, `submission` | A step is admitted and sent to the provider | None |
| `stage` | A step changes stage | None. Metadata carries native operation IDs |
| `result` | A step finishes or becomes indeterminate | Complete response, including output, file contents and error bodies |
| `read` | ExOS answers a registered agent read | Complete input and response |
| `search` | ExOS answers `POST /catalog/search` for a gateway | The query and the returned operation IDs |
| `refusal` | A request is refused, a kernel rule refuses a file access, or egress is refused | None. Metadata carries the reason |
| `policy` | The mode, baseline, owner grants or enrollment change | The policy document |
| `provider` | A provider is activated, withdrawn or replaced | None |
| `ungoverned_change` | Incus reports a lifecycle event that ExOS did not cause | The Incus event |
| `journal` | Retention prunes content, the follower has a gap, or a checkpoint is issued | None |

Content is bounded by the operations themselves. The exec composite caps output at 64 KiB per stream and stdin at 64 KiB, and file operations are bounded by their contracts. The journal adds no truncation of its own beyond those bounds. Metadata never includes content, so a log line, feed event or telemetry record built from metadata cannot leak it.

### 3. Seal content to the reader key

ExOS stores content separately from metadata, encrypted to a reader public key that the gateway provisions with the deployment configuration. Each content item is encrypted with a fresh symmetric key, which is then sealed to the reader key with an anonymous public-key box. ExOS can write content but cannot read it back after the write completes. The entry's metadata carries the content digest and length, so the chain covers content without exposing it.

| Mode | Reader key held by |
| --- | --- |
| `baseline` on Macus | Macus, with the private key in the owner's Keychain |
| `enrolled` | The central authority's key service |
| `standalone` | A local operator key outside the ExOS service account |

A reader key rotation is a `policy` entry. Content already written stays sealed to its original key, and the gateway keeps retired private keys for as long as retention keeps the content. If no reader key is provisioned, ExOS refuses governed operations that produce content rather than recording them without it.

ExOS's own recovery never needs content. Reconciliation uses native operation IDs, digests and stages from metadata. A submitter who lost a reply reads the sealed result through the gateway like any other authorized reader.

**Why not encrypt with a key ExOS holds.** A key in the appliance protects only against a copied disk and not against a compromised ExOS, which would then disclose every past secret an agent printed. Sealing to an outside key limits a compromise to content written while it lasts.

### 4. Make the journal tamper-evident

Each entry's chain hash covers its sequence, time, kind, metadata, content digest and the previous entry's chain hash. ExOS issues a checkpoint every few minutes and whenever a gateway asks: the latest sequence and chain hash, signed with the host's identity key. The gateway keeps the checkpoints it receives. When it later reads the journal or a new checkpoint, it verifies that the chain extends its last checkpoint. A rewritten, reordered or truncated journal fails that check, and the gateway reports it to the owner.

Pruning content under decision 6 removes the sealed bytes but keeps the digest in metadata, so the chain still verifies. Pruning whole entries leaves a `journal` entry that records the range removed and the chain hash at its end, so the remaining chain still links.

### 5. Record changes ExOS did not make

An Incus event follower in ExOS subscribes to lifecycle and operation events for the governed projects with a read-only Incus credential. When an event matches a native operation that ExOS submitted, ExOS links it to that step. Otherwise ExOS appends an `ungoverned_change` entry with the action, the entity, the project, the requester user, protocol and address, and the event as content. The gateway's native route can attach the identity it authenticated to requests it forwards, so Incus reports it as the requester.

Incus doesn't replay events. If the follower disconnects, ExOS appends a `journal` entry for the gap with its start and end time. After reconnecting it reads current state for the governed projects and records the differences it can attribute as `ungoverned_change` entries marked as reconstructed.

### 6. Read through the existing visibility rules

| Private HTTP route | Contract |
| --- | --- |
| `GET /journal?after={sequence}` | Return journal entries the caller may read, metadata only, in sequence order. |
| `GET /journal/{sequence}/content` | Return the sealed content of one entry to a caller with a content-read grant for it. |
| `GET /journal/checkpoint` | Return the latest signed checkpoint. |

Metadata visibility follows `add-governed-incus-providers`: a submitter reads entries for their own executions, an assigned approver reads the approval request, and an operator read grant reads every entry on the target, including `ungoverned_change`, `policy` and `journal` entries. Content needs a separate `journal.content.read` grant. A submitter holds it for their own requests and results by default. Owner grants can give it to the owner's principals, and agents can't give it to themselves or to each other. ExOS returns sealed bytes only. The gateway decrypts them after ExOS has authorized the read, and returns plaintext only to that caller.

### 7. Bound storage with retention

Retention is set in the deployment configuration and can be narrowed by owner grants. It has a content budget and an age limit for content, and an age limit for metadata. The defaults are 30 days or 1 GiB of content, whichever comes first, and 1 year of metadata, scaled down on a Raspberry Pi. Content is pruned oldest first before any metadata. Metadata is pruned only beyond its age limit and never for unfinished or indeterminate executions or within the reconciliation window of `add-governed-incus-providers`. Every pruning appends a `journal` entry.

### 8. Fail closed

If ExOS cannot append to the journal, it refuses new submissions with a retryable error and starts no work. Work already admitted continues, and its later entries are appended when the journal recovers. If the disk is short of space, ExOS prunes content under retention first. If that is not enough, it refuses new submissions and reports the condition to the gateway and the owner.

## Risks / Trade-offs

- **The journal holds secrets.** Command output and environment values often contain tokens. Sealing to an outside key, content-read grants and retention limit the exposure, but an owner who can read the journal can read those secrets.
- **Storage on small hosts.** Full output for every command fills an SD card. Content budgets prune content first and keep metadata.
- **Ungoverned changes are recorded as Incus describes them.** ExOS sees no request body and no response for native calls, and a follower gap can only be reconstructed from state.
- **`exqlite` is a NIF.** A crash in it takes down the BEAM. It is the Phoenix default and widely used. Pin its version and measure it on target hardware.
- **Losing the reader private key loses content.** Metadata and the chain stay intact. Macus should back the key up through the Keychain's own mechanisms.

## Migration Plan

1. Ship with `add-governed-incus-providers`, or before its governed operations are enabled, so that the execution records are journal projections from the start.
2. Enable content sealing on an isolated Macus appliance with a provisioned reader key, then enable the Incus event follower.
3. On rollback, keep the database and stop writing new entries. Projections stay readable, and the journal can be replayed by the next version.
