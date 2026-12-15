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

The local cache cannot establish external continuity. Off-host custody, verified retention cuts, assigned approvers, sealed content and content grants remain open. No reader secret is provisioned here. The [post-quantum runtime upgrade](../adopt-post-quantum-crypto/tasks.md) provides native ML-KEM support. Journal sealing still requires its own implementation and verification. This change enables no new governed operation. Provider recovery, the Incus event follower, storage pressure, appliance and SD-card qualification need separate evidence.
