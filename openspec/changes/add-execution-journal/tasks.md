# Tasks

Build with or before the governed operations of `add-governed-incus-providers`, so execution records are journal projections from the start. Record hardware evidence separately from fixture results.

## 1. Storage

- [ ] 1.1 Qualify the existing supervised Ecto repository on `ecto_sqlite3` and its migrations. Measure append throughput with full synchronous commits, crash recovery after power loss and database growth on the reference NixOS VM and on the Macus appliance. Defer SD card measurements to Raspberry Pi qualification.
- [x] 1.2 Extend the append-only journal and the execution, step, approval and receipt projections, updated in one transaction per entry. Journal the dispatch binding for new and existing receipts without rewriting prior entries. Verify replay from genesis or a verified retention snapshot rebuilds identical projections and that no code path updates or deletes entries outside retention.

See [single-step replay evidence and remaining integration work](implementation.md).

## 2. Entries and content

- [x] 2.1 Journal every action ExOS can perform today with its entry kinds from design decision 2, sealing content through task 2.2: submissions, registered reads and mutations, approvals, searches, refusals and reader key changes. Verify that an operation with no reader key is refused before admission. Verify a submission's request and full 40 KiB output, a read, a refusal and a reader key change, and that neither metadata nor a stored digest discloses content. [Evidence](implementation.md#recorded-actions-21)
- [x] 2.2 Seal content to the provisioned reader key with a fresh key per item. Verify ExOS cannot decrypt after writing, a copied database discloses no content, refusal to seal or store content without a reader key, and reader key rotation. [Evidence](implementation.md#sealed-content-22)
- [ ] 2.3 Add the remaining kinds of design decision 2 with the features they record: `plan`, `decision`, `admission`, `submission`, `stage`, `result` and `provider` with the governed provider steps, and `policy` documents for the mode, baseline, owner grants and enrollment. Verify a governed command's argument vector, environment, stdin, output and exit status, and that a refusal names the policy identity.

## 3. Tamper evidence

- [x] 3.1 Extend the existing hash chain with externally retained signed checkpoints. Independently alter target, principal, gateway, execution and step links. Verify rollback below a saved checkpoint, divergent history, missing proof and reordered entries are reported. Demonstrate the unwitnessed suffix limitation. Verify continuity after content removal and a verified prefix cut. [Evidence](implementation.md#tamper-evidence-31)

## 4. Ungoverned changes

- [ ] 4.1 Add the Incus event follower with a read-only credential. Verify linking of ExOS's own submissions, an `ungoverned_change` with requester for a CLI deletion through the native route, a gap entry after disconnection and reconstructed entries from state.

## 5. Reads, retention and failure

- [x] 5.1 Add `GET /journal`, `GET /journal/{sequence}/content` and `GET /journal/checkpoint` with the visibility rules and `journal.content.read`. Verify an agent cannot read another agent's content and that content never reaches feed events, logs or telemetry. [Evidence](implementation.md#journal-reads-51)
- [x] 5.2 Add retention with content budget, content age and metadata age. Verify content is pruned first, indeterminate executions are kept and each pruning is journaled. [Evidence](implementation.md#retention-52)
- [x] 5.3 Verify that an unwritable journal refuses new submissions without admitting work, and that a nearly full disk prunes eligible content and then refuses. Implement reserved sealed spooling and producer backpressure. Restart during the outage and again after import before cleanup. Verify complete ordered output, no plaintext, no duplicate imports or execution, and explicit gaps for missing or conflicting records. [Evidence](implementation.md#fail-closed-53)
- [ ] 5.4 Limit the content of requests without effect. Verify every scenario of “Limited content of requests without effect”, refusals of every context, concurrent refusals at the limit, a restart in between, a plan and a preview that no longer fit, and a denial that is recorded after the limit is reached. A write that took effect stops counting. Verify that the count stays fast in a journal with 100,000 entries. The part on governed writes needs 2.16 of [governed providers](../add-governed-incus-providers/tasks.md).
- [x] 5.5 Let an operator reader whom the policy names for the host ID read checkpoints and every entry. Verify that the chain of such a reader verifies over several pages with entries of several targets and of none, and that content stays refused. Verify that a reader named only for the target sees what it saw before, that agents and others are refused, that the right ends with the name, and that an unreadable policy gives an error and no page with gaps. [Evidence](implementation.md#journal-reads-51)

## 6. Macus integration

- [ ] 6.1 In Macus, provision the reader key with its private key in an owner-only file on the Mac, store and verify checkpoints, show journal entries to the owner, and open the preview of a request that waits for the owner's decision, on the server and never in the app ([decision 6](design.md#6-read-through-the-existing-visibility-rules)). Verify that the owner sees an altered-journal warning when verification fails, and that nothing else is opened.

## 7. End-to-end qualification

Use explicit opt-in and isolated Macus appliance state. Capture sequences, checkpoints and chain verification results. Verify that a copied disk discloses no content.

- [ ] 7.1 Stage 1. As the owner, read the preview of a create with start before approving it. Afterwards inspect its journal entries, and verify from their metadata that its input and full result are kept as sealed content. Macus does not open these two. After recovery and follower resynchronization, have the owner stop and delete the test container through the existing native CLI. Inspect the separate `ungoverned_change` events with the reported requester. Verify zero governed cleanup executions and no invented native request or response.
- [ ] 7.2 Stage 3. With the native gateway enabled, exercise an owner CLI change and verify the actual routed request and outcome alongside the observed lifecycle event and a governed execution. Verify the routed content limits and digests from the metadata. Macus does not open this content without a later change of its own.
