# process-control Specification

## Purpose

Provides scoped process visibility and bounded executable invocation while protecting the management plane.

## Requirements

### Requirement: Scoped observation and termination

ExOS SHALL list and inspect permitted processes including resource use, and SHALL limit termination to authorized process instances. A stale handle SHALL never terminate a different instance.

#### Scenario: Managed child lifecycle

- **WHEN** an agent starts an allowed long-lived fixture, inspects its resource use and requests permitted termination
- **THEN** the fixture appears in its visible set, terminates and has an attributable terminal outcome.

#### Scenario: Out-of-scope process

- **WHEN** an agent attempts to inspect or terminate the management service without a grant, or uses a stale handle
- **THEN** it cannot read restricted process details or signal an unintended process.

### Requirement: Constrained execution contract

ExOS SHALL launch only approved executable identities using validated argument vectors, controlled working directory and environment, least-privilege credentials, and enforced resource limits. Default agent policy SHALL exclude unrestricted shell, interpreter and root execution.

#### Scenario: Successful invocation

- **WHEN** an agent runs an allowed fixture with schema-valid literal arguments
- **THEN** the fixture receives those argument values exactly and the caller receives separate bounded stdout and stderr, truncation indicators and an exit status.

#### Scenario: Disallowed argument or executable

- **WHEN** a request selects an unauthorized binary, executable option or working directory
- **THEN** validation or authorization rejects it before process creation.

#### Scenario: Deadline or resource limit

- **WHEN** an admitted fixture exceeds its deadline or enforced resource budget
- **THEN** the process and its managed descendants are stopped, the cause is reported and resources are released.
