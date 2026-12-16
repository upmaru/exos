# package-adapters Specification

## Purpose

Extends discovery with explicit, policy-controlled integrations tied to software in the active profile.

## Requirements

### Requirement: Opt-in adapter lifecycle

ExOS SHALL register adapter capabilities only for an explicitly enabled, compatible adapter and package in the active profile. Removal, rollback, revocation and restart SHALL reconcile availability before execution.

#### Scenario: Package alone

- **WHEN** an agent installs a package with no enabled adapter
- **THEN** the package is available in the profile and no adapter operations are added.

#### Scenario: Activation and withdrawal

- **WHEN** Git and its enabled adapter become active, then the profile rolls back to a generation without Git
- **THEN** git.clone becomes discoverable to the permitted principal after activation and an old discovery result cannot invoke it after rollback.

#### Scenario: Change of principal

- **WHEN** a second agent without the clone grant searches the same active profile
- **THEN** the clone operation is hidden and direct invocation is denied.

### Requirement: Structured Git clone

An authorized agent SHALL be able to clone an approved source into a new destination under a granted workspace via git.clone without submitting shell syntax. The result SHALL identify the resolved revision and destination. The adapter SHALL constrain repository transports, execution helpers, configuration and destination effects.

#### Scenario: Clone known fixture

- **WHEN** the external agent executes git.clone with an allowed source and empty new destination
- **THEN** the checked-out revision matches the fixture and can be verified through workspace capabilities.

#### Scenario: Unapproved source or destination

- **WHEN** a caller selects an unapproved source, a source requiring an unapproved helper, or a destination outside its workspace
- **THEN** the operation is refused without contacting that source, launching the helper or changing the destination.

#### Scenario: Existing destination

- **WHEN** the requested clone path already contains workspace files
- **THEN** the call fails without overwriting the existing files.
