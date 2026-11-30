# host platform

## Purpose

Defines how a reference Raspberry Pi boots, preserves managed state and can be recovered by an operator.

## ADDED Requirements

### Requirement: Reproducible reference host

The reference Raspberry Pi SHALL cold boot from a documented, pinned NixOS configuration and automatically start the Elixir/OTP release as a restricted system service.

#### Scenario: Unattended boot

- **WHEN** an operator boots the recorded image on the documented board with valid provisioned credentials
- **THEN** the service becomes ready, reports its release identity and accepts an authenticated inspection request without operator intervention.

### Requirement: Durable host state

ExOS SHALL preserve workspace contents, active profile generation, policy, and attributable audit history across reboot, and SHALL reconstruct registry availability before admitting mutations.

#### Scenario: Reboot after clone

- **WHEN** the Pi reboots after the agent installs Git and clones a known revision
- **THEN** the original principal can read the same revision, discover the enabled Git adapter and see the same package generation, and the operator can retrieve the pre-reboot audit records.

#### Scenario: Missing security state

- **WHEN** protected policy or audit state cannot be opened at startup
- **THEN** the service refuses mutations and reports the fault through the operator recovery route.

### Requirement: Independent recovery

The host SHALL restart a failed management release and SHALL provide a documented operator recovery route that works with both MCP and the primary BEAM instance unavailable.

#### Scenario: Transient failure

- **WHEN** the management VM exits unexpectedly
- **THEN** the host supervisor restarts it and authenticated inspection resumes.

#### Scenario: Persistent start failure

- **WHEN** the operator disables automatic restart or installs a service configuration that prevents startup
- **THEN** the operator can inspect the fault and restore the service or a known-good generation using independent access, then authenticate over MCP again.
