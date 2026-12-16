# system-inspection Specification

## Purpose

Gives a remote operator structured evidence about the health of Linux and the management runtime.

## Requirements

### Requirement: Host and runtime measurements

ExOS SHALL return authorized CPU, memory, disk and network utilization, uptime, service health and BEAM metrics with measurement names, units where applicable, and sampling context.

#### Scenario: Reference VM inspection

- **WHEN** an authorized agent requests a host sample while the release is healthy
- **THEN** it receives numeric measurements with timestamps or sampling intervals, a service state and a BEAM measurement that can be checked against the same host.

#### Scenario: Unavailable source

- **WHEN** one data source is unavailable
- **THEN** its measurement is marked unavailable and independent available measurements retain their values.

#### Scenario: Host inspection denied

- **WHEN** a workspace-only identity requests a machine-wide sample without the inspection grant
- **THEN** it receives no host metrics.
