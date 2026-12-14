# batch execution

## Purpose

Lets a gateway submit several operations in one request, with the same validation, policy, approval and journal guarantees as single calls.

## ADDED Requirements

### Requirement: Batch request

`POST /executions` SHALL accept `steps`, an array of 1 to 32 operation calls, and `on_error` of `stop` (default) or `continue`. A batch with more than 32 steps SHALL be refused with `batch_too_large`. The single-call form SHALL remain unchanged. Gateways SHALL send explicit `on_error` for a batch, including one step. Bind one stable `dispatch_id`, unique ordered `step_id` values, `operation_id`, `contract_version` and `input` to the signed inline request. Reuse with different bytes SHALL conflict.

Gateways SHALL verify support for the signed batch contract before submission. A gateway SHALL NOT infer support from the TamaDEX input schema or decompose an unsupported batch into local or remote single calls.

#### Scenario: Gateway or target lacks batch support

- **WHEN** an otherwise valid batch addresses an ExOS route without a batch adapter or compatible target
- **THEN** the gateway returns `not_batchable` with `dispatched: false` and sends no execution request.

#### Scenario: Oversize batch

- **WHEN** a gateway submits 33 steps
- **THEN** ExOS refuses with `batch_too_large` and runs nothing.

### Requirement: Validate and authorize before running

ExOS SHALL validate every step's input and confirmation field and evaluate policy for every step before dispatching any. A step validation or authorization failure SHALL refuse the whole batch with `batch_refused`, naming the step index and code. ExOS SHALL refuse ineligible operations with `not_batchable`. No step SHALL run on refusal. Steps resolving to different verified routing sources, including `exos` and `exos_skills`, SHALL be refused with `mixed_sources` before provider dispatch. The batch SHALL address one target and one compatible provider binding. Refusals use one-based indices.

#### Scenario: One step not permitted

- **WHEN** the third of four steps is not permitted for the principal
- **THEN** ExOS returns `batch_refused` for step 3
- **AND** no step runs.

#### Scenario: Mixed sources

- **WHEN** a batch mixes an Incus operation and a package operation served by different sources
- **THEN** ExOS refuses with `mixed_sources`.

### Requirement: One approval per batch

If any step needs approval, ExOS SHALL create one plan listing every step and expose `approval_required` with `execution_id`, `plan_id`, `plan_digest` and the pending `step_id` through the gateway. The approval SHALL bind the entire ordered plan including `on_error`. The owner decision SHALL address the existing execution via `POST /executions/{id}/approvals`. A batch whose steps differ from the approved plan SHALL need a new plan.

#### Scenario: Approved batch runs

- **WHEN** the owner approves the exact plan and ExOS revalidates the grants, resolution and deadline
- **THEN** ExOS starts the approved execution once without another batch submission.

#### Scenario: Changed step

- **WHEN** the gateway submits a changed step under a fresh dispatch ID and the new plan needs approval
- **THEN** ExOS returns `approval_required` with a new plan.

### Requirement: Receipt recovery

A gateway SHALL preserve a definitive admission refusal with no operations dispatched. For accepted work still in progress it SHALL expose `pending` with the execution ID. Gateways SHALL recover by status and correlate receipts by step ID. Missing outcomes SHALL remain `unknown` absent positive evidence of non-dispatch. Redelivery SHALL NOT execute work again.

#### Scenario: Short response

- **WHEN** only receipts 1 to 3 are available for five submitted steps
- **THEN** both missing outcomes are unknown until reconciled and neither is retried.

### Requirement: Ordered execution and outcomes

ExOS SHALL run steps in order and SHALL report each step as `ok`, `failed`, `not_run` or `unknown`. With `on_error: stop`, steps after the first `failed` step SHALL be `not_run`. When the provider loses a step outcome it SHALL stop, record `unknown` without replay and mark the unstarted suffix `not_run`. ExOS SHALL NOT roll back completed steps.

#### Scenario: Stop on failure

- **WHEN** step 2 of 3 fails with `on_error: stop`
- **THEN** the result is `ok`, `failed`, `not_run`.

#### Scenario: Continue on failure

- **WHEN** step 2 of 3 fails with `on_error: continue`
- **THEN** step 3 runs and the result reports its own outcome.

#### Scenario: Restart mid-batch

- **WHEN** the provider restarts while step 2 runs
- **THEN** step 1 is `ok` from its receipt, step 2 is `unknown` and step 3 is `not_run`
- **AND** nothing is retried automatically.

### Requirement: Provider plans and non-interactive exec

ExOS SHALL send a batch to its provider as one plan with a receipt per step. Batched `incus_instance_exec` SHALL run without a WebSocket, with recorded output read back, capped at 64 KiB per stream per step and 1 MiB per batch, and marked when truncated. Interactive exec and console SHALL be refused in a batch with `not_batchable`.

#### Scenario: Large output

- **WHEN** a batched command writes 5 MiB to stdout
- **THEN** its step result carries the first 64 KiB marked truncated.

#### Scenario: Interactive step

- **WHEN** a batch contains an interactive exec
- **THEN** ExOS refuses the batch with `not_batchable`.

### Requirement: Batch deadline

One deadline SHALL cover the batch. When it passes, ExOS SHALL cancel the step in flight where its operation supports cancellation, report it `unknown` without a confirmed result, and report later steps `not_run`.

#### Scenario: Deadline passes

- **WHEN** the deadline passes during step 4 of 6
- **THEN** steps 5 and 6 are `not_run`.

### Requirement: Batch journal entries

The journal SHALL record a `batch` entry with the batch ID, principal, step count and digest, and one entry per step with the batch ID and step index, following the same content rules as single calls.

#### Scenario: Audit a batch

- **WHEN** the owner reads the journal for a batch
- **THEN** they find the batch entry and one linked entry per step, including `not_run` steps.
