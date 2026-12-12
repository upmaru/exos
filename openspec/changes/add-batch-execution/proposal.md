# Proposal

## Why

An agent that needs several commands, for example `git pull`, `mix deps.get` and `mix test` in one instance, calls `execute` once per command. Each call costs a model turn, a gateway-to-appliance round trip and an admission check, while the command itself takes milliseconds on the appliance's local Incus socket. Packing the commands into one `sh -c` script would save the trips but lose per-step policy and journal entries, and upmaru/exos#10 keeps interpreters out of the default policy.

## What Changes

- `POST /executions` accepts `steps`, up to 32 operation calls, with `on_error` set to `stop` (default) or `continue`.
- Every step is validated and authorized before any runs. One refusal refuses the batch and nothing runs.
- If any step needs approval, one plan lists every step and the approval binds the batch digest.
- Steps run in order. There is no rollback. Each step reports `ok`, `failed`, `not_run` or `unknown`. An `unknown` step is never replayed, and the steps after it do not run.
- The journal records a batch entry and one entry per step, linked by batch ID.
- Providers receive the batch as one plan with step receipts over `exos-provider/1`. `exos-incus` runs batched `instance.exec` steps non-interactively with recorded, capped output.

## Capabilities

### New Capabilities

- `batch-execution`: batch requests, validation and approval, ordered execution, step outcomes, journaling, provider plans and limits.

### Modified Capabilities

None in main specs. It extends `POST /executions` from upmaru/exos#10 without changing the single-call form.

## Impact

- **Prerequisites:** upmaru/exos#10 (`POST /executions`), upmaru/exos#11 (provider plans and receipts), upmaru/exos#5 (`exos-incus`) and upmaru/exos#9 (journal).
- **Gateways:** tama-dex adds a batch form to `execute` (kritama/tama-dex `add-batch-execute`). Macus forwards a batch as one request (`add-batch-execute` in Macus). The local agent gateway forwards it the same way.
- **No change** to single calls, policy semantics or the router.
