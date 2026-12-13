# Proposal

## Why

An agent that needs several commands, for example `git pull`, `mix deps.get` and `mix test` in one instance, calls `execute` once per command. Each call costs a model turn, a gateway-to-appliance round trip and an admission check, while the command itself takes milliseconds on the appliance's local Incus socket. Packing the commands into one `sh -c` script would save the trips but lose per-step policy and journal entries, and upmaru/exos#10 keeps interpreters out of the default policy.

## What Changes

- `POST /executions` extends the existing signed intake with 1–32 ordered steps, stable dispatch and step IDs, selected contract versions and explicit batch `on_error` set to `stop` (default) or `continue`.
- Every step is validated and authorized before any runs. One refusal refuses the batch and nothing runs.
- Preserve distinct admission refusal, approval, pending and outcome responses. The signed decision binds every step and the error mode to one existing execution.
- Steps run in order. There is no rollback. Each step reports `ok`, `failed`, `not_run` or `unknown`. The provider stops on uncertainty. A gateway reports every missing receipt as `unknown` unless non-dispatch is proven. No step is replayed.
- The journal records a batch entry and one entry per step, linked by batch ID.
- Providers receive the batch as one plan with step receipts over `exos-provider/1`. `exos-incus` runs batched `incus_instance_exec` steps non-interactively with recorded, capped output.

## Capabilities

### New Capabilities

- `batch-execution`: batch requests, validation and approval, ordered execution, step outcomes, journaling, provider plans and limits.

### Modified Capabilities

None in main specs. It extends `POST /executions` from upmaru/exos#10 without changing the single-call form.

## Impact

- **Prerequisites:** upmaru/exos#10 (`POST /executions`), upmaru/exos#11 (provider plans and receipts), upmaru/exos#5 (`exos-incus`) upmaru/exos#9 (journal) and upmaru/exos#7 (governed command access).
- **Gateways:** After kritama/tama-dex#7 ships, upgrade `:tama_dex` to `~> 0.3.0` and migrate the catalogue, index and gateway references from `Tama.Dex` to `TamaDEX`. Macus forwards a batch as one request (`add-batch-execute` in Macus). The local agent gateway forwards it the same way.
- **No change** to single calls, policy semantics or the router.
