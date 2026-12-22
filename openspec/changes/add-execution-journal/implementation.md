# Single-step journal

## Replay from genesis (1.2)

The [migration](../../../priv/repo/migrations/20261214193810_extend_journal.exs) extends the existing single-step intake. The `executions` row projects the execution, single step and receipt. Read-only `execution_steps` and `execution_receipts` views expose the two shapes without separate writes. Local destructive decisions use `capability_approvals`. Batch and provider operations will need their own transitions when they land.

A new receipt hashes the dispatch ID and request digest. For earlier receipts the upgrade validates the admission, request digest, attribution and projected state, appending a `receipt_bound` entry with the original sequence. Approval requests also need their original issue time, which can precede the writer's timestamp. The upgrade binds that value in `approval_bound`. Validation and both bindings share the migration transaction. A binding cannot prove the integrity of a previously unhashed value before migration.

[Replay](../../../lib/exos/journal/replay.ex) checks the full chain before startup reconciliation. A missing or conflicting projection fails closed. During recovery, isolate the service, preserve the database including its WAL and compare against any independently retained checkpoint first. With only the migrated repository and journal writer started, `ExOS.Journal.Replay.rebuild/0` rebuilds both projections in one transaction. It returns `{:ok, sequence}` after validation. It neither invokes handlers nor creates new admissions. A chain or binding failure requires trusted recovery. Never delete history or invent a dispatch ID to make recovery pass.

- [Upgrade and replay tests](../../../test/exos/journal_replay_test.exs) cover old bindings, mismatches, idempotence, missing proof and transaction rollback. A separate SQLite upgrade from migration 20261214184203 with a two-entry legacy fixture verified through sequence 3 after restart.
- [Execution tests](../../../test/exos/web/execution_controller_test.exs) recover both views and check lost receipts, expiry, attribution, retry and dispatch count. [Approval tests](../../../test/exos/approvals_test.exs) restore a consumed approval without authorizing another effect.
- [Journal tests](../../../test/exos/journal_test.exs) exercise update, delete, replacement and ignored writes. No metadata prefix is removed.

## Checkpoints and reads (partial 3.1 and 5.1)

Provision a distinct ML-DSA-65 host key in Teals seed-form DER via `services.exos.checkpointKeyFile` or `EXOS_CHECKPOINT_KEY_FILE`. Keep the private file outside the Nix store. Pin its public key and host ID separately at the reader. Without a key the checkpoint route is unavailable. With a key, the signer issues every five minutes and on request, appending a maintenance event and caching the signed tip atomically.

Use admitted API version 1 requests. `GET /journal?after=0` scans at most 64 sequences, returns visible entries, an exclusive `after` cursor and `more`. The current submitter grant is `executions.read` with host `read_own`. An operator needs both the `journal.read` scope and a target-specific audit grant. Only the operator on the host target can request `GET /journal/checkpoint`.

The signer verifies new entries after its prior signed tip in a deferred read transaction. It starts at genesis after restart. The writer rechecks the verified tip and up to 64 concurrent appends before committing. A larger backlog returns a retryable error. This bounds the writer work independently of the journal length. Stream joins and pages also use deferred snapshots so a concurrent commit cannot split a receipt from its history.

The signed bytes are `exos-journal-checkpoint/1`, a zero byte and canonical JSON of `host`, `sequence` and `entry_hash`. The signature is unpadded base64url. Pass exactly the intervening documents through the candidate sequence to [Checkpoint.advance/5](../../../lib/exos/journal/checkpoint.ex). Retain the last independent checkpoint on any error. Filtered pages can omit links. [Proof tests](../../../test/exos/checkpoint_test.exs) cover attribution, rollback, divergent branches, missing or reordered links and undetectable replacement of an unwitnessed suffix.

The local cache cannot establish external continuity. Off-host custody, verified retention cuts, assigned approvers and content grants remain open. This change enables no new governed operation. Provider recovery, the Incus event follower, storage pressure, appliance and SD-card qualification need separate evidence.

## Sealed content (2.2)

A caller seals with [Content.seal/1](../../../lib/exos/journal/content.ex) before it enters the journal writer, then passes the result as `:content` to an append. The writer rechecks the reader key, journals a rotation if there is one, and stores the entry and its envelope in one transaction. `journal_contents` holds envelopes only. Triggers refuse updates, deletes, replacements and content that its entry does not name.

[Task 2.1](#recorded-actions-21) connects requests, responses and searches. Task 5.1 adds the content route and its grant, and task 5.2 replaces the delete trigger with a journaled pruning path.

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

- [Entry tests](../../../test/exos/journal/entry_content_test.exs) open each kind with the reader key and compare it with what was sent and returned, including 40 KiB of output. They search a dump of every table for the input, the output, the nonce and the digest of each sealed plaintext other than the signed request. They cover a missing key, rotation before and after the handler runs, withdrawal during a read and a mutation, refused, ambiguous and oversized bodies, and a receipt from before nonces.
- The [NixOS service test](../../../nix/tests/service.nix) checks the same for a signed inspection of the packaged release.

The command in these tests is a fixture with a command's shape. ExOS has no governed command until the provider work, so task 2.3 repeats the check on a real one.

**Open limits.**

- Digests in history from before this change stay as they were. The journal is append-only.
- A routed provider request, such as an Incus or Docker API call, uses its native body, which has no place for a nonce. Its `routed_request` digest can still confirm a guess. Settle this with [routed workload providers](../add-routed-workload-providers/design.md) before those requests are recorded in full.
- Retention (5.2) does not exist yet, so sealed content only grows.
