# host-platform Delta

## ADDED Requirements

### Requirement: Stop at every moment

On a NixOS host, ExOS and each provider SHALL end when their unit is stopped or restarted, at every moment from its start on, without being killed. A stop SHALL keep everything that the journal and the state of the provider had. A release that does not end SHALL be killed when the stop limit of its unit is over.

#### Scenario: Stop during the start

- **WHEN** the unit of ExOS or of a provider is stopped before the release can take a signal
- **THEN** the release ends well before the stop limit, and the unit is inactive and has not failed

#### Scenario: Restart during the start

- **WHEN** the unit is restarted while the release starts
- **THEN** the first release ends and the next one opens its socket

#### Scenario: State after early stops

- **WHEN** ExOS and a provider have been stopped at many moments of their start
- **THEN** every earlier journal entry and receipt is unchanged, and ExOS signs a checkpoint that the public key verifies

#### Scenario: Release that hangs

- **WHEN** a release does not react to any signal
- **THEN** systemd kills it when the limit is over, and does not wait for the limit twice
