# Design

## Context

`eventful` 3.4.0 declares `from`/`to`/`via` transitions per schema and binds a field with `governs(:current_state, on: Event, lock: field)`. `Eventful.Transit.perform(resource, actor, event_name, opts)` inserts the event and updates the resource in one `Ecto.Multi` transaction, then runs any trigger in it. The update matches the record's previous state, so a transition from a state that has since changed fails with a stale error and writes nothing. `Event.multi/3` builds the same transition as an `Ecto.Multi`, with the steps `:event`, `:resource` and, when the transition has one, `:trigger`, without running it. Eventful is tested on PostgreSQL and SQLite. The event records `name`, `domain`, `metadata` (changed fields with `from` and `to`, an optional comment and parameters), the parent and the actor.

ExOS's journal appends through `ExOS.Journal.Writer`, which serializes appends, never commits a job its caller has stopped waiting for, and fails closed with `journal_unavailable`. Entries carry kind, target, principal, gateway, canonical metadata and a hash chain.

The first version of this change kept Eventful's events in a table next to the journal, with a table of principals as their actors. The same facts were then in two places, and only the journal can prove them. Nothing but a test ever wrote an event.

## Goals

- Lifecycles declared in code, checked on every change and tested as complete lists.
- Every transition attributed to a verified principal and journaled atomically.

## Non-Goals

- A second history. The journal is the source of truth, and everything else is secondary.
- State machines for records with no lifecycle.

## Decisions

### 1. The rule

- Records with a lifecycle `use Eventful.Transitable` and `governs(:current_state, on: <Record>.Event, lock: :lock_version)`. Eventful 3.4 checks the previous state and lock version when the state changes. For a self-transition such as revising a draft, Ecto sees no field change. `ExOS.Lifecycle` adds both checks and the new version there.
- Transitions change only governed fields. Other fields change in the same transaction through ordinary changesets. An entry's metadata never holds secrets, sealed keys, prompts, task content or `execute` inputs and results.
- Generate migrations with `mix ecto.gen.migration <name>`, preserve the generated version and run `mix migrations.check`. Each event module uses the associations `:resource` and `:actor`, with `ExOS.Lifecycle.Actor` as actor, and handles the record's table name as its domain. Its schema is never stored.
- Each graph has a test asserting its full transition list.

### 2. Principals

- The journal entry names the principal exactly as it was asserted. There is no table of principals. Authorization always uses the full authenticated identity and grants.
- `system:exos` is reserved. Admission refuses a gateway that asserts it, and the journal refuses to admit it.
- The actor of a transition is the asserted principal of the request that caused it, or `system:exos` for core's own transitions. A transition never takes its actor from request bodies.

### 3. Journal coupling

- **The journal is the only history.** The entry of a transition is its event. A record whose changes already have entries of their own keeps them. Any other record gets an entry of kind `transition` with the record type and ID, the event name, `from` and `to`.
- `ExOS.Lifecycle.move/3` moves one record inside a write of the journal writer: Eventful's checked update of the state and version, and then the entry. Any failure undoes both and the rest of that write, even if the caller ignores the error. A record that has moved since it was read is refused as `state_changed`.
- Eventful 3.4 builds a transition only as an `Ecto.Multi` that also inserts an event row. `move/3` takes the update out of that Multi and leaves the insert out. It refuses a transition with a trigger, which would be a third step. A recorder in Eventful (zacksiri/eventful#26) can replace this function later.
- A change that moves two records makes two moves in one write. Both commit or neither does. If one entry records both, the second move runs as the entry step of the first one and appends it. So one `capability_intent` consumes an approval and starts its execution.
- Executions and approvals keep the kinds of entries they have. `Execution.event/2` and `Approval.event/2` read the whole entry and name the transition it stands for. The live path, replay and the event feed all use them. An entry that names no execution moves none.
- `ExOS.Journal.Projection.move/4` moves such a record. After the entry it stores the entry's sequence and the other fields, taken from the function that replay uses. So a row cannot differ from its replay.
- `lock_version` is 1 plus the number of transitions, which replay counts as well.
- `ExOS.Lifecycle.transition/3` is the same for a single record with a `transition` entry. It takes an authorized admission or the internal `:system`. The writer matches the signed assertion digest, principal, gateway and target against the admitted journal sequence. It accepts no caller-supplied comments or parameters.

### 4. Graphs

Records that ExOS has today:

- **execution** (one step): `recorded` → `running` (dispatch) | `denied` (refuse) | `not_submitted` (expire); `running` → `succeeded` (succeed) | `denied` (revoke) | `indeterminate` (lose) | `failed` (fail). Callers see the state as `stage`.
- **approval**: `pending` → `approved` (approve) | `denied` (deny); `pending` | `approved` → `expired` (expire); `approved` → `consumed` (consume). The state replaces the `decision` column. `consumed` is internal.
- **policy installation**: `active` → `ended` (end), with a `transition` entry by `system:exos`.

A name leads to one state in each of these graphs, because the feed has only the entry. A change adds a transition together with the code that reaches it. Governed writes and waiting for an approval will need more of them, and a new field in an existing kind of entry can tell them apart.

Records that other changes add:

- **execution step** (`add-batch-execution`): `pending` → `running` (dispatch) → `ok` (complete) | `failed` (fail) | `unknown` (lose, by `system:exos` after a restart); `pending` → `not_run` (skip). No transition leaves `unknown`.
- **execution** with several steps: `pending` → `awaiting_approval` (require) → `approved` (approve) | `denied` (deny) | `expired`; `pending` | `approved` → `running` → `settled` | `failed` | `unknown`.
- **policy draft** (`add-policy-drafts`): `proposed` → `applied` | `rejected` | `withdrawn` | `stale` | `expired`; `proposed` → `proposed` (revise); a draft refused by the baseline is created `refused` and has no transitions.
- **agent** (`add-agent-gateway`): `planned` → `provisioning` → `ready` | `failed`; `ready` → `stopped` → `ready`; any → `removed`.
- **agent task** (`add-agent-delegation`): `running` → `waiting` (ask) → `running` (answer); `running` | `waiting` → `settled` | `failed` | `interrupted`.
- **instance mount** (`add-agent-delegation`): `requested` → `mounted` | `refused`; `mounted` → `unmounted`.
- **slot** (`add-agent-gateway`, after the first release): `free` → `held` (attach) → `free` (release); `held` → `signing_in` → `held`; any → `removed`.
- **model provider** (`add-agent-gateway`, provisioned by Macus): `pending` → `ready` | `failed`; `ready` → `pending` (re-seal); any → `removed`.

### 5. Reading history

Console and MCP reads derive a record's history (name, actor key, from, to, time) from its journal entries, for callers allowed to read the record. Raw metadata is never returned beyond those fields.

## Risks

- **The writer becomes the transaction owner.** Long transitions would hold the writer. Mitigation: transitions do no network calls inside the transaction; dispatch happens after commit, and its result is a separate transition.
- **Library changes.** Mitigation: pin `~> 3.4`, keep the lock as a second check, and test every graph and the stale-state path in ExOS's own suite.
- **SQLite migrations on a new database.** In WAL mode, migrating a brand-new database file can log one "database is locked" error that the connection retries (noted in eventful's SQLite support). Mitigation: first-boot migration is tested to succeed, and the log line is documented as harmless.

## Migration

The migration drops `lifecycle_events` and `principals`. Existing journal entries and projections stay as they are.

- It stops, and keeps both tables, if `lifecycle_events` holds any event, or if `principals` names someone whom no journal entry names. After a cut the second check does not apply, because the cut can have removed the entry.
- Admission added every admitted principal, so a host in use has more than the seeded row. The journal names the same principals. What is lost is the row's own ID, its time and the descriptive kind, which nothing reads.
- An ExOS from before this change needs `principals` to admit a request. On a migrated database it refuses every request with `journal_unavailable` until the newer version runs again or the migration is reversed. Nothing is lost meanwhile.

A second migration governs the records that ExOS already has.

- The state of an execution is its former `stage`. The state of an approval comes from its decision and its links, and that of an installation from `ended_at`. The version comes from the same facts. No entry is added or changed.
- Each start compares executions and approvals with the journal and refuses a difference, as before.
- The older migration `extend_journal` runs with the code of the newest version. `ExOS.Journal.Legacy` keeps the columns that it reads.
- An ExOS from before this migration cannot use the migrated tables. Reversing the migration restores them with all their values.

The graphs of further records land with their owning features under task 2.2.
