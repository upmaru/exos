# Tasks

Start after upmaru/exos#5 provides owner grants and `GET /policy` in `baseline` mode. Portable checks are unit tests and NixOS VM tests. Hardware acceptance runs on isolated Macus appliance state and is recorded separately.

## 1. Drafts

- [ ] 1.1 Add `policy.get`, `policy.drafts.propose|get|withdraw` to core's catalogue with the `policy.read` and `policy.propose` grants. Verification: tests for discovery by grant, the size bounds and one open draft per principal.
- [ ] 1.2 Validate drafts with the owner-grant validator and compute the diff and widening marks. Verification: table tests for every widening kind, a refused entry and an explanation that contradicts its entry.
- [ ] 1.3 Add the apply and reject routes for designated owners, `draft_stale`, expiry and pruning. Verification: tests for apply, an agent's apply refused, a stale base, concurrent revision during apply and reject including an identical digest, a rejection note read by the proposer, expiry and the applied revision recording its draft.
- [ ] 1.4 Emit draft events on the activity channel and journal metadata. Verification: channel tests for each state change.

## 2. Acceptance

- [ ] 2.1 On isolated Macus appliance state, ask Claude on the Mac to let agents create containers in a new project but never privileged ones; it proposes through Macus, the owner applies in the app, and a create there is admitted while a privileged create is refused. Verification: hardware acceptance record with the draft, the applied revision and both decisions in the journal.
