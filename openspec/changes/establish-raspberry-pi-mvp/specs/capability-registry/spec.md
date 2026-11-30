# capability registry

## Purpose

Provides one authoritative contract and dispatch path for operations invoked through any supported interface.

## ADDED Requirements

### Requirement: Complete capability descriptors

Each capability SHALL register a unique namespaced ID, description, input JSON Schema, structured result contract, required permissions, implementation binding, side effects, idempotency, failure behavior, approval policy and rollback support. Clients SHALL receive the public contract without private execution bindings.

#### Scenario: Complete registration

- **WHEN** a conforming implementation registers
- **THEN** its public descriptor describes inputs, outputs, effects, permissions and failure semantics, and its binding is resolvable internally.

#### Scenario: Conflicting registration

- **WHEN** an extension claims an existing ID or omits mandatory metadata
- **THEN** the registry rejects registration and keeps the prior callable set intact.

### Requirement: Transport-independent dispatch

All invocation paths SHALL apply the same descriptor validation, policy, implementation and structured outcome semantics. Unknown, invalid or unavailable operations SHALL cause no handler effects.

#### Scenario: Equivalent callers

- **WHEN** the same principal submits the same valid read through MCP and through the local dispatcher
- **THEN** both receive the same result fields and authorization decision.

#### Scenario: Invalid input

- **WHEN** an authorized principal supplies a field of the wrong type
- **THEN** the call returns a structured validation error and no handler runs.
