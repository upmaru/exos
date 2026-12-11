# Design

## Context

`eventful` 3.3.0 declares `from`/`to`/`via` transitions per schema, binds a field with `governs(:current_state, on: Event, lock: field)`, and `Eventful.Transit.perform(resource, actor, event_name, opts)` inserts the event and updates the resource in one `Ecto.Multi` transaction, then runs any trigger in it. The event records `name`, `domain`, `metadata` (changed fields with `from` and `to`, an optional comment and parameters), the parent and the actor.

ExOS's journal appends through `ExOS.Journal.Writer`, which serializes appends, never commits a job its caller has stopped waiting for, and fails closed with `journal_unavailable`. Entries carry kind, target, principal, gateway, canonical metadata and a hash chain.

## Goals

- Lifecycles declared in code, checked on every change and tested as complete lists.
- Every transition attributed to a verified principal and journaled atomically.

## Non-Goals

- Replacing the journal. Eventful events are per-record history for queries and the console; the journal stays the tamper-evident record.
- State machines for records with no lifecycle.

## Decisions

### 1. The rule

- Records with a lifecycle `use Eventful.Transitable` and `governs(:current_state, on: <Record>.Event, lock: :lock_version)`. The lock is required, because eventful 3.3 does not compare the previous state in its update (zacksiri/eventful#15).
- Transitions change only governed fields. Other fields change in the same transaction through ordinary changesets. Comments and parameters are bounded and never hold secrets, sealed keys, prompts, task content or `execute` inputs and results.
- Event tables use `binary_id` with UUIDv7, like the rest of core, and are append-only: database triggers refuse updates and deletes, as for journal entries.
- Each graph has a test asserting its full transition list.

### 2. Principals

- `principals`: `id`, `kind` (`owner`, `agent`, `gateway`, `system`), `key` (unique, as asserted) and timestamps. A principal row is created the first time ExOS verifies an assertion naming it. `system:exos` exists from the first migration.
- The actor of a transition is the asserted principal of the request that caused it, or `system:exos` for core's own transitions. A transition never takes its actor from request bodies.

### 3. Journal coupling

- A transition and its journal entry commit in one transaction. The journal writer runs the transition: it opens the transaction, calls `Eventful.Transit.perform/4` (whose own `transaction` joins the outer one in the same process), appends the entry with kind `transition`, the record type and ID, the event name, `from`, `to` and the event ID, and commits both. A failure of either rolls back both.
- When zacksiri/eventful#12 adds a returned `Ecto.Multi`, the writer appends its entry to that Multi instead; behavior is unchanged.

### 4. Graphs

- **execution step** (`add-batch-execution`): `pending` → `running` (dispatch) → `ok` (complete) | `failed` (fail) | `unknown` (lose, by `system:exos` after a restart); `pending` → `not_run` (skip). No transition leaves `unknown`.
- **execution**: `pending` → `awaiting_approval` (require) → `approved` (approve) | `denied` (deny) | `expired`; `pending` | `approved` → `running` → `settled` | `failed` | `unknown`.
- **approval**: `pending` → `approved` | `denied` | `expired`.
- **policy draft** (`add-policy-drafts`): `proposed` → `applied` | `rejected` | `withdrawn` | `stale` | `expired`; `proposed` → `proposed` (revise); a draft refused by the baseline is created `refused` and has no transitions.
- **agent** (`add-agent-gateway`): `planned` → `provisioning` → `ready` | `failed`; `ready` → `stopped` → `ready`; any → `removed`.
- **agent task** (`add-agent-delegation`): `running` → `waiting` (ask) → `running` (answer); `running` | `waiting` → `settled` | `failed` | `interrupted`.
- **instance mount** (`add-agent-delegation`): `requested` → `mounted` | `refused`; `mounted` → `unmounted`.
- **slot** (`add-agent-gateway`, after the first release): `free` → `held` (attach) → `free` (release); `held` → `signing_in` → `held`; any → `removed`.
- **model provider** (`add-agent-gateway`, provisioned by Macus): `pending` → `ready` | `failed`; `ready` → `pending` (re-seal); any → `removed`.

### 5. Reading history

Console and MCP reads return a record's events (name, actor key, from, to, time) to callers allowed to read the record. Raw event metadata is never returned beyond those fields.

## Risks

- **The writer becomes the transaction owner.** Long transitions would hold the writer. Mitigation: transitions do no network calls inside the transaction; dispatch happens after commit, and its result is a separate transition.
- **Library changes.** Mitigation: pin `~> 3.3`, keep the required lock, and track the upstream issues.

## Migration

None. The records are new in these changes.
