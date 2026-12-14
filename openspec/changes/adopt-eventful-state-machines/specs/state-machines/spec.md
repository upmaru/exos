# state machines

## Purpose

How ExOS records change state, who changed them and how the journal records it.

## ADDED Requirements

### Requirement: Governed lifecycles

Every ExOS record with a lifecycle SHALL have a `current_state` governed by an eventful transitions module with an optimistic `lock_version` and SHALL change state only through the journal writer's Multi built with the Eventful event module's `multi/3`. A transition outside the record's graph SHALL be refused, and a concurrent transition from a state that has since changed SHALL fail without writing an event.

#### Scenario: Unknown is final

- **WHEN** core tries to move a step in `unknown` to `running`
- **THEN** the transition is refused and nothing is dispatched.

#### Scenario: Concurrent decisions

- **WHEN** the owner applies a policy draft while it expires
- **THEN** exactly one transition commits and one event is written.

### Requirement: Principals as actors

Every transition SHALL record as its actor the verified principal whose request caused it, or `system:exos` for core's own transitions, and SHALL NOT take the actor from request bodies.

#### Scenario: Reserved actor

- **WHEN** a gateway signs a request as `system:exos`
- **THEN** admission refuses it and creates no principal or replay claim.

#### Scenario: Agent provisions

- **WHEN** Claude's request provisions pi
- **THEN** the agent's `provision` event names the principal `agent:claude` as asserted by Macus.

### Requirement: Journaled transitions

A transition and its journal entry SHALL commit in one transaction, so that neither exists without the other, and SHALL fail closed when the journal is unavailable.

#### Scenario: Journal unavailable

- **WHEN** the journal cannot append
- **THEN** the transition rolls back, the record keeps its state and the caller gets `journal_unavailable`.

### Requirement: Append-only events

Transition events SHALL be append-only, enforced by the database, and SHALL NOT hold secrets, sealed keys, prompts, task content or `execute` inputs and results.

#### Scenario: Tamper

- **WHEN** a statement tries to delete a step event
- **THEN** the database refuses it.
