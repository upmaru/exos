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

Extend [execution intake](https://github.com/upmaru/exos/blob/4c057e4d837913817f487e4817f5a8ae43802391/docs/execution-intake.md) with explicit `on_error` for batch requests (default `stop` at MCP). A one-step call without this field retains the existing single-call contract. One `POST /executions` carries the ordered steps. For example, after the gateway resolves a registered read:

```json
{
  "dispatch_id": "dispatch_read_42",
  "steps": [
    {"step_id": "s1", "operation_id": "fixture.read", "contract_version": "1", "input": {"profile": "alpha"}},
    {"step_id": "s2", "operation_id": "fixture.read", "contract_version": "1", "input": {"profile": "beta"}}
  ],
  "on_error": "stop"
}
```

The gateway assigns unique stable step IDs and selects exact contract versions. Bind the full ordered request including `on_error`, caller, target, generation and original deadline to a stable dispatch ID before sending. Reserve all required per-step idempotency keys atomically under the governed operation rules. Reject duplicate keys and conflicting reuse. Consume routing selectors and keys at the gateway. Sign the exact final inline bytes with one fresh assertion. A matching redelivery recovers the existing execution only. Changed bytes under the same dispatch ID conflict. A changed plan requires fresh approval. Never resume by resubmitting the batch.

### 2. Check everything first

Resolve each cassette and operation from the authorized catalogue. Compare the verified Dex routing source, independently of the host, cassette name and skill metadata. Mixing `exos` and `exos_skills` returns `mixed_sources` before forwarding, even on one host. Different `skills_<source>` cassettes can share `exos_skills`. Preserve aliases and require one target and one compatible provider binding. Never split a batch to bypass admission. A single `agents.provision` with tools and skills remains one governed operation.

ExOS independently checks the signed target, registry source, provider binding, versions, confirmation, input schemas, policy and deadlines before any provider submission. For incompatible targets or providers refuse the batch at the first offending step. An interactive call returns `not_batchable`. The governed operation is `incus_instance_exec` under #7. An individual provisioning plan can coordinate multiple internal actions without mixing providers in a batch.

### 3. One plan, one approval

On `approval_required`, use the existing execution and the designated pending step as the approval anchor. The plan digest covers the entire ordered batch, resolved inputs, versions, identities and error mode. Present all steps including any toolchain and skill pins. Relay the authenticated owner’s signed decision through `POST /executions/{id}/approvals`. ExOS rechecks grants, deadline and resolution before dispatching the approved plan once. Rejection, expiry or drift leaves all steps unstarted. Recover with a fresh signed `GET /executions/{id}`. A receipt lookup cannot recreate lost output or authorize replay.

### 3a. Gateway projection

Keep the private execution resource and receipt stages. The gateway maps `awaiting_approval` to `approval_required`, explicit pre-dispatch refusal to an error, accepted work without a final outcome to its stage and terminal step receipts by stable ID to request order. Use the existing execution ID as the batch ID. The gateway resolves cassette and routing fields locally.

Use the four mutually exclusive MCP responses defined by [TamaDEX 0.3.0](https://github.com/kritama/tama-dex/blob/v0.3.0/lib/tama_dex/mcp.ex). The examples use one-based indices.

- `{"approval_required":{"execution_id":"ex_42","plan_id":"plan_42","plan_digest":"sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","step_id":"s1"},"dispatched":false}` pauses the entire batch. No step ran. Review the complete bound preview before deciding.
- `{"error":{"kind":"batch_refused","details":{"step":2,"kind":"not_permitted"},"message":"Step refused","dispatched":false}}` is a definitive admission refusal. Preserve `batch_too_large`, `mixed_sources` and `not_batchable` as distinct kinds. Never turn a transport failure into a refusal.
- `{"pending":{"execution_id":"ex_42"},"dispatched":true}` identifies accepted work whose effects cannot yet be excluded. Recover by status, never by starting another batch.
- `steps` and `dispatched` carry the ordered outcomes. Preserve `execution_id` when known. Each step carries its one-based `index`, `cassette`, `operation_id`, `source` and `status`. Use `ok` with `result`, `failed` with a validated `operation_error`, `unknown` with a bounded `error`, or `not_run` without a payload. Batch `dispatched` means at least one operation ran or may have run. Single-call error semantics stay unchanged.

Only the component controlling dispatch can stop the sequence. If a host explicitly enables validated local fallback, a lost or invalid outcome stops further calls even under `continue`. ExOS also stops at an uncertain provider step and records the untouched suffix. A remote observer preserves independently validated receipts and marks every missing, invalid or ambiguous entry `unknown`. Only explicit proof of non-dispatch permits `not_run`. A short five-step reply containing receipts 1–3 leaves **both** 4 and 5 unknown. A lost whole reply leaves every step unknown. Never replay or fall back after remote submission.

### 4. Ordered execution, explicit outcomes

- Steps run in the order given.
- `on_error: stop` stops at the first `failed` step; `continue` runs the rest.
- An indeterminate submission stops the provider. It records `unknown` for that step and `not_run` only for steps it provably did not dispatch.
- No rollback: steps that ran stay done.

Steps cannot reference each other's results. The whole batch can therefore be validated and shown on a plan up front; an agent that needs a result sends a second batch.

### 5. Providers and receipts

Core sends the batch to the provider as one plan over `exos-provider/1`. `exos-incus` runs each step on its local Incus socket and records a receipt after each. After a restart, receipts decide: the step in flight becomes `unknown`, later steps `not_run`, and nothing resumes on its own.

Batched `incus_instance_exec` runs with `wait-for-websocket: false` and `record-output: true`. The provider reads the recorded output, caps it and deletes the log. Interactive exec and console stay single sessions.

### 6. Limits

Per-step output is capped at 64 KiB per stream and the batch at 1 MiB in total; truncated output is marked. One deadline covers the batch; on expiry request cancellation where supported. Without a confirmed outcome report `unknown`. Mark only the provably unstarted suffix `not_run`.

### 7. Journal

A `batch` entry records the batch ID, principal, step count and digest. Each step gets its own entry with the batch ID and its index, exactly as a single call would. Inputs and outputs follow the journal's existing content rules.

## Risks

- **Longer approvals.** A large batch is a longer plan to read. The 32-step limit keeps it bounded.
- **Partial effects.** Without rollback, a failed batch leaves earlier steps done. Outcomes say exactly which.

## Migration

The catalogue uses TamaDEX 0.3.0 as of [ExOS #33](https://github.com/upmaru/exos/pull/33). [Macus #94](https://github.com/upmaru/macus/pull/94) exposes the MCP schema and preserves single calls. Its current executors decline otherwise valid batches. Keep the existing single-call intake, including its one-step envelope without explicit `on_error`.

For ExOS routes, require a batch-capable gateway adapter and a target that supports the signed batch contract. If either is missing, refuse an otherwise valid batch with `not_batchable` and `dispatched: false` before submission. Never split it into single requests or switch to a local executor. A lost reply after submission is an uncertain outcome.

## Open Questions

- Whether read-only steps may run in parallel in a later change.
- Whether a later version lets a step use a previous step's result.
