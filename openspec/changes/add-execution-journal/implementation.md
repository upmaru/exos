# Single-step journal

## Replay from genesis (1.2)

The [migration](../../../priv/repo/migrations/20261214193810_extend_journal.exs) extends the existing single-step intake. The `executions` row projects the execution, single step and receipt. Local destructive decisions use `capability_approvals`. Batch and provider operations will need their own transitions when they land.

A receipt's entry hashes the dispatch ID and request digest, and an approval request its original issue time, which can precede the writer's timestamp. An entry without them is refused. There is no upgrade for a database from before they were hashed.

[Replay](../../../lib/exos/journal/replay.ex) checks the full chain before startup reconciliation. A missing or conflicting projection fails closed. During recovery, isolate the service, preserve the database including its WAL and compare against any independently retained checkpoint first. With only the migrated repository and journal writer started, `ExOS.Journal.Replay.rebuild/0` rebuilds both projections in one transaction. It returns `{:ok, sequence}` after validation. It neither invokes handlers nor creates new admissions. A chain or projection failure requires trusted recovery. Never delete history or invent a dispatch ID to make recovery pass.

- [Replay tests](../../../test/exos/journal_replay_test.exs) cover missing and conflicting proof. [A rebuild test](../../../test/exos/lifecycle/rebuild_test.exs) restores a record in every state.
- [Execution tests](../../../test/exos/web/execution_controller_test.exs) recover a lost row and check lost receipts, expiry, attribution, retry and dispatch count. [Approval tests](../../../test/exos/approvals_test.exs) restore a consumed approval without authorizing another effect.
- [Journal tests](../../../test/exos/journal_test.exs) exercise update, delete, replacement and ignored writes. No metadata prefix is removed.

## Checkpoints and pages (3.1 and 5.1)

Provision a distinct ML-DSA-65 host key in Teals seed-form DER via `services.exos.checkpointKeyFile` or `EXOS_CHECKPOINT_KEY_FILE`. On NixOS, [ExOS can make it](../../../docs/gateway-access.md#provision-the-checkpoint-key) on the host. Keep the private file outside the Nix store. Pin its public key and host ID separately at the reader. Without a key the checkpoint route is unavailable. With a key, the signer issues every five minutes and on request, appending a maintenance event and caching the signed tip atomically.

Use admitted API version 1 requests. `GET /journal?after=0` scans at most 64 sequences, returns visible entries, an exclusive `after` cursor and `more`. [Journal reads](#journal-reads-51) describes who sees what. Only an operator on the host target can request `GET /journal/checkpoint`: one whom host configuration names, or whom the policy names for the host ID.

The signer verifies new entries after its prior signed tip in a deferred read transaction. It starts at genesis after restart. The writer rechecks the verified tip and up to 64 concurrent appends before committing. A larger backlog returns a retryable error. This bounds the writer work independently of the journal length. Stream joins and pages also use deferred snapshots so a concurrent commit cannot split a receipt from its history.

The signed bytes are `exos-journal-checkpoint/1`, a zero byte and canonical JSON of `host`, `sequence` and `entry_hash`. The signature is unpadded base64url. Pass exactly the intervening documents through the candidate sequence to [Checkpoint.advance/5](../../../lib/exos/journal/checkpoint.ex). Retain the last independent checkpoint on any error. Filtered pages can omit links. [Proof tests](../../../test/exos/checkpoint_test.exs) cover the cases listed under [tamper evidence](#tamper-evidence-31).

The local cache cannot establish external continuity. A gateway keeps its own checkpoint, and Macus does so in task 6.1. This change enables no new governed operation. Provider recovery, the Incus event follower, storage pressure, appliance and SD-card qualification need separate evidence.

## Tamper evidence (3.1)

[Checkpoint](../../../lib/exos/journal/checkpoint.ex) holds the checks a gateway makes. [Cut](../../../lib/exos/journal/cut.ex) removes a verified prefix on the host.

| Case | Result |
| --- | --- |
| Target, principal, gateway, execution or step link altered, each alone | `invalid_proof` for the reader. The host finds the entry, signs nothing and refuses to rebuild |
| A receipt that conflicts with its entries | No access through status or journal reads |
| Tip below the saved checkpoint | `rollback` |
| Another hash at the saved sequence, or a branch that does not contain it | `divergent_history` |
| Missing or reordered entries | `incomplete_proof` |
| Entries lost after the last saved checkpoint, before anyone saw them | Not detectable. The test shows a replacement passing |
| Sealed content removed | The chain and proofs still verify |

**Cuts.** `Cut.propose/3` picks the largest cut at or before a sequence and signs a manifest: canonical JSON of `host`, `sequence`, `entry_hash` and `snapshot_sha256` under the domain `exos-journal-retention/1`. A cut never separates linked entries and never covers an execution or local call that is unfinished or indeterminate, a usable approval, an admission whose request could still be delivered or executed, or an entry that still has sealed content.

A gateway passes the manifest, its own saved checkpoint and all entries since the last cut to `Checkpoint.verify_cut/6`. That refuses a cut above the saved checkpoint, another hash, or a digest that replaying those entries does not give. The gateway saves the manifest and then signs the same fields with its `gateway` and `key_id` under `exos-journal-retention-ack/1`.

`Cut.prune/4` requires that signature from a currently provisioned gateway key. It verifies the prefix again, then removes it in the transaction that appends the `entries_pruned` record. The manifest and acknowledgement stay in `journal_cuts`. Database triggers refuse to delete any entry that no recorded cut covers.

**Snapshot.** No execution or approval spans a cut, so the snapshot holds only what must outlive the entries: used dispatch IDs, refusal keys, reader key changes and the last entry of each [approved normal](../add-approved-normals/design.md#2-the-record) ([Marker](../../../lib/exos/journal/marker.ex)). A repeated dispatch gets `dispatch_conflict`. Startup and rebuild check the markers against the acknowledged digest and the chained record, and stop with `snapshot_mismatch` if they differ.

A reader whose checkpoint is older than a cut, and that did not accept its manifest, gets `incomplete_proof`. It must report unverifiable history.

`GET /journal` with a cursor below the cut starts at the cut and says so in `pruned_through`. An activity stream refuses such a cursor with `activity_gap` and the same `pruned_through`. If a cut overtakes a joined stream, it pushes that error and closes ([recovery](../../../docs/execution-intake.md#recover-from-a-gap)). A cut never splits an execution, so an `executions:{id}` stream has no gap.

[Checkpoint tests](../../../test/exos/checkpoint_test.exs), [cut tests](../../../test/exos/journal/cut_test.exs) and [execution tests](../../../test/exos/web/execution_controller_test.exs) cover all of this with fixtures.

**Open.** The design names no route for the manifest and its acknowledgement, so no gateway can take part yet and no entry is removed in production. One provisioned gateway is enough to acknowledge. Another gateway whose checkpoint is older then loses continuity. An execution that stays indeterminate blocks every cut after it, because no operation resolves one yet.

## Journal reads (5.1)

[Visibility](../../../lib/exos/journal/visibility.ex) decides who reads which entry and whose content. [Journal reads](../../../docs/execution-intake.md#read-the-journal) documents the routes, grants and errors.

- **Submitter.** Content of their own `request`, `execution_output` and `capability_outcome` entries needs no grant. An approved mutation's outcome names the approval, so the submitter's page leaves it out while its content stays readable.
- **Approver.** `approval_requested` now carries `resources_sha256`, an HMAC under the in-memory plan key, so that ExOS can match a request to an approver's binding without storing the resources. After a restart the key is new. Requests from before it can no longer be decided and are no longer shown. [`record-journal-namespaces`](../record-journal-namespaces/design.md#5-approvers-of-a-waiting-request) replaces this for governed writes.
- **Operator.** An operator on the host also gets entries without a target, such as a local call denied for an invalid identity. On a host with several targets, host configuration alone still needs a grant on each to assemble the complete chain view.
- **Operator reader for the host ID (5.5).** Whom the policy names for the host ID gets every entry and checkpoints, and no content through that name. [Policy route tests](../../../test/exos/web/policy_controller_test.exs) verify two checkpoints over several pages with entries of four kinds of target.

[Route tests](../../../test/exos/web/journal_controller_test.exs) open what a submitter, an operator and an approver receive with the reader key. Another agent with every scope, and then with a content grant too, gets the same 404 for each entry as for a missing one. The tests also read with grants or scopes missing and withdrawn, after removal, and with altered content or an altered entry.

One test runs a submission and both reads at debug level and searches the log, all database telemetry and ExOS's own events for the input and result. It also checks that feed events hold only `sequence`, `execution_id` and `stage`. Phoenix passes the connection, and so the request body, to handlers of its own telemetry events. The test requires that no handler but Phoenix's logger is attached.

## Retention (5.2)

[Retention](../../../lib/exos/journal/retention.ex) applies the limits every five minutes. [Journal storage](../../../docs/linux-bootstrap.md#journal-storage) describes them for operators.

- **Content** goes oldest first, in batches of at most 500 items with one reason each: `age`, `budget` or `space`. The entry that records a batch commits with it. A trigger refuses to delete content unless the latest entry covers it.
- **Open work** keeps its content and all content after it: a recorded or running execution, a local call without an outcome, or an approval that can still be used. A receipt that expired is closed first, so it does not hold content back.
- **Entries** go only through `Cut`, past the metadata age. That age is at least the reconciliation window, and content age is at most the metadata age. A cut never covers an entry that still has content. An unfinished or indeterminate execution keeps its entries at any age.

[Retention tests](../../../test/exos/journal/retention_test.exs) cover each reason and limit, the order, every kind of open work, the trigger, and a complete cut with a fixture gateway.

**Choices the design leaves open.** The reconciliation window is 30 days, the free space floor is 512 MiB, and the Raspberry Pi 4 budget is 256 MiB. ExOS has no owner-grant document yet, so only deployment configuration sets the limits.

## Fail closed (5.3)

**Unwritable journal.** Admission and submission answer `journal_unavailable`, create no receipt and start no handler. **Low storage.** [Storage](../../../lib/exos/journal/storage.ex) compares free space, including free pages inside the database, with the floor. Submissions, local calls and dry runs prune eligible content and then get `storage_low`. The [execution tests](../../../test/exos/web/execution_controller_test.exs) cover both. They make SQLite refuse every write instead of filling a real disk.

**Streamed output.** [Collector](../../../lib/exos/journal/collector.ex) moves output from a [producer](../../../lib/exos/journal/producer.ex) through the sealed [spool](../../../lib/exos/journal/spool.ex) into the journal.

| Step | Guarantee |
| --- | --- |
| Reserve | One full-size file per chunk and one for the end, written and flushed before the intent |
| Store | Sealed, flushed, renamed and the directory flushed before the producer may discard the chunk |
| Wait | If sealing or storing fails, nothing more is read from the producer |
| Import | Entry, content, projection and the unique key of execution, step, attempt and ordinal in one transaction |
| Clean up | A record goes after its import commits. The attempt goes after the producer was told |
| Start | The spool is imported before new work. Executions it still holds are not marked `indeterminate` |

The design says a gap blocks completion. The execution ends as `indeterminate`, never as a success, with an `output_gap` entry for each missing, damaged or conflicting ordinal.

Output sealed just before a key rotation is imported under its own key, because it cannot be sealed again. If that key was never journaled, its `reader_key` entry comes first.

[Collector tests](../../../test/exos/journal/collector_test.exs) restart the capability runtime during an outage and after import but before cleanup. The fixture producer forgets a chunk as soon as it is released. They check complete ordered output, one start of the operation, no plaintext in the spool files or entries, and gaps for missing, damaged and conflicting records. They also cover refused reservations, waiting producers, key rotation and producers that crash or disappear.

**Open.** No current operation streams output, so only fixtures use the collector. [Provider steps](../add-governed-incus-providers/design.md) have to call it. A handler's single result has no reservation. If its outcome cannot be written, the caller gets no result and the execution ends as `indeterminate`. The tests do not cut power. A filesystem that copies on write or compresses can still run out of space after a reservation.

## Sealed content (2.2)

A caller seals with [Content.seal/1](../../../lib/exos/journal/content.ex) before it enters the journal writer, then passes the result as `:content` to an append. The writer rechecks the reader key, journals a rotation if there is one, and stores the entry and its envelope in one transaction. `journal_contents` holds envelopes only. Triggers refuse updates, deletes, replacements and content that its entry does not name.

[Task 2.1](#recorded-actions-21) connects requests, responses and searches. [Task 5.1](#journal-reads-51) adds the content route and its grant. [Task 5.2](#retention-52) replaces the delete trigger with a journaled pruning path.

[Seal](../../../lib/exos/crypto/seal.ex) implements the sender's half of `exos-seal/1` and has no function that opens an envelope. [XWing](../../../lib/exos/crypto/xwing.ex) composes the encapsulation from OTP's `:crypto`, as [decided](../adopt-post-quantum-crypto/design.md) for X-Wing.

- [Seal tests](../../../test/exos/crypto/seal_test.exs) open a [shared vector](../../../test/fixtures/exos-seal-v1.json) sealed by Apple CryptoKit, and refuse another context, another key, changed bytes and classical, truncated or malformed recipients.
- [Journal tests](../../../test/exos/journal/content_test.exs) cover the chained digest, a searched copy of every table, a missing key, rotation, withdrawal, content sealed just before a rotation, rollback and the triggers.
- On 2026-12-22 the [CryptoKit program](../../../integration/seal_vectors.swift) on macOS 27 opened envelopes sealed by core, up to 128 KiB, and rejected them under another context. CI does not repeat this direction, because its macOS runner predates X-Wing in CryptoKit.
- The [NixOS service test](../../../nix/tests/service.nix) provisions a reader key and checks that the packaged release journals it.

## Recorded actions (2.1)

| Action | Entries with sealed content |
| --- | --- |
| `POST /executions` | `request` with the exact signed body, committed with the receipt. `capability_outcome` with the response |
| Local `dispatch` | `capability_intent` with the input. `capability_outcome` with the response |
| Local `dry_run` and `decide` | `approval_requested` and `approval_decided` with the preview |
| Denied dispatch | `capability_denied` with a local caller's input. A gateway's is in its `request` |
| `POST /catalog/search` | `search` with the query and returned operation IDs |
| Refusal by a context | `request` with the signed body up to 64 KiB, then `refusal` |

[Content.with_sealed/2](../../../lib/exos/journal/content.ex) seals before the writer and seals again if the key rotates first. The [dispatcher](../../../lib/exos/dispatcher.ex) releases a response only after its entry commits.

- [Entry tests](../../../test/exos/journal/entry_content_test.exs) open each kind with the reader key and compare it with what was sent and returned, including 40 KiB of output. They search a dump of every table for the input, the output, the nonce and the digest of each sealed plaintext other than the signed request. They cover a missing key, rotation before and after the handler runs, withdrawal during a read and a mutation, refused, ambiguous and oversized bodies, and a missing nonce, also for a dispatch that has a receipt.
- The [NixOS service test](../../../nix/tests/service.nix) checks the same for a signed inspection of the packaged release.

The command in these tests is a fixture with a command's shape. ExOS has no governed command until the provider work, so task 2.3 repeats the check on a real one.

**Open limits.**

- A routed provider request, such as an Incus or Docker API call, uses its native body, which has no place for a nonce. Its `routed_request` digest can still confirm a guess. Settle this with [routed workload providers](../add-routed-workload-providers/design.md) before those requests are recorded in full.
