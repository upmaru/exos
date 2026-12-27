# Proposal

## Why

ExOS core already keeps its state in Ecto with SQLite and records a hash-chained journal (upmaru/exos#12). The changes in flight add many records with lifecycles: executions and their steps, approvals, policy drafts, agent tasks, agents, instance mounts, sign-in slots and provider provisioning. Each change names its states in prose, and nothing yet says how a state changes, who changed it, or how the change reaches the journal.

`eventful` attaches a declared state machine to an Ecto schema and checks every transition against it. Macus adopts it for its own store (upmaru/macus#87, `add-server-store`). ExOS should use the same library and rules, so both sides model lifecycles the same way.

## What Changes

- **One rule.** Every ExOS record with a lifecycle has a `current_state` governed by an eventful transitions module, with an optimistic `lock_version`, and changes state through `ExOS.Lifecycle`. Eventful checks the transition, and the journal entry that records it commits in the same transaction.
- **The journal is the only history.** The journal entry of a transition is its event. There is no events table and no table of principals. A record's row holds the current state and can be rebuilt from the journal.
- **Principals as actors.** The entry names the principal whose verified request caused the transition: the owner (`macus-owner:<uid>` when Macus asserts its Mac user), agents (`agent:claude`), gateways, and `system:exos` for ExOS's own transitions such as expiry or a restart marking a step `unknown`.
- **The journal commits with the transition.** A transition and its journal entry commit in one transaction, serialized through the journal writer, so the journal never misses a transition or records one that rolled back.
- **Graphs per change.** This change lists the graphs for records in this PR's changes. Upmaru/exos#5 and #12 records adopt the same rule when they are implemented.

## Capabilities

### New Capabilities

- `state-machines`: the transition rule, principals as actors, journal coupling and the graphs.

### Modified Capabilities

None in main specs.

## Impact

- **Dependency:** `eventful ~> 3.4` in ExOS core.
- **Changes in this PR:** `add-agent-gateway`, `add-agent-delegation`, `add-batch-execution` and `add-policy-drafts` use these graphs for their records.
- **Upstream requests:** zacksiri/eventful#12, #15, #16 and #17, all resolved in eventful 3.4.0. zacksiri/eventful#26 asks for a recorder in place of the events table. This change does not wait for it.
