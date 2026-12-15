# macOS applications

## Purpose

Give agents scoped access to real installed Mac applications in a designated macOS user session.

## ADDED Requirements

### Requirement: Launch and observe an approved app

ExOS SHALL launch or reuse an approved installed macOS application bundle in the selected user's graphical session and expose its observed running state, application identity, environment and request correlation. The outcome SHALL distinguish an observed launch or reuse from a pending request.

#### Scenario: Launch from a remote Linux client

- **WHEN** an authorized client on a Linux host calls the Mac endpoint and selects an eligible Mac session and an approved installed GUI app that is closed
- **THEN** that app opens in the designated session, a status query reports it running, and the result and audit event identify the Mac target.

#### Scenario: App already running

- **WHEN** the same application is open in the selected session before invocation
- **THEN** ExOS reports reuse of that running instance and its observed state.

### Requirement: Respect the session and installation identity

The provider SHALL verify the user's session, the approved installed app identity and current launch authority before requesting launch. Missing sessions, unsupported targets and unauthorized or substituted bundles SHALL have no launch side effects.

#### Scenario: Logged-out user

- **WHEN** the authorized GUI session has ended
- **THEN** the request reports session unavailability and no app opens in any other session.

#### Scenario: Unapproved bundle

- **WHEN** a caller supplies a different installed bundle or resolves the approved identifier to an untrusted copy
- **THEN** execution is denied and neither bundle is launched.

#### Scenario: Wrong operating system

- **WHEN** a caller requests Mac application launch against a Linux target directly
- **THEN** the operation fails without opening an application on either host.
