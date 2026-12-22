# Execution environments

## Purpose

Let an agent select where an application runs and verify the operating system and authority used for the execution.

## ADDED Requirements

### Requirement: Discover eligible targets

ExOS SHALL expose each authorized environment's ID, operating system, architecture, host or guest status, readiness and supported operations through the existing gateway catalog and execution interface.

#### Scenario: One Mac exposes two operating environments

- **WHEN** a principal with grants to a macOS session and its Linux VM discovers environments
- **THEN** the response distinguishes the two IDs and operating systems and identifies application launch on the Mac and executable invocation in the guest.

#### Scenario: Linux-only host

- **WHEN** the Linux-local endpoint has only a native Linux provider
- **THEN** it advertises native Linux execution and omits Mac application launch.

### Requirement: Execute within the selected environment

ExOS SHALL bind every targeted request and approval to its environment, check current grants and platform support at execution, and attribute the effect and audit outcome to that target. If a target is unavailable before dispatch, ExOS SHALL return an error without redirecting the workload.

#### Scenario: Linux on a Mac

- **WHEN** the agent invokes an approved Linux executable with structured arguments in a selected Linux guest
- **THEN** the program runs inside that guest, returns its guest identity, exit status and bounded output, and any workspace effect is confined to its granted guest workspace.

#### Scenario: Linux on the reference host

- **WHEN** the same client invokes the fixture against an authorized native Linux environment
- **THEN** execution and its audit record identify the Linux environment and produce the expected Linux result.

#### Scenario: Guest offline

- **WHEN** the selected guest stops between discovery and invocation
- **THEN** the call reports unavailability and the host and other guests see no invocation.

#### Scenario: Target substitution

- **WHEN** a caller substitutes another environment ID for the one it is authorized or approved to use
- **THEN** the request is denied before side effects and its denial is auditable.

#### Scenario: Reply lost after dispatch

- **WHEN** a guest disconnects after dispatch and completion cannot be verified
- **THEN** the caller receives a correlated indeterminate outcome and no provider automatically repeats the invocation.
