# Design

## Context

`eventful` 3.4.0 declares `from`/`to`/`via` transitions per schema and binds a field with `governs(:current_state, on: Event, lock: field)`. `Eventful.Transit.perform(resource, actor, event_name, opts)` inserts the event and updates the resource in one `Ecto.Multi` transaction, then runs any trigger in it. The update matches the record's previous state, so a transition from a state that has since changed fails with a stale error and writes nothing. `Event.multi/3` builds the same transition as an `Ecto.Multi`, with the steps `:event`, `:resource` and, when the transition has one, `:trigger`, without running it. `mix eventful.gen.migration` writes an event table's migration from its schema. Eventful is tested on PostgreSQL and SQLite. The event records `name`, `domain`, `metadata` (changed fields with `from` and `to`, an optional comment and parameters), the parent and the actor.

ExOS's journal appends through `ExOS.Journal.Writer`, which serializes appends, never commits a job its caller has stopped waiting for, and fails closed with `journal_unavailable`. Entries carry kind, target, principal, gateway, canonical metadata and a hash chain.

## Goals

- Lifecycles declared in code, checked on every change and tested as complete lists.
- Every transition attributed to a verified principal and journaled atomically.

## Non-Goals

- Replacing the journal. Eventful events are per-record history for queries and the console; the journal stays the tamper-evident record.
- State machines for records with no lifecycle.

## Decisions

### 1. The rule

- Records with a lifecycle `use Eventful.Transitable` and `governs(:current_state, on: <Record>.Event, lock: :lock_version)`. Since eventful 3.4, every transition matches the previous state (zacksiri/eventful#15), and the lock adds a version check on top. It also catches changes to the record's other fields between read and transition.
- Transitions change only governed fields. Other fields change in the same transaction through ordinary changesets. Comments and parameters are bounded and never hold secrets, sealed keys, prompts, task content or `execute` inputs and results.
- Event tables use `binary_id` with UUIDv7, like the rest of core, and are append-only: database triggers refuse updates and deletes, as for journal entries. Their migrations start from `mix eventful.gen.migration`, which reads the schema's keys and timestamp type, and add the triggers by hand.
- Each graph has a test asserting its full transition list.

### 2. Principals

- `principals`: `id`, `kind` (`owner`, `agent`, `gateway`, `system`), `key` (unique, as asserted) and timestamps. A principal row is created the first time ExOS verifies an assertion naming it. `system:exos` exists from the first migration.
- The actor of a transition is the asserted principal of the request that caused it, or `system:exos` for core's own transitions. A transition never takes its actor from request bodies.

### 3. Journal coupling

- A transition and its journal entry commit in one transaction. The journal writer builds the transition with `<Record>.Event.multi/3` (zacksiri/eventful#12), appends a step `:journal_entry` that writes the entry, and runs the Multi. The entry has kind `transition`, the record type and ID, the event name, `from`, `to` and the event ID taken from the `:event` step. A failure of either rolls back both, and a record that moved after the Multi was built fails as stale with nothing written.
- The writer builds and runs the Multi in its own process, because `multi/3` keeps its mode in the process dictionary. One Multi holds one transition, because eventful's step names are fixed. A change that moves two records runs two journaled transitions, each in its own transaction.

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
- **Library changes.** Mitigation: pin `~> 3.4`, keep the lock as a second check, and test every graph and the stale-state path in ExOS's own suite.
- **SQLite migrations on a new database.** In WAL mode, migrating a brand-new database file can log one "database is locked" error that the connection retries (noted in eventful's SQLite support). Mitigation: first-boot migration is tested to succeed, and the log line is documented as harmless.

## Migration

None. The records are new in these changes.
