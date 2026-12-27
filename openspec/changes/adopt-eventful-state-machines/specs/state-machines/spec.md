# state machines

## Purpose

How ExOS records change state, who changed them and how the journal records it.

## ADDED Requirements

### Requirement: Governed lifecycles

Every ExOS record with a lifecycle SHALL have a `current_state` governed by an eventful transitions module with an optimistic `lock_version` and SHALL change state only in the journal writer, through a transition that Eventful checks. A transition outside the record's graph SHALL be refused. A transition of a record whose state or version has since changed SHALL fail without writing a journal entry, also if it would keep the state.

#### Scenario: Unknown is final

- **WHEN** core tries to move a step in `unknown` to `running`
- **THEN** the transition is refused and nothing is dispatched.

#### Scenario: Concurrent decisions

- **WHEN** the owner applies a policy draft while it expires
- **THEN** exactly one transition commits and one journal entry is written.

### Requirement: Principals as actors

The journal entry of a transition SHALL name as its actor the verified principal whose request caused it, or `system:exos` for core's own transitions, and SHALL NOT take the actor from request bodies.

#### Scenario: Reserved actor

- **WHEN** a gateway signs a request as `system:exos`
- **THEN** admission refuses it and creates no entry or replay claim under that name.

#### Scenario: Agent provisions

- **WHEN** Claude's request provisions pi
- **THEN** the entry of the agent's `provision` transition names the principal `agent:claude` as asserted by Macus.

### Requirement: Journaled transitions

A transition and its journal entry SHALL commit in one transaction, so that neither exists without the other, and SHALL fail closed when the journal is unavailable. Transitions of several records in one write SHALL commit together or not at all.

#### Scenario: Second record of one write

- **WHEN** a write moves one record and the transition of a second one is refused
- **THEN** neither record moves and the journal has no entry of either.

#### Scenario: One entry for two records

- **WHEN** an approved execution starts
- **THEN** one entry records that its approval is consumed and that it runs, and if either cannot change, neither does and there is no entry.

#### Scenario: Journal unavailable

- **WHEN** the journal cannot append
- **THEN** the transition rolls back, the record keeps its state and the caller gets `journal_unavailable`.

### Requirement: One history

The journal SHALL be the only history of a record's transitions. ExOS SHALL NOT keep a second record of them. The entry of a transition SHALL be append-only, enforced by the database, and its metadata SHALL NOT hold secrets, sealed keys, prompts, task content or `execute` inputs and results.

#### Scenario: Rebuild

- **WHEN** the rows of executions and approvals are lost and rebuilt from the journal
- **THEN** each has the state, version and other values it had before.

#### Scenario: Tamper

- **WHEN** a statement tries to change or delete the entry of a step's transition
- **THEN** the database refuses it.
