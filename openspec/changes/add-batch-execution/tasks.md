# Tasks

Start after upmaru/exos#10, #11, #5, #7 and #9 supply `POST /executions`, provider plans, `exos-incus`, governed commands and the journal. Portable checks are unit tests and NixOS VM tests; hardware acceptance runs on isolated Macus appliance state.

## 1. Core

- [ ] 1.1 Accept `steps` and `on_error` on `POST /executions`, with `batch_too_large`, `batch_refused`, `mixed_sources` and `not_batchable`. Verification: tests that no step runs on any refusal.
- [ ] 1.2 Create one plan for a batch needing approval, bound to the batch digest. Verification: tests for an owner decision on the existing execution, a changed step or error mode, stale approvals and no submission on refusal.
- [ ] 1.3 Run steps in order with step outcomes, deadline handling and journal entries. Verification: tests for stop, continue, deadline and that no step is retried.
- [x] 1.4 Adopt TamaDEX 0.3.0 in the catalogue, index and benchmark. [ExOS #33](https://github.com/upmaru/exos/pull/33) also refreshed the Nix dependency hash and verified scoped lookup and dotted IDs.
- [ ] 1.5 Verify gateway support before submission. Test the Macus #94 refusal baseline and the future Macus #87 route with shared fixtures for empty and 1/32/33-step requests, one-based refusals, stable dispatch ID, unique step IDs, version binding, fresh signatures, mixed core and skill sources, pending status, short and lost responses and redelivery without replay.

## 2. Providers

- [ ] 2.1 Carry batches as one plan with per-step receipts in `exos-provider/1`. Verification: tests of the provider kit for receipt order and recovery after restart.
- [ ] 2.2 Run batched `incus_instance_exec` in `exos-incus` without a WebSocket, with recorded and capped output. Verification: Incus fixture tests for truncation and a restart mid-batch yielding `ok`, `unknown`, `not_run`.

## 3. Acceptance

- [ ] 3.1 Through Macus on isolated appliance state, run a five-step build batch and the same five calls singly. Verification: hardware acceptance record with journal entries and the measured time of each.
