# access-control Specification

## Purpose

Defines who can discover and perform operations, how destructive effects are approved, and how the operator accounts for outcomes.

## Requirements

### Requirement: Default-deny, resource-scoped authorization

ExOS SHALL derive the principal from a trusted credential or local identity, deny ungranted capabilities and resources, and re-evaluate current policy at execution. Privileged effects SHALL be restricted to their declared operation and resources.

#### Scenario: Revocation after discovery

- **WHEN** an agent discovers an operation and its grant is revoked before execute
- **THEN** execution is denied before the handler or privileged helper changes state.

#### Scenario: Cross-profile access

- **WHEN** an agent entitled to manage profile A requests the same operation on profile B or requests a root command
- **THEN** the request yields no privileged effect and the denial is auditable.

### Requirement: Bound approvals and dry runs

ExOS SHALL require explicit approval from an authorized approver for destructive operations, bind approval to principal, operation, arguments, target and validity period, and enforce single use. Supported dry runs SHALL report intended effects without applying them.

#### Scenario: Preview and approve deletion

- **WHEN** an agent previews a deletion and an approver approves the exact target and plan
- **THEN** preview leaves the file intact and the approved request can remove it once.

#### Scenario: Approval substitution or replay

- **WHEN** a caller changes the target, supplies its own approval flag, or uses a consumed or expired approval
- **THEN** no destructive effect occurs and the result identifies the approval requirement.

### Requirement: Bound work and protect secrets

ExOS SHALL enforce configured time, output and concurrency limits, restrict access to credentials and remove protected secrets from client diagnostics and audit data.

#### Scenario: Capacity reached

- **WHEN** an agent already at its concurrency limit requests another worker
- **THEN** the request receives a structured limit response without starting more work.

#### Scenario: Sensitive diagnostic

- **WHEN** a fixture helper fails with a configured secret in its diagnostic
- **THEN** the client and audit reader receive a correlated failure without the secret value.

### Requirement: Durable audit and interrupted mutations

ExOS SHALL record principal or authentication-failure context, time, operation, target, decision and outcome with a correlation ID. Mutations SHALL require a durable intent before dispatch and expose an indeterminate outcome when completion cannot be established. Agents SHALL lack write access to audit history.

#### Scenario: Audit store unavailable

- **WHEN** the service cannot persist an intent
- **THEN** it rejects the mutation before any external effect.

#### Scenario: Crash after dispatch

- **WHEN** the release restarts with a recorded intent whose effect cannot be verified
- **THEN** the operator sees a correlated indeterminate outcome and the system does not automatically repeat the effect.

#### Scenario: Denied request

- **WHEN** a known agent attempts a forbidden operation
- **THEN** the protected history records its identity, denial and request correlation.
