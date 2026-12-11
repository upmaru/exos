# Design

## Context

Gateways serve MCP `execute` and forward each call to `POST /executions` (upmaru/exos#10). Governed providers already work in plans with digests and step receipts (upmaru/exos#5, #11). The never-replay rule applies: a dispatched operation may already have been accepted.

## Goals

- One model turn, one gateway trip and one admission for several operations.
- The same policy, approval and journal guarantees as single calls, per step.
- Clear partial outcomes with no replay.

## Non-Goals

- Transactions or rollback.
- Passing results between steps.
- Parallel steps.
- Batching interactive exec, console or streams.

## Decisions

### 1. Request shape

```json
{
  "steps": [
    {"operation_id": "instance.exec", "input": {"instance": "web", "command": ["git", "pull"]}},
    {"operation_id": "instance.exec", "input": {"instance": "web", "command": ["mix", "test"], "cwd": "/srv/app"}}
  ],
  "on_error": "stop"
}
```

At most 32 steps. The single-call form is unchanged. One assertion covers the whole body through its request digest.

### 2. Check everything first

Core validates every step's schema and confirmation field and evaluates policy for every step before dispatching any. Any refusal returns `batch_refused` with the failing step's index and code, and nothing runs. All steps must resolve to one source; otherwise `mixed_sources`.

### 3. One plan, one approval

If any step needs approval, core creates one plan listing every step and returns `approval_required` with the plan ID. The approval binds the batch digest. A changed step is a new batch and needs a new plan.

### 4. Ordered execution, explicit outcomes

- Steps run in the order given.
- `on_error: stop` stops at the first `failed` step; `continue` runs the rest.
- `unknown` means the step was dispatched and its outcome was lost, for example in a restart. It is never replayed, and later steps become `not_run` whatever `on_error` says.
- No rollback: steps that ran stay done.

Steps cannot reference each other's results. The whole batch can therefore be validated and shown on a plan up front; an agent that needs a result sends a second batch.

### 5. Providers and receipts

Core sends the batch to the provider as one plan over `exos-provider/1`. `exos-incus` runs each step on its local Incus socket and records a receipt after each. After a restart, receipts decide: the step in flight becomes `unknown`, later steps `not_run`, and nothing resumes on its own.

Batched `instance.exec` runs with `wait-for-websocket: false` and `record-output: true`. The provider reads the recorded output, caps it and deletes the log. Interactive exec and console stay single sessions.

### 6. Limits

Per-step output is capped at 64 KiB per stream and the batch at 1 MiB in total; truncated output is marked. One deadline covers the batch; when it passes, the step in flight is cancelled where the operation supports it, otherwise reported `unknown`.

### 7. Journal

A `batch` entry records the batch ID, principal, step count and digest. Each step gets its own entry with the batch ID and its index, exactly as a single call would. Inputs and outputs follow the journal's existing content rules.

## Risks

- **Longer approvals.** A large batch is a longer plan to read. The 32-step limit keeps it bounded.
- **Partial effects.** Without rollback, a failed batch leaves earlier steps done. Outcomes say exactly which.

## Migration

Gateways that never send `steps` see no change.

## Open Questions

- Whether read-only steps may run in parallel in a later change.
- Whether a later version lets a step use a previous step's result.
