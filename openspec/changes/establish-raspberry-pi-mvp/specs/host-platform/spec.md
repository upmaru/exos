# host platform

## Purpose

Defines how a reference NixOS VM boots, preserves managed state and can be recovered by an operator.

## ADDED Requirements

### Requirement: Portable management runtime

The ExOS core SHALL start independently of Pi hardware on supported Linux hosts, in Docker application containers, in LXC system containers and in Linux VMs. Hardware-specific boot configuration SHALL belong to the host profile. Running ExOS inside a guest SHALL scope its management authority to the resources granted there.

#### Scenario: Foreground runtime in Docker

- **WHEN** an operator starts the ExOS image as its non-root user without a host control socket, host device mounts or privileged mode
- **THEN** the release starts its OTP supervision tree and terminates cleanly on container shutdown.

#### Scenario: Linux system environments

- **WHEN** a configured LXC system container or generic Linux VM boots with the ExOS service enabled and no Raspberry Pi devices
- **THEN** its service manager starts the same application under the ExOS account and can restart it independently.

### Requirement: Reproducible reference host

The reference VM SHALL boot from a fresh virtual disk using a pinned QEMU runner built from a documented, pinned NixOS configuration and automatically start the Elixir/OTP release as a restricted system service.

#### Scenario: Unattended boot

- **WHEN** an operator starts the recorded guest configuration with valid provisioned credentials
- **THEN** the service becomes ready, reports its release identity and accepts an authenticated inspection request without operator intervention.

### Requirement: Durable host state

ExOS SHALL preserve workspace contents, active profile generation, policy, and attributable audit history across reboot, and SHALL reconstruct registry availability before admitting mutations.

#### Scenario: Reboot after clone

- **WHEN** the reference VM reboots after the agent installs Git and clones a known revision
- **THEN** the original principal can read the same revision, discover the enabled Git adapter and see the same package generation, and the operator can retrieve the pre-reboot audit records.

#### Scenario: Missing security state

- **WHEN** protected policy or audit state cannot be opened at startup
- **THEN** the service refuses mutations and reports the fault through the operator recovery route.

### Requirement: Independent recovery

The host SHALL restart a failed management release and SHALL provide a documented operator recovery route that works with both the gateway API and the primary BEAM instance unavailable.

#### Scenario: Transient failure

- **WHEN** the management BEAM exits unexpectedly
- **THEN** the host supervisor restarts it and authenticated inspection resumes.

#### Scenario: Operator access with the service stopped

- **WHEN** an operator stops the release on the reference VM
- **THEN** the operator can restart it through an independent host channel while an unprivileged agent cannot read protected credentials or change the gateway trust policy.

#### Scenario: Persistent start failure

- **WHEN** the operator disables automatic restart or installs a service configuration that prevents startup
- **THEN** the operator can inspect the fault and restore the service or a known-good generation using independent access, then reach the host through its gateway again.
