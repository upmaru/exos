# Tasks

Start after upmaru/exos#10, #11, #5 and #9 supply `POST /executions`, provider plans, `exos-incus` and the journal. Portable checks are unit tests and NixOS VM tests; hardware acceptance runs on isolated Macus appliance state.

## 1. Core

- [ ] 1.1 Accept `steps` and `on_error` on `POST /executions`, with `batch_too_large`, `batch_refused`, `mixed_sources` and `not_batchable`. Verification: tests that no step runs on any refusal.
- [ ] 1.2 Create one plan for a batch needing approval, bound to the batch digest. Verification: tests for an approved identical batch and a changed step.
- [ ] 1.3 Run steps in order with step outcomes, deadline handling and journal entries. Verification: tests for stop, continue, deadline and that no step is retried.

## 2. Providers

- [ ] 2.1 Carry batches as one plan with per-step receipts in `exos-provider/1`. Verification: SDK tests for receipt order and recovery after restart.
- [ ] 2.2 Run batched `instance.exec` in `exos-incus` without a WebSocket, with recorded and capped output. Verification: Incus fixture tests for truncation and a restart mid-batch yielding `ok`, `unknown`, `not_run`.

## 3. Acceptance

- [ ] 3.1 Through Macus on isolated appliance state, run a five-step build batch and the same five calls singly. Verification: hardware acceptance record with journal entries and the measured time of each.
