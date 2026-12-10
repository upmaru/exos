# Tasks

Build with or before the governed operations of `add-governed-incus-providers`, so execution records are journal projections from the start. Record hardware evidence separately from fixture results.

## 1. Storage

- [ ] 1.1 Add the Phoenix default stack's Ecto repository on `ecto_sqlite3` with migrations, started under ExOS's supervisor. Measure append throughput with full synchronous commits, crash recovery after power loss and database growth on a Raspberry Pi SD card and on the Macus appliance.
- [ ] 1.2 Create the append-only journal and the execution, step, approval and receipt projections, updated in one transaction per entry. Verify replay rebuilds identical projections and that no code path updates or deletes entries outside retention.

## 2. Entries and content

- [ ] 2.1 Journal every entry kind in design decision 2. Verify a governed command's request and full output, an agent read, a refusal and a policy change, and that no metadata field contains content.
- [ ] 2.2 Seal content to the provisioned reader key with a fresh key per item. Verify ExOS cannot decrypt after writing, a copied database discloses no content, refusal without a reader key, and reader key rotation.

## 3. Tamper evidence

- [ ] 3.1 Add the hash chain and signed checkpoints. Verify that a rewritten entry, a reordering and a truncation are detected against a stored checkpoint, and that content pruning and entry pruning keep the chain verifiable.

## 4. Ungoverned changes

- [ ] 4.1 Add the Incus event follower with a read-only credential. Verify linking of ExOS's own submissions, an `ungoverned_change` with requester for a CLI deletion through the native route, a gap entry after disconnection and reconstructed entries from state.

## 5. Reads, retention and failure

- [ ] 5.1 Add `GET /journal`, `GET /journal/{sequence}/content` and `GET /journal/checkpoint` with the visibility rules and `journal.content.read`. Verify an agent cannot read another agent's content and that content never reaches feed events, logs or telemetry.
- [ ] 5.2 Add retention with content budget, content age and metadata age. Verify content is pruned first, indeterminate executions are kept and each pruning is journaled.
- [ ] 5.3 Verify that an unwritable journal refuses new submissions without admitting work, and that a nearly full disk prunes content and then refuses.

## 6. Macus integration

- [ ] 6.1 In Macus, provision the reader key with its private key in the owner's Keychain, store and verify checkpoints, decrypt content for authorized reads and show journal entries and output in the app. Verify the app shows an altered-journal warning when verification fails.

## 7. End-to-end qualification

- [ ] 7.1 With explicit opt-in, on an isolated Macus appliance, run an agent workflow and an operator CLI change, then open both in the app with full output. Copy the appliance disk and confirm the copy discloses no content. Capture sequences, checkpoints and chain verification results.
